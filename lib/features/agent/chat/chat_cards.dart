import 'dart:convert';

import 'package:decimal/decimal.dart';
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
import '../../../ui/widgets/upcoming_account_review.dart';
import '../../ledger/ledger_errors.dart';
import '../../budgets/budget_save_service.dart';
import '../../entry/entry_form_screen.dart';
import '../llm/llm_client.dart';
import '../llm/llm_errors.dart';
import 'chat_repository.dart';
import 'chat_restore_snapshot.dart';
import 'assistant_text_cleanup.dart';

String _missingRates(int accounts, int bills) {
  final excluded = [
    if (accounts > 0) '$accounts ${accounts == 1 ? 'account' : 'accounts'}',
    if (bills > 0) '$bills ${bills == 1 ? 'bill' : 'bills'}',
  ];
  return 'Exchange rates missing for ${excluded.join(' and ')}.';
}

String? _changedKind(Map current, Object? other) {
  if (other is! Map || other['kind'] == current['kind']) return null;
  return switch (current['kind']) {
    'income' => 'Income',
    'expense' => 'Expense',
    _ => null,
  };
}

Iterable<String> _upcomingPreview(Map<String, Object?> preview) sync* {
  String details(Map values, {Object? comparedWith}) => [
    ?_changedKind(values, comparedWith),
    if (values['amount'] case final Map money) _limitLabel(money),
    if (values['due_day'] case final String day) 'due $day',
    if (values['account_name'] case final String name) name,
    if (values['category_name'] case final String name) name,
    if (values['repeat'] case final String repeat when repeat != 'none') repeat,
    if (values['note'] case final String note when note.isNotEmpty) note,
  ].join(', ');

  if (preview['actual_amount'] is Map) {
    final labels = [
      preview['account_name'],
      preview['category_name'],
      preview['note'],
    ].whereType<String>().where((s) => s.isNotEmpty);
    if (labels.isNotEmpty) yield labels.join(', ');
    return;
  }
  if (preview['before'] case final Map before) {
    yield 'Before: ${details(before, comparedWith: preview['after'])}';
  }
  if (preview['after'] case final Map after) {
    yield 'After: ${details(after, comparedWith: preview['before'])}';
  } else if (details(preview) case final line when line.isNotEmpty) {
    yield line;
  }
}

class _ScheduleEffects extends StatefulWidget {
  const _ScheduleEffects(this.effects, this.after);
  final List effects;
  final Map after;
  @override
  State<_ScheduleEffects> createState() => _ScheduleEffectsState();
}

class _ScheduleEffectsState extends State<_ScheduleEffects> {
  bool expanded = false;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final rows = widget.effects.cast<Map>();
    final differences = rows.where((r) => r['different'] == true).length;
    String describe(Map data, Object? other) => [
      ?_changedKind(data, other),
      data['amount']?['formatted'],
      data['account_name'],
      data['category_name'],
      data['note'],
    ].whereType<String>().where((v) => v.isNotEmpty).join(', ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _muted(
          [
            for (final op in ['updated', 'removed', 'created'])
              if (rows.any((r) => r['operation'] == op))
                '${rows.where((r) => r['operation'] == op).length} $op',
          ].join(', '),
          colors,
        ),
        if (differences > 0)
          _muted(
            '$differences with values different from the schedule will change.',
            colors,
          ),
        if (rows.length > 1)
          TextButton(
            onPressed: () => setState(() => expanded = !expanded),
            child: Text(
              expanded ? 'Hide affected items' : 'Review affected items',
              style: TextStyle(color: colors.ink),
            ),
          ),
        for (final row in rows)
          if (expanded ||
              rows.length == 1 ||
              differences == 1 && row['different'] == true)
            _muted(
              [
                '${row['day']} — ${row['operation']}',
                if (row['before'] case final Map before)
                  'Before: ${before['due_day']}, ${describe(before, row['operation'] == 'removed' ? null : widget.after)}',
                if (row['operation'] != 'removed')
                  'After: ${describe(widget.after, row['before'])}',
              ].join('\n'),
              colors,
            ),
      ],
    );
  }
}

const _addTools = {'add_expense', 'add_income', 'add_transfer'};

final _categoryIconProvider = StreamProvider.autoDispose.family<String?, int>((
  ref,
  id,
) {
  final db = ref.watch(databaseProvider);
  return (db.select(db.categories)..where((row) => row.id.equals(id)))
      .watchSingleOrNull()
      .map((row) => row?.iconKey);
});

class ChatActionCard extends ConsumerStatefulWidget {
  const ChatActionCard({
    super.key,
    required this.action,
    required this.userText,
    required this.newest,
    required this.busy,
    this.liveReceipt,
    this.onTransactionAction,
  });

