import 'package:drift/drift.dart';

import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../../data/db/tables.dart' show UpcomingRepeat;
import '../accounts/account_service.dart';
import '../ledger/deletion_service.dart';
import '../ledger/ledger_errors.dart';
import '../ledger/ledger_service.dart';

export '../../data/db/tables.dart' show UpcomingRepeat;

class UpcomingOverview {
  const UpcomingOverview({
    required this.schedules,
    required this.pending,
    required this.history,
    required this.nextPendingDays,
    required this.accounts,
    required this.categories,
  });

  final List<UpcomingSchedule> schedules;
  final List<UpcomingOccurrence> pending;
  final List<UpcomingOccurrence> history;
  final Map<int, String> nextPendingDays;
  final Map<int, Account> accounts;
  final Map<int, Category> categories;
}

class UpcomingStopPreview {
  const UpcomingStopPreview(this.schedule, this.tomorrow, this.futurePending);

  final UpcomingSchedule schedule;
  final String tomorrow;
  final List<UpcomingOccurrence> futurePending;
}

class UpcomingAccountMovePreview {
  const UpcomingAccountMovePreview(
    this.source,
    this.destination,
    this.schedules,
    this.pending,
    this.due,
    this._through,
  );

  final DateTime _through;
  final Account source, destination;
  final List<UpcomingSchedule> schedules;
  final List<UpcomingOccurrence> pending;
  final List<({UpcomingSchedule schedule, String day})> due;

  bool get isEmpty => schedules.isEmpty && pending.isEmpty;

  bool matches(UpcomingAccountMovePreview other) =>
      source.name == other.source.name &&
      destination.name == other.destination.name &&
      _same(schedules, other.schedules) &&
      _same(pending, other.pending) &&
      _same(due, other.due);

  static bool _same<T>(List<T> a, List<T> b) =>
      a.length == b.length && a.indexed.every((part) => part.$2 == b[part.$1]);
}

