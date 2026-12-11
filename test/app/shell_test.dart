import 'package:budget_app/app/providers.dart';
import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/features/agent/chat/chat_screen.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/entry/entry_form_screen.dart';
import 'package:budget_app/features/settings/budget_limits_screen.dart';
import 'package:budget_app/features/settings/settings_screen.dart';
import 'package:budget_app/features/spending/spending_screen.dart';
import 'package:budget_app/features/wealth/wealth_screen.dart';
import 'package:budget_app/ui/theme/app_colors.dart';
import 'package:budget_app/ui/widgets/tab_header.dart';
import 'package:budget_app/ui/widgets/upcoming_account_review.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import 'shell_fixture.dart';

void main() {
  late ShellFixture fixture;
  setUp(() {
    fixture = ShellFixture();
    addTearDown(fixture.db.close);
  });
  Future<void> start(WidgetTester tester) async {
    await tester.pumpWidget(fixture.build());
    await tester.pumpAndSettle();
  }

  for (final brightness in Brightness.values) {
    testWidgets(
      'opens Chat and switches between Wealth and Cash flow in ${brightness.name} mode',
      (tester) async {
        tester.platformDispatcher.platformBrightnessTestValue = brightness;
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        await start(tester);
        expect(find.byType(ChatScreen), findsOneWidget);
        await tester.tap(find.text('Wealth').last);
        await tester.pumpAndSettle();
        final wealth = find.byType(WealthScreen);
        expect(wealth, findsOneWidget);
        final wealthTitle = find.descendant(
          of: wealth,
          matching: find.text('Wealth'),
        );
        expect(wealthTitle, findsOneWidget);
        expect(
          tester.getBottomLeft(wealthTitle).dy,
          lessThan(
            tester.getTopLeft(find.text('Everything you have, in yuan')).dy,
          ),
        );
        final original = tester.element(wealth);
        final theme = Theme.of(original);
        expect(theme.brightness, brightness);
        final colors = theme.extension<AppColors>()!;
        final wallet = tester.widget<PhosphorIcon>(
          find.byWidgetPredicate(
            (w) => w is PhosphorIcon && w.icon == PhosphorIconsDuotone.wallet,
          ),
        );
        expect(wallet.color, colors.onBrass);
        expect(wallet.duotoneSecondaryOpacity, .3);
        await tester.tap(find.byTooltip('Settings'));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Cash flow').last);
        await tester.pumpAndSettle();
        final spending = find.byType(SpendingScreen);
        expect(spending, findsOneWidget);
        expect(
          find.descendant(of: spending, matching: find.text('Cash flow')),
          findsOneWidget,
        );
        await tester.tap(find.byTooltip('Settings'));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Wealth').last);
        await tester.pumpAndSettle();
        expect(tester.element(wealth), same(original));
      },
    );
  }
  testWidgets('Cash flow has an explicit branch and Spending redirects to it', (
    tester,
  ) async {
    await start(tester);
    final router = GoRouter.of(tester.element(find.byType(ChatScreen)));
    router.go('/spending?source=bookmark');
    await tester.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, '/cashflow');
    expect(
      router.routeInformationProvider.value.uri.queryParameters['source'],
      'bookmark',
    );
    expect(find.byType(SpendingScreen), findsOneWidget);
    final tab = find.text('Cash flow').last;
    expect(tab, findsOneWidget);
    await tester.tap(find.text('Wealth').last);
    await tester.pumpAndSettle();
    await tester.tap(tab);
    await tester.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, '/cashflow');
    expect(find.textContaining('Spent in '), findsOneWidget);
  });

  testWidgets(
    'Plan navigation defaults to Budgets and restores the selected section',
    (tester) async {
      await start(tester);
      final router = GoRouter.of(tester.element(find.byType(ChatScreen)));
      final bar = tester
          .widgetList<Scaffold>(find.byType(Scaffold))
          .firstWhere((scaffold) => scaffold.bottomNavigationBar != null)
          .bottomNavigationBar!;
      final labels = find.descendant(
        of: find.byWidget(bar),
        matching: find.byType(Text),
      );
      expect(tester.widgetList<Text>(labels).map((text) => text.data), [
        'Chat',
        'Wealth',
        'Cash flow',
        'Plan',
      ]);

      await tester.tap(find.text('Plan').last);
      await tester.pumpAndSettle();
      expect(router.routeInformationProvider.value.uri.toString(), '/plan');
      expect(find.text('Manage budget limits'), findsOneWidget);
      await tester.tap(find.text('Manage budget limits'));
      await tester.pumpAndSettle();
      expect(find.byType(BudgetLimitsScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Manage budget limits'), findsOneWidget);

      await tester.tap(find.text('Upcoming'));
      await tester.pumpAndSettle();
      expect(find.text('No upcoming items yet.'), findsOneWidget);
      expect(find.byTooltip('Add schedule'), findsOneWidget);
      await tester.tap(find.text('Savings goals'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Save toward things'), findsOneWidget);
      expect(find.byTooltip('Add schedule'), findsNothing);
      await tester.tap(find.text('Wealth').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Plan'));
      await tester.pumpAndSettle();
      expect(
        router.routeInformationProvider.value.uri.toString(),
        '/plan?section=savings',
      );
      expect(find.textContaining('Save toward things'), findsOneWidget);
    },
  );

  testWidgets(
    'Plan legacy links and account review select the intended section',
    (tester) async {
      await start(tester);
      final chat = tester.element(find.byType(ChatScreen));
      final router = GoRouter.of(chat);
      router.go('/goals?source=bookmark');
      await tester.pumpAndSettle();
      expect(router.routeInformationProvider.value.uri.path, '/plan');
      expect(router.routeInformationProvider.value.uri.queryParameters, {
        'source': 'bookmark',
        'section': 'savings',
      });
      expect(find.textContaining('Save toward things'), findsOneWidget);

      router.go('/upcoming');
      await tester.pumpAndSettle();
      expect(
        router.routeInformationProvider.value.uri.toString(),
        '/plan?section=upcoming',
      );
      expect(find.text('No upcoming items yet.'), findsOneWidget);

      router.go('/chat');
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(ChatScreen));
      showUpcomingAccountReview(context, (schedules: [], pending: []));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open Upcoming'));
      await tester.pumpAndSettle();
      expect(
        router.routeInformationProvider.value.uri.toString(),
        '/plan?section=upcoming',
      );
      expect(find.text('No upcoming items yet.'), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('Plan switch keeps stable labels in ${brightness.name}', (
      tester,
    ) async {
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      tester.platformDispatcher.textScaleFactorTestValue = 1.25;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.binding.setSurfaceSize(const Size(360, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await start(tester);
      await tester.tap(find.text('Plan'));
      await tester.pumpAndSettle();
      final header = find.byType(TabHeader);
      final labels = ['Budgets', 'Upcoming', 'Savings goals'];
      Finder label(String text) =>
          find.descendant(of: header, matching: find.text(text));
      final rects = labels.map((text) => tester.getRect(label(text))).toList();
      final gearCenter = tester.getCenter(find.byTooltip('Settings'));
      final indicator = find.byKey(const Key('brass-toggle-indicator'));
      final originalIndicator = tester.element(indicator);
      for (final text in labels.skip(1)) {
        final start = tester.getCenter(indicator).dx;
        await tester.tap(label(text));
        await tester.pump();
        expect(tester.element(indicator), same(originalIndicator));
        expect(tester.getCenter(indicator).dx, start);
        expect(labels.map((value) => tester.getRect(label(value))), rects);
        await tester.pump(const Duration(milliseconds: 80));
        final midway = tester.getCenter(indicator).dx;
        expect(midway, greaterThan(start));
        await tester.pumpAndSettle();
        expect(tester.getCenter(indicator).dx, greaterThan(midway));
        expect(labels.map((value) => tester.getRect(label(value))), rects);
        expect(tester.getCenter(find.byTooltip('Settings')), gearCenter);
      }
    });
  }

  testWidgets('Chat opens full-screen entry and accepts a transfer link', (
    tester,
  ) async {
    await start(tester);
    await tester.tap(find.byTooltip('Add entry'));
    await tester.pumpAndSettle();
    final entry = find.byType(EntryFormScreen);
    expect(tester.widget<EntryFormScreen>(entry).initialKind, 'expense');
    expect(find.text('Plan'), findsNothing);
    GoRouter.of(tester.element(entry)).go('/entry?kind=transfer');
    await tester.pumpAndSettle();
    expect(tester.widget<EntryFormScreen>(entry).initialKind, 'transfer');
  });
  testWidgets('seeded shell opens during refresh and refreshes on resume', (
    tester,
  ) async {
    await start(tester);
    expect(find.byType(ChatScreen), findsOneWidget);
    final accounts = fixture.db.select(fixture.db.accounts).get();
    await tester.pump();
    expect(await accounts, hasLength(9));
    expect(fixture.api.calls, 1);
    fixture.api.response.complete({});
    await tester.pumpAndSettle();
    fixture.now = fixture.now.add(const Duration(days: 1));
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(fixture.api.calls, 2);
  });

  testWidgets(
    'all tab gears align with Chat below the status bar through collapse',
    (tester) async {
      const statusBar = 27.0;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(430, 550);
      tester.view.viewPadding = const FakeViewPadding(top: statusBar);
      tester.view.padding = const FakeViewPadding(top: statusBar);
      addTearDown(tester.view.reset);
      await start(tester);

      final scope = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      final today = scope.read(upcomingClockProvider)();
      final upcoming = scope.read(upcomingServiceProvider);
      for (var day = 1; day <= 12; day++) {
        await upcoming.createSchedule(
          TransactionDraft(
            kind: 'expense',
            accountId: 1,
            categoryId: 1,
            amount: const Money(2500, 'CNY'),
            at: DateTime(today.year, today.month, today.day + day),
          ),
        );
      }

      final gear = find.byTooltip('Settings');
      final chatCenter = tester.getCenter(gear);
      expect(chatCenter.dy - statusBar, 28);
      Future<void> checkGear(String state) async {
        expect(tester.getCenter(gear), chatCenter, reason: state);
        expect(tester.getSize(gear), const Size(48, 48));
        expect(gear.hitTestable(), findsOneWidget);
        await tester.tap(gear);
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
      }

      await checkGear('Chat');
      for (final tab in ['Wealth', 'Cash flow', 'Plan']) {
        await tester.tap(find.text(tab).last);
        await tester.pumpAndSettle();
        if (tab == 'Plan') {
          await tester.tap(find.text('Upcoming'));
          await tester.pumpAndSettle();
        }
        final header = find.byType(TabHeader);
        final title = find.descendant(of: header, matching: find.text(tab));
        expect(tester.widget<Text>(title).style!.fontSize, 30);
        await checkGear('$tab expanded');

        final scroll = find.ancestor(
          of: header,
          matching: find.byType(CustomScrollView),
        );
        await tester.dragFrom(
          tester.getTopLeft(scroll) + const Offset(105, 235),
          const Offset(0, -160),
        );
        await tester.pumpAndSettle();

        expect(tester.widget<Text>(title).style!.fontSize, closeTo(19, .01));
        await checkGear('$tab collapsed');

        if (tab == 'Cash flow') {
          final income = find.descendant(
            of: header,
            matching: find.text('Income'),
          );
          expect(income.hitTestable(), findsOneWidget);
          await tester.tap(income);
          await tester.pumpAndSettle();
          expect(find.textContaining('Earned in '), findsOneWidget);
          final previous = find.byTooltip('Previous month');
          expect(previous.hitTestable(), findsOneWidget);
          await tester.tap(previous);
          await tester.pumpAndSettle();
          expect(find.byTooltip('Next month').hitTestable(), findsOneWidget);
        }
      }
    },
  );

  testWidgets(
    'Wealth and Cash flow align their add buttons and open preset kinds',
    (tester) async {
      await start(tester);
      await tester.tap(find.text('Wealth'));
      await tester.pumpAndSettle();
      final add = find.byTooltip('Add entry');
      final center = tester.getCenter(add);
      for (final (tab, kind) in [
        ('Wealth', 'transfer'),
        ('Cash flow', 'expense'),
      ]) {
        await tester.tap(find.text(tab).last);
        await tester.pumpAndSettle();
        expect(tester.getCenter(add), center, reason: tab);
        expect(tester.getSize(add), const Size(56, 56));
        await tester.tap(add);
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<EntryFormScreen>(find.byType(EntryFormScreen))
              .initialKind,
          kind,
        );
        await tester.tap(find.byTooltip('Close'));
        await tester.pumpAndSettle();
      }
    },
  );

  Future<void> openScrollableWealth(WidgetTester tester) async {
    tester.view.padding = const FakeViewPadding(bottom: 24);
    tester.view.viewPadding = const FakeViewPadding(bottom: 24);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewPadding);
    await tester.binding.setSurfaceSize(const Size(400, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await start(tester);
    await tester.tap(find.text('Wealth'));
    await tester.pumpAndSettle();
  }

  final wealthScroll = find.descendant(
    of: find.byType(WealthScreen),
    matching: find.byType(Scrollable),
  );
  final addButton = find.byTooltip('Add entry');

  testWidgets('Wealth title collapses and keeps the settings gear pinned', (
    tester,
  ) async {
    await openScrollableWealth(tester);
    final title = find.descendant(
      of: find.byType(WealthScreen),
      matching: find.text('Wealth'),
    );
    expect(tester.widget<Text>(title).style!.fontSize, 30);
    final expandedGear = tester.getCenter(find.byTooltip('Settings'));
    final position = tester.state<ScrollableState>(wealthScroll).position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(title).style!.fontSize, 19);
    final collapsedGear = tester.getCenter(find.byTooltip('Settings'));
    expect(collapsedGear, expandedGear);
    expect(find.byTooltip('Settings').hitTestable(), findsOneWidget);
  });

  testWidgets(
    'Wealth last row clears the visible add button after scrolling to the bottom',
    (tester) async {
      await openScrollableWealth(tester);
      final position = tester.state<ScrollableState>(wealthScroll).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();

      final lastRow = find
          .ancestor(
            of: find.text('Add account'),
            matching: find.byType(InkWell),
          )
          .first;
      final button = tester.getRect(addButton);
      expect(button.bottom, lessThan(tester.getTopLeft(find.text('Plan')).dy));
      expect(tester.getRect(lastRow).bottom, lessThanOrEqualTo(button.top));
    },
  );

  testWidgets(
    'scrolling down slides the add button out and scrolling up brings it back',
    (tester) async {
      await openScrollableWealth(tester);
      final original = tester.getRect(addButton);
      await tester.timedDrag(
        wealthScroll,
        const Offset(0, -180),
        const Duration(milliseconds: 100),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final partial = tester.getRect(addButton);
      expect(partial.top, greaterThan(original.top));
      expect(partial.top, lessThan(tester.getRect(wealthScroll).bottom));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(addButton).top,
        greaterThanOrEqualTo(tester.getRect(wealthScroll).bottom),
      );
      await tester.drag(wealthScroll, const Offset(0, 90));
      await tester.pumpAndSettle();
      expect(tester.getRect(addButton), original);

      await tester.drag(wealthScroll, const Offset(0, -120));
      await tester.pumpAndSettle();
      final position = tester.state<ScrollableState>(wealthScroll).position;
      position.jumpTo(position.minScrollExtent);
      await tester.pumpAndSettle();
      expect(tester.getRect(addButton), original);
    },
  );

  testWidgets(
    'reduced motion hides and shows the add button without animation',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await openScrollableWealth(tester);
      final original = tester.getRect(addButton);
      await tester.timedDrag(
        wealthScroll,
        const Offset(0, -180),
        const Duration(milliseconds: 100),
      );
      await tester.pump();
      expect(
        tester.getRect(addButton).top,
        greaterThanOrEqualTo(tester.getRect(wealthScroll).bottom),
      );
      await tester.drag(wealthScroll, const Offset(0, 90));
      await tester.pump();
      expect(tester.getRect(addButton), original);
    },
  );

  testWidgets(
    'dark theme applies immediately and survives rebuilding the app',
    (tester) async {
      await start(tester);
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dark'));
      await tester.pumpAndSettle();
      expect(
        Theme.of(tester.element(find.byType(SettingsScreen)))
            .extension<AppColors>(),
        AppColors.dark,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await start(tester);
      expect(
        Theme.of(tester.element(find.byType(ChatScreen)))
            .extension<AppColors>(),
        AppColors.dark,
      );
    },
  );
}