  final ChatAction action;
  final ChatReceipt? liveReceipt;
  final String? userText;
  final bool newest, busy;
  final VoidCallback? onTransactionAction;

  @override
  ConsumerState<ChatActionCard> createState() => _ChatActionCardState();
}

class _ChatActionCardState extends ConsumerState<ChatActionCard> {
  bool _confirming = false;
  bool _restoring = false;

  Future<void> _restore(int id, int generation) async {
    final loop = ref.read(agentLoopProvider);
    if (_restoring || loop.busy.value || loop.needsCheck) return;
    widget.onTransactionAction?.call();
    setState(() => _restoring = true);
    try {
      await loop.restore(id, generation: generation);
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  ChatAction get action => widget.action;

  Future<void> _confirm() async {
    final loop = ref.read(agentLoopProvider);
    if (loop.busy.value) return;
    widget.onTransactionAction?.call();
    setState(() => _confirming = true);
    try {
      await loop.confirm(action.id);
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ChatActionCard(:userText, :newest, :busy) = widget;
    final colors = Theme.of(context).extension<AppColors>()!;
    if (action.kind == 'answer') return _answer(colors);
    if (action.kind == 'error') {
      return _ChatErrorCard(
        action: action,
        userText: userText,
        newest: newest,
        busy: busy,
      );
    }

    final preview = _decode(action.argumentsJson);
    final result = action.status == 'undone'
        ? restoreResult(action)
        : _decode(action.resultJson);
    if (action.toolName == 'delete_account' &&
        result['code'] == 'upcoming_reference') {
      return _blockedAccount(colors, preview, result);
    }
    if (action.toolName == 'move_upcoming_account_links') {
      return _accountMove(colors, preview, result);
    }
    final completed = action.status == 'saved' || action.status == 'confirmed';
    final entryTool =
        _addTools.contains(action.toolName) || action.toolName == 'edit_entry';
    final categoryId = preview['category_id'];
    final iconKey = entryTool && categoryId is int
        ? ref.watch(_categoryIconProvider(categoryId)).value
        : null;
    final receipt = _Receipt.fromPreview(preview, iconKey: iconKey);
    final id = action.transactionId;
    final hasSavedReceipt = entryTool && completed && id != null;
    final live = hasSavedReceipt ? widget.liveReceipt : null;
    final deleted = hasSavedReceipt && live == null;
    final struck = deleted || action.status == 'undone';
    final confirmLabel = preview['confirm_label'] as String?;
    final destructive =
        confirmLabel != null &&
        action.toolName != 'mark_upcoming_paid' &&
        action.toolName != 'skip_upcoming';
    final crossing = result['budget_warning'];
    final outcome = switch (result['status']) {
      'cancelled' => 'Cancelled',
      'skipped' => 'Skipped',
      'stopped' => 'Stopped',
      'posted' => result['kind'] == 'income' ? 'Received' : 'Paid',
      _ => null,
    };
    final assumptions = _assumptionLines(preview).toList();
    final snapshot = ChatRestoreSnapshot.read(action, result);
    final shown = live ?? snapshot?.receipt;
    final resolvedReceipt = shown == null ? receipt : _Receipt.fromLive(shown);
    final visibleReceipt = entryTool && !destructive ? resolvedReceipt : null;
    final (icon, entity) = switch (action.toolName) {
      'set_main_currency' || 'set_large_amount_threshold' => (
        PhosphorIconsDuotone.gearSix,
        'Settings',
      ),
      final String name when name.contains('account') => (
        PhosphorIconsDuotone.wallet,
        'Account',
      ),
      final String name when name.contains('category') => (
        PhosphorIconsDuotone.tag,
        'Category',
      ),
      _ => (PhosphorIconsDuotone.receipt, 'Entry'),
    };
    final pending = action.status == 'pending';
    final status = switch (action.status) {
      'undone'
          when MediaQuery.sizeOf(context).width <
              MediaQuery.textScalerOf(context).scale(12.5) * 20 =>
        'Undone',
      'undone' => 'Undone, the entry was removed',
      'cancelled' => 'Cancelled',
      'failed' => _failureText(_decode(action.resultJson)),
      'pending' when _confirming => 'Confirming…',
      'pending' when destructive => 'Needs your OK',
      'pending' when assumptions.isNotEmpty =>
        '${assumptions.first.split(' assumed:').first} assumed, check it',
      'pending' when preview['over_limit'] == true =>
        'Over your limit, needs your OK',
      'pending' when receipt?.kind == 'transfer' => 'Transfer, needs your OK',
      'pending' => 'Needs your OK',
      _ when deleted => 'Deleted',
      _ when completed && outcome != null => outcome,
      _ when completed && (!entryTool || action.toolName == 'edit_entry') =>
        'Done',
      'confirmed' => 'Confirmed',
      _ => 'Saved',
    };
    final safeSummary = publicAssistantText(
      preview['summary'] as String? ?? '',
    );
    final summary = safeSummary.isEmpty ? entity : safeSummary;
    final title = pending
        ? switch (action.toolName) {
            'mark_upcoming_paid' when preview['actual_amount'] is Map =>
              "${preview['confirm_label']} on ${preview['at'].toString().split('T').first}",
            'add_upcoming_item' => "Schedule ${preview['kind']}",
            'update_upcoming_item' when preview['effective_day'] != null =>
              "Edit schedule from ${preview['effective_day']}",
            'update_upcoming_item' => 'Edit upcoming item',
            'set_budget_limit' || 'remove_budget_limit'
                when preview['month'] is String =>
              "${preview['limit'] == null ? 'Remove limit' : 'Set limit'} from ${DateFormat('MMMM y').format(DateTime.parse('${preview['month']}-01'))}",
            _ => summary,
          }
        : summary;
    final count = preview['entry_count'];
    final loop = ref.read(agentLoopProvider);
    return Opacity(
      opacity: struck || action.status == 'cancelled' ? .6 : 1,
      child: _card(
        colors,
        status: _status(
          colors,
          action.createdAt,
          status,
          check: completed && !deleted,
          transactionDate: snapshot?.receipt.entry.occurredAt,
          dot: pending ? (destructive ? colors.warning : colors.brass) : null,
        ),
        body: [
          if (action.toolName == 'delete_entry' && receipt != null)
            _deleteDetails(receipt, colors)
          else if (visibleReceipt != null)
            _receiptHeader(visibleReceipt, colors, struck)
          else
            _mainRow(
              colors,
              icon: destructive ? PhosphorIconsDuotone.trash : icon,
              iconColor: destructive ? colors.warning : colors.muted,
              title: destructive && entity != 'Entry'
                  ? '$title ${entity.toLowerCase()}'
                  : title,
              meta: destructive && count is int
                  ? '$entity, $count ${count == 1 ? 'entry' : 'entries'}'
                  : null,
            ),
          if (preview['opening_amount'] case final Map opening)
            _financialLine('Opening balance', opening, colors),
          if (preview['previous_currency'] case final String previous)
            _muted("$previous → ${preview['currency']}", colors),
          if (preview['previous_amount'] case final Map old) ...[
            _financialLine('Previous', old, colors),
            _financialLine('New', preview['amount'], colors),
            if (preview['amount'] case {'minor': 0})
              _muted('Ask before every expense and income.', colors),
          ],
          if (preview['old_opening_balance'] case {
            'formatted': final String old,
          })
            if (preview['new_opening_balance'] case {
              'formatted': final String updated,
            })
              _muted(
                "Opening balance: $old to $updated ${(preview['new_opening_balance'] as Map)['currency']}",
                colors,
              ),
          if (action.status == 'undone' &&
              isCreation(action) &&
              snapshot == null)
            _muted(ChatRestoreSnapshot.unavailable, colors),
          if (crossing case {'message': final String message} when completed)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(message, style: TextStyle(color: colors.warning)),
            ),
          if (pending) ...[
            if (preview case {
              'actual_amount': final Map actual,
              'amount': final Map expected,
            }) ...[
              _financialLine('Actual', actual, colors),
              if (actual['minor'] != expected['minor'])
                _financialLine('Scheduled', expected, colors),
              if (preview['due_day'] !=
                  preview['at'].toString().split('T').first)
                _muted("Due ${preview['due_day']}", colors),
            ],
            if (preview case {'old': final Map old, 'new': final Map proposed})
              ..._previousValues(
                old,
                proposed,
                colors,
                dateAssumed:
                    preview['assumed'] is List &&
                    (preview['assumed'] as List).contains('at') &&
                    _dateLabel(preview['at']) != null,
              ),
            if (action.toolName?.contains('upcoming') == true)
              for (final line in _upcomingPreview(preview))
                _muted(line, colors),
            if (preview
                case {'effects': final List effects, 'after': final Map after}
                when effects.isNotEmpty)
              _ScheduleEffects(effects, after),
            if (preview case {'scope_name': final String scope})
              _muted(
                [
                  scope,
                  if (preview['currency'] case final String currency) currency,
                ].join(', '),
                colors,
              ),
            if (preview['limit'] case final Map proposed)
              _financialLine('New limit', proposed, colors),
            if (preview['old_limit'] case {'formatted': final String amount})
              _muted(
                (preview['old_limit'] as Map)['currency'] == preview['currency']
                    ? 'Previous limit $amount'
                    : "Previous limit ${_limitLabel(preview['old_limit'])}",
                colors,
              ),
            if (preview.containsKey('scope_name') &&
                preview['old_limit'] == null)
              _muted('No previous limit', colors),
            for (final line in assumptions) _muted(line, colors),
            if (action.toolName == 'delete_category') ...[
              if (preview['move_to_category_name'] case final String name)
                _muted('Move entries to $name', colors)
              else if (count == 0)
                _muted('No entries will be removed.', colors),
              if (preview['has_budget_history'] == true) ...[
                _muted(
                  '${preview['category_name']} limit: ${_limitLabel(preview['source_limit'])}',
                  colors,
                ),
                _muted(
                  'This also deletes the budget limit history for ${preview['category_name']}.',
                  colors,
                ),
              ],
              if (preview['move_to_category_name'] case final String name)
                _muted(
                  preview['destination_limit'] == null
                      ? '$name has no current limit.'
                      : '$name keeps its existing limit of ${_limitLabel(preview['destination_limit'])}.',
                  colors,
                ),
            ] else if (preview['warning'] case final String warning)
              _muted(warning, colors),
          ],
        ],
        actions: [
          if (pending) ...[
            _plain(
              'Cancel',
              colors,
              busy
                  ? null
                  : () {
                      if (entryTool) widget.onTransactionAction?.call();
                      loop.cancel(action.id);
                    },
              muted: true,
            ),
            if (visibleReceipt != null && receipt != null)
              _plain(
                'Edit',
                colors,
                busy
                    ? null
                    : () => _editProposal(context, ref, preview, receipt),
              ),
            _filled(
              confirmLabel ?? 'Confirm',
              colors,
              busy
                  ? null
                  : entryTool
                  ? _confirm
                  : () => loop.confirm(action.id),
              destructive: destructive,
            ),
          ],
          if (snapshot != null)
            _plain(
              _restoring ? 'Restoring…' : 'Restore',
              colors,
              busy || _restoring || loop.needsCheck
                  ? null
                  : () => _restore(action.id, generationOf(result)),
            ),
          if (id != null && live != null) ...[
            if (_addTools.contains(action.toolName))
              _plain(
                'Undo',
                colors,
                busy
                    ? null
                    : () async {
                        if (loop.busy.value) return;
                        widget.onTransactionAction?.call();
                        await loop.undo(
                          action.id,
                          generation: generationOf(result),
                        );
                      },
              ),
            _plain(
              'Edit',
              colors,
              busy
                  ? null
                  : () {
                      widget.onTransactionAction?.call();
                      context.push<int>('/entry?edit=$id');
                    },
            ),
          ],
        ],
      ),
    );
  }

  Widget _blockedAccount(
    AppColors colors,
    Map<String, Object?> preview,
    Map<String, Object?> result,
  ) {
    final source = preview['account_id'] as int?;
    return _card(
      colors,
      status: _status(colors, action.createdAt, 'Deletion blocked'),
      body: [Text(_failureText(result))],
      actions: [
        if (source != null) ...[
          _filled(
            'Move Upcoming',
            colors,
            widget.busy ? null : () => _pickDestination(source),
          ),
          _plain('Review items', colors, () => _reviewItems(source)),
          _plain(
            'Archive account',
            colors,
            widget.busy ? null : () => _propose('archive_account', source),
          ),
        ],
      ],
    );
  }

  Widget _accountMove(
    AppColors colors,
    Map<String, Object?> preview,
    Map<String, Object?> result,
  ) {
    final source = preview['account_id'] as int?;
    final pending = action.status == 'pending';
    final confirmed = action.status == 'confirmed';
    return _card(
      colors,
      status: _status(
        colors,
        action.createdAt,
        pending
            ? (_confirming ? 'Confirming…' : 'Needs your OK')
            : confirmed
            ? 'Upcoming moved'
            : action.status == 'failed'
            ? _failureText(result)
            : 'Cancelled',
        check: confirmed,
      ),
      body: [
        Text(
          publicAssistantText(preview['summary'] as String? ?? 'Move Upcoming'),
        ),
        if (pending) ...[
          const Text('Active schedules'),
          ..._moveRows(preview['schedules'], colors, schedule: true),
          const Text('Pending items'),
          ..._moveRows(preview['pending'], colors),
          _muted(
            'This changes where the items are posted. Account balances stay the same.',
            colors,
          ),
        ],
      ],
      actions: [
        if (pending) ...[
          _plain(
            'Cancel',
            colors,
            widget.busy
                ? null
                : () => ref.read(agentLoopProvider).cancel(action.id),
          ),
          _filled('Confirm move', colors, widget.busy ? null : _confirm),
        ],
        if (confirmed && source != null) ...[
          _plain(
            'Archive account',
            colors,
            widget.busy ? null : () => _propose('archive_account', source),
          ),
          _filled(
            'Review deletion',
            colors,
            widget.busy ? null : () => _propose('delete_account', source),
          ),
        ],
        if (source != null && result['code'] == 'invalid_move_destination')
          _plain(
            'Choose another account',
            colors,
            widget.busy ? null : () => _pickDestination(source),
          ),
      ],
    );
  }

  Iterable<Widget> _moveRows(
    Object? rows,
    AppColors colors, {
    bool schedule = false,
  }) sync* {
    if (rows is! List || rows.isEmpty) {
      yield _muted('None', colors);
      return;
    }
    for (final row in rows.whereType<Map>()) {
      final note = row['note'] as String?;
      final label = note == null || note.isEmpty
          ? (row['kind'] == 'income' ? 'Expected income' : 'Expense')
          : note;
      final amount = _formatPreviewMoney(row['amount']);
      final date = schedule ? row['next_due_day'] : row['due_day'];
      final recurrence = schedule && row['repeat'] != 'none'
          ? ', ${row['repeat']}'
          : '';
      yield _muted(
        '$label, $amount, ${schedule ? 'next due' : 'due'} $date$recurrence',
        colors,
      );
    }
  }

  Future<void> _propose(String tool, int source, {int? destination}) async {
    widget.onTransactionAction?.call();
    final error = await ref
        .read(agentLoopProvider)
        .proposeAccountFollowup(
          action.turnId,
          tool,
          source,
          destinationId: destination,
        );
    if (mounted && error != null) _accountActionError(error.message);
  }

  Future<void> _pickDestination(int source) async {
    try {
      final account = await ref
          .read(accountServiceProvider)
          .validateAccount(source);
      final db = ref.read(databaseProvider);
      final accounts = (await db.select(db.accounts).get())
          .where(
            (row) =>
                row.id != source &&
                !row.archived &&
                row.currency == account.currency,
          )
          .toList();
      if (!mounted) return;
      final colors = Theme.of(context).extension<AppColors>()!;
      final selected = await showModalBottomSheet<int>(
        context: context,
        useSafeArea: true,
        backgroundColor: colors.surface,
        builder: (sheet) => ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(18),
          children: [
            Text(
              'Move Upcoming to',
              style: Theme.of(sheet).textTheme.titleLarge,
            ),
            if (accounts.isEmpty)
              const ListTile(title: Text('No eligible accounts')),
            for (final row in accounts)
              ListTile(
                title: Text(row.name),
                subtitle: Text(row.currency),
                onTap: () => Navigator.pop(sheet, row.id),
              ),
          ],
        ),
      );
      if (selected != null && mounted) {
        await _propose(
          'move_upcoming_account_links',
          source,
          destination: selected,
        );
      }
    } on LedgerException catch (error) {
      if (mounted) _accountActionError(error.message);
    }
  }

  Future<void> _reviewItems(int source) async {
    final links = await ref
        .read(deletionServiceProvider)
        .upcomingAccountLinks(source);
    if (mounted) await showUpcomingAccountReview(context, links);
  }

  void _accountActionError(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));

