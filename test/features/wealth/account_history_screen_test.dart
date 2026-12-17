import 'dart:async';

import 'package:budget_app/features/accounts/account_service.dart';

import 'package:budget_app/app/app.dart';
import 'package:budget_app/features/wealth/account_history_screen.dart';
import 'package:budget_app/ui/theme/app_theme.dart';
import 'package:budget_app/app/providers.dart';
import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/data/db/app_database.dart' show Transaction;
import 'package:budget_app/features/entry/entry_form_screen.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/ui/theme/app_colors.dart';
import 'package:budget_app/ui/widgets/amount_text.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/shell_fixture.dart';

void main() {
  late ShellFixture fixture;
  late LedgerService ledger;
  late DateTime today, thisMonth, lastMonth;
  final scroll = find.byType(Scrollable).first;
  final editAccount = find.byTooltip('Edit account');
  final add = find.byTooltip('Add entry');
  final balance = find.byKey(const Key('history-balance'));
  final moneyIn = find.byKey(const Key('history-money-in'));
  final moneyOut = find.byKey(const Key('history-money-out'));
  Finder row(int id) => find.byKey(ValueKey('history-entry-$id'));
  Money amount(WidgetTester tester, Finder target) =>
      tester.widget<AmountText>(target).m;

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> openWealth(
    WidgetTester tester, {
    LedgerService? testLedger,
  }) async {
    await tester.binding.setSurfaceSize(const Size(430, 850));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      fixture.build(
        child: testLedger == null
            ? const BudgetApp()
            : ProviderScope(
                overrides: [
                  ledgerServiceProvider.overrideWithValue(testLedger),
                ],
                child: const BudgetApp(),
              ),
      ),
    );
    await tester.pumpAndSettle();
    ledger = ProviderScope.containerOf(tester.element(find.text('Wealth').last))
        .read(ledgerServiceProvider);
    await tap(tester, find.text('Wealth').last);
  }

  Future<int> expense(String note, {int minor = 100, DateTime? at}) =>
      ledger.addExpense(
        accountId: 1,
        categoryId: 1,
        amount: Money(minor, 'CNY'),
        note: note,
        at: at ?? today,
      );

  setUp(() {
    fixture = ShellFixture();
    addTearDown(fixture.db.close);
    today = DateTime.now();
    thisMonth = DateTime(today.year, today.month);
    lastMonth = DateTime(today.year, today.month - 1);
  });

  testWidgets(
    'R1 mounted Bank history, Wealth, Cash flow and All entries follow one ticket',
    (tester) async {
      await openWealth(tester);
      final db = fixture.db;
      final bank = (await db.select(db.accounts).get())
          .singleWhere((a) => a.name == 'Bank card')
          .id;
      final transport = (await db.select(db.categories).get())
          .singleWhere((c) => c.name == 'Transport')
          .id;
      await AccountService(db)
          .setOpeningBalance(bank, const Money(500000, 'CNY'));
      await tester.pumpAndSettle();
      await tap(tester, find.text('Bank card'));
      expect(amount(tester, balance).minor, 500000);
      final id = await ledger.addExpense(
        accountId: bank,
        categoryId: transport,
        amount: const Money(21300, 'CNY'),
        note: 'Train ticket to Xian',
        at: today,
      );
      await tester.pumpAndSettle();
      expect(row(id), findsOneWidget);
      expect(amount(tester, balance).minor, 478700);
      expect(amount(tester, moneyOut).minor, -21300);
      expect(amount(tester, moneyIn).minor, 0);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        amount(tester, find.byKey(const Key('wealth-total'))).minor,
        478700,
      );
      await tap(tester, find.text('Cash flow').last);
      final total = find.byKey(const Key('spending-total'));
      expect(amount(tester, total).minor, 21300);
      expect(find.text('Transport'), findsOneWidget);
      await tap(tester, find.text('All entries'));
      expect(find.byKey(ValueKey('entries-row-$id')), findsOneWidget);
      expect(
        amount(tester, find.byKey(const Key('entries-out'))).minor,
        -21300,
      );
      await ledger.deleteTransaction(id);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('entries-row-$id')), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Transport'), findsNothing);
      await tap(tester, find.text('Wealth').last);
      expect(
        amount(tester, find.byKey(const Key('wealth-total'))).minor,
        500000,
      );
    },
  );
  for (final resume in [true, false]) {
    testWidgets(
      'synchronization History follows leap February and retains past month resume=$resume',
      (t) async {
        today = DateTime(2028, 2, 29, 23, 59, 59);
        await fixture.db.seedIfEmpty();
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) =>
                  AccountHistoryScreen(accountId: 1, clock: () => today),
            ),
            GoRoute(
              path: '/entry',
              builder: (_, state) =>
                  EntryFormScreen(initial: state.extra as EntryDraft),
            ),
          ],
        );
        addTearDown(router.dispose);
        await t.pumpWidget(
          fixture.build(
            child: MaterialApp.router(
              theme: buildTheme(Brightness.light),
              routerConfig: router,
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(find.text('February 2028'), findsOneWidget);
        ledger = ProviderScope.containerOf(
          t.element(find.byType(AccountHistoryScreen)),
        ).read(ledgerServiceProvider);
        final first = await expense('February old row');
        for (var i = 0; i < 51; i++) {
          await expense('February $i');
        }
        await t.pumpAndSettle();
        final position = t.state<ScrollableState>(scroll).position;
        Future<void> pageTwo() async {
          for (var i = 0; i < 2; i++) {
            position.jumpTo(position.maxScrollExtent);
            await t.pumpAndSettle();
          }
          expect(row(first), findsOneWidget);
        }

        await pageTwo();
        void resumeOn(DateTime at) {
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
          today = at;
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        }

        if (resume) {
          resumeOn(DateTime(2028, 3, 1));
        } else {
          today = DateTime(2028, 3, 1);
        }
        await t.pump(const Duration(seconds: 1));
        await t.pumpAndSettle();
        expect(find.text('March 2028'), findsOneWidget);
        expect(position.pixels, 0);
        expect(row(first), findsNothing);
        expect(find.text('No entries this month.'), findsOneWidget);
        await tap(t, add);
        expect(
          t.widget<EntryFormScreen>(find.byType(EntryFormScreen)).initial!.date,
          today,
        );
        await tap(t, find.byTooltip('Close'));
        await tap(t, find.byTooltip('Previous month'));
        await pageTwo();
        final oldOffset = position.pixels;
        resumeOn(DateTime(2028, 4, 1));
        await t.pumpAndSettle();
        expect(position.pixels, oldOffset);
        expect(row(first), findsOneWidget);
        position.jumpTo(0);
        await t.pumpAndSettle();
        expect(find.text('February 2028'), findsOneWidget);
        await tap(t, add);
        expect(
          t.widget<EntryFormScreen>(find.byType(EntryFormScreen)).initial!.date,
          DateTime(2028, 2, 29, 12),
        );
      },
    );
  }

  for (final brightness in Brightness.values) {
    testWidgets(
      'Wealth opens account history and renders transfer legs in ${brightness.name}',
      (tester) async {
        tester.platformDispatcher.platformBrightnessTestValue = brightness;
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        await openWealth(tester);
        final id = await ledger.addTransfer(
          fromAccountId: 5,
          toAccountId: 1,
          amount: const Money(500000, 'PKR'),
          received: const Money(12200, 'CNY'),
          at: today,
        );
        await tester.pumpAndSettle();
        await tap(tester, find.text('WeChat'));
        expect(find.text('Balance'), findsOneWidget);
        expect(find.text('Yuan account'), findsOneWidget);
        expect(find.text('Today'), findsOneWidget);
        expect(find.text('From Pakistani bank'), findsOneWidget);
        expect(amount(tester, balance), const Money(12200, 'CNY'));
        expect(amount(tester, moneyIn), const Money(12200, 'CNY'));
        final incoming = find.descendant(
          of: row(id),
          matching: find.byType(AmountText),
        );
        expect(amount(tester, incoming), const Money(12200, 'CNY'));
        final colors = Theme.of(tester.element(incoming))
            .extension<AppColors>()!;
        expect(
          colors,
          brightness == Brightness.light ? AppColors.light : AppColors.dark,
        );
        expect(
          tester
              .widgetList<Text>(
                find.descendant(of: incoming, matching: find.byType(Text)),
              )
              .any(
                (widget) =>
                    (widget.textSpan as TextSpan?)?.style?.color == colors.gain,
              ),
          isTrue,
        );
        await tap(tester, row(id));
        expect(
          tester
              .widget<EntryFormScreen>(find.byType(EntryFormScreen))
              .editTransactionId,
          id,
        );
        await tap(tester, find.byTooltip('Close'));
        await tap(tester, find.byTooltip('Back'));
        final sender = find.text('Pakistani bank');
        await tester.ensureVisible(sender);
        await tap(tester, sender);
        expect(find.text('To WeChat'), findsOneWidget);
        expect(amount(tester, moneyOut), const Money(-500000, 'PKR'));
        final outgoing = find.descendant(
          of: row(id),
          matching: find.byType(AmountText),
        );
        expect(amount(tester, outgoing), const Money(-500000, 'PKR'));
      },
    );
  }

  testWidgets(
    'changing months updates monthly rows and Add prefills the viewed month and account',
    (tester) async {
      await openWealth(tester);
      final old = await expense('Earlier lunch', minor: 300, at: lastMonth);
      final recent = await expense('Current lunch', minor: 500);
      await tester.pumpAndSettle();
      await tap(tester, find.text('WeChat'));
      expect(row(recent), findsOneWidget);
      expect(row(old), findsNothing);
      expect(amount(tester, moneyOut), const Money(-500, 'CNY'));
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (widget) =>
                    widget is IconButton && widget.tooltip == 'Next month',
              ),
            )
            .onPressed,
        isNull,
      );
      await tap(tester, add);
      var draft = tester
          .widget<EntryFormScreen>(find.byType(EntryFormScreen))
          .initial!;
      expect(draft.accountId, 1);
      expect(DateUtils.isSameDay(draft.date, today), isTrue);
      await tap(tester, find.byTooltip('Close'));
      await tap(tester, find.byTooltip('Previous month'));
      expect(row(old), findsOneWidget);
      expect(row(recent), findsNothing);
      expect(amount(tester, balance), const Money(-800, 'CNY'));
      expect(amount(tester, moneyOut), const Money(-300, 'CNY'));
      await tap(tester, add);
      draft = tester
          .widget<EntryFormScreen>(find.byType(EntryFormScreen))
          .initial!;
      expect(draft.accountId, 1);
      expect(
        draft.date,
        thisMonth.subtract(const Duration(days: 1)).copyWith(hour: 12),
      );
      final when = find.text('When');
      await tester.ensureVisible(when);
      await tap(tester, when);
      expect(find.byType(DatePickerDialog), findsOneWidget);
    },
  );

  testWidgets(
    'editing page two without moving its date refreshes the row and totals',
    (tester) async {
      await openWealth(tester);
      final ids = <int>[];
      for (var index = 0; index < 53; index++) {
        ids.add(await expense('Lunch $index'));
      }
      await tester.pumpAndSettle();
      await tap(tester, find.text('WeChat'));
      final firstRow = find.descendant(
        of: row(ids.last),
        matching: find.byType(AmountText),
      );
      final first = amount(tester, firstRow);
      final filter = EntryFilter(
        accountId: 1,
        from: thisMonth,
        to: DateTime(thisMonth.year, thisMonth.month + 1),
      );
      Future<List<Transaction>> firstPage() async =>
          (await ledger.entryRows(filter))
              .map((entry) => entry.transaction)
              .toList();
      final originalFirstPage = await firstPage();
      expect(amount(tester, moneyOut), const Money(-5300, 'CNY'));
      final position = tester.state<ScrollableState>(scroll).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(row(ids.first), findsOneWidget);
      final pageTwoOffset = position.pixels;
      await tap(tester, row(ids.first));
      await tester.enterText(find.byKey(const Key('Amount')), '3');
      await tap(tester, find.text('Save'));
      final edited = find.descendant(
        of: row(ids.first),
        matching: find.byType(AmountText),
      );
      expect(amount(tester, edited), const Money(-300, 'CNY'));
      expect(position.pixels, closeTo(pageTwoOffset, .1));
      final persisted = await (fixture.db.select(
        fixture.db.transactions,
      )..where((t) => t.id.equals(ids.first))).getSingle();
      expect(
        persisted.occurredAt,
        DateTime.fromMillisecondsSinceEpoch(
          (today.millisecondsSinceEpoch ~/ 1000) * 1000,
        ).toLocal(),
      );
      position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(amount(tester, firstRow), first);
      expect(await firstPage(), originalFirstPage);
      expect(amount(tester, moneyOut), const Money(-5500, 'CNY'));
      expect(find.text('Today'), findsOneWidget);
    },
  );

  testWidgets(
    'archived counterpart and archived viewed account have distinct lock messages',
    (tester) async {
      await openWealth(tester);
      final accountService = ProviderScope.containerOf(
        tester.element(find.text('WeChat')),
      ).read(accountServiceProvider);
      final id = await ledger.addTransfer(
        fromAccountId: 1,
        toAccountId: 2,
        amount: const Money(100, 'CNY'),
        at: today,
      );
      await accountService.archiveAccount(2);
      await tester.pumpAndSettle();
      await tap(tester, find.text('WeChat'));
      await tap(tester, row(id));
      expect(
        find.text('Unarchive Alipay to edit this transfer.'),
        findsOneWidget,
      );
      await accountService.archiveAccount(1);
      await tester.pumpAndSettle();
      expect(find.text('Archived'), findsOneWidget);
      expect(editAccount, findsNothing);
      expect(add, findsNothing);
      await tester.pump(const Duration(seconds: 5));
      await tap(tester, row(id));
      expect(
        find.text('Unarchive this account to edit its entries'),
        findsOneWidget,
      );
      expect(find.byType(EntryFormScreen), findsNothing);
      await tap(tester, find.byTooltip('Back'));
      final archived = find.text('Archived');
      await tester.scrollUntilVisible(archived, 150, scrollable: scroll);
      await tester.pumpAndSettle();
      await tap(tester, archived);
      final account = find.text('WeChat');
      await tester.scrollUntilVisible(account, 150, scrollable: scroll);
      await tester.pumpAndSettle();
      expect(find.text('Unarchive'), findsWidgets);
      await tap(tester, account);
      expect(find.text('Balance'), findsOneWidget);
      expect(editAccount, findsNothing);
    },
  );

  testWidgets(
    'a ledger refresh preserves a next page already requested at the bottom',
    (tester) async {
      final paused = _PausedPageLedger(fixture);
      addTearDown(() {
        if (!paused.release.isCompleted) paused.release.complete();
      });
      await openWealth(tester, testLedger: paused);
      for (var i = 0; i < 53; i++) {
        await expense('Lunch $i');
      }
      await tester.pumpAndSettle();
      await tap(tester, find.text('WeChat'));
      final position = tester.state<ScrollableState>(scroll).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      final firstPageEnd = position.maxScrollExtent;
      expect(paused.nextPageStarted, isTrue);
      await expense('Inserted while loading');
      await tester.pumpAndSettle();
      paused.release.complete();
      await tester.pumpAndSettle();
      expect(position.maxScrollExtent, greaterThan(firstPageEnd + 100));
    },
  );

  testWidgets('a missing account deep link returns to Wealth', (tester) async {
    await openWealth(tester);
    final router = GoRouter.of(tester.element(find.text('WeChat')));
    router.go('/account/9999');
    await tester.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, '/wealth');
    expect(find.text('WeChat'), findsOneWidget);
  });
}

class _PausedPageLedger extends LedgerService {
  _PausedPageLedger(ShellFixture fixture)
    : super(fixture.db, FxService(fixture.db, fixture.api));

  final release = Completer<void>();
  bool nextPageStarted = false;

  @override
  Future<List<EntryRow>> entryRows(
    EntryFilter f, {
    int limit = 50,
    int offset = 0,
  }) async {
    final rows = await super.entryRows(f, limit: limit, offset: offset);
    if (offset > 0 && !nextPageStarted) {
      nextPageStarted = true;
      await release.future;
    }
    return rows;
  }
}
