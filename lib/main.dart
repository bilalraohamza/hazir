import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app/app.dart';
import 'features/upcoming/android_upcoming_reminders.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ProviderScope(child: BudgetApp()));
}

@pragma('vm:entry-point')
Future<void> reconcileDueReminders() async {
  WidgetsFlutterBinding.ensureInitialized();
  await runAndroidReminderWorker();
}