  Widget _answer(AppColors colors) {
    final result = _decode(action.resultJson);
    final available = _decodeMoney(result['available']);
    final purchase = _decodeMoney(result['purchase']);
    final partial = result['partial'] == true;
    // Legacy partial cards can contain a number calculated with excluded money.
    final after = partial ? null : _decodeMoney(result['available_after']);
    final excludedAccounts =
        (result['excluded_accounts'] as List?)?.length ?? 0;
    final excludedBills = (result['excluded_bills'] as List?)?.length ?? 0;
    final missingPurchase = result['purchase_rate_missing'] == true;
    final through = DateTime.tryParse(result['through'] as String? ?? '');
    final knownBalance = _decodeMoney(result['known_balance']);
    final knownDue = _decodeMoney(result['known_due']);
    final note = [
      if (result['note'] case final String note) note,
      if (excludedAccounts + excludedBills > 0)
        _missingRates(excludedAccounts, excludedBills),
      if (missingPurchase) 'Exchange rate missing for the purchase.',
      if (partial && excludedAccounts + excludedBills == 0 && !missingPurchase)
        'Some exchange rates are missing.',
    ].join(' ');
    final rows = <(String, Money)>[
      if (knownBalance != null)
        (excludedAccounts == 0 ? 'Balance' : 'Known balance', knownBalance),
      if (knownDue != null)
        (excludedBills == 0 ? 'Bills due' : 'Known bills due', knownDue),
      if (available != null)
        (
          through != null
              ? 'Available until ${DateFormat('d MMM').format(through)}'
              : partial
              ? 'Known balance'
              : 'Available now',
          available,
        ),
      if (purchase != null) (result['item'] as String? ?? 'Purchase', purchase),
      if (after != null)
        (
          after.minor < 0 ? 'Short by' : 'Left after',
          Money(after.minor.abs(), after.currency),
        ),
    ];
    return _card(
      colors,
      body: [
        for (final (index, row) in rows.indexed) ...[
          if (index > 0) Divider(height: 1, thickness: .7, color: colors.rule),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Expanded(child: _muted(row.$1, colors)),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: AmountText(
                      row.$2,
                      size: row.$1 == 'Short by' || row.$1 == 'Left after'
                          ? 24
                          : 18,
                      hero: false,
                      weight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (note.isNotEmpty) _muted(note, colors, size: 12.5),
      ],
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
    widget.onTransactionAction?.call();
    final entryId = preview['entry_id'];
    final args = preview['arguments'];
    final rate = args is Map ? args['rate'] : null;
    final target = entryId is int ? entryId : null;
    final original = preview['original_record'] as Map<String, Object?>?;
    var latest = false;
    try {
      await loop.checkEditor(action.id, target, original);
    } on LedgerException catch (e) {
      if (!context.mounted) return;
      if (e.code != 'conflict') {
        showDeletionFeedback(context, e.message);
        return;
      }
      latest = await reviewEntryConflict(context, opening: true);
      if (!latest) return;
    } catch (_) {
      if (context.mounted) {
        showDeletionFeedback(context, 'Couldn’t check this entry. Try again.');
      }
      return;
    }
    if (!context.mounted) return;
    await context.push<BudgetSaveResult<int>>(
      entryId is int
          ? '/entry?edit=$entryId&budget_result=true'
          : '/entry?budget_result=true',
      extra: EntryDraft(
        proposalId: action.id,
        original: original,
        loadLatest: latest,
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
  }
}

class _ChatErrorCard extends ConsumerStatefulWidget {
  const _ChatErrorCard({
    required this.action,
    required this.userText,
    required this.newest,
    required this.busy,
  });

  final ChatAction action;
  final String? userText;
  final bool newest, busy;

  @override
  ConsumerState<_ChatErrorCard> createState() => _ChatErrorCardState();
}

class _ChatErrorCardState extends ConsumerState<_ChatErrorCard> {
  bool _showDetails = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final result = _decode(widget.action.resultJson);
    final stored = result['kind'];
    final toolFailed = stored == 'tool_failed';
    final kind =
        LlmErrorKind.values.asNameMap()[stored] ?? LlmErrorKind.badResponse;
    final settings = {
      LlmErrorKind.noApiKey,
      LlmErrorKind.unauthorized,
      LlmErrorKind.quotaExceeded,
    }.contains(kind);
    final detail = publicAssistantText(result['detail'] as String? ?? '');
    final hasDetail = detail.isNotEmpty;
    final meta = switch (kind) {
      LlmErrorKind.network ||
      LlmErrorKind.timeout => 'Check your internet. Your message is kept.',
      LlmErrorKind.noApiKey || LlmErrorKind.unauthorized =>
        'Check your assistant settings. Your message is kept.',
      LlmErrorKind.quotaExceeded =>
        'Check your account with your provider. Your message is kept.',
      _ => 'Your message is kept.',
    };
    return _card(
      colors,
      status: _status(
        colors,
        widget.action.createdAt,
        toolFailed ? 'Action failed' : 'Reply interrupted',
        dot: colors.warning,
      ),
      body: [
        _mainRow(
          colors,
          icon: PhosphorIconsDuotone.warning,
          iconColor: colors.warning,
          title: toolFailed
              ? "Couldn't complete the action."
              : llmErrorText(kind),
          meta: meta,
        ),
        if (result['rejected'] case final String rejected)
          _muted(publicAssistantText(rejected), colors),
        if (hasDetail && _showDetails)
          DecoratedBox(
            decoration: BoxDecoration(
              color: colors.ground,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: _muted(detail, colors, size: 12.5),
            ),
          ),
      ],
      actions: [
        if (hasDetail)
          _plain(
            _showDetails ? 'Hide details' : 'Show details',
            colors,
            () => setState(() => _showDetails = !_showDetails),
            muted: true,
          ),
        _plain(
          'Add manually',
          colors,
          widget.busy
              ? null
              : () => context.push<int>(
                  '/entry',
                  extra: EntryDraft(kind: 'expense', note: widget.userText),
                ),
        ),
        if (settings)
          _filled(
            'Open settings',
            colors,
            widget.busy ? null : () => context.push('/assistant-settings'),
          )
        else if (widget.newest && widget.userText != null)
          _filled(
            'Try again',
            colors,
            widget.busy
                ? null
                : () => ref.read(agentLoopProvider).retry(widget.action.turnId),
          ),
      ],
    );
  }
}

Widget _card(
  AppColors colors, {
  Widget? status,
  required List<Widget> body,
  List<Widget> actions = const [],
}) => DecoratedBox(
  decoration: BoxDecoration(
    color: colors.surface,
    border: Border.all(color: colors.rule, width: .7),
    borderRadius: BorderRadius.circular(14),
  ),
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [?status, ...body],
        ),
      ),
      if (actions.isNotEmpty)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: colors.rule, width: .7)),
          ),
          child: Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 2,
            children: actions,
          ),
        ),
    ],
  ),
);

