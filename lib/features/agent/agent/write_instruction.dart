import 'package:decimal/decimal.dart';
import 'package:intl/intl.dart';

import '../../../core/money/money.dart';
import '../chat/chat_repository.dart';
import 'ambiguous_accounts.dart';
import 'context_builder.dart';
import 'currency_evidence.dart';
import 'purchase_request.dart';

/// A tool is a suggestion. Bind it to one instruction, never to numbers
/// or account names copied from other messages in the provider context.
class WriteInstruction {
  WriteInstruction(this.user, this.context);
  final ChatMessage user;
  final AgentContext context;
  static final _separator = RegExp(
    r'\s+(?:and|then|aur|but|lekin)\s+|[;\n，、]|,\s+|[.!?]\s+',
  );
  static final _number = RegExp(r'\d+(?:,\d{3})*(?:\.\d+)?');
  static final _read = RegExp(
    r"^(?:please )?(?:show|list|tell|review|find|check|what|when|how|which|is|did|can i|could i|should|why|if|suppose|imagine|don['’]t|never|do not)\b|\b(?:whether|what if)\b",
  );
  static final _edit = RegExp(
    r'\b(?:edit|update|change|correct|adjust|make|move|reassign|reschedule)\b',
  );
  static final _plan = RegExp(
    r'\b(?:schedule[ds]?|upcoming|recurring|expected|due|remind|reminder|monthly bill|tomorrow|next week)\b',
  );
  static final _budget = RegExp(r'\b(?:budget[s]?|limit[s]?)\b');
  static final _income = RegExp(
    r'\b(?:income|salary|received|refund|earned|stipend|scholarship|paycheck)\b',
  );
  static final _expense = RegExp(
    r'\b(?:expenses?|purchases?|spent|paid|bought|lunch(?:es)?|dinner|snacks?|breakfast|coffees?|taxi|tickets?|fare|khana|burger|meal|tea|groceries|bills?|rent|shopping)\b|咖啡|午餐|支出',
  );
  static final _transfer = RegExp(r'\b(?:transfer|transferred|send|sent)\b');
  static final _remove = RegExp(r'\b(?:delete|remove|clear|cancel|stop)\b');
  static final _set = RegExp(
    r'\b(?:set|create|add|change|update|adjust|make|increase|decrease|reduce|raise|lower)\b',
  );
  late final _accounts = context.accounts.toList()
    ..sort((a, b) => b.name.length.compareTo(a.name.length));
  // A short label is only usable when it identifies one account.
  late final _names = {
    for (final a in _accounts) a.name.toLowerCase(): a.id,
    for (final a in _accounts)
      if (a.name.contains(' ') &&
          _accounts
                  .where(
                    (b) =>
                        b.name.toLowerCase().split(' ').first ==
                        a.name.toLowerCase().split(' ').first,
                  )
                  .length ==
              1 &&
          CurrencyEvidence(a.name.split(' ').first).codes.isEmpty &&
          a.name.toLowerCase().endsWith(' card'))
        a.name.toLowerCase().split(' ').first: a.id,
  };
  late final _pattern = _names.keys
      .map((name) => RegExp.escape(name).replaceAll(' ', r'\s+'))
      .join('|');
  late final _labels = RegExp(
    '(?<![\\p{L}\\d])(?:$_pattern)(?![\\p{L}\\d])',
    unicode: true,
  );

  String _mask(String text, List<int> ids) {
    if (_accounts.isEmpty) return text;
    return text.replaceAllMapped(_labels, (m) {
      final label = m[0]!.replaceAll(RegExp(r'\s+'), ' ');
      ids.add(_names[label]!);
      return ' @ ';
    });
  }

  // Evaluate the user's description against competing records too. A
  // provider-selected ID is never evidence for disambiguating a target.
  static final _calendar = RegExp(
    r"\b(?:\d{4}-\d\d-\d\d|today|tomorrow|yesterday|monday|tuesday|wednesday|thursday|friday|saturday|sunday|(?:january|february|march|april|may|june|july|august|september|october|november|december)\s+\d{1,2}(?:\s+\d{4})?)\b(?:['’]s)?",
  );
  static final _repeat = RegExp(
    r'\b(?:one[- ]time|once|weekly|monthly|yearly|annually|every (?:week|month|year))\b',
  );
  static String _frequency(String value) => switch (value) {
    'weekly' || 'every week' => 'weekly',
    'monthly' || 'every month' => 'monthly',
    'annually' || 'yearly' || 'every year' => 'yearly',
    _ => 'none',
  };

