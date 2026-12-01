import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../ui/theme/app_colors.dart';

typedef EntryFilterOption = ({int id, String label, bool archived});

class EntryFilterSheet extends StatelessWidget {
  const EntryFilterSheet._(this.title, this.builder);

  final String title;
  final WidgetBuilder builder;

  static Future<T?> _show<T>(
    BuildContext context,
    String title,
    WidgetBuilder builder,
  ) {
    FocusManager.instance.primaryFocus?.unfocus();
    return showModalBottomSheet<T>(
      context: context,
      backgroundColor: Theme.of(context).extension<AppColors>()!.surface,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => EntryFilterSheet._(title, builder),
    );
  }

  static Future<({int? id})?> chooseId(
    BuildContext context, {
    required String title,
    required String clearLabel,
    required List<EntryFilterOption> options,
    required int? selected,
    required Future<bool> Function(int) matches,
  }) {
    final archived = Future.wait([
      for (final option in options.where((option) => option.archived))
        matches(option.id).then((matches) => matches ? option : null),
    ]);
    return _show<({int? id})>(
      context,
      title,
      (sheet) => FutureBuilder<List<EntryFilterOption?>>(
        future: archived,
        builder: (context, result) {
          final archivedMatches = result.data?.nonNulls ?? [];
          Widget tile(String label, int? id) => _ChoiceTile(
            label: label,
            selected: id == selected,
            onTap: () => Navigator.pop(sheet, (id: id)),
          );

          return ListView(
            key: const Key('entry-filter-options'),
            children: [
              tile(clearLabel, null),
              for (final option in options)
                if (!option.archived) tile(option.label, option.id),
              if (archivedMatches.isNotEmpty) ...[
                const Padding(
                  padding: EdgeInsets.fromLTRB(0, 12, 0, 4),
                  child: Text('Archived'),
                ),
                for (final option in archivedMatches)
                  tile(option.label, option.id),
              ],
              if (result.hasError)
                const Text('Could not check archived items.'),
            ],
          );
        },
      ),
    );
  }

  static Future<({DateTime? month})?> chooseMonth(
    BuildContext context, {
    required DateTime? selected,
    required DateTime now,
  }) => _show<({DateTime? month})>(context, 'Month', (sheet) {
    var year = (selected ?? now).year;
    final colors = Theme.of(sheet).extension<AppColors>()!;
    return StatefulBuilder(
      builder: (context, setState) => ListView(
        key: const Key('entry-filter-options'),
        children: [
          _ChoiceTile(
            label: 'All time',
            selected: selected == null,
            onTap: () => Navigator.pop(sheet, (month: null as DateTime?)),
          ),
          Row(
            children: [
              IconButton(
                tooltip: 'Previous year',
                onPressed: year > 1 ? () => setState(() => year--) : null,
                icon: const PhosphorIcon(PhosphorIconsRegular.caretLeft),
              ),
              Expanded(child: Text('$year', textAlign: TextAlign.center)),
              IconButton(
                tooltip: 'Next year',
                onPressed: year < 9999 ? () => setState(() => year++) : null,
                icon: const PhosphorIcon(PhosphorIconsRegular.caretRight),
              ),
            ],
          ),
          GridView.count(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            crossAxisCount: 3,
            childAspectRatio: 2.6,
            children: [
              for (var number = 1; number <= 12; number++)
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    backgroundColor: selected == DateTime(year, number)
                        ? colors.bubble
                        : null,
                    foregroundColor: colors.ink,
                  ),
                  onPressed: () =>
                      Navigator.pop(sheet, (month: DateTime(year, number))),
                  child: Text(DateFormat.MMMM().format(DateTime(year, number))),
                ),
            ],
          ),
        ],
      ),
    );
  });

  @override
  Widget build(BuildContext context) => FractionallySizedBox(
    heightFactor: .64,
    child: SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            Expanded(child: Builder(builder: builder)),
          ],
        ),
      ),
    ),
  );
}

class _ChoiceTile extends StatelessWidget {
  const _ChoiceTile({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    return Column(
      children: [
        ListTile(
          title: Text(label),
          selected: selected,
          selectedColor: colors.ink,
          contentPadding: EdgeInsets.zero,
          trailing: selected
              ? PhosphorIcon(PhosphorIconsRegular.check, color: colors.ink)
              : null,
          onTap: onTap,
        ),
        Divider(height: .7, thickness: .7, color: colors.rule),
      ],
    );
  }
}