Widget _status(
  AppColors colors,
  DateTime at,
  String text, {
  bool check = false,
  DateTime? transactionDate,
  Color? dot,
}) => Row(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    if (check)
      Padding(
        padding: const EdgeInsets.only(right: 5, top: 1),
        child: PhosphorIcon(
          PhosphorIconsRegular.check,
          size: 14,
          color: colors.gain,
        ),
      ),
    if (dot != null)
      Container(
        margin: const EdgeInsets.only(right: 6, top: 6),
        width: 7,
        height: 7,
        decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
      ),
    Expanded(child: _muted(text, colors, size: 12.5)),
    const SizedBox(width: 8),
    if (transactionDate == null)
      _muted(DateFormat('HH:mm').format(at.toLocal()), colors, size: 12.5)
    else
      Flexible(
        child: _muted(
          DateFormat('d MMM y, HH:mm').format(transactionDate.toLocal()),
          colors,
          size: 12.5,
        ),
      ),
  ],
);

Widget _mainRow(
  AppColors colors, {
  required IconData icon,
  required Color iconColor,
  required String title,
  String? meta,
  Widget? amount,
  bool struck = false,
}) => Row(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    PhosphorIcon(
      icon,
      size: 24,
      color: iconColor,
      duotoneSecondaryColor: iconColor,
      duotoneSecondaryOpacity: .2,
    ),
    const SizedBox(width: 10),
    Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              color: colors.ink,
              fontSize: 16,
              fontWeight: FontWeight.w500,
              fontVariations: const [FontVariation('wght', 500)],
              decoration: struck ? TextDecoration.lineThrough : null,
            ),
          ),
          if (meta != null && meta.isNotEmpty) _muted(meta, colors),
        ],
      ),
    ),
    if (amount != null) ...[const SizedBox(width: 8), Flexible(child: amount)],
  ],
);

