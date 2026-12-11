import 'dart:io';

import 'package:budget_app/data/db/app_database.dart';
import 'package:drift/drift.dart' show GeneratedDatabase;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../agent/chat/schema/schema.dart';

const _tables = [
  'accounts',
  'categories',
  'transactions',
  'settings',
  'fx_snapshots',
  'chat_messages',
  'chat_actions',
  'budget_limits',
];

Future<Map<String, List<Map<String, Object?>>>> _snapshot(
  GeneratedDatabase db, {
  int version = 7,
}) async => {
  for (final table in [
    ..._tables.where((name) => version >= 7 || name != 'budget_limits'),
    if (version >= 8) ...['upcoming_schedules', 'upcoming_occurrences'],
  ])
    table: (await db.customSelect('SELECT * FROM $table').get())
        .map((row) => row.data)
        .toList(),
};

void main() {
  for (final start in [6, 7, 8, 9]) {
    test('populated v$start upgrades to v10 without changing existing data', () async {
      final directory = await Directory.systemTemp.createTemp(
        'hazir-upcoming-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File.fromUri(directory.uri.resolve('budget.db'));
      final old = GeneratedHelper().databaseForVersion(
        NativeDatabase(file),
        start,
      );
      late Map<String, List<Map<String, Object?>>> before;
      try {
        for (final statement in [
          "INSERT INTO accounts (id, name, currency, opening_minor, sort_order) VALUES (2, 'Wallet', 'PKR', 100, 0)",
          "INSERT INTO categories (id, name, kind, icon_key, seed_key) VALUES (4, 'Other', 'expense', 'tag', 'other')",
          "INSERT INTO transactions (id, kind, account_id, currency, amount_minor, category_id, occurred_at, created_at, fx_day) VALUES (8, 'expense', 2, 'PKR', 400, 4, 1795881600, 1795881602, '2026-11-28')",
          "INSERT INTO settings (key, value) VALUES ('mainCurrency', 'PKR'), ('budgetWarningThresholds', '[40,70,90]')",
          "INSERT INTO fx_snapshots (day, currency, per_usd, fetched_at) VALUES ('2026-11-28', 'PKR', '300', 1795881600)",
          "INSERT INTO chat_messages (id, role, text, created_at) VALUES (9, 'user', 'Paid for food', 1795881600)",
          "INSERT INTO chat_actions (id, turn_id, kind, status, transaction_id, created_at) VALUES (10, 9, 'saved', 'saved', 8, 1795881602)",
          if (start >= 7) "INSERT INTO budget_limits (category_id, month, amount_minor, currency) VALUES (4, '2026-11-01', 1500, 'PKR'), (4, '2026-12-01', NULL, NULL)",
        ]) {
          await old.customStatement(statement);
        }
        if (start >= 8) {
          await old.customStatement(
            "INSERT INTO upcoming_schedules (id, kind, account_id, category_id, amount_minor, currency, anchor_day, repeat, next_due_day) VALUES (11, 'expense', 2, 4, 400, 'PKR', '2026-11-28', 'weekly', '2026-12-19')",
          );
          await old.customStatement(
            "INSERT INTO upcoming_occurrences (id, schedule_id, due_day, kind, account_id, category_id, amount_minor, currency, status, transaction_id, posted_amount_minor, posted_at) VALUES (12, 11, '2026-11-28', 'expense', 2, 4, 400, 'PKR', 'posted', 8, 400, 1795881600), (13, 11, '2026-12-05', 'expense', 2, 4, 400, 'PKR', 'skipped', NULL, NULL, NULL), (14, 11, '2026-12-12', 'expense', 2, 4, 400, 'PKR', 'pending', NULL, NULL, NULL)",
          );
        }
        before = await _snapshot(old, version: start);
      } finally {
        await old.close();
      }

      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(version.read<int>('user_version'), 10);
      expect(
        await db.customSelect('SELECT * FROM overall_budget_limits').get(),
        isEmpty,
      );
      expect(await _snapshot(db, version: start), before);
      if (start >= 8) {
        await db.customStatement(
          "UPDATE upcoming_occurrences SET status = 'cancelled' WHERE id = 14",
        );
        expect(
          (await db.select(db.upcomingOccurrences).get()).last.status,
          'cancelled',
        );
      } else {
        for (final table in ['upcoming_schedules', 'upcoming_occurrences']) {
          expect(await db.customSelect('SELECT * FROM $table').get(), isEmpty);
        }
      }
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    });
  }
}