class UpcomingService {
  UpcomingService(this._db, this._ledger, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final AppDatabase _db;
  final LedgerService _ledger;
  final DateTime Function() _clock;

  static const _stale = LedgerException(
    'stale_occurrence',
    'This upcoming item changed. Review its current details.',
  );

  Future<UpcomingAccountMovePreview> previewAccountMove(
    int sourceId,
    int destinationId,
  ) => _db.transaction(() async {
    final accounts = AccountService(_db);
    final source = await accounts.validateAccount(sourceId);
    final destination = await (_db.select(
      _db.accounts,
    )..where((row) => row.id.equals(destinationId))).getSingleOrNull();
    if (destination == null ||
        destination.archived ||
        destination.id == source.id ||
        destination.currency != source.currency) {
      throw const LedgerException(
        'invalid_move_destination',
        'Choose a different active account in the same currency.',
      );
    }
    final links = await DeletionService(_db).upcomingAccountLinks(sourceId);
    final today = _localDay(_clock());
    final due = [
      for (final schedule in links.schedules)
        for (final day in _Recurrence(
          _storedDay(schedule.anchorDay),
          schedule.repeat,
        ).through(_storedDay(schedule.nextDueDay!), today).$1)
          (schedule: schedule, day: day),
    ];
    return UpcomingAccountMovePreview(
      source,
      destination,
      links.schedules,
      links.pending,
      due,
      today,
    );
  });

  Future<({int schedules, int items})> moveAccountLinks(
    UpcomingAccountMovePreview approved,
  ) => _db.transaction(() async {
    final fresh = await previewAccountMove(
      approved.source.id,
      approved.destination.id,
    );
    if (!approved.matches(fresh)) {
      throw const LedgerException(
        'changed',
        'Upcoming items changed. Review the updated move.',
      );
    }
    final destinationId = fresh.destination.id;
    for (final rule in fresh.schedules) {
      await _materialize(rule, fresh._through);
      await (_db.update(_db.upcomingSchedules)
            ..where((row) => row.id.equals(rule.id)))
          .write(UpcomingSchedulesCompanion(accountId: Value(destinationId)));
    }
    final linked = await DeletionService(_db)
        .upcomingAccountLinks(fresh.source.id);
    for (final item in linked.pending) {
      await _updatePending(
        item,
        UpcomingOccurrencesCompanion(
          accountId: Value(destinationId),
          revision: Value(item.revision + 1),
        ),
      );
    }
    return (schedules: fresh.schedules.length, items: linked.pending.length);
  });

  /// [draft]'s date is the first local due date.
  Future<int> createSchedule(
    TransactionDraft draft, {
    UpcomingRepeat repeat = UpcomingRepeat.none,
  }) => _db.transaction(() async {
    await validateSchedule(draft);
    final start = _dayKey(_localDay(draft.at));
    return _db
        .into(_db.upcomingSchedules)
        .insert(_scheduleValues(draft, repeat, start));
  });

  (List<String>, String?) _plannedDates(
    DateTime start,
    UpcomingRepeat repeat,
    DateTime today,
    List<UpcomingOccurrence> future,
  ) {
    final rule = _Recurrence(start, repeat);
    final tomorrow = today.add(const Duration(days: 1));
    return rule.through(
      rule.onOrAfter(tomorrow),
      future.isEmpty ? today : _storedDay(future.last.dueDay),
    );
  }

  /// No catch-up here. Preview only concrete changes through the existing horizon.
  Future<List<({String day, UpcomingOccurrence? before, String operation})>>
  previewScheduleEdit(
    UpcomingSchedule rule,
    TransactionDraft draft,
    UpcomingRepeat repeat,
  ) async {
    final today = _localDay(_clock());
    final key = _dayKey(today);
    final rows = await occurrences(scheduleId: rule.id);
    final future = rows.where((o) => o.dueDay.compareTo(key) > 0).toList();
    if (rule.repeat == UpcomingRepeat.none &&
        repeat == UpcomingRepeat.none &&
        rule.anchorDay.compareTo(key) <= 0) {
      final old = rows.where((o) => o.dueDay == rule.anchorDay).firstOrNull;
      if (old != null && old.status != 'pending') {
        throw const LedgerException(
          'occurrence_resolved',
          'This item was already resolved.',
        );
      }
      return [(day: _dayKey(draft.at), before: old, operation: 'updated')];
    }
    final desired = _plannedDates(
      _localDay(draft.at),
      repeat,
      today,
      future,
    ).$1.toSet();
    final existing = {for (final o in future) o.dueDay: o};
    return [
      for (final day in ({...desired, ...existing.keys}.toList()..sort()))
        if (existing[day] == null || existing[day]!.status == 'pending')
          (
            day: day,
            before: existing[day],
            operation: !desired.contains(day)
                ? 'removed'
                : existing.containsKey(day)
                ? 'updated'
                : 'created',
          ),
    ];
  }

  /// Catch up the old rule and preserve its past dates. A pending one-time
  /// obligation can instead move to a future date.
  Future<void> editSchedule(
    int id,
    TransactionDraft draft, {
    required UpcomingRepeat repeat,
  }) => _db.transaction(() async {
    final old = await _schedule(id);
    if (old.repeat != UpcomingRepeat.none && old.nextDueDay == null) {
      throw const LedgerException(
        'schedule_stopped',
        'This recurring schedule has stopped.',
      );
    }
    final today = _localDay(_clock());
    final todayKey = _dayKey(today);
    await _materialize(old, today);
    await validateSchedule(draft);

    final future =
        await (_db.select(_db.upcomingOccurrences)
              ..where(
                (row) =>
                    row.scheduleId.equals(id) &
                    row.dueDay.isBiggerThanValue(todayKey),
              )
              ..orderBy([(row) => OrderingTerm.asc(row.dueDay)]))
            .get();
    final byDay = {for (final row in future) row.dueDay: row};
    final newDate = _localDay(draft.at);
    if (old.repeat == UpcomingRepeat.none &&
        repeat == UpcomingRepeat.none &&
        old.anchorDay.compareTo(todayKey) <= 0 &&
        newDate.isAfter(today)) {
      final pending =
          await (_db.select(_db.upcomingOccurrences)..where(
                (row) =>
                    row.scheduleId.equals(id) &
                    row.dueDay.equals(old.anchorDay) &
                    row.status.equals('pending'),
              ))
              .getSingleOrNull();
      if (pending != null) {
        final day = _dayKey(newDate);
        if (byDay.containsKey(day)) {
          throw const LedgerException(
            'schedule_date_taken',
            'This schedule already has an item on that date. Choose another date.',
          );
        }
        await _updatePending(
          pending,
          _occurrenceValues(id, day, draft, revision: pending.revision + 1),
        );
        // The moved row already represents the schedule's only future date.
        await (_db.update(_db.upcomingSchedules)
              ..where((row) => row.id.equals(id)))
            .write(_scheduleValues(draft, repeat, null));
        return;
      }
    }

    final (days, next) = _plannedDates(newDate, repeat, today, future);
    final desired = days.toSet();

    await _db.batch((batch) {
      for (final row in future) {
        if (row.status == 'pending' && !desired.contains(row.dueDay)) {
          batch.deleteWhere(
            _db.upcomingOccurrences,
            (item) => item.id.equals(row.id),
          );
        }
      }
      for (final day in days) {
        final previous = byDay[day];
        if (previous == null) {
          batch.insert(
            _db.upcomingOccurrences,
            _occurrenceValues(id, day, draft),
          );
        } else if (previous.status == 'pending') {
          batch.update(
            _db.upcomingOccurrences,
            _occurrenceValues(id, day, draft, revision: previous.revision + 1),
            where: (item) => item.id.equals(previous.id),
          );
        }
      }
      batch.update(
        _db.upcomingSchedules,
        _scheduleValues(draft, repeat, next),
        where: (row) => row.id.equals(id),
      );
    });
  });

  /// Fill every due date through the supplied local day, including overdue dates.
  Future<void> materializeThrough(DateTime through) =>
      _db.transaction(() async {
        final end = _localDay(through);
        final endKey = _dayKey(end);
        final schedules = await (_db.select(
          _db.upcomingSchedules,
        )..where((row) => row.nextDueDay.isSmallerOrEqualValue(endKey))).get();
        for (final schedule in schedules) {
          await _materialize(schedule, end);
        }
      });

  Future<List<UpcomingOccurrence>> occurrences({int? scheduleId}) {
    final query = _db.select(_db.upcomingOccurrences)
      ..orderBy([
        (row) => OrderingTerm.asc(row.dueDay),
        (row) => OrderingTerm.asc(row.id),
      ]);
    if (scheduleId != null) {
      query.where((row) => row.scheduleId.equals(scheduleId));
    }
    return query.get();
  }

  Future<List<UpcomingOccurrence>> pendingOccurrences() =>
      (_db.select(_db.upcomingOccurrences)
            ..where((row) => row.status.equals('pending'))
            ..orderBy([(row) => OrderingTerm.asc(row.dueDay)]))
          .get();

  Future<UpcomingOccurrence?> occurrence(int id) => (_db.select(
    _db.upcomingOccurrences,
  )..where((row) => row.id.equals(id))).getSingleOrNull();

  /// A mounted overview can outlive schedule changes made from Chat.
  /// Only generate dates when a committed schedule cursor enters the window.
  Stream<UpcomingOverview> watchOverview(DateTime through) {
    return _db
        .customSelect(
          'SELECT EXISTS(SELECT 1 FROM upcoming_schedules '
          'WHERE next_due_day <= ?) AS needs_dates',
          variables: [Variable.withString(_dayKey(_localDay(through)))],
          readsFrom: {
            _db.upcomingSchedules,
            _db.upcomingOccurrences,
            _db.accounts,
            _db.categories,
          },
        )
        .watch()
        .asyncMap((rows) async {
          // Generation advances the cursor beyond the window (or clears it),
          // so its own notification only reads the updated overview.
          if (rows.single.read<bool>('needs_dates')) {
            await materializeThrough(through);
          }
          return readOverview(through);
        });
  }

  Future<UpcomingOverview> readOverview(DateTime through) => _db.transaction(
    () async {
      final end = _dayKey(_localDay(through));
      final today = _dayKey(_localDay(_clock()));
      final upcomingDays = <int, String>{};
      final overdueDays = <int, String>{};
      final pending = <UpcomingOccurrence>[];
      final history = <UpcomingOccurrence>[];
      for (final row in await occurrences()) {
        if (row.status != 'pending') {
          history.add(row);
          continue;
        }
        final dates = row.dueDay.compareTo(today) < 0
            ? overdueDays
            : upcomingDays;
        dates.putIfAbsent(row.scheduleId, () => row.dueDay);
        if (row.dueDay.compareTo(end) <= 0) pending.add(row);
      }

      final schedules = await (_db.select(
        _db.upcomingSchedules,
      )..orderBy([(row) => OrderingTerm.asc(row.id)])).get();
      return UpcomingOverview(
        schedules: schedules,
        pending: pending,
        history: history.reversed.toList(),
        nextPendingDays: {
          for (final schedule in schedules)
            schedule.id:
                ?(upcomingDays[schedule.id] ??
                schedule.nextDueDay ??
                overdueDays[schedule.id]),
        },
        accounts: {
          for (final row in await _db.select(_db.accounts).get()) row.id: row,
        },
        categories: {
          for (final row in await _db.select(_db.categories).get()) row.id: row,
        },
      );
    },
  );

  /// Edit one pending item without changing its due date or rule.
  Future<UpcomingOccurrence> editOccurrence(
    int id, {
    required int expectedRevision,
    required int accountId,
    required int categoryId,
    required Money amount,
    required String? note,
  }) => _db.transaction(() async {
    final existing = await _occurrence(id);
    if (existing.status != 'pending') {
      throw const LedgerException(
        'occurrence_resolved',
        'This upcoming item is already resolved.',
      );
    }
    _checkRevision(existing, expectedRevision);
    final replacement = TransactionDraft(
      kind: existing.kind,
      accountId: accountId,
      categoryId: categoryId,
      amount: amount,
      note: note,
      at: DateTime.parse(existing.dueDay),
    );
    await validateSchedule(replacement);
    return _updatePending(
      existing,
      _occurrenceValues(
        existing.scheduleId,
        existing.dueDay,
        replacement,
        revision: existing.revision + 1,
      ),
    );
  });

  Future<UpcomingOccurrence> settle(
    int id, {
    required int expectedRevision,
    Money? amount,
    DateTime? at,
  }) => _db.transaction(() async {
    final existing = await _occurrence(id);
    if (existing.status != 'pending') return existing;
    _checkRevision(existing, expectedRevision);
    final actualAmount =
        amount ?? Money(existing.amountMinor, existing.currency);
    final actualDate = at ?? _clock();
    final post = existing.kind == 'expense'
        ? _ledger.addExpense
        : _ledger.addIncome;
    final transactionId = await post(
      accountId: existing.accountId,
      categoryId: existing.categoryId,
      amount: actualAmount,
      at: actualDate,
      note: existing.note,
    );
    return _updatePending(
      existing,
      UpcomingOccurrencesCompanion(
        status: const Value('posted'),
        transactionId: Value(transactionId),
        postedAmountMinor: Value(actualAmount.minor),
        postedAt: Value(actualDate),
      ),
    );
  });

  Future<UpcomingOccurrence> skip(int id, {required int expectedRevision}) =>
      _db.transaction(() async {
        final existing = await _occurrence(id);
        if (existing.status != 'pending') return existing;
        _checkRevision(existing, expectedRevision);
        return _updatePending(
          existing,
          const UpcomingOccurrencesCompanion(status: Value('skipped')),
        );
      });

  Future<UpcomingSchedule?> schedule(int id) => (_db.select(
    _db.upcomingSchedules,
  )..where((row) => row.id.equals(id))).getSingleOrNull();

  Future<UpcomingSchedule> _schedule(int id) async =>
      await schedule(id) ??
      (throw const LedgerException(
        'unknown_schedule',
        'Choose an existing schedule.',
      ));

  /// Also handles a one-time date outside the normal materialization window.
  Future<UpcomingOccurrence> cancelOneTime(int id) => _db.transaction(() async {
    final rule = await _schedule(id);
    if (rule.repeat != UpcomingRepeat.none) {
      throw const LedgerException(
        'recurring_schedule',
        'Choose one occurrence or stop the recurring schedule.',
      );
    }
    if (rule.nextDueDay case final day?) {
      await _materialize(rule, _storedDay(day));
    }
    final item = (await occurrences(scheduleId: id)).firstWhere(
      (row) => row.dueDay == rule.anchorDay,
      orElse: () => throw _stale,
    );
    return cancelOccurrence(item.id, expectedRevision: item.revision);
  });

  Future<UpcomingOccurrence> cancelOccurrence(
    int id, {
    required int expectedRevision,
  }) => _db.transaction(() async {
    final item = await _occurrence(id);
    if (item.status != 'pending') return item;
    _checkRevision(item, expectedRevision);
    return _updatePending(
      item,
      const UpcomingOccurrencesCompanion(status: Value('cancelled')),
    );
  });

  Future<UpcomingStopPreview> previewStop(int id) => _db.transaction(() async {
    final rule = await _schedule(id);
    if (rule.repeat == UpcomingRepeat.none || rule.nextDueDay == null) {
      throw const LedgerException(
        'schedule_inactive',
        'Choose an active recurring schedule.',
      );
    }
    final tomorrow = _dayKey(_localDay(_clock()).add(const Duration(days: 1)));
    return UpcomingStopPreview(rule, tomorrow, [
      for (final row in await occurrences(scheduleId: id))
        if (row.status == 'pending' && row.dueDay.compareTo(tomorrow) >= 0) row,
    ]);
  });

  /// The approved date and affected rows must still match before stopping.
  Future<int> stopSchedule(UpcomingStopPreview approved) =>
      _db.transaction(() async {
        final fresh = await previewStop(approved.schedule.id);
        if (fresh.schedule != approved.schedule ||
            fresh.tomorrow != approved.tomorrow ||
            fresh.futurePending.length != approved.futurePending.length ||
            fresh.futurePending.indexed.any(
              (row) => row.$2 != approved.futurePending[row.$1],
            )) {
          throw const LedgerException(
            'changed',
            'This schedule changed. Review the current dates.',
          );
        }
        final through = _storedDay(fresh.tomorrow)
            .subtract(const Duration(days: 1));
        await _materialize(fresh.schedule, through);
        await _db.batch((batch) {
          for (final row in fresh.futurePending) {
            batch.update(
              _db.upcomingOccurrences,
              const UpcomingOccurrencesCompanion(status: Value('cancelled')),
              where: (item) => item.id.equals(row.id),
            );
          }
          batch.update(
            _db.upcomingSchedules,
            const UpcomingSchedulesCompanion(nextDueDay: Value(null)),
            where: (rule) => rule.id.equals(fresh.schedule.id),
          );
        });
        return fresh.futurePending.length;
      });

  Future<void> _materialize(UpcomingSchedule schedule, DateTime through) async {
    final cursor = schedule.nextDueDay;
    if (cursor == null || cursor.compareTo(_dayKey(through)) > 0) return;
    final anchor = _storedDay(schedule.anchorDay);
    final recurrence = _Recurrence(anchor, schedule.repeat);
    final (days, next) = recurrence.through(_storedDay(cursor), through);
    final draft = TransactionDraft(
      kind: schedule.kind,
      accountId: schedule.accountId,
      categoryId: schedule.categoryId,
      amount: Money(schedule.amountMinor, schedule.currency),
      note: schedule.note,
      at: anchor,
    );
    await _db.batch((batch) {
      batch.insertAll(_db.upcomingOccurrences, [
        for (final day in days) _occurrenceValues(schedule.id, day, draft),
      ]);
      batch.update(
        _db.upcomingSchedules,
        UpcomingSchedulesCompanion(nextDueDay: Value(next)),
        where: (row) => row.id.equals(schedule.id),
      );
    });
  }

  Future<void> validateSchedule(TransactionDraft draft) async {
    if (draft.kind != 'expense' && draft.kind != 'income') {
      throw const LedgerException(
        'invalid_upcoming_kind',
        'Choose expense or income.',
      );
    }
    await _ledger.validateDraft(draft);
  }

  Future<UpcomingOccurrence> _occurrence(int id) async =>
      await occurrence(id) ?? (throw _stale);

  void _checkRevision(UpcomingOccurrence row, int expectedRevision) {
    if (row.revision != expectedRevision) throw _stale;
  }

  Future<UpcomingOccurrence> _updatePending(
    UpcomingOccurrence old,
    UpcomingOccurrencesCompanion changes,
  ) async {
    final count =
        await (_db.update(_db.upcomingOccurrences)..where(
              (row) =>
                  row.id.equals(old.id) &
                  row.status.equals('pending') &
                  row.revision.equals(old.revision),
            ))
            .write(changes);
    if (count != 1) throw _stale;
    return _occurrence(old.id);
  }

  static UpcomingSchedulesCompanion _scheduleValues(
    TransactionDraft draft,
    UpcomingRepeat repeat,
    String? next,
  ) => UpcomingSchedulesCompanion.insert(
    kind: draft.kind,
    accountId: draft.accountId,
    categoryId: draft.categoryId!,
    amountMinor: draft.amount.minor,
    currency: draft.amount.currency,
    note: Value(draft.note),
    anchorDay: _dayKey(_localDay(draft.at)),
    repeat: repeat,
    nextDueDay: Value(next),
  );

  static UpcomingOccurrencesCompanion _occurrenceValues(
    int scheduleId,
    String day,
    TransactionDraft draft, {
    int? revision,
  }) => UpcomingOccurrencesCompanion.insert(
    scheduleId: scheduleId,
    dueDay: day,
    kind: draft.kind,
    accountId: draft.accountId,
    categoryId: draft.categoryId!,
    amountMinor: draft.amount.minor,
    currency: draft.amount.currency,
    note: Value(draft.note),
    revision: revision == null ? const Value.absent() : Value(revision),
  );
}

// UTC DateTimes here represent calendar labels, so daylight saving has no
// effect on date differences. Ledger posting keeps its own actual timestamp.
DateTime _localDay(DateTime at) {
  final local = at.toLocal();
  return DateTime.utc(local.year, local.month, local.day);
}

DateTime _storedDay(String day) => DateTime.parse('${day}T00:00:00Z');

String _dayKey(DateTime day) => day.toIso8601String().split('T').first;

class _Recurrence {
  const _Recurrence(this.anchor, this.repeat);

