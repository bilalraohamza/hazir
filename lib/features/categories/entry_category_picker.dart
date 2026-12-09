import 'package:drift/drift.dart' show Variable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../app/providers.dart';
import '../../data/db/app_database.dart';
import '../../ui/theme/app_colors.dart';
import '../../ui/widgets/category_icons.dart';
import 'category_edit_sheet.dart';

Future<Map<int, int>> loadEntryCategoryUsage(
  AppDatabase db,
  DateTime now,
) async {
  final counts = await db
      .customSelect(
        '''
    SELECT category_id, COUNT(*) AS uses
    FROM transactions
    WHERE category_id IS NOT NULL AND occurred_at BETWEEN ? AND ?
    GROUP BY category_id
    ''',
        variables: [
          Variable.withDateTime(now.subtract(const Duration(days: 90))),
          Variable.withDateTime(now),
        ],
      )
      .get();
  return {
    for (final row in counts)
      row.read<int>('category_id'): row.read<int>('uses'),
  };
}

Widget _icon(IconData data, Color color) => PhosphorIcon(
  data,
  color: color,
  size: 22,
  duotoneSecondaryColor: color,
  duotoneSecondaryOpacity: .25,
);

Future<int?> showEntryChoiceSheet(
  BuildContext context,
  String title,
  Map<int, String> items,
  int? selected, {
  bool allowNewCategory = false,
}) async {
  final colors = Theme.of(context).extension<AppColors>()!;
  final valueStyle = Theme.of(context).textTheme.titleSmall!
      .copyWith(color: colors.ink);
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<int>(
    context: context,
    backgroundColor: colors.surface,
    barrierColor: colors.onBrass.withValues(alpha: .5),
    useSafeArea: true,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(title, style: valueStyle),
          ),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final e in items.entries)
                  ListTile(
                    title: Text(e.value, style: valueStyle),
                    trailing: selected == e.key
                        ? _icon(PhosphorIconsDuotone.check, colors.ink)
                        : null,
                    onTap: () => Navigator.pop(sheet, e.key),
                  ),
                if (allowNewCategory)
                  ListTile(
                    leading: _icon(PhosphorIconsRegular.plus, colors.muted),
                    title: const Text('New category'),
                    onTap: () => Navigator.pop(sheet, 0),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class EntryCategoryPicker extends ConsumerWidget {
  const EntryCategoryPicker({
    super.key,
    required this.kind,
    required this.categories,
    required this.usage,
    required this.selected,
    required this.onSelected,
    required this.onCreated,
    this.enabled = true,
  });

  final String kind;
  final Iterable<Category> categories;
  final Map<int, int> usage;
  final int? selected;
  final ValueChanged<int> onSelected;
  final ValueChanged<Category> onCreated;
  final bool enabled;

  Future<void> _create(BuildContext context, WidgetRef ref) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final db = ref.read(databaseProvider);
    final id = await CategoryEditSheet.show(context, kind: kind);
    if (id == null || !context.mounted) return;
    final category = await (db.select(
      db.categories,
    )..where((row) => row.id.equals(id))).getSingleOrNull();
    if (context.mounted && category != null && !category.archived) {
      onCreated(category);
    }
  }

  Future<void> _more(
    BuildContext context,
    WidgetRef ref,
    List<Category> choices,
  ) async {
    final id = await showEntryChoiceSheet(
      context,
      'Categories',
      {for (final category in choices) category.id: category.name},
      selected,
      allowNewCategory: true,
    );
    if (!context.mounted || id == null) return;
    if (id == 0) {
      await _create(context, ref);
    } else {
      onSelected(id);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final choices = categories
        .where((category) => category.kind == kind && !category.archived)
        .toList();
    final sorted = choices.toList()
      ..sort((a, b) {
        final cmp = (usage[b.id] ?? 0).compareTo(usage[a.id] ?? 0);
        return cmp == 0 ? a.id.compareTo(b.id) : cmp;
      });
    final needsMore = sorted.length > 8;
    final visible = needsMore ? sorted.take(7).toList() : sorted;
    final selection = choices
        .where((category) => category.id == selected)
        .firstOrNull;
    if (selection != null && !visible.contains(selection)) {
      visible[6] = selection;
    }
    return GridView.count(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      crossAxisCount: 4,
      mainAxisSpacing: 6,
      crossAxisSpacing: 6,
      mainAxisExtent: 72,
      children: [
        for (final category in visible)
          _tile(
            context,
            colors,
            category.name,
            categoryIcon(category.iconKey),
            category.id == selected,
            enabled ? () => onSelected(category.id) : null,
          ),
        if (needsMore)
          _tile(
            context,
            colors,
            'More',
            PhosphorIconsDuotone.dotsThree,
            false,
            enabled ? () => _more(context, ref, choices) : null,
          )
        else if (visible.length < 8)
          _tile(
            context,
            colors,
            'New',
            PhosphorIconsRegular.plus,
            false,
            enabled ? () => _create(context, ref) : null,
            dashed: true,
          ),
      ],
    );
  }

  Widget _tile(
    BuildContext context,
    AppColors colors,
    String label,
    IconData glyph,
    bool active,
    VoidCallback? tap, {
    bool dashed = false,
  }) {
    final ink = dashed
        ? colors.muted
        : active
        ? colors.onBrass
        : colors.ink;
    return CustomPaint(
      foregroundPainter: dashed ? _DashedTileBorder(colors.muted) : null,
      child: Material(
        color: dashed
            ? colors.ground
            : active
            ? colors.brass
            : colors.surface,
        shape: RoundedRectangleBorder(
          side: dashed
              ? BorderSide.none
              : BorderSide(
                  color: active ? colors.brass : colors.rule,
                  width: .7,
                ),
          borderRadius: BorderRadius.circular(10),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: tap,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _icon(glyph, ink),
              const SizedBox(height: 3),
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall!
                        .copyWith(color: ink),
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

class _DashedTileBorder extends CustomPainter {
  const _DashedTileBorder(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(.5),
          const Radius.circular(10),
        ),
      );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = .7;
    final outline = path.computeMetrics().single;
    for (double start = 0; start < outline.length; start += 6) {
      canvas.drawPath(
        outline.extractPath(start, (start + 3).clamp(0, outline.length)),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_DashedTileBorder oldDelegate) =>
      color != oldDelegate.color;
}
