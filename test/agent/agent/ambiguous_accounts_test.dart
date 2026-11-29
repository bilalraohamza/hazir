import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/agent/agent/ambiguous_accounts.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase db;
  late List<Account> accounts;
  int id(String name) => accounts.singleWhere((a) => a.name == name).id;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.seedIfEmpty();
    accounts = await db.select(db.accounts).get();
  });

  List<String> check(String message, Map<String, Object?> args) =>
      ambiguousAccountFields(message, accounts, args);

  test('base names drop the bracketed part', () {
    expect(accountBaseName('Cash (CNY)'), 'cash');
    expect(accountBaseName('Cash (PKR)'), 'cash');
    expect(accountBaseName('  Bank  card '), 'bank card');
  });

  test('"cash" without a currency makes either cash account assumed', () {
    for (final name in ['Cash (PKR)', 'Cash (CNY)']) {
      expect(check('kal 150 ka khana cash se', {'account_id': id(name)}), [
        'account_id',
      ]);
      expect(check('kal 150 ka khana CASH se', {'account_id': '${id(name)}'}), [
        'account_id',
      ]);
    }
  });

  test('a currency word or the full account name settles it', () {
    final pkr = {'account_id': id('Cash (PKR)')};
    final cny = {'account_id': id('Cash (CNY)')};
    for (final message in [
      '150 rupees cash',
      '150 rs cash',
      '150 PKR cash',
      'paid 150 from Cash (PKR)',
    ]) {
      expect(check(message, pkr), isEmpty, reason: message);
    }
    for (final message in ['28 yuan cash', '¥28 cash', '28 rmb cash']) {
      expect(check(message, cny), isEmpty, reason: message);
    }
    // A currency that belongs to the other account does not settle it.
    expect(check('150 rupees cash', cny), ['account_id']);
  });

  test('a unique account name is never assumed', () {
    expect(check('lunch 28 wechat', {'account_id': id('WeChat')}), isEmpty);
    // The guard only covers accounts whose shared base name Rao used.
    expect(check('lunch 28', {'account_id': id('Cash (CNY)')}), isEmpty);
    expect(check('cashback 28', {'account_id': id('Cash (CNY)')}), isEmpty);
  });

  test('transfers check both sides', () {
    expect(
      check('moved 500 from cash to alipay', {
        'from_account_id': id('Cash (CNY)'),
        'to_account_id': id('Alipay'),
      }),
      ['from_account_id'],
    );
    expect(
      check('put 500 in cash from wechat', {
        'from_account_id': id('WeChat'),
        'to_account_id': id('Cash (CNY)'),
      }),
      ['to_account_id'],
    );
  });

  test('duplicate multi-word base names are found generically', () async {
    await db
        .into(db.accounts)
        .insert(
          AccountsCompanion.insert(
            name: 'Bank card (USD)',
            currency: 'USD',
            sortOrder: 20,
          ),
        );
    accounts = await db.select(db.accounts).get();
    final card = {'account_id': id('Bank card')};
    expect(check('groceries 40 bank card', card), ['account_id']);
    expect(check('groceries 40 bank  card', card), ['account_id']);
    expect(check('groceries 40 yuan bank card', card), isEmpty);
    // "bank" alone is not the base name.
    expect(check('groceries 40 bank', card), isEmpty);
  });

  test('archived accounts do not make a name ambiguous', () async {
    await (db.update(db.accounts)..where((a) => a.name.equals('Cash (PKR)')))
        .write(const AccountsCompanion(archived: Value(true)));
    accounts = await db.select(db.accounts).get();
    expect(
      check('kal 150 ka khana cash se', {'account_id': id('Cash (CNY)')}),
      isEmpty,
    );
  });
}
