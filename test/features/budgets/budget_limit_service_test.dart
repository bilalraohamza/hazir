import 'dart:async';

import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/budgets/budget_limit_service.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/fx/rates_api.dart';
import 'package:budget_app/features/ledger/deletion_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:decimal/decimal.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _NoNetworkRates implements RatesApi {
  @override
  Future<Map<String, Decimal>> latestPerUsd() =>
      throw StateError('Budget tests use snapshots in the database');
}

void main() {
  final december = DateTime(2026, 12);
  final january = DateTime(2027, 1);
  final february = DateTime(2027, 2);
  const food = 1;
  const salary = 2;
  const wallet = 1;
  const cash = 2;
  const otherWallet = 3;
  const limit = Money(10000, 'CNY');

  late AppDatabase db;
  late LedgerService ledger;
  late BudgetLimitService budgets;
  late DateTime now;

  setUp(() async {
    now = DateTime(2026, 12, 5);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final fx = FxService(db, _NoNetworkRates(), clock: () => now);
    ledger = LedgerService(db, fx, clock: () => now);
    budgets = BudgetLimitService(db, ledger, fx, clock: () => now);
    await db.batch((batch) {
      batch.insert(
        db.settings,
        SettingsCompanion.insert(key: 'mainCurrency', value: 'CNY'),
      );
      for (final (name, currency) in [
        ('Wallet', 'CNY'),
        ('Cash', 'PKR'),
        ('Other wallet', 'CNY'),
      ]) {
        batch.insert(
          db.accounts,
          AccountsCompanion.insert(
            name: name,
            currency: currency,
            sortOrder: 0,
          ),
        );
      }
      batch.insertAll(db.categories, [
        CategoriesCompanion.insert(
          name: 'Food',
          kind: 'expense',
          iconKey: 'tag',
        ),
        CategoriesCompanion.insert(
          name: 'Salary',
          kind: 'income',
          iconKey: 'tag',
        ),
      ]);
    });
  });

  Future<int> expense(DateTime date, Money amount) => ledger.addExpense(
    accountId: amount.currency == 'CNY' ? wallet : cash,
    amount: amount,
    categoryId: food,
    at: date,
  );

  for (final ledgerFirst in [true, false]) {
    test(
      'synchronization keeps independent subscriptions ledgerFirst=$ledgerFirst',
      () async {
        await expense(now, const Money(41110, 'CNY'));
        await budgets.setLimit(food, now, const Money(100000, 'CNY'));
        final balances = StreamIterator(
          ledger.watchBalances().distinct(
            (a, b) => a.first.account.name == b.first.account.name,
          ),
        );
        final statuses = StreamIterator(
          budgets
              .watchStatus(now)
              .distinct((a, b) => a.firstOrNull?.limit == b.firstOrNull?.limit),
        );
        addTearDown(balances.cancel);
        addTearDown(statuses.cancel);
        if (ledgerFirst) await balances.moveNext();
        await statuses.moveNext();
        if (!ledgerFirst) await balances.moveNext();
        expect(statuses.current.single.percentage.toString(), '41.11');
        if (!ledgerFirst) {
          await (db.update(db.accounts)..where((a) => a.id.equals(wallet)))
              .write(const AccountsCompanion(name: Value('Renamed')));
          await balances.moveNext().timeout(const Duration(seconds: 2));
          expect(balances.current.first.account.name, 'Renamed');
        }
        await budgets.setLimit(food, now, const Money(80000, 'CNY'));
        await statuses.moveNext().timeout(const Duration(seconds: 2));
        expect(statuses.current.single.percentage.toString(), '51.38');
        await budgets.removeLimit(food, now);
        await statuses.moveNext();
        expect(statuses.current, isEmpty);
        await budgets.setLimit(food, now, limit);
        await statuses.moveNext();
        expect(statuses.current.single.limit, limit);
      },
    );
  }

  Future<void> rates(String date, String pkrPerUsd) => db.batch((batch) {
    for (final (currency, rate) in [('CNY', '6'), ('PKR', pkrPerUsd)]) {
      batch.insert(
        db.fxSnapshots,
        FxSnapshotsCompanion.insert(
          day: date,
          currency: currency,
          perUsd: rate,
          fetchedAt: now,
        ),
      );
    }
  });

  test(
    'inherits the last limit after skipped months and preserves earlier limits',
    () async {
      expect(await budgets.status(december), isEmpty);
      await budgets.setLimit(food, now, limit);
      await expense(now, const Money(5000, 'CNY'));
      now = DateTime(2027, 2, 7);
      final inherited = (await budgets.status(february)).single;
      expect(inherited.limit, limit);
      expect(inherited.spent, const Money(0, 'CNY'));
      expect((await budgets.status(january)).single.limit, limit);

      const revised = Money(12000, 'CNY');
      await budgets.setLimit(food, february, revised);
      expect(
        (await budgets.status(december)).single.spent,
        const Money(5000, 'CNY'),
      );
      expect((await budgets.status(december)).single.limit, limit);
      expect((await budgets.status(january)).single.limit, limit);
      expect((await budgets.status(february)).single.limit, revised);
      expect((await budgets.status(DateTime(2027, 3))).single.limit, revised);
      await expectLater(
        budgets.setLimit(food, december, revised),
        throwsArgumentError,
      );
      await expectLater(
        budgets.removeLimit(food, DateTime(2027, 3)),
        throwsArgumentError,
      );
    },
  );

  test(
    'removal stays in effect on rollover and a later month can set a new limit',
    () async {
      await budgets.setLimit(food, december, limit);
      now = DateTime(2027, 1, 5);
      await budgets.removeLimit(food, january);
      await budgets.removeLimit(food, january);
      expect((await budgets.status(december)).single.limit, limit);
      expect(await budgets.status(january), isEmpty);
      expect(await budgets.status(february), isEmpty);
      now = DateTime(2027, 2, 5);
      const newLimit = Money(14000, 'CNY');
      await budgets.setLimit(food, february, newLimit);
      expect((await budgets.status(february)).single.limit, newLimit);
      expect(await budgets.status(january), isEmpty);
    },
  );

  test('validates amount, currency, and active expense categories', () async {
    await expectLater(
      budgets.setLimit(salary, december, limit),
      throwsArgumentError,
    );
    await expectLater(
      budgets.setLimit(900, december, limit),
      throwsArgumentError,
    );
    for (final invalid in [
      const Money(0, 'CNY'),
      const Money(-1, 'CNY'),
      const Money(1, 'XYZ'),
    ]) {
      await expectLater(
        budgets.setLimit(food, december, invalid),
        throwsArgumentError,
      );
    }
    expect(await budgets.status(december), isEmpty);
    await budgets.setLimit(food, december, limit);
    await (db.update(db.categories)..where((row) => row.id.equals(food))).write(
      const CategoriesCompanion(archived: Value(true)),
    );
    await expectLater(
      budgets.setLimit(food, december, limit),
      throwsArgumentError,
    );
    await expectLater(budgets.removeLimit(food, december), throwsArgumentError);
    final archived = (await budgets.status(december)).single;
    expect(archived.category.archived, isTrue);
    expect(archived.limit, limit);
  });

  test('category delete and Undo preserve the destination and recover the source limit', () async {
    final destination = await db
        .into(db.categories)
        .insert(
          CategoriesCompanion.insert(
            name: 'Groceries',
            kind: 'expense',
            iconKey: 'tag',
          ),
        );
    const destinationLimit = Money(20000, 'CNY');
    await budgets.setLimit(food, december, limit);
    now = DateTime(2027, 1, 5);
    await budgets.removeLimit(food, january);
    now = DateTime(2027, 2, 5);
    await budgets.setLimit(food, february, const Money(16000, 'CNY'));
    await budgets.setLimit(destination, february, destinationLimit);
    await budgets.setOverallLimit(february, limit);
    await expense(now, const Money(1500, 'CNY'));
    final receipt = await DeletionService(db)
        .deleteCategory(food, moveToCategoryId: destination);
    final remaining = (await budgets.status(february)).single;
    expect(remaining.limit, destinationLimit);
    expect(remaining.spent, const Money(1500, 'CNY'));
    expect(
      (await budgets.overallStatus(february)).spent,
      const Money(1500, 'CNY'),
    );
    await receipt.restore();
    expect(
      (await budgets.overallStatus(february)).spent,
      const Money(1500, 'CNY'),
    );
    expect((await budgets.status(december)).single.limit, limit);
    expect(await budgets.status(january), isEmpty);
    final restored = await budgets.status(february);
    final restoredSource = restored.firstWhere(
      (row) => row.category.id == food,
    );
    expect(restoredSource.limit, const Money(16000, 'CNY'));
    expect(restoredSource.spent, const Money(1500, 'CNY'));
    expect(
      restored.firstWhere((row) => row.category.id == destination).limit,
      destinationLimit,
    );
  });

  test('counts only expenses in the requested local month', () async {
    await budgets.setLimit(food, december, limit);
    await budgets.setOverallLimit(december, limit);
    await expense(
      december.subtract(const Duration(seconds: 1)),
      const Money(1100, 'CNY'),
    );
    await expense(december, const Money(2000, 'CNY'));
    await expense(
      january.subtract(const Duration(seconds: 1)),
      const Money(500, 'CNY'),
    );
    await expense(january, const Money(800, 'CNY'));
    await ledger.addIncome(
      accountId: wallet,
      amount: const Money(30000, 'CNY'),
      categoryId: salary,
      at: now,
    );
    await ledger.addTransfer(
      fromAccountId: wallet,
      toAccountId: otherWallet,
      amount: const Money(1200, 'CNY'),
      at: now,
    );
    expect(
      (await budgets.status(december)).single.spent,
      const Money(2500, 'CNY'),
    );
    expect(
      (await budgets.status(january)).single.spent,
      const Money(800, 'CNY'),
    );
    expect(
      (await budgets.overallStatus(december)).spent,
      const Money(2500, 'CNY'),
    );
    expect(
      (await budgets.overallStatus(january)).spent,
      const Money(800, 'CNY'),
    );
    expect(await budgets.overallLimit(january), limit);
    now = january;
    await budgets.removeOverallLimit(january);
    expect(await budgets.overallLimit(december), limit);
    expect(await budgets.overallLimit(february), isNull);
  });

  test(
    'reaches 50, 80, and 100 percent exactly, without rates for CNY expenses',
    () async {
      await budgets.setLimit(food, december, limit);
      for (final (increment, percentage, threshold) in [
        (4999, '49.99', null),
        (1, '50', 50),
        (2999, '79.99', 50),
        (1, '80', 80),
        (1999, '99.99', 80),
        (1, '100', 100),
      ]) {
        await expense(now, Money(increment, 'CNY'));
        final current = (await budgets.status(december)).single;
        expect(current.percentage, Decimal.parse(percentage));
        expect(current.highestReachedThreshold, threshold);
        expect(current.unconvertedCount, 0);
      }
    },
  );

  test('uses each local expense day and keeps the budget currency after main currency changes', () async {
    await budgets.setLimit(food, december, limit);
    await rates('2026-12-05', '300');
    await expense(now, const Money(100000, 'PKR')); // 20 CNY.
    final nextDay = DateTime(2026, 12, 6);
    final id = await expense(nextDay, const Money(100000, 'PKR'));
    await rates('2026-12-06', '240'); // The second expense is 25 CNY.
    final posted = await (db.select(
      db.transactions,
    )..where((row) => row.id.equals(id))).getSingle();
    expect(posted.fxDay, '2026-12-05');
    expect(
      (await ledger.spending(december, january)).categories.single.total,
      const Money(4000, 'CNY'),
    );
    expect(
      (await budgets.status(december)).single.spent,
      const Money(4500, 'CNY'),
    );

    await (db.update(db.settings)
          ..where((row) => row.key.equals('mainCurrency')))
        .write(const SettingsCompanion(value: Value('PKR')));
    final current = (await budgets.status(december)).single;
    expect(current.limit, limit);
    expect(current.spent, const Money(4500, 'CNY'));
    expect(current.unconvertedCount, 0);
  });

  test(
    'watches ledger and exact-date FX changes without guessing a prior rate',
    () async {
      await rates('2026-12-04', '300');
      await budgets.setLimit(food, december, limit);
      final updates = StreamIterator(budgets.watchStatus(december));
      addTearDown(updates.cancel);
      expect(await updates.moveNext(), isTrue);
      expect(updates.current.single.spent, const Money(0, 'CNY'));

      await expense(now, const Money(5000, 'CNY'));
      expect(await updates.moveNext(), isTrue);
      expect(updates.current.single.highestReachedThreshold, 50);
      await expense(now, const Money(150000, 'PKR'));
      expect(await updates.moveNext(), isTrue);
      expect(updates.current.single.spent, const Money(5000, 'CNY'));
      expect(updates.current.single.unconvertedCount, 1);
      expect(updates.current.single.percentage, isNull);
      expect(updates.current.single.highestReachedThreshold, isNull);

      await rates('2026-12-05', '300');
      expect(await updates.moveNext(), isTrue);
      expect(updates.current.single.spent, const Money(8000, 'CNY'));
      expect(updates.current.single.unconvertedCount, 0);
      expect(updates.current.single.highestReachedThreshold, 80);

      await budgets.removeLimit(food, december);
      expect(await updates.moveNext(), isTrue);
      expect(updates.current, isEmpty);
    },
  );
}
