import 'dart:convert';

import '../../../core/money/money.dart';
import '../chat/chat_repository.dart';
import '../chat/chat_restore_snapshot.dart';
import '../tools/tool_spec.dart';
import 'purchase_request.dart';
import 'context_builder.dart';
import 'write_instruction.dart';

const excludedPurchase = ToolError(
  'excluded_purchase',
  'I left that expense out.',
);
const entryClarification = ToolError(
  'clarify_entry',
  'I couldn’t safely match this to the earlier entries. Please check the cards and send any additional entry in a new message.',
);
const priceQuestion = ToolError(
  'clarify_entry',
  'Is that the price of each item or the total for all of them?',
);
const _countQuestion = ToolError(
  'clarify_entry',
  'How many separate purchases should I record, and how much was each?',
);

// Only the original financial inputs identify a purchase. Descriptive text,
// generated timestamps, policy quotes and transfer proceeds can all change.
typedef _Purchase = (String, int, int?, int?, Money);

_Purchase? _purchase(Map<String, Object?> data) => switch (data) {
  {
    'kind': final String kind,
    'account_id': final int account,
    'amount': {'minor': final int minor, 'currency': final String code},
  } =>
    (
      kind,
      account,
      data['category_id'] as int?,
      data['to_account_id'] as int?,
      Money(minor, code),
    ),
  _ => null,
};

class PurchaseGap {
  const PurchaseGap(this.total, this.indices, this.targets, this.eligible);
  final int total;
  final List<int> indices;
  final List<Map<String, Object?>> targets;
  final bool eligible;
  String get feedback =>
      'I could account for ${total - indices.length} of $total purchases. Please check the cards and send only the missing details.';
}

class EntryReplay {
  EntryReplay(this.user, this.context, {required this.retrying});
  final ChatMessage user;
  final AgentContext context;

  late final instruction = WriteInstruction(user, context);
  late final _request = PurchaseRequest(user, context);
  final bool retrying;
  bool? _hadPriorEntries;

  // This cursor only selects among identical calls in the current response
  // sequence. Durable slots are the original previews in turn/action order.
  final _seen = <(_Purchase, DateTime?), int>{};

  // Each position belongs to the original user turn. Store only its index
  // alongside the original validated preview, never in provider arguments.
  List<PurchaseClaim> get _positions => _request.positions;
  String? get monthlyReport => _request.monthlyReport;
  bool get explicitPurchase =>
      _request.explicitLogging && !_request.informational;
  bool get uncertainPrice => !_request.informational && _request.uncertainPrice;

  bool _fits(int index, Map<String, Object?> data) {
    final key = _purchase(data);
    final claim = _positions[index];
    return key != null &&
        key.$1 == 'expense' &&
        claim.hasPrice(key.$5) &&
        claim.accepts(data) &&
        (claim.targetCategory == null || claim.targetCategory == key.$3);
  }

  Map<int, ChatAction>? _occupied(List<ChatAction> rows) {
    final taken = <int, ChatAction>{};
    final ids = <int>{};
    for (final row in rows) {
      if (row.toolName != 'add_expense' || row.status == 'failed') continue;
      if (row.transactionId case final id?) {
        if (!ids.add(id)) continue;
      }
      final data = _data(row.argumentsJson);
      final index = data['purchase_position'];
      final candidates = [
        for (var i = 0; i < _positions.length; i++)
          if (!taken.containsKey(i) && _fits(i, data)) i,
      ];
      if (candidates.isEmpty) return null;
      if (index != null) {
        if (index is! int || !candidates.contains(index)) return null;
        taken[index] = row;
      } else {
        // Legacy receipts can be matched only to equivalent candidates.
        if (candidates.map((i) => _positions[i]).toSet().length != 1) {
          return null;
        }
        taken[candidates.first] = row;
      }
    }
    return taken;
  }

  Future<ToolResult> _reuse(ChatRepository chat, ChatAction action) async {
    if (action.status == 'pending') {
      return ToolOk({
        'status': 'waiting_for_confirmation',
        'summary': _data(action.argumentsJson)['summary'],
      });
    }
    final id = action.transactionId;
    if (!const {'saved', 'confirmed'}.contains(action.status) ||
        id == null ||
        !await chat.transactionExists(id)) {
      return entryClarification;
    }
    return ToolOk(providerResult(action));
  }

