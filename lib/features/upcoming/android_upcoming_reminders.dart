import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../../data/db/app_database.dart';
import '../../data/db/open_ledger_database.dart';
import '../fx/fx_service.dart';
import '../fx/rates_api.dart';
import '../ledger/ledger_service.dart';
import 'upcoming_reminders.dart';
import 'upcoming_service.dart';

const _worker = MethodChannel('hazir/upcoming_reminders');
const _settings = InitializationSettings(
  android: AndroidInitializationSettings('ic_stat_hazir'),
);
const _channel = AndroidNotificationChannel(
  'upcoming_due',
  'Upcoming reminders',
  description: 'Due-day reminders for upcoming bills and expected income.',
);
const _preferenceKey = 'upcomingRemindersEnabled';

Future<bool> remindersEnabled(AppDatabase db) async {
  final setting = await (db.select(
    db.settings,
  )..where((row) => row.key.equals(_preferenceKey))).getSingleOrNull();
  return setting?.value == 'true';
}

Future<void> setRemindersEnabled(AppDatabase db, bool enabled) => db
    .into(db.settings)
    .insertOnConflictUpdate(
      SettingsCompanion.insert(key: _preferenceKey, value: enabled.toString()),
    );

class AndroidReminderBridge implements ReminderAppBridge {
  final _scheduler = _AndroidReminderScheduler();
  final _intents = StreamController<ReminderIntent>.broadcast();

  @override
  bool get supported => Platform.isAndroid;
  @override
  Stream<ReminderIntent> get intents => _intents.stream;

  @override
  Future<ReminderIntent?> initialize() async {
    await _scheduler.initialize((response) {
      final intent = _toIntent(response);
      if (intent != null && !_intents.isClosed) _intents.add(intent);
    });
    final launch = await _scheduler.plugin.getNotificationAppLaunchDetails();
    return launch?.didNotificationLaunchApp == true
        ? _toIntent(launch?.notificationResponse)
        : null;
  }

  static ReminderIntent? _toIntent(NotificationResponse? response) =>
      ReminderIntent.parse(response?.payload, response?.actionId);

  @override
  Future<bool> isAllowed() => _scheduler.isAllowed();

  @override
  Future<bool> requestPermission() async =>
      await _scheduler.android.requestNotificationsPermission() == true &&
      await isAllowed();

  @override
  Future<void> openSettings() async {
    await _scheduler.android.openAppNotificationSettings();
  }

  @override
  Future<void> enqueue({required bool refill}) =>
      _worker.invokeMethod<void>('enqueue', refill);

  void dispose() => unawaited(_intents.close());
}

/// Runs in the WorkManager engine, with its own connection to budget.sqlite.
Future<void> runAndroidReminderWorker() async {
  var succeeded = false;
  try {
    final arguments = await _worker.invokeMapMethod<String, Object?>('start');
    final enabledDb = openLedgerDatabase();
    try {
      final scheduler = _AndroidReminderScheduler();
      await scheduler.initialize();
      final enabled = await remindersEnabled(enabledDb);
      final allowed = enabled && await scheduler.isAllowed();
      await _worker.invokeMethod<void>('refill', allowed);
      final fx = FxService(enabledDb, ErApiRatesApi());
      final upcoming = UpcomingService(enabledDb, LedgerService(enabledDb, fx));
      final reconciler = ReminderReconciler(
        scheduler,
        location: () async {
          tzdata.initializeTimeZones();
          return tz.getLocation(arguments!['timeZone']! as String);
        },
        load: (through) async {
          await upcoming.materializeThrough(through);
          return [
            for (final row in await upcoming.pendingOccurrences())
              ReminderItem(
                id: row.id,
                revision: row.revision,
                dueDay: row.dueDay,
                income: row.kind == 'income',
              ),
          ];
        },
      );
      await reconciler.run(
        enabled: allowed,
        recovery: arguments?['recovery'] == true,
      );
      succeeded = true;
    } finally {
      await enabledDb.close();
    }
  } finally {
    await _worker.invokeMethod<void>('finished', succeeded);
  }
}

class _AndroidReminderScheduler implements ReminderScheduler {
  final plugin = FlutterLocalNotificationsPlugin();

  AndroidFlutterLocalNotificationsPlugin get android => plugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >()!;

  Future<void> initialize([DidReceiveNotificationResponseCallback? tap]) async {
    await plugin.initialize(
      settings: _settings,
      onDidReceiveNotificationResponse: tap,
    );
    await android.createNotificationChannel(_channel);
  }

  @override
  Future<bool> isAllowed() async {
    if (await android.areNotificationsEnabled() != true) return false;
    final channels = await android.getNotificationChannels();
    return channels?.any(
          (channel) =>
              channel.id == _channel.id &&
              channel.importance != Importance.none,
        ) ??
        false;
  }

  @override
  Future<Map<int, String>> pending() async => {
    for (final request in await plugin.pendingNotificationRequests())
      if (ReminderIntent.parse(request.payload) != null)
        request.id: request.payload!,
  };

  @override
  Future<void> schedule(DueReminder reminder) => plugin.zonedSchedule(
    id: reminder.id,
    title: reminder.item.income
        ? 'Expected income due'
        : 'Upcoming expense due',
    body: 'Open Hazir to review this item.',
    scheduledDate: reminder.at,
    payload: reminder.payload,
    androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
    notificationDetails: NotificationDetails(
      android: AndroidNotificationDetails(
        _channel.id,
        _channel.name,
        channelDescription: _channel.description,
        visibility: NotificationVisibility.private,
        actions: [
          AndroidNotificationAction(
            'settle',
            reminder.item.income ? 'Received' : 'Paid',
            showsUserInterface: true,
          ),
          const AndroidNotificationAction(
            'changeAmount',
            'Change amount',
            showsUserInterface: true,
          ),
          const AndroidNotificationAction(
            'skip',
            'Skip',
            showsUserInterface: true,
          ),
        ],
      ),
    ),
  );

  @override
  Future<void> cancel(int id) => plugin.cancel(id: id);
}