Widget _deleteDetails(_Receipt receipt, AppColors colors) {
  final amount = receipt.amount;
  final debit = receipt.kind != 'income';
  Widget side(String? account, Money value) => Wrap(
    spacing: 8,
    children: [
      Text(account ?? 'Account'),
      Text(
        '${formatMoney(value, signed: true)} ${value.currency}',
        style: amountNumberStyle(colors.ink, 16),
      ),
    ],
  );
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _mainRow(
        colors,
        icon: PhosphorIconsDuotone.trash,
        iconColor: colors.warning,
        title: receipt.kind == 'transfer'
            ? 'Transfer'
            : '${receipt.kind == 'income' ? 'Income' : 'Expense'}, ${receipt.category ?? 'Uncategorized'}',
        meta: receipt.at == null
            ? null
            : DateFormat('d MMM y, HH:mm').format(receipt.at!.toLocal()),
      ),
      side(
        receipt.account,
        debit ? Money(-amount.minor, amount.currency) : amount,
      ),
      if (receipt.received case final received?)
        side(receipt.destination, received),
      if (receipt.note case final String note when note.trim().isNotEmpty)
        _muted(note, colors),
    ],
  );
}

Widget _receiptHeader(_Receipt receipt, AppColors colors, bool struck) {
  final transfer = receipt.kind == 'transfer';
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
      if (receipt.category != title) ?receipt.category,
      ?receipt.account,
    ],
  ].join(', ');
  final amount = receipt.kind == 'expense'
      ? Money(-receipt.amount.minor, receipt.amount.currency)
      : receipt.amount;
  final strike = struck ? TextDecoration.lineThrough : null;
  return _mainRow(
    colors,
    icon: transfer
        ? PhosphorIconsDuotone.arrowsLeftRight
        : receipt.iconKey == null
        ? PhosphorIconsDuotone.receipt
        : categoryIcon(receipt.iconKey!),
    iconColor: colors.muted,
    title: title,
    meta: details,
    struck: struck,
    amount: Align(
      alignment: Alignment.centerRight,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: AmountText(
              amount,
              size: 24,
              hero: false,
              decimalSize: 15,
              weight: FontWeight.w600,
              decoration: strike,
            ),
          ),
          if (receipt.received case final received?)
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                'received ${formatMoney(received)}',
                style: amountNumberStyle(
                  colors.muted,
                  14,
                ).copyWith(decoration: strike),
              ),
            ),
        ],
      ),
    ),
  );
}

