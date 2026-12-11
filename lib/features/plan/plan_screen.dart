import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/add_entry_button.dart';
import '../../ui/widgets/brass_toggle.dart';
import '../../ui/widgets/tab_header.dart';
import '../settings/budget_limits_screen.dart';
import '../upcoming/upcoming_screen.dart';
import 'plan_section.dart';

class PlanScreen extends StatelessWidget {
  const PlanScreen({super.key, required this.section});

  final PlanSection section;

  @override
  Widget build(BuildContext context) => UpcomingScreen(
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
        addTooltip: 'Add schedule',
        onAdd: addSchedule,
        minimumScrollExtent: TabHeader.collapseExtent,
        slivers: [
          if (section == PlanSection.budgets)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              sliver: SliverToBoxAdapter(
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Manage budget limits'),
                  subtitle: const Text('Set and review your category limits'),
                  trailing: PhosphorIcon(
                    PhosphorIconsRegular.caretRight,
                    size: 16,
                    color: colors.muted,
                  ),
                  onTap: () => Navigator.of(context, rootNavigator: true).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const BudgetLimitsScreen(),
                    ),
                  ),
                ),
              ),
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
