import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/add_entry_button.dart';
import '../../ui/widgets/brass_toggle.dart';
import '../../ui/widgets/tab_header.dart';
import '../budgets/budget_editors.dart';
import '../budgets/budget_limit_service.dart';
import '../settings/categories_screen.dart';
import '../upcoming/upcoming_screen.dart';
import 'plan_budgets.dart';
import 'plan_section.dart';

class PlanScreen extends ConsumerStatefulWidget {
  const PlanScreen({super.key, required this.section});

  final PlanSection section;

  @override
  ConsumerState<PlanScreen> createState() => _PlanScreenState();
}

class _PlanScreenState extends ConsumerState<PlanScreen>
    with WidgetsBindingObserver {
  DateTime? _viewedMonth;
  Timer? _monthRollover;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scheduleMonthRollover();
  }

  @override
  void didUpdateWidget(PlanScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.section != widget.section) _scheduleMonthRollover();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshMonth();
    } else {
      _monthRollover?.cancel();
    }
  }

  void _scheduleMonthRollover() {
    _monthRollover?.cancel();
    if (widget.section != PlanSection.budgets) return;
    final now = ref.read(upcomingClockProvider)().toLocal();
    final nextMonth = DateTime(now.year, now.month + 1);
    _monthRollover = Timer(nextMonth.difference(now), _refreshMonth);
  }

  void _refreshMonth() {
    if (!mounted || widget.section != PlanSection.budgets) return;
    // Re-read the clock while retaining any month selected for review.
    setState(() {});
    _scheduleMonthRollover();
  }

  @override
  void dispose() {
    _monthRollover?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final section = widget.section;
    final budgets = section == PlanSection.budgets;
    final now = ref.watch(upcomingClockProvider)().toLocal();
    final currentMonth = DateTime(now.year, now.month);
    final month = _viewedMonth ?? currentMonth;
    final current = month == currentMonth;
    final status = budgets
        ? ref.watch(monthlyBudgetStatusProvider(month))
        : null;
    final snapshot = status?.value;
    final currency = budgets && current
        ? ref.watch(mainCurrencyProvider).value
        : null;
    final categories = budgets && current
        ? ref
              .watch(settingsCategoriesProvider)
              .value
              ?.where((row) => row.kind == 'expense' && !row.archived)
              .toList()
        : null;
    final editable =
        current && snapshot != null && currency != null && categories != null;

    void edit({BudgetStatus? category, bool overall = false}) {
      if (!editable) return;
      showBudgetLimitEditor(
        context,
        month: month,
        currency: currency,
        categories: categories,
        status: snapshot,
        categoryBudget: category,
        editOverall: overall,
      );
    }

    return UpcomingScreen(
      active: section == PlanSection.upcoming,
      layout: (context, slivers, addSchedule) {
        final theme = Theme.of(context);
        final colors = theme.extension<AppColors>()!;
        return AddEntryScaffold(
          header: TabHeader(
            title: 'Plan',
            pinnedBottom: PreferredSize(
              preferredSize: const Size.fromHeight(56),
              child: SizedBox(
                height: 56,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 4, 18, 4),
                  child: BrassToggle(
                    options: [
                      for (final value in PlanSection.values)
                        (value.label, value),
                    ],
                    selected: section,
                    onChanged: (value) => context.go(value.location),
                  ),
                ),
              ),
            ),
          ),
          addTooltip: budgets ? 'Add budget limit' : 'Add schedule',
          onAdd: budgets ? (editable ? () => edit() : null) : addSchedule,
          minimumScrollExtent: TabHeader.collapseExtent,
          slivers: [
            if (status != null)
              PlanBudgets(
                month: month,
                current: current,
                status: status,
                onMonth: (step) => setState(() {
                  final next = DateTime(month.year, month.month + step);
                  _viewedMonth = next == currentMonth ? null : next;
                }),
                onEditOverall: editable && snapshot.overall.limit != null
                    ? () => edit(overall: true)
                    : null,
                onEditCategory: editable
                    ? (category) => edit(category: category)
                    : null,
              ),
            ...slivers,
          ],
          fillRemaining: section == PlanSection.savings
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      'Save toward things like a laptop or a trip home. Coming in a later update.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium!.copyWith(
                        color: colors.muted,
                      ),
                    ),
                  ),
                )
              : null,
        );
      },
    );
  }
}
