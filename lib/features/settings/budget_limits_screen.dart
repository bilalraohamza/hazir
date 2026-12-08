import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../app/providers.dart';
import '../../core/money/currency.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/amount_text.dart';
import '../../ui/widgets/category_icons.dart';
import '../../ui/widgets/money_input.dart';
import '../../ui/widgets/page_header.dart';
import '../budgets/budget_warning_levels.dart';
import 'categories_screen.dart';

class BudgetLimitsScreen extends ConsumerWidget {
  const BudgetLimitsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final now = DateTime.now();
    final month = DateTime(now.year, now.month);
    final categories = ref.watch(settingsCategoriesProvider);
    final statuses = ref.watch(budgetStatusProvider(month));
    final warningLevels = ref.watch(budgetWarningLevelsProvider);
    final mainCurrency = ref.watch(mainCurrencyProvider).value;
    final colors = Theme.of(context).extension<AppColors>()!;
    final text = Theme.of(context).textTheme;
    final levels = warningLevels.value;
    final limits = {
      for (final status in statuses.value ?? const [])
        status.category.id: status.limit,
    };

    return Scaffold(
      appBar: PageHeader(
        title: const Text('Budget limits'),
        onBack: () => Navigator.pop(context),
      ),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 20),
          children: [
            Text(DateFormat('MMMM y').format(month), style: text.titleMedium),
            const SizedBox(height: 8),
            if (categories.hasError || statuses.hasError)
              const Text('Could not load budget limits.')
            else if (categories.value == null ||
                statuses.value == null ||
                mainCurrency == null)
              const Text('Loading budget limits…')
            else
              for (final category in categories.value!)
                if (category.kind == 'expense' && !category.archived) ...[
                  _BudgetRow(
                    key: ValueKey('budget-setting-category-${category.id}'),
                    leading: PhosphorIcon(
                      categoryIcon(category.iconKey),
                      color: colors.muted,
                      duotoneSecondaryColor: colors.muted,
                      duotoneSecondaryOpacity: .2,
                    ),
                    title: category.name,
                    value: switch (limits[category.id]) {
                      final limit? => AmountText(limit, size: 16),
                      null => Text(
                        'No limit',
                        style: text.bodyMedium?.copyWith(color: colors.muted),
                      ),
                    },
                    onTap: () => _showEditor(
                      context,
                      _LimitEditor(
                        category: category,
                        month: month,
                        currency: mainCurrency,
                        limit: limits[category.id],
                      ),
                    ),
                  ),
                  Divider(height: .7, thickness: .7, color: colors.rule),
                ],
            const SizedBox(height: 16),
            _BudgetRow(
              key: const ValueKey('budget-warning-levels'),
              title: 'Warning levels',
              value: Text(
                levels?.values.map((level) => '$level%').join(' / ') ??
                    (warningLevels.hasError ? 'Unavailable' : 'Loading…'),
                style: text.bodyMedium?.copyWith(color: colors.muted),
              ),
              onTap: levels == null
                  ? null
                  : () => _showEditor(
                      context,
                      _WarningLevelsEditor(levels: levels),
                    ),
            ),
            Divider(height: .7, thickness: .7, color: colors.rule),
          ],
        ),
      ),
    );
  }
}

class _BudgetRow extends StatelessWidget {
  const _BudgetRow({
    super.key,
    this.leading,
    required this.title,
    required this.value,
    required this.onTap,
  });

  final Widget? leading;
  final String title;
  final Widget value;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: leading,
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
    required this.category,
    required this.month,
    required this.currency,
    required this.limit,
  });

  final Category category;
  final DateTime month;
  final String currency;
  final Money? limit;

  @override
  ConsumerState<_LimitEditor> createState() => _LimitEditorState();
}

class _LimitEditorState extends ConsumerState<_LimitEditor> {
  late String currency = widget.limit?.currency ?? widget.currency;
  late final amount = TextEditingController(
    text: switch (widget.limit) {
      final limit? => formatMoney(limit, withSymbol: false),
      null => '',
    },
  );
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
      if (remove) {
        await service.removeLimit(widget.category.id, widget.month);
      } else {
        final limit = Money.parse(amount.text, currency);
        if (limit.minor <= 0) {
          throw const FormatException('Enter a positive limit.');
        }
        await service.setLimit(widget.category.id, widget.month, limit);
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
    title: '${widget.category.name} budget',
    fields: [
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
    ],
    error: error,
    onSave: saving ? null : () => submit(),
    onRemove: widget.limit == null || saving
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
