import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../app/providers.dart';
import '../../core/money/money.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/amount_text.dart';
import '../../ui/widgets/add_entry_button.dart';
import '../../ui/widgets/brass_toggle.dart';
import '../../ui/widgets/tab_header.dart';
import '../../ui/widgets/category_icons.dart';
import '../../ui/widgets/local_month_observer.dart';
import '../budgets/budget_limit_service.dart';
import '../entry/entry_form_screen.dart';
import '../ledger/ledger_service.dart';
import 'category_entries_screen.dart';

enum _CashFlowView {
  spending('Spending', 'expense', 'Spent'),
  income('Income', 'income', 'Earned');

  const _CashFlowView(this.label, this.kind, this.headline);
  final String label;
  final String kind;
  final String headline;
}

final _categorySummary = StreamProvider.autoDispose
    .family<List<CategorySpend>, (_CashFlowView, DateTime)>((ref, query) {
      final ledger = ref.watch(ledgerServiceProvider);
      return query.$1 == _CashFlowView.income
          ? ledger.watchIncome(query.$2)
          : ledger.watchSpending(query.$2);
    });

class SpendingScreen extends ConsumerStatefulWidget {
  const SpendingScreen({super.key, this.clock});
  final DateTime Function()? clock;

  @override
  ConsumerState<SpendingScreen> createState() => _SpendingScreenState();
}

class _SpendingScreenState extends ConsumerState<SpendingScreen> {
  DateTime get now => (widget.clock ?? DateTime.now)().toLocal();
  late DateTime month;

  late final LocalMonthObserver _rollover;

  @override
  void initState() {
    super.initState();
    month = DateTime(now.year, now.month);
    _rollover = LocalMonthObserver(() => now, (previous, current) {
      if (month == previous) setState(() => month = current);
    });
  }

  @override
  void dispose() {
    _rollover.dispose();
    super.dispose();
  }

  _CashFlowView view = _CashFlowView.spending;

  AppColors get colors => Theme.of(context).extension<AppColors>()!;
  TextTheme get text => Theme.of(context).textTheme;
  TextStyle get muted => text.bodyMedium!.copyWith(color: colors.muted);
  String get monthLabel => DateFormat('MMMM y').format(month);

  void switchMonth(int delta) {
    setState(() => month = DateTime(month.year, month.month + delta));
  }

