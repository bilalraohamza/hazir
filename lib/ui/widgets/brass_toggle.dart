import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';

class BrassToggle<T> extends StatelessWidget {
  const BrassToggle({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
  });

  final List<(String, T)> options;
  final T selected;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          colors.rule.withValues(alpha: .4),
          colors.ground,
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Row(
          children: [
            for (final (label, value) in options)
              Expanded(
                child: Semantics(
                  selected: selected == value,
                  child: TextButton(
                    style: TextButton.styleFrom(
                      backgroundColor: selected == value ? colors.brass : null,
                      foregroundColor: selected == value
                          ? colors.onBrass
                          : colors.muted,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    onPressed: () => onChanged(value),
                    child: Text(label),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