Iterable<Widget> _previousValues(
  Map old,
  Map proposed,
  AppColors colors, {
  required bool dateAssumed,
}) sync* {
  for (final field in ['amount', 'received']) {
    final value = old[field];
    final next = proposed[field];
    if (value is Map &&
        (next is! Map ||
            value['minor'] != next['minor'] ||
            value['currency'] != next['currency'])) {
      yield _financialLine(
        field == 'amount' ? 'Previous amount' : 'Previously received',
        value,
        colors,
      );
    }
  }
  for (final field in {
    'kind': 'Kind',
    'account_name': 'Account',
    'to_account_name': 'Destination',
    'category_name': 'Category',
    if (!dateAssumed) 'at': 'Date',
    'note': 'Note',
  }.entries) {
    final previous = old[field.key];
    final next = proposed[field.key];
    if (previous == next) continue;
    String label(Object? value) => value == null
        ? 'None'
        : field.key == 'at'
        ? (_dateLabel(value) ?? value.toString())
        : value.toString();
    yield _muted('${field.value}: ${label(previous)} → ${label(next)}', colors);
  }
}

Widget _financialLine(String label, Object? value, AppColors colors) => Wrap(
  spacing: 8,
  children: [
    _muted(label, colors),
    Text(_limitLabel(value), style: amountNumberStyle(colors.ink, 16)),
  ],
);

