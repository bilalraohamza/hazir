import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';

class BrassToggle<T> extends StatelessWidget {
  const BrassToggle({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
    this.compact = false,
  });

  final List<(String, T)> options;
  final T selected;
  final ValueChanged<T> onChanged;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final index = options.indexWhere((option) => option.$2 == selected);
    final direction = Directionality.of(context);
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 160);
    final track = DecoratedBox(
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          colors.rule.withValues(alpha: .4),
          compact ? colors.surface : colors.ground,
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Stack(
          children: [
            if (index >= 0)
              Positioned.fill(
                child: IgnorePointer(
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: FractionallySizedBox(
                      widthFactor: 1 / options.length,
                      heightFactor: 1,
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(end: index.toDouble()),
                        duration: duration,
                        curve: Curves.easeOutCubic,
                        child: DecoratedBox(
                          key: const Key('brass-toggle-indicator'),
                          decoration: BoxDecoration(
                            color: colors.brass,
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        builder: (context, offset, child) =>
                            FractionalTranslation(
                              translation: Offset(
                                direction == TextDirection.ltr
                                    ? offset
                                    : -offset,
                                0,
                              ),
                              child: child,
                            ),
                      ),
                    ),
                  ),
                ),
              ),
            Row(
              children: [
                for (final (label, value) in options)
                  Expanded(
                    child: Semantics(
                      selected: selected == value,
                      child: TextButton(
                        style: TextButton.styleFrom(
                          backgroundColor: Colors.transparent,
                          foregroundColor: selected == value
                              ? colors.onBrass
                              : colors.muted,
                          textStyle: theme.textTheme.labelLarge,
                          animationDuration: Duration.zero,
                          padding: compact
                              ? const EdgeInsets.symmetric(horizontal: 8)
                              : null,
                          minimumSize: compact ? const Size(0, 40) : null,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        onPressed: () {
                          if (selected != value) onChanged(value);
                        },
                        child: compact
                            ? FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(label, textAlign: TextAlign.center),
                              )
                            : Text(label, textAlign: TextAlign.center),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
    return compact ? IntrinsicWidth(child: track) : track;
  }
}
