import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'add_entry_button.dart';
import '../theme/app_colors.dart';
import 'tab_header.dart';

class PlaceholderTab extends StatelessWidget {
  const PlaceholderTab(
    this.title, {
    super.key,
    required this.message,
    this.showAdd = false,
  });

  final String title;
  final String message;
  final bool showAdd;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColors>()!;
    final header = TabHeader(title: title);
    final content = Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium!.copyWith(color: colors.muted),
        ),
      ),
    );
    if (showAdd) {
      return AddEntryScaffold(
        header: header,
        onAdd: () => context.push('/entry?kind=expense'),
        fillRemaining: content,
      );
    }
    return Scaffold(
      body: SafeArea(
        top: false,
        child: CustomScrollView(
          slivers: [
            header,
            SliverFillRemaining(hasScrollBody: false, child: content),
          ],
        ),
      ),
    );
  }
}