  static final _weekday = DateFormat('EEEE', 'en_US');
  static final _iso = DateFormat('yyyy-MM-dd', 'en_US');
  static final _monthDay = DateFormat('MMMM d', 'en_US');
  bool _onDay(String? day, DateTime date) {
    if (day == null) return true;
    final now = user.createdAt.toLocal();
    final offset = const {'yesterday': -1, 'today': 0, 'tomorrow': 1}[day];
    if (offset != null) {
      final requested = DateTime(now.year, now.month, now.day + offset);
      return date.year == requested.year &&
          date.month == requested.month &&
          date.day == requested.day;
    }
    if (day == _weekday.format(date).toLowerCase()) {
      return true;
    }
    if (day == _iso.format(date)) return true;
    final label = _monthDay.format(date).toLowerCase();
    return day == '$label ${date.year}' ||
        day == label && date.year == now.year;
  }

  static final _syntax = RegExp(
    r'\b(?:please|my|the|a|an|this|that|it|only|one|on|for|in|from|of|to|with|at|account|category|entry|expense|income|transfer|transaction|purchase|amount|note|payment|item|occurrence|upcoming|schedule|recurring|series|expected|due|bill|delete|remove|cancel|stop|skip|mark|pay|paid|receive|received|settle|add|create|set|edit|change|make|adjust|correct|update|move|reassign|reschedule|rmb|cny|usd|pkr|yuan)\b',
  );
  static List<String> _description(String subject) =>
      RegExp(r'[\p{L}\d]+', unicode: true)
          .allMatches(
            subject
                .replaceAll(_calendar, ' ')
                .replaceAll(_repeat, ' ')
                .replaceAll(_syntax, ' ')
                .replaceAll(_number, ' '),
          )
          .map((m) => m[0]!)
          .toList();

  bool _describes(List<String> words, String? note, int? category) {
    final label =
        context.categories
            .where((c) => c.id == category)
            .firstOrNull
            ?.name
            .toLowerCase() ??
        '';
    return words.every(
      (word) =>
          mentionsTerm((note ?? '').toLowerCase(), word) ||
          mentionsTerm(label, word),
    );
  }

  Future<bool> permits(
    ChatRepository chat,
    AgentContextBuilder db,
    String tool,
    Map<String, Object?> p,
  ) async {
    final text = purchaseInstruction(user.text.trim().toLowerCase());
    if (asksForInstructions(text) ||
        _read.hasMatch(text) ||
        user.deletedAt != null) {
      return false;
    }
    var source = text;
    // A scope reply is valid only for the immediately preceding question.
    if (tool.endsWith('_budget_limit') && !_budget.hasMatch(text)) {
      final history = await chat.historyBefore(user.id, 2);
      if (history.length != 2 ||
          history.first.role != 'user' ||
          history.last.role != 'assistant' ||
          history.last.turnId != history.first.id ||
          history.last.text != 'All expenses or a specific category?') {
        return false;
      }
      source = '${history.first.text.toLowerCase()} $text';
    }
    var reference = false;
    if ((tool == 'edit_entry' || tool == 'delete_entry') &&
        RegExp(r'\b(?:that|it|this|those)\b').hasMatch(text)) {
      reference = true;
      final previous = (await chat.historyBefore(
        user.id,
        8,
      )).where((m) => m.role == 'user').lastOrNull;
      if (previous == null) return false;
      final prior = (await chat.actionsForTurn(previous.id))
          .where((a) => a.transactionId != null || a.status == 'pending')
          .toList();
      if (prior.length != 1 ||
          prior.single.transactionId != p['entry_id'] ||
          !{'saved', 'confirmed'}.contains(prior.single.status)) {
        return false;
      }
    }
    for (final clause in source.split(_separator)) {
      if (await _matches(db, tool, p, clause.trim(), reference)) return true;
    }
    return false;
  }