  void addEntry() {
    final today = now;
    final currentMonth = DateTime(today.year, today.month);
    final date = month.isBefore(currentMonth)
        ? DateTime(month.year, month.month + 1, 0, 12)
        : today;
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            EntryFormScreen(initialKind: view.kind, initialDate: date),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final today = now;
    final nextAllowed = month.isBefore(DateTime(today.year, today.month));
    final otherView = view == _CashFlowView.spending
        ? _CashFlowView.income
        : _CashFlowView.spending;
    final summary = ref.watch(_categorySummary((view, month)));
    final otherCategories = ref
        .watch(_categorySummary((otherView, month)))
        .value;
    final currency = ref.watch(mainCurrencyProvider);
    final budgets = ref.watch(budgetStatusProvider(month));
    final budgetRows = budgets.value ?? const <BudgetStatus>[];
    final waitingForBudgets =
        view == _CashFlowView.spending &&
        budgets.value == null &&
        !budgets.hasError;

    final categories = summary.value;
    final main = currency.value;
    final status = summary.hasError || currency.hasError
        ? 'Could not load ${view.name}.'
        : 'Loading ${view.name}…';

    return AddEntryScaffold(
      header: TabHeader(
        title: 'Cash flow',
        pinnedBottom: PreferredSize(
          preferredSize: const Size.fromHeight(104),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: 56,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 4, 18, 4),
                  child: BrassToggle(
                    options: [
                      for (final option in _CashFlowView.values)
                        (option.label, option),
                    ],
                    selected: view,
                    onChanged: (selected) => setState(() => view = selected),
                  ),
                ),
              ),
              SizedBox(
                height: 48,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: 'Previous month',
                        onPressed: () => switchMonth(-1),
                        icon: PhosphorIcon(
                          PhosphorIconsRegular.caretLeft,
                          color: colors.ink,
                          size: 18,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          monthLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: text.titleMedium,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Next month',
                        onPressed: nextAllowed ? () => switchMonth(1) : null,
                        icon: PhosphorIcon(
                          PhosphorIconsRegular.caretRight,
                          color: nextAllowed
                              ? colors.ink
                              : colors.muted.withValues(alpha: .45),
                          size: 18,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      onAdd: addEntry,
      // Keep the pinned header mounted, even when the new view is short.
      scrollKey: PageStorageKey(month),
      minimumScrollExtent: TabHeader.collapseExtent,
      slivers: [
        if (categories != null && main != null && !waitingForBudgets)
          content(
            view,
            categories,
            main,
            budgets: view == _CashFlowView.spending ? budgetRows : const [],
            budgetError: view == _CashFlowView.spending && budgets.hasError,
          )
        else if (otherCategories != null && main != null)
          content(
            otherView,
            otherCategories,
            main,
            budgets: otherView == _CashFlowView.spending
                ? budgetRows
                : const [],
            status: status,
          )
        else
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 18, 66),
              child: Text(status, style: muted),
            ),
          ),
        allEntriesLink(),
      ],
    );
  }

  Widget content(
    _CashFlowView contentView,
    List<CategorySpend> categories,
    String main, {
    List<BudgetStatus> budgets = const [],
    bool budgetError = false,
    String? status,
  }) {
    final isIncome = contentView == _CashFlowView.income;
    final summary = SpendingSummary(categories, mainCurrency: main);
    final total = summary.total;
    final excluded = summary.unconvertedCount;
    final byCategory = {
      for (final budget in budgets) budget.category.id: budget,
    };
    final spendingIds = {for (final row in categories) row.category?.id};
    final pastMonth = month.isBefore(DateTime(now.year, now.month));
    final rows = <Widget>[
      Text(
        '${contentView.headline} in ${DateFormat('MMMM').format(month)}',
        style: muted,
      ),
      const SizedBox(height: 5),
      Align(
        alignment: Alignment.centerLeft,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: AmountText(
            total,
            key: ValueKey('${contentView.name}-total'),
            color: isIncome ? colors.ink : null,
            size: 44,
            showDecimals: false,
          ),
        ),
      ),
      if (excluded > 0)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            isIncome
                ? (excluded == 1
                      ? '1 income entry is excluded from the total because its exchange rate is unavailable.'
                      : '$excluded income entries are excluded from the total because their exchange rates are unavailable.')
                : "$excluded entries in other currencies aren't included yet. They'll be added when exchange rates are available.",
            style: muted,
          ),
        ),
      const SizedBox(height: 18),
      if (budgetError) Text('Could not load budget limits.', style: muted),
      if (categories.isEmpty) empty(contentView),
      for (final category in categories)
        categoryRow(
          contentView,
          category,
          total,
          budget: byCategory[category.category?.id],
        ),
      for (final budget in budgets)
        if (!spendingIds.contains(budget.category.id) &&
            (!budget.category.archived || pastMonth))
          categoryRow(
            contentView,
            CategorySpend(budget.category, Money(0, main), 0, 0),
            total,
            budget: budget,
          ),
      if (isIncome)
        Padding(
          padding: const EdgeInsets.only(top: 14),
          child: Text(
            'Transfers between your own accounts and opening balances are never counted as income.',
            style: muted,
          ),
        ),
    ];

    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 20),
      sliver: SliverList.list(
        children: status == null
            ? rows
            : [
                Stack(
                  children: [
                    _reserveSpace(rows.first),
                    PositionedDirectional(
                      top: 0,
                      start: 0,
                      end: 0,
                      child: Text(
                        status,
                        style: muted,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                for (final row in rows.skip(1)) _reserveSpace(row),
              ],
      ),
    );
  }

  // Retain the outgoing view's extent while hiding its values and actions.
  Widget _reserveSpace(Widget child) =>
      IgnorePointer(child: Opacity(opacity: 0, child: child));

  Widget allEntriesLink() => SliverPadding(
    padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
    sliver: SliverToBoxAdapter(
      child: Column(
        children: [
          Divider(height: .7, thickness: .7, color: colors.rule),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('All entries'),
            subtitle: Text('Spending, income and transfers', style: muted),
            trailing: PhosphorIcon(
              PhosphorIconsRegular.caretRight,
              color: colors.muted,
              size: 14,
            ),
            onTap: () => context.push(
              '/entries?month=${DateFormat('yyyy-MM').format(month)}',
            ),
          ),
        ],
      ),
    ),
  );

  Widget empty(_CashFlowView contentView) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 34),
    child: Column(
      children: [
        PhosphorIcon(
          PhosphorIconsDuotone.receipt,
          size: 32,
          color: colors.muted,
          duotoneSecondaryColor: colors.muted,
          duotoneSecondaryOpacity: .2,
        ),
        const SizedBox(height: 10),
        Text(
          'No ${contentView.name} recorded in $monthLabel.',
          textAlign: TextAlign.center,
          style: muted,
        ),
        const SizedBox(height: 14),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colors.brass,
            foregroundColor: colors.onBrass,
          ),
          onPressed: addEntry,
          child: Text('Add ${contentView.kind}'),
        ),
      ],
    ),
  );

  Widget categoryRow(
    _CashFlowView contentView,
    CategorySpend item,
    Money total, {
    BudgetStatus? budget,
  }) => Column(
    key: ValueKey(
      '${contentView.name}-category-${item.category?.id ?? 'uncategorized'}',
    ),
    children: [
      InkWell(
        onTap: () => Navigator.of(context, rootNavigator: true).push(
          MaterialPageRoute<void>(
            builder: (_) => CategoryEntriesScreen(
              categoryId: item.category?.id,
              name: item.categoryName,
              kind: contentView.kind,
              month: month,
              clock: widget.clock,
            ),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 13),
          child: Row(
            children: [
              PhosphorIcon(
                categoryIcon(item.category?.iconKey ?? 'tag'),
                size: 24,
                color: colors.muted,
                duotoneSecondaryColor: colors.muted,
                duotoneSecondaryOpacity: .2,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(item.categoryName, style: text.titleSmall),
                              Text(
                                item.count == 1
                                    ? '1 entry'
                                    : '${item.count} entries',
                                style: text.bodySmall!.copyWith(
                                  color: colors.muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: AmountText(
                                item.total,
                                size: 16,
                                color: contentView == _CashFlowView.income
                                    ? colors.ink
                                    : null,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (item.count > 0) ...[
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: ColoredBox(
                          color: colors.rule,
                          child: SizedBox(
                            height: 4,
                            width: double.infinity,
                            child: FractionallySizedBox(
                              key: ValueKey(
                                '${contentView.name}-share-${item.category?.id ?? 'uncategorized'}',
                              ),
                              alignment: Alignment.centerLeft,
                              widthFactor: total.minor == 0
                                  ? 0
                                  : item.total.minor / total.minor,
                              child: ColoredBox(
                                color: colors.ink.withValues(alpha: .7),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (budget != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: _BudgetProgress(budget: budget),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PhosphorIcon(
                PhosphorIconsRegular.caretRight,
                color: colors.muted,
                size: 14,
              ),
            ],
          ),
        ),
      ),
      Divider(height: .7, thickness: .7, color: colors.rule),
    ],
  );
}

class _BudgetProgress extends StatelessWidget {
  const _BudgetProgress({required this.budget});

  final BudgetStatus budget;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final muted = theme.textTheme.bodySmall?.copyWith(color: colors.muted);
    final percentage = budget.percentage;
    final reached = budget.highestReachedThreshold;
    final excluded = budget.unconvertedCount;
    final amount =
        '${formatMoney(budget.spent)} of ${formatMoney(budget.limit)}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text('Budget', style: theme.textTheme.bodySmall)),
            if (percentage != null) Text('$percentage%', style: muted),
          ],
        ),
        const SizedBox(height: 3),
        Text(
          percentage == null ? '$amount counted' : '$amount used',
          style: muted,
        ),
        const SizedBox(height: 5),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: ColoredBox(
            color: colors.rule,
            child: SizedBox(
              width: double.infinity,
              height: 4,
              child: percentage == null
                  ? null
                  : FractionallySizedBox(
                      key: ValueKey(
                        'spending-budget-fill-${budget.category.id}',
                      ),
                      alignment: AlignmentDirectional.centerStart,
                      widthFactor: percentage
                          .shift(-2)
                          .toDouble()
                          .clamp(0.0, 1.0),
                      child: ColoredBox(color: colors.brass),
                    ),
            ),
          ),
        ),
        if (excluded > 0 || reached != null)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Text(
              excluded > 0
                  ? '$excluded ${excluded == 1 ? 'entry' : 'entries'} awaiting an exchange rate'
                  : '$reached% level reached',
              style: muted,
            ),
          ),
      ],
    );
  }
}
