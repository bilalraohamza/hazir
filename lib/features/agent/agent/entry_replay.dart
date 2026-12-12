import 'dart:convert';

import '../../../core/money/money.dart';
import '../chat/chat_repository.dart';
import '../tools/tool_spec.dart';
import 'ambiguous_accounts.dart' show mentionedCurrencies, mentionsTerm;
import 'context_builder.dart';

const entryClarification = ToolError(
  'clarify_entry',
  'I couldn’t safely match this to the earlier entries. Please check the cards and send any additional entry in a new message.',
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

class EntryReplay {
  EntryReplay(this.user, this.context, {required this.retrying});
  final ChatMessage user;
  final AgentContext context;

  late final _request = _EntryRequest(user, context);
  final bool retrying;
  bool? _hadPriorEntries;

  // This cursor only selects among identical calls in the current response
  // sequence. Durable slots are the original previews in turn/action order.
  final _seen = <(_Purchase, DateTime?), int>{};

  // Called inside the same transaction as execution and receipt persistence.
  Future<ToolResult?> match(
    ChatRepository chat,
    int turnId,
    Map<String, Object?> preview,
  ) async {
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
    final claims = isExpense ? _request.forAmount(key.$5) : const <_Claim>[];
    if (isExpense && _request.ambiguous) return _countQuestion;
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
          : prior == key && (day == null || _localDay(original) == day)) {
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
    final action = matches[slot - 1];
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
    return ToolOk(_data(action.resultJson));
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

const _numbers = {
  'two': 2,
  'three': 3,
  'four': 4,
  'five': 5,
  'six': 6,
  'seven': 7,
  'eight': 8,
  'nine': 9,
  'ten': 10,
};
final _count = RegExp(
  r'\b(two|three|four|five|six|seven|eight|nine|ten|[2-9]|[1-9]\d+)\s+(?:identical |separate )?[a-z]+',
);
final _number = RegExp(r'\d+(?:,\d{3})*(?:\.\d+)?');
final _uncertain = RegExp(
  r'\b(maybe|perhaps|not sure|either|once or twice|one or two|shayad)\b|可能',
);
final _negative = RegExp(
  r"\b(don['’]t|do not|not|never|avoid|mat|nahi)\b|不要|别",
);
final _twice = RegExp(r'\b(twice|(?:do|2) baar|2 times)\b|[两二2]次');
final _perItem = RegExp(r'\b(each|apiece|identical|separate|separately)\b');
final _restatement = RegExp(
  r'^\s*(?:total\b|in total\b|altogether\b|overall\b|that is\b|合计|总计|共)',
);
final _separator = RegExp(r'\s+(?:and|aur)\s+|[;\n，、]|,\s+');

DateTime? _localDay(Map<String, Object?> entry) {
  final at = DateTime.tryParse(entry['at'].toString())?.toLocal();
  return at == null ? null : DateTime(at.year, at.month, at.day);
}

// A price may be repeated, but a named account or day reserves its share
// of the count. Replaying a WeChat call cannot consume an Alipay purchase.
class _Claim {
  const _Claim(
    this.price,
    this.description,
    this.currency,
    this.quantity,
    this.account,
    this.category,
    this.day,
  );
  final String price, description;
  final String? currency;
  final int quantity;
  final int? account, category;
  final DateTime? day;

  bool hasPrice(Money amount) {
    try {
      return Money.parse(price, amount.currency) == amount;
    } on FormatException {
      return false;
    }
  }

  bool accepts(Map<String, Object?> entry) =>
      (currency == null || _purchase(entry)?.$5.currency == currency) &&
      (account == null || entry['account_id'] == account) &&
      (category == null || entry['category_id'] == category) &&
      (day == null || _localDay(entry) == day);
}

final _date = RegExp(r'\b(?:yesterday|today|\d{4}-\d{2}-\d{2})\b');
final _total = RegExp(r'\btotal\b');

// Parse the user's clauses once per turn, independently of tool order.
// A comma before a unit price is punctuation, not a second purchase.
class _EntryRequest {
  final claims = <_Claim>[];
  final _income = <_Claim>[];
  bool hasOtherAmounts = false;
  bool ambiguous = false;

  _EntryRequest(ChatMessage user, AgentContext context) {
    final anchor = user.createdAt.toLocal();
    // Classify the clause before counting possible purchases. Neither a
    // transfer's two accounts nor a balance belongs to an expense.
    final parts = <String>[];
    for (final part in user.text.toLowerCase().split(_separator)) {
      final info =
          mentionsTerm(part, 'balance') || mentionsTerm(part, 'transfer');
      if ((info || mentionsTerm(part, 'income')) && _number.hasMatch(part)) {
        hasOtherAmounts = true;
      }
      if (!info) parts.add(part);
    }
    final expenseText = parts
        .where((p) => !mentionsTerm(p, 'income'))
        .join(' ');
    final accounts = context.accounts
        .where((a) => mentionsTerm(expenseText, a.name.toLowerCase()))
        .toList();
    final categories = context.categories
        .where(
          (c) =>
              c.kind == 'expense' &&
              mentionsTerm(expenseText, c.name.toLowerCase()),
        )
        .toList();
    for (var i = 0; i < parts.length; i++) {
      var clause = parts[i].trim();
      if (_restatement.hasMatch(clause)) continue;
      final isIncome = mentionsTerm(clause, 'income');
      final count = _count.firstMatch(clause);
      if (count != null &&
          i + 1 < parts.length &&
          !mentionsTerm(parts[i + 1], 'income') &&
          _perItem.hasMatch(parts[i + 1]) &&
          !_number.hasMatch(clause.substring(count.end))) {
        clause = '$clause ${parts[++i]}';
      }
      final twice = _twice.hasMatch(clause);
      if (_uncertain.hasMatch(clause) &&
          (twice || count != null || clause.contains(' or '))) {
        ambiguous = true;
        return;
      }
      if (_negative.hasMatch(clause)) continue;
      final dates = _date.allMatches(clause).toList();
      final undated = clause.replaceAll(_date, ' ');
      final prices = _number.allMatches(undated).toList();
      if (prices.isEmpty) continue;
      final day = switch (dates.firstOrNull?[0]) {
        'today' => DateTime(anchor.year, anchor.month, anchor.day),
        'yesterday' => DateTime(anchor.year, anchor.month, anchor.day - 1),
        final String iso => DateTime.tryParse(iso),
        _ => null,
      };
      final price = prices.last;
      final currencies = mentionedCurrencies(clause).toList();
      // A bare leading quantity ("2 coffees") is not evidence of a price.
      if (prices.length == 1 &&
          price.start == 0 &&
          currencies.isEmpty &&
          count?.start == 0 &&
          !_perItem.hasMatch(clause) &&
          !twice) {
        continue;
      }
      if (currencies.length > 1) {
        ambiguous = true;
        return;
      }
      final currency = currencies.firstOrNull;
      var quantity = 1;
      if (!_total.hasMatch(clause)) {
        if (twice) {
          quantity = 2;
        } else if (count != null &&
            count.start < price.start &&
            _perItem.hasMatch(clause)) {
          final raw = count[1]!;
          quantity = _numbers[raw] ?? int.tryParse(raw) ?? 1;
        }
      }
      final named = (isIncome ? context.accounts : accounts)
          .where((a) => mentionsTerm(clause, a.name.toLowerCase()))
          .toList();
      if (isIncome) {
        if (prices.length == 1 &&
            named.length <= 1 &&
            dates.length <= 1 &&
            quantity == 1) {
          _income.add(
            _Claim(
              price[0]!,
              clause,
              currency,
              1,
              named.firstOrNull?.id,
              null,
              day,
            ),
          );
        }
        continue;
      }
      final kinds = categories
          .where((c) => mentionsTerm(clause, c.name.toLowerCase()))
          .toList();
      if (dates.length > 1 || named.length > 1 || kinds.length > 1) {
        ambiguous = true;
        return;
      }
      // A shared unit price can be followed by a list of accounts.
      final splitAccounts =
          quantity > 1 &&
          named.isEmpty &&
          accounts.length == quantity &&
          i + 1 < parts.length &&
          parts.skip(i + 1).every((p) => !_number.hasMatch(p));
      final Iterable<int?> targets = splitAccounts
          ? accounts.map((a) => a.id)
          : [named.firstOrNull?.id];
      for (final target in targets) {
        claims.add(
          _Claim(
            price[0]!,
            clause.replaceAll(_number, '').trim(),
            currency,
            splitAccounts ? 1 : quantity,
            target,
            kinds.firstOrNull?.id,
            day,
          ),
        );
      }
    }
  }

  List<_Claim> forAmount(Money amount) =>
      claims.where((claim) => claim.hasPrice(amount)).toList();

  bool hasSingleIncome(Money amount, Map<String, Object?> preview) =>
      !ambiguous &&
      _income.length == 1 &&
      _income.single.hasPrice(amount) &&
      _income.single.accepts(preview);
}
