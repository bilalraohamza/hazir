import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:drift/drift.dart';

import '../../core/money/convert.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../fx/fx_service.dart';
import 'ledger_errors.dart';

part 'ledger_queries.dart';

class TransactionDraft {
  const TransactionDraft({
    required this.kind,
    required this.accountId,
    required this.amount,
    this.categoryId,
    this.toAccountId,
    this.received,
    this.customRate,
    this.note,
    required this.at,
  });
  final String kind;
  final int accountId;
  final Money amount;
  final int? categoryId;
  final int? toAccountId;
  final Money? received;
  final Decimal? customRate;
  final String? note;
  final DateTime at;
}

class AccountBalance {
  const AccountBalance(this.account, this.balance);
  final Account account;
  final Money balance;
}

class WorthSummary {
  const WorthSummary(
    this.total,
    this.byCurrency,
    this.ratesMissing,
    this.ratesStale, {
    this.convertedByCurrency = const {},
    this.snapshotDay,
    this.missingCurrencies = const [],
    this.convertedTotal,
  });
  final Money? total;
  final Map<String, Money> byCurrency;
  final bool ratesMissing;
  final bool ratesStale;
  final Map<String, Money> convertedByCurrency;
  final String? snapshotDay;
  final List<String> missingCurrencies;
  final Money? convertedTotal;
}

class CategorySpend {
  const CategorySpend(
    this.category,
    this.total,
    this.count,
    this.unconvertedCount,
  );
  // Legacy entries have no category. Keep them separate from the real Other category.
  final Category? category;
  String get categoryName => category?.name ?? 'Uncategorized';
  final Money total;
  final int count;
  final int unconvertedCount;
}

class SpendingSummary {
  SpendingSummary(this.categories, {required String mainCurrency})
    : total = categories.fold(
        Money(0, categories.firstOrNull?.total.currency ?? mainCurrency),
        (sum, item) => sum + item.total,
      ),
      unconvertedCount = categories.fold(
        0,
        (sum, item) => sum + item.unconvertedCount,
      );

  final List<CategorySpend> categories;
  final Money total;
  final int unconvertedCount;
}