  final DateTime anchor;
  final UpcomingRepeat repeat;

  DateTime? onOrAfter(DateTime day) {
    if (!day.isAfter(anchor)) return anchor;
    switch (repeat) {
      case UpcomingRepeat.none:
        return null;
      case UpcomingRepeat.weekly:
        final days = day.difference(anchor).inDays;
        return anchor.add(Duration(days: ((days + 6) ~/ 7) * 7));
      case UpcomingRepeat.monthly:
        final current = _clamped(day.year, day.month);
        return current.isBefore(day)
            ? _clamped(day.year, day.month + 1)
            : current;
      case UpcomingRepeat.yearly:
        final current = _clamped(day.year, anchor.month);
        return current.isBefore(day)
            ? _clamped(day.year + 1, anchor.month)
            : current;
    }
  }

  (List<String>, String?) through(DateTime? first, DateTime last) {
    final days = <String>[];
    var next = first;
    while (next != null && !next.isAfter(last)) {
      days.add(_dayKey(next));
      next = onOrAfter(next.add(const Duration(days: 1)));
    }
    return (days, next == null ? null : _dayKey(next));
  }

  DateTime _clamped(int year, int month) {
    final last = DateTime.utc(year, month + 1, 0).day;
    return DateTime.utc(year, month, anchor.day > last ? last : anchor.day);
  }
}
