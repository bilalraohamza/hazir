import 'dart:async';

import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/accounts/account_service.dart';
import 'package:budget_app/features/budgets/budget_limit_service.dart';
import 'package:budget_app/features/categories/category_service.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/upcoming/affordability_service.dart';
import 'package:budget_app/features/upcoming/upcoming_service.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../app/shell_fixture.dart';

void main() {
  late AppDatabase db;
  late LedgerService ledger;
  late UpcomingService upcoming;
  late BudgetLimitService budgets;
  late AffordabilityService affordability;
  late DateTime now;
  late int cny, pkr, food, family;

  Money yuan(int minor) => Money(minor, 'CNY');

  Future<void> opening(int id, int minor) =>
      (db.update(db.accounts)..where((a) => a.id.equals(id))).write(
        AccountsCompanion(openingMinor: Value(minor)),
      );

  setUp(() async {
    now = DateTime(2026, 11, 28, 12);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.seedIfEmpty();
    final fx = FxService(db, PendingRatesApi(), clock: () => now);
    ledger = LedgerService(db, fx, clock: () => now);
    upcoming = UpcomingService(db, ledger, clock: () => now);
    budgets = BudgetLimitService(db, ledger, fx, clock: () => now);
    affordability = AffordabilityService(
      db,
      ledger,
      fx,
      upcoming,
      clock: () => now,
    );
    final accounts = await db.select(db.accounts).get();
    final categories = await db.select(db.categories).get();
    cny = accounts.singleWhere((a) => a.name == 'WeChat').id;
    pkr = accounts.singleWhere((a) => a.name == 'Pakistani bank').id;
    food = categories.singleWhere((a) => a.name == 'Food').id;
    family = categories.singleWhere((a) => a.name == 'From family').id;
    await opening(cny, 100000);
  });

  Future<int> schedule(
    DateTime day, {
    Money amount = const Money(25000, 'CNY'),
    String kind = 'expense',
    UpcomingRepeat repeat = UpcomingRepeat.none,
  }) => upcoming.createSchedule(
    TransactionDraft(
      kind: kind,
      accountId: amount.currency == 'CNY' ? cny : pkr,
      categoryId: kind == 'income' ? family : food,
      amount: amount,
      at: day,
    ),
    repeat: repeat,
  );

  Future<UpcomingOccurrence> item(int id) async =>
      (await upcoming.occurrences(scheduleId: id)).single;

  Future<void> rates(String day, Map<String, String> perUsd) async {
    await db.batch((batch) {
      batch.insertAll(db.fxSnapshots, [
        for (final entry in perUsd.entries)
          FxSnapshotsCompanion.insert(
            day: day,
            currency: entry.key,
            perUsd: entry.value,
            fetchedAt: now,
          ),
      ]);
    });
  }

  for (final (action, paid, balance) in [
    ('pay', 25000, 75000),
    ('change amount', 30000, 70000),
    ('skip', 0, 100000),
  ]) {
    test('¥1,000 with ¥250 due, then $action', () async {
      final id = await schedule(now);
      final before = await affordability.calculate();
      expect(before.knownBalance, yuan(100000));
      expect(before.knownDue, yuan(25000));
      expect(before.available, yuan(75000));
      final occurrence = await item(id);
      if (paid == 0) {
        await upcoming.skip(
          occurrence.id,
          expectedRevision: occurrence.revision,
        );
      } else {
        await upcoming.settle(
          occurrence.id,
          expectedRevision: occurrence.revision,
          amount: yuan(paid),
        );
      }
      final after = await affordability.calculate();
      expect(after.knownBalance, yuan(balance));
      expect(after.knownDue, yuan(0));
      expect(after.available, yuan(balance));
    });
  }

  test(
    'watcher never sees the paid amount and its old reservation together',
    () async {
      final id = await schedule(now);
      final before = Completer<void>();
      final after = Completer<void>();
      final results = <AffordabilitySummary>[];
      final subscription = affordability.watch().listen((summary) {
        results.add(summary);
        if (!before.isCompleted) before.complete();
        if (summary.knownBalance == yuan(75000) && !after.isCompleted) {
          after.complete();
        }
      });
      addTearDown(subscription.cancel);
      await before.future;
      final occurrence = await item(id);
      await upcoming.settle(
        occurrence.id,
        expectedRevision: occurrence.revision,
      );
      await after.future;
      await subscription.cancel();
      expect(results.map((e) => e.available), everyElement(yuan(75000)));
      expect(results.first.knownDue, yuan(25000));
      expect(results.last.knownDue, yuan(0));
    },
  );

  test(
    'generates overdue and month-end expenses without Upcoming or reminders',
    () async {
      final recurring = await schedule(
        DateTime(2026, 10, 31),
        amount: yuan(10000),
        repeat: UpcomingRepeat.monthly,
      );
      await schedule(DateTime(2026, 12, 1));
      final income = await schedule(now, kind: 'income');
      expect(await upcoming.occurrences(), isEmpty);
      final summary = await affordability.calculate();
      expect(summary.through, DateTime(2026, 11, 30));
      expect(summary.knownDue, yuan(20000));
      expect(summary.available, yuan(80000));
      expect(
        (await upcoming.occurrences(scheduleId: recurring))
            .map((e) => e.dueDay),
        ['2026-10-31', '2026-11-30'],
      );
      expect(await db.select(db.transactions).get(), isEmpty);

      final receipt = await item(income);
      await upcoming.settle(receipt.id, expectedRevision: receipt.revision);
      expect((await affordability.calculate()).available, yuan(105000));
    },
  );

  test('archived references still reserve bills, archived balances stay out, and limits reserve nothing', () async {
    await schedule(now);
    await budgets.setLimit(food, now, yuan(50000));
    await ledger.addExpense(
      accountId: cny,
      categoryId: food,
      amount: yuan(1000),
    );
    expect((await affordability.calculate()).available, yuan(74000));
    await AccountService(db).archiveAccount(cny);
    await CategoryService(db).archiveCategory(food);
    final summary = await affordability.calculate();
    expect(summary.knownBalance, yuan(0));
    expect(summary.knownDue, yuan(25000));
    expect(summary.available, yuan(-25000));
  });

  test('balances, bills and purchase use the same latest quote', () async {
    await opening(pkr, 40000);
    await schedule(now, amount: const Money(20000, 'PKR'));
    await rates('2026-11-27', {'CNY': '7', 'PKR': '280'});
    await rates('2026-11-28', {'CNY': '7', 'PKR': '140'});
    final summary = await affordability.calculate(
      purchase: const Money(10000, 'PKR'),
    );
    expect(summary.knownBalance, yuan(102000));
    expect(summary.knownDue, yuan(1000));
    expect(summary.available, yuan(101000));
    expect(summary.convertedPurchase, yuan(500));
    expect(summary.availableAfter, yuan(100500));
  });

  test(
    'missing bill, balance and purchase rates are tracked independently',
    () async {
      final purchase = const Money(10000, 'USD');
      final missingPurchase = await affordability.calculate(purchase: purchase);
      expect(missingPurchase.available, yuan(100000));
      expect(missingPurchase.availableAfter, isNull);
      expect(missingPurchase.purchaseRateMissing, isTrue);

      await schedule(now, amount: const Money(5000, 'PKR'));
      await schedule(now, amount: yuan(25000));
      final missingBill = await affordability.calculate(purchase: yuan(100));
      expect(missingBill.knownBalance, yuan(100000));
      expect(missingBill.knownDue, yuan(25000));
      expect(missingBill.excludedBills.single.currency, 'PKR');
      expect(missingBill.excludedAccounts, isEmpty);
      expect(missingBill.available, isNull);
      expect(missingBill.availableAfter, isNull);
      expect(missingBill.purchaseRateMissing, isFalse);

      await opening(pkr, 100);
      final missingBalance = await affordability.calculate(purchase: purchase);
      expect(missingBalance.excludedAccounts.single.id, pkr);
      expect(missingBalance.excludedBills, hasLength(1));
      expect(missingBalance.purchaseRateMissing, isTrue);
      expect(missingBalance.available, isNull);
      expect(missingBalance.availableAfter, isNull);
    },
  );
}