class LedgerService {
  LedgerService(this._db, this._fx, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;
  final AppDatabase _db;
  final FxService _fx;
  final DateTime Function() _clock;

  Future<int> addExpense({
    required int accountId,
    required Money amount,
    required int categoryId,
    String? note,
    DateTime? at,
  }) => _save(
    TransactionDraft(
      kind: 'expense',
      accountId: accountId,
      amount: amount,
      categoryId: categoryId,
      note: note,
      at: at ?? _clock(),
    ),
  );

  Future<int> addIncome({
    required int accountId,
    required Money amount,
    required int categoryId,
    String? note,
    DateTime? at,
  }) => _save(
    TransactionDraft(
      kind: 'income',
      accountId: accountId,
      amount: amount,
      categoryId: categoryId,
      note: note,
      at: at ?? _clock(),
    ),
  );

  Future<int> addTransfer({
    required int fromAccountId,
    required int toAccountId,
    required Money amount,
    Money? received,
    Decimal? customRate,
    String? note,
    DateTime? at,
  }) => _save(
    TransactionDraft(
      kind: 'transfer',
      accountId: fromAccountId,
      amount: amount,
      toAccountId: toAccountId,
      received: received,
      customRate: customRate,
      note: note,
      at: at ?? _clock(),
    ),
  );

  Future<void> replaceTransaction(int id, TransactionDraft draft) async {
    await _save(draft, id: id);
  }

  Future<void> deleteTransaction(int id) async {
    await (_db.delete(_db.transactions)..where((t) => t.id.equals(id))).go();
  }

  Future<Account> _account(int? id) async {
    final account = id == null
        ? null
        : await (_db.select(
            _db.accounts,
          )..where((a) => a.id.equals(id))).getSingleOrNull();
    if (account == null) {
      throw const LedgerException(
        'unknown_account',
        'Choose an existing account.',
      );
    }
    return account;
  }

  Future<Account> _activeAccount(int? id) async {
    final account = await _account(id);
    if (account.archived) {
      throw const LedgerException(
        'archived_account',
        'Choose an active account.',
      );
    }
    return account;
  }

  void _validateAmount(Money amount, String currency) {
    if (amount.currency != currency) {
      throw const LedgerException(
        'currency_mismatch',
        'The amount must use the account currency.',
      );
    }
    if (amount.minor <= 0) {
      throw const LedgerException(
        'non_positive_amount',
        'The amount must be greater than zero.',
      );
    }
  }

  Future<Money> _transferAmount(TransactionDraft draft) async {
    if (draft.categoryId != null) {
      throw const LedgerException(
        'wrong_category_kind',
        'Transfers cannot have a category.',
      );
    }
    if (draft.toAccountId == draft.accountId) {
      throw const LedgerException(
        'same_account',
        'Choose a different destination account.',
      );
    }
    final to = await _activeAccount(draft.toAccountId);
    if (draft.amount.currency == to.currency) return draft.amount;
    final received = draft.received;
    if (received != null) {
      _validateAmount(received, to.currency);
      return received;
    }
    final rate =
        draft.customRate ??
        await _fx.rate(draft.amount.currency, to.currency, on: draft.at);
    if (rate == null) {
      throw const LedgerException(
        'missing_to_amount',
        'Enter the received amount or an exchange rate.',
      );
    }
    if (rate <= Decimal.zero) {
      throw const LedgerException(
        'non_positive_amount',
        'The exchange rate must be greater than zero.',
      );
    }
    final converted = convert(draft.amount, rate, to.currency);
    _validateAmount(converted, to.currency);
    return converted;
  }

  Future<void> _validateCategory(TransactionDraft draft) async {
    if (draft.kind != 'expense' && draft.kind != 'income') {
      throw ArgumentError.value(draft.kind, 'kind', 'Unknown transaction kind');
    }
    final id = draft.categoryId;
    final category = id == null
        ? null
        : await (_db.select(
            _db.categories,
          )..where((c) => c.id.equals(id))).getSingleOrNull();
    if (category == null || category.archived) {
      throw const LedgerException(
        'unknown_category',
        'Choose an active category.',
      );
    }
    if (category.kind != draft.kind) {
      throw const LedgerException(
        'wrong_category_kind',
        'Choose a category for this transaction kind.',
      );
    }
  }

  Future<Money?> validateDraft(TransactionDraft draft) async {
    final account = await _activeAccount(draft.accountId);
    _validateAmount(draft.amount, account.currency);
    if (draft.kind == 'transfer') {
      return _transferAmount(draft);
    }
    await _validateCategory(draft);
    return null;
  }

  Future<int> _save(TransactionDraft draft, {int? id}) =>
      _db.transaction(() async {
        final received = await validateDraft(draft);
        final row = TransactionsCompanion(
          kind: Value(draft.kind),
          accountId: Value(draft.accountId),
          currency: Value(draft.amount.currency),
          amountMinor: Value(draft.amount.minor),
          categoryId: Value(draft.categoryId),
          toAccountId: Value(received == null ? null : draft.toAccountId),
          toCurrency: Value(received?.currency),
          toAmountMinor: Value(received?.minor),
          note: Value(draft.note),
          occurredAt: Value(draft.at),
          createdAt: id == null ? Value(_clock()) : const Value.absent(),
          fxDay: Value(await _fx.snapshotDayFor(draft.at)),
        );
        if (id == null) return _db.into(_db.transactions).insert(row);
        final changed = await (_db.update(
          _db.transactions,
        )..where((t) => t.id.equals(id))).write(row);
        if (changed == 0) {
          throw ArgumentError.value(id, 'id', 'Unknown transaction');
        }
        return id;
      });

  // Rerun all dependent reads in one SQLite snapshot after a committed change.
  Stream<T> _watch<T>(Future<T> Function() read) => _db
      .customSelect(
        'SELECT 1 AS ledger_update',
        readsFrom: {
          _db.transactions,
          _db.accounts,
          _db.settings,
          _db.fxSnapshots,
          _db.categories,
        },
      )
      .watch()
      .asyncMap((_) => read());

  static const _movements = '''
    WITH movements(account_id, currency, minor) AS (
      SELECT id, currency, opening_minor FROM accounts
      UNION ALL
      SELECT account_id, currency, CASE kind WHEN 'income' THEN amount_minor ELSE -amount_minor END
      FROM transactions
      UNION ALL
      SELECT to_account_id, to_currency, to_amount_minor FROM transactions WHERE kind = 'transfer'
    )
  ''';

  Stream<List<AccountBalance>> watchBalances() => _watch(balances);

  Future<List<AccountBalance>> balances() async {
    final rows = await _db.customSelect('''
      $_movements
      SELECT a.*, SUM(m.minor) AS balance FROM accounts a
      JOIN movements m ON m.account_id = a.id AND m.currency = a.currency
      GROUP BY a.id, a.currency ORDER BY a.sort_order, a.id
    ''').get();
    return [
      for (final row in rows)
        AccountBalance(
          _db.accounts.map(row.data),
          Money(row.read<int>('balance'), row.read<String>('currency')),
        ),
    ];
  }

  Future<String> mainCurrency() async => (await (_db.select(
    _db.settings,
  )..where((s) => s.key.equals('mainCurrency'))).getSingle()).value;

  Stream<WorthSummary> watchWorth() => _watch(() => worth());

  Future<WorthSummary> worth({List<int>? accountIds, DateTime? fxAt}) =>
      _db.transaction(() async {
        final main = await mainCurrency();
        final accountFilter = accountIds == null
            ? ''
            : 'WHERE account_id IN (SELECT value FROM json_each(?))';
        final rows = await _db
            .customSelect(
              '''
      $_movements
      , balances_by_account AS (
        SELECT account_id, currency, SUM(minor) AS balance FROM movements
        $accountFilter GROUP BY account_id, currency
      )
      SELECT currency, SUM(balance) AS balance, MAX(balance <> 0) AS has_nonzero
      FROM balances_by_account GROUP BY currency
    ''',
              variables: [
                if (accountIds != null)
                  Variable.withString(jsonEncode(accountIds)),
              ],
            )
            .get();
        final byCurrency = <String, Money>{};
        final converted = <String, Money>{};
        final snapshotDay = await (fxAt == null
            ? _fx.latestSnapshotDay()
            : _fx.snapshotDayFor(fxAt));
        var total = Money(0, main);
        final missingCurrencies = <String>[];
        for (final row in rows) {
          final currency = row.read<String>('currency');
          final amount = Money(row.read<int>('balance'), currency);
          byCurrency[currency] = amount;
          // Wealth uses the currency subtotal. A filtered affordability query
          // must also flag individually nonzero balances that cancel out.
          final needsRate =
              amount.minor != 0 ||
              (accountIds != null && row.read<int>('has_nonzero') != 0);
          if (currency == main || !needsRate) {
            final subtotal = Money(amount.minor, main);
            converted[currency] = subtotal;
            total += subtotal;
            continue;
          }
          final rate = snapshotDay == null
              ? null
              : await _fx.rateForDay(currency, main, snapshotDay);
          if (rate == null) {
            missingCurrencies.add(currency);
          } else {
            final subtotal = convert(amount, rate, main);
            converted[currency] = subtotal;
            total += subtotal;
          }
        }
        return WorthSummary(
          missingCurrencies.isEmpty ? total : null,
          byCurrency,
          missingCurrencies.isNotEmpty,
          await _fx.isStale(on: fxAt),
          convertedByCurrency: converted,
          snapshotDay: snapshotDay,
          missingCurrencies: missingCurrencies,
          convertedTotal: total,
        );
      });

  (DateTime, DateTime) _monthBounds(DateTime month) {
    final local = month.toLocal();
    return (
      DateTime(local.year, local.month),
      DateTime(local.year, local.month + 1),
    );
  }

  /// A null category here is the unassigned group, unlike an unfiltered search.
  Stream<List<Transaction>> watchCategoryEntries({
    required int? categoryId,
    required String kind,
    required DateTime month,
    int? accountId,
  }) {
    if (kind != 'expense' && kind != 'income') {
      throw ArgumentError.value(kind, 'kind');
    }
    final (from, to) = _monthBounds(month);
    return _watch(
      () => entries(
        categoryId: categoryId,
        uncategorizedOnly: categoryId == null,
        kind: kind,
        accountId: accountId,
        from: from,
        to: to,
      ),
    );
  }

  Stream<List<Transaction>> watchEntries({int? categoryId, DateTime? month}) {
    final (from, to) = month == null ? (null, null) : _monthBounds(month);
    return _watch(() => entries(categoryId: categoryId, from: from, to: to));
  }

  /// Bounds are inclusive at [from] and exclusive at [to].
  Future<List<Transaction>> entries({
    bool uncategorizedOnly = false,
    int? categoryId,
    int? accountId,
    String? kind,
    DateTime? from,
    DateTime? to,
    String? noteContains,
    int? limit,
  }) async {
    final entryKind = EntryKind.values.asNameMap()[kind];
    if (kind != null && entryKind == null) return const [];
    final scope = _entryScope(
      EntryFilter(
        accountId: accountId,
        categoryId: categoryId,
        kind: entryKind,
        from: from,
        to: to,
        noteContains: noteContains,
      ),
    );
    final rows = await _db
        .customSelect(
          '''
      SELECT t.* FROM transactions t
      WHERE ${scope.predicate}
      ${uncategorizedOnly ? 'AND t.category_id IS NULL' : ''}
      ORDER BY t.occurred_at DESC, t.id DESC
      ${limit == null ? '' : 'LIMIT ?'}
      ''',
          variables: [
            ...scope.variables,
            if (limit != null) Variable.withInt(limit),
          ],
        )
        .get();
    return [for (final row in rows) _db.transactions.map(row.data)];
  }

  /// All matching transaction IDs in one query, optionally intersected with
  /// a captured selection. A transfer contributes just one ID.
  Future<List<int>> entryIds(EntryFilter filter, {List<int>? withinIds}) async {
    final scope = _entryScope(filter, ids: withinIds);
    final rows = await _db.customSelect('''
      SELECT t.id FROM transactions t
      WHERE ${scope.predicate}
      ORDER BY t.occurred_at DESC, t.id DESC
      ''', variables: scope.variables).get();
    return rows.map((row) => row.read<int>('id')).toList();
  }

  Future<List<EntryRow>> entryRows(
    EntryFilter f, {
    int limit = 50,
    int offset = 0,
  }) async {
    RangeError.checkNotNegative(limit, 'limit');
    RangeError.checkNotNegative(offset, 'offset');
    final scope = _entryScope(f);
    final rows = await _db
        .customSelect(
          '''
      SELECT t.*, a.name AS account_name, a.archived AS account_archived,
             dest.name AS destination_name, dest.archived AS destination_archived,
             c.name AS category_name
      FROM transactions t
      JOIN accounts a ON a.id = t.account_id
      LEFT JOIN accounts dest ON dest.id = t.to_account_id
      LEFT JOIN categories c ON c.id = t.category_id
      WHERE ${scope.predicate}
      ORDER BY t.occurred_at DESC, t.id DESC
      LIMIT ? OFFSET ?
      ''',
          variables: [
            ...scope.variables,
            Variable.withInt(limit),
            Variable.withInt(offset),
          ],
        )
        .get();
    return rows.map((row) {
      final transaction = _db.transactions.map(row.data);
      final sent = Money(transaction.amountMinor, transaction.currency);
      final receivedMinor = transaction.toAmountMinor;
      final receivedCurrency = transaction.toCurrency;
      final received = receivedMinor == null || receivedCurrency == null
          ? null
          : Money(receivedMinor, receivedCurrency);
      final source = row.read<String>('account_name');
      final destination = row.readNullable<String>('destination_name');
      final transfer = transaction.kind == 'transfer';
      final direction = switch (transaction.kind) {
        'expense' => EntryDirection.out,
        'income' => EntryDirection.incoming,
        _ when f.accountId == null => EntryDirection.none,
        _ when transaction.accountId == f.accountId => EntryDirection.out,
        _ => EntryDirection.incoming,
      };
      final receiving = transfer && direction == EntryDirection.incoming;
      return EntryRow(
        transaction: transaction,
        accountName: source,
        toAccountName: transfer ? destination : null,
        categoryName: transfer
            ? null
            : row.readNullable<String>('category_name'),
        otherAccountName: transfer ? (receiving ? source : destination) : null,
        direction: direction,
        amount: receiving ? received ?? sent : sent,
        received:
            transfer &&
                f.accountId == null &&
                received?.currency != sent.currency
            ? received
            : null,
        locked:
            row.read<bool>('account_archived') ||
            (transfer &&
                (row.readNullable<bool>('destination_archived') ?? false)),
      );
    }).toList();
  }

  Stream<List<EntryRow>> watchEntryRows(EntryFilter f, {int limit = 50}) =>
      _watch(() => entryRows(f, limit: limit));

  Future<EntryTotals> entryTotals(EntryFilter f) => _entryTotals(f);

  /// When an account is supplied, intersect the selected IDs with its history.
  Future<EntryTotals> entryTotalsForIds(List<int> ids, {int? accountId}) =>
      _entryTotals(EntryFilter(accountId: accountId), ids: ids);

  Stream<EntryTotals> watchEntryTotalsForIds(List<int> ids, {int? accountId}) =>
      _watch(() => entryTotalsForIds(ids, accountId: accountId));

  Future<EntryTotals> _entryTotals(EntryFilter f, {List<int>? ids}) =>
      _db.transaction(() async {
        final main = await mainCurrency();
        final scope = _entryScope(f, ids: ids);
        final accountId = f.accountId;
        final rows = await _db
            .customSelect(
              '''
          WITH matching AS MATERIALIZED (
            SELECT t.* FROM transactions t WHERE ${scope.predicate}
          ), legs AS (
            ${_entryLegs(accountId)}
          ), grouped AS (
            SELECT side, currency, fx_day, amount_minor, COUNT(*) AS copies
            FROM legs GROUP BY side, currency, fx_day, amount_minor
          )
          SELECT total.matches, grouped.*
          FROM (SELECT COUNT(*) AS matches FROM matching) total
          LEFT JOIN grouped ON TRUE
          ''',
              variables: [
                ...scope.variables,
                if (accountId != null) ...[
                  Variable.withInt(accountId),
                  Variable.withInt(accountId),
                ],
              ],
            )
            .get();
        final into = _SideAccumulator(main);
        final out = _SideAccumulator(main);
        final rates = <(String, String), Decimal?>{};
        for (final row in rows) {
          final side = row.readNullable<String>('side');
          if (side == null) continue;
          final currency = row.read<String>('currency');
          final amount = Money(row.read<int>('amount_minor'), currency);
          final day = row.readNullable<String>('fx_day');
          Money? converted;
          if (currency == main) {
            converted = amount;
          } else if (day != null) {
            final key = (currency, day);
            if (!rates.containsKey(key)) {
              rates[key] = await _fx.rateForDay(currency, main, day);
            }
            final rate = rates[key];
            if (rate != null) converted = convert(amount, rate, main);
          }
          (side == 'in' ? into : out).add(
            amount,
            converted,
            row.read<int>('copies'),
          );
        }
        return EntryTotals(
          count: rows.first.read<int>('matches'),
          moneyIn: into.finish(),
          moneyOut: out.finish(),
        );
      });

  Stream<EntryTotals> watchEntryTotals(EntryFilter f) =>
      _watch(() => entryTotals(f));

  Future<({int accounts, int categories})> entryDistinct(EntryFilter f) async {
    final scope = _entryScope(f);
    final row = await _db.customSelect('''
      WITH matching AS MATERIALIZED (
        SELECT t.account_id, t.to_account_id, t.kind, t.category_id
        FROM transactions t WHERE ${scope.predicate}
      ), matching_accounts AS (
        SELECT account_id FROM matching
        UNION
        SELECT to_account_id FROM matching
        WHERE kind = 'transfer' AND to_account_id IS NOT NULL
      )
      SELECT (SELECT COUNT(*) FROM matching_accounts) AS accounts,
             COUNT(DISTINCT category_id) AS categories
      FROM matching
      ''', variables: scope.variables).getSingle();
    return (
      accounts: row.read<int>('accounts'),
      categories: row.read<int>('categories'),
    );
  }

  Stream<({int accounts, int categories})> watchEntryDistinct(EntryFilter f) =>
      _watch(() => entryDistinct(f));

  Future<AccountMonth> accountMonth(int accountId, DateTime month) =>
      _db.transaction(() async {
        final account = await _account(accountId);
        final (from, to) = _monthBounds(month);
        final scope = _entryScope(
          EntryFilter(accountId: accountId, from: from, to: to),
        );
        final row = await _db
            .customSelect(
              '''
          WITH matching AS (
            SELECT t.* FROM transactions t WHERE ${scope.predicate}
          ), legs AS (
            ${_entryLegs(accountId)}
          )
          SELECT COALESCE(SUM(CASE WHEN side = 'in' THEN amount_minor END), 0) AS money_in,
                 COALESCE(SUM(CASE WHEN side = 'out' THEN amount_minor END), 0) AS money_out
          FROM legs WHERE currency = ?
          ''',
              variables: [
                ...scope.variables,
                Variable.withInt(accountId),
                Variable.withInt(accountId),
                Variable.withString(account.currency),
              ],
            )
            .getSingle();
        return AccountMonth(
          moneyIn: Money(row.read<int>('money_in'), account.currency),
          moneyOut: Money(row.read<int>('money_out'), account.currency),
        );
      });

  Stream<AccountMonth> watchAccountMonth(int id, DateTime month) =>
      _watch(() => accountMonth(id, month));

  Stream<List<CategorySpend>> watchSpending(DateTime month) {
    final (start, end) = _monthBounds(month);
    return _watch(() async => (await spending(start, end)).categories);
  }

  Stream<List<CategorySpend>> watchIncome(DateTime month) {
    final (start, end) = _monthBounds(month);
    return _watch(() async => (await income(start, end)).categories);
  }

  /// Bounds are inclusive at [from] and exclusive at [to].
  Future<SpendingSummary> spending(
    DateTime from,
    DateTime to, {
    int? accountId,
    int? categoryId,
  }) => _categorySummary(
    EntryFilter(
      kind: EntryKind.expense,
      from: from,
      to: to,
      accountId: accountId,
      categoryId: categoryId,
    ),
  );

  /// Bounds are inclusive at [from] and exclusive at [to].
  Future<IncomeSummary> income(
    DateTime from,
    DateTime to, {
    int? accountId,
    int? categoryId,
  }) => _categorySummary(
    EntryFilter(
      kind: EntryKind.income,
      from: from,
      to: to,
      accountId: accountId,
      categoryId: categoryId,
    ),
  );

  /// Expense totals in the limit currency using each expense's local day.
  Future<({Money total, int unconvertedCount})> budgetSpending(
    DateTime from,
    DateTime to, {
    int? categoryId,
    required String currency,
    required Future<Decimal?> Function(String, String, String) rateForDay,
  }) => _db.transaction(() async {
    final rows = await _spendingRows(
      EntryFilter(
        kind: EntryKind.expense,
        from: from,
        to: to,
        categoryId: categoryId,
      ),
      target: currency,
      rateForDay: rateForDay,
      rateDay: "date(t.occurred_at, 'unixepoch', 'localtime')",
      groupByCategory: false,
    );
    final row = rows.single;
    return (
      total: Money(row.read<int>('total_minor'), currency),
      unconvertedCount: row.read<int>('unconverted'),
    );
  });

  Future<SpendingSummary> _categorySummary(EntryFilter filter) =>
      _db.transaction(() async {
        final currency = await mainCurrency();
        final rows = await _spendingRows(
          filter,
          target: currency,
          rateForDay: _fx.rateForDay,
          rateDay: 't.fx_day',
        );
        return SpendingSummary([
          for (final row in rows)
            CategorySpend(
              row.data['id'] == null ? null : _db.categories.map(row.data),
              Money(row.read<int>('total_minor'), currency),
              row.read<int>('entries'),
              row.read<int>('unconverted'),
            ),
        ], mainCurrency: currency);
      });

  Future<List<QueryRow>> _spendingRows(
    EntryFilter filter, {
    required String target,
    required Future<Decimal?> Function(String, String, String) rateForDay,
    required String rateDay,
    bool groupByCategory = true,
  }) async {
    final scope = _entryScope(filter);
    // Equal amounts with the same currency and day round identically. Convert
    // each distinct foreign amount once, then let SQL sum individual entries.
    final foreign = await _db
        .customSelect(
          '''
      SELECT DISTINCT t.currency, $rateDay AS rate_day, t.amount_minor
      FROM transactions t
      WHERE ${scope.predicate} AND t.currency <> ? AND $rateDay IS NOT NULL
    ''',
          variables: [...scope.variables, Variable.withString(target)],
        )
        .get();
    final rates = <(String, String), Decimal?>{};
    final conversions = <List<Object>>[];
    for (final row in foreign) {
      final currency = row.read<String>('currency');
      final day = row.read<String>('rate_day');
      final key = (currency, day);
      if (!rates.containsKey(key)) {
        rates[key] = await rateForDay(currency, target, day);
      }
      final rate = rates[key];
      if (rate == null) continue;
      final amount = Money(row.read<int>('amount_minor'), currency);
      conversions.add([
        currency,
        day,
        amount.minor,
        convert(amount, rate, target).minor,
      ]);
    }
    final aggregate = groupByCategory
        ? '''
      SELECT c.*, COALESCE(SUM(e.target_minor), 0) AS total_minor,
             COUNT(*) AS entries, COUNT(*) - COUNT(e.target_minor) AS unconverted
      FROM matching_categories e LEFT JOIN categories c ON c.id = e.category_id
      GROUP BY c.id ORDER BY total_minor DESC, c.id
      '''
        : '''
      SELECT COALESCE(SUM(target_minor), 0) AS total_minor,
             COUNT(*) - COUNT(target_minor) AS unconverted
      FROM matching_categories
      ''';
    return _db
        .customSelect(
          '''
      WITH conversions AS MATERIALIZED (
        SELECT value ->> 0 AS currency, value ->> 1 AS day,
               value ->> 2 AS original_minor, value ->> 3 AS converted_minor
        FROM json_each(?)
      ), matching_categories AS (
        SELECT t.category_id,
          CASE WHEN t.currency = ? THEN t.amount_minor ELSE x.converted_minor END AS target_minor
        FROM transactions t LEFT JOIN conversions x
          ON t.currency = x.currency AND $rateDay = x.day AND t.amount_minor = x.original_minor
        WHERE ${scope.predicate}
      )
      $aggregate
    ''',
          variables: [
            Variable.withString(jsonEncode(conversions)),
            Variable.withString(target),
            ...scope.variables,
          ],
        )
        .get();
  }
}
