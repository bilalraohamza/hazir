import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/agent/tools/read_tools.dart';
import 'package:budget_app/features/agent/tools/tool_args.dart' show moneyJson;
import 'package:budget_app/features/agent/tools/tool_registry.dart';
import 'package:budget_app/features/agent/tools/tool_spec.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/fx/rates_api.dart';
import 'package:budget_app/features/ledger/ledger_errors.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:decimal/decimal.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _wechat = 1, _alipay = 2, _cash = 3, _wise = 4, _archived = 5;
const _food = 1, _transport = 2, _salary = 3, _refund = 4;

final _november = DateTime(2026, 11);
final _december = DateTime(2026, 12);
final _dayWithRates = DateTime(2026, 11, 10, 12);
final _dayWithoutPkr = DateTime(2026, 11, 11);

class _NoRates implements RatesApi {
  @override
  Future<Map<String, Decimal>> latestPerUsd() =>
      throw StateError('History tests use rates already in the database');
}

class _Fixture {
  final db = AppDatabase(NativeDatabase.memory());
  late final fx = FxService(db, _NoRates());
  late final ledger = LedgerService(db, fx, clock: () => _dayWithRates);
  late final registry = ToolRegistry();

  late int percent, plain, archivedExpense, usdToWechat, sameCurrency;
  late int toArchived, fromArchived, missingRate, newest;
  late List<int> tied;

  Future<void> seed() async {
    final accounts = [
      ('WeChat', 'CNY', 12300),
      ('Alipay', 'CNY', 0),
      ('Cash PKR', 'PKR', 0),
      ('Wise USD', 'USD', 0),
      ('Archived', 'CNY', 400),
    ];
    await db.batch((batch) {
      batch.insert(
        db.settings,
        SettingsCompanion.insert(key: 'mainCurrency', value: 'CNY'),
      );
      for (final (index, (name, currency, opening)) in accounts.indexed) {
        batch.insert(
          db.accounts,
          AccountsCompanion.insert(
            name: name,
            currency: currency,
            sortOrder: index,
            openingMinor: Value(opening),
          ),
        );
      }
      for (final (name, kind) in [
        ('Food', 'expense'),
        ('Transport', 'expense'),
        ('Salary', 'income'),
        ('Refund', 'income'),
      ]) {
        batch.insert(
          db.categories,
          CategoriesCompanion.insert(name: name, kind: kind, iconKey: 'tag'),
        );
      }
      for (final (day, cny, pkr) in [
        ('2026-11-10', '7.5', '300'),
        ('2026-11-11', '7', null),
      ]) {
        for (final (currency, perUsd) in [
          ('CNY', cny),
          ('USD', '1'),
          if (pkr != null) ('PKR', pkr),
        ]) {
          batch.insert(
            db.fxSnapshots,
            FxSnapshotsCompanion.insert(
              day: day,
              currency: currency,
              perUsd: perUsd,
              fetchedAt: _dayWithRates,
            ),
          );
        }
      }
    });
    await expense(
      _wechat,
      const Money(900, 'CNY'),
      at: DateTime(2026, 10, 31, 23, 59),
    );
    await income(_wechat, const Money(10000, 'CNY'), at: _november);
    percent = await expense(_wechat, const Money(500, 'CNY'), note: '50% off');
    plain = await expense(_wechat, const Money(700, 'CNY'), note: '500 off');
    // 7.5 fen rounds to 8 per transaction. Summing USD first gives 15 instead of 16.
    final usd1 = await expense(_wise, const Money(1, 'USD'));
    final usd2 = await expense(_wise, const Money(1, 'USD'));
    final pkr = await expense(_cash, const Money(200, 'PKR'));
    missingRate = await expense(
      _cash,
      const Money(1200, 'PKR'),
      at: _dayWithoutPkr,
    );
    final pkrIn = await income(
      _cash,
      const Money(400, 'PKR'),
      category: _refund,
    );
    tied = [pkrIn, pkr, usd2, usd1, plain, percent];
    await income(_wise, const Money(200, 'USD'), at: _dayWithoutPkr);
    archivedExpense = await expense(
      _archived,
      const Money(350, 'CNY'),
      at: DateTime(2026, 11, 12),
      category: _transport,
    );
    usdToWechat = await transfer(
      _wise,
      _wechat,
      const Money(200, 'USD'),
      DateTime(2026, 11, 13),
      received: const Money(1300, 'CNY'),
    );
    sameCurrency = await transfer(
      _wechat,
      _alipay,
      const Money(250, 'CNY'),
      DateTime(2026, 11, 14),
    );
    toArchived = await transfer(
      _alipay,
      _archived,
      const Money(100, 'CNY'),
      DateTime(2026, 11, 15),
    );
    fromArchived = await transfer(
      _archived,
      _alipay,
      const Money(75, 'CNY'),
      DateTime(2026, 11, 16),
    );
    newest = await income(_wechat, const Money(1100, 'CNY'), at: _december);
    await (db.update(db.accounts)..where((row) => row.id.equals(_archived)))
        .write(const AccountsCompanion(archived: Value(true)));
    registerReadTools(registry, db, ledger, fx);
  }

