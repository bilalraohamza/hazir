import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../../app/providers.dart';
import '../../../core/money/money.dart';
import '../../../ui/theme/app_colors.dart';
import '../../../ui/widgets/amount_text.dart';
import '../../../ui/widgets/category_icons.dart';
import '../../../ui/widgets/deletion_feedback.dart';
import '../../entry/entry_form_screen.dart';
import '../llm/llm_client.dart';
import '../llm/llm_errors.dart';
import 'chat_repository.dart';

const _addTools = {'add_expense', 'add_income', 'add_transfer'};

final _receiptProvider = StreamProvider.autoDispose
    .family<({_Receipt? receipt}), int>((ref, id) {
      final db = ref.watch(databaseProvider);
      return db
          .customSelect(
            '''
    SELECT t.kind, t.amount_minor, t.currency, t.to_amount_minor, t.to_currency,
           t.note, t.occurred_at, a.name AS account_name,
           dest.name AS destination_name, c.name AS category_name, c.icon_key
      FROM transactions t
      JOIN accounts a ON a.id = t.account_id
      LEFT JOIN accounts dest ON dest.id = t.to_account_id
      LEFT JOIN categories c ON c.id = t.category_id
     WHERE t.id = ?
  ''',
            variables: [Variable.withInt(id)],
            readsFrom: {db.transactions, db.accounts, db.categories},
          )
          .watchSingleOrNull()
          .map((row) {
            if (row == null) return (receipt: null);
            final receivedMinor = row.readNullable<int>('to_amount_minor');
            final receivedCurrency = row.readNullable<String>('to_currency');
            return (
              receipt: _Receipt(
                kind: row.read<String>('kind'),
                amount: Money(
                  row.read<int>('amount_minor'),
                  row.read<String>('currency'),
                ),
                received: receivedMinor == null || receivedCurrency == null
                    ? null
                    : Money(receivedMinor, receivedCurrency),
                note: row.readNullable<String>('note'),
                at: row.read<DateTime>('occurred_at'),
                account: row.read<String>('account_name'),
                destination: row.readNullable<String>('destination_name'),
                category: row.readNullable<String>('category_name'),
                iconKey: row.readNullable<String>('icon_key'),
              ),
            );
          });
    });

final _categoryIconProvider = StreamProvider.autoDispose.family<String?, int>((
  ref,
  id,
) {
  final db = ref.watch(databaseProvider);
  return (db.select(db.categories)..where((row) => row.id.equals(id)))
      .watchSingleOrNull()
      .map((row) => row?.iconKey);
});

class ChatActionCard extends ConsumerWidget {
  const ChatActionCard({
    super.key,
    required this.action,
    required this.userText,
    required this.newest,
    required this.busy,
  });

  final ChatAction action;
  final String userText;
  final bool newest, busy;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = Theme.of(context).extension<AppColors>()!;
    if (action.kind == 'error') return _error(context, ref, colors);

