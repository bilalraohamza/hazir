import 'dart:async';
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
import '../../upcoming/affordability_service.dart';
import '../llm/llm_client.dart';
import '../llm/llm_errors.dart';
import 'chat_repository.dart';

/// A separate subscription keeps balance updates independent of Chat turns.
class ChatAffordabilityHeader extends ConsumerStatefulWidget {
  const ChatAffordabilityHeader({super.key});

  @override
  ConsumerState<ChatAffordabilityHeader> createState() =>
      _ChatAffordabilityHeaderState();
}

class _ChatAffordabilityHeaderState
    extends ConsumerState<ChatAffordabilityHeader>
    with WidgetsBindingObserver {
  Timer? _midnight;

  DateTime get _now => ref.read(upcomingClockProvider)().toLocal();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scheduleMidnight();
  }

  void _scheduleMidnight() {
    _midnight?.cancel();
    final now = _now;
    final next = DateTime(now.year, now.month, now.day + 1);
    _midnight = Timer(next.difference(now), _refresh);
  }

  void _refresh() {
    ref.invalidate(affordabilitySummaryProvider);
    _scheduleMidnight();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _midnight?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final value = ref.watch(affordabilitySummaryProvider);
    final colors = Theme.of(context).extension<AppColors>()!;
    final now = _now;
    final current = value.hasError ? null : value.value;
    final summary = DateUtils.isSameDay(current?.day, now) ? current : null;
    final date = Text(DateFormat('EEE d MMM').format(now));
    final balance = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          summary?.excludedAccounts.isNotEmpty == true
              ? 'Known balance'
              : 'Balance',
        ),
        const SizedBox(width: 6),
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: summary == null
                ? const Text('…')
                : _headerAmount(summary.knownBalance),
          ),
        ),
      ],
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.ground,
        border: Border(bottom: BorderSide(color: colors.rule, width: .7)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 4, 18, 4),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final scaler = MediaQuery.textScalerOf(context);
            final compact = constraints.maxWidth < scaler.scale(15) * 22;
            final style = DefaultTextStyle.of(context).style.copyWith(
              color: colors.ink,
              fontSize: compact ? 14 : 16,
              height: 1.15,
            );
            final statusHeight = _statusHeight(
              context,
              constraints.maxWidth,
              style,
              colors,
            );
            final balanceSlot = SizedBox(
              height: scaler.scale(22),
              child: Align(
                alignment: compact
                    ? AlignmentDirectional.centerStart
                    : AlignmentDirectional.centerEnd,
                child: balance,
              ),
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DefaultTextStyle.merge(
                  style: TextStyle(color: colors.muted, fontSize: 12),
                  child: compact
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [date, balanceSlot],
                        )
                      : Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            date,
                            const SizedBox(width: 12),
                            Flexible(child: balanceSlot),
                          ],
                        ),
                ),
                const SizedBox(height: 4),
                SizedBox(
                  height: statusHeight,
                  child: Align(
                    alignment: AlignmentDirectional.topStart,
                    child: Text.rich(
                      _headline(summary, value.hasError, colors),
                      style: style,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  // Reserve enough space for wrapped status copy before the result arrives.
  static double _statusHeight(
    BuildContext context,
    double width,
    TextStyle style,
    AppColors colors,
  ) {
    final painter = TextPainter(
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: Directionality.of(context),
    );
    var height = 0.0;
    for (final copy in [
      _unavailable('Missing account and bill rates.', colors),
      _unavailable('Could not load the totals.', colors),
      const TextSpan(text: 'You can spend ¥1,000,000.00 until 31 Dec'),
    ]) {
      painter.text = TextSpan(style: style, children: [copy]);
      painter.layout(maxWidth: width);
      if (painter.height > height) height = painter.height;
    }
    painter.dispose();
    return height + 4;
  }

  static TextSpan _unavailable(String reason, AppColors colors) => TextSpan(
    children: [
      const TextSpan(text: 'Month-end amount unavailable\n'),
      TextSpan(
        text: reason,
        style: TextStyle(color: colors.muted, fontSize: 12),
      ),
    ],
  );

  static AmountText _headerAmount(Money value) =>
      AmountText(value, size: 16, decimalSize: 14, hero: false);

  static TextSpan _headline(
    AffordabilitySummary? summary,
    bool hasError,
    AppColors colors,
  ) {
    if (summary == null) {
      return hasError
          ? _unavailable('Could not load the totals.', colors)
          : const TextSpan(text: 'Calculating month-end amount…');
    }
    final available = summary.available;
    if (available == null) {
      final accounts = summary.excludedAccounts.length;
      final bills = summary.excludedBills.length;
      final reason = accounts > 0 && bills > 0
          ? 'Missing account and bill rates.'
          : accounts > 1
          ? 'Missing account rates.'
          : bills > 1
          ? 'Missing bill rates.'
          : accounts == 1
          ? 'Rate missing for 1 account.'
          : 'Rate missing for 1 bill.';
      return _unavailable(reason, colors);
    }
    final short = available.isNegative;
    final through = DateFormat('d MMM').format(summary.through);
    return TextSpan(
      children: [
        TextSpan(text: short ? 'Short by ' : 'You can spend '),
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          // WidgetSpan already applies the ambient text scale to its child.
          child: MediaQuery.withNoTextScaling(
            child: _headerAmount(
              Money(available.minor.abs(), available.currency),
            ),
          ),
        ),
        TextSpan(text: short ? ' through $through' : ' until $through'),
      ],
    );
  }
}

String _missingRates(int accounts, int bills) {
  final excluded = [
    if (accounts > 0) '$accounts ${accounts == 1 ? 'account' : 'accounts'}',
    if (bills > 0) '$bills ${bills == 1 ? 'bill' : 'bills'}',
  ];
  return 'Exchange rates missing for ${excluded.join(' and ')}.';
}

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

class ChatActionCard extends ConsumerStatefulWidget {
  const ChatActionCard({
    super.key,
    required this.action,
    required this.userText,
    required this.newest,
    required this.busy,
    this.onTransactionAction,
  });

  final ChatAction action;
  final String? userText;
  final bool newest, busy;
  final VoidCallback? onTransactionAction;

  @override
  ConsumerState<ChatActionCard> createState() => _ChatActionCardState();
}

class _ChatActionCardState extends ConsumerState<ChatActionCard> {
  bool _confirming = false;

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
    final completed = action.status == 'saved' || action.status == 'confirmed';
    final entryTool =
        _addTools.contains(action.toolName) || action.toolName == 'edit_entry';
    final categoryId = preview['category_id'];
    final iconKey = entryTool && categoryId is int
        ? ref.watch(_categoryIconProvider(categoryId)).value
        : null;
    final receipt = _Receipt.fromPreview(preview, iconKey: iconKey);
    final id = action.transactionId;
    final liveReceipt = entryTool && completed && id != null
        ? ref.watch(_receiptProvider(id))
        : null;
    final live = liveReceipt?.value;
    final deleted = live != null && live.receipt == null;
    final struck = deleted || action.status == 'undone';
    final confirmLabel = preview['confirm_label'] as String?;
    final destructive = confirmLabel != null;
    final assumptions = _assumptionLines(preview).toList();
    final visibleReceipt = entryTool && !destructive
        ? live?.receipt ?? receipt
        : null;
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
      _ when completed && (!entryTool || action.toolName == 'edit_entry') =>
        'Done',
      'confirmed' => 'Confirmed',
      _ => 'Saved',
    };
    final summary = preview['summary'] as String? ?? 'Entry';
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
          dot: pending ? (destructive ? colors.warning : colors.brass) : null,
        ),
        body: [
          if (visibleReceipt != null)
            _receiptHeader(visibleReceipt, colors, struck)
          else
            _mainRow(
              colors,
              icon: destructive ? PhosphorIconsDuotone.trash : icon,
              iconColor: destructive ? colors.warning : colors.muted,
              title: destructive && entity != 'Entry'
                  ? '$summary ${entity.toLowerCase()}'
                  : summary,
              meta: destructive && count is int
                  ? '$entity, $count ${count == 1 ? 'entry' : 'entries'}'
                  : null,
            ),
          if (preview['old_opening_balance'] case {
            'formatted': final String old,
          })
            if (preview['new_opening_balance'] case {
              'formatted': final String updated,
            })
              _muted('Opening balance: $old to $updated', colors),
          if (pending) ...[
            for (final line in assumptions) _muted(line, colors),
            if (preview['warning'] case final String warning)
              _muted(warning, colors),
            if (preview['move_to_category_name'] case final String name)
              _muted('Move entries to $name', colors),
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
          // Keep the new footer in place while the live receipt loads.
          if (completed &&
              id != null &&
              (live?.receipt != null || liveReceipt?.isLoading == true)) ...[
            if (_addTools.contains(action.toolName))
              _plain(
                'Undo',
                colors,
                busy || live?.receipt == null
                    ? null
                    : () async {
                        if (loop.busy.value) return;
                        widget.onTransactionAction?.call();
                        final undone = await loop.undo(action.id);
                        if (!undone && context.mounted) {
                          showDeletionFeedback(
                            context,
                            'This entry was already removed.',
                          );
                        }
                      },
              ),
            _plain(
              'Edit',
              colors,
              busy || live?.receipt == null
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
    final detail = result['detail'] as String?;
    final hasDetail = detail != null && detail.isNotEmpty;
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
        'Not sent',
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
    _muted(DateFormat('HH:mm').format(at.toLocal()), colors, size: 12.5),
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