  Future<int> expense(
    int account,
    Money amount, {
    DateTime? at,
    String? note,
    int category = _food,
  }) => ledger.addExpense(
    accountId: account,
    amount: amount,
    categoryId: category,
    at: at ?? _dayWithRates,
    note: note,
  );

  Future<int> income(
    int account,
    Money amount, {
    DateTime? at,
    int category = _salary,
  }) => ledger.addIncome(
    accountId: account,
    amount: amount,
    categoryId: category,
    at: at ?? _dayWithRates,
  );

  Future<int> transfer(
    int from,
    int to,
    Money amount,
    DateTime at, {
    Money? received,
  }) => ledger.addTransfer(
    fromAccountId: from,
    toAccountId: to,
    amount: amount,
    at: at,
    received: received,
  );

  Future<Map<String, Object?>> entries(Map<String, Object?> args) async {
    final result = await registry.byName('get_entries')!.run!(args);
    expect(result, isA<ToolOk>());
    return (result as ToolOk).data;
  }
}

typedef _LegacyTotals = ({
  int count,
  Map<String, int> out,
  int? outTotal,
  Map<String, int> incoming,
  int? inTotal,
});

const _legacyCases = <(Map<String, Object?>, _LegacyTotals)>[
  (
    {},
    (
      count: 16,
      out: {'CNY': 2450, 'PKR': 1400, 'USD': 2},
      outTotal: null,
      incoming: {'CNY': 11100, 'PKR': 400, 'USD': 200},
      inTotal: 12510,
    ),
  ),
  (
    {'account_id': _wechat},
    (
      count: 7,
      out: {'CNY': 2350},
      outTotal: 2350,
      incoming: {'CNY': 12400},
      inTotal: 12400,
    ),
  ),
  (
    {'category_id': _food},
    (
      count: 7,
      out: {'CNY': 2100, 'PKR': 1400, 'USD': 2},
      outTotal: null,
      incoming: {},
      inTotal: 0,
    ),
  ),
  (
    {'kind': 'income'},
    (
      count: 4,
      out: {},
      outTotal: 0,
      incoming: {'CNY': 11100, 'PKR': 400, 'USD': 200},
      inTotal: 12510,
    ),
  ),
  (
    {'from': '2026-11-01', 'to': '2026-11-10'},
    (
      count: 7,
      out: {'CNY': 1200, 'USD': 2, 'PKR': 200},
      outTotal: 1221,
      incoming: {'CNY': 10000, 'PKR': 400},
      inTotal: 10010,
    ),
  ),
  (
    {'note_contains': 'OFF'},
    (count: 2, out: {'CNY': 1200}, outTotal: 1200, incoming: {}, inTotal: 0),
  ),
];

Map<String, Object?> _sideJson(Map<String, int> amounts, int? converted) => {
  'by_currency': amounts.map(
    (currency, minor) => MapEntry(currency, moneyJson(Money(minor, currency))),
  ),
  'total': converted == null ? null : moneyJson(Money(converted, 'CNY')),
  'rates_missing': converted == null,
};

