import 'dart:async';

import 'package:budget_app/app/providers.dart';
import 'package:budget_app/app/router.dart';
import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/features/accounts/account_service.dart';
import 'package:budget_app/features/categories/category_service.dart';
import 'package:budget_app/features/entry/entry_form_screen.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/ledger/deletion_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/ui/theme/app_colors.dart';
import 'package:budget_app/ui/theme/app_theme.dart';
import 'package:budget_app/ui/widgets/amount_text.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/shell_fixture.dart';

void main() {
  late ShellFixture fixture;
  late GoRouter router;
  late LedgerService ledger;
  late DateTime now, month, previous;

  final add = find.byTooltip('Add entry');
  final out = find.byKey(const Key('entries-out'));
  final into = find.byKey(const Key('entries-in'));
  final net = find.byKey(const Key('entries-net'));
  final search = find.byKey(const Key('entries-search'));
  final scrollable = find.byType(Scrollable).first;

  Finder chip(String dimension) => find.byKey(ValueKey('entries-$dimension'));
  Finder row(int id) => find.byKey(ValueKey('entries-row-$id'));

  setUp(() async {
    fixture = ShellFixture();
    addTearDown(fixture.db.close);
    now = DateTime.now();
    month = DateTime(now.year, now.month);
    previous = DateTime(now.year, now.month - 1);
    await fixture.db.seedIfEmpty();
    ledger = LedgerService(fixture.db, FxService(fixture.db, fixture.api));
  });

  Future<int> expense(
    String note, {
    int account = 1,
    int category = 1,
    DateTime? at,
    Money amount = const Money(2800, 'CNY'),
  }) => ledger.addExpense(
    accountId: account,
    categoryId: category,
    amount: amount,
    note: note,
    at: at ?? now,
  );

  Future<void> open(
    WidgetTester tester, {
    String location = '/entries',
    Brightness brightness = Brightness.light,
    DeletionService? deletion,
  }) async {
    await tester.binding.setSurfaceSize(const Size(430, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    router = buildRouter()..go(location);
    addTearDown(router.dispose);
    await tester.pumpWidget(
      fixture.build(
        ledger: ledger,
        child: ProviderScope(
          overrides: [
            if (deletion != null)
              deletionServiceProvider.overrideWithValue(deletion),
          ],
          child: MaterialApp.router(
            theme: buildTheme(brightness),
            routerConfig: router,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  final pickerOptions = find.byKey(const Key('entry-filter-options'));
  Finder pickerChoice(String label) =>
      find.descendant(of: pickerOptions, matching: find.text(label));

  Future<void> revealChoice(WidgetTester tester, String label) async {
    final option = pickerChoice(label);
    if (option.hitTestable().evaluate().isNotEmpty) return;
    final list = find
        .descendant(of: pickerOptions, matching: find.byType(Scrollable))
        .first;
    final position = tester.state<ScrollableState>(list).position;
    while (position.extentAfter > 0 &&
        option.hitTestable().evaluate().isEmpty) {
      position.jumpTo(
        (position.pixels + 260).clamp(0, position.maxScrollExtent),
      );
      await tester.pumpAndSettle();
    }
    await tester.ensureVisible(option);
    await tester.pumpAndSettle();
  }

  Future<void> pick(WidgetTester tester, String dimension, String label) async {
    await tap(tester, chip(dimension));
    await revealChoice(tester, label);
    await tap(tester, pickerChoice(label));
  }

  Future<void> pickPastMonth(WidgetTester tester) async {
    await tap(tester, chip('month'));
    if (previous.year < now.year) {
      await tap(tester, find.byTooltip('Previous year'));
    }
    final label = DateFormat.MMMM().format(previous);
    await revealChoice(tester, label);
    await tap(tester, pickerChoice(label));
  }

  AmountText amount(WidgetTester tester, Finder finder) =>
      tester.widget<AmountText>(finder);

  void testEntries(String label, Future<void> Function(WidgetTester) test) {
    testWidgets(label, (tester) async {
      try {
        await test(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  }

  for (final brightness in Brightness.values) {
    testEntries('direct All entries opens unfiltered in ${brightness.name}', (
      tester,
    ) async {
      await expense('Lunch today');
      await expense('Previous month', at: previous);
      await open(tester, brightness: brightness);
      expect(find.text('All entries'), findsOneWidget);
      expect(find.text('All time'), findsOneWidget);
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Previous month'), findsOneWidget);
      expect(find.text('Select'), findsOneWidget);
      final colors = Theme.of(tester.element(out)).extension<AppColors>()!;
      expect(amount(tester, out).m, const Money(-5600, 'CNY'));
      expect(amount(tester, out).color, colors.warning);
      expect(amount(tester, into).color, colors.gain);
      expect(amount(tester, net).color, colors.ink);
      if (brightness == Brightness.dark) {
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
      } else {
        await tap(tester, find.byTooltip('Back'));
      }
      expect(router.routeInformationProvider.value.uri.path, '/cashflow');
    });
  }

  testEntries(
    'a filter change keeps the totals card while the new totals load',
    (tester) async {
      final delayed = _DelayedTotalsLedger(fixture);
      addTearDown(() {
        if (!delayed.release.isCompleted) delayed.release.complete();
      });
      ledger = delayed;
      await expense('Lunch today');
      await open(tester);
      final label = find.text('In');
      final labelRect = tester.getRect(label);
      final controls = find.text('Transfers');
      final controlsRect = tester.getRect(controls);
      await tap(tester, controls);

      expect(delayed.waitingForTotals, isTrue);
      expect(label, findsOneWidget);
      expect(tester.getRect(label), labelRect);
      expect(tester.getRect(controls), controlsRect);
      expect(find.text('Lunch today'), findsNothing);
      expect(find.text('No entries match these filters.'), findsNothing);
      expect(out, findsNothing);

      delayed.release.complete();
      await tester.pumpAndSettle();
      expect(tester.getRect(label), labelRect);
      expect(find.text('No entries match these filters.'), findsOneWidget);
      expect(amount(tester, out).m, const Money(0, 'CNY'));
    },
  );

  testEntries(
    'both Cash flow views open All entries with only the month preset',
    (tester) async {
      await ledger.addIncome(
        accountId: 1,
        amount: const Money(10000, 'CNY'),
        categoryId: 13,
        note: 'Past income',
        at: previous,
      );
      await open(tester, location: '/cashflow');
      await tap(tester, find.byTooltip('Previous month'));
      final label = DateFormat('MMMM y').format(previous);
      for (final income in [false, true]) {
        if (income) {
          await tap(tester, find.widgetWithText(TextButton, 'Income'));
        }
        final link = find.text('All entries');
        expect(find.text('Spending, income and transfers'), findsOneWidget);
        await tester.ensureVisible(link);
        await tap(tester, link);
        expect(
          GoRouterState.of(tester.element(find.text('All entries')))
              .uri
              .queryParameters,
          {'month': DateFormat('yyyy-MM').format(previous)},
        );
        expect(find.text(label), findsOneWidget);
        expect(find.text('Past income'), findsOneWidget);
        if (income) {
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
        } else {
          await tap(tester, find.byTooltip('Back'));
        }
        expect(find.text(label), findsOneWidget);
        expect(
          find.textContaining(income ? 'Earned in ' : 'Spent in '),
          findsOneWidget,
        );
      }
    },
  );

  testEntries(
    'each filter composes with literal debounced search and Clear filters',
    (tester) async {
      final matched = await expense('Save 50%_OFF', account: 2, at: previous);
      final near = await expense('Save 500XOFF', account: 2, at: previous);
      await expense('Current groceries', category: 2);
      final futureMonth = DateTime(now.year + 1, DateTime.january);
      await expense('Future groceries', category: 2, at: futureMonth);
      await ledger.addIncome(
        accountId: 2,
        categoryId: 13,
        amount: const Money(10000, 'CNY'),
        note: 'Past income',
        at: previous,
      );
      await expense('Expense other', category: 12);
      await ledger.addIncome(
        accountId: 1,
        categoryId: 18,
        amount: const Money(1000, 'CNY'),
        note: 'Income other',
        at: now,
      );
      await open(tester);
      await pick(tester, 'category', 'Other (Income)');
      expect(find.text('Income other'), findsOneWidget);
      expect(find.text('Expense other'), findsNothing);
      await pick(tester, 'category', 'All categories');
      await tap(tester, chip('month'));
      await tap(tester, find.byTooltip('Next year'));
      await tap(tester, pickerChoice('January'));
      expect(find.text('Future groceries'), findsOneWidget);
      expect(find.text('Current groceries'), findsNothing);
      await pick(tester, 'month', 'All time');
      await pickPastMonth(tester);
      expect(find.text('Past income'), findsOneWidget);
      expect(find.text('Current groceries'), findsNothing);
      await pick(tester, 'month', 'All time');
      await pick(tester, 'account', 'Alipay');
      expect(find.text('Past income'), findsOneWidget);
      expect(find.text('Current groceries'), findsNothing);
      await pick(tester, 'account', 'All accounts');
      await pick(tester, 'category', 'Food');
      expect(find.text('Past income'), findsNothing);
      expect(find.text('Current groceries'), findsNothing);
      await pick(tester, 'category', 'All categories');
      await tap(tester, find.widgetWithText(TextButton, 'Spending'));
      expect(find.text('Past income'), findsNothing);
      await pickPastMonth(tester);
      expect(find.text('Current groceries'), findsNothing);
      await pick(tester, 'account', 'Alipay');
      await pick(tester, 'category', 'Food');
      expect(row(matched), findsOneWidget);
      expect(row(near), findsOneWidget);
      final selected = EntryFilter(
        kind: EntryKind.expense,
        from: previous,
        to: month,
        accountId: 2,
        categoryId: 1,
        noteContains: '%_off',
      );
      final expected = await tester.runAsync(
        () => ledger.entryTotals(selected),
      );
      await tester.enterText(search, '%_off');
      await tester.pump(const Duration(milliseconds: 249));
      expect(row(near), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pumpAndSettle();
      expect(row(near), findsNothing);
      expect(row(matched), findsOneWidget);
      expect(
        amount(tester, out).m.minor,
        -expected!.moneyOut.convertedSum.minor,
      );
      await tester.enterText(search, 'no matches');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      expect(find.text('No entries match these filters.'), findsOneWidget);
      expect(amount(tester, net).m, const Money(0, 'CNY'));
      await tap(tester, find.text('Clear filters'));
      expect(find.text('All time'), findsOneWidget);
      expect(find.text('All accounts'), findsOneWidget);
      expect(find.text('All categories'), findsOneWidget);
      expect(tester.widget<TextField>(search).controller!.text, isEmpty);
      expect(row(near), findsOneWidget);
      expect(find.text('Past income'), findsOneWidget);
    },
  );

  testEntries(
    'archived pickers check the other filters and retain zero-match selection',
    (tester) async {
      await expense('qualifying text', account: 2, category: 2);
      await expense('different text', account: 3, category: 3);
      final accounts = AccountService(fixture.db);
      await accounts.archiveAccount(2);
      await accounts.archiveAccount(3);
      final categories = CategoryService(fixture.db);
      await categories.archiveCategory(2);
      await categories.archiveCategory(3);
      await open(tester);
      await pick(tester, 'account', 'WeChat');
      await tester.enterText(search, 'qualifying');
      await tap(tester, chip('account'));
      await revealChoice(tester, 'Alipay');
      expect(find.text('Archived'), findsOneWidget);
      expect(pickerChoice('Alipay'), findsOneWidget);
      expect(pickerChoice('Bank card'), findsNothing);
      await tap(tester, pickerChoice('Alipay'));
      await pick(tester, 'category', 'Food');
      await tap(tester, chip('category'));
      await revealChoice(tester, 'Groceries');
      expect(pickerChoice('Groceries'), findsOneWidget);
      expect(pickerChoice('Transport'), findsNothing);
      await tap(tester, pickerChoice('Groceries'));
      await tap(tester, find.widgetWithText(TextButton, 'Income'));
      expect(find.text('No entries match these filters.'), findsOneWidget);
      expect(find.text('Groceries'), findsOneWidget);
      expect(find.text('Alipay'), findsOneWidget);
      expect(add, findsNothing);
      await tap(tester, find.text('Clear filters'));
      expect(add, findsOneWidget);
    },
  );

  testEntries(
    'Add prefills an active account, compatible category, kind and editable date',
    (tester) async {
      await open(
        tester,
        location: '/entries?month=${DateFormat('yyyy-MM').format(previous)}',
      );
      await pick(tester, 'account', 'Alipay');
      await pick(tester, 'category', 'From family');
      await tap(tester, find.widgetWithText(TextButton, 'Income'));
      await tap(tester, add);
      EntryFormScreen form() => tester.widget(find.byType(EntryFormScreen));
      expect(form().initial!.accountId, 2);
      expect(form().initial!.categoryId, 14);
      expect(form().initialKind, 'income');
      expect(form().initial!.date, DateTime(month.year, month.month, 0, 12));
      expect(find.text('When'), findsOneWidget);
      await tap(tester, find.byTooltip('Close'));
      await tap(tester, find.widgetWithText(TextButton, 'Transfers'));
      await tap(tester, add);
      expect(form().initialKind, 'transfer');
      expect(form().initial!.accountId, 2);
      expect(form().initial!.categoryId, isNull);
      await tap(tester, find.byTooltip('Close'));
      await tap(tester, find.text('Clear filters'));
      await tap(tester, add);
      expect(form().initialKind, 'expense');
      expect(DateUtils.isSameDay(form().initial!.date, now), isTrue);
    },
  );

  testEntries(
    'transfer legs and partial totals follow the ledger for each account scope',
    (tester) async {
      final id = await ledger.addTransfer(
        fromAccountId: 5,
        toAccountId: 2,
        amount: const Money(500000, 'PKR'),
        received: const Money(12200, 'CNY'),
        at: now,
      );
      await ledger.addTransfer(
        fromAccountId: 1,
        toAccountId: 2,
        amount: const Money(1000, 'CNY'),
        at: now.subtract(const Duration(minutes: 1)),
      );
      await expense(
        'Known lunch',
        at: now.subtract(const Duration(minutes: 2)),
      );
      await open(tester);
      Finder within(Finder parent, Finder child) =>
          find.descendant(of: parent, matching: child);
      final rowAmount = within(row(id), find.byType(AmountText));
      final colors = Theme.of(tester.element(out)).extension<AppColors>()!;
      expect(find.text('Pakistani bank to Alipay'), findsOneWidget);
      expect(find.text('received ¥122.00'), findsOneWidget);
      expect(find.text('received ¥10.00'), findsNothing);
      expect(amount(tester, rowAmount).m, const Money(500000, 'PKR'));
      expect(amount(tester, rowAmount).color, colors.ink);
      expect(amount(tester, into).m, const Money(0, 'CNY'));
      expect(amount(tester, out).m, const Money(-2800, 'CNY'));
      await pick(tester, 'account', 'Pakistani bank');
      expect(find.text('To Alipay'), findsOneWidget);
      expect(amount(tester, rowAmount).m, const Money(-500000, 'PKR'));
      expect(amount(tester, rowAmount).color, colors.warning);
      expect(amount(tester, out).m, const Money(0, 'CNY'));
      expect(net, findsNothing);
      expect(find.text('Unavailable'), findsOneWidget);
      expect(find.text('Not counted: PKR, no rate'), findsOneWidget);
      await pick(tester, 'account', 'Alipay');
      expect(find.text('From Pakistani bank'), findsOneWidget);
      expect(amount(tester, rowAmount).m, const Money(12200, 'CNY'));
      expect(amount(tester, rowAmount).color, colors.gain);
      expect(amount(tester, into).m, const Money(13200, 'CNY'));
      expect(amount(tester, net).m, const Money(13200, 'CNY'));
    },
  );

  testEntries(
    'archived lock names the entry account or both transfer accounts',
    (tester) async {
      final id = await ledger.addTransfer(
        fromAccountId: 1,
        toAccountId: 2,
        amount: const Money(1200, 'CNY'),
        at: now,
      );
      final entry = await expense(
        'Archived lunch',
        at: now.subtract(const Duration(minutes: 1)),
      );
      final accounts = AccountService(fixture.db);
      await accounts.archiveAccount(2);
      await open(tester);
      await pick(tester, 'account', 'WeChat');
      await tap(tester, row(id));
      expect(
        find.text('Unarchive Alipay to edit this transfer.'),
        findsOneWidget,
      );
      await pick(tester, 'account', 'Alipay');
      expect(add, findsNothing);
      await tap(tester, row(id));
      expect(
        find.text('Unarchive this account to edit its entries'),
        findsOneWidget,
      );
      await tester.runAsync(() => accounts.archiveAccount(1));
      await tester.pumpAndSettle();
      await tap(tester, row(id));
      expect(
        find.text('Unarchive WeChat and Alipay to edit this transfer.'),
        findsOneWidget,
      );
      expect(find.byType(EntryFormScreen), findsNothing);
      await pick(tester, 'account', 'All accounts');
      await tap(tester, row(entry));
      expect(find.text('Unarchive WeChat to edit this entry.'), findsOneWidget);
    },
  );

  testEntries(
    'full-result metadata and totals survive editing an already loaded second page',
    (tester) async {
      final delayed = _DelayedPageLedger(
        fixture.db,
        FxService(fixture.db, fixture.api),
      );
      ledger = delayed;
      addTearDown(() {
        if (!delayed.release.isCompleted) delayed.release.complete();
      });
      final recent = await expense('Newest lunch');
      for (var i = 1; i < 50; i++) {
        await expense('Lunch $i', at: now.subtract(Duration(seconds: i)));
      }
      final older = await expense(
        'Older groceries',
        account: 2,
        category: 2,
        at: now.subtract(const Duration(minutes: 1)),
      );
      await open(tester);
      final first = find.descendant(
        of: row(recent),
        matching: find.text('WeChat, Food'),
      );
      expect(first, findsOneWidget);
      expect(amount(tester, out).m, const Money(-142800, 'CNY'));
      await tester.scrollUntilVisible(row(older), 280, scrollable: scrollable);
      await tester.pumpAndSettle();
      final position = tester.state<ScrollableState>(scrollable).position;
      final before = position.pixels;
      await tap(tester, row(older));
      expect(
        tester
            .widget<EntryFormScreen>(find.byType(EntryFormScreen))
            .editTransactionId,
        older,
      );
      await tester.enterText(find.byKey(const Key('Amount')), '40');
      await tap(tester, find.text('Save'));
      expect(position.pixels, closeTo(before, 1));
      expect(
        amount(
          tester,
          find.descendant(of: row(older), matching: find.byType(AmountText)),
        ).m,
        const Money(-4000, 'CNY'),
      );
      position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(first, findsOneWidget);
      expect(amount(tester, out).m, const Money(-144000, 'CNY'));
      await tester.enterText(search, 'Lunch');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      delayed.holdNextPage = true;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(delayed.requested.isCompleted, isTrue);
      position.jumpTo(0);
      await tester.pumpAndSettle();

      await tester.enterText(search, 'Older');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      delayed.release.complete();
      await tester.pumpAndSettle();
      expect(row(recent), findsNothing);
      expect(row(older), findsOneWidget);
      expect(find.textContaining('Alipay'), findsNothing);
      expect(amount(tester, out).m, const Money(-4000, 'CNY'));
    },
  );

  for (final brightness in Brightness.values) {
    testEntries(
      'selection applies pending search and keeps the full-filter card in ${brightness.name}',
      (tester) async {
        final lunch = await expense('Lunch today');
        await expense('Coffee today');
        await expense('Lunch on card', account: 3);
        await open(tester, brightness: brightness);
        await tester.enterText(search, 'lunch');
        await tester.pump(const Duration(milliseconds: 100));
        expect(amount(tester, out).m, const Money(-8400, 'CNY'));
        await tap(tester, find.text('Select'));
        expect(find.text('0 selected'), findsOneWidget);
        expect(search, findsNothing);
        expect(chip('account'), findsNothing);
        expect(find.widgetWithText(TextButton, 'Spending'), findsNothing);
        expect(add, findsNothing);
        expect(find.text('Coffee today'), findsNothing);
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Delete 0 entries'),
              )
              .onPressed,
          isNull,
        );
        expect(amount(tester, out).m, const Money(-5600, 'CNY'));
        await tap(tester, row(lunch));
        expect(find.text('1 selected'), findsOneWidget);
        expect(
          amount(tester, find.byKey(const Key('entries-selected-net'))).m,
          const Money(-2800, 'CNY'),
        );
        expect(amount(tester, out).m, const Money(-5600, 'CNY'));

        final delete = find.widgetWithText(FilledButton, 'Delete 1 entry');
        expect(
          tester
              .widget<FilledButton>(delete)
              .style
              ?.backgroundColor
              ?.resolve({}),
          AppColors.light.warning,
        );
        final confirm = tester.widget<FilledButton>(delete).onPressed!;
        confirm();
        confirm();
        await tester.pumpAndSettle();
        expect(find.text('Delete 1 entry?'), findsOneWidget);
        expect(find.text('Balances and totals will change.'), findsOneWidget);
        await tap(tester, find.text('Cancel'));
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('1 selected'), findsOneWidget);
        expect(row(lunch), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('All entries'), findsOneWidget);
        expect(tester.widget<TextField>(search).controller!.text, 'lunch');
      },
    );
  }

  testEntries(
    'Select all snapshots all pages and a later matching entry survives',
    (tester) async {
      final newest = await expense('Batch newest');
      final matching = [
        newest,
        for (var i = 1; i <= 110; i++)
          await expense('Batch $i', at: now.subtract(Duration(seconds: i))),
      ];
      final excluded = await expense('Keep this');
      await open(tester);
      await tester.enterText(search, 'batch');
      await tap(tester, find.text('Select'));
      await tap(tester, row(newest));
      await tester.scrollUntilVisible(
        row(matching[50]),
        260,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      await tap(tester, row(matching[50]));
      expect(row(matching.last), findsNothing);
      expect(find.text('2 selected'), findsOneWidget);
      await tap(tester, find.text('Select all'));
      expect(find.text('111 selected'), findsOneWidget);
      final later = await tester.runAsync(() => expense('Batch added later'));
      await tester.pumpAndSettle();
      expect(find.text('111 selected'), findsOneWidget);
      await tap(tester, find.text('Delete 111 entries'));
      expect(find.text('Delete 111 entries?'), findsOneWidget);
      await tap(tester, find.text('Delete'));

      final survivors = await tester.runAsync(() => ledger.entries(limit: 70));
      expect(
        survivors!.map((entry) => entry.id),
        unorderedEquals([excluded, later]),
      );
      expect(find.text('All entries'), findsOneWidget);
      expect(find.text('Undo'), findsOneWidget);
      await tap(tester, find.text('Undo'));
      final restored = await tester.runAsync(() => ledger.entries(limit: 200));
      expect(
        restored!.map((entry) => entry.id),
        unorderedEquals([...matching, excluded, later]),
      );
      expect(find.text('All entries'), findsOneWidget);
      expect(tester.widget<TextField>(search).controller!.text, 'batch');
    },
  );

  for (final missing in [true, false]) {
    testEntries(
      missing
          ? 'a disappearing confirmed ID leaves every surviving entry and refreshes selection'
          : 'an entry moved out of the filter while confirming keeps the whole batch',
      (tester) async {
        final kept = await expense('Batch keep');
        final changed = await expense('Batch changes');
        final unrelated = await expense('Unrelated');
        await open(tester);
        await tester.enterText(search, 'batch');
        await tap(tester, find.text('Select'));
        await tap(tester, find.text('Select all'));
        await tap(tester, find.text('Delete 2 entries'));
        expect(find.text('Delete 2 entries?'), findsOneWidget);
        await tester.runAsync(() async {
          if (missing) {
            await ledger.deleteTransaction(changed);
          } else {
            await ledger.replaceTransaction(
              changed,
              TransactionDraft(
                kind: 'expense',
                accountId: 1,
                categoryId: 1,
                amount: const Money(2800, 'CNY'),
                note: 'Moved outside',
                at: now,
              ),
            );
          }
        });
        await tester.pumpAndSettle();
        if (missing) expect(find.text('Total unavailable'), findsOneWidget);
        await tap(tester, find.text('Delete'));
        expect(
          find.text('Some entries changed. Nothing was deleted.'),
          findsOneWidget,
        );
        expect(find.text('1 selected'), findsOneWidget);
        expect(find.text('Undo'), findsNothing);
        final surviving = await tester.runAsync(
          () => ledger.entries(limit: 70),
        );
        expect(
          surviving!.map((entry) => entry.id),
          unorderedEquals([kept, if (!missing) changed, unrelated]),
        );
        expect(row(kept), findsOneWidget);
        expect(row(changed), findsNothing);
        await tap(tester, row(kept));
        expect(find.text('0 selected'), findsOneWidget);
      },
    );
  }

  testEntries(
    'selected transfer totals respect account scope and missing rates',
    (tester) async {
      final id = await ledger.addTransfer(
        fromAccountId: 5,
        toAccountId: 2,
        amount: const Money(500000, 'PKR'),
        received: const Money(12200, 'CNY'),
        at: now,
      );
      await open(tester);
      final selectedNet = find.byKey(const Key('entries-selected-net'));
      final close = find.byTooltip('Cancel selection');
      await tap(tester, find.text('Select'));
      await tap(tester, row(id));
      expect(find.text('1 selected'), findsOneWidget);
      expect(amount(tester, selectedNet).m, const Money(0, 'CNY'));
      await tap(tester, close);
      await pick(tester, 'account', 'Pakistani bank');
      await tap(tester, find.text('Select'));
      await tap(tester, row(id));
      expect(find.text('Total unavailable'), findsOneWidget);
      expect(find.text('Not counted: PKR, no rate'), findsNWidgets(2));
      await tap(tester, close);
      await pick(tester, 'account', 'Alipay');
      await tap(tester, find.text('Select'));
      await tap(tester, row(id));
      expect(amount(tester, selectedNet).m, const Money(12200, 'CNY'));
      await tester.runAsync(
        () => ledger.replaceTransaction(
          id,
          TransactionDraft(
            kind: 'transfer',
            accountId: 5,
            toAccountId: 2,
            amount: const Money(500000, 'PKR'),
            received: const Money(12500, 'CNY'),
            at: now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      expect(amount(tester, selectedNet).m, const Money(12500, 'CNY'));
    },
  );

  testEntries(
    'an edit-locked row can be deleted and Undo is offered after commit',
    (tester) async {
      final id = await expense('Archived lunch');
      await AccountService(fixture.db).archiveAccount(1);
      final deletion = _PausedDeletionService(fixture.db);
      try {
        await open(tester, deletion: deletion);
        await tap(tester, find.text('Select'));
        await tap(tester, row(id));
        expect(find.text('1 selected'), findsOneWidget);
        expect(find.byType(EntryFormScreen), findsNothing);
        await tap(tester, find.text('Delete 1 entry'));
        await tap(tester, find.text('Delete'));
        expect(deletion.waitingForCommit.isCompleted, isTrue);
        expect(find.text('Undo'), findsNothing);
        expect(row(id), findsOneWidget);
        deletion.release.complete();
        await tester.pumpAndSettle();
        expect(row(id), findsNothing);
        expect(find.text('Undo'), findsOneWidget);
        expect(
          tester.widget<SnackBar>(find.byType(SnackBar)).duration,
          const Duration(seconds: 8),
        );
        await tap(tester, find.text('Undo'));
        expect(row(id), findsOneWidget);
        expect(find.text('All entries'), findsOneWidget);
      } finally {
        if (!deletion.release.isCompleted) deletion.release.complete();
        await tester.pumpAndSettle();
      }
    },
  );
}

class _DelayedTotalsLedger extends LedgerService {
  _DelayedTotalsLedger(ShellFixture fixture)
    : super(fixture.db, FxService(fixture.db, fixture.api));

  final release = Completer<void>();
  bool waitingForTotals = false;

  @override
  Stream<EntryTotals> watchEntryTotals(EntryFilter filter) async* {
    if (filter.kind == EntryKind.transfer) {
      waitingForTotals = true;
      await release.future;
    }
    yield* super.watchEntryTotals(filter);
  }
}

class _PausedDeletionService extends DeletionService {
  _PausedDeletionService(super.db);

  final waitingForCommit = Completer<void>();
  final release = Completer<void>();

  @override
  Future<DeletionReceipt> deleteMany(List<int> transactionIds) async {
    final receipt = await super.deleteMany(transactionIds);
    waitingForCommit.complete();
    await release.future;
    return receipt;
  }
}

class _DelayedPageLedger extends LedgerService {
  _DelayedPageLedger(super.db, super.fx);

  bool holdNextPage = false;
  final requested = Completer<void>();
  final release = Completer<void>();

  @override
  Future<List<EntryRow>> entryRows(
    EntryFilter f, {
    int limit = 50,
    int offset = 0,
  }) async {
    final rows = await super.entryRows(f, limit: limit, offset: offset);
    if (holdNextPage && offset > 0 && !requested.isCompleted) {
      requested.complete();
      await release.future;
    }
    return rows;
  }
}
