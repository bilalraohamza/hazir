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
  late DateTime month = DateUtils.dateOnly(DateTime(now.year, now.month));

  _CashFlowView view = _CashFlowView.spending;
  bool get isIncome => view == _CashFlowView.income;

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
    final summary = ref.watch(_categorySummary((view, month)));
    final currency = ref.watch(mainCurrencyProvider);

    final categories = summary.value;
    final main = currency.value;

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
      scrollKey: PageStorageKey((view, month)),
      slivers: [
        if (categories != null && main != null) content(categories, main),
        allEntriesLink(),
      ],
      fillRemaining:
          (categories == null || main == null) &&
              (summary.hasError || currency.hasError)
          ? Center(child: Text('Could not load ${view.name}.'))
          : null,
    );
  }

  Widget content(List<CategorySpend> categories, String main) {
    final summary = SpendingSummary(categories, mainCurrency: main);
    final total = summary.total;
    final excluded = summary.unconvertedCount;
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 20),
      sliver: SliverList.list(
        children: [
          Text(
            '${view.headline} in ${DateFormat('MMMM').format(month)}',
            style: muted,
          ),
          const SizedBox(height: 5),
          Align(
            alignment: Alignment.centerLeft,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: AmountText(
                total,
                key: ValueKey('${view.name}-total'),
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
          if (categories.isEmpty)
            empty()
          else
            for (final category in categories) categoryRow(category, total),
          if (isIncome)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Text(
                'Transfers between your own accounts and opening balances are never counted as income.',
                style: muted,
              ),
            ),
        ],
      ),
    );
  }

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

  Widget empty() => Padding(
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
          'No ${view.name} recorded in $monthLabel.',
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
          child: Text('Add ${view.kind}'),
        ),
      ],
    ),
  );

  Widget categoryRow(CategorySpend item, Money total) => Column(
    key: ValueKey('${view.name}-category-${item.category.id}'),
    children: [
      InkWell(
        onTap: () => Navigator.of(context, rootNavigator: true).push(
          MaterialPageRoute<void>(
            builder: (_) => CategoryEntriesScreen(
              category: item.category,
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
                categoryIcon(item.category.iconKey),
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
                              Text(item.category.name, style: text.titleSmall),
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
                                color: isIncome ? colors.ink : null,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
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
                              '${view.name}-share-${item.category.id}',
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
