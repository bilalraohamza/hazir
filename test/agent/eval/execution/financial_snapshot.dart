import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals;

import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/budgets/budget_limit_service.dart';

class ExpectedEntry {
  const ExpectedEntry(
    this.id,
    this.account,
    this.category,
    this.minor,
    this.currency,
    this.note, {
    this.kind = 'expense',
    this.date,
    this.destination,
  });
  final int id, account, minor;
  final int? category, destination;
  final DateTime? date;
  final String currency, kind;
  final String? note;
  bool matches(Transaction t) =>
      t.id == id &&
      t.kind == kind &&
      t.accountId == account &&
      t.categoryId == category &&
      t.amountMinor == minor &&
      t.currency == currency &&
      t.note == note;
}

class FinancialSnapshot {
  FinancialSnapshot._(
    this.entries,
    this.balances,
    this.spent,
    this.income,
    this.categories,
    this.limits,
    this._rows,
    this.now,
    this._accounts,
    this._categoryNames,
    this._versions,
    this.actions,
    this._main,
    this._excluded,
  );
  final List<Transaction> entries;
  final DateTime now;
  final Map<int, Account> _accounts;
  final Map<int, String> _categoryNames;
  final Map<(int, String), BudgetLimit> _versions;
  final Map<int, ChatAction> actions;
  final String _main;
  final int _excluded;
  final Map<String, int> balances, categories, limits;
  final int spent, income;
  // Private stable row images detect additional effects without exporting notes.
  final Map<String, String> _rows;
  static Future<FinancialSnapshot> capture(
    AppDatabase db,
    LedgerService ledger,
    BudgetLimitService budgets,
    DateTime now,
  ) => db.transaction(() async {
    final from = DateTime(now.year, now.month),
        to = DateTime(now.year, now.month + 1);
    final spending = await ledger.spending(from, to);
    final rows = <String, String>{};
    for (final table in db.allTables) {
      final name = table.actualTableName;
      if (name.startsWith('chat_')) continue;
      final data = await db
          .customSelect('SELECT * FROM "$name" ORDER BY rowid')
          .get();
      rows[name] = jsonEncode(data.map((r) => r.data).toList());
    }
    return FinancialSnapshot._(
      await db.select(db.transactions).get(),
      {
        for (final b in await ledger.balances())
          b.account.name: b.balance.minor,
      },
      spending.total.minor,
      (await ledger.income(from, to)).total.minor,
      {for (final c in spending.categories) c.categoryName: c.total.minor},
      {
        for (final b in await budgets.status(now))
          b.category.name: b.limit.minor,
      },
      rows,
      now,
      {for (final a in await db.select(db.accounts).get()) a.id: a},
      {for (final c in await db.select(db.categories).get()) c.id: c.name},
      {
        for (final b in await db.select(db.budgetLimits).get())
          (b.categoryId, b.month): b,
      },
      {for (final a in await db.select(db.chatActions).get()) a.id: a},
      spending.total.currency,
      spending.unconvertedCount,
    );
  });
  // The only legitimate change to an existing action is the specific
  // proposal being confirmed. Keep private payloads out of the report.
  bool preservedActions(FinancialSnapshot before, {int? confirming}) => before
      .actions
      .entries
      .every((e) => e.key == confirming || actions[e.key] == e.value);

  List<String> entryErrors(FinancialSnapshot before, ExpectedEntry expected) {
    final rows = {for (final row in entries) row.id: row};
    final added = rows[expected.id];
    final source = before._accounts[expected.account]!;
    final balancesWanted = {...before.balances};
    balancesWanted[source.name] = balancesWanted[source.name]! - expected.minor;
    final categoriesWanted = {...before.categories};
    final transfer = expected.kind == 'transfer';
    if (transfer) {
      final target = before._accounts[expected.destination]!;
      balancesWanted[target.name] =
          balancesWanted[target.name]! + expected.minor;
    } else {
      final category = before._categoryNames[expected.category]!;
      categoriesWanted[category] =
          (categoriesWanted[category] ?? 0) + expected.minor;
    }
    return [
      if (entries.length != before.entries.length + 1) 'count',
      if (before.entries.any(
        (row) => row.id == expected.id || rows[row.id] != row,
      ))
        'existing transaction',
      if (added == null ||
          !expected.matches(added) ||
          added.occurredAt != (expected.date ?? before.now) ||
          added.toAccountId != expected.destination ||
          added.toAmountMinor != (transfer ? expected.minor : null) ||
          added.toCurrency != (transfer ? expected.currency : null))
        'posted entry',
      if (!mapEquals(balancesWanted, balances)) 'balance',
      if (spent != before.spent + (transfer ? 0 : expected.minor) ||
          !mapEquals(categoriesWanted, categories) ||
          _excluded != before._excluded)
        'spending',
      if (income != before.income) 'income',
      if (!mapEquals(before.limits, limits)) 'limits',
      for (final t in changes(before))
        if (t != 'transactions') t,
    ];
  }

  // Current scenarios supply no independent FX or historical spending
  // expectation. Do not infer one from the production reporting service.
  bool supports(ExpectedEntry e) {
    final date = e.date ?? now;
    return _accounts[e.account]?.currency == e.currency &&
        (e.kind == 'transfer'
            ? _accounts[e.destination]?.currency == e.currency &&
                  e.account != e.destination
            : e.kind == 'expense' &&
                  _categoryNames.containsKey(e.category) &&
                  date.year == now.year &&
                  date.month == now.month &&
                  _main == e.currency);
  }

  List<String> budgetErrors(
    FinancialSnapshot before,
    int category,
    int minor,
    String currency,
  ) {
    final month = DateTime(
      before.now.year,
      before.now.month,
    ).toIso8601String().substring(0, 10);
    final expected = {
      ...before._versions,
      (category, month): BudgetLimit(
        categoryId: category,
        month: month,
        amountMinor: minor,
        currency: currency,
      ),
    };
    return [
      if (!mapEquals(expected, _versions)) 'budget versions',
      if (!mapEquals({
        ...before.limits,
        before._categoryNames[category]!: minor,
      }, limits))
        'effective limits',
      if (!mapEquals(before.balances, balances) ||
          spent != before.spent ||
          income != before.income ||
          !mapEquals(categories, before.categories) ||
          _excluded != before._excluded)
        'ledger totals',
      for (final t in changes(before))
        if (t != 'budget_limits') t,
    ];
  }

  List<String> changes(FinancialSnapshot before) => [
    for (final name in _rows.keys)
      if (_rows[name] != before._rows[name]) name,
  ];
  List<String> differences(
    List<ExpectedEntry> expected,
    Map<String, int> amounts,
  ) => [
    if (entries.length != expected.length) 'count',
    if (expected.any((e) => !entries.any(e.matches))) 'entry',
    if (amounts.entries.any((e) => balances[e.key] != e.value)) 'balance',
  ];
  Map<String, Object?> get summary => {
    'count': entries.length,
    'balances_minor': balances,
    'spent_minor': spent,
    'income_minor': income,
    'limits_minor': limits,
  };
}
