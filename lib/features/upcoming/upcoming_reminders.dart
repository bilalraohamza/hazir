import 'dart:async';

import 'package:timezone/timezone.dart' as tz;

enum ReminderAction { view, settle, changeAmount, skip }

class ReminderIntent {
  const ReminderIntent(this.id, this.revision, this.action);

  final int id;
  final int revision;
  final ReminderAction action;

  static ReminderIntent? parse(String? payload, [String? actionId]) {
    final parts = payload?.split(':');
    if (parts == null || parts.length != 5 || parts.first != 'due') return null;
    final id = int.tryParse(parts[1]);
    final revision = int.tryParse(parts[2]);
    final epoch = int.tryParse(parts[3]);
    final action = switch (actionId) {
      null || '' => ReminderAction.view,
      'settle' => ReminderAction.settle,
      'changeAmount' => ReminderAction.changeAmount,
      'skip' => ReminderAction.skip,
      _ => null,
    };
    if (id == null ||
        id <= 0 ||
        revision == null ||
        revision < 0 ||
        epoch == null ||
        parts.last.isEmpty ||
        action == null) {
      return null;
    }
    return ReminderIntent(id, revision, action);
  }
}

abstract interface class ReminderAppBridge {
  bool get supported;
  Stream<ReminderIntent> get intents;
  Future<ReminderIntent?> initialize();
  Future<bool> isAllowed();
  Future<bool> requestPermission();
  Future<void> openSettings();
  Future<void> enqueue({required bool refill});
}

class ReminderItem {
  const ReminderItem({
    required this.id,
    required this.revision,
    required this.dueDay,
    required this.income,
  });

  final int id;
  final int revision;
  final String dueDay;
  final bool income;
}

class DueReminder {
  const DueReminder(this.item, this.at);

  final ReminderItem item;
  final tz.TZDateTime at;

  int get id => item.id;
  String get payload =>
      'due:$id:${item.revision}:${at.millisecondsSinceEpoch}:${at.location.name}';
}

abstract interface class ReminderScheduler {
  Future<bool> isAllowed();
  Future<Map<int, String>> pending();
  Future<void> schedule(DueReminder reminder);
  Future<void> cancel(int id);
}

class ReminderReconciler {
  ReminderReconciler(
    this._scheduler, {
    required this._location,
    required this._load,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final ReminderScheduler _scheduler;
  final Future<tz.Location> Function() _location;
  final Future<List<ReminderItem>> Function(DateTime through) _load;
  final DateTime Function() _clock;
  Future<void> _tail = Future.value();

  /// Every pass reads fresh state. Android also serializes passes across engines.
  Future<void> run({bool enabled = true, bool recovery = false}) {
    final next = _tail.then((_) => _run(enabled, recovery));
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> _run(bool enabled, bool recovery) async {
    final pending = await _scheduler.pending();
    if (!enabled || !await _scheduler.isAllowed()) {
      for (final id in pending.keys) {
        await _scheduler.cancel(id);
      }
      return;
    }

    final zone = await _location();
    final now = tz.TZDateTime.from(_clock(), zone);
    final through = DateTime(now.year, now.month, now.day + 30);
    final desired = <int, DueReminder>{};
    for (final item in await _load(through)) {
      final day = DateTime.parse(item.dueDay);
      if (day.isAfter(through)) continue;
      final at = tz.TZDateTime(zone, day.year, day.month, day.day, 9);
      final reminder = DueReminder(item, at);
      // An unchanged alarm can be delivered late. Recovery invalidates the old
      // Android registration even if the plugin still remembers the request.
      if (at.isAfter(_clock()) ||
          (!recovery && pending[item.id] == reminder.payload)) {
        desired[item.id] = reminder;
      }
    }

    for (final entry in pending.entries) {
      if (recovery || desired[entry.key]?.payload != entry.value) {
        await _scheduler.cancel(entry.key);
      }
    }
    for (final reminder in desired.values) {
      if ((recovery || pending[reminder.id] != reminder.payload) &&
          reminder.at.isAfter(_clock())) {
        await _scheduler.schedule(reminder);
      }
    }
  }
}
