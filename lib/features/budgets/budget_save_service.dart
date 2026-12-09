import 'package:decimal/decimal.dart';
import 'package:intl/intl.dart';

import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../ledger/ledger_service.dart';
import '../upcoming/upcoming_service.dart';
import 'budget_limit_service.dart';
import 'budget_warning_levels.dart';

class BudgetCrossing {
  const BudgetCrossing(this.status, this.month, this.threshold, this.message);

  final BudgetStatus status;
  final DateTime month;
  final int threshold;
  final String message;

  Map<String, Object?> toJson() => {
    'category_name': status.category.name,
    'month': month.toIso8601String().substring(0, 7),
    'threshold': threshold,
    'percentage': status.percentage.toString(),
    'spent': formatMoney(status.spent),
    'limit': formatMoney(status.limit),
    'message': message,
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
    if (kind != 'expense' || category == null) {
      return BudgetSaveResult(await write(), null);
    }

    return _db.transaction(() async {
      final date = at.toLocal();
      final month = DateTime(date.year, date.month);
      final before = await _status(month, category);
      final value = await write();
      if (before?.percentage == null) return BudgetSaveResult(value, null);
      final after = await _status(month, category);
      final percentage = after?.percentage;
      if (after == null || percentage == null) {
        return BudgetSaveResult(value, null);
      }
      final levels = await readBudgetWarningLevels(_db);
      final crossed = levels.values.reversed.where((level) {
        final boundary = Decimal.fromInt(level);
        return before!.percentage! < boundary && percentage >= boundary;
      }).firstOrNull;
      if (crossed == null) return BudgetSaveResult(value, null);
      final now = _clock().toLocal();
      final label = now.year == month.year && now.month == month.month
          ? ''
          : ' for ${DateFormat('MMMM y', 'en_US').format(month)}';
      return BudgetSaveResult(
        value,
        BudgetCrossing(
          after,
          month,
          crossed,
          '${after.category.name} budget reached $crossed%$label.',
        ),
      );
    });
  }

  Future<BudgetStatus?> _status(DateTime month, int category) async =>
      (await _budgets.status(month))
          .where((row) => row.category.id == category)
          .firstOrNull;
}
