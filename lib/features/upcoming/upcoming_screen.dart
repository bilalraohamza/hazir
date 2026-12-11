import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../app/providers.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/amount_text.dart';
import '../../ui/widgets/category_icons.dart';
import '../../ui/widgets/deletion_feedback.dart';
import '../../ui/widgets/page_header.dart';
import '../budgets/budget_save_service.dart';
import '../budgets/budget_warning_feedback.dart';
import '../entry/entry_form_screen.dart';
import '../ledger/ledger_errors.dart';
import '../plan/plan_section.dart';
import 'android_upcoming_reminders.dart';
import 'upcoming_editor.dart';
import 'upcoming_reminders.dart';
import 'upcoming_service.dart';

enum _ItemAction { settle, changeAmount, skip, editItem }

String _dayKey(DateTime day) => day.toIso8601String().split('T').first;
String _displayDay(String day) =>
    DateFormat('EEE d MMM y').format(DateTime.parse(day));
String _itemName(String? note, String? category) =>
    note == null || note.trim().isEmpty ? category ?? 'Upcoming item' : note;
String _resolution(UpcomingOccurrence item) => switch (item.status) {
  'cancelled' => 'Cancelled',
  'skipped' => 'Skipped',
  _ => item.kind == 'income' ? 'Received' : 'Paid',
};

class UpcomingScreen extends ConsumerStatefulWidget {
  const UpcomingScreen({super.key, required this.active, required this.layout});

  static const schedulesRouteName = 'upcoming-schedules';

  final bool active;
  final Widget Function(BuildContext, List<Widget>, VoidCallback?) layout;

  @override
  ConsumerState<UpcomingScreen> createState() => _UpcomingScreenState();
}

