import 'dart:convert';

import '../../../data/db/app_database.dart';
import 'chat_repository.dart';

/// Keep receipt recovery data local even when a stored success is replayed.
Map<String, Object?> providerResult(ChatAction action) {
  final result = jsonDecode(action.resultJson ?? '{}') as Map<String, Object?>;
  if (!isCreation(action)) return result;
  return {
    'transaction_id': action.transactionId,
    if (result['budget_warning'] case final Map warning)
      'budget_warning': warning,
  };
}

bool isCreation(ChatAction action) =>
    const {
      'add_expense',
      'add_income',
      'add_transfer',
    }.contains(action.toolName) &&
    action.transactionId != null &&
    const {'saved', 'proposed'}.contains(action.kind);

Map<String, Object?> restoreResult(ChatAction action) {
  try {
    final raw = jsonDecode(action.resultJson ?? '{}');
    if (raw is Map<String, Object?>) return raw;
  } on FormatException {
    // The financial row may be unavailable. Preserve the historical card.
  }
  return const {};
}

int generationOf(Map<String, Object?> result) =>
    !result.containsKey('_generation')
    ? 0
    : switch (result['_generation']) {
        final int n when n >= 0 => n,
        _ => -1,
      };

/// v1 uses Drift's transaction JSON (integer epoch milliseconds). Check the
/// full key set too: fromJson alone cannot distinguish absent and null fields.
class ChatRestoreSnapshot {
  const ChatRestoreSnapshot(this.receipt, this.previousStatus);
  final ChatReceipt receipt;
  final String previousStatus;
  static const unavailable = 'Restore unavailable for this entry.';

  // Detect accidental corruption, including valid-looking changes to amounts.
  // FNV-1a is an integrity check, not authentication of the local database.
  static int _checksum(Map<String, Object?> data) {
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(jsonEncode(data))) {
      hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
    }
    return hash;
  }

  Map<String, Object?> encode(ChatAction action, int generation) {
    final fields = {
      'version': 1,
      'action': action.id,
      'turn': action.turnId,
      'tool': action.toolName,
      'generation': generation,
      'previous_status': previousStatus,
      'transaction': receipt.entry.toJson(),
      'account': receipt.account,
      'destination': receipt.destination,
      'category': receipt.category,
      'icon': receipt.iconKey,
    };
    return {...fields, 'checksum': _checksum(fields)};
  }

  static ChatRestoreSnapshot? read(
    ChatAction action,
    Map<String, Object?> result,
  ) {
    if (!isCreation(action) || action.status != 'undone') return null;
    try {
      final data = result['_restore'] as Map<String, dynamic>;
      final generation = generationOf(result);
      if (result['transaction_id'] != action.transactionId ||
          data['version'] != 1 ||
          generation < 1 ||
          generation.isEven ||
          data['generation'] != generation ||
          data['action'] != action.id ||
          data['turn'] != action.turnId ||
          data['tool'] != action.toolName ||
          data['previous_status'] !=
              (action.kind == 'saved' ? 'saved' : 'confirmed')) {
        return null;
      }
      final json = data['transaction'] as Map<String, dynamic>;
      final entry = Transaction.fromJson(json);
      if (entry.id != action.transactionId ||
          entry.amountMinor <= 0 ||
          !const {'expense', 'income', 'transfer'}.contains(entry.kind)) {
        return null;
      }
      if (entry.kind == 'transfer') {
        if (entry.toAccountId == null ||
            entry.toAccountId == entry.accountId ||
            entry.toCurrency == null ||
            (entry.toAmountMinor ?? 0) <= 0 ||
            entry.categoryId != null) {
          return null;
        }
      } else if (entry.toAccountId != null ||
          entry.toCurrency != null ||
          entry.toAmountMinor != null) {
        return null;
      }
      final snapshot = ChatRestoreSnapshot((
        entry: entry,
        account: data['account'] as String,
        destination: data['destination'] as String?,
        category: data['category'] as String?,
        iconKey: data['icon'] as String?,
      ), data['previous_status'] as String);
      final expected = snapshot.encode(action, generation);
      if (data.length != expected.length ||
          json.length != entry.toJson().length ||
          data['checksum'] != expected['checksum'] ||
          _checksum({...data}..remove('checksum')) != data['checksum']) {
        return null;
      }
      return snapshot;
    } on Object {
      // Old, partial and unsupported snapshots never authorize a write.
      return null;
    }
  }
}
