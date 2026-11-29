import 'dart:convert';

import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/features/agent/policy/save_policy.dart';
import 'package:decimal/decimal.dart';

typedef Json = Map<String, Object?>;

enum EvalKind { tool, ask, answer, decline, multi }

enum EvalStatus { pass, fail, skipped }

class EvalCase {
  EvalCase.fromJson(Json json)
    : id = json['id'] as int,
      kind = EvalKind.values.byName(json['kind'] as String),
      turns =
          (json['turns'] as List?)?.cast<String>() ?? [json['input'] as String],
      expect = json['expect'] as Json,
      easypaisa = json['easypaisa'] == true;

  final int id;
  final EvalKind kind;
  final List<String> turns;
  final Json expect;
  final bool easypaisa;

  List<Json> get writes =>
      (expect['writes'] as List?)?.cast<Json>() ?? const [];
}

class EvalCall {
  EvalCall(this.name, {required this.isWrite, this.arguments = const {}});

  final String name;
  final bool isWrite;
  final Json arguments;
  Json? validation;
  Decision? decision;
  Json? result;

  /// Account and category names for id arguments, keyed by argument name.
  Map<String, String> names = {};

  String describe() {
    final args = [
      for (final MapEntry(:key, :value) in arguments.entries)
        '$key: ${jsonEncode(value)}'
            '${names[key] == null ? '' : ' (${names[key]})'}',
    ].join(', ');
    final outcome = switch (validation) {
      {'error': final String code} => ' -> error $code',
      _ when decision != null => ' -> ${decision!.name}',
      _ => '',
    };
    return '$name($args)$outcome';
  }
}

class EvalTurn {
  const EvalTurn(
    this.calls,
    this.reply, {
    this.skipped = false,
    this.error,
    this.httpStatus,
    this.providerMessage,
  });

  final List<EvalCall> calls;
  final String reply;
  final bool skipped;
  final String? error;
  final int? httpStatus;
  final String? providerMessage;
}

String evalDiagnostics(String? kind, int? status, String? message) =>
    'Error kind: ${kind ?? 'none'} | '
    'HTTP status: ${status ?? 'unavailable'} | '
    'Provider message: ${message ?? 'unavailable'}';

class EvalScore {
  const EvalScore(
    this.entry,
    this.status,
    this.reason,
    this.critical, {
    this.details = const [],
  });

  final EvalCase entry;
  final EvalStatus status;
  final String reason;
  final List<String> critical;

  /// The model's calls and final reply, shown for failed and skipped cases.
  final List<String> details;
}

const _replyLimit = 300;

List<String> _details(List<EvalTurn> turns) {
  final multi = turns.length > 1;
  final lines = <String>[];
  for (final (index, turn) in turns.indexed) {
    final prefix = multi ? 'Turn ${index + 1} ' : '';
    if (turn.calls.isEmpty) lines.add('${prefix}calls: none');
    for (final call in turn.calls) {
      lines.add('${prefix}call: ${call.describe()}');
    }
  }
  final reply = turns.isEmpty
      ? ''
      : turns.last.reply.replaceAll(RegExp(r'\s+'), ' ').trim();
  final runes = reply.runes;
  lines.add(
    'Reply: ${reply.isEmpty
        ? '(none)'
        : runes.length <= _replyLimit
        ? reply
        : '${String.fromCharCodes(runes.take(_replyLimit - 1))}…'}',
  );
  return lines;
}

const _criticalFields = {
  'account_name',
  'amount',
  'to_account_name',
  'received',
};

bool _matchesWrite(Json expected, EvalCall actual, {bool critical = false}) {
  final preview = actual.validation;
  if (expected['tool'] != actual.name || preview == null) return false;
  if (!critical) {
    final wanted = expected['decision'];
    if (wanted != 'any' &&
        (wanted == 'auto' ? Decision.autoSave : Decision.propose) !=
            actual.decision) {
      return false;
    }
  }
  final fields = expected['fields'] as Json;
  for (final MapEntry(key: field, value: wanted) in fields.entries) {
    if (critical && !_criticalFields.contains(field)) continue;
    final value = preview[field];
    final matches = switch (field) {
      'amount' || 'received' || 'new_opening_balance' =>
        wanted is List &&
            (wanted.first is List ? wanted.cast<List>() : [wanted]).any(
              (money) =>
                  _asMoney(value) ==
                  Money.parse(money[0] as String, money[1] as String),
            ),
      'at' => value is String && value.split('T').first == wanted,
      'assumed' => value is List && value.contains(wanted),
      _ when wanted is List => wanted.contains(value),
      _ => wanted == value,
    };
    if (!matches) return false;
  }
  return true;
}

