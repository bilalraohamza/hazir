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
import '../../ui/widgets/deletion_feedback.dart';
import '../../ui/widgets/page_header.dart';
import '../entry/entry_form_screen.dart';
import '../ledger/deletion_service.dart';
import '../ledger/deletion_texts.dart';
import '../ledger/ledger_service.dart';
import '../settings/accounts_screen.dart' show settingsAccountsProvider;
import '../settings/categories_screen.dart' show settingsCategoriesProvider;
import 'entry_filter_sheet.dart';

final _totals = StreamProvider.autoDispose.family<EntryTotals, EntryFilter>(
  (ref, filter) => ref.watch(ledgerServiceProvider).watchEntryTotals(filter),
);

final _selectedTotals = StreamProvider.autoDispose
    .family<EntryTotals, (Set<int>, int?)>((ref, selection) {
      return ref
          .watch(ledgerServiceProvider)
          .watchEntryTotalsForIds(
            selection.$1.toList(growable: false),
            accountId: selection.$2,
          );
    });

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
  EntryFilter? _selectionFilter;
  Set<int> _selectedIds = const {};
  bool _selectionBusy = false;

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
    if (_selecting || filter == _filter) return;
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

  bool get _selecting => _selectionFilter != null;

  void _startSelection() {
    if (_selecting || _selectionBusy) return;
    _searchTimer?.cancel();
    _apply(_filterWithSearch);
    FocusScope.of(context).unfocus();
    setState(() => _selectionFilter = _filter);
  }

  void _exitSelection() {
    setState(() {
      _selectionFilter = null;
      _selectedIds = const {};
    });
  }

  void _cancelSelection() {
    if (_selecting && !_selectionBusy) _exitSelection();
  }

  void _toggleSelection(int id) {
    if (!_selecting || _selectionBusy) return;
    final ids = {..._selectedIds};
    if (!ids.remove(id)) ids.add(id);
    setState(() => _selectedIds = Set.unmodifiable(ids));
  }

  Future<void> _selectAll() async {
    final filter = _selectionFilter;
    if (filter == null || _selectionBusy) return;
    setState(() => _selectionBusy = true);
    try {
      final ids = await _ledger.entryIds(filter);
      if (mounted) setState(() => _selectedIds = Set.unmodifiable(ids));
    } catch (_) {
      if (mounted) showDeletionFeedback(context, 'Could not select entries.');
    } finally {
      if (mounted) setState(() => _selectionBusy = false);
    }
  }

  Future<void> _deleteSelection() async {
    final filter = _selectionFilter;
    if (filter == null || _selectionBusy || _selectedIds.isEmpty) return;
    final ids = _selectedIds.toList(growable: false);
    setState(() => _selectionBusy = true);
    try {
      if (!await confirmEntryDeletion(context, entryCount: ids.length) ||
          !mounted) {
        return;
      }

      final undo = deletionUndoFor(context);
      final db = ref.read(databaseProvider);
      final deletion = ref.read(deletionServiceProvider);
      final result = await db
          .transaction<({DeletionReceipt? receipt, List<int> matching})>(
            () async {
              final matching = await _ledger.entryIds(filter, withinIds: ids);
              if (matching.length != ids.length) {
                return (receipt: null, matching: matching);
              }
              return (
                receipt: await deletion.deleteMany(ids),
                matching: matching,
              );
            },
          );
      if (result.receipt case final receipt?) {
        if (mounted) _exitSelection();
        undo('${entryCountLabel(ids.length)} deleted', receipt);
      } else if (mounted) {
        setState(() {
          _selectedIds = Set.unmodifiable(result.matching);
          _revision++;
          _refreshing = true;
        });
        _watchRows();
        ref.invalidate(_totals(filter));
        ref.invalidate(_distinct(filter));
        showDeletionFeedback(
          context,
          'Some entries changed. Nothing was deleted.',
        );
      }
    } catch (_) {
      if (mounted) {
        showDeletionFeedback(
          context,
          'Could not delete entries. Nothing was deleted.',
        );
      }
    } finally {
      if (mounted) setState(() => _selectionBusy = false);
    }
  }

  PreferredSizeWidget _selectionHeader() => AppBar(
    automaticallyImplyLeading: false,
    centerTitle: false,
    titleSpacing: 0,
    leading: IconButton(
      tooltip: 'Cancel selection',
      onPressed: _selectionBusy ? null : _cancelSelection,
      icon: const PhosphorIcon(PhosphorIconsRegular.x, size: 18),
    ),
    title: Text(
      '${_selectedIds.length} selected',
      style: Theme.of(context).textTheme.titleLarge!.copyWith(fontSize: 22),
    ),
    actions: [
      TextButton(
        onPressed: _selectionBusy ? null : _selectAll,
        child: const Text('Select all'),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final totals = ref.watch(_totals(_filter));
    final totalsReady = totals.hasValue || totals.hasError;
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
      appBar: _selecting
          ? _selectionHeader()
          : PageHeader(
              title: Text(
                'All entries',
                style: Theme.of(context).textTheme.headlineSmall!
                    .copyWith(fontSize: 28),
              ),
              actions: [
                TextButton(
                  onPressed: _selectionBusy ? null : _startSelection,
                  child: const Text('Select'),
                ),
              ],
              onBack: () {
                if (context.canPop()) {
                  context.pop();
                } else {
                  context.go('/cashflow');
                }
              },
            ),
      onAdd: _selecting || account?.archived == true
          ? null
          : () => _add(account, category),
      scrollController: _scroll,
      bottomNavigationBar: _selecting
          ? _EntrySelectionFooter(
              count: _selectedIds.length,
              totals: ref.watch(
                _selectedTotals((_selectedIds, _selectionFilter?.accountId)),
              ),
              onDelete: _selectionBusy || _selectedIds.isEmpty
                  ? null
                  : _deleteSelection,
            )
          : null,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!_selecting) ...[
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
                ],
                if (totals.hasError && !totals.hasValue)
                  const Text('Could not load entry totals.')
                else
                  _EntryTotalsCard(totals.value),
                if (_rowsFailed)
                  TextButton(
                    onPressed: _watchRows,
                    child: const Text('Could not load entries. Retry'),
                  )
                else if (totalsReady && _rows != null && rows.isEmpty)
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Column(
                        children: [
                          const Text('No entries match these filters.'),
                          if (!_selecting)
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
            // Reveal results below their own totals, without moving rows down
            // when the separate totals query completes.
            itemCount: totalsReady ? rows.length : 0,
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
                    selected: _selecting
                        ? _selectedIds.contains(row.transaction.id)
                        : null,
                    onTap: _selecting
                        ? (_selectionBusy
                              ? null
                              : () => _toggleSelection(row.transaction.id))
                        : () => _edit(row, accounts),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
    return PopScope<void>(
      canPop: !_selecting && (ModalRoute.canPopOf(context) ?? false),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selecting) {
          _cancelSelection();
        } else if (!context.canPop()) {
          context.go('/cashflow');
        }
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

class _EntrySelectionFooter extends StatelessWidget {
  const _EntrySelectionFooter({
    required this.count,
    required this.totals,
    required this.onDelete,
  });

  final int count;
  final AsyncValue<EntryTotals> totals;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final muted = theme.textTheme.bodySmall!.copyWith(color: colors.muted);
    final value = totals.value;
    final net = value?.count == count ? value?.net : null;
    final missing = value?.missingCurrencies ?? const <String>[];
    final label = entryCountLabel(count);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(top: BorderSide(color: colors.rule, width: .7)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 18, 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(label, style: theme.textTheme.bodyMedium),
                    if (net != null)
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 4,
                        children: [
                          Text('Total', style: muted),
                          AmountText(
                            net,
                            key: const Key('entries-selected-net'),
                            size: 16,
                            signed: true,
                            color: colors.muted,
                          ),
                        ],
                      )
                    else
                      Text(
                        value == null && !totals.hasError
                            ? 'Calculating total…'
                            : 'Total unavailable',
                        style: muted,
                      ),
                    if (missing.isNotEmpty)
                      Text(
                        'Not counted: ${missing.join(', ')}, no rate',
                        style: muted,
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Align(
                  alignment: Alignment.centerRight,
                  heightFactor: 1,
                  child: FilledButton(
                    style: deleteButtonStyle(),
                    onPressed: onDelete,
                    child: Text('Delete $label', textAlign: TextAlign.center),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EntryTotalsCard extends StatelessWidget {
  const _EntryTotalsCard(this.totals);

  final EntryTotals? totals;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final labelStyle = theme.textTheme.bodySmall!.copyWith(color: colors.muted);
    final out = totals?.moneyOut.convertedSum;
    final missing = totals?.missingCurrencies ?? const <String>[];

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
                  ? totals == null
                        ? Text('…', style: amountNumberStyle(colors.muted, 18))
                        : const Text('Unavailable')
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
                cell('In', 'in', totals?.moneyIn.convertedSum, colors.gain),
                cell(
                  'Out',
                  'out',
                  out == null ? null : Money(-out.minor, out.currency),
                  colors.warning,
                  divider: true,
                ),
                cell('Net', 'net', totals?.net, colors.ink, divider: true),
              ],
            ),
          ),
        ),
        if (missing.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 7),
            child: Text(
              'Not counted: ${missing.join(', ')}, no rate',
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
    required this.selected,
    required this.onTap,
  });

  final EntryRow row;
  final String? iconKey;
  final bool showAccount;
  final bool showCategory;
  final bool? selected;
  final VoidCallback? onTap;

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
        Semantics(
          checked: selected,
          child: InkWell(
            key: ValueKey('entries-row-${row.transaction.id}'),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                children: [
                  if (selected case final checked?) ...[
                    SizedBox.square(
                      dimension: 24,
                      child: Center(
                        child: Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: checked ? colors.brass : null,
                            border: checked
                                ? null
                                : Border.all(color: colors.muted, width: 1.5),
                          ),
                          child: checked
                              ? PhosphorIcon(
                                  PhosphorIconsRegular.check,
                                  size: 14,
                                  color: colors.onBrass,
                                )
                              : null,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                  ],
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