    final preview = _decode(action.argumentsJson);
    final summary = preview['summary'] as String? ?? 'Entry';
    final completed = action.status == 'saved' || action.status == 'confirmed';
    final entryTool =
        _addTools.contains(action.toolName) || action.toolName == 'edit_entry';
    final categoryId = preview['category_id'];
    final iconKey = entryTool && categoryId is int
        ? ref.watch(_categoryIconProvider(categoryId)).value
        : null;
    final receipt = _Receipt.fromPreview(preview, iconKey: iconKey);
    final id = action.transactionId;
    final live = entryTool && completed && id != null
        ? ref.watch(_receiptProvider(id)).value
        : null;
    final deleted = live != null && live.receipt == null;
    final dimmed =
        deleted ||
        action.status == 'undone' ||
        action.status == 'cancelled' ||
        action.status == 'failed';
    final visibleReceipt = entryTool ? live?.receipt ?? receipt : null;
    final icon = switch (action.toolName) {
      'set_main_currency' ||
      'set_large_amount_threshold' => PhosphorIconsDuotone.gearSix,
      final String name when name.contains('account') =>
        PhosphorIconsDuotone.wallet,
      final String name when name.contains('category') =>
        PhosphorIconsDuotone.tag,
      _ => PhosphorIconsDuotone.receipt,
    };
    final status = switch (action.status) {
      'undone' => 'Undone',
      'cancelled' => 'Cancelled',
      'failed' => _failureText(_decode(action.resultJson)),
      _ when deleted => 'Deleted',
      _ when completed && (!entryTool || action.toolName == 'edit_entry') =>
        'Done',
      _ => null,
    };
    final loop = ref.read(agentLoopProvider);
    final canEditSaved = completed && id != null && live?.receipt != null;
    final warning = preview['warning'] as String?;
    final confirmLabel = preview['confirm_label'] as String?;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.rule, width: .7),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (visibleReceipt != null)
              _receiptHeader(visibleReceipt, colors, dimmed)
            else
              Row(
                children: [
                  _icon(icon, colors.muted),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      summary,
                      style: TextStyle(
                        color: dimmed ? colors.muted : colors.ink,
                      ),
                    ),
                  ),
                ],
              ),
            if (preview['old_opening_balance'] case {
              'formatted': final String old,
            })
              if (preview['new_opening_balance'] case {
                'formatted': final String updated,
              })
                _muted('Opening balance: $old to $updated', colors),
            if (status != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: _muted(status, colors),
              ),
            if (action.status == 'pending') ...[
              if (visibleReceipt != null) _muted(summary, colors),
              for (final line in _assumptionLines(preview))
                _muted(line, colors, italic: true),
              if (warning != null) _muted(warning, colors),
              Wrap(
                spacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton(
                    style: confirmLabel == null
                        ? FilledButton.styleFrom(
                            backgroundColor: colors.brass,
                            foregroundColor: colors.onBrass,
                            minimumSize: const Size(44, 44),
                          )
                        : deleteButtonStyle().copyWith(
                            minimumSize: const WidgetStatePropertyAll(
                              Size(44, 44),
                            ),
                          ),
                    onPressed: busy ? null : () => loop.confirm(action.id),
                    child: Text(confirmLabel ?? 'Confirm'),
                  ),
                  if (entryTool && receipt != null && confirmLabel == null)
                    _outlined(
                      'Edit',
                      colors,
                      busy
                          ? null
                          : () => _editProposal(context, ref, preview, receipt),
                    ),
                  _plain(
                    'Cancel',
                    colors,
                    busy ? null : () => loop.cancel(action.id),
                  ),
                ],
              ),
            ],
            if (canEditSaved)
              Wrap(
                spacing: 6,
                children: [
                  if (_addTools.contains(action.toolName))
                    _outlined(
                      'Undo',
                      colors,
                      busy
                          ? null
                          : () async {
                              if (loop.busy.value) return;
                              final undone = await loop.undo(action.id);
                              if (!undone && context.mounted) {
                                showDeletionFeedback(
                                  context,
                                  'This entry was already removed.',
                                );
                              }
                            },
                    ),
                  _outlined(
                    'Edit',
                    colors,
                    busy ? null : () => context.push<int>('/entry?edit=$id'),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _editProposal(
    BuildContext context,
    WidgetRef ref,
    Map<String, Object?> preview,
    _Receipt receipt,
  ) async {
    final loop = ref.read(agentLoopProvider);
    if (loop.busy.value) return;
    final entryId = preview['entry_id'];
    final args = preview['arguments'];
    final rate = args is Map ? args['rate'] : null;
    final saved = await context.push<int>(
      entryId is int ? '/entry?edit=$entryId' : '/entry',
      extra: EntryDraft(
        kind: receipt.kind,
        accountId: preview['account_id'] as int?,
        amount: receipt.amount,
        currency: receipt.amount.currency,
        categoryId: preview['category_id'] as int?,
        note: receipt.note,
        date: receipt.at,
        toAccountId: preview['to_account_id'] as int?,
        received: receipt.received,
        rate: rate is String ? Decimal.tryParse(rate) : null,
      ),
    );
    if (saved != null) await loop.confirmWithEntry(action.id, saved);
  }

  Widget _error(BuildContext context, WidgetRef ref, AppColors colors) {
    final result = _decode(action.resultJson);
    final stored = result['kind'];
    final toolFailed = stored == 'tool_failed';
    final kind =
        LlmErrorKind.values.asNameMap()[stored] ?? LlmErrorKind.badResponse;
    final settings = {
      LlmErrorKind.noApiKey,
      LlmErrorKind.unauthorized,
      LlmErrorKind.quotaExceeded,
    }.contains(kind);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            _icon(PhosphorIconsDuotone.warningCircle, colors.muted),
            if (!toolFailed) ...[
              const SizedBox(width: 8),
              Expanded(child: _muted(llmErrorText(kind), colors)),
            ],
          ],
        ),
        if (result['detail'] case final String detail when detail.isNotEmpty)
          _ProviderDetails(detail: detail, colors: colors),
        Wrap(
          spacing: 6,
          children: [
            if (settings)
              _plain(
                'Open settings',
                colors,
                busy ? null : () => context.push('/assistant-settings'),
              )
            else if (newest)
              _plain(
                'Try again',
                colors,
                busy
                    ? null
                    : () => ref.read(agentLoopProvider).retry(action.turnId),
              ),
            _plain(
              'Add manually',
              colors,
              busy
                  ? null
                  : () => context.push<int>(
                      '/entry',
                      extra: EntryDraft(kind: 'expense', note: userText),
                    ),
            ),
          ],
        ),
      ],
    );
  }
}

