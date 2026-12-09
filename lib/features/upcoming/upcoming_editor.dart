import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../app/providers.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/brass_toggle.dart';
import '../../ui/widgets/money_input.dart';
import '../../ui/widgets/page_header.dart';
import '../categories/entry_category_picker.dart';
import '../ledger/ledger_errors.dart';
import '../ledger/ledger_service.dart';
import 'upcoming_service.dart';

extension UpcomingRepeatLabel on UpcomingRepeat {
  String get label => switch (this) {
    UpcomingRepeat.none => 'Does not repeat',
    UpcomingRepeat.weekly => 'Weekly',
    UpcomingRepeat.monthly => 'Monthly',
    UpcomingRepeat.yearly => 'Yearly',
  };
}

class UpcomingEditor extends ConsumerStatefulWidget {
  const UpcomingEditor.schedule({
    super.key,
    required this.today,
    required this.overview,
    this.schedule,
  }) : occurrence = null;

  const UpcomingEditor.item({
    super.key,
    required this.today,
    required this.overview,
    required UpcomingOccurrence this.occurrence,
  }) : schedule = null;

  final DateTime today;
  final UpcomingOverview overview;
  final UpcomingSchedule? schedule;
  final UpcomingOccurrence? occurrence;

  @override
  ConsumerState<UpcomingEditor> createState() => _UpcomingEditorState();
}

class _UpcomingEditorState extends ConsumerState<UpcomingEditor> {
  late final accounts =
      widget.overview.accounts.values
          .where((account) => !account.archived)
          .toList()
        ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
  late final categories = widget.overview.categories.values
      .where((category) => !category.archived)
      .toList();
  late final _categoryUsage = loadEntryCategoryUsage(
    ref.read(databaseProvider),
    DateTime.now(),
  );
  final amount = TextEditingController();
  final note = TextEditingController();
  late String kind;
  late UpcomingRepeat repeat;
  late DateTime due;
  int? accountId, categoryId;
  bool saving = false;
  String? error;

  AppColors get colors => Theme.of(context).extension<AppColors>()!;
  Account? get account =>
      accounts.where((row) => row.id == accountId).firstOrNull;
  Iterable<Category> get matchingCategories =>
      categories.where((row) => row.kind == kind);

  @override
  void initState() {
    super.initState();
    final rule = widget.schedule;
    final item = widget.occurrence;
    kind = item?.kind ?? rule?.kind ?? 'expense';
    repeat = rule?.repeat ?? UpcomingRepeat.none;
    final dueKey = item?.dueDay ?? rule?.anchorDay;
    due = dueKey == null ? widget.today : DateTime.parse(dueKey);
    final initialAccount = item?.accountId ?? rule?.accountId;
    final initialCategory = item?.categoryId ?? rule?.categoryId;
    accountId = initialAccount == null
        ? accounts.firstOrNull?.id
        : accounts.where((row) => row.id == initialAccount).firstOrNull?.id;
    categoryId = initialCategory == null
        ? matchingCategories.firstOrNull?.id
        : matchingCategories
              .where((row) => row.id == initialCategory)
              .firstOrNull
              ?.id;
    note.text = item?.note ?? rule?.note ?? '';
    final minor = item?.amountMinor ?? rule?.amountMinor;
    if (minor != null) {
      amount.text = formatMoney(
        Money(minor, item?.currency ?? rule!.currency),
        withSymbol: false,
      );
    }
  }

  @override
  void dispose() {
    amount.dispose();
    note.dispose();
    super.dispose();
  }

  Future<T?> _choose<T>(String title, Map<T, String> options) {
    FocusManager.instance.primaryFocus?.unfocus();
    return showModalBottomSheet<T>(
      context: context,
      useSafeArea: true,
      backgroundColor: colors.surface,
      barrierColor: colors.onBrass.withValues(alpha: .5),
      builder: (sheet) => SafeArea(
        top: false,
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
          children: [
            Text(title, style: Theme.of(sheet).textTheme.titleLarge),
            if (options.isEmpty)
              const ListTile(title: Text('No active choices')),
            for (final entry in options.entries)
              ListTile(
                title: Text(entry.value),
                contentPadding: EdgeInsets.zero,
                onTap: () => Navigator.pop(sheet, entry.key),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _pickAccount() async {
    final value = await _choose('Account', {
      for (final account in accounts)
        account.id: '${account.name}, ${account.currency}',
    });
    if (value == null || !mounted) return;
    final previousCurrency =
        account?.currency ??
        widget.occurrence?.currency ??
        widget.schedule?.currency;
    setState(() {
      accountId = value;
      if (previousCurrency != account?.currency) amount.clear();
    });
  }

  Future<void> _pickCategory() async {
    final value = await _choose('Category', {
      for (final row in matchingCategories) row.id: row.name,
    });
    if (value != null && mounted) setState(() => categoryId = value);
  }

  Future<void> _pickRepeat() async {
    final value = await _choose('Repeat', {
      for (final option in UpcomingRepeat.values) option: option.label,
    });
    if (value != null && mounted) setState(() => repeat = value);
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: due,
      currentDate: widget.today,
      firstDate: DateTime(1),
      lastDate: DateTime(9999, 12, 31),
    );
    if (picked != null && mounted) setState(() => due = picked);
  }

  Future<void> _save() async {
    if (saving) return;
    setState(() {
      error = null;
      saving = true;
    });
    try {
      final selected = account;
      if (selected == null) {
        throw const FormatException('Choose an active account.');
      }
      final category = categoryId;
      if (category == null) {
        throw const FormatException('Choose an active category.');
      }
      final value = Money.parse(amount.text, selected.currency);
      final memo = note.text.trim();
      final service = ref.read(upcomingServiceProvider);
      if (widget.occurrence case final item?) {
        await service.editOccurrence(
          item.id,
          expectedRevision: item.revision,
          accountId: selected.id,
          categoryId: category,
          amount: value,
          note: memo.isEmpty ? null : memo,
        );
      } else {
        final draft = TransactionDraft(
          kind: kind,
          accountId: selected.id,
          categoryId: category,
          amount: value,
          at: due,
          note: memo.isEmpty ? null : memo,
        );
        if (widget.schedule case final schedule?) {
          if (repeat == UpcomingRepeat.none && !due.isAfter(widget.today)) {
            throw const FormatException(
              'Choose a future date for the schedule, or edit this item separately.',
            );
          }
          await service.editSchedule(schedule.id, draft, repeat: repeat);
        } else {
          await service.createSchedule(draft, repeat: repeat);
        }
      }
      if (mounted) Navigator.pop(context, true);
    } on LedgerException catch (failure) {
      if (mounted) setState(() => error = failure.message);
    } on FormatException catch (failure) {
      if (mounted) setState(() => error = failure.message);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget _picker(
    String label,
    String value,
    VoidCallback? onTap, {
    String? id,
  }) => ListTile(
    key: id == null ? null : ValueKey('upcoming-editor-$id'),
    contentPadding: EdgeInsets.zero,
    title: Text(label),
    trailing: ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: MediaQuery.sizeOf(context).width * .50,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: colors.muted),
            ),
          ),
          if (onTap != null) ...[
            const SizedBox(width: 8),
            PhosphorIcon(
              PhosphorIconsRegular.caretRight,
              color: colors.muted,
              size: 14,
            ),
          ],
        ],
      ),
    ),
    onTap: saving ? null : onTap,
  );