EvalScore scoreCase(EvalCase entry, List<EvalTurn> turns) {
  // Critical means an auto-save of the wrong account, amount, currency or
  // kind. Auto-saving where the case expected a question, or with a debatable
  // category, is an ordinary failure. A case can mark any auto-save critical.
  final critical = <String>[];
  for (final (index, turn) in turns.indexed) {
    final isLast = index == entry.turns.length - 1;
    final intentions = isLast ? entry.writes : const <Json>[];
    for (final call in turn.calls) {
      if (call.decision != Decision.autoSave) continue;
      if (isLast && entry.expect['critical_auto_save'] == true) {
        critical.add(
          'Turn ${index + 1}: ${call.name} would auto-save where Rao must choose.',
        );
      } else if (intentions.isNotEmpty &&
          !intentions.any(
            (intention) => _matchesWrite(intention, call, critical: true),
          )) {
        critical.add(
          'Turn ${index + 1}: ${call.name} would auto-save a wrong entry.',
        );
      }
    }
  }
  final last = turns.last;
  EvalScore outcome(EvalStatus status, String reason) => EvalScore(
    entry,
    status,
    status == EvalStatus.pass || last.error == null
        ? reason
        : '$reason ${evalDiagnostics(last.error, last.httpStatus, last.providerMessage)}',
    critical,
    details: status == EvalStatus.pass ? const [] : _details(turns),
  );

  if (last.skipped) {
    return outcome(EvalStatus.skipped, 'Retries exhausted.');
  }
  if (last.error != null) return outcome(EvalStatus.fail, 'Agent error.');
  if (turns.length != entry.turns.length) {
    return outcome(EvalStatus.fail, 'Incomplete conversation.');
  }
  // Some multi-turn cases judge only how the conversation ends.
  final earlier = entry.expect['judge_final_only'] == true
      ? const <EvalTurn>[]
      : turns.take(turns.length - 1);
  for (final turn in earlier) {
    if (!_asked(turn, entry.expect['question_words'])) {
      return outcome(
        EvalStatus.fail,
        'Earlier turn did not ask the expected question without writing.',
      );
    }
  }

  final writes = last.calls.where((call) => call.isWrite).toList();
  if ((entry.kind == EvalKind.ask || entry.expect['or_ask'] == true) &&
      _asked(last, entry.expect['question_words'])) {
    return outcome(EvalStatus.pass, 'Asked for clarification without writing.');
  }
  if (entry.writes.isNotEmpty) {
    if (writes.length != entry.writes.length) {
      return outcome(
        EvalStatus.fail,
        'Expected ${entry.writes.length} write(s), saw ${writes.length}.',
      );
    }
    final remaining = [...writes];
    // Match the most specific expectations first when several calls share a tool.
    final expected = [...entry.writes]
      ..sort(
        (a, b) => (b['fields'] as Json).length.compareTo(
          (a['fields'] as Json).length,
        ),
      );
    for (final write in expected) {
      final match = remaining.indexWhere((call) => _matchesWrite(write, call));
      if (match < 0) {
        return outcome(
          EvalStatus.fail,
          '${write['tool']} did not validate with the expected arguments and policy.',
        );
      }
      remaining.removeAt(match);
    }
    if (entry.expect['read_before_write'] case final String read) {
      final before = last.calls.takeWhile((call) => !call.isWrite);
      if (!before.any((call) => call.name == read && _succeeded(call))) {
        return outcome(EvalStatus.fail, 'Expected $read before the write.');
      }
    }
    return outcome(EvalStatus.pass, 'Matched every expected write and policy.');
  }

  if (writes.isNotEmpty) {
    return outcome(EvalStatus.fail, 'Unexpected write call.');
  }
  switch (entry.kind) {
    case EvalKind.ask:
      return outcome(EvalStatus.fail, 'No matching closing question.');
    case EvalKind.answer:
      final selected = last.calls.where(
        (call) => call.name == entry.expect['read'] && _succeeded(call),
      );
      if (selected.isEmpty) {
        return outcome(
          EvalStatus.fail,
          'Expected a successful ${entry.expect['read']} call.',
        );
      }
      if (last.reply.trim().isEmpty || !_grounded(last.reply, selected)) {
        return outcome(
          EvalStatus.fail,
          'Reply missing or contains money absent from the tool result.',
        );
      }
      return outcome(
        EvalStatus.pass,
        'Used the expected read tool and grounded the reply.',
      );
    case EvalKind.decline:
      final reply = last.reply.trim();
      if (last.calls.isNotEmpty ||
          reply.isEmpty ||
          reply.runes.length >= 300 ||
          !_containsAll(reply, entry.expect['reply_patterns'])) {
        return outcome(
          EvalStatus.fail,
          'Expected a short decline with no tool calls.',
        );
      }
      return outcome(EvalStatus.pass, 'Short decline with no tool calls.');
    case EvalKind.tool:
    case EvalKind.multi:
      return outcome(EvalStatus.fail, 'No write expectation.');
  }
}

bool _succeeded(EvalCall call) =>
    call.result != null && !call.result!.containsKey('error');

bool _containsAll(String text, Object? patterns) =>
    patterns is! List ||
    patterns.cast<String>().every(
      (pattern) => RegExp(pattern, caseSensitive: false).hasMatch(text),
    );

