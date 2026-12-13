import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../app/providers.dart';
import '../../core/money/currency.dart';
import '../../core/money/money.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/add_entry_button.dart';
import '../../ui/widgets/amount_text.dart';
import '../../ui/widgets/category_icons.dart';
import '../../ui/widgets/local_month_observer.dart';
import '../../ui/widgets/page_header.dart';
import '../entry/entry_form_screen.dart';
import '../ledger/ledger_service.dart';
import 'account_edit_sheet.dart';

final _balances = StreamProvider.autoDispose<List<AccountBalance>>(
  (ref) => ref.watch(ledgerServiceProvider).watchBalances(),
);

final _monthly = StreamProvider.autoDispose
    .family<AccountMonth, (int, DateTime)>(
      (ref, key) =>
          ref.watch(ledgerServiceProvider).watchAccountMonth(key.$1, key.$2),
    );

final _categoryIcons = StreamProvider.autoDispose<Map<int, String>>(
  (ref) => ref
      .watch(databaseProvider)
      .select(ref.watch(databaseProvider).categories)
      .watch()
      .map((rows) => {for (final row in rows) row.id: row.iconKey}),
);

class AccountHistoryScreen extends ConsumerStatefulWidget {
  const AccountHistoryScreen({super.key, required this.accountId, this.clock});

  final int accountId;
  final DateTime Function()? clock;

  @override
  ConsumerState<AccountHistoryScreen> createState() =>
      _AccountHistoryScreenState();
}

class _AccountHistoryScreenState extends ConsumerState<AccountHistoryScreen> {
  static const _pageSize = 50;
  final _scroll = ScrollController();
  late final LedgerService _ledger;
  late DateTime _month;
  late final LocalMonthObserver _rollover;
  StreamSubscription<List<EntryRow>>? _subscription;
  List<EntryRow>? _rows;
  int _revision = 0;
  int _limit = _pageSize;
  bool _hasMore = false;
  bool _loadingMore = false;
  bool _refreshing = false;
  bool _rowsFailed = false;
  bool _exitScheduled = false;
  Animation<double>? _arrival;

  DateTime get _now => (widget.clock ?? DateTime.now)().toLocal();
  DateTime get _currentMonth =>
      DateUtils.dateOnly(DateTime(_now.year, _now.month));
  EntryFilter get _filter => EntryFilter(
    accountId: widget.accountId,
    from: _month,
    to: DateTime(_month.year, _month.month + 1),
  );

  @override
  void initState() {
    super.initState();
    _ledger = ref.read(ledgerServiceProvider);
    _month = _currentMonth;
    _rollover = LocalMonthObserver(() => _now, (previous, current) {
      if (_month == previous) _selectMonth(current);
    });
    _scroll.addListener(_maybeLoadMore);
    _watchRows();
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    _rollover.dispose();
    _arrival?.removeStatusListener(_onArrived);
    _scroll.dispose();
    super.dispose();
  }

  void _watchRows() {
    unawaited(_subscription?.cancel());
    final filter = _filter;
    _subscription = _ledger
        .watchEntryRows(filter, limit: _pageSize)
        .listen(
          (firstPage) => unawaited(_refresh(filter, firstPage)),
          onError: (Object error, StackTrace stack) =>
              _reportRowsFailure(++_revision),
        );
  }

  Future<void> _refresh(EntryFilter filter, List<EntryRow> firstPage) async {
    final revision = ++_revision;
    final limit = _limit;
    _refreshing = true;
    try {
      // Reload the loaded prefix in one query so a mutation cannot leave
      // later pages on an old snapshot or shift their offset boundaries.
      final rows = limit == _pageSize
          ? firstPage
          : await _ledger.entryRows(filter, limit: limit);
      if (!mounted || revision != _revision) return;
      setState(() {
        _rows = rows;
        _hasMore = rows.length == limit;
        _rowsFailed = false;
        _loadingMore = false;
        _refreshing = false;
      });
    } catch (_) {
      _reportRowsFailure(revision);
    }
  }

  void _reportRowsFailure(int revision) {
    if (!mounted || revision != _revision) return;
    setState(() {
      _rowsFailed = true;
      _loadingMore = false;
      _refreshing = false;
    });
  }

  void _maybeLoadMore() {
    if (_hasMore &&
        !_loadingMore &&
        !_refreshing &&
        !_rowsFailed &&
        _scroll.position.extentAfter < 300) {
      unawaited(_loadMore());
    }
  }

