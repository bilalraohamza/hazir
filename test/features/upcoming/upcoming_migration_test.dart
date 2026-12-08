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
  GeneratedDatabase db,
) async => {
  for (final table in _tables)
    table: (await db.customSelect('SELECT * FROM $table').get())
        .map((row) => row.data)
        .toList(),
};

void main() {
  test('populated v7 upgrades to v8 without changing existing data', () async {
    final directory = await Directory.systemTemp.createTemp('hazir-upcoming-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File.fromUri(directory.uri.resolve('budget.db'));
    final old = GeneratedHelper().databaseForVersion(NativeDatabase(file), 7);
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
        "INSERT INTO budget_limits (category_id, month, amount_minor, currency) VALUES (4, '2026-11-01', 1500, 'PKR'), (4, '2026-12-01', NULL, NULL)",
      ]) {
        await old.customStatement(statement);
      }
      before = await _snapshot(old);
    } finally {
      await old.close();
    }

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), 8);
    expect(await _snapshot(db), before);
    for (final table in ['upcoming_schedules', 'upcoming_occurrences']) {
      expect(await db.customSelect('SELECT * FROM $table').get(), isEmpty);
    }
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });
}