  Future<ToolResult?> _allocate(
    ChatRepository chat,
    List<ChatAction> rows,
    Map<String, Object?> preview, {
    required bool completing,
  }) async {
    final taken = _occupied(rows);
    if (taken == null) return entryClarification;
    final options = [
      for (var i = 0; i < _positions.length; i++)
        if (_fits(i, preview)) i,
    ];
    if (options.isEmpty) return entryClarification;
    final first = _positions[options.first];
    if (options.any((i) => _positions[i].description != first.description)) {
      return _countQuestion;
    }
    final key = _purchase(preview)!;
    final previous = <ChatAction>[];
    for (final index in options) {
      final old = taken[index];
      if (old == null) continue;
      if (_purchase(_data(old.argumentsJson)) != key) return entryClarification;
      previous.add(old);
    }
    if (completing) {
      final missing = await outstanding(chat);
      if (missing == null ||
          !missing.eligible ||
          !missing.indices.any(options.contains) ||
          purchaseDay(preview) !=
              (first.day ??
                  purchaseDay({'at': user.createdAt.toIso8601String()}))) {
        return entryClarification;
      }
    } else {
      final n = _seen.update((key, first.day), (v) => v + 1, ifAbsent: () => 1);
      if (n <= previous.length) return _reuse(chat, previous[n - 1]);
    }
    final free = options.where((i) => !taken.containsKey(i)).firstOrNull;
    if (free == null) {
      return completing ? entryClarification : _reuse(chat, previous.last);
    }
    preview['purchase_position'] = free;
    return null;
  }

  Future<PurchaseGap?> outstanding(ChatRepository chat) async {
    if (_request.informational ||
        _positions.length < 2 ||
        _request.ambiguous ||
        uncertainPrice) {
      return null;
    }
    final rows = await chat.actionsForTurn(user.id);
    final taken = _occupied(rows);
    if (taken == null || taken.length == _positions.length) return null;
    if (taken.isEmpty && !_request.explicitLogging) return null;
    final missing = [
      for (var i = 0; i < _positions.length; i++)
        if (!taken.containsKey(i)) i,
    ];
    final targets = <Map<String, Object?>>[];
    for (final i in missing) {
      final claim = _positions[i];
      final account = context.accounts
          .where((a) => a.id == claim.account)
          .firstOrNull;
      if (account == null ||
          claim.targetCategory == null ||
          (claim.currency != null && account.currency != claim.currency)) {
        continue;
      }
      targets.add({
        'account_id': account.id,
        'category_id': claim.targetCategory,
        'currency': account.currency,
        'amount': claim.price,
        'at': (claim.day ?? user.createdAt).toLocal().toIso8601String(),
      });
    }
    var eligible = !_request.unresolvedDate && targets.length == missing.length;
    for (final action in taken.values) {
      if (action.status == 'pending') continue;
      final id = action.transactionId;
      if (!const {'saved', 'confirmed'}.contains(action.status) ||
          id == null ||
          !await chat.transactionExists(id)) {
        eligible = false;
      }
    }
    return PurchaseGap(_positions.length, missing, targets, eligible);
  }

