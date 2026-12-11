import 'package:drift/drift.dart';

import 'tables.dart';

part 'app_database.g.dart';
part 'seed.dart';

extension ChatMessageText on ChatMessage {
  String get text => messageText;
}

@DriftDatabase(
  tables: [
    Accounts,
    Categories,
    Transactions,
    FxSnapshots,
    Settings,
    ChatMessages,
    ChatActions,
    BudgetLimits,
    OverallBudgetLimits,
    UpcomingSchedules,
    UpcomingOccurrences,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  @override
  int get schemaVersion => 10;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onUpgrade: (migrator, from, to) async {
      await customStatement('PRAGMA foreign_keys = OFF');
      await transaction(() async {
        if (from < 2) {
          await migrator.createTable(chatMessages);
          await migrator.createTable(chatActions);
        } else {
          if (from < 3) {
            await migrator.addColumn(
              chatMessages,
              chatMessages.noChangesNotice,
            );
          }
          if (from < 4) {
            await migrator.alterTable(TableMigration(chatActions));
          }
          if (from < 5) {
            await migrator.addColumn(chatMessages, chatMessages.deletedAt);
          }
        }
        if (from < 6) {
          await migrator.addColumn(categories, categories.seedKey);
          // Earlier installs only know the seeded catch-all by its name.
          await customStatement(
            "UPDATE categories SET seed_key = 'other' WHERE name = 'Other'",
          );
        }
        if (from < 7) {
          await migrator.createTable(budgetLimits);
        }
        if (from < 8) {
          await migrator.createTable(upcomingSchedules);
          await migrator.createTable(upcomingOccurrences);
        } else if (from < 9) {
          await migrator.alterTable(TableMigration(upcomingOccurrences));
        }
        if (from < 10) {
          await migrator.createTable(overallBudgetLimits);
        }
      });
    },
    beforeOpen: (_) => customStatement('PRAGMA foreign_keys = ON'),
  );

  Future<void> seedIfEmpty() => transaction(() async {
    await _seedIfEmpty(this);
    await (update(categories)..where(
          (row) => row.name.equals('Other') & row.iconKey.equals('dotsThree'),
        ))
        .write(const CategoriesCompanion(iconKey: Value('tag')));
  });
}