class _ProviderDetails extends StatefulWidget {
  const _ProviderDetails({required this.detail, required this.colors});

  final String detail;
  final AppColors colors;

  @override
  State<_ProviderDetails> createState() => _ProviderDetailsState();
}

class _ProviderDetailsState extends State<_ProviderDetails> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _plain(
        _expanded ? 'Hide details' : 'Details',
        widget.colors,
        () => setState(() => _expanded = !_expanded),
      ),
      if (_expanded) _muted(widget.detail, widget.colors),
    ],
  );
}

Widget _receiptHeader(_Receipt receipt, AppColors colors, bool dimmed) {
  final transfer = receipt.kind == 'transfer';
  final icon = transfer
      ? PhosphorIconsDuotone.arrowsLeftRight
      : receipt.iconKey == null
      ? PhosphorIconsDuotone.receipt
      : categoryIcon(receipt.iconKey!);
  final note = receipt.note?.trim();
  final title = transfer
      ? 'Transfer'
      : note != null && note.isNotEmpty
      ? note
      : receipt.category ?? (receipt.kind == 'income' ? 'Income' : 'Expense');
  final details = [
    if (transfer && receipt.account != null && receipt.destination != null)
      '${receipt.account} to ${receipt.destination}'
    else ...[
      ?receipt.category,
      ?receipt.account,
    ],
    if (receipt.at case final date?) DateFormat('HH:mm').format(date.toLocal()),
  ].join(', ');
  final amount = receipt.kind == 'expense'
      ? Money(-receipt.amount.minor, receipt.amount.currency)
      : receipt.amount;
  return Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _icon(
        icon,
        dimmed ? colors.muted : currencyColor(colors, amount.currency),
      ),
      const SizedBox(width: 9),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: TextStyle(color: dimmed ? colors.muted : colors.ink),
            ),
            if (details.isNotEmpty) _muted(details, colors),
          ],
        ),
      ),
      const SizedBox(width: 8),
      Flexible(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: dimmed
                  ? Text(
                      formatMoney(amount),
                      style: amountNumberStyle(colors.muted, 20),
                    )
                  : AmountText(amount, size: 20),
            ),
            if (receipt.received case final received?)
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  formatMoney(received),
                  style: amountNumberStyle(colors.muted, 14),
                ),
              ),
          ],
        ),
      ),
    ],
  );
}

Widget _icon(IconData icon, Color color) => PhosphorIcon(
  icon,
  size: 22,
  color: color,
  duotoneSecondaryColor: color,
  duotoneSecondaryOpacity: .2,
);

Widget _muted(String text, AppColors colors, {bool italic = false}) => Text(
  text,
  style: TextStyle(
    color: colors.muted,
    fontSize: 13,
    fontStyle: italic ? FontStyle.italic : null,
  ),
);

