import 'package:drift/drift.dart';

import '../../core/money/currency.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../ledger/ledger_errors.dart';

class AccountService {
  AccountService(this._db);
  final AppDatabase _db;

  Future<int> createAccount({
    required String name,
    required String currency,
    int openingMinor = 0,
    bool isCredit = false,
  }) async {
    return _db.transaction(() async {
      final trimmed = await validateNewAccount(name: name, currency: currency);
      final last =
          await (_db.select(_db.accounts)
                ..orderBy([(a) => OrderingTerm.desc(a.sortOrder)])
                ..limit(1))
              .getSingleOrNull();
      return _db
          .into(_db.accounts)
          .insert(
            AccountsCompanion.insert(
              name: trimmed,
              currency: currency,
              sortOrder: (last?.sortOrder ?? -1) + 1,
              openingMinor: Value(openingMinor),
              isCredit: Value(isCredit),
            ),
          );
    });
  }

  Future<String> validateNewAccount({
    required String name,
    required String currency,
  }) async {
    try {
      currencyOf(currency);
    } on ArgumentError {
      throw const LedgerException(
        'unknown_currency',
        'Choose a supported currency.',
      );
    }
    final trimmed = _nonEmptyName(name);
    await _checkName(trimmed);
    return trimmed;
  }

  Future<Account> validateAccount(int id) => _account(id);

  Future<String> validateRename(int id, String name) async {
    final account = await validateAccount(id);
    final trimmed = _nonEmptyName(name);
    if (!account.archived) await _checkName(trimmed, except: id);
    return trimmed;
  }

  Future<void> renameAccount(int id, String name) => _db.transaction(() async {
    final trimmed = await validateRename(id, name);
    await _update(id, AccountsCompanion(name: Value(trimmed)));
  });

  Future<void> setOpeningBalance(int id, Money opening) => _db.transaction(
    () async {
      await validateOpeningBalance(id, opening);
      await _update(id, AccountsCompanion(openingMinor: Value(opening.minor)));
    },
  );

  Future<void> validateOpeningBalance(int id, Money opening) async {
    final account = await _account(id);
    if (opening.currency != account.currency) {
      throw const LedgerException(
        'currency_mismatch',
        'Use the account currency for the opening balance.',
      );
    }
  }

  Future<void> archiveAccount(int id) => _db.transaction(() async {
    await validateAccount(id);
    await _update(id, const AccountsCompanion(archived: Value(true)));
  });

  Future<void> unarchiveAccount(int id) => _db.transaction(() async {
    final account = await _account(id);
    await _checkName(account.name, except: id);
    await _update(id, const AccountsCompanion(archived: Value(false)));
  });

  Future<void> reorderAccounts(String currency, List<int> ids) =>
      _db.transaction(() async {
        final group =
            await (_db.select(_db.accounts)
                  ..where(
                    (row) =>
                        row.currency.equals(currency) &
                        row.archived.equals(false),
                  )
                  ..orderBy([
                    (row) => OrderingTerm.asc(row.sortOrder),
                    (row) => OrderingTerm.asc(row.id),
                  ]))
                .get();
        if (ids.length != group.length ||
            ids.toSet().length != group.length ||
            !ids.toSet().containsAll(group.map((row) => row.id))) {
          throw const LedgerException(
            'account_order_changed',
            'The account list changed. Try again.',
          );
        }
        for (final (index, id) in ids.indexed) {
          await _update(
            id,
            AccountsCompanion(sortOrder: Value(group[index].sortOrder)),
          );
        }
      });

  Future<Account> _account(int id) async {
    final account = await (_db.select(
      _db.accounts,
    )..where((a) => a.id.equals(id))).getSingleOrNull();
    if (account == null) {
      throw const LedgerException(
        'unknown_account',
        'This account is no longer available.',
      );
    }
    return account;
  }

  String _nonEmptyName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw const LedgerException('empty_name', 'Enter an account name.');
    }
    return trimmed;
  }

  Future<void> _checkName(String name, {int? except}) async {
    final key = name.toLowerCase();
    final active = await (_db.select(
      _db.accounts,
    )..where((a) => a.archived.equals(false))).get();
    if (active.any(
      (a) => a.id != except && a.name.trim().toLowerCase() == key,
    )) {
      throw const LedgerException(
        'duplicate_name',
        'An active account already has this name.',
      );
    }
  }

  Future<void> _update(int id, AccountsCompanion values) async {
    await (_db.update(
      _db.accounts,
    )..where((a) => a.id.equals(id))).write(values);
  }
}