  // Called inside the same transaction as execution and receipt persistence.
  Future<ToolResult?> match(
    ChatRepository chat,
    int turnId,
    Map<String, Object?> preview, {
    bool completing = false,
  }) async {
    final rows = (await chat.actionsForTurn(turnId))
        .where(
          (a) =>
              (a.kind == 'saved' || isEntryProposal(a)) &&
              const {
                'add_expense',
                'add_income',
                'add_transfer',
                'edit_entry',
              }.contains(a.toolName) &&
              a.status != 'failed',
        )
        .toList();
    _hadPriorEntries ??= retrying && rows.isNotEmpty;
    final edit = preview['entry_id'];
    final key = _purchase(preview);
    if (key == null) return entryClarification;
    final isExpense = edit == null && key.$1 == 'expense';
    if (edit == null && (isExpense || key.$1 == 'income')) {
      if (_request.ambiguousAccount) {
        return const ToolError(
          'clarify_entry',
          'Which account should I use? Please give its full name.',
        );
      }
      if (key.$1 == 'income' &&
          _request.hasNumberedAccount &&
          !_request.matchesNumberedIncome(key.$5, preview)) {
        return const ToolError(
          'clarify_entry',
          'Which account and income amount should I use?',
        );
      }
    }
    if (edit == null &&
        (isExpense || key.$1 == 'income') &&
        (_request.conflictingCurrency ||
            (key.$1 == 'income' && _request.conflictsWithIncome(key.$5)))) {
      return const ToolError(
        'clarify_entry',
        'Which currency should I use, CNY, PKR or USD?',
      );
    }
    if (isExpense && _request.ambiguous) return _countQuestion;
    if (edit == null && _request.informational) return excludedPurchase;
    if (_positions.isNotEmpty && !isExpense) return entryClarification;
    final claims = isExpense
        ? _request.forAmount(key.$5)
        : const <PurchaseClaim>[];
    if (isExpense && _request.hasProhibition) {
      final decisions = claims
          .map((c) => _request.permits(c, key.$5, preview))
          .toList();
      if (!decisions.contains(true)) {
        if (decisions.contains(null)) {
          return const ToolError(
            'clarify_entry',
            'Which purchase should I record? Please include its description.',
          );
        }
        return excludedPurchase;
      }
    }
    if (isExpense && uncertainPrice) return priceQuestion;
    if (isExpense &&
        claims.isEmpty &&
        (_request.hasReferences ||
            _request.hasNumberedAccount ||
            (_request.explicitTotal && _request.claims.isNotEmpty))) {
      return entryClarification;
    }
    if (isExpense && _positions.isNotEmpty) {
      return _allocate(chat, rows, preview, completing: completing);
    }
    if (completing) return entryClarification;
    if (isExpense && claims.isEmpty && !RegExp(r'\d').hasMatch(user.text)) {
      return const ToolError(
        'clarify_entry',
        'What amount should I record for each expense?',
      );
    }
    if (isExpense && claims.isEmpty) return entryClarification;
    final applicable = claims.where((c) => c.accepts(preview)).toList();
    if (applicable.isEmpty &&
        (claims.isNotEmpty || (isExpense && _request.hasOtherAmounts))) {
      return entryClarification;
    }
    final day = applicable.firstOrNull?.day;
    final matches = <ChatAction>[];
    final allocated = <Map<String, Object?>>[];
    var previousPricesKnown = true;
    var hasEarlierExpense = false;
    for (final row in rows) {
      if (row.toolName != preview['tool']) continue;
      final original = _data(row.argumentsJson);
      final prior = _purchase(original);
      if (prior == null) return entryClarification;
      if (isExpense) {
        hasEarlierExpense = true;
        final originalClaims = _request.forAmount(prior.$5);
        if (!originalClaims.any((c) => c.accepts(original))) {
          previousPricesKnown = false;
        }
        // A bare price belongs to one purchase even when a retry guesses
        // a different currency. Compare the actual clauses, not just Money.
        if (originalClaims.any(claims.contains) || prior.$5 == key.$5) {
          allocated.add(original);
        }
      } else if (prior.$5 == key.$5) {
        allocated.add(original);
      }
      if (edit != null
          ? original['entry_id'] == edit
          : prior == key && (day == null || purchaseDay(original) == day)) {
        matches.add(row);
      }
    }
    // Unmatched retries need an unclaimed purchase in the user's request.
    // Never infer an extra purchase from a changed argument or tool-call ID.
    final capacity = applicable.fold<int>(0, (sum, c) => sum + c.quantity);
    final used = allocated
        .where((original) => applicable.any((c) => c.accepts(original)))
        .length;
    if (matches.isEmpty) {
      // Retry a missing income only when the request explicitly identifies
      // it and there is no prior income action, including cancelled ones.
      if (_hadPriorEntries! &&
          preview['tool'] == 'add_income' &&
          !rows.any((a) => a.toolName == 'add_income') &&
          _request.hasSingleIncome(key.$5, preview)) {
        return null;
      }
      final needsEvidence =
          _hadPriorEntries! ||
          (hasEarlierExpense && _request.claims.isNotEmpty);
      if (needsEvidence &&
          (!isExpense || !previousPricesKnown || used >= capacity)) {
        return entryClarification;
      }
      if (edit == null &&
          !needsEvidence &&
          !allocated.every(
            (prior) => _distinctTargets(user.text, prior, preview),
          )) {
        return entryClarification;
      }
    }
    final ordinal = _seen.update((key, day), (n) => n + 1, ifAbsent: () => 1);
    if (matches.isEmpty || (ordinal > matches.length && used < capacity)) {
      // Equal numbers in unrelated clauses are not evidence for a second
      // purchase. Keep explicit repetitions and separately bound targets.
      if (used > 0 && applicable.map((c) => c.description).toSet().length > 1) {
        return _countQuestion;
      }
      return null;
    }
    final slot = ordinal > matches.length ? matches.length : ordinal;
    return _reuse(chat, matches[slot - 1]);
  }
}

// Equal prices alone do not merge "Food and Transport". Both targets
// must be distinct names grounded in the original message.
bool _distinctTargets(
  String request,
  Map<String, Object?> prior,
  Map<String, Object?> next,
) {
  final text = request.toLowerCase();
  for (final field in ['account_name', 'category_name', 'to_account_name']) {
    final first = prior[field];
    final second = next[field];
    if (first is! String || second is! String || first == second) continue;
    final a = text.indexOf(first.toLowerCase());
    final b = text.indexOf(second.toLowerCase());
    if (a >= 0 && b >= 0 && (a + first.length <= b || b + second.length <= a)) {
      return true;
    }
  }
  return false;
}

Map<String, Object?> _data(String? value) =>
    value == null ? const {} : jsonDecode(value) as Map<String, Object?>;
