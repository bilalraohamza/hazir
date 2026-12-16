import 'dart:convert';

import 'package:drift/drift.dart';

import '../../data/db/app_database.dart';
import 'ledger_errors.dart';

class DeletionReceipt {
  DeletionReceipt._(this._restore);
  final Future<void> Function() _restore;
  Future<void>? _result;

  Future<void> restore() => _result ??= _runRestore();

  Future<void> _runRestore() async {
    try {
      await _restore();
    } catch (_) {
      _result = null;
      rethrow;
    }
  }
}

typedef UpcomingAccountLinks = ({
  List<UpcomingSchedule> schedules,
  List<UpcomingOccurrence> pending,
});

typedef AccountDeletionDetails = ({
  Account account,
  int entryCount,
  int transferCount,
  List<String> counterpartNames,
  UpcomingAccountLinks upcoming,
});

typedef CategoryDeletionDetails = ({
  Category category,
  int entryCount,
  List<Category> destinations,
  bool hasBudgetHistory,
});

extension UpcomingAccountLinkState on UpcomingAccountLinks {
  bool get hasItems => schedules.isNotEmpty || pending.isNotEmpty;
}

String accountDeletionBlockedMessage(String name) =>
    'Deletion blocked. $name is used by upcoming items. Your account and entries are intact.';

class DeletionService {
  DeletionService(this._db);
  final AppDatabase _db;

  Future<UpcomingAccountLinks> upcomingAccountLinks(int id) => _db.transaction(
    () async => (
      schedules:
          await (_db.select(_db.upcomingSchedules)
                ..where(
                  (row) =>
                      row.accountId.equals(id) & row.nextDueDay.isNotNull(),
                )
                ..orderBy([(row) => OrderingTerm.asc(row.id)]))
              .get(),
      pending:
          await (_db.select(_db.upcomingOccurrences)
                ..where(
                  (row) =>
                      row.accountId.equals(id) & row.status.equals('pending'),
                )
                ..orderBy([
                  (row) => OrderingTerm.asc(row.dueDay),
                  (row) => OrderingTerm.asc(row.id),
                ]))
              .get(),
    ),
  );

  Future<AccountDeletionDetails> accountDeletionDetails(int id) =>
      _db.transaction(() async {
        final account = await _account(id);
        final entries =
            await (_db.select(_db.transactions)..where(
                  (row) =>
                      row.accountId.equals(id) | row.toAccountId.equals(id),
                ))
                .get();
        final transfers = entries.where((entry) => entry.kind == 'transfer');
        final counterparts = {
          for (final entry in transfers)
            if (entry.accountId == id) entry.toAccountId else entry.accountId,
        };
        final names = [
          for (final row in await _db.select(_db.accounts).get())
            if (counterparts.contains(row.id)) row.name,
        ]..sort();
        return (
          account: account,
          entryCount: entries.length,
          transferCount: transfers.length,
          counterpartNames: names,
          upcoming: await upcomingAccountLinks(id),
        );
      });

  Future<CategoryDeletionDetails> categoryDeletionDetails(int id) =>
      _db.transaction(() async {
        final category = await _category(id);
        final count = await (_db.select(
          _db.transactions,
        )..where((row) => row.categoryId.equals(id))).get();
        final choices =
            await (_db.select(_db.categories)
                  ..where(
                    (row) =>
                        row.id.isNotValue(id) &
                        row.kind.equals(category.kind) &
                        row.archived.equals(false),
                  )
                  ..orderBy([(row) => OrderingTerm.asc(row.id)]))
                .get();
        final version =
            await (_db.select(_db.budgetLimits)
                  ..where((row) => row.categoryId.equals(id))
                  ..limit(1))
                .getSingleOrNull();
        return (
          category: category,
          entryCount: count.length,
          destinations: choices,
          hasBudgetHistory: version != null,
        );
      });

  /// Called inside the same transaction as the Chat action update.
  Future<void> restoreTransaction(
    Transaction original, {
    required String account,
    String? destination,
    String? category,
  }) async {
    Never blocked(String message) =>
        throw LedgerException('restore_blocked', message);
    if (await (_db.select(
          _db.transactions,
        )..where((t) => t.id.equals(original.id))).getSingleOrNull() !=
        null) {
      blocked(
        'This entry conflicts with an existing transaction. Nothing was changed.',
      );
    }
    final archived = <String>[];
    Future<void> check(int id, String currency, String label) async {
      final row = await (_db.select(
        _db.accounts,
      )..where((a) => a.id.equals(id))).getSingleOrNull();
      if (row == null) blocked('Can’t restore. $label no longer exists.');
      if (row.currency != currency) {
        blocked('Can’t restore. The account currency has changed.');
      }
      if (row.archived) archived.add(row.name);
    }

    await check(original.accountId, original.currency, account);
    if (original.toAccountId case final id?) {
      await check(
        id,
        original.toCurrency!,
        destination ?? 'The destination account',
      );
    }
    if (original.categoryId case final id?) {
      final row = await (_db.select(
        _db.categories,
      )..where((c) => c.id.equals(id))).getSingleOrNull();
      if (row == null) {
        blocked(
          'Can’t restore. ${category ?? "The category"} no longer exists.',
        );
      }
      if (row.kind != original.kind) {
        blocked('Can’t restore. The category type has changed.');
      }
      if (row.archived) archived.add(row.name);
    }
    if (archived.isNotEmpty) {
      final kind = original.kind == 'transfer' ? 'transfer' : 'entry';
      blocked('Unarchive ${archived.join(" and ")} to restore this $kind.');
    }
    await _db.into(_db.transactions).insert(original);
  }

