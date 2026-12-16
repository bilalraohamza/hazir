import 'package:budget_app/app/providers.dart';
import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/agent/tools/tool_spec.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/upcoming/upcoming_service.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../app/shell_fixture.dart';

void main() {
  late AppDatabase db;
  late ProviderContainer scope;
  late DateTime now;
  late UpcomingService upcoming;
  const cny = {'currency': 'CNY', 'amount': '50'};
  setUp(() async {
    now = DateTime(2026, 12, 8, 13);
    db = AppDatabase(NativeDatabase.memory());
    await db.seedIfEmpty();
    final fx = FxService(db, PendingRatesApi(), clock: () => now);
    scope = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        upcomingClockProvider.overrideWithValue(() => now),
        fxServiceProvider.overrideWithValue(fx),
      ],
    );
    addTearDown(() async {
      scope.dispose();
      await db.close();
    });
    upcoming = scope.read(upcomingServiceProvider);
  });

  ToolSpec tool(String name) => scope.read(toolRegistryProvider).byName(name)!;
  ToolOk ok(ToolResult result) {
    expect(result, isA<ToolOk>(), reason: result.toJson().toString());
    return result as ToolOk;
  }

  Future<ToolOk> preview(String name, Map<String, Object?> args) async =>
      ok(await tool(name).validate!(args));
  Future<ToolOk> write(String name, Map<String, Object?> args) async =>
      ok(await tool(name).execute!((await preview(name, args)).data));

  for (final change in ['edit', 'skip', 'cancel', 'settle', 'generate']) {
    test('schedule consequences invalidate after $change', () async {
      final id = await upcoming.createSchedule(
        TransactionDraft(
          kind: 'expense',
          accountId: 1,
          categoryId: 1,
          amount: const Money(5000, 'CNY'),
          at: DateTime(2026, 12, 10),
        ),
        repeat: UpcomingRepeat.weekly,
      );
      await upcoming.materializeThrough(DateTime(2026, 12, 18));
      final before = await upcoming.occurrences(scheduleId: id);
      final args = {'schedule_id': id, 'amount': '75'};
      const name = 'update_upcoming_item';
      final p = await preview(name, args);
      expect(await upcoming.occurrences(scheduleId: id), before);
      final item = before.first;
      switch (change) {
        case 'edit':
          await upcoming.editOccurrence(
            item.id,
            expectedRevision: item.revision,
            accountId: 2,
            categoryId: 1,
            amount: const Money(9000, 'CNY'),
            note: 'Special',
          );
        case 'skip':
          await upcoming.skip(item.id, expectedRevision: item.revision);
        case 'cancel':
          await upcoming.cancelOccurrence(
            item.id,
            expectedRevision: item.revision,
          );
        case 'settle':
          await upcoming.settle(item.id, expectedRevision: item.revision);
        case 'generate':
          await upcoming.materializeThrough(DateTime(2026, 12, 27));
      }
      final expected = await upcoming.occurrences(scheduleId: id);
      expect(
        await tool(name).execute!(p.data),
        isA<ToolError>().having((e) => e.code, 'code', 'changed'),
      );
      expect(await upcoming.occurrences(scheduleId: id), expected);
      final fresh = await preview(name, args);
      if (change == 'edit') {
        final changes = fresh.data['effects'] as List;
        expect(changes, hasLength(2));
        expect(changes.first['different'], true);
        expect(changes.last['different'], false);
      }
      ok(await tool(name).execute!(fresh.data));
      expect(
        (await upcoming.occurrences(scheduleId: id)).last.amountMinor,
        7500,
      );
    });
  }

  test('P02 budget and schedule keep canonical currencies', () async {
    await write('set_budget_limit', {
      'category_id': 1,
      ...cny,
      'currency': ' RMB ',
    });
    final status =
        await tool('get_budget_status').run!({'category_id': 1}) as ToolOk;
    expect((status.data['budgets'] as List).single['limit']['currency'], 'CNY');
    final added = await write('add_upcoming_item', {
      'kind': 'expense',
      'account_id': 1,
      'category_id': 1,
      'due_day': '2027-02-05',
      ...cny,
      'currency': 'yuan',
    });
    expect(
      (await upcoming.schedule(added.data['schedule_id'] as int))!.currency,
      'CNY',
    );
  });
  test(
    'budget tools return exact status and revalidate a changed limit',
    () async {
      const target = 'set_budget_limit';
      final pending = await preview(target, {'category_id': 1, ...cny});
      await write(target, {'category_id': 1, ...cny, 'amount': '100'});
      expect(
        await tool(target).execute!(pending.data),
        isA<ToolError>().having((e) => e.code, 'code', 'changed'),
      );
      final status =
          await tool('get_budget_status').run!({'category_id': 1}) as ToolOk;
      expect(status.data['warning_levels'], [50, 80, 100]);
      expect(
        (status.data['budgets'] as List).single['limit'],
        containsPair('minor', 10000),
      );
      await write('remove_budget_limit', {'category_id': 1});
      expect(await scope.read(budgetLimitServiceProvider).status(now), isEmpty);
    },
  );

  test(
    'overall writes require explicit scope and revalidate the old limit',
    () async {
      const name = 'set_budget_limit';
      expect(await tool(name).validate!(cny), isA<ToolError>());
      final pending = await preview(name, {'scope': 'overall', ...cny});
      expect(pending.data, containsPair('scope', 'overall'));
      expect(pending.data, containsPair('month', '2026-12'));
      expect(pending.data['limit'], containsPair('currency', 'CNY'));
      await write(name, {'scope': 'overall', ...cny, 'amount': '100'});
      expect(
        await tool(name).execute!(pending.data),
        isA<ToolError>().having((e) => e.code, 'code', 'changed'),
      );
      final refreshed = await preview(name, {'scope': 'overall', ...cny});
      expect(refreshed.data['old_limit'], containsPair('minor', 10000));
      await write('remove_budget_limit', {'scope': 'overall'});
      now = DateTime(2027, 1, 1);
      final state = ok(await tool('get_budget_status').run!({})).data;
      expect(state['overall'], containsPair('limit', null));
      final lastMonth = ok(
        await tool('get_budget_status').run!({'month': '2026-12'}),
      ).data;
      expect(lastMonth['overall'], containsPair('limit', null));
    },
  );

  test(
    'one warning names both scopes when their highest crossing ties',
    () async {
      await write('set_budget_limit', {
        'scope': 'overall',
        ...cny,
        'amount': '100',
      });
      await write('set_budget_limit', {
        'category_id': 1,
        ...cny,
        'amount': '100',
      });
      final saved = await write('add_expense', {
        ...cny,
        'amount': '80',
        'account_id': 1,
        'category_id': 1,
      });
      final warning = saved.data['budget_warning'] as Map;
      expect(warning['threshold'], 80);
      expect(warning['message'], contains('Food'));
      expect(warning['message'], contains('Overall'));
    },
  );

  test(
    'an incomplete category still allows a complete overall warning',
    () async {
      await write('set_budget_limit', {
        'scope': 'overall',
        ...cny,
        'amount': '100',
      });
      await write('set_budget_limit', {
        'category_id': 1,
        'currency': 'PKR',
        'amount': '10000',
      });
      final saved = await write('add_expense', {
        ...cny,
        'amount': '80',
        'account_id': 1,
        'category_id': 1,
      });
      final warning = saved.data['budget_warning'] as Map;
      expect(warning['threshold'], 80);
      expect(warning['message'], 'Overall budget reached 80%.');
      final read = ok(await tool('get_budget_status').run!({})).data;
      expect(
        (read['budgets'] as List).single,
        containsPair('excluded_count', 1),
      );
      expect(read['overall'], containsPair('percentage', '80'));
    },
  );

  test(
    'a save crossing different levels reports only the highest scope',
    () async {
      await write('set_budget_limit', {
        'scope': 'overall',
        ...cny,
        'amount': '100',
      });
      await write('set_budget_limit', {
        'category_id': 1,
        ...cny,
        'amount': '180',
      });
      final saved = await write('add_expense', {
        ...cny,
        'amount': '100',
        'account_id': 1,
        'category_id': 1,
      });
      final warning = saved.data['budget_warning'] as Map;
      expect(warning['threshold'], 100);
      expect(warning['message'], 'Overall budget reached 100%.');
    },
  );

  test(
    'Upcoming tools add, update, read and cancel a distant one-time obligation',
    () async {
      final added = await write('add_upcoming_item', {
        'kind': 'expense',
        'account_id': 1,
        'category_id': 1,
        'due_day': '2027-02-05',
        ...cny,
      });
      final id = added.data['schedule_id'] as int;
      await write('update_upcoming_item', {'schedule_id': id, 'amount': '60'});
      final list = await tool('get_upcoming').run!({}) as ToolOk;
      expect(list.data['pending'], isEmpty);
      expect(
        (list.data['schedules'] as List).single,
        containsPair('next_due_day', '2027-02-05'),
      );
      await write('delete_upcoming_item', {'schedule_id': id});
      await upcoming.materializeThrough(DateTime(2027, 3, 1));
      final row = (await upcoming.occurrences(scheduleId: id)).single;
      expect(row.status, 'cancelled');
      expect(row.amountMinor, 6000);
      expect(await db.select(db.transactions).get(), isEmpty);
    },
  );

  test('repeated payments and Skip use the recorded outcome', () async {
    Future<int> occurrence() async {
      final id = await upcoming.createSchedule(
        TransactionDraft(
          kind: 'expense',
          accountId: 1,
          categoryId: 1,
          amount: const Money(5000, 'CNY'),
          at: now,
        ),
      );
      await upcoming.materializeThrough(now);
      return (await upcoming.occurrences(scheduleId: id)).single.id;
    }

    final paid = await occurrence();
    final proposal = await preview('mark_upcoming_paid', {
      'occurrence_id': paid,
    });
    await tool('mark_upcoming_paid').execute!(proposal.data);
    final replay =
        await tool('mark_upcoming_paid').execute!(proposal.data) as ToolOk;
    expect(replay.data['status'], 'posted');
    final skipped = await occurrence();
    final stale = await preview('mark_upcoming_paid', {
      'occurrence_id': skipped,
    });
    await write('skip_upcoming', {'occurrence_id': skipped});
    expect(
      (await tool('mark_upcoming_paid').execute!(
        stale.data,
      ) as ToolOk).data['status'],
      'skipped',
    );
    expect(await db.select(db.transactions).get(), hasLength(1));
  });

  test('cancelled recurring dates survive edits and Stop preserves posted, skipped, and due dates', () async {
    final draft = TransactionDraft(
      kind: 'expense',
      accountId: 1,
      categoryId: 1,
      amount: const Money(5000, 'CNY'),
      at: DateTime(2026, 11, 24),
    );
    final id = await upcoming.createSchedule(
      draft,
      repeat: UpcomingRepeat.weekly,
    );
    await upcoming.materializeThrough(DateTime(2026, 12, 29));
    var dates = await upcoming.occurrences(scheduleId: id);
    final posted = await upcoming.settle(
      dates[0].id,
      expectedRevision: dates[0].revision,
    );
    await upcoming.skip(dates[1].id, expectedRevision: dates[1].revision);
    final cancelledId = dates[3].id;
    await write('delete_upcoming_item', {'occurrence_id': cancelledId});
    await write('update_upcoming_item', {'schedule_id': id, 'amount': '75'});
    expect((await upcoming.occurrence(cancelledId))!.status, 'cancelled');
    final stop = await write('delete_upcoming_item', {'schedule_id': id});
    expect(stop.data['cancelled_count'], 2);
    await upcoming.materializeThrough(DateTime(2027, 3, 1));
    dates = await upcoming.occurrences(scheduleId: id);
    expect(dates.map((row) => row.status), [
      'posted',
      'skipped',
      'pending',
      'cancelled',
      'cancelled',
      'cancelled',
    ]);
    expect(dates.first.transactionId, posted.transactionId);
    expect(await db.select(db.transactions).get(), hasLength(1));
  });

  for (final kind in ['expense', 'income']) {
    test(
      'an approved $kind settlement cannot post after cancellation',
      () async {
        final schedule = await upcoming.createSchedule(
          TransactionDraft(
            kind: kind,
            accountId: 1,
            categoryId: kind == 'expense' ? 1 : 13,
            amount: const Money(5000, 'CNY'),
            at: now,
          ),
        );
        await upcoming.materializeThrough(now);
        final row = (await upcoming.occurrences(scheduleId: schedule)).single;
        final args = {'occurrence_id': row.id};
        final prepared = await preview('mark_upcoming_paid', args);
        await write('delete_upcoming_item', args);
        final stale =
            await tool('mark_upcoming_paid').execute!(prepared.data) as ToolOk;
        expect(stale.data['status'], 'cancelled');
        expect(stale.data['already_resolved'], true);
        expect(await db.select(db.transactions).get(), isEmpty);
      },
    );
  }

  test(
    'expected income posts once as income and creates no budget warning',
    () async {
      final schedule = await upcoming.createSchedule(
        TransactionDraft(
          kind: 'income',
          accountId: 1,
          categoryId: 13,
          amount: const Money(4000, 'CNY'),
          at: now,
        ),
      );
      await upcoming.materializeThrough(now);
      final item = (await upcoming.occurrences(scheduleId: schedule)).single;
      final args = {
        'occurrence_id': item.id,
        'amount': '45',
        'at': '2026-12-08',
      };
      final result = await write('mark_upcoming_paid', args);
      expect(result.data['kind'], 'income');
      expect(result.data['posted_amount'], containsPair('minor', 4500));
      expect(result.data['budget_warning'], isNull);
      final again = await preview('mark_upcoming_paid', args);
      expect(again.data['already_resolved'], true);
      expect(await db.select(db.transactions).get(), hasLength(1));
    },
  );

  test('settlement warns using its actual amount and month, and a replay is silent', () async {
    now = DateTime(2026, 11, 20);
    await scope
        .read(budgetLimitServiceProvider)
        .setLimit(1, now, const Money(10000, 'CNY'));
    await scope
        .read(budgetLimitServiceProvider)
        .setOverallLimit(now, const Money(10000, 'CNY'));
    now = DateTime(2026, 12, 8);
    final id = await upcoming.createSchedule(
      TransactionDraft(
        kind: 'expense',
        accountId: 1,
        categoryId: 1,
        amount: const Money(5000, 'CNY'),
        at: now,
      ),
    );
    await upcoming.materializeThrough(now);
    final item = (await upcoming.occurrences(scheduleId: id)).single;
    final args = {'occurrence_id': item.id, 'amount': '81', 'at': '2026-11-30'};
    final proposal = await preview('mark_upcoming_paid', args);
    final saved = ok(await tool('mark_upcoming_paid').execute!(proposal.data));
    expect(saved.data['budget_warning'], containsPair('threshold', 80));
    expect(
      (saved.data['budget_warning'] as Map)['message'],
      'Overall and Food budgets reached 80% for November 2026.',
    );
    expect(saved.data['posted_at'], startsWith('2026-11-30'));
    final replay = ok(await tool('mark_upcoming_paid').execute!(proposal.data));
    expect(replay.data['budget_warning'], isNull);
    expect(await db.select(db.transactions).get(), hasLength(1));
  });

  test(
    'backdated edits can recross using the affected month and name it',
    () async {
      now = DateTime(2026, 11, 20);
      await scope
          .read(budgetLimitServiceProvider)
          .setLimit(1, now, const Money(10000, 'CNY'));
      now = DateTime(2026, 12, 8);
      now = DateTime(2026, 11, 20);
      await scope
          .read(budgetLimitServiceProvider)
          .setOverallLimit(now, const Money(10000, 'CNY'));
      now = DateTime(2026, 12, 8);
      final entry = await write('add_expense', {
        'account_id': 1,
        'category_id': 1,
        'currency': 'CNY',
        'amount': '81',
        'at': '2026-11-30',
      });
      expect(entry.data['budget_warning'], containsPair('threshold', 80));
      expect(
        (entry.data['budget_warning'] as Map)['message'],
        'Overall and Food budgets reached 80% for November 2026.',
      );
      final id = entry.data['transaction_id'];
      final moved = await write('edit_entry', {
        'entry_id': id,
        'category_id': 2,
      });
      expect(moved.data['budget_warning'], isNull);
      final restored = await write('edit_entry', {
        'entry_id': id,
        'category_id': 1,
      });
      expect(restored.data['budget_warning'], containsPair('threshold', 80));
    },
  );

  test(
    'missing same-day FX saves the expense without a guessed warning',
    () async {
      await scope
          .read(budgetLimitServiceProvider)
          .setLimit(1, now, const Money(10000, 'CNY'));
      final result = await write('add_expense', {
        'account_id': 5,
        'category_id': 1,
        'currency': 'PKR',
        'amount': '5000',
        'at': '2026-12-08',
      });
      expect(result.data['budget_warning'], isNull);
      final status =
          await tool('get_budget_status').run!({'category_id': 1}) as ToolOk;
      final row = (status.data['budgets'] as List).single as Map;
      expect(row['percentage'], isNull);
      expect(row['excluded_count'], 1);
      expect(await db.select(db.transactions).get(), hasLength(1));
    },
  );

  test('entry tool returns only the highest crossing and no warning on another save above it', () async {
    await scope
        .read(budgetLimitServiceProvider)
        .setLimit(1, now, const Money(10000, 'CNY'));
    final args = {
      'account_id': 1,
      'category_id': 1,
      'currency': 'CNY',
      'at': '2026-12-08',
    };
    final crossed = await write('add_expense', {...args, 'amount': '100'});
    expect(crossed.data['budget_warning'], containsPair('threshold', 100));
    final next = await write('add_expense', {...args, 'amount': '2'});
    expect(next.data['budget_warning'], isNull);
  });
}
