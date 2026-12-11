import 'dart:io';

import 'package:budget_app/data/db/app_database.dart';
import 'package:drift/drift.dart' show OrderingTerm;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'schema/schema.dart';

void main() {
  test('v6 marks seeded Other categories by key and keeps the rest', () async {
    final directory = await Directory.systemTemp.createTemp('hazir-cat-v5-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}${Platform.pathSeparator}cat.db');
    final old = GeneratedHelper().databaseForVersion(NativeDatabase(file), 5);
    try {
      await old.customStatement(
        "INSERT INTO categories (id, name, kind, icon_key, archived) VALUES "
        "(1, 'Food', 'expense', 'forkKnife', 0), "
        "(2, 'Other', 'expense', 'tag', 0), "
        "(3, 'Other', 'income', 'tag', 1), "
        "(4, 'Gym', 'expense', 'tag', 0)",
      );
    } finally {
      await old.close();
    }
    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      10,
    );
    final rows = await (db.select(
      db.categories,
    )..orderBy([(row) => OrderingTerm(expression: row.id)])).get();
    expect(
      rows.map(
        (row) => (row.id, row.name, row.kind, row.archived, row.seedKey),
      ),
      [
        (1, 'Food', 'expense', false, null),
        (2, 'Other', 'expense', false, 'other'),
        (3, 'Other', 'income', true, 'other'),
        (4, 'Gym', 'expense', false, null),
      ],
    );
  });

  test('v5 adds only nullable deleted_at to populated v4 chat', () async {
    final directory = await Directory.systemTemp.createTemp('hazir-chat-v4-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}${Platform.pathSeparator}chat.db');
    final old = GeneratedHelper().databaseForVersion(NativeDatabase(file), 4);
    late List<Map<String, Object?>> messages, actions, tables;
    try {
      await old.customStatement(
        "INSERT INTO chat_messages VALUES (9, 'user', 'Question', NULL, NULL, 1795881600)",
      );
      await old.customStatement(
        "INSERT INTO chat_messages VALUES (10, 'assistant', 'Reply', 9, 1, 1795881601)",
      );
      await old.customStatement(
        "INSERT INTO chat_actions VALUES (11, 9, 'answer', 'get_affordability', NULL, 'shown', NULL, '{}', 1795881602)",
      );
      messages =
          (await old
                  .customSelect('SELECT * FROM chat_messages ORDER BY id')
                  .get())
              .map((row) => row.data)
              .toList();
      actions = (await old.customSelect('SELECT * FROM chat_actions').get())
          .map((row) => row.data)
          .toList();
      tables =
          (await old
                  .customSelect(
                    "SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT IN ('chat_messages', 'categories') ORDER BY name",
                  )
                  .get())
              .map((row) => row.data)
              .toList();
    } finally {
      await old.close();
    }
    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      10,
    );
    final migrated = await db
        .customSelect('SELECT * FROM chat_messages ORDER BY id')
        .get();
    expect(migrated.map((row) => row.readNullable<DateTime>('deleted_at')), [
      null,
      null,
    ]);
    expect(
      migrated.map((row) => {...row.data}..remove('deleted_at')),
      messages,
    );
    expect(
      (await db.customSelect('SELECT * FROM chat_actions').get()).map(
        (row) => row.data,
      ),
      actions,
    );
    expect(
      (await db
              .customSelect(
                "SELECT name, sql FROM sqlite_master WHERE type = 'table' "
                "AND name NOT IN ('chat_messages', 'categories', 'budget_limits', "
                "'overall_budget_limits', 'upcoming_schedules', 'upcoming_occurrences') ORDER BY name",
              )
              .get())
          .map((row) => row.data),
      tables,
    );
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });
  test('preserves populated v3 chat and accepts answer actions', () async {
    final directory = await Directory.systemTemp.createTemp('hazir-chat-v3-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}${Platform.pathSeparator}chat.db');
    final old = GeneratedHelper().databaseForVersion(NativeDatabase(file), 3);
    const tables = ['chat_messages', 'chat_actions'];
    final before = <String, List<Map<String, Object?>>>{};
    try {
      await old.customStatement(
        "INSERT INTO chat_messages (id, role, text, created_at) VALUES (11, 'user', 'Question', 1795881600)",
      );
      await old.customStatement(
        "INSERT INTO chat_messages (id, role, text, turn_id, no_changes_notice, created_at) VALUES (12, 'assistant', 'Reply', 11, 1, 1795881601)",
      );
      var id = 20;
      for (final (kind, status) in [
        ('saved', 'saved'),
        ('saved', 'undone'),
        ('proposed', 'pending'),
        ('proposed', 'confirmed'),
        ('proposed', 'cancelled'),
        ('error', 'failed'),
      ]) {
        await old.customStatement(
          'INSERT INTO chat_actions VALUES (?, 11, ?, ?, ?, ?, ?, ?, ?)',
          [
            ++id,
            kind,
            'tool$id',
            '{}',
            status,
            id + 100,
            '{}',
            1795881600 + id,
          ],
        );
      }
      for (final table in tables) {
        before[table] =
            (await old.customSelect('SELECT * FROM $table ORDER BY id').get())
                .map((row) => row.data)
                .toList();
      }
    } finally {
      await old.close();
    }
    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      10,
    );
    for (final table in tables) {
      final rows = await db
          .customSelect('SELECT * FROM $table ORDER BY id')
          .get();
      expect(
        rows.map((row) => {...row.data}..remove('deleted_at')),
        before[table],
      );
    }
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    final id = await db
        .into(db.chatActions)
        .insert(
          ChatActionsCompanion.insert(
            turnId: 11,
            kind: 'answer',
            status: 'shown',
            createdAt: DateTime(2026, 11, 28),
          ),
        );
    expect(id, greaterThan(26));
  });

  test('upgrades populated v2 chat and leaves the new notice unset', () async {
    final directory = await Directory.systemTemp.createTemp('hazir-chat-v2-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}${Platform.pathSeparator}chat.db');
    final old = GeneratedHelper().databaseForVersion(NativeDatabase(file), 2);
    try {
      await old.customStatement(
        "INSERT INTO chat_messages (id, role, text, created_at) VALUES (11, 'user', 'Original question', 1795881600)",
      );
      await old.customStatement(
        "INSERT INTO chat_messages (id, role, text, turn_id, created_at) VALUES (12, 'assistant', 'Original reply', 11, 1795881601)",
      );
      await old.customStatement(
        "INSERT INTO chat_actions (id, turn_id, kind, status, created_at) VALUES (21, 11, 'proposed', 'pending', 1795881602)",
      );
    } finally {
      await old.close();
    }
    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), 10);
    final messages = await db.select(db.chatMessages).get();
    expect(messages.map((row) => (row.id, row.text, row.turnId)), [
      (11, 'Original question', null),
      (12, 'Original reply', 11),
    ]);
    final added = await db
        .customSelect('SELECT no_changes_notice FROM chat_messages')
        .get();
    expect(added.map((row) => row.readNullable<bool>('no_changes_notice')), [
      null,
      null,
    ]);
    final action = await db.select(db.chatActions).getSingle();
    expect((action.id, action.turnId, action.status), (21, 11, 'pending'));
  });

  test(
    'upgrades a populated v1 database file without changing its ledger rows',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'hazir-chat-migration-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}${Platform.pathSeparator}chat.db');
      final old = GeneratedHelper().databaseForVersion(NativeDatabase(file), 1);
      try {
        await old.customStatement(
          "INSERT INTO accounts (id, name, currency, opening_minor, sort_order) VALUES (17, 'Wallet', 'PKR', 50000, 2)",
        );
        await old.customStatement(
          "INSERT INTO categories (id, name, kind, icon_key) VALUES (23, 'Groceries', 'expense', 'shoppingCart')",
        );
        await old.customStatement(
          "INSERT INTO transactions (id, kind, account_id, amount_minor, currency, category_id, note, occurred_at, created_at, fx_day) VALUES (31, 'expense', 17, 1234, 'PKR', 23, 'original note', 1795881600, 1795881601, '2026-11-28')",
        );
        final version = await old
            .customSelect('PRAGMA user_version')
            .getSingle();
        expect(version.read<int>('user_version'), 1);
      } finally {
        await old.close();
      }

      final upgraded = AppDatabase(NativeDatabase(file));
      addTearDown(upgraded.close);
      final version = await upgraded
          .customSelect('PRAGMA user_version')
          .getSingle();
      expect(version.read<int>('user_version'), 10);
      final account = await upgraded.select(upgraded.accounts).getSingle();
      expect(account.toJson(), containsPair('name', 'Wallet'));
      expect(
        (account.id, account.currency, account.openingMinor, account.sortOrder),
        (17, 'PKR', 50000, 2),
      );
      final category = await upgraded.select(upgraded.categories).getSingle();
      expect(
        (category.id, category.name, category.kind, category.iconKey),
        (23, 'Groceries', 'expense', 'shoppingCart'),
      );
      final transaction = await upgraded
          .select(upgraded.transactions)
          .getSingle();
      expect(
        (
          transaction.id,
          transaction.accountId,
          transaction.categoryId,
          transaction.amountMinor,
          transaction.currency,
          transaction.note,
          transaction.fxDay,
        ),
        (31, 17, 23, 1234, 'PKR', 'original note', '2026-11-28'),
      );
      expect(transaction.occurredAt.millisecondsSinceEpoch, 1795881600000);
      expect(transaction.createdAt.millisecondsSinceEpoch, 1795881601000);
      expect(await upgraded.select(upgraded.chatMessages).get(), isEmpty);
      expect(await upgraded.select(upgraded.chatActions).get(), isEmpty);
      expect(
        await upgraded.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    },
  );
}
