import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../app/providers.dart';
import '../../core/money/currency.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/brass_toggle.dart';
import '../../ui/widgets/category_icons.dart';
import '../../ui/widgets/money_input.dart';
import 'budget_warning_levels.dart';
import 'budget_limit_service.dart';

Future<void> showBudgetAlertsEditor(
  BuildContext context,
  BudgetWarningLevels levels,
) async {
  await _showEditor<void>(context, _WarningLevelsEditor(levels: levels));
}

Future<void> showBudgetLimitEditor(
  BuildContext context, {
  required DateTime month,
  required String currency,
  required MonthlyBudgetStatus status,
  required List<Category> categories,
  BudgetStatus? categoryBudget,
  bool editOverall = false,
}) async {
  await _showEditor<void>(
    context,
    _LimitEditor(
      month: month,
      currency: currency,
      status: status,
      categories: categories,
      categoryBudget: categoryBudget,
      editOverall: editOverall,
    ),
  );
}

class _BudgetRow extends StatelessWidget {
  const _BudgetRow({
    required this.title,
    required this.value,
    required this.onTap,
  });

  final String title;
  final Widget value;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          value,
          const SizedBox(width: 8),
          PhosphorIcon(
            PhosphorIconsRegular.caretRight,
            size: 14,
            color: colors.muted,
          ),
        ],
      ),
      onTap: onTap,
    );
  }
}

Future<T?> _showEditor<T>(BuildContext context, Widget child) {
  final colors = Theme.of(context).extension<AppColors>()!;
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: colors.surface,
    barrierColor: colors.onBrass.withValues(alpha: .5),
    builder: (sheet) => SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(sheet).bottom),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 14),
          child: child,
        ),
      ),
    ),
  );
}

class _BudgetEditor extends StatelessWidget {
  const _BudgetEditor({
    required this.title,
    required this.fields,
    required this.error,
    required this.onSave,
    this.onRemove,
  });

  final String title;
  final List<Widget> fields;
  final String? error;
  final VoidCallback? onSave;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        for (final field in fields) ...[
          field,
          Divider(height: .7, thickness: .7, color: colors.rule),
        ],
        if (error case final message?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(message, style: TextStyle(color: colors.warning)),
          ),
        const SizedBox(height: 14),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(46),
            backgroundColor: colors.brass,
            foregroundColor: colors.onBrass,
          ),
          onPressed: onSave,
          child: const Text('Save'),
        ),
        if (onRemove != null)
          TextButton(onPressed: onRemove, child: const Text('Remove limit')),
      ],
    );
  }
}

class _LimitEditor extends ConsumerStatefulWidget {
  const _LimitEditor({
    required this.month,
    required this.currency,
    required this.status,
    required this.categories,
    required this.categoryBudget,
    required this.editOverall,
  });

  final DateTime month;
  final String currency;
  final MonthlyBudgetStatus status;
  final List<Category> categories;
  final BudgetStatus? categoryBudget;
  final bool editOverall;
  bool get editing => editOverall || categoryBudget != null;

  @override
  ConsumerState<_LimitEditor> createState() => _LimitEditorState();
}

class _LimitEditorState extends ConsumerState<_LimitEditor> {
  late bool overall = widget.categoryBudget == null;
  late Category? category =
      widget.categoryBudget?.category ?? widget.categories.firstOrNull;
  late String currency = _existingLimit?.currency ?? widget.currency;
  late final amount = TextEditingController(text: _existingAmount);

  Money? get _existingLimit => overall
      ? widget.status.overall.limit
      : widget.status.categories
            .where((row) => row.category.id == category?.id)
            .firstOrNull
            ?.limit;
  String get _existingAmount {
    final limit = _existingLimit;
    return limit == null ? '' : formatMoney(limit, withSymbol: false);
  }

  void _selectScope({required bool all, Category? selected}) {
    setState(() {
      overall = all;
      if (selected != null) category = selected;
      currency = _existingLimit?.currency ?? widget.currency;
      amount.text = _existingAmount;
      error = null;
    });
  }

  bool saving = false;
  String? error;

  @override
  void dispose() {
    amount.dispose();
    super.dispose();
  }