class _UpcomingScreenState extends ConsumerState<UpcomingScreen>
    with WidgetsBindingObserver {
  late DateTime today, through;
  late Future<void> window;
  Timer? midnight;
  bool historyOpen = false;
  bool _opened = false;
  late final ReminderInbox _inbox;
  Future<({bool enabled, bool allowed})>? _reminderStatus;
  bool _handlingReminder = false;
  bool _changingReminders = false;
  bool _permissionDenied = false;

  AppColors get colors => Theme.of(context).extension<AppColors>()!;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _inbox = ref.read(reminderInboxProvider)..addListener(_receiveReminder);
    if (widget.active) _openOverview();
  }

  @override
  void didUpdateWidget(UpcomingScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_opened) _openOverview();
  }

  void _openOverview() {
    _opened = true;
    _refreshWindow();
    _refreshReminderStatus();
  }

  @override
  void dispose() {
    _inbox.removeListener(_receiveReminder);
    midnight?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_opened && state == AppLifecycleState.resumed) {
      setState(() {
        _refreshWindow();
        _refreshReminderStatus();
      });
    }
  }

  void _refreshWindow() {
    midnight?.cancel();
    final now = ref.read(upcomingClockProvider)().toLocal();
    today = DateTime(now.year, now.month, now.day);
    through = DateTime(now.year, now.month, now.day + 30);
    window = ref.read(upcomingServiceProvider).materializeThrough(through);
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    midnight = Timer(tomorrow.difference(now), () {
      if (mounted) setState(_refreshWindow);
    });
  }

  void _refreshReminderStatus() {
    final bridge = ref.read(reminderBridgeProvider);
    if (!bridge.supported) return;
    final db = ref.read(databaseProvider);
    _reminderStatus = (() async => (
      enabled: await remindersEnabled(db),
      allowed: await bridge.isAllowed(),
    ))();
  }

  Future<void> _toggleReminders({required bool enabled}) async {
    final bridge = ref.read(reminderBridgeProvider);
    final db = ref.read(databaseProvider);
    setState(() => _changingReminders = true);
    try {
      if (!enabled && !await bridge.requestPermission()) {
        if (mounted) setState(() => _permissionDenied = true);
        return;
      }
      await setRemindersEnabled(db, !enabled);
      await bridge.enqueue(refill: !enabled);
      _permissionDenied = false;
    } on PlatformException {
      if (mounted) _notify('Could not update reminder settings. Try again.');
    } finally {
      if (mounted) {
        setState(() {
          _changingReminders = false;
          _refreshReminderStatus();
        });
      }
    }
  }

  Widget _reminderControl() => FutureBuilder(
    future: _reminderStatus,
    builder: (context, snapshot) {
      final status = snapshot.data;
      if (status == null) return const SizedBox.shrink();
      final blocked = !status.allowed && (status.enabled || _permissionDenied);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: PhosphorIcon(
              PhosphorIconsDuotone.bell,
              color: colors.muted,
            ),
            title: Text(
              status.enabled
                  ? 'Turn off due-day reminders'
                  : 'Enable due-day reminders',
            ),
            subtitle: const Text('Around 09:00 local time on the due day'),
            onTap: _changingReminders
                ? null
                : () => _toggleReminders(enabled: status.enabled),
          ),
          if (blocked)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () =>
                    ref.read(reminderBridgeProvider).openSettings(),
                child: const Text('Allow reminders in Android settings'),
              ),
            ),
          Divider(height: .7, color: colors.rule),
        ],
      );
    },
  );

  bool get _canReviewReminder {
    if (!mounted || !widget.active) return false;
    final uri = GoRouter.of(context).routerDelegate.currentConfiguration.uri;
    return uri.path == PlanSection.path &&
        PlanSection.fromUri(uri) == PlanSection.upcoming &&
        !Navigator.of(context).canPop() &&
        !Navigator.of(context, rootNavigator: true).canPop();
  }

  void _receiveReminder() {
    final intent = _inbox.current;
    if (_handlingReminder || intent == null || !widget.active) return;
    _handlingReminder = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      var reviewed = false;
      try {
        if (_canReviewReminder) reviewed = await _reviewReminder(intent);
      } finally {
        _handlingReminder = false;
        if (reviewed) _inbox.finish(intent);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<bool> _reviewReminder(ReminderIntent intent) async {
    final service = ref.read(upcomingServiceProvider);
    // Wait for the overview first, then read the occurrence just before opening it.
    final overview = await service.readOverview(through);
    final item = await service.occurrence(intent.id);
    if (!_canReviewReminder) return false;
    if (item == null) {
      _notify('This upcoming item is no longer available.');
      return true;
    }
    if (item.status != 'pending') {
      _notify(_resolution(item));
      return true;
    }
    final stale = item.revision != intent.revision;
    final action = stale ? ReminderAction.view : intent.action;
    await _openItem(
      overview,
      item,
      initialAction: switch (action) {
        ReminderAction.view => null,
        ReminderAction.settle => _ItemAction.settle,
        ReminderAction.changeAmount => _ItemAction.changeAmount,
        ReminderAction.skip => _ItemAction.skip,
      },
      notice: stale
          ? 'This upcoming item changed. Review its current details.'
          : null,
    );
    return true;
  }

  Future<void> _edit(Widget editor) async {
    final saved = await Navigator.of(
      context,
      rootNavigator: true,
    ).push<bool>(MaterialPageRoute(builder: (_) => editor));
    if (saved == true && mounted) setState(_refreshWindow);
  }

  void _openSchedules() {
    Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute(
        settings: const RouteSettings(name: UpcomingScreen.schedulesRouteName),
        builder: (_) => _SchedulesPage(
          through: through,
          onEdit: (overview, schedule) => _edit(
            UpcomingEditor.schedule(
              today: today,
              overview: overview,
              schedule: schedule,
            ),
          ),
        ),
      ),
    );
  }

  void _notify(String message) {
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          backgroundColor: colors.surface,
          content: Text(message, style: TextStyle(color: colors.ink)),
        ),
      );
  }

  Future<void> _openItem(
    UpcomingOverview overview,
    UpcomingOccurrence item, {
    _ItemAction? initialAction,
    String? notice,
  }) async {
    final account = overview.accounts[item.accountId];
    final category = overview.categories[item.categoryId];
    final accountName = account?.name ?? 'Deleted account';
    final categoryName = category?.name ?? 'Deleted category';
    final blocked =
        account == null ||
        category == null ||
        account.archived ||
        category.archived;
    final action = blocked && initialAction != _ItemAction.skip
        ? await _showItemDetails(
            item,
            accountName,
            categoryName,
            blocked,
            notice,
          )
        : initialAction ??
              await _showItemDetails(
                item,
                accountName,
                categoryName,
                blocked,
                notice,
              );
    if (!mounted || action == null) return;
    switch (action) {
      case _ItemAction.settle:
      case _ItemAction.changeAmount:
        final result = await Navigator.of(context, rootNavigator: true)
            .push<BudgetSaveResult<UpcomingOccurrence>>(
              MaterialPageRoute(
                builder: (_) => EntryFormScreen(
                  initialDate: ref.read(upcomingClockProvider)().toLocal(),
                  settlement: EntrySettlement(
                    occurrence: item,
                    accountName: accountName,
                    categoryName: categoryName,
                    focusAmount: action == _ItemAction.changeAmount,
                  ),
                ),
              ),
            );
        if (result != null && mounted) {
          final outcome = _resolution(result.value);
          if (result.warning case final warning?) {
            showBudgetCrossing(context, warning, outcome: outcome);
          } else {
            _notify(outcome);
          }
        }
      case _ItemAction.editItem:
        await _edit(
          UpcomingEditor.item(
            today: today,
            overview: overview,
            occurrence: item,
          ),
        );
      case _ItemAction.skip:
        await _skip(item);
    }
  }

  Future<_ItemAction?> _showItemDetails(
    UpcomingOccurrence item,
    String accountName,
    String categoryName,
    bool blocked,
    String? notice,
  ) => showModalBottomSheet<_ItemAction>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: colors.surface,
    barrierColor: colors.onBrass.withValues(alpha: .5),
    builder: (sheet) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              _itemName(item.note, categoryName),
              style: Theme.of(sheet).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            AmountText(Money(item.amountMinor, item.currency), size: 28),
            const SizedBox(height: 8),
            Text('Due ${_displayDay(item.dueDay)}'),
            Text('$accountName, $categoryName'),
            if (notice != null) Text(notice),
            if (blocked)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Reassign this item before posting. You can still skip it.',
                  style: TextStyle(color: colors.warning),
                ),
              ),
            const SizedBox(height: 12),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: colors.brass,
                foregroundColor: colors.onBrass,
              ),
              onPressed: blocked
                  ? null
                  : () => Navigator.pop(sheet, _ItemAction.settle),
              child: Text(item.kind == 'income' ? 'Received' : 'Paid'),
            ),
            TextButton(
              onPressed: blocked
                  ? null
                  : () => Navigator.pop(sheet, _ItemAction.changeAmount),
              child: const Text('Change amount'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(sheet, _ItemAction.editItem),
              child: Text(blocked ? 'Reassign' : 'Edit this item'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(sheet, _ItemAction.skip),
              child: const Text('Skip'),
            ),
          ],
        ),
      ),
    ),
  );

  Future<void> _skip(UpcomingOccurrence item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierColor: colors.onBrass.withValues(alpha: .5),
      builder: (dialog) => AlertDialog(
        backgroundColor: colors.surface,
        title: const Text('Skip this item?'),
        content: const Text('The next scheduled item keeps its due date.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colors.brass,
              foregroundColor: colors.onBrass,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Skip'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final result = await ref
          .read(upcomingServiceProvider)
          .skip(item.id, expectedRevision: item.revision);
      if (mounted) _notify(_resolution(result));
    } on LedgerException catch (error) {
      if (mounted) _notify(error.message);
    }
  }

  Widget _heading(String label) => Padding(
    padding: const EdgeInsets.only(top: 14, bottom: 2),
    child: Semantics(
      header: true,
      child: Text(label, style: Theme.of(context).textTheme.titleMedium),
    ),
  );

  List<Widget> _group(
    UpcomingOverview overview,
    String title,
    Iterable<UpcomingOccurrence> items, {
    bool showDates = true,
  }) {
    if (items.isEmpty) return const [];
    return [
      _heading(title),
      for (final MapEntry(key: day, value: rows) in _byDate(items).entries) ...[
        if (showDates)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              _displayDay(day),
              style: TextStyle(color: colors.muted),
            ),
          ),
        for (final item in rows)
          _OccurrenceTile(
            overview: overview,
            item: item,
            onTap: () => _openItem(overview, item),
          ),
      ],
    ];
  }

  Map<String, List<UpcomingOccurrence>> _byDate(
    Iterable<UpcomingOccurrence> items,
  ) {
    final dates = <String, List<UpcomingOccurrence>>{};
    for (final item in items) {
      (dates[item.dueDay] ??= []).add(item);
    }
    return dates;
  }

  Widget _contents(UpcomingOverview overview) {
    final todayKey = _dayKey(today);
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(18, 2, 18, 12),
      sliver: SliverList.list(
        children: [
          ListTile(
            key: const ValueKey('upcoming-schedules'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Schedules'),
            leading: PhosphorIcon(
              PhosphorIconsDuotone.calendarDots,
              color: colors.muted,
            ),
            trailing: PhosphorIcon(
              PhosphorIconsRegular.caretRight,
              color: colors.muted,
              size: 16,
            ),
            onTap: _openSchedules,
          ),
          Divider(height: .7, color: colors.rule),
          if (_reminderStatus != null) _reminderControl(),
          if (overview.pending.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 28),
              child: Text(
                overview.schedules.isEmpty
                    ? 'No upcoming items yet.'
                    : 'Nothing due in the next 30 days.',
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.muted),
              ),
            ),
          ..._group(
            overview,
            'Overdue',
            overview.pending.where((row) => row.dueDay.compareTo(todayKey) < 0),
          ),
          ..._group(
            overview,
            'Today',
            overview.pending.where((row) => row.dueDay == todayKey),
            showDates: false,
          ),
          ..._group(
            overview,
            'Upcoming',
            overview.pending.where((row) => row.dueDay.compareTo(todayKey) > 0),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('History'),
            trailing: PhosphorIcon(
              historyOpen
                  ? PhosphorIconsRegular.caretDown
                  : PhosphorIconsRegular.caretRight,
              color: colors.muted,
              size: 16,
            ),
            onTap: () => setState(() => historyOpen = !historyOpen),
          ),
          if (historyOpen)
            if (overview.history.isEmpty)
              Text(
                'No resolved items yet.',
                style: TextStyle(color: colors.muted),
              )
            else
              for (final item in overview.history)
                _OccurrenceTile(overview: overview, item: item),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final overview = widget.active
        ? ref.watch(upcomingOverviewProvider(through))
        : null;
    // Keep the Plan header mounted while entering, leaving, or loading Upcoming.
    return FutureBuilder<void>(
      future: widget.active ? window : null,
      builder: (context, generation) {
        if (overview == null) return widget.layout(context, const [], null);
        final data = overview.value;
        final ready =
            data != null && generation.connectionState == ConnectionState.done;
        return widget.layout(
          context,
          [
            if (generation.hasError || overview.hasError)
              SliverToBoxAdapter(
                child: Column(
                  children: [
                    const Text('Could not load upcoming items.'),
                    TextButton(
                      onPressed: () => setState(_refreshWindow),
                      child: const Text('Try again'),
                    ),
                  ],
                ),
              )
            else if (ready)
              _contents(data)
            else
              const SliverToBoxAdapter(
                child: Center(child: Text('Loading upcoming items…')),
              ),
          ],
          data == null
              ? null
              : () => _edit(
                  UpcomingEditor.schedule(today: today, overview: data),
                ),
        );
      },
    );
  }
}