  // Only compare provider overrides. The ledger still derives the other leg
  // for same-currency transfers and for explicitly requested conversions.
  bool _conversionMatches(
    String text,
    Map args,
    Map preview,
    List<String> numbers,
  ) {
    if (args.containsKey('amount') || numbers.length != 1) return false;
    final token = numbers.single;
    if (args.containsKey('rate')) {
      return !args.containsKey('received_amount') &&
          mentionsTerm(text, 'rate') &&
          Decimal.tryParse(token) == Decimal.tryParse(args['rate'].toString());
    }
    final received = preview['received'] as Map?;
    final code = received?['currency'];
    final currency = CurrencyEvidence(text);
    if (code is! String ||
        !mentionsTerm(text, 'received') ||
        currency.unsupported ||
        currency.codes.isNotEmpty && currency.single != code) {
      return false;
    }
    try {
      return Money.parse(token, code).minor == received?['minor'];
    } on FormatException {
      return false;
    }
  }

  Future<bool> _matches(
    AgentContextBuilder db,
    String tool,
    Map<String, Object?> p,
    String raw,
    bool reference,
  ) async {
    final ids = <int>[];
    final s = _mask(
      raw,
      ids,
    ).trim().replaceFirst(RegExp(r'^(?:can|could|would) you (?:please )?'), '');
    if (s.isEmpty ||
        _read.hasMatch(s) ||
        RegExp(r"\b(?:don['’]t|do not|never|avoid|nahi)\b|不要").hasMatch(s)) {
      return false;
    }
    final args = p['arguments'] as Map? ?? const {};
    final target = p['after'] is Map ? p['after'] as Map : p;
    final account =
        target['account_id'] ?? int.tryParse('${args['account_id']}');
    final category = target['category_id'];
    bool named(Object? name) =>
        name is String && mentionsTerm(raw, name.toLowerCase());
    final accounts = ids.toSet();
    final categoryIds = context.categories
        .where((c) => mentionsTerm(s, c.name.toLowerCase()))
        .map((c) => c.id)
        .toSet();
    final financial = s
        .replaceAll(_calendar, ' ')
        .replaceAll(
          RegExp(
            r'\b\d{4}-\d\d-\d\d\b|\b\d\d?:\d\d\b|(?:#|invoice |order )\d+',
          ),
          ' ',
        );
    final numbers = _number.allMatches(financial).map((m) => m[0]!).toList();
    bool matchesAmount({bool optional = false, bool transfer = false}) {
      final amount = args['amount'];
      final code =
          args['currency'] ??
          (target['amount'] as Map?)?['currency'] ??
          (p['new_opening_balance'] as Map?)?['currency'] ??
          p['currency'];
      if (amount == null) return optional && numbers.isEmpty;
      if (numbers.isEmpty) return optional;
      final currency = CurrencyEvidence(
        transfer
            ? financial
                  .split(RegExp(r'\b(?:receiving|received|receive|rate)\b'))
                  .first
            : financial,
      );
      if (currency.unsupported ||
          currency.codes.isNotEmpty && currency.single != code) {
        return false;
      }
      try {
        if (code is! String) return false;
        final expected = Money.parse(amount.toString(), code);
        if (!transfer) {
          return numbers.length == 1 &&
              Money.parse(numbers.first, code) == expected;
        }
        if (Money.parse(numbers.first, code) != expected) return false;
        final destination = financial.split(
          RegExp(r'\b(?:receiving|received|receive)\b'),
        );
        if (destination.length > 1) {
          final received = p['received'] as Map?;
          final toCode = received?['currency'];
          final tokens = CurrencyEvidence(destination.last);
          if (toCode is! String ||
              tokens.unsupported ||
              tokens.codes.isNotEmpty && tokens.single != toCode ||
              numbers.length != 2 ||
              Money.parse(numbers.last, toCode).minor != received?['minor']) {
            return false;
          }
        }
        return true;
      } on FormatException {
        return false;
      }
    }

    final accountOk =
        accounts.isEmpty || accounts.length == 1 && accounts.contains(account);
    final categoryOk = categoryIds.isEmpty || categoryIds.contains(category);
    bool priceMatches(int minor, String currency) {
      if (numbers.isEmpty) return true;
      final evidence = CurrencyEvidence(financial);
      if (numbers.length != 1 ||
          evidence.unsupported ||
          evidence.codes.isNotEmpty && evidence.single != currency) {
        return false;
      }
      try {
        return Money.parse(numbers.single, currency).minor == minor;
      } on FormatException {
        return false;
      }
    }

    final dates = _calendar
        .allMatches(s)
        .map((m) => m[0]!.replaceFirst(RegExp(r"['’]s$"), ''))
        .toSet();
    final repeats = _repeat.allMatches(s).map((m) => _frequency(m[0]!)).toSet();
    if ((tool.contains('upcoming') || tool.endsWith('_entry')) &&
        (dates.length > 1 || repeats.length > 1)) {
      return false;
    }
    final requestedDay = dates.firstOrNull;
    final frequency = repeats.firstOrNull;
    final dayOk =
        requestedDay == null ||
        target['due_day'] is String &&
            _onDay(requestedDay, DateTime.parse(target['due_day'] as String));
    final budget = _budget.hasMatch(s);
    final schedule = _plan.hasMatch(s) || frequency != null && !budget;
    final edit = _edit.hasMatch(s);
    final food = RegExp(r'\b(?:lunch(?:es)?|dinner|coffees?|breakfast)\b')
        .hasMatch(s);
    final travel = RegExp(r'\b(?:train ticket|taxi)\b').hasMatch(s);
    final old = p['old'] as Map? ?? p;
    final remove = _remove.hasMatch(s);
    final income = _income.hasMatch(s);
    final resolving = RegExp(r'^(?:please )?(?:skip|mark|settle|pay|receive)\b')
        .hasMatch(s);
    final replacement = s.split(RegExp(r'\bto\b')).skip(1).join(' ');
    final changingDate =
        mentionsTerm(s, 'reschedule') || _calendar.hasMatch(replacement);
    final transfer = _transfer.hasMatch(s);
    final config = RegExp(
      r'\b(?:threshold|opening|balance|currency|rename|archive|category|account)\b',
    ).hasMatch(s);
    switch (tool) {
      case 'set_budget_limit':
      case 'remove_budget_limit':
        final overall = RegExp(r'\b(?:overall|all expenses|total|entire)\b')
            .hasMatch(s);
        return budget &&
            !schedule &&
            (_set.hasMatch(s) || remove || numbers.isNotEmpty) &&
            remove == (tool == 'remove_budget_limit') &&
            (p['scope'] == 'overall'
                ? overall && categoryIds.isEmpty
                : !overall && categoryIds.contains(p['category_id'])) &&
            (remove || matchesAmount());
      case 'rename_account':
      case 'archive_account':
      case 'delete_account':
      case 'set_opening_balance':
        if (ids.isEmpty ||
            ids.first != account ||
            budget ||
            schedule && !s.contains('moving') ||
            RegExp(r'\b(?:entry|transaction|expense|category)\b').hasMatch(s)) {
          return false;
        }
        return switch (tool) {
          'rename_account' =>
            RegExp(r'\b(?:rename|name)\b').hasMatch(s) && named(p['new_name']),
          'archive_account' => RegExp(r'\b(?:archive|hide)\b').hasMatch(s),
          'delete_account' => RegExp(
            r'^(?:please )?delete\s+(?:(?:my|the|account)\s+)*@\s*(?:account\b\s*)?(?:[.!?]?$|after moving\b)',
          ).hasMatch(s),
          _ => mentionsTerm(s, 'opening') && matchesAmount(),
        };
      case 'create_category':
      case 'rename_category':
      case 'archive_category':
      case 'delete_category':
        if (budget ||
            schedule ||
            !named(p['category_name']) ||
            RegExp(r'\b(?:entry|transaction|account)\b').hasMatch(s)) {
          return false;
        }
        if (tool == 'delete_category' || tool == 'archive_category') {
          if (!mentionsTerm(s, 'category') &&
              RegExp(r'\b(?:expense|income|purchase|payment)\b').hasMatch(s)) {
            return false;
          }
          final subject = s.split(RegExp(r'\b(?:moving|move|into|to)\b')).first;
          final choices = context.categories.where(
            (c) =>
                mentionsTerm(subject, c.name.toLowerCase()) &&
                (!mentionsTerm(subject, 'income') || c.kind == 'income') &&
                (!mentionsTerm(subject, 'expense') || c.kind == 'expense'),
          );
          if (choices.map((c) => c.id).singleOrNull != p['category_id']) {
            return false;
          }
        }
        return switch (tool) {
          'create_category' => mentionsTerm(s, 'category') && _set.hasMatch(s),
          'rename_category' =>
            mentionsTerm(s, 'rename') && named(p['new_name']),
          'archive_category' => RegExp(r'\b(?:archive|hide)\b').hasMatch(s),
          _ =>
            mentionsTerm(s, 'delete') &&
                (p['move_to_category_id'] == null ||
                    categoryIds.contains(p['move_to_category_id'])),
        };
      case 'set_main_currency':
        return _set.hasMatch(s) &&
            mentionsTerm(s, 'currency') &&
            CurrencyEvidence(s).single == p['currency'];
      case 'set_large_amount_threshold':
        return (mentionsTerm(s, 'threshold') &&
                _set.hasMatch(s) &&
                matchesAmount()) ||
            (mentionsTerm(s, 'always ask') && args['amount'] == '0');
      case 'add_upcoming_item':
        final description = _description(s);
        return !resolving &&
            (!mentionsTerm(s, 'recurring') ||
                frequency != null && frequency != 'none') &&
            dayOk &&
            schedule &&
            !budget &&
            !edit &&
            !remove &&
            accountOk &&
            categoryOk &&
            (p['kind'] == 'income') == income &&
            p['repeat'] == (frequency ?? 'none') &&
            _describes(description, p['note'] as String?, category as int?) &&
            matchesAmount();
      case 'update_upcoming_item':
      case 'delete_upcoming_item':
      case 'mark_upcoming_paid':
      case 'skip_upcoming':
        final before = p['before'] as Map? ?? p;
        final rule = before['occurrence_id'] == null;
        final recurring = rule && before['repeat'] != 'none';
        final individual = RegExp(
          r'\b(?:occurrence|only tomorrow|this item|one item|one payment)\b',
        ).hasMatch(s);
        final series =
            RegExp(r'\b(?:series|schedule|recurring)\b').hasMatch(s) &&
            !individual;
        if (budget ||
            !accountOk ||
            rule && individual ||
            recurring && !series ||
            !rule && series) {
          return false;
        }
        final changing = tool == 'update_upcoming_item';
        final paying = tool == 'mark_upcoming_paid';
        if (changing) {
          if (!edit ||
              remove ||
              !dayOk ||
              !matchesAmount(optional: args['amount'] == null)) {
            return false;
          }
          final kindChanged = before['kind'] != target['kind'];
          if (kindChanged && !named(target['kind']) ||
              named('income') && target['kind'] != 'income' ||
              named('expense') && target['kind'] != 'expense' ||
              before['account_id'] != account && !accounts.contains(account) ||
              before['category_id'] != category &&
                  !kindChanged &&
                  !categoryIds.contains(category) ||
              before['due_day'] != target['due_day'] &&
                  (!changingDate || requestedDay == null) ||
              before['repeat'] != target['repeat'] && frequency == null ||
              before['note'] != target['note'] &&
                  !(mentionsTerm(s, 'note') && named(target['note']))) {
            return false;
          }
          if (mentionsTerm(s, 'only') &&
              mentionsTerm(s, 'amount') &&
              [
                'kind',
                'account_id',
                'category_id',
                'due_day',
                'repeat',
                'note',
              ].any((key) => before[key] != target[key])) {
            return false;
          }
        } else if (paying) {
          if (!RegExp(r'^(?:please )?(?:pay|mark|settle|receive)\b')
                  .hasMatch(s) ||
              RegExp(r'\b(?:pay|paid)\b').hasMatch(s) &&
                  before['kind'] != 'expense' ||
              RegExp(r'\breceive[d]?\b').hasMatch(s) &&
                  before['kind'] != 'income' ||
              !matchesAmount(optional: args['amount'] == null)) {
            return false;
          }
        } else if (tool == 'skip_upcoming') {
          if (!mentionsTerm(s, 'skip') || remove) return false;
        } else if (!remove ||
            !schedule && !individual ||
            mentionsTerm(s, 'stop') && !recurring) {
          return false;
        }
        if (frequency != null &&
            (changing ? target : before)['repeat'] != frequency) {
          return false;
        }
        final subject = changing ? s.split(RegExp(r'\bto\b')).first : s;
        final words = _description(subject);
        if (!schedule &&
            !individual &&
            words.isEmpty &&
            !paying &&
            !mentionsTerm(s, 'skip')) {
          return false;
        }
        bool matches(
          String? note,
          int categoryId,
          int accountId,
          String day,
          String kind,
          int minor,
          String currency,
        ) {
          return (changing && before['account_id'] != account ||
                  accounts.isEmpty ||
                  accounts.contains(accountId)) &&
              (changing || !named('income') || kind == 'income') &&
              (changing || !named('expense') || kind == 'expense') &&
              (changing && before['due_day'] != target['due_day'] ||
                  _onDay(requestedDay, DateTime.parse(day))) &&
              (changing || paying || priceMatches(minor, currency)) &&
              _describes(words, note, categoryId);
        }
        if (rule) {
          final rules = await db.activeRules();
          return rules
                  .where(
                    (r) =>
                        (frequency == null ||
                            changing && before['repeat'] != target['repeat'] ||
                            r.repeat.name == frequency) &&
                        matches(
                          r.note,
                          r.categoryId,
                          r.accountId,
                          r.anchorDay,
                          r.kind,
                          r.amountMinor,
                          r.currency,
                        ),
                  )
                  .map((r) => r.id)
                  .singleOrNull ==
              before['schedule_id'];
        }
        final items = await db.pendingItems();
        return items
                .where(
                  (r) => matches(
                    r.note,
                    r.categoryId,
                    r.accountId,
                    r.dueDay,
                    r.kind,
                    r.amountMinor,
                    r.currency,
                  ),
                )
                .map((r) => r.id)
                .singleOrNull ==
            before['occurrence_id'];
      case 'delete_entry':
      case 'edit_entry':
        final changing = tool == 'edit_entry';
        final clearing =
            changing &&
            mentionsTerm(s, 'note') &&
            RegExp(r'^(?:please )?(?:clear|remove)\b').hasMatch(s);
        if (changing && old['note'] != p['note']) {
          final next = p['note'];
          if (clearing) {
            if (next != null) return false;
          } else {
            final requested = RegExp(r'\bnote\s+to\s+(.+)$')
                .firstMatch(raw)?[1];
            if (requested == null ||
                next is! String ||
                next.trim().toLowerCase() != requested.trim()) {
              return false;
            }
          }
        }
        final conversion =
            changing &&
            (args.containsKey('rate') ||
                args.containsKey('received_amount') ||
                args.containsKey('received_currency'));
        if (budget ||
            schedule ||
            config ||
            (changing
                ? !clearing && (!edit || remove)
                : !mentionsTerm(s, 'delete'))) {
          return false;
        }
        if (changing && old['at'] != p['at']) {
          final previous = DateTime.parse(old['at'] as String).toLocal();
          final next = DateTime.parse(p['at'] as String).toLocal();
          if (mentionsTerm(replacement, 'next year')) {
            if (next !=
                DateTime(
                  previous.year + 1,
                  previous.month,
                  previous.day,
                  previous.hour,
                  previous.minute,
                  previous.second,
                )) {
              return false;
            }
          } else if (!changingDate ||
              requestedDay == null ||
              !_onDay(requestedDay, next)) {
            return false;
          }
        }
        if (changing &&
            (old['account_id'] != account && !accounts.contains(account) ||
                old['category_id'] != category &&
                    !categoryIds.contains(category) ||
                old['kind'] != p['kind'] && !named(p['kind']) ||
                old['to_account_id'] != p['to_account_id'] &&
                    !accounts.contains(p['to_account_id']) ||
                (conversion
                    ? old['kind'] != 'transfer' ||
                          !_conversionMatches(financial, args, p, numbers)
                    : !matchesAmount(optional: args['amount'] == null)))) {
          return false;
        }
        final subject = changing ? s.split(RegExp(r'\bto\b')).first : s;
        final words = _description(
          subject.replaceAll(RegExp(r'\b(?:clear|rate)\b'), ' '),
        );
        if (!reference &&
            !clearing &&
            !RegExp(
              r'\b(?:entry|transaction|expense|income|transfer|purchase)\b',
            ).hasMatch(subject) &&
            (words.isEmpty ||
                categoryIds.isNotEmpty && remove ||
                requestedDay == null && remove)) {
          return false;
        }
        final kind = [
          'expense',
          'income',
          'transfer',
        ].where((k) => mentionsTerm(subject, k)).firstOrNull;
        final candidates = await db.entryCandidates(
          id: reference ? p['entry_id'] as int : null,
          accountId: subject.contains('@') ? ids.first : null,
          kind: kind,
        );
        return candidates
                .where(
                  (row) =>
                      (changing && changingDate ||
                          _onDay(requestedDay, row.occurredAt.toLocal())) &&
                      (changing ||
                          priceMatches(row.amountMinor, row.currency)) &&
                      _describes(words, row.note, row.categoryId),
                )
                .map((row) => row.id)
                .singleOrNull ==
            p['entry_id'];
      case 'add_transfer':
        if (!transfer ||
            budget ||
            schedule ||
            edit ||
            remove ||
            !matchesAmount(transfer: true)) {
          return false;
        }
        final to = s.indexOf(RegExp(r'\bto\b'));
        final before = to < 0
            ? ids.length
            : '@'.allMatches(s.substring(0, to)).length;
        return ids.indexed.every(
          (pair) =>
              pair.$2 == p[pair.$1 < before ? 'account_id' : 'to_account_id'],
        );
      case 'add_income':
      case 'add_expense':
        if (resolving ||
            budget ||
            schedule ||
            transfer ||
            edit ||
            remove ||
            config &&
                (!RegExp(r'\b(?:record|add|log|spent|bought|paid)\b')
                        .hasMatch(s) ||
                    RegExp(
                      r'\b(?:opening|balance|threshold|currency|rename|archive|(?:add|create) (?:an? )?(?:account|category))\b',
                    ).hasMatch(s)) ||
            income != (tool == 'add_income')) {
          return false;
        }
        if (RegExp(r'\bfrom\s+(?!@|cash\b)').hasMatch(s) &&
            ids.isEmpty &&
            !mentionsTerm(s, 'from family')) {
          return false;
        }
        if (income) return accountOk && categoryOk && matchesAmount();
        // EntryReplay binds the price to the purchase claim, including
        // quantities, prohibited items, currency, dates and shared accounts.
        final money = p['amount'] as Map;
        final code = money['currency'] as String;
        if (ids.length == 1 && !accountOk ||
            food && p['category_name'] != 'Food' ||
            travel && p['category_name'] != 'Transport') {
          return false;
        }
        // Ignore values in non-purchase clauses, even if another clause permits
        // an expense. For ordinary purchases leave allocation to EntryReplay.
        if ((_budget.hasMatch(user.text.toLowerCase()) ||
                _plan.hasMatch(user.text.toLowerCase())) &&
            !numbers.any((n) {
              try {
                return Money.parse(n, code).minor == money['minor'];
              } on FormatException {
                return false;
              }
            })) {
          return false;
        }
        final pricedDescription =
            accountOk &&
            ids.length == 1 &&
            matchesAmount() &&
            CurrencyEvidence(financial).single == code &&
            _description(s).isNotEmpty &&
            !RegExp(
              r'\b(?:costs?|price|would|might|could|if|whether|suppose|planning|afford|remaining|worth|available|estimate|quote)\b',
            ).hasMatch(s);
        return pricedDescription ||
            _expense.hasMatch(s.replaceAll(_number, ' ')) ||
            categoryIds.isNotEmpty ||
            RegExp(r'\b(?:record|log|bought|spent|paid|purchased)\b')
                .hasMatch(s);
      default:
        return false;
    }
  }
}
