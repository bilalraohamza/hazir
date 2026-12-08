import 'dart:async';

import 'package:budget_app/features/upcoming/upcoming_reminders.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

class FakeScheduler implements ReminderScheduler {
  bool allowed = true;
  final alarms = <int, DueReminder>{};
  final scheduled = <int>[];
  final cancelled = <int>[];
  Completer<void>? hold;

  @override
  Future<bool> isAllowed() async => allowed;
  @override
  Future<Map<int, String>> pending() async => {
    for (final alarm in alarms.values) alarm.id: alarm.payload,
  };
  @override
  Future<void> schedule(DueReminder reminder) async {
    await hold?.future;
    scheduled.add(reminder.id);
    alarms[reminder.id] = reminder;
  }

  @override
  Future<void> cancel(int id) async {
    cancelled.add(id);
    alarms.remove(id);
  }
}

void main() {
  tzdata.initializeTimeZones();
  final zone = tz.getLocation('Asia/Shanghai');
  late FakeScheduler scheduler;
  late ReminderReconciler reconciler;
  late List<ReminderItem> items;
  late DateTime now;
  ReminderItem item(int id, String day, {int revision = 1}) =>
      ReminderItem(id: id, revision: revision, dueDay: day, income: false);

  setUp(() {
    scheduler = FakeScheduler();
    now = tz.TZDateTime(zone, 2026, 12, 8, 8);
    items = [item(1, '2026-12-08'), item(2, '2027-01-07')];
    reconciler = ReminderReconciler(
      scheduler,
      clock: () => now,
      location: () async => zone,
      load: (_) async => items,
    );
  });

  test(
    'denied and revoked permission leave no alarms or occurrences written',
    () async {
      scheduler.allowed = false;
      await reconciler.run();
      expect(scheduler.alarms, isEmpty);
      scheduler.allowed = true;
      await reconciler.run();
      scheduler.allowed = false;
      await reconciler.run();
      expect(scheduler.cancelled, [1, 2]);
      expect(items, hasLength(2));
    },
  );

  test('daily refill admits day 31 while the screen remains closed', () async {
    items.add(item(3, '2027-01-08'));
    await reconciler.run();
    expect(scheduler.alarms.keys, [1, 2]);
    expect(scheduler.alarms[1]!.at.hour, 9);
    now = tz.TZDateTime(zone, 2026, 12, 9, 8);
    await reconciler.run();
    expect(scheduler.alarms.keys, contains(3));
  });

  test('edit replaces the old payload, resolution cancels the alarm', () async {
    await reconciler.run();
    final old = scheduler.alarms[1]!.payload;
    items = [item(1, '2026-12-08', revision: 2)];
    await reconciler.run();
    expect(scheduler.alarms[1]!.payload, isNot(old));
    expect(scheduler.cancelled, contains(2));
  });

  test('a reboot before nine re-arms an unchanged cached request', () async {
    await reconciler.run();
    scheduler.scheduled.clear();
    await reconciler.run(recovery: true);
    expect(scheduler.scheduled, [1, 2]);
  });

  test(
    'restart after nine keeps unchanged alarms and never adds a late item',
    () async {
      await reconciler.run();
      now = tz.TZDateTime(zone, 2026, 12, 8, 9, 1);
      items.add(item(3, '2026-12-08'));
      await reconciler.run();
      expect(scheduler.alarms.keys, [1, 2]);
      expect(scheduler.scheduled, [1, 2]);
      await reconciler.run(recovery: true);
      expect(scheduler.alarms.keys, [2]);
      expect(scheduler.scheduled, [1, 2, 2]);
    },
  );

  test(
    'clock recovery drops past alarms and future alarms use the current zone',
    () async {
      await reconciler.run();
      final changed = ReminderReconciler(
        scheduler,
        clock: () => now,
        location: () async => tz.getLocation('Asia/Tokyo'),
        load: (_) async => items,
      );
      await changed.run(recovery: true);
      expect(scheduler.alarms.containsKey(1), isFalse);
      expect(scheduler.alarms[2]!.at.location.name, 'Asia/Tokyo');
    },
  );

  test('overlapping reconciliation reads changes on the next pass', () async {
    scheduler.hold = Completer<void>();
    final first = reconciler.run();
    await Future<void>.delayed(Duration.zero);
    items = [item(2, '2027-01-07', revision: 2)];
    final second = reconciler.run();
    scheduler.hold!.complete();
    await Future.wait([first, second]);
    expect(scheduler.alarms.keys, [2]);
    expect(ReminderIntent.parse(scheduler.alarms[2]!.payload)!.revision, 2);
  });

  test(
    'notification payload preserves revision and rejects invalid actions',
    () {
      final intent = ReminderIntent.parse('due:12:3:123:Asia/Shanghai', 'skip');
      expect(intent?.id, 12);
      expect(intent?.revision, 3);
      expect(intent?.action, ReminderAction.skip);
      expect(ReminderIntent.parse('other:12:3:123:UTC'), isNull);
      expect(ReminderIntent.parse('due:12:3:123:UTC', 'other'), isNull);
    },
  );
}
