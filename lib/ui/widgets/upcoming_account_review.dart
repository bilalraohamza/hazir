import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/money/money.dart';
import '../../features/ledger/deletion_service.dart';
import '../../features/plan/plan_section.dart';
import '../theme/app_colors.dart';

Future<void> showUpcomingAccountReview(
  BuildContext context,
  UpcomingAccountLinks links,
) => showModalBottomSheet<void>(
  context: context,
  useSafeArea: true,
  backgroundColor: Theme.of(context).extension<AppColors>()!.surface,
  builder: (sheet) => ListView(
    shrinkWrap: true,
    padding: const EdgeInsets.all(18),
    children: [
      Text(
        'Linked Upcoming items',
        style: Theme.of(sheet).textTheme.titleLarge,
      ),
      if (!links.hasItems)
        const ListTile(title: Text('No linked Upcoming items')),
      if (links.schedules.isNotEmpty)
        const ListTile(title: Text('Active schedules')),
      for (final schedule in links.schedules)
        ListTile(
          title: Text(
            schedule.note ??
                (schedule.kind == 'income' ? 'Expected income' : 'Expense'),
          ),
          subtitle: Text('Next due ${schedule.nextDueDay}'),
          trailing: Text(
            formatMoney(Money(schedule.amountMinor, schedule.currency)),
          ),
        ),
      if (links.pending.isNotEmpty)
        const ListTile(title: Text('Pending items')),
      for (final item in links.pending)
        ListTile(
          title: Text(
            item.note ??
                (item.kind == 'income' ? 'Expected income' : 'Expense'),
          ),
          subtitle: Text('Due ${item.dueDay}'),
          trailing: Text(formatMoney(Money(item.amountMinor, item.currency))),
        ),
      TextButton(
        onPressed: () => Navigator.pop(sheet),
        child: const Text('Close'),
      ),
      TextButton(
        onPressed: () {
          Navigator.pop(sheet);
          context.go(PlanSection.upcoming.location);
        },
        child: const Text('Open Upcoming'),
      ),
    ],
  ),
);
