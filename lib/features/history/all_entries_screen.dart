import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../app/providers.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/add_entry_button.dart';
import '../../ui/widgets/amount_text.dart';
import '../../ui/widgets/brass_toggle.dart';
import '../../ui/widgets/category_icons.dart';
import '../../ui/widgets/page_header.dart';
import '../entry/entry_form_screen.dart';
import '../ledger/ledger_service.dart';
import '../settings/accounts_screen.dart' show settingsAccountsProvider;
import '../settings/categories_screen.dart' show settingsCategoriesProvider;
import 'entry_filter_sheet.dart';

final _totals = StreamProvider.autoDispose.family<EntryTotals, EntryFilter>(
  (ref, filter) => ref.watch(ledgerServiceProvider).watchEntryTotals(filter),
);

final _distinct = StreamProvider.autoDispose
    .family<({int accounts, int categories}), EntryFilter>(
      (ref, filter) =>
          ref.watch(ledgerServiceProvider).watchEntryDistinct(filter),
    );

class AllEntriesScreen extends ConsumerStatefulWidget {
  const AllEntriesScreen({super.key, this.initialMonth});

  final DateTime? initialMonth;

  @override
  ConsumerState<AllEntriesScreen> createState() => _AllEntriesScreenState();
}

class _AllEntriesScreenState extends ConsumerState<AllEntriesScreen> {
  static const _pageSize = 50;
  final _scroll = ScrollController();
  final _search = TextEditingController();
  late final LedgerService _ledger;
  late EntryFilter _filter;
  StreamSubscription<List<EntryRow>>? _subscription;
  Timer? _searchTimer;
  List<EntryRow>? _rows;
  int _revision = 0;
  int _limit = _pageSize;
  bool _hasMore = false;
  bool _loadingMore = false;
  bool _refreshing = false;
  bool _rowsFailed = false;