class _OccurrenceTile extends StatelessWidget {
  const _OccurrenceTile({
    required this.overview,
    required this.item,
    this.onTap,
  });

  final UpcomingOverview overview;
  final UpcomingOccurrence item;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final account = overview.accounts[item.accountId];
    final category = overview.categories[item.categoryId];
    final history = item.status != 'pending';
    final actual = item.postedAt;
    final muted = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: colors.muted);
    return Column(
      children: [
        ListTile(
          key: ValueKey('upcoming-item-${item.id}'),
          contentPadding: EdgeInsets.zero,
          leading: PhosphorIcon(
            categoryIcon(category?.iconKey ?? 'tag'),
            color: colors.muted,
            duotoneSecondaryColor: colors.muted,
            duotoneSecondaryOpacity: .2,
          ),
          title: Text(_itemName(item.note, category?.name)),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(account?.name ?? 'Deleted account', style: muted),
              if (history)
                Text('Due ${_displayDay(item.dueDay)}', style: muted),
              if (history)
                Text(
                  actual == null
                      ? _resolution(item)
                      : '${_resolution(item)} ${DateFormat('d MMM y').format(actual.toLocal())}',
                  style: muted,
                ),
            ],
          ),
          trailing: AmountText(
            Money(item.postedAmountMinor ?? item.amountMinor, item.currency),
            size: 16,
          ),
          onTap: onTap,
        ),
        Divider(height: .7, color: colors.rule),
      ],
    );
  }
}