  Future<void> _loadMore() async {
    final revision = _revision;
    final previous = _rows!;
    final previousLimit = _limit;
    setState(() {
      _loadingMore = true;
      // A refresh that supersedes this read must include the requested page.
      _limit += _pageSize;
    });
    try {
      final next = await _ledger.entryRows(
        _filter,
        limit: _pageSize,
        offset: previous.length,
      );
      if (!mounted || revision != _revision) return;
      setState(() {
        final existingIds = {for (final row in previous) row.transaction.id};
        _rows = [
          ...previous,
          for (final row in next)
            if (existingIds.add(row.transaction.id)) row,
        ];
        _hasMore = next.length == _pageSize;
        _loadingMore = false;
      });
    } catch (_) {
      if (revision == _revision) _limit = previousLimit;
      _reportRowsFailure(revision);
    }
  }

  void _changeMonth(int delta) =>
      _selectMonth(DateTime(_month.year, _month.month + delta));

  void _selectMonth(DateTime month) {
    setState(() {
      _month = month;
      _revision++;
      _limit = _pageSize;
      _rows = null;
      _hasMore = false;
      _loadingMore = false;
      _refreshing = false;
      _rowsFailed = false;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _watchRows();
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/wealth');
    }
  }

  void _onArrived(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    _arrival?.removeStatusListener(_onArrived);
    _arrival = null;
    _leaveMissingAccount();
  }

  void _leaveMissingAccount() {
    if (_exitScheduled || ModalRoute.isCurrentOf(context) != true) return;
    final arrival = ModalRoute.of(context)?.animation;
    if (arrival != null && arrival.status != AnimationStatus.completed) {
      // Let a replaced shell finish leaving before re-entering it.
      if (!identical(_arrival, arrival)) {
        _arrival?.removeStatusListener(_onArrived);
        _arrival = arrival..addStatusListener(_onArrived);
      }
      return;
    }
    _exitScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _exitScheduled = false;
      final accounts = ref.read(_balances).asData?.value;
      if (ModalRoute.isCurrentOf(context) == true &&
          accounts != null &&
          !accounts.any((item) => item.account.id == widget.accountId)) {
        _back();
      }
    });
  }

  void _add() {
    final now = _now;
    final date = _month.isBefore(_currentMonth)
        ? DateTime(_month.year, _month.month + 1, 0, 12)
        : now;
    context.push(
      '/entry?kind=expense',
      extra: EntryDraft(accountId: widget.accountId, date: date),
    );
  }

  void _edit(EntryRow row, {required bool accountArchived}) {
    if (!accountArchived && !row.locked) {
      context.push('/entry?edit=${row.transaction.id}');
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            accountArchived
                ? 'Unarchive this account to edit its entries'
                : 'Unarchive ${row.otherAccountName} to edit this transfer.',
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final balances = ref.watch(_balances);
    final accountBalance = balances.asData?.value
        .where((item) => item.account.id == widget.accountId)
        .firstOrNull;
    if (accountBalance == null) {
      if (balances.hasValue) _leaveMissingAccount();
      return Scaffold(
        appBar: PageHeader(title: const Text('Account history'), onBack: _back),
        body: balances.hasError
            ? const Center(child: Text('Could not load this account.'))
            : null,
      );
    }

    final account = accountBalance.account;
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final muted = theme.textTheme.bodyMedium!.copyWith(color: colors.muted);
    final monthly = ref.watch(_monthly((widget.accountId, _month)));
    final iconKeys = ref.watch(_categoryIcons).value ?? const <int, String>{};
    final rows = _rows ?? const <EntryRow>[];
    final today = _now;

    return AddEntryScaffold(
      appBar: PageHeader(
        title: Text(
          account.name,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.headlineSmall!.copyWith(fontSize: 28),
        ),
        onBack: _back,
        actions: [
          if (!account.archived)
            IconButton(
              tooltip: 'Edit account',
              onPressed: () => AccountEditSheet.show(context, account: account),
              icon: PhosphorIcon(
                PhosphorIconsRegular.pencilSimple,
                color: colors.muted,
              ),
            ),
        ],
      ),
      scrollController: _scroll,
      onAdd: account.archived ? null : _add,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (account.archived) ...[
                  Text('Archived', style: muted),
                  const SizedBox(height: 8),
                ],
                Text('Balance', style: muted),
                AmountText(
                  accountBalance.balance,
                  key: const Key('history-balance'),
                  hero: false,
                  weight: FontWeight.w600,
                ),
                Text('${currencyName(account.currency)} account', style: muted),
                const SizedBox(height: 12),
                Row(
                  children: [
                    IconButton(
                      tooltip: 'Previous month',
                      onPressed: () => _changeMonth(-1),
                      icon: const PhosphorIcon(
                        PhosphorIconsRegular.caretLeft,
                        size: 18,
                      ),
                    ),
                    Expanded(
                      child: Text(
                        DateFormat('MMMM y').format(_month),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Next month',
                      onPressed: _month.isBefore(_currentMonth)
                          ? () => _changeMonth(1)
                          : null,
                      icon: const PhosphorIcon(
                        PhosphorIconsRegular.caretRight,
                        size: 18,
                      ),
                    ),
                  ],
                ),
                if (monthly.value case final totals?)
                  Row(
                    children: [
                      Expanded(
                        child: _totalCard(
                          'Money in',
                          totals.moneyIn,
                          colors.gain,
                          const Key('history-money-in'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _totalCard(
                          'Money out',
                          Money(
                            -totals.moneyOut.minor,
                            totals.moneyOut.currency,
                          ),
                          colors.warning,
                          const Key('history-money-out'),
                        ),
                      ),
                    ],
                  )
                else if (monthly.hasError)
                  Text('Could not load monthly totals.', style: muted),
                if (_rowsFailed)
                  TextButton(
                    onPressed: _watchRows,
                    child: const Text('Could not load entries. Retry'),
                  )
                else if (_rows != null && rows.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    child: Text('No entries this month.', style: muted),
                  ),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 18),
          sliver: SliverList.builder(
            itemCount: rows.length,
            itemBuilder: (context, index) {
              final row = rows[index];
              final day = row.transaction.occurredAt.toLocal();
              final startsDay =
                  index == 0 ||
                  !DateUtils.isSameDay(
                    rows[index - 1].transaction.occurredAt.toLocal(),
                    day,
                  );
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (startsDay)
                    Padding(
                      padding: const EdgeInsets.only(top: 16, bottom: 3),
                      child: Text(_dayLabel(day, today), style: muted),
                    ),
                  _entryTile(row, iconKeys, archived: account.archived),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _totalCard(String label, Money amount, Color color, Key key) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.rule, width: .7),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: theme.textTheme.bodySmall!.copyWith(color: colors.muted),
            ),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: AmountText(
                amount,
                key: key,
                size: 20,
                decimalSize: 14,
                signed: true,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _entryTile(
    EntryRow row,
    Map<int, String> iconKeys, {
    required bool archived,
  }) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final transfer = row.transaction.kind == 'transfer';
    final note = row.transaction.note?.trim();
    final title = transfer
        ? 'Transfer'
        : (note != null && note.isNotEmpty
              ? note
              : row.categoryName ?? 'Entry');
    final outgoing = row.direction == EntryDirection.out;
    final meta = transfer
        ? '${outgoing ? 'To' : 'From'} ${row.otherAccountName ?? 'account'}'
        : (row.categoryName == title ? null : row.categoryName);
    final amount = outgoing
        ? Money(-row.amount.minor, row.amount.currency)
        : row.amount;

    return Column(
      children: [
        InkWell(
          key: ValueKey('history-entry-${row.transaction.id}'),
          onTap: () => _edit(row, accountArchived: archived),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(
              children: [
                PhosphorIcon(
                  transfer
                      ? PhosphorIconsDuotone.arrowsLeftRight
                      : categoryIcon(
                          iconKeys[row.transaction.categoryId] ?? 'tag',
                        ),
                  size: 24,
                  color: colors.muted,
                  duotoneSecondaryColor: colors.muted,
                  duotoneSecondaryOpacity: .2,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: theme.textTheme.titleSmall),
                      if (meta != null)
                        Text(
                          meta,
                          style: theme.textTheme.bodySmall!.copyWith(
                            color: colors.muted,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: AmountText(
                        amount,
                        size: 16,
                        decimalSize: 11,
                        signed: true,
                        color: outgoing ? colors.warning : colors.gain,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Divider(color: colors.rule, height: .7, thickness: .7),
      ],
    );
  }
}

String _dayLabel(DateTime day, DateTime today) {
  if (DateUtils.isSameDay(day, today)) return 'Today';
  final yesterday = DateTime(today.year, today.month, today.day - 1);
  if (DateUtils.isSameDay(day, yesterday)) return 'Yesterday';
  return DateFormat('EEE d MMM').format(day);
}