  @override
  void initState() {
    super.initState();
    _ledger = ref.read(ledgerServiceProvider);
    _filter = _withMonth(const EntryFilter(), widget.initialMonth);
    _scroll.addListener(_maybeLoadMore);
    _watchRows();
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    _searchTimer?.cancel();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  EntryFilter _withMonth(EntryFilter filter, DateTime? month) =>
      filter.copyWith(
        from: month == null ? null : DateTime(month.year, month.month),
        to: month == null ? null : DateTime(month.year, month.month + 1),
      );

  void _apply(EntryFilter filter) {
    if (filter == _filter) return;
    setState(() {
      _filter = filter;
      _revision++;
      _rows = null;
      _limit = _pageSize;
      _hasMore = false;
      _loadingMore = false;
      _refreshing = false;
      _rowsFailed = false;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _watchRows();
  }

  void _clear() {
    _searchTimer?.cancel();
    _search.clear();
    _apply(const EntryFilter());
  }

  EntryFilter get _filterWithSearch => _filter.copyWith(
    noteContains: _search.text.isEmpty ? null : _search.text,
  );

  void _searchChanged(String _) {
    _searchTimer?.cancel();
    _searchTimer = Timer(
      const Duration(milliseconds: 250),
      () => _apply(_filterWithSearch),
    );
  }

  void _watchRows() {
    unawaited(_subscription?.cancel());
    final filter = _filter;
    _subscription = _ledger
        .watchEntryRows(filter, limit: _pageSize)
        .listen(
          (firstPage) => unawaited(_refresh(filter, firstPage)),
          onError: (Object error, StackTrace stack) => _failRows(++_revision),
        );
  }

  Future<void> _refresh(EntryFilter filter, List<EntryRow> firstPage) async {
    final revision = ++_revision;
    final limit = _limit;
    _refreshing = true;
    try {
      // Refresh the complete prefix so an edit cannot shift offset boundaries
      // or leave a loaded or requested page on an older snapshot.
      final rows = limit == _pageSize
          ? firstPage
          : await _ledger.entryRows(filter, limit: limit);
      if (!mounted || revision != _revision) return;
      setState(() {
        _rows = rows;
        _hasMore = rows.length == limit;
        _loadingMore = false;
        _refreshing = false;
        _rowsFailed = false;
      });
    } catch (_) {
      _failRows(revision);
    }
  }

  void _failRows(int revision) {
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
      _limit += _pageSize;
    });
    try {
      final next = await _ledger.entryRows(
        _filter,
        offset: previous.length,
        limit: _pageSize,
      );
      if (!mounted || revision != _revision) return;
      setState(() {
        final ids = {for (final row in previous) row.transaction.id};
        _rows = [
          ...previous,
          ...next.where((row) => ids.add(row.transaction.id)),
        ];
        _hasMore = next.length == _pageSize;
        _loadingMore = false;
      });
    } catch (_) {
      if (revision == _revision) _limit = previousLimit;
      _failRows(revision);
    }
  }

  Future<void> _pickMonth() async {
    final choice = await EntryFilterSheet.chooseMonth(
      context,
      selected: _filter.from,
      now: DateTime.now(),
    );
    if (mounted && choice != null) _apply(_withMonth(_filter, choice.month));
  }

  Future<void> _pickAccount(Iterable<Account> accounts) async {
    // Picking a filter should use the visible search text even during debounce.
    final filter = _filterWithSearch;
    final choice = await EntryFilterSheet.chooseId(
      context,
      title: 'Account',
      clearLabel: 'All accounts',
      options: [
        for (final account in accounts)
          (id: account.id, label: account.name, archived: account.archived),
      ],
      selected: filter.accountId,
      matches: (id) async => (await _ledger.entryRows(
        filter.copyWith(accountId: id),
        limit: 1,
      )).isNotEmpty,
    );
    if (mounted && choice != null) {
      _apply(_filter.copyWith(accountId: choice.id));
    }
  }

  String _categoryLabel(Category category, Iterable<Category> categories) {
    final name = category.name.toLowerCase();
    if (!categories.any(
      (other) => other.id != category.id && other.name.toLowerCase() == name,
    )) {
      return category.name;
    }
    final kind = category.kind == 'income' ? 'Income' : 'Expense';
    return '${category.name} ($kind)';
  }

  Future<void> _pickCategory(Iterable<Category> categories) async {
    final filter = _filterWithSearch;
    final choice = await EntryFilterSheet.chooseId(
      context,
      title: 'Category',
      clearLabel: 'All categories',
      options: [
        for (final category in categories)
          (
            id: category.id,
            label: _categoryLabel(category, categories),
            archived: category.archived,
          ),
      ],
      selected: filter.categoryId,
      matches: (id) async => (await _ledger.entryRows(
        filter.copyWith(categoryId: id),
        limit: 1,
      )).isNotEmpty,
    );
    if (mounted && choice != null) {
      _apply(_filter.copyWith(categoryId: choice.id));
    }
  }

  void _add(Account? account, Category? category) {
    final now = DateTime.now();
    final kind = _filter.kind ?? EntryKind.expense;
    final month = _filter.from;
    final date = month != null && month.isBefore(DateTime(now.year, now.month))
        ? DateTime(month.year, month.month + 1, 0, 12)
        : now;
    context.push(
      '/entry?kind=${kind.name}',
      extra: EntryDraft(
        accountId: account?.id,
        categoryId:
            category != null && !category.archived && category.kind == kind.name
            ? category.id
            : null,
        date: date,
      ),
    );
  }

  void _edit(EntryRow row, Map<int, Account> accounts) {
    final transaction = row.transaction;
    final archived = [
      if (accounts[transaction.accountId] case final account?
          when account.archived)
        account,
      if (accounts[transaction.toAccountId] case final account?
          when account.archived)
        account,
    ];
    if (!row.locked && archived.isEmpty) {
      context.push('/entry?edit=${transaction.id}');
      return;
    }

    final String message;
    if (archived.isEmpty ||
        (archived.length == 1 && archived.single.id == _filter.accountId)) {
      message = 'Unarchive this account to edit its entries';
    } else {
      final names = archived.map((account) => account.name).join(' and ');
      final type = transaction.kind == 'transfer' ? 'transfer' : 'entry';
      message = 'Unarchive $names to edit this $type.';
    }
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final totals = ref.watch(_totals(_filter));
    final distinct = ref.watch(_distinct(_filter)).value;
    final accounts = {
      for (final account
          in ref.watch(settingsAccountsProvider).value ?? <Account>[])
        account.id: account,
    };
    final categories = {
      for (final category
          in ref.watch(settingsCategoriesProvider).value ?? <Category>[])
        category.id: category,
    };
    final account = accounts[_filter.accountId];
    final category = categories[_filter.categoryId];
    final month = _filter.from;
    final rows = _rows ?? const <EntryRow>[];

    final scaffold = AddEntryScaffold(
      appBar: PageHeader(
        title: Text(
          'All entries',
          style: Theme.of(context).textTheme.headlineSmall!
              .copyWith(fontSize: 28),
        ),
        onBack: () {
          if (context.canPop()) {
            context.pop();
          } else {
            context.go('/cashflow');
          }
        },
      ),
      onAdd: account?.archived == true ? null : () => _add(account, category),
      scrollController: _scroll,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _searchField(),
                const SizedBox(height: 10),
                BrassToggle<EntryKind?>(
                  options: const [
                    ('All', null),
                    ('Spending', EntryKind.expense),
                    ('Income', EntryKind.income),
                    ('Transfers', EntryKind.transfer),
                  ],
                  selected: _filter.kind,
                  onChanged: (kind) => _apply(_filter.copyWith(kind: kind)),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    _chip(
                      'month',
                      month == null
                          ? 'All time'
                          : DateFormat.yMMMM().format(month),
                      active: month != null,
                      onPressed: _pickMonth,
                    ),
                    _chip(
                      'account',
                      account?.name ?? 'All accounts',
                      active: _filter.accountId != null,
                      onPressed: () => _pickAccount(accounts.values),
                    ),
                    _chip(
                      'category',
                      category == null
                          ? 'All categories'
                          : _categoryLabel(category, categories.values),
                      active: _filter.categoryId != null,
                      onPressed: () => _pickCategory(categories.values),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (totals.value case final value?)
                  _EntryTotalsCard(value)
                else if (totals.hasError)
                  const Text('Could not load entry totals.'),
                if (_rowsFailed)
                  TextButton(
                    onPressed: _watchRows,
                    child: const Text('Could not load entries. Retry'),
                  )
                else if (_rows != null && rows.isEmpty)
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Column(
                        children: [
                          const Text('No entries match these filters.'),
                          TextButton(
                            onPressed: _clear,
                            child: const Text('Clear filters'),
                          ),
                        ],
                      ),
                    ),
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
                    day,
                    rows[index - 1].transaction.occurredAt.toLocal(),
                  );
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (startsDay)
                    Padding(
                      padding: const EdgeInsets.only(top: 16, bottom: 3),
                      child: Text(_dayLabel(day, now), style: _muted),
                    ),
                  _EntryTile(
                    row: row,
                    iconKey: categories[row.transaction.categoryId]?.iconKey,
                    showAccount:
                        _filter.accountId == null &&
                        (distinct?.accounts ?? 0) > 1,
                    showCategory:
                        _filter.categoryId == null &&
                        (distinct?.categories ?? 0) > 1,
                    onTap: () => _edit(row, accounts),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
    return PopScope<void>(
      canPop: ModalRoute.canPopOf(context) ?? false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !context.canPop()) context.go('/cashflow');
      },
      child: scaffold,
    );
  }

  AppColors get _colors => Theme.of(context).extension<AppColors>()!;
  TextStyle get _muted =>
      Theme.of(context).textTheme.bodySmall!.copyWith(color: _colors.muted);

  Widget _searchField() => TextField(
    key: const Key('entries-search'),
    controller: _search,
    onChanged: _searchChanged,
    textInputAction: TextInputAction.search,
    decoration: InputDecoration(
      hintText: 'Search notes',
      hintStyle: _muted,
      filled: true,
      fillColor: _colors.surface,
      prefixIcon: PhosphorIcon(
        PhosphorIconsRegular.magnifyingGlass,
        color: _colors.muted,
        size: 18,
      ),
      isDense: true,
      border: _searchBorder(_colors.rule),
      enabledBorder: _searchBorder(_colors.rule),
      focusedBorder: _searchBorder(_colors.muted),
    ),
  );

  OutlineInputBorder _searchBorder(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(22),
    borderSide: BorderSide(color: color, width: .7),
  );

  Widget _chip(
    String filter,
    String label, {
    required bool active,
    required VoidCallback onPressed,
  }) => OutlinedButton(
    key: ValueKey('entries-$filter'),
    onPressed: onPressed,
    style: OutlinedButton.styleFrom(
      foregroundColor: _colors.ink,
      backgroundColor: active ? _colors.bubble : null,
      side: BorderSide(
        color: active ? _colors.bubble : _colors.rule,
        width: .7,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      minimumSize: const Size(0, 36),
      shape: const StadiumBorder(),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        const SizedBox(width: 6),
        const PhosphorIcon(PhosphorIconsRegular.caretDown, size: 13),
      ],
    ),
  );
}

class _EntryTotalsCard extends StatelessWidget {
  const _EntryTotalsCard(this.totals);

