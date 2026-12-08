import 'package:budget_app/core/money/money.dart';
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
    await tap(tester, key('settings-budget-limits'));
  }

  Future<int> expense(int category, Money amount, {DateTime? at}) =>
      ledger.addExpense(
        accountId: amount.currency == 'PKR' ? 5 : 1,
        categoryId: category,
        amount: amount,
        at: at ?? current,
      );

  Future<void> setPastLimit(int category, Money amount) async {
    budgetClock = past;
    try {
      await budgets.setLimit(category, past, amount);
    } finally {
      budgetClock = current;
    }
  }

  testWidgets('Budget settings set, edit and remove active expense limits', (
    tester,
  ) async {
    await tester.runAsync(() => CategoryService(fixture.db).archiveCategory(2));
    await open(tester);
    await openBudgetSettings(tester);
    expect(key('budget-setting-category-2'), findsNothing);
    expect(find.text('From family'), findsNothing);
    await tap(tester, key('budget-setting-category-1'));
    await tester.enterText(key('budget-limit-amount'), '0');
    await tap(tester, find.text('Save'));
    expect(find.text('Enter a positive limit.'), findsOneWidget);
    await tap(tester, find.text('Currency'));
    await tap(tester, find.text('Rupees PKR'));
    await tester.enterText(key('budget-limit-amount'), '500');
    await tap(tester, find.text('Save'));
    var status = await tester.runAsync(() => budgets.status(current));
    expect(status!.single.limit, const Money(50000, 'PKR'));

    await tap(tester, key('budget-setting-category-1'));
    expect(find.text('Rupees PKR'), findsOneWidget);
    await tester.enterText(key('budget-limit-amount'), '600');
    await tap(tester, find.text('Save'));
    status = await tester.runAsync(() => budgets.status(current));
    expect(status!.single.limit, const Money(60000, 'PKR'));
    await tap(tester, key('budget-setting-category-1'));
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
      await tap(tester, key('budget-warning-levels'));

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
