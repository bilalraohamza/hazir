import 'package:budget_app/app/providers.dart';
import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/features/agent/tools/tool_spec.dart';
import 'package:decimal/decimal.dart';
import 'package:budget_app/features/agent/tools/read_tools.dart';
import 'package:budget_app/features/agent/tools/tool_registry.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/budgets/budget_limit_service.dart';
import 'package:budget_app/features/categories/category_service.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/spending/spending_screen.dart';
import 'package:budget_app/ui/theme/app_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../app/shell_fixture.dart';

void main() {
  late ShellFixture fixture;
  late LedgerService ledger;
  late BudgetLimitService budgets;
  late DateTime current;
  late DateTime past;
  late DateTime budgetClock;

  setUp(() async {
    PackageInfo.setMockInitialValues(
      appName: 'Hazir',
      packageName: 'com.rao.budget_app',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    current = DateTime.now();
    past = DateTime(current.year, current.month - 1, 10, 12);
    budgetClock = current;
    fixture = ShellFixture()..now = current;
    addTearDown(fixture.db.close);
    await fixture.db.seedIfEmpty();
    final fx = FxService(fixture.db, fixture.api, clock: () => fixture.now);
    ledger = LedgerService(fixture.db, fx, clock: () => current);
    budgets = BudgetLimitService(
      fixture.db,
      ledger,
      fx,
      clock: () => budgetClock,
    );
  });

  Finder key(String value) => find.byKey(ValueKey(value));
  Finder row(int id) => key('spending-category-$id');

  Finder inRow(int id, String label) =>
      find.descendant(of: row(id), matching: find.text(label));

  Future<void> open(WidgetTester tester, {Widget? child}) async {
    await tester.binding.setSurfaceSize(const Size(430, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      child == null
          ? fixture.build(ledger: ledger)
          : fixture.build(ledger: ledger, child: child),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    expect(finder, findsOneWidget);
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> openBudgetSettings(WidgetTester tester) async {
    await tap(tester, find.byTooltip('Settings'));
    await tap(tester, key('settings-budget-alerts'));
  }

  Future<int> expense(int category, Money amount, {DateTime? at}) =>
      ledger.addExpense(
        accountId: amount.currency == 'PKR' ? 5 : 1,
        categoryId: category,
        amount: amount,
        at: at ?? current,
      );

  Future<void> legacy(
    String kind,
    String note, {
    int account = 1,
    DateTime? at,
  }) async {
    final seconds = (at ?? current).millisecondsSinceEpoch ~/ 1000;
    await fixture.db.customStatement(
      'INSERT INTO transactions(kind,account_id,amount_minor,currency,occurred_at,created_at,note) VALUES (?,?,?,?,?,?,?)',
      [
        kind,
        account,
        1000,
        account == 5 ? 'PKR' : 'CNY',
        seconds,
        seconds,
        note,
      ],
    );
  }

  for (final brightness in Brightness.values) {
    for (final income in [false, true]) {
      testWidgets(
        'Uncategorized ${income ? "income" : "spending"} drill-down in ${brightness.name}',
        (tester) async {
          final kind = income ? 'income' : 'expense';
          await tester.runAsync(() async {
            await legacy(kind, 'This row');
            await legacy(kind, 'Past row', at: past);
            await legacy(income ? 'expense' : 'income', 'Other kind');
            await ledger.addTransfer(
              fromAccountId: 1,
              toAccountId: 2,
              amount: const Money(500, 'CNY'),
              at: current,
              note: 'Transfer note',
            );
            await budgets.setLimit(1, current, const Money(5000, 'CNY'));
            await budgets.setOverallLimit(current, const Money(10000, 'CNY'));
          });
          await open(
            tester,
            child: MaterialApp(
              theme: buildTheme(brightness),
              home: SpendingScreen(clock: () => current),
            ),
          );
          if (income) await tap(tester, find.text('Income'));
          expect(find.text('Uncategorized'), findsOneWidget);
          await tap(tester, find.text('Uncategorized'));
          expect(find.text('This row'), findsOneWidget);
          for (final note in ['Past row', 'Other kind', 'Transfer note']) {
            expect(find.text(note), findsNothing);
          }
          await tap(tester, find.text('This row'));
          await tap(tester, find.text('Save'));
          expect(find.text('Choose an active category.'), findsOneWidget);
          await tap(tester, find.byTooltip('Close'));
          await tester.runAsync(() async {
            expect(
              (await ledger.entries(noteContains: 'This row'))
                  .single
                  .categoryId,
              isNull,
            );
            expect((await budgets.status(current)).single.spent.minor, 0);
            expect((await budgets.overallStatus(current)).spent.minor, 1000);
          });
          if (!income) {
            await tap(tester, find.text('This row'));
            await tap(tester, find.text('Food'));
            await tap(tester, find.text('Save'));
            expect(find.text('This row'), findsNothing);
            await tester.runAsync(() async {
              expect((await budgets.status(current)).single.spent.minor, 1000);
              expect((await budgets.overallStatus(current)).spent.minor, 1000);
              final spent = await ledger.spending(
                DateTime(current.year, current.month),
                DateTime(current.year, current.month + 1),
              );
              expect(spent.total.minor, 1000);
              expect(spent.categories.single.categoryName, 'Food');
            });
          }
        },
      );
    }
  }

  test(
    'Uncategorized totals match Chat, scope by account and recover missing FX',
    () async {
      await legacy('expense', 'First');
      await legacy('expense', 'Second', account: 2);
      await legacy('expense', 'Foreign', account: 5);
      final filtered = await ledger
          .watchCategoryEntries(
            categoryId: null,
            kind: 'expense',
            month: current,
            accountId: 2,
          )
          .first;
      expect(filtered.map((row) => row.note), ['Second']);
      await expense(1, const Money(3000, 'CNY'));
      final registry = ToolRegistry();
      final fx = FxService(fixture.db, fixture.api, clock: () => current);
      registerReadTools(registry, fixture.db, ledger, fx, clock: () => current);
      final tool = registry.byName('get_spending')!;
      Future<Map<String, Object?>> read([int? account]) async =>
          (await tool.run!({
            'period': 'this_month',
            'account_id': ?account,
          }) as ToolOk).data;

      final data = await read();
      expect(data['total'], containsPair('minor', 5000));
      expect(data['unconverted_count'], 1);
      expect((data['categories'] as List).last, containsPair('count', 3));
      expect((await read(2))['total'], containsPair('minor', 1000));
      expect(
        ((await read(2))['categories'] as List).single,
        containsPair('name', 'Uncategorized'),
      );

      fixture.api.response.complete({
        'CNY': Decimal.fromInt(7),
        'PKR': Decimal.fromInt(280),
      });
      await fx.refreshIfNeeded();
      final fresh = await read();
      expect(fresh['total'], containsPair('minor', 5025));
      expect(fresh['unconverted_count'], 0);
      final status = await ledger.watchSpending(current).first;
      expect(
        status.singleWhere((row) => row.category == null).total.minor,
        2025,
      );
    },
  );

  Future<void> setPastLimit(int category, Money amount) async {
    budgetClock = past;
    try {
      await budgets.setLimit(category, past, amount);
    } finally {
      budgetClock = current;
    }
  }

  for (final resume in [false, true]) {
    testWidgets(
      'Plan follows the local month rollover ${resume ? 'on resume' : 'while open'}',
      (tester) async {
        fixture.now = DateTime(2026, 12, 31, 23, 59, 58);
        budgetClock = fixture.now;
        await tester.runAsync(
          () => budgets.setOverallLimit(fixture.now, const Money(10000, 'CNY')),
        );
        await tester.binding.setSurfaceSize(const Size(430, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          fixture.build(ledger: ledger, upcomingClock: () => fixture.now),
        );
        await tester.pumpAndSettle();
        await tap(tester, find.text('Plan').last);
        expect(find.text('December 2026'), findsOneWidget);
        expect(find.byTooltip('Add budget limit'), findsOneWidget);

        void lifecycle(AppLifecycleState state) =>
            tester.binding.handleAppLifecycleStateChanged(state);
        if (resume) {
          lifecycle(AppLifecycleState.inactive);
          lifecycle(AppLifecycleState.hidden);
          lifecycle(AppLifecycleState.paused);
        }
        fixture.now = DateTime(2027, 1, 1, 0, 0, 1);
        if (resume) {
          lifecycle(AppLifecycleState.hidden);
          lifecycle(AppLifecycleState.inactive);
          lifecycle(AppLifecycleState.resumed);
        } else {
          await tester.pump(const Duration(seconds: 3));
        }
        await tester.pumpAndSettle();

        expect(find.text('January 2027'), findsOneWidget);
        expect(
          tester.widget<ListTile>(key('plan-overall-limit')).onTap,
          isNotNull,
        );
        await tap(tester, find.byTooltip('Add budget limit'));
        expect(find.text('All expenses'), findsOneWidget);
        Navigator.of(tester.element(find.text('All expenses'))).pop();
        await tester.pumpAndSettle();

        await tap(tester, find.byTooltip('Previous month'));
        expect(find.text('December 2026'), findsOneWidget);
        expect(find.byTooltip('Add budget limit'), findsNothing);
        expect(
          tester.widget<ListTile>(key('plan-overall-limit')).onTap,
          isNull,
        );

        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.paused);
        fixture.now = DateTime(2027, 2, 1);
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.resumed);
        await tester.pumpAndSettle();
        expect(find.text('December 2026'), findsOneWidget);
        expect(find.byTooltip('Add budget limit'), findsNothing);
        await tap(tester, find.byTooltip('Next month'));
        expect(find.text('January 2027'), findsOneWidget);
        expect(find.byTooltip('Add budget limit'), findsNothing);
        await tap(tester, find.byTooltip('Next month'));
        expect(find.text('February 2027'), findsOneWidget);
        expect(find.byTooltip('Add budget limit'), findsOneWidget);
      },
    );
  }

  testWidgets('Plan and Chat count expenses without a limit or category ID', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await budgets.setLimit(1, current, const Money(4000, 'CNY'));
      await expense(1, const Money(3000, 'CNY'));
      await expense(2, const Money(2000, 'CNY'));
      await expense(2, const Money(12300, 'PKR'));
      await fixture.db.customStatement(
        "INSERT INTO transactions (kind, account_id, amount_minor, currency, occurred_at, created_at) VALUES ('expense', 1, 1000, 'CNY', ?, ?)",
        [
          current.millisecondsSinceEpoch ~/ 1000,
          current.millisecondsSinceEpoch ~/ 1000,
        ],
      );
    });
    await open(tester);
    await tap(tester, find.text('Plan').last);
    expect(find.text('No overall limit'), findsOneWidget);
    expect(find.byTooltip('Add budget limit'), findsOneWidget);
    expect(find.text('¥60.00'), findsOneWidget);
    expect(find.textContaining('1 entry excluded'), findsOneWidget);
    final scope = ProviderScope.containerOf(
      tester.element(find.text('No overall limit')),
    );
    await tester.runAsync(() async {
      final tool = scope
          .read(toolRegistryProvider)
          .byName('get_budget_status')!;
      final result = await tool.run!({}) as ToolOk;
      expect(
        result.data['overall'],
        containsPair('known_spent', containsPair('minor', 6000)),
      );
      final overall = result.data['overall'] as Map;
      expect(overall['excluded_count'], 1);
      expect(overall['percentage'], isNull);
      expect(overall['remaining'], isNull);
      expect(
        (result.data['budgets'] as List).single['known_spent'],
        containsPair('minor', 3000),
      );
    });
    await tap(tester, find.byTooltip('Add budget limit'));
    await tester.enterText(key('budget-limit-amount'), '120');
    await tap(tester, find.text('Save'));
    expect(find.text('Monthly spending limit'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget); // Food only.
    expect(find.textContaining(' left'), findsNothing);
    final day = current.toIso8601String().substring(0, 10);
    await tester.runAsync(
      () => fixture.db.batch((batch) {
        batch.insertAll(fixture.db.fxSnapshots, [
          for (final (currency, rate) in [('CNY', '6'), ('PKR', '300')])
            FxSnapshotsCompanion.insert(
              day: day,
              currency: currency,
              perUsd: rate,
              fetchedAt: current,
            ),
        ]);
      }),
    );
    await tester.pumpAndSettle();
    expect(find.text('¥62.46'), findsOneWidget);
    expect(find.text('¥57.54 left'), findsOneWidget);
    expect(find.textContaining('entry excluded'), findsNothing);
    await tester.runAsync(() async {
      final tool = scope
          .read(toolRegistryProvider)
          .byName('get_budget_status')!;
      final result = await tool.run!({'scope': 'overall'}) as ToolOk;
      final overall = result.data['overall'] as Map;
      expect(overall['known_spent'], containsPair('minor', 6246));
      expect(overall['remaining'], containsPair('minor', 5754));
      expect(overall['percentage'], '52.05');
    });
  });

  testWidgets(
    'Plan edits inherited overall limits in stored currency and past months stay read-only',
    (tester) async {
      await tester.runAsync(() async {
        budgetClock = past;
        await budgets.setOverallLimit(past, const Money(18000, 'PKR'));
        budgetClock = current;
      });
      await open(tester);
      await tap(tester, find.text('Plan').last);
      await tap(tester, key('plan-overall-limit'));
      expect(find.text('Rupees PKR'), findsOneWidget);
      await tap(tester, find.text('Currency'));
      await tap(tester, find.text('Yuan CNY'));
      await tester.enterText(key('budget-limit-amount'), '120');
      await tap(tester, find.text('Save'));
      expect(
        await tester.runAsync(() => budgets.overallLimit(current)),
        const Money(12000, 'CNY'),
      );
      await tap(tester, find.byTooltip('Previous month'));
      expect(find.byTooltip('Add budget limit'), findsNothing);
      final row = tester.widget<ListTile>(key('plan-overall-limit'));
      expect(row.onTap, isNull);
      expect(
        await tester.runAsync(() => budgets.overallLimit(past)),
        const Money(18000, 'PKR'),
      );
      await tap(tester, find.byTooltip('Next month'));
      await tap(tester, key('plan-overall-limit'));
      await tap(tester, find.text('Remove limit'));
      expect(find.text('No overall limit'), findsOneWidget);
      await tap(tester, find.byTooltip('Add budget limit'));
      expect(find.text('Yuan CNY'), findsOneWidget);
      expect(find.text('All expenses'), findsOneWidget);
    },
  );

  testWidgets('Plan sets, edits and removes active expense category limits', (
    tester,
  ) async {
    await tester.runAsync(() => CategoryService(fixture.db).archiveCategory(2));
    await open(tester);
    await tap(tester, find.text('Plan').last);
    await tap(tester, find.byTooltip('Add budget limit'));
    await tap(tester, find.text('Category'));
    expect(key('budget-picker-category-2'), findsNothing);
    expect(find.text('From family'), findsNothing);
    await tap(tester, key('budget-picker-category-1'));
    await tester.enterText(key('budget-limit-amount'), '0');
    await tap(tester, find.text('Save'));
    expect(find.text('Enter a positive limit.'), findsOneWidget);
    await tap(tester, find.text('Currency'));
    await tap(tester, find.text('Rupees PKR'));
    await tester.enterText(key('budget-limit-amount'), '500');
    await tap(tester, find.text('Save'));
    var status = await tester.runAsync(() => budgets.status(current));
    expect(status!.single.limit, const Money(50000, 'PKR'));

    await tap(tester, key('plan-category-limit-1'));
    expect(find.text('Rupees PKR'), findsOneWidget);
    await tester.enterText(key('budget-limit-amount'), '600');
    await tap(tester, find.text('Save'));
    status = await tester.runAsync(() => budgets.status(current));
    expect(status!.single.limit, const Money(60000, 'PKR'));
    await tap(tester, key('plan-category-limit-1'));
    await tap(tester, find.text('Remove limit'));
    status = await tester.runAsync(() => budgets.status(current));
    expect(status, isEmpty);
  });

  testWidgets(
    'Warning levels validate, persist together and refresh a past month',
    (tester) async {
      await tester.runAsync(() async {
        await setPastLimit(1, const Money(10000, 'CNY'));
        await expense(1, const Money(6500, 'CNY'), at: past);
      });
      await open(tester);
      await tap(tester, find.text('Cash flow').last);
      await tap(tester, find.byTooltip('Previous month'));
      await openBudgetSettings(tester);
      expect(find.text('50% / 80% / 100%'), findsOneWidget);

      final validation = find.text(
        'Enter three increasing whole percentages from 1 to 100.',
      );
      for (final (first, second, third) in [
        ('', '70', '90'),
        ('40.5', '70', '90'),
        ('40', '40', '90'),
        ('70', '40', '90'),
        ('0', '70', '90'),
        ('40', '70', '101'),
      ]) {
        await tester.enterText(key('budget-warning-level-1'), first);
        await tester.enterText(key('budget-warning-level-2'), second);
        await tester.enterText(key('budget-warning-level-3'), third);
        await tap(tester, find.text('Save'));
        expect(validation, findsOneWidget);
        final stored = await tester.runAsync(
          () => fixture.db.select(fixture.db.settings).get(),
        );
        expect(
          stored!.where((setting) => setting.key == 'budgetWarningThresholds'),
          isEmpty,
        );
      }

      await tester.enterText(key('budget-warning-level-1'), '40');
      await tester.enterText(key('budget-warning-level-2'), '70');
      await tester.enterText(key('budget-warning-level-3'), '90');
      await tap(tester, find.text('Save'));
      expect(find.text('40% / 70% / 90%'), findsOneWidget);
      final stored = await tester.runAsync(
        () => fixture.db.select(fixture.db.settings).get(),
      );
      expect(
        stored!
            .singleWhere((setting) => setting.key == 'budgetWarningThresholds')
            .value,
        '[40,70,90]',
      );
      await tap(tester, find.byTooltip('Back'));
      expect(inRow(1, '65%'), findsOneWidget);
      expect(inRow(1, '40% level reached'), findsOneWidget);
      await tap(tester, find.byTooltip('Next month'));
      expect(inRow(1, '¥0.00 of ¥100.00 used'), findsOneWidget);
      expect(inRow(1, '0%'), findsOneWidget);
      await tester.runAsync(() => expense(1, const Money(7000, 'CNY')));
      await tester.pumpAndSettle();
      expect(inRow(1, '70% level reached'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(fixture.build(ledger: ledger));
      await tester.pumpAndSettle();
      await openBudgetSettings(tester);
      expect(find.text('40% / 70% / 90%'), findsOneWidget);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      'Spending separates budget progress and share in ${brightness.name}',
      (tester) async {
        await tester.runAsync(() async {
          await budgets.setLimit(1, current, const Money(10000, 'CNY'));
          await budgets.setLimit(3, current, const Money(50000, 'PKR'));
          await expense(1, const Money(12500, 'CNY'));
          await expense(2, const Money(12500, 'CNY'));
        });
        await open(
          tester,
          child: MaterialApp(
            theme: buildTheme(brightness),
            home: SpendingScreen(clock: () => current),
          ),
        );
        expect(inRow(1, 'Budget'), findsOneWidget);
        expect(inRow(1, '¥125.00 of ¥100.00 used'), findsOneWidget);
        expect(inRow(1, '125%'), findsOneWidget);
        expect(
          tester
              .widget<FractionallySizedBox>(key('spending-share-1'))
              .widthFactor,
          0.5,
        );
        expect(
          tester
              .widget<FractionallySizedBox>(key('spending-budget-fill-1'))
              .widthFactor,
          1,
        );
        expect(
          tester.getTopLeft(row(3)).dy,
          greaterThan(tester.getTopLeft(row(2)).dy),
        );
        expect(inRow(3, '\u20a80.00 of \u20a8500.00 used'), findsOneWidget);
        await tap(tester, row(3));
        expect(find.text('No entries this month.'), findsOneWidget);
        await tap(tester, find.byTooltip('Back'));
        await tap(tester, find.text('Income'));
        expect(find.text('Budget'), findsNothing);
        expect(find.text('Add income'), findsOneWidget);
        await tap(tester, find.text('Spending'));
        expect(inRow(1, '125%'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'Budget conversion stays incomplete until the exact local quote arrives',
    (tester) async {
      await tester.runAsync(() async {
        await budgets.setLimit(1, current, const Money(10000, 'CNY'));
        await expense(1, const Money(6500, 'CNY'));
        await expense(1, const Money(75000, 'PKR'));
      });
      await open(tester);
      await tap(tester, find.text('Cash flow').last);
      expect(inRow(1, '¥65.00 of ¥100.00 counted'), findsOneWidget);
      expect(inRow(1, '1 entry awaiting an exchange rate'), findsOneWidget);
      expect(inRow(1, '65%'), findsNothing);
      expect(inRow(1, '50% level reached'), findsNothing);
      expect(key('spending-budget-fill-1'), findsNothing);
      await tester.runAsync(
        () => fixture.db.batch((batch) {
          final day = current.toIso8601String().split('T').first;
          for (final (currency, rate) in [('CNY', '6'), ('PKR', '300')]) {
            batch.insert(
              fixture.db.fxSnapshots,
              FxSnapshotsCompanion.insert(
                day: day,
                currency: currency,
                perUsd: rate,
                fetchedAt: current,
              ),
            );
          }
        }),
      );
      await tester.pumpAndSettle();
      expect(inRow(1, '¥80.00 of ¥100.00 used'), findsOneWidget);
      expect(inRow(1, '80%'), findsOneWidget);
      expect(inRow(1, '80% level reached'), findsOneWidget);
      expect(inRow(1, '1 entry awaiting an exchange rate'), findsNothing);
    },
  );

  testWidgets(
    'Zero-expense rollover keeps Add and archived limits stay in past months',
    (tester) async {
      await tester.runAsync(() async {
        await setPastLimit(1, const Money(10000, 'CNY'));
        await setPastLimit(3, const Money(50000, 'PKR'));
        await expense(1, const Money(6500, 'CNY'), at: past);
        await CategoryService(fixture.db).archiveCategory(3);
        await budgets.setLimit(1, current, const Money(12000, 'CNY'));
      });
      await open(tester);
      await tap(tester, find.text('Cash flow').last);
      expect(inRow(1, '¥0.00 of ¥120.00 used'), findsOneWidget);
      expect(row(3), findsNothing);
      expect(find.text('Add expense'), findsOneWidget);
      await tap(tester, find.byTooltip('Previous month'));
      expect(inRow(1, '¥65.00 of ¥100.00 used'), findsOneWidget);
      expect(inRow(3, '\u20a80.00 of \u20a8500.00 used'), findsOneWidget);
      expect(find.text('Edit limit'), findsNothing);
    },
  );

  for (final hasEntries in [false, true]) {
    testWidgets(
      'Deleting a category with historical limits and ${hasEntries ? 'a move' : 'zero entries'} explains the loss and offers Undo',
      (tester) async {
        await tester.runAsync(() async {
          await setPastLimit(1, const Money(10000, 'CNY'));
          await budgets.removeLimit(1, current);
          await budgets.setLimit(2, current, const Money(50000, 'PKR'));
          if (hasEntries) await expense(1, const Money(2800, 'CNY'));
        });
        await open(tester);
        await tap(tester, find.byTooltip('Settings'));
        await tap(tester, find.text('Categories'));
        await tap(tester, key('category-1'));
        await tap(tester, find.text('Archive'));
        final archiveCopy = find
            .text('Existing entries and budget limit history will be kept.')
            .evaluate()
            .isNotEmpty;
        await tap(tester, find.text('Cancel'));
        await tap(tester, find.text('Delete category'));
        final deleteCopy = find.text(
          'This also deletes the budget limit history for Food.',
        );
        if (deleteCopy.evaluate().isEmpty) {
          await tap(tester, find.text('Cancel'));
          fail(
            'The delete confirmation does not explain the loss of budget limit history.',
          );
        }
        expect(archiveCopy, isTrue);
        if (hasEntries) {
          await tap(tester, key('move-category-picker'));
          await tap(tester, find.text('Groceries').last);
          expect(
            find.text('The budget limit for Groceries stays as it is.'),
            findsOneWidget,
          );
        }
        await tap(
          tester,
          find.widgetWithText(
            FilledButton,
            hasEntries ? 'Move 1 entry and delete' : 'Delete category',
          ),
        );
        final destination = await tester.runAsync(
          () => budgets.status(current),
        );
        expect(destination!.single.limit, const Money(50000, 'PKR'));
        var historical = await tester.runAsync(() => budgets.status(past));
        expect(historical, isEmpty);
        await tap(tester, find.text('Undo'));
        historical = await tester.runAsync(() => budgets.status(past));
        expect(historical!.single.limit, const Money(10000, 'CNY'));
        final restored = await tester.runAsync(() => budgets.status(current));
        expect(restored!.single.category.id, 2);
        final transactions = await tester.runAsync(
          () => fixture.db.select(fixture.db.transactions).get(),
        );
        if (hasEntries) expect(transactions!.single.categoryId, 1);
      },
    );
  }
}