  Future<void> pickCurrency() async {
    final selected = await _showEditor<String>(
      context,
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Currency', style: Theme.of(context).textTheme.titleLarge),
          for (final code in ['CNY', 'PKR', 'USD'])
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('${currencyName(code)} $code'),
              onTap: () => Navigator.pop(context, code),
            ),
        ],
      ),
    );
    if (selected == null || !mounted) return;
    setState(() {
      currency = selected;
      error = null;
    });
  }

  Future<void> submit({bool remove = false}) async {
    if (saving) return;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final service = ref.read(budgetLimitServiceProvider);
      final id = category?.id;
      if (!overall && id == null) {
        throw const FormatException('Choose an expense category.');
      }
      if (remove) {
        if (overall) {
          await service.removeOverallLimit(widget.month);
        } else {
          await service.removeLimit(id!, widget.month);
        }
      } else {
        final limit = Money.parse(amount.text, currency);
        if (limit.minor <= 0) {
          throw const FormatException('Enter a positive limit.');
        }
        if (overall) {
          await service.setOverallLimit(widget.month, limit);
        } else {
          await service.setLimit(id!, widget.month, limit);
        }
      }
      if (mounted) Navigator.pop(context);
    } on FormatException catch (failure) {
      if (mounted) setState(() => error = failure.message);
    } on ArgumentError catch (failure) {
      if (mounted) setState(() => error = '${failure.message}.');
    } catch (_) {
      if (mounted) setState(() => error = 'Could not save the budget limit.');
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => _BudgetEditor(
    title: widget.editing ? 'Edit budget limit' : 'Add budget limit',
    fields: [
      if (widget.editing)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Applies to'),
          trailing: Text(overall ? 'All expenses' : category!.name),
        )
      else
        BrassToggle(
          options: const [('All expenses', true), ('Category', false)],
          selected: overall,
          onChanged: (all) {
            if (!saving) _selectScope(all: all);
          },
        ),
      if (!widget.editing && !overall)
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final item in widget.categories)
              ChoiceChip(
                key: ValueKey('budget-picker-category-${item.id}'),
                label: Text(item.name),
                avatar: PhosphorIcon(categoryIcon(item.iconKey), size: 16),
                selected: item.id == category?.id,
                selectedColor: Theme.of(context).extension<AppColors>()!.brass,
                onSelected: saving
                    ? null
                    : (_) => _selectScope(all: false, selected: item),
              ),
          ],
        ),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Limit amount'),
        trailing: SizedBox(
          width: 136,
          child: MoneyInput(
            inputKey: const ValueKey('budget-limit-amount'),
            controller: amount,
            currency: currency,
            textAlign: TextAlign.end,
            enabled: !saving,
          ),
        ),
      ),
      _BudgetRow(
        title: 'Currency',
        value: Text('${currencyName(currency)} $currency'),
        onTap: saving ? null : pickCurrency,
      ),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Month'),
        trailing: Text(DateFormat('MMMM y').format(widget.month)),
      ),
    ],
    error: error,
    onSave: saving ? null : () => submit(),
    onRemove: !widget.editing || _existingLimit == null || saving
        ? null
        : () => submit(remove: true),
  );
}

class _WarningLevelsEditor extends ConsumerStatefulWidget {
  const _WarningLevelsEditor({required this.levels});

  final BudgetWarningLevels levels;

  @override
  ConsumerState<_WarningLevelsEditor> createState() =>
      _WarningLevelsEditorState();
}

class _WarningLevelsEditorState extends ConsumerState<_WarningLevelsEditor> {
  late final fields = [
    for (final value in widget.levels.values)
      TextEditingController(text: '$value'),
  ];
  bool saving = false;
  String? error;

  @override
  void dispose() {
    for (final field in fields) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> save() async {
    if (saving) return;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final levels = BudgetWarningLevels.parse(
        fields.map((field) => field.text).toList(),
      );
      await saveBudgetWarningLevels(ref.read(databaseProvider), levels);
      if (mounted) Navigator.pop(context);
    } on FormatException catch (failure) {
      if (mounted) setState(() => error = failure.message);
    } catch (_) {
      if (mounted) setState(() => error = 'Could not save warning levels.');
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => _BudgetEditor(
    title: 'Warning levels',
    fields: [
      for (final (index, field) in fields.indexed)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text('Level ${index + 1}'),
          trailing: SizedBox(
            width: 88,
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: ValueKey('budget-warning-level-${index + 1}'),
                    controller: field,
                    keyboardType: TextInputType.number,
                    enabled: !saving,
                    textAlign: TextAlign.end,
                    decoration: const InputDecoration.collapsed(hintText: '0'),
                  ),
                ),
                const SizedBox(width: 5),
                const Text('%'),
              ],
            ),
          ),
        ),
    ],
    error: error,
    onSave: saving ? null : save,
  );
}
