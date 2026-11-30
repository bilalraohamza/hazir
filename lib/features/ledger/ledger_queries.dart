part of 'ledger_service.dart';

enum EntryKind { expense, income, transfer }

enum EntryDirection { out, incoming, none }

class EntryFilter {
  const EntryFilter({
    this.accountId,
    this.categoryId,
    this.kind,
    this.from,
    this.to,
    this.noteContains,
  });

  final int? accountId;
  final int? categoryId;
  final EntryKind? kind;
  final DateTime? from;
  final DateTime? to;
  final String? noteContains;

  static const _unchanged = Object();

  EntryFilter copyWith({
    Object? accountId = _unchanged,
    Object? categoryId = _unchanged,
    Object? kind = _unchanged,
    Object? from = _unchanged,
    Object? to = _unchanged,
    Object? noteContains = _unchanged,
  }) => EntryFilter(
    accountId: identical(accountId, _unchanged)
        ? this.accountId
        : accountId as int?,
    categoryId: identical(categoryId, _unchanged)
        ? this.categoryId
        : categoryId as int?,
    kind: identical(kind, _unchanged) ? this.kind : kind as EntryKind?,
    from: identical(from, _unchanged) ? this.from : from as DateTime?,
    to: identical(to, _unchanged) ? this.to : to as DateTime?,
    noteContains: identical(noteContains, _unchanged)
        ? this.noteContains
        : noteContains as String?,
  );

  @override
  bool operator ==(Object other) =>
      other is EntryFilter &&
      accountId == other.accountId &&
      categoryId == other.categoryId &&
      kind == other.kind &&
      from == other.from &&
      to == other.to &&
      noteContains == other.noteContains;

  @override
  int get hashCode =>
      Object.hash(accountId, categoryId, kind, from, to, noteContains);
}

class EntryRow {
  const EntryRow({
    required this.transaction,
    required this.accountName,
    required this.toAccountName,
    required this.categoryName,
    required this.otherAccountName,
    required this.direction,
    required this.amount,
    required this.received,
    required this.locked,
  });

  final Transaction transaction;

  /// Names of the transaction's original source and destination.
  final String accountName;
  final String? toAccountName;

  final String? categoryName;
  final String? otherAccountName;
  final EntryDirection direction;
  final Money amount;
  final Money? received;
  final bool locked;
}

class SideTotal {
  SideTotal({
    required Map<String, Money> byCurrency,
    required this.convertedSum,
    required List<String> missingCurrencies,
  }) : byCurrency = Map.unmodifiable(byCurrency),
       missingCurrencies = List.unmodifiable(missingCurrencies);

  final Map<String, Money> byCurrency;
  final Money convertedSum;
  final List<String> missingCurrencies;

  bool get complete => missingCurrencies.isEmpty;
}

class EntryTotals {
  EntryTotals({
    required this.count,
    required this.moneyIn,
    required this.moneyOut,
  }) : missingCurrencies = List.unmodifiable(
         {...moneyIn.missingCurrencies, ...moneyOut.missingCurrencies}.toList()
           ..sort(),
       );

  final int count;
  final SideTotal moneyIn;
  final SideTotal moneyOut;
  final List<String> missingCurrencies;

  Money? get net => moneyIn.complete && moneyOut.complete
      ? moneyIn.convertedSum - moneyOut.convertedSum
      : null;
}

typedef IncomeSummary = SpendingSummary;

class AccountMonth {
  const AccountMonth({required this.moneyIn, required this.moneyOut});

  final Money moneyIn;
  final Money moneyOut;
}

typedef _EntryScope = ({String predicate, List<Variable> variables});

_EntryScope _entryScope(EntryFilter filter, {List<int>? ids}) {
  final accountId = filter.accountId;
  final categoryId = filter.categoryId;
  final kind = filter.kind;
  final from = filter.from;
  final to = filter.to;
  final note = filter.noteContains;
  final hasNote = note != null && note.isNotEmpty;
  final conditions = [
    if (accountId != null)
      "(t.account_id = ? OR (t.kind = 'transfer' AND t.to_account_id = ?))",
    if (categoryId != null) 't.category_id = ?',
    if (kind != null) 't.kind = ?',
    if (from != null) 't.occurred_at >= ?',
    if (to != null) 't.occurred_at < ?',
    // This is the literal, case-insensitive substring matcher used by
    // Drift's containsCase, including for % and _.
    if (hasNote) 'moor_contains(t.note, ?, 0)',
    if (ids != null) 't.id IN (SELECT value FROM json_each(?))',
  ];
  return (
    predicate: conditions.isEmpty ? '1' : conditions.join(' AND '),
    variables: [
      if (accountId != null) ...[
        Variable.withInt(accountId),
        Variable.withInt(accountId),
      ],
      if (categoryId != null) Variable.withInt(categoryId),
      if (kind != null) Variable.withString(kind.name),
      if (from != null) Variable.withDateTime(from),
      if (to != null) Variable.withDateTime(to),
      if (hasNote) Variable.withString(note),
      if (ids != null) Variable.withString(jsonEncode(ids)),
    ],
  );
}

// The matching CTE is scoped to this account when one is supplied, so no
// additional filter is needed on ordinary income and expense rows.
String _entryLegs(int? accountId) =>
    '''
  SELECT CASE WHEN kind = 'income' THEN 'in' ELSE 'out' END AS side,
         currency, fx_day, amount_minor
  FROM matching
  WHERE kind <> 'transfer'${accountId == null ? '' : ' OR account_id = ?'}
  ${accountId == null ? '' : """
  UNION ALL
  SELECT 'in',
         CASE WHEN to_amount_minor IS NOT NULL AND to_currency IS NOT NULL
           THEN to_currency ELSE currency END,
         fx_day,
         CASE WHEN to_amount_minor IS NOT NULL AND to_currency IS NOT NULL
           THEN to_amount_minor ELSE amount_minor END
  FROM matching
  WHERE kind = 'transfer' AND to_account_id = ?
  """}
''';

class _SideAccumulator {
  _SideAccumulator(String main) : converted = Money(0, main);

  final _byCurrency = <String, Money>{};
  final _missing = <String>{};
  Money converted;

  void add(Money amount, Money? inMain, int count) {
    final original = _repeated(amount, count);
    _byCurrency.update(
      amount.currency,
      (total) => total + original,
      ifAbsent: () => original,
    );
    if (inMain == null) {
      _missing.add(amount.currency);
    } else {
      converted += _repeated(inMain, count);
    }
  }

  SideTotal finish() => SideTotal(
    byCurrency: _byCurrency,
    convertedSum: converted,
    missingCurrencies: _missing.toList()..sort(),
  );
}

Money _repeated(Money amount, int count) {
  if (count == 1) return amount;
  final minor = BigInt.from(amount.minor) * BigInt.from(count);
  if (!minor.isValidInt) {
    throw RangeError('Amount exceeds the minor-unit range');
  }
  return Money(minor.toInt(), amount.currency);
}
