import 'package:drift/drift.dart';

import '../../../data/db/app_database.dart';
import 'assistant_text_cleanup.dart';

export '../../../data/db/app_database.dart'
    show ChatAction, ChatMessage, ChatMessageText;

typedef ChatReceipt = ({
  Transaction entry,
  String account,
  String? destination,
  String? category,
  String? iconKey,
});

class ChatTurn {
  const ChatTurn({
    required this.user,
    required this.actions,
    required this.replies,
    this.receiptsByAction = const {},
  });

  final ChatMessage user;
  final List<ChatAction> actions;
  final List<ChatMessage> replies;
  final Map<int, ChatReceipt> receiptsByAction;
}

bool isEntryProposal(ChatAction action) =>
    action.kind == 'proposed' &&
    const {
      'add_expense',
      'add_income',
      'add_transfer',
      'edit_entry',
    }.contains(action.toolName);

bool isPendingEntryProposal(ChatAction action) =>
    action.status == 'pending' && isEntryProposal(action);

class ChatRepository {
  ChatRepository(this._db, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final AppDatabase _db;
  final DateTime Function() _clock;

  // Keep a ledger write and its chat action in the same database transaction.
  Future<T> transaction<T>(Future<T> Function() work) => _db.transaction(work);

  Future<Transaction?> entry(int id) => (_db.select(
    _db.transactions,
  )..where((row) => row.id.equals(id))).getSingleOrNull();

  Future<ChatReceipt?> currentReceipt(int id) async {
    final row = await entry(id);
    if (row == null) return null;
    Future<String> name(int accountId) async => (await (_db.select(
      _db.accounts,
    )..where((a) => a.id.equals(accountId))).getSingle()).name;
    final category = row.categoryId == null
        ? null
        : await (_db.select(
            _db.categories,
          )..where((c) => c.id.equals(row.categoryId!))).getSingle();
    return (
      entry: row,
      account: await name(row.accountId),
      destination: row.toAccountId == null
          ? null
          : await name(row.toAccountId!),
      category: category?.name,
      iconKey: category?.iconKey,
    );
  }

  Future<(ChatAction?, bool)> receiptState(int id) => _db.transaction(() async {
    final row = await action(id);
    return (
      row,
      row?.transactionId != null &&
          await transactionExists(row!.transactionId!),
    );
  });

  Future<bool> transactionExists(int id) async =>
      await (_db.select(
        _db.transactions,
      )..where((row) => row.id.equals(id))).getSingleOrNull() !=
      null;

  Future<ChatMessage> userMessage(int turnId) =>
      (_db.select(_db.chatMessages)
            ..where((row) => row.id.equals(turnId) & row.role.equals('user')))
          .getSingle();

  Stream<List<ChatTurn>> watchTurns({
    int limit = 100,
    bool includeReceipts = false,
  }) {
    RangeError.checkNotNegative(limit, 'limit');
    final messages = _db.chatMessages;
    final actions = _db.chatActions;
    final entries = _db.transactions;
    final accounts = _db.accounts;
    final categories = _db.categories;
    // Drift shares watched queries by SQL and parameters. Use separate keys
    // for the history with live receipts, plain history, and ledger watches.
    return _db
        .customSelect(
          includeReceipts
              ? 'SELECT 1 AS chat_receipts_update'
              : 'SELECT 1 AS chat_update',
          readsFrom: {
            messages,
            actions,
            if (includeReceipts) ...[entries, accounts, categories],
          },
        )
        .watch()
        .asyncMap(
          (_) => _db.transaction(() async {
            final reply = _db.alias(messages, 'visible_reply');
            final visibleReplies = _db.selectOnly(reply)
              ..addColumns([reply.id])
              ..where(
                reply.turnId.equalsExp(messages.id) & reply.deletedAt.isNull(),
              );
            final existingActions = _db.selectOnly(actions)
              ..addColumns([actions.id])
              ..where(actions.turnId.equalsExp(messages.id));
            final recentIds = _db.selectOnly(messages)
              ..addColumns([messages.id])
              ..where(
                messages.role.equals('user') &
                    (messages.deletedAt.isNull() |
                        existsQuery(visibleReplies) |
                        existsQuery(existingActions)),
              )
              ..orderBy([
                OrderingTerm.desc(messages.createdAt),
                OrderingTerm.desc(messages.id),
              ])
              ..limit(limit);
            final users =
                await (_db.select(messages)
                      ..where((row) => row.id.isInQuery(recentIds))
                      ..orderBy([
                        (row) => OrderingTerm.asc(row.createdAt),
                        (row) => OrderingTerm.asc(row.id),
                      ]))
                    .get();
            final replies =
                await (_db.select(messages)
                      ..where(
                        (row) =>
                            row.turnId.isInQuery(recentIds) &
                            row.deletedAt.isNull(),
                      )
                      ..orderBy([
                        (row) => OrderingTerm.asc(row.createdAt),
                        (row) => OrderingTerm.asc(row.id),
                      ]))
                    .get();
            // Resolve receipt existence before mounting any cards. A card's
            // height must not depend on whether a scrolling row was rebuilt.
            final destination = _db.alias(accounts, 'receipt_destination');
            final rows =
                await (_db.select(actions).join([
                        if (includeReceipts) ...[
                          leftOuterJoin(
                            entries,
                            entries.id.equalsExp(actions.transactionId),
                          ),
                          leftOuterJoin(
                            accounts,
                            accounts.id.equalsExp(entries.accountId),
                          ),
                          leftOuterJoin(
                            destination,
                            destination.id.equalsExp(entries.toAccountId),
                          ),
                          leftOuterJoin(
                            categories,
                            categories.id.equalsExp(entries.categoryId),
                          ),
                        ],
                      ])
                      ..where(actions.turnId.isInQuery(recentIds))
                      ..orderBy([
                        OrderingTerm.asc(actions.createdAt),
                        OrderingTerm.asc(actions.id),
                      ]))
                    .get();
            final repliesByTurn = <int, List<ChatMessage>>{};
            final actionsByTurn = <int, List<ChatAction>>{};
            for (final reply in replies) {
              repliesByTurn.putIfAbsent(reply.turnId!, () => []).add(reply);
            }
            final receiptsByTurn = <int, Map<int, ChatReceipt>>{};
            for (final row in rows) {
              final action = row.readTable(actions);
              actionsByTurn.putIfAbsent(action.turnId, () => []).add(action);
              if (!includeReceipts) continue;
              final entry = row.readTableOrNull(entries);
              final account = row.readTableOrNull(accounts);
              if (entry == null || account == null) continue;
              final category = row.readTableOrNull(categories);
              receiptsByTurn.putIfAbsent(action.turnId, () => {})[action.id] = (
                entry: entry,
                account: account.name,
                destination: row.readTableOrNull(destination)?.name,
                category: category?.name,
                iconKey: category?.iconKey,
              );
            }
            return [
              for (final user in users)
                ChatTurn(
                  user: user,
                  actions: actionsByTurn[user.id] ?? const [],
                  replies: repliesByTurn[user.id] ?? const [],
                  receiptsByAction: receiptsByTurn[user.id] ?? const {},
                ),
            ];
          }),
        );
  }

  Future<int> addUser(String text) => _db
      .into(_db.chatMessages)
      .insert(
        ChatMessagesCompanion.insert(
          role: 'user',
          messageText: text,
          createdAt: _clock(),
        ),
      );

  Future<int> addAssistant(int turnId, String text, {bool? noChangesNotice}) =>
      _db.transaction(() async {
        await _requireUserTurn(turnId);
        return _db
            .into(_db.chatMessages)
            .insert(
              ChatMessagesCompanion.insert(
                role: 'assistant',
                messageText: cleanAssistantText(text),
                noChangesNotice: Value(noChangesNotice),
                turnId: Value(turnId),
                createdAt: _clock(),
              ),
            );
      });

  Future<int> addAction({
    required int turnId,
    required String kind,
    required String status,
    String? toolName,
    String? argumentsJson,
    int? transactionId,
    String? resultJson,
  }) => _db.transaction(() async {
    await _requireUserTurn(turnId);
    return _db
        .into(_db.chatActions)
        .insert(
          ChatActionsCompanion.insert(
            turnId: turnId,
            kind: kind,
            status: status,
            toolName: Value(toolName),
            argumentsJson: Value(argumentsJson),
            transactionId: Value(transactionId),
            resultJson: Value(resultJson),
            createdAt: _clock(),
          ),
        );
  });

  Future<void> setActionStatus(
    int id,
    String status, {
    int? transactionId,
    String? resultJson,
  }) async {
    final count =
        await (_db.update(
          _db.chatActions,
        )..where((row) => row.id.equals(id))).write(
          ChatActionsCompanion(
            status: Value(status),
            transactionId: transactionId == null
                ? const Value.absent()
                : Value(transactionId),
            resultJson: resultJson == null
                ? const Value.absent()
                : Value(resultJson),
          ),
        );
    if (count == 0) throw ArgumentError.value(id, 'id', 'Unknown chat action');
  }

  Future<ChatAction?> action(int id) => (_db.select(
    _db.chatActions,
  )..where((row) => row.id.equals(id))).getSingleOrNull();

  Future<List<ChatAction>> pendingAccountCreations() =>
      (_db.select(_db.chatActions)..where(
            (a) =>
                a.toolName.equals('create_account') &
                a.status.equals('pending'),
          ))
          .get();

  Future<List<ChatAction>> actionsForTurn(int turnId) =>
      (_db.select(_db.chatActions)
            ..where((row) => row.turnId.equals(turnId))
            ..orderBy([
              (row) => OrderingTerm.asc(row.createdAt),
              (row) => OrderingTerm.asc(row.id),
            ]))
          .get();

  Future<List<ChatMessage>> historyBefore(int turnId, int n) async {
    RangeError.checkNotNegative(n, 'n');
    final rows =
        await (_db.select(_db.chatMessages)
              ..where(
                (row) =>
                    row.id.isSmallerThanValue(turnId) & row.deletedAt.isNull(),
              )
              ..orderBy([(row) => OrderingTerm.desc(row.id)])
              ..limit(n))
            .get();
    return rows.reversed.toList();
  }

  Future<void> deleteMessage(int id) async {
    await (_db.update(_db.chatMessages)
          ..where((row) => row.id.equals(id) & row.deletedAt.isNull()))
        .write(ChatMessagesCompanion(deletedAt: Value(_clock())));
  }

  Future<void> _requireUserTurn(int turnId) async {
    final turn =
        await (_db.select(_db.chatMessages)
              ..where((row) => row.id.equals(turnId) & row.role.equals('user')))
            .getSingleOrNull();
    if (turn == null) {
      throw ArgumentError.value(turnId, 'turnId', 'Expected a user message');
    }
  }
}
