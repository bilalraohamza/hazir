import 'package:material_ui/material_ui.dart';

import '../../ui/theme/app_colors.dart';
import 'budget_save_service.dart';

void showBudgetCrossing(
  BuildContext context,
  BudgetCrossing crossing, {
  String? outcome,
}) {
  final colors = Theme.of(context).extension<AppColors>()!;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      backgroundColor: colors.surface,
      behavior: SnackBarBehavior.floating,
      content: Text(
        [?outcome, crossing.message].join('. '),
        style: TextStyle(color: colors.warning),
      ),
    ),
  );
}