Widget _outlined(String label, AppColors colors, VoidCallback? press) =>
    OutlinedButton(
      style: OutlinedButton.styleFrom(
        foregroundColor: colors.ink,
        minimumSize: const Size(44, 44),
        side: BorderSide(color: colors.rule),
      ),
      onPressed: press,
      child: Text(label),
    );

Widget _plain(String label, AppColors colors, VoidCallback? press) =>
    TextButton(
      style: TextButton.styleFrom(
        foregroundColor: colors.ink,
        minimumSize: const Size(44, 44),
      ),
      onPressed: press,
      child: Text(label),
    );

String _failureText(Map<String, Object?> result) =>
    result['reason'] == 'changed'
    ? 'This changed before you confirmed. Check the new version below.'
    : result['message'] as String? ?? 'The action could not be completed.';

Iterable<String> _assumptionLines(Map<String, Object?> preview) sync* {
  final assumed = preview['assumed'];
  if (assumed is! List) return;
  for (final field in assumed.whereType<String>()) {
    final (label, value) = switch (field) {
      'account_id' || 'from_account_id' => ('Account', preview['account_name']),
      'category_id' => ('Category', preview['category_name']),
      'to_account_id' => ('Destination account', preview['to_account_name']),
      'move_to_category_id' => (
        'Move-to category',
        preview['move_to_category_name'],
      ),
      'entry_id' => ('Entry', _formatPreviewMoney(preview['amount'])),
      'at' => ('Date', _dateLabel(preview['at'])),
      'amount' => (
        'Amount',
        _formatPreviewMoney(
          preview['amount'] ?? preview['new_opening_balance'],
        ),
      ),
      'opening_amount' => (
        'Opening balance',
        _formatPreviewMoney(preview['opening_amount']),
      ),
      'received_amount' => (
        'Received amount',
        _formatPreviewMoney(preview['received']),
      ),
      'currency' => (
        'Currency',
        _decodeMoney(preview['amount'])?.currency ?? preview['currency'],
      ),
      'received_currency' => (
        'Received currency',
        _decodeMoney(preview['received'])?.currency,
      ),
      'name' => (
        'Name',
        preview['new_name'] ??
            preview['account_name'] ??
            preview['category_name'],
      ),
      'kind' => ('Kind', preview['kind']),
      'icon_key' => ('Icon', preview['icon_key']),
      'note' => ('Note', preview['note']),
      'rate' => ('Rate', preview['rate']),
      _ => (null, null),
    };
    if (label != null && value is String && value.isNotEmpty) {
      yield '$label assumed: $value';
    }
  }
}

String? _dateLabel(Object? value) {
  final date = value is String ? DateTime.tryParse(value) : null;
  return date == null
      ? null
      : DateFormat('d MMM, HH:mm').format(date.toLocal());
}

Map<String, Object?> _decode(String? json) =>
    json == null ? const {} : jsonDecode(json) as Map<String, Object?>;

Money? _decodeMoney(Object? json) => switch (json) {
  {'minor': final int minor, 'currency': final String currency} => Money(
    minor,
    currency,
  ),
  _ => null,
};

String? _formatPreviewMoney(Object? json) {
  final amount = _decodeMoney(json);
  return amount == null ? null : formatMoney(amount);
}

class _Receipt {
  const _Receipt({
    required this.kind,
    required this.amount,
    this.received,
    this.note,
    this.at,
    this.account,
    this.destination,
    this.category,
    this.iconKey,
  });

  static _Receipt? fromPreview(
    Map<String, Object?> preview, {
    String? iconKey,
  }) {
    final amount = _decodeMoney(preview['amount']);
    final kind = preview['kind'];
    final at = preview['at'];
    if (amount == null || kind is! String) return null;
    return _Receipt(
      kind: kind,
      amount: amount,
      received: _decodeMoney(preview['received']),
      note: preview['note'] as String?,
      account: preview['account_name'] as String?,
      destination: preview['to_account_name'] as String?,
      category: preview['category_name'] as String?,
      iconKey: iconKey,
      at: at is String ? DateTime.tryParse(at) : null,
    );
  }

  final String kind;
  final Money amount;
  final Money? received;
  final DateTime? at;
  final String? note, account, destination, category, iconKey;
}