String _limitLabel(Object? data) => switch (data) {
  {'formatted': final String amount, 'currency': final String code} =>
    '$amount $code',
  _ => 'No current limit',
};

Widget _muted(String text, AppColors colors, {double size = 13}) => Text(
  text,
  style: TextStyle(color: colors.muted, fontSize: size),
);

Widget _plain(
  String label,
  AppColors colors,
  VoidCallback? press, {
  bool muted = false,
}) => TextButton(
  style: TextButton.styleFrom(
    foregroundColor: muted ? colors.muted : colors.ink,
    minimumSize: const Size(44, 44),
    textStyle: const TextStyle(fontSize: 14),
  ),
  onPressed: press,
  child: Text(label),
);

Widget _filled(
  String label,
  AppColors colors,
  VoidCallback? press, {
  bool destructive = false,
}) => FilledButton(
  style:
      (destructive
              ? deleteButtonStyle()
              : FilledButton.styleFrom(
                  backgroundColor: colors.brass,
                  foregroundColor: colors.onBrass,
                ))
          .copyWith(
            minimumSize: const WidgetStatePropertyAll(Size(44, 44)),
            textStyle: const WidgetStatePropertyAll(TextStyle(fontSize: 14)),
          ),
  onPressed: press,
  child: Text(label),
);

