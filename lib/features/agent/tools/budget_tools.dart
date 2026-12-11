import 'package:intl/intl.dart';

import '../../../core/money/money.dart';
import '../../../data/db/app_database.dart';
import '../../budgets/budget_limit_service.dart';
import '../../budgets/budget_warning_levels.dart';
import 'tool_args.dart';
import 'tool_registry.dart';
import 'tool_spec.dart';
import 'write_tool.dart';

const budgetScopeClarification = ToolError(
  'budget_scope_clarification',
  'All expenses or a specific category?',
);

void registerBudgetTools(
  ToolRegistry registry,
  AppDatabase db,
  BudgetLimitService budgets, {
  DateTime Function()? clock,
}) {
  final now = clock ?? registry.clock;
  const category = 'Expense category ID. Omit for an overall budget.';
  const scope = 'overall for all expenses, or category with category_id.';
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
          'scope': {'type': 'string', 'description': scope},
          'month': {'type': 'string', 'description': period},
        },
      },
      run: (input) async {
        try {
          final args = WriteArgs(input, now);
          final month = _month(args);
          return await db.transaction(() async {
            final overall = _overallScope(args, required: false);
            final includeOverall =
                overall || !args.has('scope') && !args.has('category_id');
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
            final rows =
                (overall ? const <BudgetStatus>[] : await budgets.status(month))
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
              if (includeOverall)
                'overall': _overallJson(await budgets.overallStatus(month)),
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
      remove
          ? 'Remove a current-month limit for all expenses or a category. Ask if the scope is unclear.'
          : 'Set a limit for this month onward. Use explicit overall scope for all expenses or supply an active expense category ID. Ask if the scope is unclear.',
      {
        'category_id': category,
        'scope': scope,
        'month': period,
        if (!remove) 'amount': 'Positive budget limit as a decimal string.',
        if (!remove) 'currency': 'Budget currency code.',
      },
      (args) async {
        final assumed = args.input['assumed'];
        if (assumed is List && assumed.contains('scope')) {
          throw budgetScopeClarification;
        }
        final month = _month(args);
        final overall = _overallScope(args);
        final id = overall ? null : args.id('category_id');
        final Category? target;
        try {
          budgets.validateMonth(month);
          target = id == null ? null : await budgets.validateEdit(id, month);
        } on ArgumentError catch (error) {
          throw ToolError('invalid_budget_target', '${error.message}.');
        }
        final previous = overall
            ? await budgets.overallLimit(month)
            : (await budgets.status(month))
                  .where((row) => row.category.id == id)
                  .firstOrNull
                  ?.limit;
        final input = {...args.input};
        if (overall && !remove && input['currency'] == null) {
          final main = await (db.select(
            db.settings,
          )..where((row) => row.key.equals('mainCurrency'))).getSingle();
          input['currency'] = previous?.currency ?? main.value;
        }
        final limit = remove
            ? null
            : _checkedMoney(input, 'amount', 'currency');
        final name = target?.name ?? 'overall spending';
        final monthName = DateFormat('MMMM y', 'en_US').format(month);
        final summary = limit == null
            ? 'Remove the $name limit for $monthName onward'
            : 'Set the $name limit to ${moneyJson(limit)['formatted']} for $monthName onward';
        final details = {
          'scope': overall ? 'overall' : 'category',
          'scope_name': target?.name ?? 'All expenses',
          if (target != null) 'category_id': target.id,
          if (target != null) 'category_name': target.name,
          'month': _monthKey(month),
          'currency': limit?.currency ?? previous?.currency,
          'old_limit': previous == null ? null : moneyJson(previous),
          'limit': limit == null ? null : moneyJson(limit),
          'earlier_months_preserved': true,
          'summary': summary,
        };
        return WriteAction(summary, details, () async {
          if (id == null) {
            if (limit != null) {
              await budgets.setOverallLimit(month, limit);
            } else if (previous != null) {
              await budgets.removeOverallLimit(month);
            }
          } else if (limit != null) {
            await budgets.setLimit(id, month, limit);
          } else if (previous != null) {
            await budgets.removeLimit(id, month);
          }
          return ToolOk({...details, if (remove) 'removed': previous != null});
        });
      },
      required: [if (!remove) 'amount'],
      clock: now,
    );
  }
}

bool _overallScope(WriteArgs args, {bool required = true}) {
  final scope = args.optionalText('scope');
  final hasCategory = args.has('category_id');
  if (scope == 'overall' && !hasCategory) return true;
  if ((scope == null || scope == 'category') &&
      (hasCategory || !required && scope == null)) {
    return false;
  }
  throw const ToolError(
    'invalid_budget_scope',
    'Choose all expenses or specify one expense category.',
  );
}

Map<String, Object?> _overallJson(OverallBudgetStatus row) {
  final limit = row.limit;
  final remaining = row.remaining;
  return {
    'scope': 'overall',
    'scope_name': 'All expenses',
    'currency': row.spent.currency,
    'limit': limit == null ? null : moneyJson(limit),
    'known_spent': moneyJson(row.spent),
    'excluded_count': row.unconvertedCount,
    'percentage': row.percentage?.toString(),
    'highest_reached_threshold': row.highestReachedThreshold,
    'remaining': remaining == null ? null : moneyJson(remaining),
  };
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
  'remaining': row.unconvertedCount == 0
      ? moneyJson(Money(row.limit.minor - row.spent.minor, row.limit.currency))
      : null,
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
