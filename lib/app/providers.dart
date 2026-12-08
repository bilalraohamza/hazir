import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:drift_flutter/drift_flutter.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/db/app_database.dart';
import '../features/accounts/account_service.dart';
import '../features/agent/agent/agent_loop.dart';
import '../features/agent/agent/context_builder.dart';
import '../features/agent/chat/chat_repository.dart';
import '../features/agent/llm/openai_compatible_client.dart';
import '../features/agent/policy/save_policy.dart';
import '../features/agent/settings/agent_settings.dart';
import '../features/agent/tools/account_tools.dart';
import '../features/agent/tools/category_tools.dart';
import '../features/agent/tools/entry_tools.dart';
import '../features/agent/tools/read_tools.dart';
import '../features/agent/tools/settings_tools.dart';
import '../features/agent/tools/tool_registry.dart';
import '../features/budgets/budget_limit_service.dart';
import '../features/budgets/budget_warning_levels.dart';
import '../features/categories/category_service.dart';
import '../features/fx/fx_service.dart';
import '../features/fx/rates_api.dart';
import '../features/ledger/deletion_service.dart';
import '../features/ledger/ledger_service.dart';
import '../features/upcoming/upcoming_service.dart';

final databaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase(driftDatabase(name: 'budget'));
  ref.onDispose(db.close);
  return db;
});

final fxServiceProvider = Provider<FxService>(
  (ref) => FxService(ref.watch(databaseProvider), ErApiRatesApi()),
);

final accountServiceProvider = Provider<AccountService>(
  (ref) => AccountService(ref.watch(databaseProvider)),
);

final categoryServiceProvider = Provider<CategoryService>(
  (ref) => CategoryService(ref.watch(databaseProvider)),
);

final deletionServiceProvider = Provider<DeletionService>(
  (ref) => DeletionService(ref.watch(databaseProvider)),
);

final ledgerServiceProvider = Provider<LedgerService>(
  (ref) =>
      LedgerService(ref.watch(databaseProvider), ref.watch(fxServiceProvider)),
);

final upcomingClockProvider = Provider<DateTime Function()>(
  (_) => DateTime.now,
);

final upcomingServiceProvider = Provider<UpcomingService>(
  (ref) => UpcomingService(
    ref.watch(databaseProvider),
    ref.watch(ledgerServiceProvider),
    clock: ref.watch(upcomingClockProvider),
  ),
);

final upcomingOverviewProvider = StreamProvider.autoDispose
    .family<UpcomingOverview, DateTime>((ref, through) {
      return ref.watch(upcomingServiceProvider).watchOverview(through);
    });

final budgetLimitServiceProvider = Provider<BudgetLimitService>(
  (ref) => BudgetLimitService(
    ref.watch(databaseProvider),
    ref.watch(ledgerServiceProvider),
    ref.watch(fxServiceProvider),
  ),
);

final budgetStatusProvider = StreamProvider.autoDispose
    .family<List<BudgetStatus>, DateTime>((ref, month) {
      return ref.watch(budgetLimitServiceProvider).watchStatus(month);
    });

final budgetWarningLevelsProvider =
    StreamProvider.autoDispose<BudgetWarningLevels>(
      (ref) => watchBudgetWarningLevels(ref.watch(databaseProvider)),
    );

final mainCurrencyProvider = StreamProvider<String>((ref) {
  final db = ref.watch(databaseProvider);
  return (db.select(db.settings)..where((s) => s.key.equals('mainCurrency')))
      .watchSingle()
      .map((setting) => setting.value);
});

final themeModeProvider = StreamProvider<ThemeMode>((ref) {
  final db = ref.watch(databaseProvider);
  return (db.select(
    db.settings,
  )..where((row) => row.key.equals('themeMode'))).watchSingleOrNull().map(
    (row) => switch (row?.value) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    },
  );
});

final chatRepositoryProvider = Provider<ChatRepository>(
  (ref) => ChatRepository(ref.watch(databaseProvider)),
);

final toolRegistryProvider = Provider<ToolRegistry>((ref) {
  final db = ref.watch(databaseProvider);
  final ledger = ref.watch(ledgerServiceProvider);
  final fx = ref.watch(fxServiceProvider);
  final settings = ref.watch(agentSettingsRepositoryProvider);
  final registry = ToolRegistry();
  registerReadTools(registry, db, ledger, fx);
  registerEntryTools(registry, db, ledger, fx, settings);
  registerAccountTools(registry, db);
  registerCategoryTools(registry, db);
  registerSettingsTools(registry, db, settings);
  return registry;
});

final savePolicyProvider = Provider<SavePolicy>((ref) => SavePolicy());

final agentContextBuilderProvider = Provider<AgentContextBuilder>(
  (ref) => AgentContextBuilder(
    ref.watch(databaseProvider),
    ref.watch(agentSettingsRepositoryProvider),
  ),
);

final agentLoopProvider = Provider<AgentLoop>(
  (ref) => AgentLoop(
    ref.watch(llmClientProvider),
    ref.watch(toolRegistryProvider),
    ref.watch(savePolicyProvider),
    ref.watch(chatRepositoryProvider),
    ref.watch(agentContextBuilderProvider),
    ref.watch(agentSettingsRepositoryProvider),
    ref.watch(deletionServiceProvider),
  ),
);
