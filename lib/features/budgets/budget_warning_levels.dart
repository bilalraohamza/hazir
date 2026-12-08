import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:drift/drift.dart';

import '../../data/db/app_database.dart';

const _settingsKey = 'budgetWarningThresholds';

class BudgetWarningLevels {
  const BudgetWarningLevels._(this.first, this.second, this.third);

  factory BudgetWarningLevels(int first, int second, int third) {
    if (first < 1 || first >= second || second >= third || third > 100) {
      throw const FormatException(validationMessage);
    }
    return BudgetWarningLevels._(first, second, third);
  }

  factory BudgetWarningLevels.parse(List<String> fields) {
    final numbers = fields
        .map((value) => int.tryParse(value.trim(), radix: 10))
        .toList();
    if (numbers case [final int first, final int second, final int third]) {
      return BudgetWarningLevels(first, second, third);
    }
    throw const FormatException(validationMessage);
  }

  static const defaults = BudgetWarningLevels._(50, 80, 100);
  static const validationMessage =
      'Enter three increasing whole percentages from 1 to 100.';

  final int first;
  final int second;
  final int third;

  List<int> get values => [first, second, third];

  int? highestReached(Decimal? percentage) {
    if (percentage == null) return null;
    return values.reversed
        .where((level) => percentage >= Decimal.fromInt(level))
        .firstOrNull;
  }
}

SimpleSelectStatement<$SettingsTable, Setting> _setting(AppDatabase db) =>
    db.select(db.settings)..where((row) => row.key.equals(_settingsKey));

BudgetWarningLevels _readLevels(Setting? row) {
  if (row == null) return BudgetWarningLevels.defaults;
  try {
    if (jsonDecode(row.value) case [
      final int first,
      final int second,
      final int third,
    ]) {
      return BudgetWarningLevels(first, second, third);
    }
  } on FormatException {
    // A missing or invalid stored setting uses the defaults.
  }
  return BudgetWarningLevels.defaults;
}

Future<BudgetWarningLevels> readBudgetWarningLevels(AppDatabase db) async =>
    _readLevels(await _setting(db).getSingleOrNull());

Stream<BudgetWarningLevels> watchBudgetWarningLevels(AppDatabase db) =>
    _setting(db).watchSingleOrNull().map(_readLevels);

Future<void> saveBudgetWarningLevels(
  AppDatabase db,
  BudgetWarningLevels levels,
) async {
  await db
      .into(db.settings)
      .insertOnConflictUpdate(
        SettingsCompanion.insert(
          key: _settingsKey,
          value: jsonEncode(levels.values),
        ),
      );
}
