import 'package:drift_flutter/drift_flutter.dart';

import 'app_database.dart';

/// Both Flutter engines use the same file, with independent connections.
AppDatabase openLedgerDatabase() => AppDatabase(
  driftDatabase(
    name: 'budget',
    native: DriftNativeOptions(
      setup: (db) => db.execute('PRAGMA busy_timeout = 5000'),
    ),
  ),
);