  final EntryTotals totals;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final labelStyle = theme.textTheme.bodySmall!.copyWith(color: colors.muted);
    final out = totals.moneyOut.convertedSum;

    Widget cell(
      String label,
      String key,
      Money? amount,
      Color color, {
      bool divider = false,
    }) => Expanded(
      child: Container(
        decoration: divider
            ? BoxDecoration(
                border: Border(left: BorderSide(color: colors.rule, width: .7)),
              )
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: labelStyle),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: amount == null
                  ? const Text('Unavailable')
                  : AmountText(
                      amount,
                      key: ValueKey('entries-$key'),
                      size: 18,
                      decimalSize: 12,
                      signed: true,
                      color: color,
                    ),
            ),
          ],
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surface,
            border: Border.all(color: colors.rule, width: .7),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(
              children: [
                cell('In', 'in', totals.moneyIn.convertedSum, colors.gain),
                cell(
                  'Out',
                  'out',
                  Money(-out.minor, out.currency),
                  colors.warning,
                  divider: true,
                ),
                cell('Net', 'net', totals.net, colors.ink, divider: true),
              ],
            ),
          ),
        ),
        if (totals.missingCurrencies.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 7),
            child: Text(
              'Not counted: ${totals.missingCurrencies.join(', ')}, no rate',
              style: labelStyle,
            ),
          ),
      ],
    );
  }
}

