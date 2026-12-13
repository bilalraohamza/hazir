import 'dart:async';

import 'package:budget_app/features/accounts/account_service.dart';
import 'package:budget_app/features/entry/entry_form_screen.dart';
import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/spending/spending_screen.dart';
import 'package:budget_app/ui/theme/app_theme.dart';
import 'package:budget_app/ui/theme/app_colors.dart';
import 'package:budget_app/ui/widgets/amount_text.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/shell_fixture.dart';

void main() {
  late ShellFixture fixture;
  late FxService fx;
  late LedgerService ledger;
  final november = DateTime(2026, 11, 26, 15);
  final december = DateTime(2026, 12, 2, 15);

  setUp(() async {
    fixture = ShellFixture()..now = november;
    addTearDown(fixture.db.close);
    await fixture.db.seedIfEmpty();
    fx = FxService(fixture.db, fixture.api, clock: () => fixture.now);
    ledger = LedgerService(fixture.db, fx, clock: () => fixture.now);
  });

  Future<void> show(
    WidgetTester tester, {
    DateTime? today,
    Brightness brightness = Brightness.light,
    LedgerService? summaryLedger,
  }) async {
    await tester.pumpWidget(
      fixture.build(
        ledger: summaryLedger,
        child: MaterialApp(
          theme: buildTheme(brightness),
          home: SpendingScreen(clock: () => today ?? november),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<int> expense(
    int amount, {
    int account = 1,
    int category = 1,
    String currency = 'CNY',
    DateTime? at,
    String? note,
  }) => ledger.addExpense(
    accountId: account,
    categoryId: category,
    amount: Money(amount, currency),
    at: at,
    note: note,
  );

  Money total(WidgetTester tester) =>
      tester.widget<AmountText>(find.byKey(const Key('spending-total'))).m;

  for (final brightness in Brightness.values) {
    testWidgets('Spending keeps the month pinned in ${brightness.name}', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(400, 440));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() async {
        for (var category = 1; category <= 12; category++) {
          await expense(2800, category: category);
        }
      });
      await show(tester, brightness: brightness);
      final title = find.text('Cash flow');
      final toggle = find.widgetWithText(TextButton, 'Income');
      final month = find.text('November 2026');
      expect(tester.widget<Text>(title).style!.fontSize, 30);
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable))
          .position;
      position.jumpTo(160);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(title).style!.fontSize, 19);
      expect(
        tester.getTopLeft(month).dy,
        greaterThan(tester.getBottomLeft(title).dy),
      );
      final pinnedMonth = tester.getRect(month);
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(tester.getRect(month), pinnedMonth);
      expect(tester.getBottomRight(toggle).dy, lessThan(pinnedMonth.top));
      expect(toggle.hitTestable(), findsOneWidget);
      final colors = Theme.of(tester.element(title)).extension<AppColors>()!;
      final rule = find.descendant(
        of: find.byType(SliverAppBar),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is DecoratedBox &&
              widget.decoration is BoxDecoration &&
              (widget.decoration as BoxDecoration).border ==
                  Border(bottom: BorderSide(width: .7, color: colors.rule)),
        ),
      );
      expect(rule, findsOneWidget);
      expect(
        tester.getBottomLeft(rule).dy,
        tester.getBottomLeft(find.byType(AppBar)).dy,
      );
      expect(
        tester.getBottomLeft(rule).dy - .7,
        greaterThan(pinnedMonth.bottom),
      );
      expect(find.byTooltip('Previous month').hitTestable(), findsOneWidget);
      await tap(tester, find.byTooltip('Previous month'));
      expect(find.text('October 2026'), findsOneWidget);
    });
    testWidgets('view switch keeps Cash flow collapsed in ${brightness.name}', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(400, 440));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() async {
        for (var category = 1; category <= 12; category++) {
          await expense(2800, category: category);
        }
      });
      await show(tester, brightness: brightness);
      final title = find.text('Cash flow');
      final label = find.text('Income');
      final month = find.text('November 2026');
      final scrollable = find.byType(Scrollable);
      final position = tester.state<ScrollableState>(scrollable).position;
      position.jumpTo(160);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(title).style!.fontSize, 19);
      final labelRect = tester.getRect(label);
      final monthRect = tester.getRect(month);

      await tester.tap(label);
      await tester.pump();
      expect(
        tester.state<ScrollableState>(scrollable).position,
        same(position),
      );
      expect(tester.getRect(label), labelRect);
      expect(tester.getRect(month), monthRect);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(title).style!.fontSize, 19);
      expect(tester.getRect(label), labelRect);
      expect(tester.getRect(month), monthRect);
    });
  }

  testWidgets(
    'a delayed Cash flow summary keeps the All entries row in place',
    (tester) async {
      final delayed = _DelayedIncomeLedger(fixture.db, fx);
      addTearDown(() {
        if (!delayed.release.isCompleted) delayed.release.complete();
      });
      await tester.runAsync(() async {
        await expense(2800);
        await ledger.addIncome(
          accountId: 1,
          categoryId: 13,
          amount: const Money(1200, 'CNY'),
          at: november,
        );
      });
      await show(tester, summaryLedger: delayed);
      final link = find.text('All entries');
      final month = find.text('November 2026');
      final linkRect = tester.getRect(link);
      final monthRect = tester.getRect(month);
      final income = find.widgetWithText(TextButton, 'Income');
      final spending = find.widgetWithText(TextButton, 'Spending');

      await tester.tap(income);
      await tester.pump();
      expect(tester.getRect(link), linkRect);
      expect(tester.getRect(month), monthRect);
      await tester.pumpAndSettle();
      expect(tester.getRect(link), linkRect);
      expect(find.text('Loading income…'), findsOneWidget);
      expect(
        find.byKey(const Key('spending-total')).hitTestable(),
        findsNothing,
      );

      await tap(tester, spending);
      expect(total(tester), const Money(2800, 'CNY'));
      expect(tester.getRect(link), linkRect);
      delayed.release.complete();
      await tester.pumpAndSettle();
      expect(find.text('Earned in November'), findsNothing);

      await tap(tester, income);
      expect(find.text('Loading income…'), findsNothing);
      expect(find.text('Earned in November'), findsOneWidget);
      expect(
        tester.widget<AmountText>(find.byKey(const Key('income-total'))).m,
        const Money(1200, 'CNY'),
      );
    },
  );

  testWidgets('November categories sort by amount with counts and share bars', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await expense(1200);
      await expense(2500);
      await expense(600, category: 3);
    });
    await show(tester);
    expect(find.text('Spent in November'), findsOneWidget);
    expect(find.text('2 entries'), findsOneWidget);
    expect(find.text('1 entry'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Food')).dy,
      lessThan(tester.getTopLeft(find.text('Transport')).dy),
    );
    expect(total(tester), const Money(4300, 'CNY'));
    final foodBar = find.byKey(const ValueKey('spending-share-1'));
    expect(foodBar, findsOneWidget);
    expect(
      tester.widget<FractionallySizedBox>(foodBar).widthFactor,
      closeTo(37 / 43, .001),
    );
    expect(find.byKey(const ValueKey('spending-share-3')), findsOneWidget);
  });

  testWidgets(
    'switching from November to December shows the empty state and opens Add expense',
    (tester) async {
      await tester.runAsync(() => expense(2800));
      await show(tester, today: december);
      await tap(tester, find.byTooltip('Previous month'));
      expect(find.text('November 2026'), findsOneWidget);
      expect(find.text('Food'), findsOneWidget);
      await tap(tester, find.byTooltip('Next month'));
      expect(
        find.text('No spending recorded in December 2026.'),
        findsOneWidget,
      );
      await tap(tester, find.text('Add expense'));
      expect(find.text('New entry'), findsOneWidget);
      expect(find.text('Expense'), findsOneWidget);
    },
  );

  testWidgets('editing an entry recalculates the category and month totals', (
    tester,
  ) async {
    await tester.runAsync(() => expense(2800, note: 'Lunch'));
    await show(tester);
    await tap(tester, find.text('Food'));
    await tap(tester, find.text('Lunch'));
    expect(find.text('Edit entry'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('Amount')), '45');
    await tap(tester, find.text('Save'));
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is AmountText && widget.m == const Money(-4500, 'CNY'),
      ),
      findsOneWidget,
    );
    await tap(tester, find.byTooltip('Back'));
    expect(total(tester), const Money(4500, 'CNY'));
    final foodAmount = find.descendant(
      of: find.byKey(const ValueKey('spending-category-1')),
      matching: find.byType(AmountText),
    );
    expect(tester.widget<AmountText>(foodAmount).m, const Money(4500, 'CNY'));
  });

  testWidgets('unconverted expense note clears after a snapshot arrives', (
    tester,
  ) async {
    await tester.runAsync(() => expense(150000, account: 5, currency: 'PKR'));
    await show(tester);
    final note = find.text(
      "1 entries in other currencies aren't included yet. They'll be added when exchange rates are available.",
    );
    expect(note, findsOneWidget);
    expect(total(tester), const Money(0, 'CNY'));
    fixture.api.response.complete({
      'CNY': Decimal.one,
      'PKR': Decimal.fromInt(40),
    });
    await tester.runAsync(() => fx.refreshIfNeeded());
    await tester.pumpAndSettle();
    expect(note, findsNothing);
    expect(total(tester), const Money(3750, 'CNY'));
    await tap(tester, find.text('Food'));
    expect(find.text('Pakistani bank'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is AmountText && widget.m == const Money(-150000, 'PKR'),
      ),
      findsOneWidget,
    );
    expect(find.text('≈ −¥37.50'), findsOneWidget);
  });

  testWidgets('next month is disabled for the current month', (tester) async {
    await show(tester);
    final button = find
        .byType(IconButton)
        .evaluate()
        .map((element) => element.widget as IconButton)
        .singleWhere((button) => button.tooltip == 'Next month');
    expect(button.onPressed, isNull);
    expect(find.text('November 2026'), findsOneWidget);
  });

  testWidgets(
    'category entries group by local day with note and account fallback',
    (tester) async {
      await tester.runAsync(() async {
        await expense(2800, at: DateTime(2026, 11, 26, 9), note: 'Lunch');
        await expense(1200, at: DateTime(2026, 11, 26, 18), note: 'Dinner');
        await expense(600, at: DateTime(2026, 11, 25, 23).toUtc());
        await expense(800, at: DateTime(2026, 11, 24, 22), note: 'Snack');
      });
      await show(tester);
      await tap(tester, find.text('Food'));
      for (final text in [
        'Today',
        'Yesterday',
        'Tue 24 Nov',
        'Lunch',
        'Dinner',
        'WeChat',
        'Snack',
      ]) {
        expect(find.text(text), findsOneWidget);
      }
      expect(
        tester.getTopLeft(find.text('Dinner')).dy,
        lessThan(tester.getTopLeft(find.text('Lunch')).dy),
      );
      expect(
        tester.getTopLeft(find.text('Lunch')).dy,
        lessThan(tester.getTopLeft(find.text('Yesterday')).dy),
      );
      expect(
        tester.getTopLeft(find.text('WeChat')).dy,
        lessThan(tester.getTopLeft(find.text('Tue 24 Nov')).dy),
      );
    },
  );

  testWidgets('past month add actions default to its last day at noon', (
    tester,
  ) async {
    await show(tester, today: december);
    await tap(tester, find.byTooltip('Previous month'));
    for (final add in [find.byTooltip('Add entry'), find.text('Add expense')]) {
      await tap(tester, add);
      final form = tester.widget<EntryFormScreen>(find.byType(EntryFormScreen));
      expect(form.initialDate, DateTime(2026, 11, 30, 12));
      await tap(tester, find.byTooltip('Close'));
    }
    await tap(tester, find.byTooltip('Next month'));
    await tap(tester, find.byTooltip('Add entry'));
    final form = tester.widget<EntryFormScreen>(find.byType(EntryFormScreen));
    expect(form.initialDate, december);
  });

  testWidgets(
    'swiping an entry requires confirmation and Undo restores the row',
    (tester) async {
      await tester.runAsync(() => expense(2800, note: 'Lunch'));
      await show(tester);
      await tap(tester, find.text('Food'));
      final row = find.text('Lunch');
      await tester.drag(row, const Offset(-650, 0));
      await tester.pumpAndSettle();
      expect(find.text('Delete this entry?'), findsOneWidget);
      await tap(tester, find.text('Cancel'));
      expect(row, findsOneWidget);
      await tester.drag(row, const Offset(-650, 0));
      await tester.pumpAndSettle();
      await tap(tester, find.text('Delete'));
      expect(row, findsNothing);
      expect(find.text('Lunch deleted'), findsOneWidget);
      await tap(tester, find.text('Undo'));
      expect(row, findsOneWidget);
      await tap(tester, find.byTooltip('Back'));
      expect(total(tester), const Money(2800, 'CNY'));
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('Undo bar uses the surface color in ${brightness.name} mode', (
      tester,
    ) async {
      await tester.runAsync(() => expense(2800, note: 'Lunch'));
      await show(tester, brightness: brightness);
      await tap(tester, find.text('Food'));
      await tester.drag(find.text('Lunch'), const Offset(-650, 0));
      await tester.pumpAndSettle();
      await tap(tester, find.text('Delete'));
      final bar = tester.widget<SnackBar>(find.byType(SnackBar));
      final colors = brightness == Brightness.light
          ? AppColors.light
          : AppColors.dark;
      expect(bar.backgroundColor, colors.surface);
      expect((bar.shape! as RoundedRectangleBorder).side.color, colors.rule);
      expect(find.text('Undo'), findsOneWidget);
    });
  }

  testWidgets(
    'a second delete replaces the first Undo bar and expires after eight seconds',
    (tester) async {
      await tester.runAsync(() async {
        await expense(2800, note: 'Lunch');
        await expense(3000, note: 'Dinner');
      });
      await show(tester);
      await tap(tester, find.text('Food'));
      for (final note in ['Lunch', 'Dinner']) {
        await tester.drag(find.text(note), const Offset(-650, 0));
        await tester.pumpAndSettle();
        await tap(tester, find.text('Delete'));
        expect(find.text('$note deleted'), findsOneWidget);
        expect(find.byType(SnackBar), findsOneWidget);
      }
      expect(find.text('Lunch deleted'), findsNothing);
      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
      expect(find.text('Undo'), findsNothing);
    },
  );
  Future<int> income(
    int minor, {
    int account = 1,
    int category = 13,
    String currency = 'CNY',
    String? note,
  }) => ledger.addIncome(
    accountId: account,
    categoryId: category,
    amount: Money(minor, currency),
    at: november,
    note: note,
  );

  for (final resume in [false, true]) {
    testWidgets(
      'synchronization Cash flow follows local month, keeps Income and past month resume=$resume',
      (t) async {
        fixture.now = DateTime(2026, 12, 31, 23, 59, 59);
        await t.pumpWidget(
          fixture.build(
            child: MaterialApp(
              theme: buildTheme(Brightness.light),
              home: SpendingScreen(clock: () => fixture.now),
            ),
          ),
        );
        await t.pumpAndSettle();
        await tap(t, find.widgetWithText(TextButton, 'Income'));
        Future<void> advance(DateTime date) async {
          if (resume) {
            t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
          }
          fixture.now = date;
          if (resume) {
            t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          }
          await t.pump(const Duration(seconds: 1));
          await t.pumpAndSettle();
        }

        await advance(DateTime(2027, 1, 1));
        expect(
          find.text('No income recorded in January 2027.'),
          findsOneWidget,
        );
        await tap(t, find.text('Add income'));
        expect(
          t.widget<EntryFormScreen>(find.byType(EntryFormScreen)).initialDate,
          fixture.now,
        );
        await tap(t, find.byTooltip('Close'));
        await tap(t, find.byTooltip('Previous month'));
        await advance(DateTime(2027, 2, 1));
        if (!resume) await t.pump(const Duration(days: 31));
        await t.pumpAndSettle();
        expect(find.text('December 2026'), findsOneWidget);
        await tap(t, find.byTooltip('Next month'));
        expect(find.text('January 2027'), findsOneWidget);
      },
    );
  }

  final incomeTab = find.widgetWithText(TextButton, 'Income');
  final spendingTab = find.widgetWithText(TextButton, 'Spending');
  final incomeTotal = find.byKey(const Key('income-total'));

  testWidgets(
    'Cash flow shares its month and Income matches the ledger summary',
    (tester) async {
      await tester.runAsync(() async {
        await AccountService(fixture.db)
            .setOpeningBalance(1, const Money(50000, 'CNY'));
        await expense(2700);
        await income(3000);
        await income(1200, category: 17);
        await ledger.addTransfer(
          fromAccountId: 1,
          toAccountId: 2,
          amount: const Money(700, 'CNY'),
          at: november,
        );
      });
      await show(tester, today: december);
      await tap(tester, find.byTooltip('Previous month'));
      expect(total(tester), const Money(2700, 'CNY'));
      await tap(tester, incomeTab);
      expect(find.text('November 2026'), findsOneWidget);
      expect(find.text('Earned in November'), findsOneWidget);
      final summary = (await tester.runAsync(
        () => ledger.income(DateTime(2026, 11), DateTime(2026, 12)),
      ))!;
      expect(tester.widget<AmountText>(incomeTotal).m, summary.total);
      expect(summary.total, const Money(4200, 'CNY'));
      for (final category in summary.categories) {
        final item = find.byKey(
          ValueKey('income-category-${category.category!.id}'),
        );
        expect(
          tester
              .widget<AmountText>(
                find.descendant(of: item, matching: find.byType(AmountText)),
              )
              .m,
          category.total,
        );
      }
      expect(
        find.text(
          'Transfers between your own accounts and opening balances are never counted as income.',
        ),
        findsOneWidget,
      );
      expect(find.text('All entries'), findsOneWidget);
      await tap(tester, spendingTab);
      expect(find.text('November 2026'), findsOneWidget);
      expect(total(tester), const Money(2700, 'CNY'));
      await tap(tester, find.byTooltip('Next month'));
      await tap(tester, incomeTab);
      expect(find.text('December 2026'), findsOneWidget);
      expect(find.text('No income recorded in December 2026.'), findsOneWidget);
    },
  );

  testWidgets(
    'Income empty-state and floating Add prefill the kind and selected date',
    (tester) async {
      await show(tester, today: december);
      await tap(tester, incomeTab);
      for (final (month, date) in [
        ('December 2026', december),
        ('November 2026', DateTime(2026, 11, 30, 12)),
      ]) {
        expect(find.text('No income recorded in $month.'), findsOneWidget);
        for (final add in [
          find.text('Add income'),
          find.byTooltip('Add entry'),
        ]) {
          await tap(tester, add);
          final form = tester.widget<EntryFormScreen>(
            find.byType(EntryFormScreen),
          );
          expect(form.initialKind, 'income');
          expect(form.initialDate, date);
          await tap(tester, find.byTooltip('Close'));
        }
        if (month == 'December 2026') {
          await tap(tester, find.byTooltip('Previous month'));
        }
      }
    },
  );

  testWidgets(
    'Income retains unconverted rows and updates totals and detail after rates arrive',
    (tester) async {
      final entry = await tester.runAsync(
        () => income(150000, account: 5, currency: 'PKR', note: 'Stipend'),
      );
      await show(tester);
      await tap(tester, incomeTab);
      final note = find.text(
        '1 income entry is excluded from the total because its exchange rate is unavailable.',
      );
      expect(note, findsOneWidget);
      expect(tester.widget<AmountText>(incomeTotal).m, const Money(0, 'CNY'));
      expect(find.text('1 entry'), findsOneWidget);
      expect(find.textContaining('No income recorded'), findsNothing);
      await tap(tester, find.text('Scholarship/Stipend'));
      expect(find.text('Stipend'), findsOneWidget);
      expect(find.textContaining('≈'), findsNothing);
      fixture.api.response.complete({
        'CNY': Decimal.one,
        'PKR': Decimal.fromInt(40),
      });
      await tester.runAsync(() => fx.refreshIfNeeded());
      await tester.pumpAndSettle();
      expect(find.text('≈ +¥37.50'), findsOneWidget);
      final original = tester.widget<AmountText>(
        find.byWidgetPredicate(
          (w) => w is AmountText && w.m == const Money(150000, 'PKR'),
        ),
      );
      expect(original.signed, isTrue);
      await tap(tester, find.text('Stipend'));
      final form = tester.widget<EntryFormScreen>(find.byType(EntryFormScreen));
      expect(form.editTransactionId, entry);
      await tester.enterText(find.byKey(const Key('Amount')), '2000');
      await tap(tester, find.text('Save'));
      expect(find.text('≈ +¥50.00'), findsOneWidget);
      await tap(tester, find.byTooltip('Back'));
      expect(note, findsNothing);
      expect(
        tester.widget<AmountText>(incomeTotal).m,
        const Money(5000, 'CNY'),
      );
    },
  );

  for (final isIncome in [false, true]) {
    testWidgets(
      '${isIncome ? 'Income' : 'Spending'} locks archived edits and keeps swipe-to-delete and Undo',
      (tester) async {
        await tester.runAsync(() async {
          if (isIncome) {
            await income(1200, note: 'Archived entry');
          } else {
            await expense(1200, note: 'Archived entry');
          }
        });
        await show(tester);
        if (isIncome) await tap(tester, incomeTab);
        await tap(tester, find.text(isIncome ? 'Scholarship/Stipend' : 'Food'));
        await tester.runAsync(
          () => AccountService(fixture.db).archiveAccount(1),
        );
        await tester.pumpAndSettle();
        final row = find.text('Archived entry');
        await tap(tester, row);
        expect(find.byType(EntryFormScreen), findsNothing);
        expect(
          find.text('Unarchive this account to edit its entries'),
          findsOneWidget,
        );
        await tester.drag(row, const Offset(-650, 0));
        await tester.pumpAndSettle();
        await tap(tester, find.text('Delete'));
        expect(row, findsNothing);
        await tap(tester, find.text('Undo'));
        expect(row, findsOneWidget);
        await tap(tester, find.byTooltip('Back'));
        expect(
          tester
              .widget<AmountText>(
                isIncome
                    ? incomeTotal
                    : find.byKey(const Key('spending-total')),
              )
              .m,
          const Money(1200, 'CNY'),
        );
      },
    );
  }
}

class _DelayedIncomeLedger extends LedgerService {
  _DelayedIncomeLedger(super.db, super.fx);

  final release = Completer<void>();

  @override
  Stream<List<CategorySpend>> watchIncome(DateTime month) async* {
    await release.future;
    yield* super.watchIncome(month);
  }
}
