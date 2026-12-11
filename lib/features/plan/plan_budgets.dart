import 'package:decimal/decimal.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../core/money/money.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/amount_text.dart';
import '../../ui/widgets/category_icons.dart';
import '../budgets/budget_limit_service.dart';

class PlanBudgets extends StatelessWidget {
  const PlanBudgets({
    super.key,
    required this.month,
    required this.current,
    required this.status,
    required this.onMonth,
    required this.onEditOverall,
    required this.onEditCategory,
  });

  final DateTime month;
  final bool current;
  final AsyncValue<MonthlyBudgetStatus> status;
  final ValueChanged<int> onMonth;
  final VoidCallback? onEditOverall;
  final ValueChanged<BudgetStatus>? onEditCategory;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final result = status.value;
    final overall = result?.overall;
    final limit = overall?.limit;
    final remaining = overall?.remaining;
    final caret = PhosphorIcon(
      PhosphorIconsRegular.caretRight,
      color: colors.muted,
      size: 16,
    );
    final muted = theme.textTheme.bodyMedium?.copyWith(color: colors.muted);
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
      sliver: SliverList.list(
        children: [
          Row(
            children: [
              IconButton(
                tooltip: 'Previous month',
                onPressed: () => onMonth(-1),
                icon: PhosphorIcon(
                  PhosphorIconsRegular.caretLeft,
                  color: colors.ink,
                ),
              ),
              Expanded(
                child: Text(
                  DateFormat('MMMM y').format(month),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              IconButton(
                tooltip: 'Next month',
                onPressed: current ? null : () => onMonth(1),
                icon: PhosphorIcon(
                  PhosphorIconsRegular.caretRight,
                  color: current
                      ? colors.muted.withValues(alpha: .45)
                      : colors.ink,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (overall == null)
            Text(
              status.hasError ? 'Could not load budgets.' : 'Loading budgets…',
            )
          else ...[
            Text(
              overall.unconvertedCount == 0
                  ? 'Spent in ${DateFormat('MMMM').format(month)}'
                  : 'Known spending in ${DateFormat('MMMM').format(month)}',
              style: muted,
            ),
            AmountText(overall.spent, size: 44, hero: false),
            ListTile(
              key: const ValueKey('plan-overall-limit'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                limit == null ? 'No overall limit' : 'Monthly spending limit',
              ),
              trailing: limit == null
                  ? null
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AmountText(limit, size: 18, hero: false),
                        if (onEditOverall != null) ...[
                          const SizedBox(width: 8),
                          caret,
                        ],
                      ],
                    ),
              onTap: onEditOverall,
            ),
            _BudgetProgress(
              percentage: overall.percentage,
              excluded: overall.unconvertedCount,
              threshold: overall.highestReachedThreshold,
            ),
            if (remaining != null)
              Text(
                '${formatMoney(Money(remaining.minor.abs(), remaining.currency))}'
                '${remaining.minor < 0 ? ' over limit' : ' left'}',
                style: muted,
              ),
            const SizedBox(height: 22),
            Text('Category limits', style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            for (final budget in result!.categories)
              if (!current ||
                  !budget.category.archived ||
                  budget.spent.minor != 0 ||
                  budget.unconvertedCount != 0) ...[
                Divider(height: 1, color: colors.rule),
                ListTile(
                  key: ValueKey('plan-category-limit-${budget.category.id}'),
                  contentPadding: EdgeInsets.zero,
                  leading: PhosphorIcon(
                    categoryIcon(budget.category.iconKey),
                    color: colors.muted,
                  ),
                  title: Text(budget.category.name),
                  subtitle: Text(
                    '${formatMoney(budget.spent)} of ${formatMoney(budget.limit)}'
                    '${budget.unconvertedCount == 0 ? ' used' : ' known'}',
                    style: muted,
                  ),
                  trailing: onEditCategory == null || budget.category.archived
                      ? null
                      : caret,
                  onTap: onEditCategory == null || budget.category.archived
                      ? null
                      : () => onEditCategory!(budget),
                ),
                _BudgetProgress(
                  percentage: budget.percentage,
                  excluded: budget.unconvertedCount,
                  threshold: budget.highestReachedThreshold,
                ),
              ],
          ],
        ],
      ),
    );
  }
}

class _BudgetProgress extends StatelessWidget {
  const _BudgetProgress({
    required this.percentage,
    required this.excluded,
    required this.threshold,
  });

  final Decimal? percentage;
  final int excluded;
  final int? threshold;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final muted = theme.textTheme.bodySmall?.copyWith(color: colors.muted);
    final usage = percentage;
    if (excluded > 0) {
      return Text(
        '$excluded ${excluded == 1 ? 'entry excluded' : 'entries excluded'} because rates are missing.',
        style: muted,
      );
    }
    if (usage == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        LinearProgressIndicator(
          value: (usage.toDouble() / 100).clamp(0.0, 1.0),
          color: threshold == 100 ? colors.warning : colors.brass,
          backgroundColor: colors.rule,
          borderRadius: BorderRadius.circular(8),
          semanticsLabel: 'Budget used',
          semanticsValue: '$usage%',
        ),
        const SizedBox(height: 4),
        Text(
          threshold == null
              ? '$usage%'
              : '$usage% used, $threshold% level reached',
          style: muted,
        ),
      ],
    );
  }
}
