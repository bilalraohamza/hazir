import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';
import 'page_header.dart';

class TabHeader extends StatelessWidget {
  const TabHeader({super.key, required this.title, this.pinnedBottom});

  final String title;
  final PreferredSizeWidget? pinnedBottom;

  static const _compactHeight = PageHeader.toolbarHeight;
  static const _expandedHeight = 80.0;
  static const collapseExtent = _expandedHeight - _compactHeight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final bottomHeight = pinnedBottom?.preferredSize.height ?? 0;

    return SliverAppBar(
      automaticallyImplyLeading: false,
      pinned: true,
      toolbarHeight: _compactHeight,
      expandedHeight: _expandedHeight + bottomHeight,
      backgroundColor: colors.ground,
      bottom: pinnedBottom,
      flexibleSpace: LayoutBuilder(
        builder: (context, constraints) {
          final topInset = MediaQuery.paddingOf(context).top;
          final titleHeight = constraints.maxHeight - topInset - bottomHeight;
          final expansion = ((titleHeight - _compactHeight) / collapseExtent)
              .clamp(0.0, 1.0);
          return Container(
            height: constraints.maxHeight,
            foregroundDecoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  width: .7,
                  color: colors.rule.withValues(alpha: 1 - expansion),
                ),
              ),
            ),
            child: Padding(
              padding: EdgeInsetsDirectional.only(
                top: topInset,
                bottom: bottomHeight,
                start: 18,
                end: HeaderSettingsButton.trailingInset,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleLarge!.copyWith(
                          fontSize: 19 + 11 * expansion,
                          fontWeight: FontWeight.w500,
                          fontVariations: [
                            FontVariation('wght', 600 - 100 * expansion),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const Align(
                    alignment: Alignment.topCenter,
                    child: Padding(
                      padding: EdgeInsets.only(
                        top: (_compactHeight - HeaderSettingsButton.extent) / 2,
                      ),
                      child: HeaderSettingsButton(),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
