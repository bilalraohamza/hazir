import 'package:budget_app/app/app.dart';
import 'package:budget_app/app/providers.dart';
import 'package:budget_app/features/accounts/account_service.dart';
import 'package:budget_app/features/categories/category_service.dart';
import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/wealth/account_history_screen.dart';

import 'dart:async';

import 'package:budget_app/features/upcoming/upcoming_reminders.dart';
import 'package:budget_app/features/upcoming/upcoming_service.dart';
import 'package:budget_app/features/upcoming/upcoming_screen.dart';
import 'package:go_router/go_router.dart';
import 'package:budget_app/ui/theme/app_colors.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/shell_fixture.dart';

void main() {
  late ShellFixture fixture;
  late LedgerService ledger;
  late _RecordingUpcomingService upcoming;
  late DateTime today;

  setUp(() async {
    final now = DateTime.now();
    today = DateTime(now.year, now.month, now.day);
    fixture = ShellFixture()..now = today;
    addTearDown(fixture.db.close);
    await fixture.db.seedIfEmpty();
    final fx = FxService(fixture.db, fixture.api, clock: () => fixture.now);
    ledger = LedgerService(fixture.db, fx, clock: () => fixture.now);
    upcoming = _RecordingUpcomingService(
      fixture.db,
      ledger,
      clock: () => fixture.now,
    );
  });

  Finder key(String value) => find.byKey(ValueKey(value));
  DateTime day(int offset) =>
      DateTime(today.year, today.month, today.day + offset);
  String dateKey(DateTime at) => at.toIso8601String().split('T').first;

  Future<int> schedule(
    String note,
    int offset, {
    String kind = 'expense',
    UpcomingRepeat repeat = UpcomingRepeat.none,
  }) => upcoming.createSchedule(
    TransactionDraft(
      kind: kind,
      accountId: 1,
      categoryId: kind == 'income' ? 13 : 1,
      amount: const Money(12500, 'CNY'),
      note: note,
      at: day(offset),
    ),
    repeat: repeat,
  );

  Future<void> tap(WidgetTester tester, Finder finder) async {
    expect(finder, findsOneWidget);
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> selectUpcoming(WidgetTester tester) async {
    await tap(tester, find.text('Plan'));
    await tap(tester, find.text('Upcoming'));
  }

  Future<void> open(
    WidgetTester tester, {
    Brightness? theme,
    bool useFixtureClock = false,
  }) async {
    if (theme != null) {
      await tester.runAsync(
        () => fixture.db
            .into(fixture.db.settings)
            .insertOnConflictUpdate(
              SettingsCompanion.insert(key: 'themeMode', value: theme.name),
            ),
      );
    }
    await tester.binding.setSurfaceSize(const Size(430, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      fixture.build(
        ledger: ledger,
        upcomingClock: useFixtureClock ? () => fixture.now : null,
        child: ProviderScope(
          overrides: [upcomingServiceProvider.overrideWithValue(upcoming)],
          child: const BudgetApp(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await selectUpcoming(tester);
  }

  Future<UpcomingOccurrence> occurrence(WidgetTester tester, int id) async =>
      (await tester.runAsync(() => upcoming.occurrences(scheduleId: id)))!
          .first;

  Future<List<Transaction>> entries(WidgetTester tester) async => (await tester
      .runAsync(() => fixture.db.select(fixture.db.transactions).get()))!;

  Future<void> openItem(
    WidgetTester tester,
    String label,
    String action,
  ) async {
    await tap(tester, find.text(label).first);
    await tap(tester, find.text(action));
  }

  Future<void> startWithBridge(
    WidgetTester tester,
    _ReminderBridge bridge,
  ) async {
    addTearDown(bridge.events.close);
    await tester.binding.setSurfaceSize(const Size(430, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      fixture.build(
        ledger: ledger,
        child: ProviderScope(
          overrides: [
            upcomingServiceProvider.overrideWithValue(upcoming),
            reminderBridgeProvider.overrideWithValue(bridge),
          ],
          child: const BudgetApp(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'manual Stop confirms, cancels future dates, and shows Cancelled in History',
    (tester) async {
      final id = (await tester.runAsync(
        () => schedule('Weekly stop test', -7, repeat: UpcomingRepeat.weekly),
      ))!;
      final bridge = _ReminderBridge();
      await startWithBridge(tester, bridge);
      await selectUpcoming(tester);
      await tap(tester, find.text('Schedules'));
      await tap(tester, find.byTooltip('Stop recurring schedule'));
      expect(find.text('Stop recurring schedule?'), findsOneWidget);
      await tap(tester, find.text('Stop schedule'));
      expect(
        (await tester.runAsync(() => upcoming.occurrences(scheduleId: id)))!
            .map((row) => row.status),
        [
          'pending',
          'pending',
          'cancelled',
          'cancelled',
          'cancelled',
          'cancelled',
        ],
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tap(tester, find.text('History'));
      expect(
        find.textContaining('Cancelled', findRichText: true),
        findsWidgets,
      );
    },
  );

  for (final kind in ['expense', 'income']) {
    testWidgets('old $kind reminder shows Cancelled with no post', (
      tester,
    ) async {
      final id = (await tester.runAsync(() async {
        final id = await schedule('Cancelled reminder', 0, kind: kind);
        await upcoming.materializeThrough(today);
        return id;
      }))!;
      final item = await occurrence(tester, id);
      await tester.runAsync(
        () => fixture.db.customStatement(
          "UPDATE upcoming_occurrences SET status = 'cancelled' WHERE id = ?",
          [item.id],
        ),
      );
      await startWithBridge(
        tester,
        _ReminderBridge(
          cold: ReminderIntent(item.id, item.revision, ReminderAction.settle),
        ),
      );
      expect(find.text('Cancelled'), findsOneWidget);
      expect(find.text('Save'), findsNothing);
      expect(await entries(tester), isEmpty);
    });
  }

  testWidgets('cold Paid and duplicate warm taps share one settlement form', (
    tester,
  ) async {
    final scheduleId = (await tester.runAsync(() async {
      final id = await schedule('Reminder bill', 0);
      await upcoming.materializeThrough(today);
      return id;
    }))!;
    final item = await occurrence(tester, scheduleId);
    final intent = ReminderIntent(
      item.id,
      item.revision,
      ReminderAction.settle,
    );
    final bridge = _ReminderBridge(cold: intent);
    await startWithBridge(tester, bridge);
    expect(find.text('Reminder bill'), findsWidgets);
    expect(find.text('Save'), findsOneWidget);
    bridge.events.add(intent);
    await tester.pumpAndSettle();
    expect(find.text('Save'), findsOneWidget);
    expect(await entries(tester), isEmpty);
    await tap(tester, find.text('Save'));
    expect(await entries(tester), hasLength(1));
    bridge.events.add(intent);
    await tester.pumpAndSettle();
    expect(find.text('Save'), findsNothing);
    expect(find.text('Paid'), findsWidgets);
    expect(await entries(tester), hasLength(1));
  });

  testWidgets('warm reminder switches Plan from Savings goals to Upcoming', (
    tester,
  ) async {
    final id = (await tester.runAsync(() async {
      final id = await schedule('Warm reminder bill', 0);
      await upcoming.materializeThrough(today);
      return id;
    }))!;
    final item = await occurrence(tester, id);
    final bridge = _ReminderBridge();
    await startWithBridge(tester, bridge);
    final router = GoRouter.of(tester.element(find.text('Chat').first));
    router.go('/upcoming');
    await tester.pumpAndSettle();
    router.go('/plan?section=savings');
    await tester.pumpAndSettle();
    bridge.events.add(
      ReminderIntent(item.id, item.revision, ReminderAction.view),
    );
    await tester.pumpAndSettle();
    expect(
      router.routeInformationProvider.value.uri.toString(),
      '/plan?section=upcoming',
    );
    expect(find.text('Warm reminder bill'), findsWidgets);
    expect(find.text('Change amount'), findsOneWidget);
    Navigator.of(tester.element(find.text('Change amount'))).pop();
    await tester.pumpAndSettle();
    expect(find.text('Change amount'), findsNothing);
    expect(await entries(tester), isEmpty);
  });

  testWidgets('warm reminder opens Upcoming directly from Account History', (
    tester,
  ) async {
    final id = (await tester.runAsync(() async {
      final id = await schedule('Account History reminder bill', 0);
      await upcoming.materializeThrough(today);
      return id;
    }))!;
    final item = await occurrence(tester, id);
    final bridge = _ReminderBridge();
    await startWithBridge(tester, bridge);
    try {
      await tap(tester, find.text('Wealth').last);
      await tap(tester, find.text('WeChat'));
      final history = find.byType(AccountHistoryScreen);
      expect(history, findsOneWidget);
      final router = GoRouter.of(tester.element(history));

      final intent = ReminderIntent(
        item.id,
        item.revision,
        ReminderAction.view,
      );
      bridge.events.add(intent);
      bridge.events.add(intent);
      await tester.pumpAndSettle();

      expect(
        router.routeInformationProvider.value.uri.toString(),
        '/plan?section=upcoming',
      );
      expect(history, findsNothing);
      final review = find.byType(BottomSheet);
      expect(review, findsOneWidget);
      expect(
        find.descendant(
          of: review,
          matching: find.text('Account History reminder bill'),
        ),
        findsOneWidget,
      );
      expect(await entries(tester), isEmpty);

      Navigator.of(tester.element(review)).pop();
      await tester.pumpAndSettle();
      expect(review, findsNothing);
      expect(find.byType(UpcomingScreen), findsOneWidget);
      expect(find.text('Change amount'), findsNothing);
      expect((await occurrence(tester, id)).status, 'pending');
      expect(await entries(tester), isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  for (final save in [false, true]) {
    testWidgets(
      'queues duplicate reminder until schedule draft closes via ${save ? 'Save' : 'Cancel'}',
      (tester) async {
        final id = (await tester.runAsync(() async {
          final id = await schedule('Queued reminder bill', 0);
          await upcoming.materializeThrough(today);
          return id;
        }))!;
        final item = await occurrence(tester, id);
        final bridge = _ReminderBridge();
        await startWithBridge(tester, bridge);
        final router = GoRouter.of(tester.element(find.text('Chat').first));
        router.go('/upcoming');
        await tester.pumpAndSettle();
        if (save) {
          await tap(tester, find.byTooltip('Add schedule'));
        } else {
          await tap(tester, find.text('Schedules'));
          await tap(tester, find.text('Queued reminder bill'));
        }
        final note = key('upcoming-editor-note');
        await tester.ensureVisible(note);
        await tester.enterText(note, 'Keep this draft');
        await tester.enterText(key('upcoming-editor-amount'), '50');
        final intent = ReminderIntent(
          item.id,
          item.revision,
          ReminderAction.settle,
        );
        bridge.events.add(intent);
        bridge.events.add(intent);
        await tester.pumpAndSettle();
        expect(note, findsOneWidget);
        expect(
          tester.widget<TextField>(note).controller!.text,
          'Keep this draft',
        );
        expect(find.text('Queued reminder bill'), findsNothing);
        expect(await entries(tester), isEmpty);

        // Edit the reminder's target while the draft still owns the screen.
        await tester.runAsync(
          () => fixture.db.customStatement(
            'UPDATE upcoming_occurrences SET revision = revision + 1 WHERE id = ?',
            [item.id],
          ),
        );
        if (save) {
          await tap(tester, find.text('Save'));
        } else {
          await tester.pageBack();
          await tester.pumpAndSettle();
        }
        expect(
          find.text('This upcoming item changed. Review its current details.'),
          findsOneWidget,
        );
        expect(find.text('Change amount'), findsOneWidget);
        expect(find.text('Save'), findsNothing);
        Navigator.of(tester.element(find.text('Change amount'))).pop();
        await tester.pumpAndSettle();
        expect(find.text('Change amount'), findsNothing);
        expect(
          find.text('Keep this draft'),
          save ? findsOneWidget : findsNothing,
        );
        expect((await occurrence(tester, id)).status, 'pending');
        expect(await entries(tester), isEmpty);
      },
    );
  }

  testWidgets(
    'warm stale Skip reviews the item and current Skip asks for confirmation',
    (tester) async {
      final scheduleId = (await tester.runAsync(() async {
        final id = await schedule('Current bill', 0);
        await upcoming.materializeThrough(today);
        return id;
      }))!;
      final item = await occurrence(tester, scheduleId);
      final bridge = _ReminderBridge();
      await startWithBridge(tester, bridge);
      bridge.events.add(
        ReminderIntent(item.id, item.revision + 1, ReminderAction.skip),
      );
      await tester.pumpAndSettle();
      expect(find.text('Skip this item?'), findsNothing);
      expect(find.text('Change amount'), findsOneWidget);
      Navigator.of(tester.element(find.text('Change amount'))).pop();
      await tester.pumpAndSettle();
      bridge.events.add(
        ReminderIntent(item.id, item.revision, ReminderAction.skip),
      );
      await tester.pumpAndSettle();
      expect(find.text('Skip this item?'), findsOneWidget);
      expect((await occurrence(tester, scheduleId)).status, 'pending');
      await tap(tester, find.widgetWithText(FilledButton, 'Skip'));
      expect((await occurrence(tester, scheduleId)).status, 'skipped');
      expect(await entries(tester), isEmpty);
    },
  );

  testWidgets(
    'denying reminders keeps Upcoming available and a later opt-in queues refill',
    (tester) async {
      final bridge = _ReminderBridge()..allowed = false;
      await startWithBridge(tester, bridge);
      await selectUpcoming(tester);
      await tap(tester, find.text('Enable due-day reminders'));
      expect(find.text('Allow reminders in Android settings'), findsOneWidget);
      expect(find.text('No upcoming items yet.'), findsOneWidget);
      expect(bridge.refills, isEmpty);

      bridge.allowed = true;
      await tap(tester, find.text('Enable due-day reminders'));
      expect(find.text('Turn off due-day reminders'), findsOneWidget);
      expect(bridge.refills, [true]);
      await tap(tester, find.text('Turn off due-day reminders'));
      expect(find.text('Enable due-day reminders'), findsOneWidget);
      expect(bridge.refills, [true, false]);
    },
  );

  testWidgets(
    'archived income reminder opens Reassign, and a missing item is reported',
    (tester) async {
      final id = (await tester.runAsync(() async {
        final id = await schedule('Expected allowance', 0, kind: 'income');
        await upcoming.materializeThrough(today);
        await AccountService(fixture.db).archiveAccount(1);
        return id;
      }))!;
      final item = await occurrence(tester, id);
      final bridge = _ReminderBridge();
      await startWithBridge(tester, bridge);
      bridge.events.add(ReminderIntent(999, 0, ReminderAction.view));
      await tester.pumpAndSettle();
      expect(
        find.text('This upcoming item is no longer available.'),
        findsOneWidget,
      );
      bridge.events.add(
        ReminderIntent(item.id, item.revision, ReminderAction.changeAmount),
      );
      await tester.pumpAndSettle();
      expect(find.text('Reassign'), findsOneWidget);
      expect(find.text('Save'), findsNothing);
      expect(await entries(tester), isEmpty);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      'empty Upcoming has Schedules, collapsed History and shared header in ${brightness.name}',
      (tester) async {
        await open(tester, theme: brightness);
        final router = GoRouter.of(tester.element(find.byType(UpcomingScreen)));
        expect(
          router.routeInformationProvider.value.uri.toString(),
          '/plan?section=upcoming',
        );
        expect(find.text('No upcoming items yet.'), findsOneWidget);
        expect(key('upcoming-schedules'), findsOneWidget);
        expect(find.byTooltip('Add schedule'), findsOneWidget);
        expect(find.byType(SliverAppBar), findsOneWidget);
        expect(
          Theme.of(tester.element(key('upcoming-schedules')))
              .extension<AppColors>(),
          brightness == Brightness.light ? AppColors.light : AppColors.dark,
        );
        expect(find.text('No resolved items yet.'), findsNothing);
        await tap(tester, find.text('History'));
        expect(find.text('No resolved items yet.'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'far one-time schedule stays discoverable from the other empty state',
    (tester) async {
      final id = (await tester.runAsync(() => schedule('Far bill', 45)))!;
      await open(tester);
      expect(find.text('Nothing due in the next 30 days.'), findsOneWidget);
      expect(find.text('Far bill'), findsNothing);
      await tap(tester, key('upcoming-schedules'));
      expect(find.text('Far bill'), findsOneWidget);
      expect(key('upcoming-next-due-${dateKey(day(45))}'), findsOneWidget);
      expect(
        await tester.runAsync(() => upcoming.occurrences(scheduleId: id)),
        isEmpty,
      );
    },
  );

  testWidgets(
    'oldest overdue first, local Today, and only tomorrow through day 30 inclusive',
    (tester) async {
      await tester.runAsync(() async {
        await schedule('Day 31 bill', 31);
        await schedule('Day 30 bill', 30);
        await schedule('Tomorrow bill', 1);
        await schedule('Today bill', 0);
        await schedule('Recent overdue', -3);
        await schedule('Old overdue', -82);
        await upcoming.materializeThrough(day(31));
      });
      await open(tester);
      final ordered = [
        'Overdue',
        'Old overdue',
        'Recent overdue',
        'Today',
        'Today bill',
        'Tomorrow bill',
        'Day 30 bill',
      ];
      for (var i = 1; i < ordered.length; i++) {
        expect(
          tester.getTopLeft(find.text(ordered[i])).dy,
          greaterThan(tester.getTopLeft(find.text(ordered[i - 1])).dy),
        );
      }
      expect(find.text('Day 31 bill'), findsNothing);
      await tap(tester, key('upcoming-schedules'));
      expect(find.text('Day 31 bill'), findsOneWidget);
      expect(key('upcoming-next-due-${dateKey(day(31))}'), findsOneWidget);
    },
  );

  testWidgets('Add schedule Expense shows More and saves its selected tile', (
    tester,
  ) async {
    final categories = CategoryService(fixture.db);
    final archived = await categories.createCategory(
      name: 'Archived expense',
      kind: 'expense',
    );
    await categories.archiveCategory(archived);
    final health = await (fixture.db.select(
      fixture.db.categories,
    )..where((c) => c.name.equals('Health'))).getSingle();
    await open(tester);
    await tap(tester, find.byTooltip('Add schedule'));
    expect(find.text('Food'), findsOneWidget);
    expect(find.text('Health'), findsNothing);
    await tap(tester, find.text('More'));
    final sheet = find.byType(BottomSheet);
    final list = tester.widget<ListView>(
      find.descendant(of: sheet, matching: find.byType(ListView)),
    );
    final rows = (list.childrenDelegate as SliverChildListDelegate).children;
    final labels = rows.whereType<ListTile>().map(
      (row) => (row.title as Text).data,
    );
    expect(labels, contains('New category'));
    expect(labels, isNot(contains('Archived expense')));
    final choice = find.descendant(of: sheet, matching: find.text('Health'));
    await tester.scrollUntilVisible(
      choice,
      100,
      scrollable: find.descendant(of: sheet, matching: find.byType(Scrollable)),
    );
    await tap(tester, choice);
    expect(find.text('Health'), findsOneWidget);
    final tile = find.ancestor(
      of: find.text('Health'),
      matching: find.byType(Material),
    );
    final colors = Theme.of(tester.element(find.text('Health')))
        .extension<AppColors>()!;
    expect(tester.widgetList<Material>(tile).first.color, colors.brass);
    await tester.enterText(key('upcoming-editor-amount'), '40');
    await tap(tester, find.text('Save'));
    final saved = (await tester.runAsync(
      () => fixture.db.select(fixture.db.upcomingSchedules).get(),
    ))!.single;
    expect((saved.kind, saved.categoryId), ('expense', health.id));
    expect(await entries(tester), isEmpty);
  });

  testWidgets('Add schedule switches kinds and saves a new Income tile', (
    tester,
  ) async {
    await open(tester);
    await tap(tester, find.byTooltip('Add schedule'));
    await tap(tester, find.text('Groceries'));
    await tap(tester, find.text('Income'));

    expect(find.text('Groceries'), findsNothing);
    expect(find.text('From family'), findsOneWidget);
    final defaultTile = find.text('Scholarship/Stipend');
    final colors = Theme.of(tester.element(defaultTile))
        .extension<AppColors>()!;
    expect(
      tester
          .widgetList<Material>(
            find.ancestor(of: defaultTile, matching: find.byType(Material)),
          )
          .first
          .color,
      colors.brass,
    );
    expect(find.text('More'), findsNothing);
    await tap(tester, find.text('New'));
    await tester.enterText(key('category-name'), 'Schedule bonus');
    await tap(tester, find.text('Save').last);
    expect(find.text('Schedule bonus'), findsOneWidget);
    await tester.enterText(key('upcoming-editor-amount'), '50');
    await tap(tester, find.text('Save'));
    final saved = (await tester.runAsync(
      () => fixture.db.select(fixture.db.upcomingSchedules).get(),
    ))!.single;
    final bonus = (await tester.runAsync(
      () => (fixture.db.select(
        fixture.db.categories,
      )..where((c) => c.name.equals('Schedule bonus'))).getSingle(),
    ))!;
    expect((saved.kind, saved.categoryId), ('income', bonus.id));
    expect(await entries(tester), isEmpty);
  });

  testWidgets(
    'Add schedule Income uses More when there are over eight choices',
    (tester) async {
      final categories = CategoryService(fixture.db);
      for (final name in ['Bonus one', 'Bonus two', 'Bonus three']) {
        await categories.createCategory(name: name, kind: 'income');
      }
      final last = await (fixture.db.select(
        fixture.db.categories,
      )..where((c) => c.name.equals('Bonus three'))).getSingle();
      await open(tester);
      await tap(tester, find.byTooltip('Add schedule'));
      await tap(tester, find.text('Income'));
      expect(find.text('Bonus three'), findsNothing);
      await tap(tester, find.text('More'));
      await tap(tester, find.text('Bonus three'));
      expect(find.text('Bonus three'), findsOneWidget);
      await tester.enterText(key('upcoming-editor-amount'), '60');
      await tap(tester, find.text('Save'));
      final saved = (await tester.runAsync(
        () => fixture.db.select(fixture.db.upcomingSchedules).get(),
      ))!.single;
      expect((saved.kind, saved.categoryId), ('income', last.id));
    },
  );

  testWidgets(
    'add one-time and recurring schedules and edit the rule from tomorrow only',
    (tester) async {
      await open(tester);
      await tap(tester, find.byTooltip('Add schedule'));
      await tester.enterText(key('upcoming-editor-amount'), '40');
      await tester.enterText(key('upcoming-editor-note'), 'One time');
      await tap(tester, find.text('Save'));
      expect(find.text('One time'), findsOneWidget);
      await tap(tester, find.byTooltip('Add schedule'));
      await tester.enterText(key('upcoming-editor-amount'), '90');
      await tester.enterText(key('upcoming-editor-note'), 'Weekly bill');
      await tap(tester, key('upcoming-editor-repeat'));
      await tap(tester, find.text('Weekly'));
      await tap(tester, find.text('Save'));
      await tap(tester, key('upcoming-schedules'));
      await tap(tester, find.text('Weekly bill'));
      expect(find.text('Rule changes take effect tomorrow.'), findsOneWidget);
      await tester.enterText(key('upcoming-editor-amount'), '110');
      await tap(tester, find.text('Save'));
      await tap(tester, find.byTooltip('Back'));
      final rows = (await tester.runAsync(upcoming.occurrences))!;
      final weekly = rows.where((row) => row.note == 'Weekly bill').toList();
      expect(
        (weekly.first.dueDay, weekly.first.amountMinor),
        (dateKey(today), 9000),
      );
      expect(weekly.skip(1).map((row) => row.amountMinor), everyElement(11000));
      expect(weekly[1].dueDay, dateKey(day(7)));
      expect(rows.where((row) => row.note == 'One time'), hasLength(1));
      expect(await entries(tester), isEmpty);
    },
  );

  testWidgets(
    'editing an overdue one-time schedule moves its single affordability deduction',
    (tester) async {
      today = fixture.now = DateTime(2026, 12, 12);
      const name = 'Overdue electricity';
      final id = (await tester.runAsync(() async {
        await AccountService(fixture.db)
            .setOpeningBalance(1, const Money(100000, 'CNY'));
        return schedule(name, -3);
      }))!;
      await open(tester, useFixtureClock: true);
      expect(find.text('Overdue'), findsOneWidget);
      expect(find.text(name), findsOneWidget);
      final original = await occurrence(tester, id);
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(UpcomingScreen)),
      );
      final affordability = scope.read(affordabilityServiceProvider);
      final before = (await tester.runAsync(affordability.calculate))!;
      expect(before.available, const Money(87500, 'CNY'));

      await tap(tester, key('upcoming-schedules'));
      await tap(tester, find.text(name));
      expect(find.text('Edit schedule'), findsOneWidget);
      await tap(tester, find.text('First due date'));
      await tap(tester, find.byTooltip('Switch to input'));
      await tester.enterText(find.byType(TextFormField), '12/20/2026');
      await tap(tester, find.text('OK'));
      await tap(tester, find.text('Save'));
      expect(find.text('Edit schedule'), findsNothing);
      await tap(tester, find.byTooltip('Back'));

      final after = (await tester.runAsync(affordability.calculate))!;
      final pending = (await tester.runAsync(upcoming.pendingOccurrences))!;
      await tester.pumpAndSettle();
      expect(
        (
          visibleItems: find.text(name).evaluate().length,
          overdueHeading: find.text('Overdue').evaluate().length,
          dates: pending.map((row) => row.dueDay).join(', '),
          dueMinor: after.knownDue.minor,
          availableMinor: after.available?.minor,
          ledgerEntries: (await entries(tester)).length,
        ),
        (
          visibleItems: 1,
          overdueHeading: 0,
          dates: '2026-12-20',
          dueMinor: 12500,
          availableMinor: 87500,
          ledgerEntries: 0,
        ),
      );
      expect(pending.single.id, original.id);
      expect(pending.single.revision, original.revision + 1);
    },
  );

  testWidgets(
    'edit this overdue item can reassign it and keeps the next rule intact',
    (tester) async {
      final id = (await tester.runAsync(
        () => schedule('Overdue bill', -1, repeat: UpcomingRepeat.weekly),
      ))!;
      await open(tester);
      await openItem(tester, 'Overdue bill', 'Edit this item');
      await tap(tester, key('upcoming-editor-account'));
      await tap(tester, find.text('Alipay, CNY'));
      await tap(tester, key('upcoming-editor-category'));
      await tap(tester, find.text('Groceries'));
      await tester.enterText(key('upcoming-editor-amount'), '130');
      await tester.enterText(key('upcoming-editor-note'), 'Edited bill');
      await tap(tester, find.text('Save'));
      expect(find.text('Edited bill'), findsOneWidget);
      final rows = (await tester.runAsync(
        () => upcoming.occurrences(scheduleId: id),
      ))!;
      expect(
        (
          rows.first.dueDay,
          rows.first.accountId,
          rows.first.categoryId,
          rows.first.amountMinor,
        ),
        (dateKey(day(-1)), 2, 2, 13000),
      );
      expect(
        (
          rows[1].dueDay,
          rows[1].accountId,
          rows[1].categoryId,
          rows[1].amountMinor,
        ),
        (dateKey(day(6)), 1, 1, 12500),
      );
    },
  );

  testWidgets(
    'Paid and Change amount share a form, cancel leaves it pending, and duplicate Save posts once',
    (tester) async {
      final id = (await tester.runAsync(
        () => schedule('Weekly rent', -1, repeat: UpcomingRepeat.weekly),
      ))!;
      await open(tester);
      await openItem(tester, 'Weekly rent', 'Paid');
      expect(find.text('Payment date'), findsOneWidget);
      expect(find.text('Due date'), findsOneWidget);
      expect(
        tester.widget<TextField>(key('Amount')).controller!.text,
        '125.00',
      );
      expect(
        tester.widget<TextField>(key('Amount')).focusNode!.hasFocus,
        isFalse,
      );
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('WeChat'), findsOneWidget);
      expect(find.text('Food'), findsOneWidget);
      expect(find.text('Weekly rent'), findsOneWidget);
      await tap(tester, find.byTooltip('Close'));
      expect((await occurrence(tester, id)).status, 'pending');
      expect(await entries(tester), isEmpty);

      await openItem(tester, 'Weekly rent', 'Change amount');
      expect(find.text('Payment date'), findsOneWidget);
      expect(
        tester.widget<TextField>(key('Amount')).focusNode!.hasFocus,
        isTrue,
      );
      await tester.enterText(key('Amount'), '140');
      final save = tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Save'))
          .onPressed!;
      save();
      save();
      await tester.pumpAndSettle();
      expect(upcoming.settlementCalls, 1);
      final posted = await occurrence(tester, id);
      final rows = await entries(tester);
      expect(rows, hasLength(1));
      expect(
        (rows.single.id, rows.single.amountMinor),
        (posted.transactionId, 14000),
      );
      expect(dateKey(rows.single.occurredAt), dateKey(today));
      final next = (await tester.runAsync(
        () => upcoming.occurrences(scheduleId: id),
      ))![1];
      expect(
        (next.dueDay, next.amountMinor, next.status),
        (dateKey(day(6)), 12500, 'pending'),
      );
    },
  );

  testWidgets('Received uses the shared form and the edited actual date', (
    tester,
  ) async {
    final id = (await tester.runAsync(
      () => schedule('Stipend', -3, kind: 'income'),
    ))!;
    await open(tester);
    await openItem(tester, 'Stipend', 'Received');
    await tap(tester, find.text('Receipt date'));
    await tap(tester, find.byTooltip('Switch to input'));
    await tester.enterText(find.byType(TextFormField), '02/08/2026');
    await tap(tester, find.text('OK'));
    expect(find.byType(TimePickerDialog), findsOneWidget);
    await tap(tester, find.text('OK'));
    await tap(tester, find.text('Save'));
    final entry = (await entries(tester)).single;
    expect(
      (entry.kind, dateKey(entry.occurredAt), entry.amountMinor),
      ('income', '2026-02-08', 12500),
    );
    expect((await occurrence(tester, id)).dueDay, dateKey(day(-3)));
  });

  testWidgets(
    'archived pending item can be skipped and appears in History without posting',
    (tester) async {
      final id = (await tester.runAsync(() => schedule('Archived bill', 0)))!;
      await tester.runAsync(() => AccountService(fixture.db).archiveAccount(1));
      await open(tester);
      await tap(tester, find.text('Archived bill'));
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Paid'))
            .onPressed,
        isNull,
      );
      expect(find.text('Reassign'), findsOneWidget);
      await tap(tester, find.text('Skip'));
      await tap(tester, find.widgetWithText(FilledButton, 'Skip'));
      expect(find.text('Archived bill'), findsNothing);
      await tap(tester, find.text('History'));
      expect(find.text('Archived bill'), findsOneWidget);
      expect(find.text('Skipped'), findsWidgets);
      expect((await occurrence(tester, id)).status, 'skipped');
      expect(await entries(tester), isEmpty);
    },
  );

  testWidgets(
    'Skip committed while the form is open shows Skipped on Save and never posts',
    (tester) async {
      final id = (await tester.runAsync(() => schedule('Competing bill', 0)))!;
      await open(tester);
      await openItem(tester, 'Competing bill', 'Paid');
      final row = await occurrence(tester, id);
      await tester.runAsync(
        () => upcoming.skip(row.id, expectedRevision: row.revision),
      );
      await tester.pumpAndSettle();
      await tap(tester, find.text('Save'));
      expect(find.text('Skipped'), findsOneWidget);
      expect(find.text('Payment date'), findsNothing);
      expect(await entries(tester), isEmpty);
    },
  );

  testWidgets('a revised item rejects a stale form without posting', (
    tester,
  ) async {
    final id = (await tester.runAsync(() => schedule('Changed bill', 0)))!;
    await open(tester);
    await openItem(tester, 'Changed bill', 'Paid');
    final row = await occurrence(tester, id);
    await tester.runAsync(
      () => upcoming.editOccurrence(
        row.id,
        expectedRevision: row.revision,
        accountId: 1,
        categoryId: 1,
        amount: const Money(14000, 'CNY'),
        note: row.note,
      ),
    );
    await tap(tester, find.text('Save'));
    expect(
      find.text('This upcoming item changed. Review its current details.'),
      findsOneWidget,
    );
    expect(find.text('Payment date'), findsOneWidget);
    expect(await entries(tester), isEmpty);
  });

  testWidgets('archive while settlement is open explains how to reassign', (
    tester,
  ) async {
    final id = (await tester.runAsync(() => schedule('Late archive', 0)))!;
    await open(tester);
    await openItem(tester, 'Late archive', 'Paid');
    await tester.runAsync(() => AccountService(fixture.db).archiveAccount(1));
    await tap(tester, find.text('Save'));
    expect(
      find.text('Close this form and reassign the account to post this item.'),
      findsOneWidget,
    );
    expect((await occurrence(tester, id)).status, 'pending');
    expect(await entries(tester), isEmpty);
  });
}

class _RecordingUpcomingService extends UpcomingService {
  _RecordingUpcomingService(super.db, super.ledger, {super.clock});

  int settlementCalls = 0;

  @override
  Future<UpcomingOccurrence> settle(
    int id, {
    required int expectedRevision,
    Money? amount,
    DateTime? at,
  }) {
    settlementCalls++;
    return super.settle(
      id,
      expectedRevision: expectedRevision,
      amount: amount,
      at: at,
    );
  }
}

class _ReminderBridge implements ReminderAppBridge {
  _ReminderBridge({this.cold});

  final ReminderIntent? cold;
  bool allowed = true;
  final refills = <bool>[];
  final events = StreamController<ReminderIntent>.broadcast();

  @override
  bool get supported => true;
  @override
  Stream<ReminderIntent> get intents => events.stream;
  @override
  Future<ReminderIntent?> initialize() async => cold;
  @override
  Future<bool> isAllowed() async => allowed;
  @override
  Future<bool> requestPermission() async => allowed;
  @override
  Future<void> openSettings() async {}
  @override
  Future<void> enqueue({required bool refill}) async => refills.add(refill);
}