class _EntryTile extends StatelessWidget {
  const _EntryTile({
    required this.row,
    required this.iconKey,
    required this.showAccount,
    required this.showCategory,
    required this.onTap,
  });

  final EntryRow row;
  final String? iconKey;
  final bool showAccount;
  final bool showCategory;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final transfer = row.transaction.kind == 'transfer';
    final note = row.transaction.note?.trim();
    final title = transfer
        ? 'Transfer'
        : note != null && note.isNotEmpty
        ? note
        : row.categoryName ?? 'Entry';
    final direction = row.direction;
    final meta = transfer
        ? switch (direction) {
            EntryDirection.none =>
              '${row.accountName} to ${row.toAccountName ?? 'account'}',
            EntryDirection.out => 'To ${row.otherAccountName ?? 'account'}',
            EntryDirection.incoming =>
              'From ${row.otherAccountName ?? 'account'}',
          }
        : [
            if (showAccount) row.accountName,
            if (showCategory &&
                row.categoryName != title &&
                row.categoryName != null)
              row.categoryName!,
          ].join(', ');
    final money = direction == EntryDirection.out
        ? Money(-row.amount.minor, row.amount.currency)
        : row.amount;
    final color = switch (direction) {
      EntryDirection.none => colors.ink,
      EntryDirection.out => colors.warning,
      EntryDirection.incoming => colors.gain,
    };

    return Column(
      children: [
        InkWell(
          key: ValueKey('entries-row-${row.transaction.id}'),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(
              children: [
                PhosphorIcon(
                  transfer
                      ? PhosphorIconsDuotone.arrowsLeftRight
                      : categoryIcon(iconKey ?? 'tag'),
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
                      if (meta.isNotEmpty)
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
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          AmountText(
                            money,
                            size: 16,
                            decimalSize: 11,
                            signed: direction != EntryDirection.none,
                            color: color,
                          ),
                          if (row.received case final received?)
                            Text(
                              'received ${formatMoney(received)}',
                              style: theme.textTheme.bodySmall!.copyWith(
                                color: colors.muted,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Divider(height: .7, thickness: .7, color: colors.rule),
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
