import 'package:decimal/decimal.dart';
import 'package:drift/drift.dart';

import '../../core/money/currency.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../fx/fx_service.dart';
import '../ledger/ledger_service.dart';
import 'budget_warning_levels.dart';

class BudgetStatus {
  const BudgetStatus({
    required this.category,
    required this.limit,
    required this.spent,
    required this.unconvertedCount,
    required this.percentage,
    required this.highestReachedThreshold,
  });

  final Category category;
  final Money limit;
  final Money spent;
  final int unconvertedCount;

  /// Usage in percentage points, truncated to two decimals when complete.
  final Decimal? percentage;
  final int? highestReachedThreshold;
}

class OverallBudgetStatus {
  const OverallBudgetStatus({
    required this.limit,
    required this.spent,
    required this.unconvertedCount,
    required this.percentage,
    required this.highestReachedThreshold,
  });

  final Money? limit;
  final Money spent;
  final int unconvertedCount;
  final Decimal? percentage;
  final int? highestReachedThreshold;

  Money? get remaining => switch (limit) {
    final amount? when unconvertedCount == 0 => Money(
      amount.minor - spent.minor,
      amount.currency,
    ),
    _ => null,
  };
}

typedef MonthlyBudgetStatus = ({
  OverallBudgetStatus overall,
  List<BudgetStatus> categories,
});