  @override
  Widget build(BuildContext context) {
    final item = widget.occurrence;
    final category = matchingCategories
        .where((row) => row.id == categoryId)
        .firstOrNull;
    final title = item != null
        ? 'Edit this item'
        : widget.schedule == null
        ? 'Add schedule'
        : 'Edit schedule';
    return PopScope(
      canPop: !saving,
      child: Scaffold(
        appBar: PageHeader(
          title: Text(title),
          onBack: () {
            if (!saving) Navigator.pop(context);
          },
        ),
        body: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: ListView(
                    children: [
                      if (widget.schedule != null)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 12),
                          child: Text('Rule changes take effect tomorrow.'),
                        ),
                      if (item == null)
                        BrassToggle(
                          options: const [
                            ('Expense', 'expense'),
                            ('Income', 'income'),
                          ],
                          selected: kind,
                          onChanged: (value) {
                            if (saving) return;
                            setState(() {
                              kind = value;
                              categoryId = matchingCategories.firstOrNull?.id;
                            });
                          },
                        )
                      else
                        _picker(
                          'Kind',
                          kind == 'expense' ? 'Expense' : 'Income',
                          null,
                        ),
                      _picker(
                        'Account',
                        account?.name ?? 'Choose account',
                        _pickAccount,
                        id: 'account',
                      ),
                      Divider(height: .7, color: colors.rule),
                      if (item == null && widget.schedule == null)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: FutureBuilder<Map<int, int>>(
                            future: _categoryUsage,
                            builder: (context, snapshot) => EntryCategoryPicker(
                              kind: kind,
                              categories: categories,
                              usage: snapshot.data ?? const {},
                              selected: categoryId,
                              enabled: !saving,
                              onSelected: (value) => setState(() {
                                categoryId = value;
                              }),
                              onCreated: (value) => setState(() {
                                categories.add(value);
                                categoryId = value.id;
                              }),
                            ),
                          ),
                        )
                      else
                        _picker(
                          'Category',
                          category?.name ?? 'Choose category',
                          _pickCategory,
                          id: 'category',
                        ),
                      Divider(height: .7, color: colors.rule),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          'Amount${account == null ? '' : ' (${account!.currency})'}',
                        ),
                        trailing: SizedBox(
                          width: 132,
                          child: MoneyInput(
                            inputKey: const ValueKey('upcoming-editor-amount'),
                            controller: amount,
                            currency: account?.currency,
                            enabled: !saving,
                            textAlign: TextAlign.end,
                          ),
                        ),
                      ),
                      Divider(height: .7, color: colors.rule),
                      _picker(
                        item == null ? 'First due date' : 'Due date',
                        DateFormat('d MMM y').format(due),
                        item == null ? _pickDate : null,
                      ),
                      Divider(height: .7, color: colors.rule),
                      if (item == null) ...[
                        _picker(
                          'Repeat',
                          repeat.label,
                          _pickRepeat,
                          id: 'repeat',
                        ),
                        Divider(height: .7, color: colors.rule),
                      ],
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Note'),
                        trailing: SizedBox(
                          width: 168,
                          child: TextField(
                            key: const ValueKey('upcoming-editor-note'),
                            controller: note,
                            enabled: !saving,
                            textAlign: TextAlign.end,
                            decoration: const InputDecoration.collapsed(
                              hintText: 'Add a note',
                            ),
                          ),
                        ),
                      ),
                      if (error case final message?)
                        Text(message, style: TextStyle(color: colors.warning)),
                    ],
                  ),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(46),
                    backgroundColor: colors.brass,
                    foregroundColor: colors.onBrass,
                  ),
                  onPressed: saving ? null : _save,
                  child: const Text('Save'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