  Future<DeletionReceipt> deleteTransaction(int id) => deleteMany([id]);

  Future<DeletionReceipt> deleteMany(List<int> transactionIds) {
    final ids = transactionIds.toSet();
    if (ids.isEmpty) return Future.value(DeletionReceipt._(() async {}));

    final variables = [Variable.withString(jsonEncode(ids.toList()))];
    const predicate = 'id IN (SELECT value FROM json_each(?))';
    const missing = LedgerException(
      'unknown_transaction',
      'This entry is no longer available.',
    );
    return _db.transaction(() async {
      final rows = await _db
          .customSelect(
            'SELECT * FROM transactions WHERE $predicate',
            variables: variables,
          )
          .get();
      if (rows.length != ids.length) throw missing;
      final originals = rows
          .map((row) => _db.transactions.map(row.data))
          .toList();

      final count = await _db.customUpdate(
        'DELETE FROM transactions WHERE $predicate',
        variables: variables,
        updates: {_db.transactions},
        updateKind: UpdateKind.delete,
      );
      if (count != ids.length) throw missing;

      return DeletionReceipt._(
        () => _db.transaction(() async {
          await _db.batch(
            (batch) => batch.insertAll(_db.transactions, originals),
          );
        }),
      );
    });
  }

  Future<DeletionReceipt> deleteAccount(int id) => _db.transaction(() async {
    final account = await _account(id);
    if ((await upcomingAccountLinks(id)).hasItems) {
      throw LedgerException(
        'upcoming_reference',
        accountDeletionBlockedMessage(account.name),
      );
    }
    final transactions =
        await (_db.select(_db.transactions)..where(
              (row) => row.accountId.equals(id) | row.toAccountId.equals(id),
            ))
            .get();
    await (_db.delete(_db.transactions)..where(
          (row) => row.accountId.equals(id) | row.toAccountId.equals(id),
        ))
        .go();
    await (_db.delete(_db.accounts)..where((row) => row.id.equals(id))).go();
    return DeletionReceipt._(
      () => _db.transaction(() async {
        await _db.into(_db.accounts).insert(account);
        await _db.batch(
          (batch) => batch.insertAll(_db.transactions, transactions),
        );
      }),
    );
  });

  Future<Category> validateCategoryMove(
    Category category,
    int? moveToCategoryId,
  ) async {
    if (moveToCategoryId == null) {
      throw const LedgerException(
        'category_has_entries',
        'Choose where to move this category’s entries.',
      );
    }
    final target = await (_db.select(
      _db.categories,
    )..where((row) => row.id.equals(moveToCategoryId))).getSingleOrNull();
    if (moveToCategoryId == category.id ||
        target == null ||
        target.kind != category.kind ||
        target.archived) {
      throw const LedgerException(
        'wrong_category_kind',
        'Choose another active category of the same type.',
      );
    }
    return target;
  }

  Future<DeletionReceipt> deleteCategory(
    int id, {
    int? moveToCategoryId,
  }) => _db.transaction(() async {
    final category = await _category(id);
    await _checkCategoryUpcomingReferences(id);
    final idColumn = _db.transactions.id;
    final query = _db.selectOnly(_db.transactions)
      ..addColumns([idColumn])
      ..where(_db.transactions.categoryId.equals(id));
    final movedIds = (await query.get())
        .map((row) => row.read(idColumn)!)
        .toList();
    if (movedIds.isNotEmpty) {
      await validateCategoryMove(category, moveToCategoryId);
      await (_db.update(_db.transactions)
            ..where((t) => t.categoryId.equals(id)))
          .write(TransactionsCompanion(categoryId: Value(moveToCategoryId)));
    }
    final limits = await (_db.delete(
      _db.budgetLimits,
    )..where((row) => row.categoryId.equals(id))).goAndReturn();
    await (_db.delete(_db.categories)..where((row) => row.id.equals(id))).go();
    return DeletionReceipt._(
      () => _db.transaction(() async {
        await _db.into(_db.categories).insert(category);
        await _db.batch((batch) {
          batch.insertAll(_db.budgetLimits, limits);
          for (final movedId in movedIds) {
            batch.update(
              _db.transactions,
              TransactionsCompanion(categoryId: Value(id)),
              where: (row) =>
                  row.id.equals(movedId) &
                  row.categoryId.equals(moveToCategoryId!),
            );
          }
        });
      }),
    );
  });

  Future<void> _checkCategoryUpcomingReferences(int id) async {
    final row = await _db
        .customSelect(
          """
      SELECT EXISTS (
        SELECT 1 FROM upcoming_schedules WHERE category_id = ? AND next_due_day IS NOT NULL
      ) OR EXISTS (
        SELECT 1 FROM upcoming_occurrences WHERE category_id = ? AND status = 'pending'
      ) AS in_use
      """,
          variables: [Variable.withInt(id), Variable.withInt(id)],
        )
        .getSingle();
    if (row.read<int>('in_use') == 0) return;
    throw LedgerException(
      'upcoming_reference',
      'Reassign active schedules and reassign or resolve pending items in Upcoming before deleting this category.',
    );
  }

  Future<Account> _account(int id) async {
    final row = await (_db.select(
      _db.accounts,
    )..where((account) => account.id.equals(id))).getSingleOrNull();
    if (row == null) {
      throw const LedgerException(
        'unknown_account',
        'This account is no longer available.',
      );
    }
    return row;
  }

  Future<Category> _category(int id) async {
    final row = await (_db.select(
      _db.categories,
    )..where((category) => category.id.equals(id))).getSingleOrNull();
    if (row == null) {
      throw const LedgerException(
        'unknown_category',
        'This category is no longer available.',
      );
    }
    return row;
  }
}