void main() {
  late _Fixture f;
  setUp(() async {
    f = _Fixture();
    addTearDown(f.db.close);
    await f.seed();
  });

  test('get_entries keeps the captured totals across six filters', () async {
    for (final (args, legacy) in _legacyCases) {
      final totals = (await f.entries(args))['totals'] as Map;
      expect(totals['count'], legacy.count, reason: '$args');
      expect(
        totals['money_out'],
        _sideJson(legacy.out, legacy.outTotal),
        reason: '$args',
      );
      expect(
        totals['money_in'],
        _sideJson(legacy.incoming, legacy.inTotal),
        reason: '$args',
      );
    }
  });

  test(
    'get_entries treats percent and underscore as literal note characters',
    () async {
      for (final (search, ids) in [
        ('%', [f.percent]),
        ('_', <int>[]),
      ]) {
        final result = await f.entries({'note_contains': search});
        final rows = (result['entries'] as List).cast<Map>();
        expect(rows.map((row) => row['id']), ids);
        final ledgerRows = await f.ledger.entryRows(
          EntryFilter(noteContains: search),
        );
        expect(ledgerRows.map((row) => row.transaction.id), ids);
      }
    },
  );

  test('filters are value keys and copyWith can clear a field', () {
    const base = EntryFilter(accountId: _wechat, kind: EntryKind.expense);
    final same = const EntryFilter(accountId: _wechat)
        .copyWith(kind: EntryKind.expense);
    expect(same, base);
    expect(same.hashCode, base.hashCode);
    expect(
      same.copyWith(accountId: null),
      const EntryFilter(kind: EntryKind.expense),
    );
    expect(same.copyWith(noteContains: 'off').accountId, _wechat);
  });

  test(
    'rows are newest first and stable across tied page boundaries',
    () async {
      final all = await f.ledger.entryRows(const EntryFilter(), limit: 3);
      expect(all.map((row) => row.transaction.id), [
        f.newest,
        f.fromArchived,
        f.toArchived,
      ]);
      final filter = EntryFilter(
        from: DateTime(2026, 11, 10),
        to: _dayWithoutPkr,
      );
      final first = await f.ledger.entryRows(filter, limit: 3);
      final second = await f.ledger.entryRows(filter, limit: 3, offset: 3);
      final together = await f.ledger.entryRows(filter, limit: 6);
      expect([...first, ...second].map((row) => row.transaction.id), f.tied);
      expect(together.map((row) => row.transaction.id), f.tied);
      expect(first.first.categoryName, 'Refund');
      expect(first.first.direction, EntryDirection.incoming);
      expect(second.last.accountName, 'WeChat');
      expect(second.last.categoryName, 'Food');
      expect(second.last.direction, EntryDirection.out);
    },
  );

  test('cross-currency rows use the account perspective and preserve one row per transfer', () async {
    final unfiltered = await f.ledger.entryRows(
      const EntryFilter(kind: EntryKind.transfer),
    );
    final row = unfiltered.singleWhere(
      (row) => row.transaction.id == f.usdToWechat,
    );
    expect(row.direction, EntryDirection.none);
    expect(row.amount, const Money(200, 'USD'));
    expect(row.received, const Money(1300, 'CNY'));
    expect(row.otherAccountName, 'WeChat');
    expect(row.categoryName, isNull);
    expect(
      unfiltered
          .singleWhere((row) => row.transaction.id == f.sameCurrency)
          .received,
      isNull,
    );
    for (final (account, direction, amount, other) in [
      (_wise, EntryDirection.out, const Money(200, 'USD'), 'WeChat'),
      (_wechat, EntryDirection.incoming, const Money(1300, 'CNY'), 'Wise USD'),
    ]) {
      final rows = await f.ledger.entryRows(
        EntryFilter(accountId: account, kind: EntryKind.transfer),
      );
      final transfer = rows.singleWhere(
        (row) => row.transaction.id == f.usdToWechat,
      );
      expect(transfer.direction, direction);
      expect(transfer.amount, amount);
      expect(transfer.otherAccountName, other);
      expect(transfer.received, isNull);
    }
  });

  test(
    'rows lock when the account or either transfer side is archived',
    () async {
      final rows = await f.ledger.entryRows(const EntryFilter());
      expect(rows.where((row) => row.locked).map((row) => row.transaction.id), [
        f.fromArchived,
        f.toArchived,
        f.archivedExpense,
      ]);
    },
  );

  test(
    'ledger totals match the six captured per-currency and converted results',
    () async {
      for (final (args, legacy) in _legacyCases) {
        final hasRange = args.containsKey('from');
        final totals = await f.ledger.entryTotals(
          EntryFilter(
            accountId: args['account_id'] as int?,
            categoryId: args['category_id'] as int?,
            kind: args['kind'] == 'income' ? EntryKind.income : null,
            from: hasRange ? _november : null,
            to: hasRange ? _dayWithoutPkr : null,
            noteContains: args['note_contains'] as String?,
          ),
        );
        expect(totals.count, legacy.count, reason: '$args');
        expect(
          totals.moneyOut.byCurrency.map(
            (key, value) => MapEntry(key, value.minor),
          ),
          legacy.out,
          reason: '$args',
        );
        expect(
          totals.moneyIn.byCurrency.map(
            (key, value) => MapEntry(key, value.minor),
          ),
          legacy.incoming,
          reason: '$args',
        );
        expect(
          totals.moneyOut.complete ? totals.moneyOut.convertedSum.minor : null,
          legacy.outTotal,
          reason: '$args',
        );
        expect(
          totals.moneyIn.complete ? totals.moneyIn.convertedSum.minor : null,
          legacy.inTotal,
          reason: '$args',
        );
      }
    },
  );

  test('totals keep the convertible part and complete when the missing rate arrives', () async {
    final initial = await f.ledger.entryTotals(const EntryFilter());
    expect(initial.moneyOut.convertedSum, const Money(2471, 'CNY'));
    expect(initial.moneyOut.complete, isFalse);
    expect(initial.moneyOut.missingCurrencies, ['PKR']);
    expect(initial.moneyIn.complete, isTrue);
    expect(initial.missingCurrencies, ['PKR']);
    expect(initial.net, isNull);
    final updated = f.ledger
        .watchEntryTotals(const EntryFilter())
        .firstWhere((totals) => totals.moneyOut.complete);
    await f.db
        .into(f.db.fxSnapshots)
        .insert(
          FxSnapshotsCompanion.insert(
            day: '2026-11-11',
            currency: 'PKR',
            perUsd: '280',
            fetchedAt: _dayWithoutPkr,
          ),
        );
    final complete = await updated;
    expect(complete.moneyOut.convertedSum, const Money(2501, 'CNY'));
    expect(complete.net, const Money(10009, 'CNY'));
    expect(complete.missingCurrencies, isEmpty);
  });

  test('foreign entries without snapshot days stay in their original currency only', () async {
    await (f.db.update(f.db.transactions)
          ..where((t) => t.id.equals(f.missingRate)))
        .write(const TransactionsCompanion(fxDay: Value(null)));
    final totals = await f.ledger.entryTotals(
      const EntryFilter(accountId: _cash),
    );
    expect(totals.moneyOut.byCurrency, {'PKR': const Money(1400, 'PKR')});
    expect(totals.moneyOut.convertedSum, const Money(5, 'CNY'));
    expect(totals.moneyOut.missingCurrencies, ['PKR']);
    expect(totals.net, isNull);
  });

  test(
    'transfer totals are empty overall and use the selected account leg',
    () async {
      const filter = EntryFilter(kind: EntryKind.transfer);
      final all = await f.ledger.entryTotals(filter);
      expect(all.count, 4);
      expect(all.moneyIn.byCurrency, isEmpty);
      expect(all.moneyOut.byCurrency, isEmpty);
      expect(all.net, const Money(0, 'CNY'));
      final sender = await f.ledger.entryTotals(
        filter.copyWith(accountId: _wise),
      );
      expect(sender.moneyOut.byCurrency, {'USD': const Money(200, 'USD')});
      expect(sender.moneyOut.convertedSum, const Money(1400, 'CNY'));
      final receiver = await f.ledger.entryTotals(
        filter.copyWith(accountId: _wechat),
      );
      expect(receiver.moneyIn.byCurrency, {'CNY': const Money(1300, 'CNY')});
      expect(receiver.moneyOut.byCurrency, {'CNY': const Money(250, 'CNY')});
    },
  );

  test('selected ID totals match filtered totals with the same account perspective', () async {
    const filter = EntryFilter(accountId: _wechat);
    final ids = (await f.ledger.entryRows(filter))
        .map((row) => row.transaction.id)
        .toList();
    final filtered = await f.ledger.entryTotals(filter);
    final selected = await f.ledger.entryTotalsForIds([
      ...ids,
      ids.first,
    ], accountId: _wechat);
    expect(selected.count, filtered.count);
    expect(selected.moneyIn.byCurrency, filtered.moneyIn.byCurrency);
    expect(selected.moneyOut.byCurrency, filtered.moneyOut.byCurrency);
    expect(selected.net, filtered.net);
    expect((await f.ledger.entryTotalsForIds([])).net, const Money(0, 'CNY'));
  });

  test('distinct counts cover all pages and both sides of transfers', () async {
    final filter = EntryFilter(
      from: DateTime(2026, 11, 10),
      to: _dayWithoutPkr,
    );
    expect(await f.ledger.entryRows(filter, limit: 1), hasLength(1));
    expect(await f.ledger.entryDistinct(filter), (accounts: 3, categories: 2));
    expect(
      await f.ledger
          .watchEntryDistinct(
            const EntryFilter(kind: EntryKind.transfer, accountId: _wise),
          )
          .first,
      (accounts: 2, categories: 0),
    );
  });

  test('income uses category totals and preserves Spending behavior', () async {
    final income = await f.ledger.income(_november, _december);
    expect(income.total, const Money(11410, 'CNY'));
    expect(income.categories.map((row) => row.category.name), [
      'Salary',
      'Refund',
    ]);
    expect(income.categories.map((row) => row.count), [2, 1]);
    expect(
      (await f.ledger.watchIncome(_november).first).map((row) => row.total),
      [const Money(11400, 'CNY'), const Money(10, 'CNY')],
    );
    final filtered = await f.ledger.income(
      _november,
      _december,
      accountId: _cash,
      categoryId: _refund,
    );
    expect(filtered.total, const Money(10, 'CNY'));
    final expenses = await f.ledger.spending(_november, _december);
    expect(expenses.total, const Money(1571, 'CNY'));
    expect(expenses.unconvertedCount, 1);
  });

  test('account month counts only local month movements and ignores opening balances', () async {
    final summary = await f.ledger.accountMonth(
      _wechat,
      DateTime(2026, 11, 20),
    );
    expect(summary.moneyIn, const Money(11300, 'CNY'));
    expect(summary.moneyOut, const Money(1450, 'CNY'));
    final archived = await f.ledger
        .watchAccountMonth(_archived, _november)
        .first;
    expect(archived.moneyIn, const Money(100, 'CNY'));
    expect(archived.moneyOut, const Money(425, 'CNY'));
    await expectLater(
      f.ledger.accountMonth(-1, _november),
      throwsA(
        isA<LedgerException>().having(
          (error) => error.code,
          'code',
          'unknown_account',
        ),
      ),
    );
  });

  test('tool exposes net and missing currencies without exposing partial subtotals', () async {
    final partial = (await f.entries({}))['totals'] as Map;
    expect(
      partial.keys,
      unorderedEquals([
        'count',
        'money_in',
        'money_out',
        'net',
        'missing_currencies',
      ]),
    );
    expect(partial['net'], isNull);
    expect(partial['missing_currencies'], ['PKR']);
    expect(
      partial['money_out'],
      _sideJson({'CNY': 2450, 'PKR': 1400, 'USD': 2}, null),
    );
    final result = await f.entries({'account_id': _wechat});
    final complete = result['totals'] as Map;
    expect(complete['net'], moneyJson(const Money(10050, 'CNY')));
    expect(complete['missing_currencies'], isEmpty);
    final rows = (result['entries'] as List).cast<Map>();
    final received = rows.singleWhere((row) => row['id'] == f.usdToWechat);
    expect(received['account'], 'Wise USD');
    expect(received['to_account'], 'WeChat');
    expect(received['amount'], moneyJson(const Money(200, 'USD')));
    expect(received['received'], moneyJson(const Money(1300, 'CNY')));
    final sameCurrency = rows.singleWhere((row) => row['id'] == f.sameCurrency);
    expect(sameCurrency['received'], moneyJson(const Money(250, 'CNY')));
  });

  test(
    'combined predicates agree across rows, totals, and distinct counts',
    () async {
      final filter = EntryFilter(
        accountId: _wechat,
        categoryId: _food,
        kind: EntryKind.expense,
        from: _dayWithRates,
        to: _dayWithoutPkr,
        noteContains: 'OFF',
      );
      final rows = await f.ledger.watchEntryRows(filter, limit: 100).first;
      expect(rows.map((row) => row.transaction.id), [f.plain, f.percent]);
      expect((await f.ledger.entryTotals(filter)).count, rows.length);
      expect(await f.ledger.entryDistinct(filter), (
        accounts: 1,
        categories: 1,
      ));
      final noMatch = filter.copyWith(noteContains: '_');
      expect(await f.ledger.entryRows(noMatch), isEmpty);
      expect((await f.ledger.entryTotals(noMatch)).count, 0);
      expect(await f.ledger.entryDistinct(noMatch), (
        accounts: 0,
        categories: 0,
      ));
    },
  );
}
