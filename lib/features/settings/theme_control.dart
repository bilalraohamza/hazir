import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../data/db/app_database.dart';
import '../../ui/widgets/brass_toggle.dart';

class ThemeControl extends ConsumerWidget {
  const ThemeControl({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selected = ref.watch(themeModeProvider).value ?? ThemeMode.system;
    return BrassToggle(
      compact: true,
      options: const [
        ('System', ThemeMode.system),
        ('Light', ThemeMode.light),
        ('Dark', ThemeMode.dark),
      ],
      selected: selected,
      onChanged: (mode) async {
        final db = ref.read(databaseProvider);
        await db
            .into(db.settings)
            .insertOnConflictUpdate(
              SettingsCompanion.insert(key: 'themeMode', value: mode.name),
            );
      },
    );
  }
}