String _failureText(Map<String, Object?> result) =>
    result['reason'] == 'changed'
    ? 'Changed before you confirmed, see the new version below'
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
      'at' => ('Date', _assumedDate(preview)),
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

String? _assumedDate(Map<String, Object?> preview) {
  final next = _dateLabel(preview['at']);
  if (preview['old'] case {'at': final String old} when next != null) {
    final previous = _dateLabel(old);
    if (previous != null && previous != next) return '$previous → $next';
  }
  return next;
}

String? _dateLabel(Object? value) {
  final date = value is String ? DateTime.tryParse(value) : null;
  return date == null
      ? null
      : DateFormat('d MMM y, HH:mm').format(date.toLocal());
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

  factory _Receipt.fromLive(ChatReceipt live) {
    final entry = live.entry;
    final receivedMinor = entry.toAmountMinor;
    final receivedCurrency = entry.toCurrency;
    return _Receipt(
      kind: entry.kind,
      amount: Money(entry.amountMinor, entry.currency),
      received: receivedMinor == null || receivedCurrency == null
          ? null
          : Money(receivedMinor, receivedCurrency),
      note: entry.note,
      at: entry.occurredAt,
      account: live.account,
      destination: live.destination,
      category: live.category,
      iconKey: live.iconKey,
    );
  }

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
