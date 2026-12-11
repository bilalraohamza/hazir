import 'dart:async';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../features/plan/plan_section.dart';
import '../features/upcoming/android_upcoming_reminders.dart';
import '../features/upcoming/upcoming_reminders.dart';
import '../ui/theme/app_theme.dart';
import 'providers.dart';
import 'router.dart';

class BudgetApp extends ConsumerStatefulWidget {
  const BudgetApp({super.key});

  @override
  ConsumerState<BudgetApp> createState() => _BudgetAppState();
}

class _BudgetAppState extends ConsumerState<BudgetApp>
    with WidgetsBindingObserver {
  late final _navigation = AppNavigationObserver(_scheduleReminderReview);
  late final _router = buildRouter(observer: _navigation);
  bool _reminderReviewScheduled = false;
  late Future<void> _startup;
  bool _seeded = false;
  StreamSubscription<ReminderIntent>? _notificationTaps;
  StreamSubscription<Object?>? _upcomingChanges;
  bool _reconciling = false;
  bool _reconcileAgain = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _router.routerDelegate.addListener(_scheduleReminderReview);
    _startup = _initialize();
  }

  Future<void> _initialize() async {
    await ref.read(databaseProvider).seedIfEmpty();
    if (!mounted) return;
    _seeded = true;
    unawaited(ref.read(fxServiceProvider).refreshIfNeeded());
    final bridge = ref.read(reminderBridgeProvider);
    if (bridge.supported) unawaited(_initializeReminders(bridge));
  }

  Future<void> _initializeReminders(ReminderAppBridge bridge) async {
    _notificationTaps = bridge.intents.listen(_openReminder);
    try {
      final cold = await bridge.initialize();
      if (!mounted) return;
      if (cold != null) _openReminder(cold);
      final db = ref.read(databaseProvider);
      _upcomingChanges = db
          .tableUpdates(
            TableUpdateQuery.onAllTables([
              db.upcomingSchedules,
              db.upcomingOccurrences,
            ]),
          )
          .listen((_) => unawaited(_queueReminders()));
      await _queueReminders();
    } on PlatformException {
      // Reminder integration must never prevent access to the ledger.
    }
  }

  void _openReminder(ReminderIntent intent) {
    if (ref.read(reminderInboxProvider).offer(intent)) {
      _scheduleReminderReview();
    }
  }

  void _scheduleReminderReview() {
    if (!mounted ||
        _reminderReviewScheduled ||
        ref.read(reminderInboxProvider).current == null) {
      return;
    }
    _reminderReviewScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reminderReviewScheduled = false;
      if (!mounted) return;
      final inbox = ref.read(reminderInboxProvider);
      if (inbox.current == null) return;
      final uri = _router.routerDelegate.currentConfiguration.uri;
      if (_navigation.closeSchedulesForReminder() ||
          _navigation.blocksReminder(uri)) {
        return;
      }
      if (uri.path != PlanSection.path ||
          PlanSection.fromUri(uri) != PlanSection.upcoming) {
        _router.go(PlanSection.upcoming.location);
      } else {
        inbox.reviewAvailable();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _queueReminders() async {
    final bridge = ref.read(reminderBridgeProvider);
    if (!bridge.supported) return;
    _reconcileAgain = true;
    if (_reconciling) return;
    _reconciling = true;
    try {
      while (mounted && _reconcileAgain) {
        _reconcileAgain = false;
        if (await remindersEnabled(ref.read(databaseProvider))) {
          await bridge.enqueue(refill: await bridge.isAllowed());
        }
      }
    } on PlatformException {
      // The daily worker or next resume can retry.
    } finally {
      _reconciling = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_seeded && state == AppLifecycleState.resumed) {
      unawaited(_queueReminders());
      unawaited(ref.read(fxServiceProvider).refreshIfNeeded());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_notificationTaps?.cancel());
    unawaited(_upcomingChanges?.cancel());
    _router.routerDelegate.removeListener(_scheduleReminderReview);
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'Hazir',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      themeMode: ref.watch(themeModeProvider).value ?? ThemeMode.system,
      darkTheme: buildTheme(Brightness.dark),
      routerConfig: _router,
      builder: (context, child) => FutureBuilder<void>(
        future: _startup,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Scaffold(
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Could not open your ledger.'),
                    TextButton(
                      onPressed: () => setState(() {
                        _startup = _initialize();
                      }),
                      child: const Text('Try again'),
                    ),
                  ],
                ),
              ),
            );
          }
          if (snapshot.connectionState != ConnectionState.done) {
            return const Scaffold();
          }
          return child!;
        },
      ),
    );
  }
}
