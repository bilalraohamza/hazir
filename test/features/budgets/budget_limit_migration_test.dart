import 'dart:io';

import 'package:budget_app/data/db/app_database.dart';
import 'package:drift/drift.dart' show GeneratedDatabase;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../agent/chat/schema/schema.dart';

const _originalTables = [
  'accounts',
  'categories',
  'transactions',
  'settings',
  'fx_snapshots',
  'chat_messages',
  'chat_actions',
];

Future<Map<String, List<Map<String, Object?>>>> _snapshot(
  GeneratedDatabase db,
) async => {
  for (final table in _originalTables)
    table: (await db.customSelect('SELECT * FROM $table').get())
        .map((row) => row.data)
        .toList(),
};

void main() {
  test(
    'populated v6 upgrades to v7 with empty limits and existing rows intact',
    () async {
      final temp = await Directory.systemTemp.createTemp('hazir-budgets-v6-');
      addTearDown(() => temp.delete(recursive: true));
      final file = File.fromUri(temp.uri.resolve('budget.db'));
      final old = GeneratedHelper().databaseForVersion(NativeDatabase(file), 6);
      late Map<String, List<Map<String, Object?>>> before;
      try {
        for (final statement in [
          "INSERT INTO accounts (id, name, currency, opening_minor, sort_order) VALUES (2, 'Wallet', 'PKR', 100, 0)",
          "INSERT INTO categories (id, name, kind, icon_key, seed_key) VALUES (4, 'Other', 'expense', 'tag', 'other')",
          "INSERT INTO transactions (id, kind, account_id, currency, amount_minor, category_id, occurred_at, created_at, fx_day) VALUES (8, 'expense', 2, 'PKR', 400, 4, 1795881600, 1795881602, '2026-11-28')",
          "INSERT INTO settings (key, value) VALUES ('mainCurrency', 'PKR')",
          "INSERT INTO fx_snapshots (day, currency, per_usd, fetched_at) VALUES ('2026-11-28', 'PKR', '300', 1795881600)",
          "INSERT INTO chat_messages (id, role, text, created_at) VALUES (9, 'user', 'Paid for food', 1795881600)",
          "INSERT INTO chat_actions (id, turn_id, kind, status, transaction_id, created_at) VALUES (10, 9, 'saved', 'saved', 8, 1795881602)",
        ]) {
          await old.customStatement(statement);
        }
        before = await _snapshot(old);
      } finally {
        await old.close();
      }

      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);
      expect(
        (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        7,
      );
      expect(await _snapshot(db), before);
      expect(
        await db.customSelect('SELECT * FROM budget_limits').get(),
        isEmpty,
      );
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
  );
}
