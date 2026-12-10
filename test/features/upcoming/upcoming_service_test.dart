import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/accounts/account_service.dart';
import 'package:budget_app/features/categories/category_service.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/fx/rates_api.dart';
import 'package:budget_app/features/ledger/deletion_service.dart';
import 'package:budget_app/features/ledger/ledger_errors.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/upcoming/upcoming_service.dart';
import 'package:decimal/decimal.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _OfflineRates implements RatesApi {
  @override
  Future<Map<String, Decimal>> latestPerUsd() =>
      throw StateError('Upcoming tests use the database only');
}

Matcher _ledgerError(String code) =>
    isA<LedgerException>().having((error) => error.code, 'code', code);

void main() {
  late AppDatabase db;
  late LedgerService ledger;
  late UpcomingService upcoming;
  late DeletionService deletion;
  late DateTime now;

  setUp(() async {
    now = DateTime(2026, 1, 31, 13, 10);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.seedIfEmpty();
    final fx = FxService(db, _OfflineRates(), clock: () => now);
    ledger = LedgerService(db, fx, clock: () => now);
    upcoming = UpcomingService(db, ledger, clock: () => now);
    deletion = DeletionService(db);
  });

  TransactionDraft draft(
    DateTime day, {
    int account = 1,
    int category = 1,
    int minor = 12500,
    String currency = 'CNY',
    String kind = 'expense',
    String? note = 'Bill',
  }) => TransactionDraft(
    kind: kind,
    amount: Money(minor, currency),
    accountId: account,
    categoryId: category,
    at: day,
    note: note,
  );

  Future<int> oneOff({
    int account = 1,
    int category = 1,
    String kind = 'expense',
  }) async {
    final id = await upcoming.createSchedule(
      draft(now, account: account, category: category, kind: kind),
    );
    await upcoming.materializeThrough(now);
    return (await upcoming.occurrences(scheduleId: id)).single.id;
  }

  Future<UpcomingOccurrence> get(int id) async =>
      (await upcoming.occurrences()).singleWhere((row) => row.id == id);

  Future<UpcomingOccurrence> post(int id, {Money? amount, DateTime? at}) async {
    final row = await get(id);
    return upcoming.settle(
      id,
      expectedRevision: row.revision,
      amount: amount,
      at: at,
    );
  }

  test(
    'Stop holds its confirmed cutoff if midnight passes while applying it',
    () async {
      now = DateTime(2026, 1, 31, 23, 59);
      var reading = 0;
      final service = UpcomingService(
        db,
        ledger,
        clock: () {
          return reading++ < 2 ? now : DateTime(2026, 2, 1);
        },
      );
      final id = await service.createSchedule(
        draft(DateTime(2026, 2, 1)),
        repeat: UpcomingRepeat.weekly,
      );
      final approved = await service.previewStop(id);
      expect(approved.tomorrow, '2026-02-01');
      await service.stopSchedule(approved);
      await service.materializeThrough(DateTime(2026, 3, 1));
      expect(await service.occurrences(scheduleId: id), isEmpty);
    },
  );

  test('one-time and weekly local scheduling leaves balances and entries unchanged', () async {
    final before = await ledger.balances();
    final once = await upcoming.createSchedule(draft(now));
    final weekly = await upcoming.createSchedule(
      draft(DateTime(2026, 1, 29)),
      repeat: UpcomingRepeat.weekly,
    );
    await upcoming.materializeThrough(DateTime(2026, 2, 13));
    expect(
      (await upcoming.occurrences(scheduleId: once)).map((row) => row.dueDay),
      ['2026-01-31'],
    );
    expect(
      (await upcoming.occurrences(scheduleId: weekly)).map((row) => row.dueDay),
      ['2026-01-29', '2026-02-05', '2026-02-12'],
    );
    expect(await db.select(db.transactions).get(), isEmpty);
    expect(
      (await ledger.balances()).map((row) => row.balance),
      before.map((row) => row.balance),
    );
  });

  test('monthly and yearly schedules retain their original day after short months and leap years', () async {
    final monthly = await upcoming.createSchedule(
      draft(now),
      repeat: UpcomingRepeat.monthly,
    );
    await upcoming.materializeThrough(DateTime(2026, 4, 30));
    expect(
      (await upcoming.occurrences(scheduleId: monthly))
          .map((row) => row.dueDay),
      ['2026-01-31', '2026-02-28', '2026-03-31', '2026-04-30'],
    );
    final leapMonthly = await upcoming.createSchedule(
      draft(DateTime(2028, 1, 31)),
      repeat: UpcomingRepeat.monthly,
    );
    final yearly = await upcoming.createSchedule(
      draft(DateTime(2028, 2, 29)),
      repeat: UpcomingRepeat.yearly,
    );
    await upcoming.materializeThrough(DateTime(2028, 3, 31));
    expect(
      (await upcoming.occurrences(scheduleId: leapMonthly))
          .map((row) => row.dueDay),
      ['2028-01-31', '2028-02-29', '2028-03-31'],
    );
    await upcoming.materializeThrough(DateTime(2032, 3, 1));
    expect(
      (await upcoming.occurrences(scheduleId: yearly)).map((row) => row.dueDay),
      ['2028-02-29', '2029-02-28', '2030-02-28', '2031-02-28', '2032-02-29'],
    );
  });

  test('repeated catch-up keeps separate pending bills and expected income with stable IDs', () async {
    final starts = DateTime(2025, 12, 31);
    final bill = await upcoming.createSchedule(
      draft(starts),
      repeat: UpcomingRepeat.monthly,
    );
    final income = await upcoming.createSchedule(
      draft(starts, category: 13, kind: 'income'),
      repeat: UpcomingRepeat.monthly,
    );
    now = DateTime(2026, 3, 31, 15);
    await upcoming.materializeThrough(now);
    final before = await upcoming.occurrences();
    await upcoming.materializeThrough(now);
    expect(await upcoming.occurrences(), before);
    for (final schedule in [bill, income]) {
      final rows = await upcoming.occurrences(scheduleId: schedule);
      expect(rows.map((row) => row.dueDay), [
        '2025-12-31',
        '2026-01-31',
        '2026-02-28',
        '2026-03-31',
      ]);
      expect(rows.every((row) => row.status == 'pending'), isTrue);
    }
    expect(await db.select(db.transactions).get(), isEmpty);
  });

  test('recurring edit catches up today under the old rule and revises only future pending rows', () async {
    final starts = DateTime(2026, 1, 7);
    final id = await upcoming.createSchedule(
      draft(starts),
      repeat: UpcomingRepeat.weekly,
    );
    await upcoming.materializeThrough(DateTime(2026, 1, 14));
    final earlier = await upcoming.occurrences(scheduleId: id);
    await post(earlier.first.id);
    await upcoming.skip(
      earlier.last.id,
      expectedRevision: earlier.last.revision,
    );
    now = DateTime(2026, 2, 4, 15);
    await upcoming.editSchedule(
      id,
      draft(starts, minor: 20000),
      repeat: UpcomingRepeat.weekly,
    );
    await upcoming.materializeThrough(DateTime(2026, 2, 11));
    final initial = await upcoming.occurrences(scheduleId: id);
    expect(initial.map((row) => (row.dueDay, row.amountMinor, row.status)), [
      ('2026-01-07', 12500, 'posted'),
      ('2026-01-14', 12500, 'skipped'),
      ('2026-01-21', 12500, 'pending'),
      ('2026-01-28', 12500, 'pending'),
      ('2026-02-04', 12500, 'pending'),
      ('2026-02-11', 20000, 'pending'),
    ]);

    await upcoming.editSchedule(
      id,
      draft(starts, minor: 22000),
      repeat: UpcomingRepeat.weekly,
    );
    final unchangedDate = (await upcoming.occurrences(scheduleId: id)).last;
    expect(unchangedDate.id, initial.last.id);
    expect(unchangedDate.amountMinor, 22000);
    await expectLater(
      upcoming.settle(
        unchangedDate.id,
        expectedRevision: initial.last.revision,
      ),
      throwsA(_ledgerError('stale_occurrence')),
    );
    await upcoming.editSchedule(
      id,
      draft(DateTime(2026, 2, 5)),
      repeat: UpcomingRepeat.weekly,
    );
    await expectLater(
      upcoming.skip(unchangedDate.id, expectedRevision: unchangedDate.revision),
      throwsA(_ledgerError('stale_occurrence')),
    );
    expect(
      (await upcoming.occurrences(scheduleId: id)).last.dueDay,
      '2026-02-05',
    );
    expect(await db.select(db.transactions).get(), hasLength(1));
  });

  test(
    'invalid recurring edit rolls back catch-up and leaves the old rule usable',
    () async {
      final starts = DateTime(2026, 1, 7);
      final id = await upcoming.createSchedule(
        draft(starts),
        repeat: UpcomingRepeat.weekly,
      );
      await expectLater(
        upcoming.editSchedule(
          id,
          draft(starts, minor: 0),
          repeat: UpcomingRepeat.monthly,
        ),
        throwsA(_ledgerError('non_positive_amount')),
      );
      expect(await upcoming.occurrences(scheduleId: id), isEmpty);
      await upcoming.materializeThrough(now);
      expect(
        (await upcoming.occurrences(scheduleId: id)).map((row) => row.dueDay),
        ['2026-01-07', '2026-01-14', '2026-01-21', '2026-01-28'],
      );
    },
  );

  test('rescheduling an overdue one-time item keeps resolved history and retires its old revision', () async {
    final id = await upcoming.createSchedule(draft(DateTime(2026, 1, 28)));
    await upcoming.materializeThrough(now);
    final first = (await upcoming.occurrences(scheduleId: id)).single;
    final paid = await post(first.id);

    await upcoming.editSchedule(
      id,
      draft(DateTime(2026, 2, 2)),
      repeat: UpcomingRepeat.none,
    );
    now = DateTime(2026, 2, 3);
    await upcoming.materializeThrough(now);
    final overdue = (await upcoming.pendingOccurrences()).single;

    await upcoming.editSchedule(
      id,
      draft(DateTime(2026, 2, 10)),
      repeat: UpcomingRepeat.none,
    );
    await upcoming.materializeThrough(DateTime(2026, 2, 28));
    await upcoming.materializeThrough(DateTime(2026, 2, 28));
    final rows = await upcoming.occurrences(scheduleId: id);
    expect(rows.first, paid);
    expect(rows.map((row) => (row.id, row.dueDay, row.status)), [
      (paid.id, '2026-01-28', 'posted'),
      (overdue.id, '2026-02-10', 'pending'),
    ]);
    await expectLater(
      upcoming.settle(overdue.id, expectedRevision: overdue.revision),
      throwsA(_ledgerError('stale_occurrence')),
    );
    expect(await db.select(db.transactions).get(), hasLength(1));
  });

  test('reassigning one pending occurrence invalidates old actions and retains the schedule', () async {
    final id = await upcoming.createSchedule(
      draft(now),
      repeat: UpcomingRepeat.monthly,
    );
    await upcoming.materializeThrough(DateTime(2026, 2, 28));
    final first = (await upcoming.occurrences(scheduleId: id)).first;
    final revised = await upcoming.editOccurrence(
      first.id,
      expectedRevision: first.revision,
      accountId: 2,
      categoryId: 2,
      amount: const Money(25000, 'CNY'),
      note: 'Reassigned',
    );
    expect(revised.dueDay, first.dueDay);
    await expectLater(
      upcoming.skip(first.id, expectedRevision: first.revision),
      throwsA(_ledgerError('stale_occurrence')),
    );
    await post(first.id);
    expect((await db.select(db.transactions).get()).single.accountId, 2);
    final next = (await upcoming.occurrences(scheduleId: id)).last;
    expect((next.accountId, next.categoryId, next.amountMinor), (1, 1, 12500));
  });

  test(
    'Paid uses the actual entry date and an amount change applies only once',
    () async {
      final id = await upcoming.createSchedule(
        draft(DateTime(2026, 1, 20)),
        repeat: UpcomingRepeat.monthly,
      );
      await upcoming.materializeThrough(DateTime(2026, 2, 20));
      final first = (await upcoming.occurrences(scheduleId: id)).first;
      final paid = await post(
        first.id,
        amount: const Money(15000, 'CNY'),
        at: DateTime(2026, 1, 29, 12),
      );
      expect(
        (paid.status, paid.dueDay, paid.postedAmountMinor),
        ('posted', '2026-01-20', 15000),
      );
      final tx = (await db.select(db.transactions).get()).single;
      expect(
        (tx.id, tx.kind, tx.amountMinor, tx.note),
        (paid.transactionId, 'expense', 15000, 'Bill'),
      );
      expect(tx.occurredAt, DateTime(2026, 1, 29, 12));
      expect(
        (await upcoming.occurrences(scheduleId: id)).last.amountMinor,
        12500,
      );
      expect(
        await upcoming.settle(first.id, expectedRevision: first.revision),
        paid,
      );
    },
  );

  test(
    'concurrent Received taps produce one income with the default actual date',
    () async {
      final id = await oneOff(category: 13, kind: 'income');
      final occurrence = await get(id);
      final outcomes = await Future.wait([
        upcoming.settle(id, expectedRevision: occurrence.revision),
        upcoming.settle(id, expectedRevision: occurrence.revision),
      ]);
      expect(outcomes.first, outcomes.last);
      final tx = (await db.select(db.transactions).get()).single;
      expect(
        (tx.id, tx.kind, tx.occurredAt),
        (outcomes.first.transactionId, 'income', now),
      );
    },
  );

  test('Paid and Skip competing on one occurrence return the same committed outcome', () async {
    for (final skipFirst in [true, false]) {
      final id = await oneOff();
      final revision = (await get(id)).revision;
      Future<UpcomingOccurrence> skip() =>
          upcoming.skip(id, expectedRevision: revision);
      Future<UpcomingOccurrence> settle() =>
          upcoming.settle(id, expectedRevision: revision);
      final outcomes = await Future.wait(
        skipFirst ? [skip(), settle()] : [settle(), skip()],
      );
      expect(outcomes.first, outcomes.last);
      expect(outcomes.first.status, skipFirst ? 'skipped' : 'posted');
    }
    expect(await db.select(db.transactions).get(), hasLength(1));
  });

  test(
    'invalid ledger data leaves the occurrence pending and does not post',
    () async {
      final id = await oneOff();
      await expectLater(
        post(id, amount: const Money(15000, 'PKR')),
        throwsA(_ledgerError('currency_mismatch')),
      );
      expect((await get(id)).status, 'pending');
      expect(await db.select(db.transactions).get(), isEmpty);
    },
  );

  test(
    'a failed occurrence update rolls back an already inserted ledger entry',
    () async {
      final id = await oneOff();
      await db.customStatement("""
      CREATE TRIGGER refuse_post BEFORE UPDATE OF status ON upcoming_occurrences
      WHEN NEW.status = 'posted'
      BEGIN SELECT RAISE(ABORT, 'forced occurrence update failure'); END
    """);
      await expectLater(
        post(id),
        throwsA(
          predicate(
            (error) =>
                error.toString().contains('forced occurrence update failure'),
          ),
        ),
      );
      expect(await db.select(db.transactions).get(), isEmpty);
      expect((await get(id)).status, 'pending');
      await db.customStatement('DROP TRIGGER refuse_post');
      expect((await post(id)).status, 'posted');
      expect(await db.select(db.transactions).get(), hasLength(1));
    },
  );

  test(
    'archive blocks posting, leaves the item visible and still permits Skip',
    () async {
      final first = await oneOff();
      final second = await oneOff(account: 2, category: 2);
      await AccountService(db).archiveAccount(1);
      await CategoryService(db).archiveCategory(2);
      await expectLater(post(first), throwsA(_ledgerError('archived_account')));
      await expectLater(
        post(second),
        throwsA(_ledgerError('unknown_category')),
      );
      expect((await upcoming.occurrences()).map((row) => row.status), [
        'pending',
        'pending',
      ]);
      expect(
        (await upcoming.skip(
          second,
          expectedRevision: (await get(second)).revision,
        )).status,
        'skipped',
      );
      await AccountService(db).unarchiveAccount(1);
      expect((await post(first)).status, 'posted');
    },
  );

  group('moving account Upcoming links', () {
    Future<int> linkedRule() => upcoming.createSchedule(
      draft(DateTime(2026, 1, 17)),
      repeat: UpcomingRepeat.weekly,
    );

    test(
      'rejects a cross-currency move without changing persisted rows',
      () async {
        final id = await linkedRule();
        await upcoming.materializeThrough(DateTime(2026, 1, 24));
        final before = await upcoming.occurrences();
        final rule = await upcoming.schedule(id);
        await ledger.addExpense(
          accountId: 1,
          categoryId: 1,
          amount: const Money(1000, 'CNY'),
        );
        final entries = await db.select(db.transactions).get();
        final candidate = await upcoming.previewAccountMove(1, 2);
        final pkr = await AccountService(db).validateAccount(5);
        final invalid = UpcomingAccountMovePreview(
          candidate.source,
          pkr,
          candidate.schedules,
          candidate.pending,
          candidate.due,
          now,
        );
        await expectLater(
          upcoming.moveAccountLinks(invalid),
          throwsA(_ledgerError('invalid_move_destination')),
        );
        expect(await upcoming.schedule(id), rule);
        expect(await upcoming.occurrences(), before);
        expect(await db.select(db.transactions).get(), entries);
      },
    );

    test(
      'previews missed dates without writes and moves only source links',
      () async {
        final resolvedId = await oneOff();
        final original = await get(resolvedId);
        final resolved = await upcoming.skip(
          resolvedId,
          expectedRevision: original.revision,
        );
        final rule = await linkedRule();
        await upcoming.materializeThrough(DateTime(2026, 1, 24));
        final first = (await upcoming.occurrences(scheduleId: rule)).first;
        await upcoming.editOccurrence(
          first.id,
          expectedRevision: first.revision,
          accountId: 3,
          categoryId: 1,
          amount: const Money(12500, 'CNY'),
          note: 'Bill',
        );
        final old = (await upcoming.occurrences(scheduleId: rule)).last;
        final preview = await upcoming.previewAccountMove(1, 2);
        expect(preview.schedules.map((r) => r.id), [rule]);
        expect(preview.pending.map((r) => r.id), [old.id]);
        expect(preview.due.map((r) => r.day), ['2026-01-31']);
        expect(await upcoming.occurrences(scheduleId: rule), hasLength(2));
        expect((await upcoming.schedule(rule))!.nextDueDay, '2026-01-31');
        final result = await upcoming.moveAccountLinks(preview);
        expect(result, (schedules: 1, items: 2));
        expect((await get(old.id)).revision, old.revision + 1);
        expect((await get(first.id)).accountId, 3);
        expect(await get(resolvedId), resolved);
        await expectLater(
          upcoming.settle(old.id, expectedRevision: old.revision),
          throwsA(_ledgerError('stale_occurrence')),
        );
        expect(await db.select(db.transactions).get(), isEmpty);
        expect((await upcoming.schedule(rule))!.anchorDay, '2026-01-17');
        await upcoming.materializeThrough(DateTime(2026, 2, 7));
        final rows = await upcoming.occurrences(scheduleId: rule);
        expect(rows.skip(1).map((r) => r.accountId), [2, 2, 2]);
        await upcoming.settle(old.id, expectedRevision: old.revision + 1);
        expect((await db.select(db.transactions).get()).single.accountId, 2);
      },
    );

    test(
      'changed links or an archived destination require a fresh move',
      () async {
        final rule = await linkedRule();
        final preview = await upcoming.previewAccountMove(1, 2);
        await upcoming.createSchedule(draft(DateTime(2026, 2, 15)));
        await expectLater(
          upcoming.moveAccountLinks(preview),
          throwsA(_ledgerError('changed')),
        );
        final fresh = await upcoming.previewAccountMove(1, 2);
        await AccountService(db).archiveAccount(2);
        await expectLater(
          upcoming.moveAccountLinks(fresh),
          throwsA(_ledgerError('invalid_move_destination')),
        );
        expect((await upcoming.schedule(rule))!.accountId, 1);
        expect(await upcoming.occurrences(), isEmpty);
      },
    );

    test(
      'rolls back materialization and writes after a partial failure',
      () async {
        final rule = await linkedRule();
        final preview = await upcoming.previewAccountMove(1, 2);
        await db.customStatement("""
        CREATE TRIGGER reject_link_move BEFORE UPDATE OF account_id ON upcoming_occurrences
        WHEN NEW.account_id = 2 BEGIN SELECT RAISE(ABORT, 'Injected failure'); END
        """);
        await expectLater(
          upcoming.moveAccountLinks(preview),
          throwsA(anything),
        );
        expect((await upcoming.schedule(rule))!.accountId, 1);
        expect((await upcoming.schedule(rule))!.nextDueDay, '2026-01-17');
        expect(await upcoming.occurrences(), isEmpty);
        expect(await db.select(db.transactions).get(), isEmpty);
      },
    );
  });

  test('hard delete blocks active and pending references even when moving ledger entries', () async {
    final future = DateTime(2026, 3, 1);
    final schedule = await upcoming.createSchedule(
      draft(future),
      repeat: UpcomingRepeat.monthly,
    );
    expect(await upcoming.occurrences(scheduleId: schedule), isEmpty);
    await expectLater(
      deletion.deleteAccount(1),
      throwsA(_ledgerError('upcoming_reference')),
    );
    await expectLater(
      deletion.deleteCategory(1, moveToCategoryId: 2),
      throwsA(_ledgerError('upcoming_reference')),
    );

    final pending = await oneOff(category: 2, account: 2);
    final ledgerId = await ledger.addExpense(
      accountId: 2,
      categoryId: 2,
      amount: const Money(500, 'CNY'),
    );
    await expectLater(
      deletion.deleteAccount(2),
      throwsA(_ledgerError('upcoming_reference')),
    );
    await expectLater(
      deletion.deleteCategory(2, moveToCategoryId: 3),
      throwsA(_ledgerError('upcoming_reference')),
    );
    final tx = (await db.select(db.transactions).get()).single;
    expect((tx.id, tx.categoryId), (ledgerId, 2));
    expect((await get(pending)).categoryId, 2);
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });

  test('resolved history alone allows category move/delete and account delete with Undo', () async {
    final id = await oneOff();
    final posted = await post(id);
    final skippedId = await oneOff();
    final skipped = await upcoming.skip(
      skippedId,
      expectedRevision: (await get(skippedId)).revision,
    );
    final categoryReceipt = await deletion.deleteCategory(
      1,
      moveToCategoryId: 2,
    );
    expect((await db.select(db.transactions).get()).single.categoryId, 2);
    expect(await get(id), posted);
    expect(await get(skippedId), skipped);
    await categoryReceipt.restore();
    expect((await db.select(db.transactions).get()).single.categoryId, 1);
    final accountReceipt = await deletion.deleteAccount(1);
    expect(await db.select(db.transactions).get(), isEmpty);
    expect(await upcoming.settle(id, expectedRevision: 0), posted);
    expect(await get(skippedId), skipped);
    await accountReceipt.restore();
    expect(
      (await db.select(db.transactions).get()).single.id,
      posted.transactionId,
    );
    expect(await get(id), posted);
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });

  test('single and bulk deletion keep the recorded result and Undo restores the original ID', () async {
    final id = await oneOff();
    final before = await get(id);
    final paid = await post(id);
    final txId = paid.transactionId!;
    for (final bulk in [false, true]) {
      final receipt = bulk
          ? await deletion.deleteMany([txId])
          : await deletion.deleteTransaction(txId);
      expect(
        await upcoming.settle(id, expectedRevision: before.revision),
        paid,
      );
      expect(await db.select(db.transactions).get(), isEmpty);
      await receipt.restore();
      expect(
        await upcoming.settle(id, expectedRevision: before.revision),
        paid,
      );
      expect((await db.select(db.transactions).get()).single.id, txId);
    }
  });
}
