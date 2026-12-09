import 'package:intl/intl.dart';

import '../../../core/money/money.dart';
import '../../../data/db/app_database.dart';
import '../../budgets/budget_limit_service.dart';
import '../../budgets/budget_warning_levels.dart';
import 'tool_args.dart';
import 'tool_registry.dart';
import 'tool_spec.dart';
import 'write_tool.dart';

void registerBudgetTools(
  ToolRegistry registry,
  AppDatabase db,
  BudgetLimitService budgets, {
  DateTime Function()? clock,
}) {
  final now = clock ?? registry.clock;
  const category = 'Expense category ID.';
  const period =
      'Local calendar month in YYYY-MM. Defaults to the current month.';
  registry.register(
    ToolSpec(
      name: 'get_budget_status',
      kind: ToolKind.read,
      description: 'Read effective expense limits, known spending, and warning levels for a local month.',
      parameters: {
        'type': 'object',
        'properties': {
          'category_id': {'type': 'integer', 'description': category},
          'month': {'type': 'string', 'description': period},
        },
      },
      run: (input) async {
        try {
          final args = WriteArgs(input, now);
          final month = _month(args);
          return await db.transaction(() async {
            final id = args.has('category_id') ? args.id('category_id') : null;
            Category? selected;
            if (id != null) {
              selected = await (db.select(
                db.categories,
              )..where((c) => c.id.equals(id))).getSingleOrNull();
              if (selected == null || selected.kind != 'expense') {
                throw const ToolError(
                  'unknown_category',
                  'Choose an expense category.',
                );
              }
            }
            final rows = (await budgets.status(month))
                .where(
                  (row) => id == null
                      ? (!row.category.archived ||
                            month != _month(WriteArgs({}, now)) ||
                            row.spent.minor != 0 ||
                            row.unconvertedCount != 0)
                      : row.category.id == id,
                )
                .toList();
            return ToolOk({
              'month': _monthKey(month),
              'warning_levels': (await readBudgetWarningLevels(db)).values,
              'budgets': [
                for (final row in rows) _budgetJson(row),
                if (rows.isEmpty && selected != null)
                  {
                    'category_id': selected.id,
                    'category_name': selected.name,
                    'limit': null,
                  },
              ],
            });
          });
        } on ToolError catch (error) {
          return error;
        }
      },
    ),
  );

  for (final remove in [false, true]) {
    registerWriteTool(
      registry,
      db,
      remove ? 'remove_budget_limit' : 'set_budget_limit',
      remove ? 'Remove a current expense limit until a new limit is set.' : 'Set a limit for an active expense category for this month and later months.',
      {
        'category_id': category,
        'month': period,
        if (!remove) 'amount': 'Positive budget limit as a decimal string.',
        if (!remove) 'currency': 'Budget currency code.',
      },
      (args) async {
        final month = _month(args);
        final id = args.id('category_id');
        final Category category;
        try {
          category = await budgets.validateEdit(id, month);
        } on ArgumentError catch (error) {
          throw ToolError('invalid_budget_target', '${error.message}.');
        }
        final previous = (await budgets.status(month))
            .where((row) => row.category.id == id)
            .firstOrNull
            ?.limit;
        final limit = remove
            ? null
            : _checkedMoney(args.input, 'amount', 'currency');
        final name = category.name;
        final monthName = DateFormat('MMMM y', 'en_US').format(month);
        final summary = limit == null
            ? 'Remove the $name limit for $monthName onward'
            : 'Set the $name limit to ${moneyJson(limit)['formatted']} for $monthName onward';
        final details = {
          'category_id': id,
          'category_name': name,
          'month': _monthKey(month),
          'old_limit': previous == null ? null : moneyJson(previous),
          'limit': limit == null ? null : moneyJson(limit),
          'earlier_months_preserved': true,
          'summary': summary,
        };
        return WriteAction(summary, details, () async {
          if (limit == null) {
            if (previous != null) await budgets.removeLimit(id, month);
          } else {
            await budgets.setLimit(id, month, limit);
          }
          return ToolOk({...details, if (remove) 'removed': previous != null});
        });
      },
      required: [
        'category_id',
        if (!remove) ...['amount', 'currency'],
      ],
      clock: now,
    );
  }
}

DateTime _month(WriteArgs args) {
  final supplied = args.optionalText('month');
  if (supplied == null) {
    final today = args.effectiveInputDate;
    return DateTime(today.year, today.month);
  }
  if (!RegExp(r'^[0-9]{4}-(0[1-9]|1[0-2])$').hasMatch(supplied)) {
    throw const ToolError('invalid_month', 'Use YYYY-MM for the budget month.');
  }
  return DateTime.parse('$supplied-01');
}

String _monthKey(DateTime month) => month.toIso8601String().substring(0, 7);

Map<String, Object?> _budgetJson(BudgetStatus row) => {
  'category_id': row.category.id,
  'category_name': row.category.name,
  'archived': row.category.archived,
  'limit': moneyJson(row.limit),
  'known_spent': moneyJson(row.spent),
  'excluded_count': row.unconvertedCount,
  'percentage': row.percentage?.toString(),
  'highest_reached_threshold': row.highestReachedThreshold,
};

Money _checkedMoney(
  Map<String, Object?> input,
  String amount,
  String currency,
) {
  final parsed = money(input, amount, currency);
  if (parsed is ToolError) throw parsed;
  return parsed as Money;
}