class _SchedulesPage extends ConsumerWidget {
  const _SchedulesPage({required this.through, required this.onEdit});

  final DateTime through;
  final void Function(UpcomingOverview, UpcomingSchedule) onEdit;

  Future<void> _stop(
    BuildContext context,
    UpcomingService service,
    UpcomingSchedule schedule,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final preview = await service.previewStop(schedule.id);
      if (!context.mounted) return;
      final count = preview.futurePending.length;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('Stop recurring schedule?'),
          content: Text(
            'Stops from ${_displayDay(preview.tomorrow)}. '
            '$count generated future dates will be cancelled. '
            'Today and overdue items stay pending.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Keep schedule'),
            ),
            FilledButton(
              style: deleteButtonStyle(),
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Stop schedule'),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
      await service.stopSchedule(preview);
      if (context.mounted) {
        messenger.showSnackBar(
          const SnackBar(content: Text('Schedule stopped.')),
        );
      }
    } on LedgerException catch (error) {
      if (context.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(error.message)));
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final results = ref.watch(upcomingOverviewProvider(through));
    final colors = Theme.of(context).extension<AppColors>()!;
    final muted = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: colors.muted);
    return Scaffold(
      appBar: PageHeader(
        title: const Text('Schedules'),
        onBack: () => Navigator.pop(context),
      ),
      body: SafeArea(
        top: false,
        child: results.when(
          data: (data) => data.schedules.isEmpty
              ? const Center(child: Text('No schedules yet.'))
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(18, 4, 18, 20),
                  itemCount: data.schedules.length,
                  separatorBuilder: (_, _) =>
                      Divider(height: .7, color: colors.rule),
                  itemBuilder: (_, index) {
                    final schedule = data.schedules[index];
                    final day = data.nextPendingDays[schedule.id];
                    final recurring = schedule.repeat != UpcomingRepeat.none;
                    final stopped = recurring && schedule.nextDueDay == null;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        _itemName(
                          schedule.note,
                          data.categories[schedule.categoryId]?.name,
                        ),
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            stopped ? 'Stopped' : schedule.repeat.label,
                            style: muted,
                          ),
                          Text(
                            day == null
                                ? 'No pending dates'
                                : 'Next due ${_displayDay(day)}',
                            key: ValueKey('upcoming-next-due-$day'),
                            style: muted,
                          ),
                        ],
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AmountText(
                            Money(schedule.amountMinor, schedule.currency),
                            size: 16,
                          ),
                          if (recurring && !stopped)
                            IconButton(
                              tooltip: 'Stop recurring schedule',
                              onPressed: () => _stop(
                                context,
                                ref.read(upcomingServiceProvider),
                                schedule,
                              ),
                              icon: PhosphorIcon(
                                PhosphorIconsRegular.x,
                                color: colors.muted,
                              ),
                            ),
                        ],
                      ),
                      onTap: stopped ? null : () => onEdit(data, schedule),
                    );
                  },
                ),
          error: (_, _) =>
              const Center(child: Text('Could not load schedules.')),
          loading: () => const Center(child: Text('Loading schedules…')),
        ),
      ),
    );
  }
}
