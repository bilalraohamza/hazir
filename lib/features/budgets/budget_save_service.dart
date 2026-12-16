import 'package:decimal/decimal.dart';
import 'package:intl/intl.dart';

import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../ledger/ledger_service.dart';
import '../upcoming/upcoming_service.dart';
import 'budget_limit_service.dart';
import 'budget_warning_levels.dart';

typedef _BudgetUsage = ({
  String? categoryName,
  Money spent,
  Money limit,
  Decimal percentage,
});

class BudgetCrossing {
  const BudgetCrossing._(
    this._scopes,
    this.month,
    this.threshold,
    this.message,
  );

  final List<_BudgetUsage> _scopes;
  final DateTime month;
  final int threshold;
  final String message;

  Map<String, Object?> toJson() => {
    'month': month.toIso8601String().substring(0, 7),
    'threshold': threshold,
    if (_scopes.singleOrNull case final scope?) ..._scopeJson(scope),
    'scopes': [for (final scope in _scopes) _scopeJson(scope)],
    'message': message,
  };

  static Map<String, Object?> _scopeJson(_BudgetUsage usage) => {
    'scope': usage.categoryName == null ? 'overall' : 'category',
    'category_name': ?usage.categoryName,
    'percentage': usage.percentage.toString(),
    'spent': formatMoney(usage.spent),
    'limit': formatMoney(usage.limit),
  };
}

class BudgetSaveResult<T> {
  const BudgetSaveResult(this.value, this.warning);

  final T value;
  final BudgetCrossing? warning;
}

/// Brackets the actual write in one transaction, using the Spending calculation.
class BudgetSaveService {
  BudgetSaveService(this._db, this._budgets, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final AppDatabase _db;
  final BudgetLimitService _budgets;
  final DateTime Function() _clock;

  // A single replacement increases usage only in its destination bucket.
  // Any former bucket can only lose the old expense.
  Future<BudgetSaveResult<T>> save<T>(
    TransactionDraft draft,
    Future<T> Function() write,
  ) => _capture(draft.kind, draft.categoryId, draft.at, write);

  Future<BudgetSaveResult<void>> restore(
    Transaction row,
    Future<void> Function() insert,
  ) => _capture(row.kind, row.categoryId, row.occurredAt, insert);

  Future<BudgetSaveResult<UpcomingOccurrence>> settle(
    UpcomingService upcoming,
    int id, {
    required int expectedRevision,
    Money? amount,
    required DateTime at,
  }) => _db.transaction(() async {
    final before = await upcoming.occurrence(id);
    Future<UpcomingOccurrence> post() => upcoming.settle(
      id,
      expectedRevision: expectedRevision,
      amount: amount,
      at: at,
    );
    if (before == null || before.status != 'pending') {
      return BudgetSaveResult(await post(), null);
    }
    return _capture(before.kind, before.categoryId, at, post);
  });

  Future<BudgetSaveResult<T>> _capture<T>(
    String kind,
    int? category,
    DateTime at,
    Future<T> Function() write,
  ) async {
    if (kind != 'expense') {
      return BudgetSaveResult(await write(), null);
    }

    return _db.transaction(() async {
      final date = at.toLocal();
      final month = DateTime(date.year, date.month);
      final before = await _usage(month, category);
      final value = await write();
      if (before.isEmpty) return BudgetSaveResult(value, null);
      final after = await _usage(month, category);
      final levels = await readBudgetWarningLevels(_db);
      List<_BudgetUsage> crossing(int level) {
        final boundary = Decimal.fromInt(level);
        return [
          for (final usage in after.entries)
            if (before[usage.key] case final prior?
                when prior.percentage < boundary &&
                    usage.value.percentage >= boundary)
              usage.value,
        ];
      }

      final crossed = levels.values.reversed
          .map((level) => (level: level, scopes: crossing(level)))
          .where((entry) => entry.scopes.isNotEmpty)
          .firstOrNull;
      if (crossed == null) return BudgetSaveResult(value, null);
      final now = _clock().toLocal();
      final label = now.year == month.year && now.month == month.month
          ? ''
          : ' for ${DateFormat('MMMM y', 'en_US').format(month)}';
      return BudgetSaveResult(
        value,
        BudgetCrossing._(
          crossed.scopes,
          month,
          crossed.level,
          '${crossed.scopes.map((scope) => scope.categoryName ?? 'Overall').join(' and ')} '
          '${crossed.scopes.length == 1 ? 'budget' : 'budgets'} reached ${crossed.level}%$label.',
        ),
      );
    });
  }

  Future<Map<int?, _BudgetUsage>> _usage(DateTime month, int? category) async {
    final overall = await _budgets.overallLimit(month) == null
        ? null
        : await _budgets.overallStatus(month);
    final status = category == null
        ? null
        : (await _budgets.status(month))
              .where((row) => row.category.id == category)
              .firstOrNull;
    return {
      if (overall case OverallBudgetStatus(
        limit: final limit?,
        spent: final spent,
        percentage: final percentage?,
      ))
        null: (
          categoryName: null,
          spent: spent,
          limit: limit,
          percentage: percentage,
        ),
      if (status case BudgetStatus(
        category: final item,
        spent: final spent,
        limit: final limit,
        percentage: final percentage?,
      ))
        item.id: (
          categoryName: item.name,
          spent: spent,
          limit: limit,
          percentage: percentage,
        ),
    };
  }
}