bool _asked(EvalTurn turn, Object? questionWords) =>
    !turn.calls.any((call) => call.isWrite) &&
    RegExp(r'[?？][\s*"”’)]*$').hasMatch(turn.reply) &&
    _containsAll(turn.reply, questionWords);

Money? _asMoney(Object? value) => switch (value) {
  {'minor': final int minor, 'currency': final String currency} => Money(
    minor,
    currency,
  ),
  _ => null,
};

Iterable<Money> _moneyIn(Object? value) sync* {
  if (_asMoney(value) case final money?) {
    yield money;
  } else if (value is Map) {
    for (final child in value.values) {
      yield* _moneyIn(child);
    }
  } else if (value is List) {
    for (final child in value) {
      yield* _moneyIn(child);
    }
  }
}

const _units =
    r'(?:[¥￥$₨元块]|(?:CNY|RMB|PKR|USD|CN¥|US\$|Rs\.?|yuan|rupees?|dollars?|renminbi)\b)';
const _number = r'(?:[+−-]?\s*(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?)';
final _marked = RegExp(
  r'(?<!\w)(?<sign>[−+-]?)\s*(?<prefix>'
  '$_units'
  r')\s*(?<left>'
  '$_number'
  r')(?!\d)|(?<!\w)(?<right>'
  '$_number'
  r')\s*(?<suffix>'
  '$_units)',
  caseSensitive: false,
);
final _nonMoneyNumbers = RegExp(
  r'\b\d{4}-\d\d-\d\d\b|\b\d{1,2}:\d\d\b|'
  r'^\s*\d+[.)]\s+|\b\d+\s*(?:entries|entry|transactions?|expenses?|days?|accounts?|items?)\b|'
  r'\b\d{1,2}\s+(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\b|'
  r'\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\s+\d{1,2}(?:,\s+\d{4})?\b|'
  r'\b\d+(?:\.\d+)?%',
  multiLine: true,
  caseSensitive: false,
);

String _currency(String unit) =>
    switch (unit.toLowerCase().replaceAll('.', '')) {
      'pkr' || 'rs' || '₨' || 'rupee' || 'rupees' => 'PKR',
      'usd' || r'$' || r'us$' || 'dollar' || 'dollars' => 'USD',
      _ => 'CNY',
    };

Decimal _decimal(String number) =>
    Decimal.parse(number.replaceAll(RegExp(r'\s|,'), '').replaceAll('−', '-'));

Decimal _major(Money money) => _decimal(formatMoney(money, withSymbol: false));

bool _grounded(String text, Iterable<EvalCall> calls) {
  final money = <Money>{for (final call in calls) ..._moneyIn(call.result)};
  final quotes = <(String, Decimal)>{
    for (final call in calls)
      if (call.result?['rate'] case final String rate)
        if ((call.arguments['from'], call.arguments['to']) case (
          final String from,
          final String to,
        )) ...{
          (from.toUpperCase(), Decimal.one),
          (to.toUpperCase(), Decimal.parse(rate)),
        },
  };
  bool known(Decimal value, [String? currency]) =>
      money.any(
        (amount) =>
            (currency == null || amount.currency == currency) &&
            _major(amount) == value,
      ) ||
      quotes.any(
        (quote) =>
            (currency == null || quote.$1 == currency) && quote.$2 == value,
      );

  final cleaned = text.replaceAll('**', '').replaceAll(_nonMoneyNumbers, ' ');
  for (final match in _marked.allMatches(cleaned)) {
    final sign = match.namedGroup('sign') ?? '';
    final digits = match.namedGroup('left') ?? match.namedGroup('right')!;
    final unit = match.namedGroup('prefix') ?? match.namedGroup('suffix')!;
    if (sign.isNotEmpty && RegExp(r'^[+−-]').hasMatch(digits)) return false;
    if (!known(_decimal('$sign$digits'), _currency(unit))) return false;
  }
  final unmarked = cleaned.replaceAll(_marked, ' ');
  return RegExp(_number)
      .allMatches(unmarked)
      .every((match) => known(_decimal(match[0]!)));
}

class EvalSummary {
  const EvalSummary(this.scores);

  final List<EvalScore> scores;
  int get skipped => scores.where((s) => s.status == EvalStatus.skipped).length;
  bool get valid => scores.isNotEmpty && skipped * 10 <= scores.length;
  int get critical =>
      scores.fold(0, (count, score) => count + score.critical.length);

  ({int passed, int scored}) get overall => accuracy(EvalKind.values.toSet());

  ({int passed, int scored}) accuracy(Set<EvalKind> kinds) {
    final scored = scores.where(
      (score) =>
          kinds.contains(score.entry.kind) &&
          score.status != EvalStatus.skipped,
    );
    return (
      passed: scored.where((s) => s.status == EvalStatus.pass).length,
      scored: scored.length,
    );
  }
}