class BudgetLimitService {
  BudgetLimitService(
    this._db,
    this._ledger,
    this._fx, {
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final AppDatabase _db;
  final LedgerService _ledger;
  final FxService _fx;
  final DateTime Function() _clock;

  Future<void> setOverallLimit(DateTime month, Money amount) async {
    _validateAmount(amount);
    await _writeOverall(month, amount);
  }

  Future<void> removeOverallLimit(DateTime month) => _writeOverall(month, null);

  Future<void> _writeOverall(DateTime month, Money? amount) =>
      _db.transaction(() async {
        validateMonth(month);
        await _db
            .into(_db.overallBudgetLimits)
            .insertOnConflictUpdate(
              OverallBudgetLimitsCompanion.insert(
                month: _dayKey(_monthStart(month)),
                amountMinor: Value(amount?.minor),
                currency: Value(amount?.currency),
              ),
            );
      });

  Future<Money?> overallLimit(DateTime month) async {
    final query = _db.select(_db.overallBudgetLimits)
      ..where(
        (row) => row.month.isSmallerOrEqualValue(_dayKey(_monthStart(month))),
      )
      ..orderBy([(row) => OrderingTerm.desc(row.month)])
      ..limit(1);
    final row = await query.getSingleOrNull();
    final amount = row?.amountMinor;
    return amount == null ? null : Money(amount, row!.currency!);
  }

  Future<OverallBudgetStatus> overallStatus(DateTime month) =>
      _db.transaction(() async {
        final limit = await overallLimit(month);
        final currency = limit?.currency ?? await _ledger.mainCurrency();
        final start = _monthStart(month);
        final summary = await _ledger.budgetSpending(
          start,
          DateTime(start.year, start.month + 1),
          currency: currency,
          rateForDay: _fx.rateForDay,
        );
        final percentage = limit != null && summary.unconvertedCount == 0
            ? _percentage(summary.total, limit)
            : null;
        final levels = await readBudgetWarningLevels(_db);
        return OverallBudgetStatus(
          limit: limit,
          spent: summary.total,
          unconvertedCount: summary.unconvertedCount,
          percentage: percentage,
          highestReachedThreshold: levels.highestReached(percentage),
        );
      });

  Future<MonthlyBudgetStatus> monthStatus(DateTime month) => _db.transaction(
    () async =>
        (overall: await overallStatus(month), categories: await status(month)),
  );

  Stream<MonthlyBudgetStatus> watchMonthStatus(DateTime month) => _db
      .customSelect(
        'SELECT 1 AS monthly_budget_status',
        readsFrom: {
          _db.overallBudgetLimits,
          _db.budgetLimits,
          _db.settings,
          _db.categories,
          _db.transactions,
          _db.fxSnapshots,
        },
      )
      .watch()
      .asyncMap((_) => monthStatus(month));

  Future<void> setLimit(int categoryId, DateTime month, Money amount) async {
    _validateAmount(amount);
    await _writeVersion(categoryId, month, amount);
  }

  void _validateAmount(Money amount) {
    if (amount.minor <= 0) {
      throw ArgumentError.value(
        amount.minor,
        'amount',
        'Enter a positive limit',
      );
    }
    currencyOf(amount.currency);
  }

  Future<void> removeLimit(int categoryId, DateTime month) =>
      _writeVersion(categoryId, month, null);

  Future<void> _writeVersion(int categoryId, DateTime month, Money? limit) =>
      _db.transaction(() async {
        await validateEdit(categoryId, month);
        final monthStart = _monthStart(month);
        await _db
            .into(_db.budgetLimits)
            .insertOnConflictUpdate(
              BudgetLimitsCompanion.insert(
                categoryId: categoryId,
                month: _dayKey(monthStart),
                amountMinor: Value(limit?.minor),
                currency: Value(limit?.currency),
              ),
            );
      });

  void validateMonth(DateTime month) {
    if (_monthStart(month) != _monthStart(_clock())) {
      throw ArgumentError.value(month, 'month', 'Use the current month');
    }
  }

  Future<Category> validateEdit(int categoryId, DateTime month) async {
    validateMonth(month);
    final category = await (_db.select(
      _db.categories,
    )..where((row) => row.id.equals(categoryId))).getSingleOrNull();
    if (category == null || category.kind != 'expense' || category.archived) {
      throw ArgumentError.value(
        categoryId,
        'categoryId',
        'Use an active expense category',
      );
    }
    return category;
  }

  Future<List<BudgetStatus>> status(DateTime month) =>
      _db.transaction(() async {
        final levels = await readBudgetWarningLevels(_db);
        final start = _monthStart(month);
        final end = DateTime(start.year, start.month + 1);
        final effective = await _db
            .customSelect(
              '''
      SELECT c.*, b.amount_minor, b.currency
      FROM budget_limits b JOIN categories c ON c.id = b.category_id
      WHERE b.month = (
        SELECT MAX(v.month)
        FROM budget_limits v
        WHERE v.category_id = b.category_id AND v.month <= ?
      )
        AND b.amount_minor IS NOT NULL
      ORDER BY b.category_id
      ''',
              variables: [Variable.withString(_dayKey(start))],
            )
            .get();

        final statuses = <BudgetStatus>[];
        for (final row in effective) {
          final category = _db.categories.map(row.data);
          final limit = Money(
            row.read<int>('amount_minor'),
            row.read<String>('currency'),
          );
          final summary = await _ledger.budgetSpending(
            start,
            end,
            categoryId: category.id,
            currency: limit.currency,
            rateForDay: _fx.rateForDay,
          );
          final percentage = summary.unconvertedCount == 0
              ? _percentage(summary.total, limit)
              : null;
          statuses.add(
            BudgetStatus(
              category: category,
              limit: limit,
              spent: summary.total,
              unconvertedCount: summary.unconvertedCount,
              percentage: percentage,
              highestReachedThreshold: levels.highestReached(percentage),
            ),
          );
        }
        return statuses;
      });

  Stream<List<BudgetStatus>> watchStatus(DateTime month) => _db
      .customSelect(
        // Drift shares streams by SQL and arguments, independently of readsFrom.
        'SELECT 1 AS category_budget_status',
        readsFrom: {
          _db.budgetLimits,
          _db.settings,
          _db.categories,
          _db.transactions,
          _db.fxSnapshots,
        },
      )
      .watch()
      .asyncMap((_) => status(month));

  static DateTime _monthStart(DateTime at) {
    final local = at.toLocal();
    return DateTime(local.year, local.month);
  }

  static String _dayKey(DateTime date) =>
      date.toIso8601String().split('T').first;

  // Truncation prevents a displayed percentage from reaching a threshold early.
  static Decimal _percentage(Money spent, Money limit) => Decimal.fromBigInt(
    (BigInt.from(spent.minor) * BigInt.from(10000)) ~/ BigInt.from(limit.minor),
  ).shift(-2);
}
