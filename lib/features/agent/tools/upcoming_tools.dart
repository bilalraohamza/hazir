import '../../../core/money/money.dart';
import '../../../data/db/app_database.dart';
import '../../budgets/budget_save_service.dart';
import '../../ledger/ledger_service.dart';
import '../../upcoming/upcoming_service.dart';
import 'tool_args.dart';
import 'tool_registry.dart';
import 'tool_spec.dart';
import 'write_tool.dart';

const _schedule = 'schedule_id';
const _occurrence = 'occurrence_id';
const _targets = {
  _schedule: 'Schedule ID from get_upcoming. Use for a one-time schedule or a whole rule.',
  _occurrence: 'Occurrence ID from get_upcoming. Use for a single date.',
};
const _fields = {
  'kind': 'Expense or income.',
  'account_id': 'Active account ID.',
  'category_id': 'Active category ID matching the kind.',
  'amount': 'Positive amount as a decimal string.',
  'currency': 'Currency code.',
  'due_day': 'First local due day in YYYY-MM-DD.',
  'repeat':
      'None, weekly, monthly or yearly. Defaults to none for a new schedule.',
  'note': 'Optional note. An empty note clears the existing note.',
};

void registerUpcomingTools(
  ToolRegistry registry,
  AppDatabase db,
  UpcomingService service,
  BudgetSaveService saves, {
  DateTime Function()? clock,
}) {
  final tools = _UpcomingTools(db, service, saves, clock ?? registry.clock);
  registry.register(
    ToolSpec(
      name: 'get_upcoming',
      kind: ToolKind.read,
      description: 'List overdue and upcoming items, current schedules, and their IDs and due dates.',
      parameters: {
        'type': 'object',
        'properties': {
          'through': {
            'type': 'string',
            'description':
                'Inclusive local YYYY-MM-DD. Defaults to 30 days ahead.',
          },
          'kind': {
            'type': 'string',
            'enum': ['expense', 'income'],
          },
        },
      },
      run: tools.read,
    ),
  );
  void write(
    String name,
    String description,
    Map<String, String> fields,
    Future<WriteAction> Function(WriteArgs) prepare, {
    List<String> required = const [],
    ToolKind kind = ToolKind.write,
    bool freezeDate = false,
  }) => registerWriteTool(
    registry,
    db,
    name,
    description,
    fields,
    prepare,
    clock: tools.clock,
    required: required,
    kind: kind,
    freezeEntryDate: freezeDate,
  );
  write(
    'move_upcoming_account_links',
    'Move all active schedules and pending Upcoming items from one account to an explicitly chosen active account in the same currency. Requires confirmation. Does not delete the source account or transfer money.',
    {
      'account_id': 'Source account ID.',
      'to_account_id': 'Explicitly chosen destination account ID.',
    },
    tools.moveAccountLinks,
    required: ['account_id', 'to_account_id'],
  );
  write(
    'add_upcoming_item',
    'Schedule an expense or expected income without posting it.',
    _fields,
    tools.add,
    required: [
      'kind',
      'account_id',
      'category_id',
      'amount',
      'currency',
      'due_day',
    ],
  );
  write(
    'update_upcoming_item',
    'Change one pending occurrence or a whole schedule. Supply exactly one ID.',
    {..._targets, ..._fields},
    tools.edit,
  );
  write(
    'delete_upcoming_item',
    'Cancel one item by occurrence ID or one-time schedule ID. A recurring schedule ID stops the whole rule from tomorrow. Ask if the scope is ambiguous.',
    _targets,
    tools.remove,
    kind: ToolKind.destructive,
  );
  write(
    'mark_upcoming_paid',
    'Record a pending expense as Paid or expected income as Received.',
    {
      _occurrence: _targets[_occurrence]!,
      'amount': 'Optional actual amount in the occurrence currency, as a decimal string.',
      'at': 'Optional local actual payment or receipt date and time. Defaults to today.',
    },
    (args) => tools.resolve(args, pay: true),
    required: [_occurrence],
    freezeDate: true,
  );
  write(
    'skip_upcoming',
    'Skip a single occurrence without changing its schedule or posting an entry.',
    {_occurrence: _targets[_occurrence]!},
    (args) => tools.resolve(args, pay: false),
    required: [_occurrence],
  );
}

class _UpcomingTools {
  const _UpcomingTools(this.db, this.service, this.saves, this.clock);
  final AppDatabase db;
  final UpcomingService service;
  final BudgetSaveService saves;
  final DateTime Function() clock;

  Future<ToolResult> read(Map<String, Object?> input) async {
    try {
      final args = WriteArgs(input, clock);
      final now = args.effectiveInputDate;
      final through = args.has('through')
          ? _localDay(args, 'through')
          : DateTime(now.year, now.month, now.day + 30);
      final kind = args.optionalText('kind');
      if (kind != null) _kind(kind);
      return await db.transaction(() async {
        await service.materializeThrough(through);
        final overview = await service.readOverview(through);
        return ToolOk({
          'through': _dayKey(through),
          'pending': [
            for (final row in overview.pending)
              if (kind == null || row.kind == kind)
                {
                  ..._item(row),
                  ..._references(
                    overview.accounts[row.accountId],
                    overview.categories[row.categoryId],
                  ),
                },
          ],
          'schedules': [
            for (final rule in overview.schedules)
              if (kind == null || rule.kind == kind)
                {
                  ..._rule(rule),
                  ..._references(
                    overview.accounts[rule.accountId],
                    overview.categories[rule.categoryId],
                  ),
                  'next_due_day': overview.nextPendingDays[rule.id],
                },
          ],
        });
      });
    } on ToolError catch (error) {
      return error;
    }
  }

  Future<WriteAction> add(WriteArgs args) async {
    final draft = _draft(args, due: _localDay(args, 'due_day'));
    final repeat = _repeat(args);
    await service.validateSchedule(draft);
    final names = await _names(draft.accountId, draft.categoryId!);
    final summary =
        'Schedule ${formatMoney(draft.amount)} ${draft.kind} for ${_dayKey(draft.at)}';
    final details = {..._draftJson(draft), ...names, 'repeat': repeat.name};
    return _action(
      summary,
      details,
      () async => ToolOk({
        ...details,
        'schedule_id': await service.createSchedule(draft, repeat: repeat),
      }),
    );
  }

  Future<WriteAction> moveAccountLinks(WriteArgs args) async {
    final assumed = args.input['assumed'];
    if (assumed is List &&
        (assumed.contains('to_account_id') || assumed.contains('account_id'))) {
      throw const ToolError(
        'invalid_move_destination',
        'Choose the source and destination before moving Upcoming items.',
      );
    }
    final preview = await service.previewAccountMove(
      args.id('account_id'),
      args.id('to_account_id'),
    );
    if (preview.isEmpty) {
      throw const ToolError(
        'no_upcoming_links',
        'There are no Upcoming items left to move.',
      );
    }
    final summary =
        'Move Upcoming from ${preview.source.name} to ${preview.destination.name}';
    final data = <String, Object?>{
      'account_id': preview.source.id,
      'account_name': preview.source.name,
      'to_account_id': preview.destination.id,
      'to_account_name': preview.destination.name,
      'confirm_label': 'Confirm move',
      'schedules': [
        for (final rule in preview.schedules)
          {..._rule(rule), 'next_due_day': rule.nextDueDay},
      ],
      'pending': [
        for (final item in preview.pending) _item(item),
        for (final date in preview.due)
          {..._rule(date.schedule), 'due_day': date.day, 'status': 'pending'},
      ],
    };
    return _action(summary, data, () async {
      final moved = await service.moveAccountLinks(preview);
      return ToolOk({
        ...data,
        'status': 'moved',
        'schedule_count': moved.schedules,
        'item_count': moved.items,
      });
    });
  }

  Future<WriteAction> edit(WriteArgs args) async {
    final (rule, item) = await _target(args);
    if (item != null) {
      if (item.status != 'pending') return _resolved(item);
      if (args.has('repeat') || args.has('due_day') || args.has('kind')) {
        throw const ToolError(
          'occurrence_fields',
          'Edit the schedule to change its repeat rule, kind or due date.',
        );
      }
      final draft = _draft(args, due: DateTime.parse(item.dueDay), item: item);
      await service.validateSchedule(draft);
      final names = await _names(draft.accountId, draft.categoryId!);
      final summary =
          'Edit the ${item.dueDay} item to ${formatMoney(draft.amount)}';
      return _action(
        summary,
        {
          'before': {
            ..._item(item),
            ...await _names(item.accountId, item.categoryId),
          },
          'after': {..._draftJson(draft), ...names},
        },
        () async => ToolOk(
          _item(
            await service.editOccurrence(
              item.id,
              expectedRevision: item.revision,
              accountId: draft.accountId,
              categoryId: draft.categoryId!,
              amount: draft.amount,
              note: draft.note,
            ),
          ),
        ),
      );
    }
    final current = rule!;
    if (current.repeat != UpcomingRepeat.none && current.nextDueDay == null) {
      throw const ToolError(
        'schedule_stopped',
        'This recurring schedule has stopped.',
      );
    }
    final tomorrow = _tomorrow();
    final draft = _draft(
      args,
      due: args.has('due_day')
          ? _localDay(args, 'due_day')
          : DateTime.parse(current.anchorDay),
      rule: current,
    );
    final repeat = _repeat(args, current.repeat);
    if (repeat == UpcomingRepeat.none && draft.at.isBefore(tomorrow)) {
      throw const ToolError(
        'past_due',
        'Choose a future schedule date, or edit the pending item separately.',
      );
    }
    await service.validateSchedule(draft);
    final after = {
      ..._draftJson(draft),
      ...await _names(draft.accountId, draft.categoryId!),
      'repeat': repeat.name,
    };
    final effects = <Map<String, Object?>>[];
    for (final change in await service.previewScheduleEdit(
      current,
      draft,
      repeat,
    )) {
      final old = change.before;
      final different =
          old != null &&
          (old.amountMinor != current.amountMinor ||
              old.currency != current.currency ||
              old.accountId != current.accountId ||
              old.categoryId != current.categoryId ||
              old.note != current.note ||
              old.kind != current.kind);
      effects.add({
        'operation': change.operation,
        'day': change.day,
        'different': different,
        if (old != null)
          'before': {
            ..._item(old),
            ...await _names(old.accountId, old.categoryId),
          },
        if (old == null && change.operation == 'updated')
          'before': {
            ..._rule(current),
            ...await _names(current.accountId, current.categoryId),
          },
      });
    }
    final summary =
        'Edit the schedule to ${formatMoney(draft.amount)} starting ${_dayKey(tomorrow)}';
    return _action(
      summary,
      {
        'before': {
          ..._rule(current),
          ...await _names(current.accountId, current.categoryId),
        },
        'after': after,
        'effects': effects,
        'effective_day': _dayKey(tomorrow),
      },
      () async {
        await service.editSchedule(current.id, draft, repeat: repeat);
        return ToolOk({
          'schedule_id': current.id,
          ...after,
          'effective_day': _dayKey(tomorrow),
        });
      },
    );
  }

  Future<WriteAction> remove(WriteArgs args) async {
    final (rule, item) = await _target(args);
    if (item != null) {
      if (item.status != 'pending') return _resolved(item);
      final summary = 'Cancel the ${item.dueDay} occurrence';
      return _action(
        summary,
        {
          ..._item(item),
          ...await _names(item.accountId, item.categoryId),
          'confirm_label': 'Cancel occurrence',
          'warning': 'Only this date will be cancelled.',
        },
        () async => ToolOk(
          _item(
            await service.cancelOccurrence(
              item.id,
              expectedRevision: item.revision,
            ),
          ),
        ),
      );
    }
    final current = rule!;
    final names = await _names(current.accountId, current.categoryId);
    if (current.repeat == UpcomingRepeat.none) {
      final items = await service.occurrences(scheduleId: current.id);
      final existing = items
          .where((row) => row.dueDay == current.anchorDay)
          .firstOrNull;
      if (existing != null && existing.status != 'pending') {
        return _resolved(existing);
      }
      final summary = 'Cancel the one-time item due ${current.anchorDay}';
      return _action(summary, {
        ..._rule(current),
        ...names,
        if (existing != null) 'item': _item(existing),
        'confirm_label': 'Cancel item',
      }, () async => ToolOk(_item(await service.cancelOneTime(current.id))));
    }
    if (current.nextDueDay == null) {
      final result = ToolOk({
        'status': 'stopped',
        'schedule_id': current.id,
        'already_resolved': true,
      });
      return WriteAction(
        'Schedule already stopped',
        {},
        () async => result,
        resolved: result,
      );
    }
    final stop = await service.previewStop(current.id);
    final count = stop.futurePending.length;
    final summary = 'Stop the recurring schedule from ${stop.tomorrow}';
    return _action(
      summary,
      {
        ..._rule(current),
        ...names,
        'effective_day': stop.tomorrow,
        'affected': stop.futurePending.map(_item).toList(),
        'confirm_label': 'Stop schedule',
        'warning':
            '$count generated future dates will be cancelled. Today and overdue items stay pending.',
      },
      () async => ToolOk({
        'schedule_id': current.id,
        'effective_day': stop.tomorrow,
        'status': 'stopped',
        'cancelled_count': await service.stopSchedule(stop),
      }),
    );
  }

  Future<WriteAction> resolve(WriteArgs args, {required bool pay}) async {
    final item = await _getItem(args.id(_occurrence));
    if (item.status != 'pending') return _resolved(item);
    final amount = args.has('amount')
        ? _positive(args.amount('amount', item.currency))
        : Money(item.amountMinor, item.currency);
    final names = await _names(item.accountId, item.categoryId);
    final verb = pay ? (item.kind == 'expense' ? 'Pay' : 'Receive') : 'Skip';
    if (pay) {
      await service.validateSchedule(
        TransactionDraft(
          kind: item.kind,
          accountId: item.accountId,
          categoryId: item.categoryId,
          amount: amount,
          at: args.at,
          note: item.note,
        ),
      );
    }
    final summary = pay
        ? '$verb ${formatMoney(amount)} on ${_dayKey(args.at)} for the ${item.dueDay} item'
        : 'Skip the item due ${item.dueDay}';
    return _action(
      summary,
      {
        ..._item(item),
        ...names,
        'confirm_label': verb,
        if (pay) 'actual_amount': moneyJson(amount),
        if (!pay) 'warning': 'The next scheduled item keeps its due date.',
      },
      () async {
        if (!pay) {
          return ToolOk(
            _item(await service.skip(item.id, expectedRevision: item.revision)),
          );
        }
        final saved = await saves.settle(
          service,
          item.id,
          expectedRevision: item.revision,
          amount: amount,
          at: args.at,
        );
        return ToolOk({
          ..._item(saved.value),
          if (saved.warning case final warning?)
            'budget_warning': warning.toJson(),
        });
      },
    );
  }

  Future<(UpcomingSchedule?, UpcomingOccurrence?)> _target(
    WriteArgs args,
  ) async {
    if (args.has(_schedule) == args.has(_occurrence)) {
      throw const ToolError(
        'ambiguous_target',
        'Choose exactly one schedule or occurrence.',
      );
    }
    if (args.has(_occurrence)) {
      return (null, await _getItem(args.id(_occurrence)));
    }
    final id = args.id(_schedule);
    final rule = await service.schedule(id);
    if (rule == null) {
      throw const ToolError(
        'not_found',
        'This schedule is no longer available.',
      );
    }
    return (rule, null);
  }

  Future<UpcomingOccurrence> _getItem(int id) async =>
      await service.occurrence(id) ??
      (throw const ToolError(
        'not_found',
        'This upcoming item is no longer available.',
      ));

  TransactionDraft _draft(
    WriteArgs args, {
    required DateTime due,
    UpcomingSchedule? rule,
    UpcomingOccurrence? item,
  }) {
    final account = args.has('account_id')
        ? args.id('account_id')
        : item?.accountId ?? rule?.accountId ?? args.id('account_id');
    final category = args.has('category_id')
        ? args.id('category_id')
        : item?.categoryId ?? rule?.categoryId ?? args.id('category_id');
    final oldCurrency = item?.currency ?? rule?.currency;
    final currency = args.has('currency')
        ? args.currency()
        : oldCurrency ?? args.currency();
    if (oldCurrency != null && currency != oldCurrency && !args.has('amount')) {
      throw const ToolError(
        'missing_argument',
        'Enter an amount in the new currency.',
      );
    }
    final amount = args.has('amount') || oldCurrency == null
        ? _positive(args.amount('amount', currency))
        : Money(item?.amountMinor ?? rule!.amountMinor, currency);
    final note = args.has('note')
        ? args.optionalText('note')?.trim()
        : item?.note ?? rule?.note;
    return TransactionDraft(
      kind: _kind(
        args.optionalText('kind') ??
            item?.kind ??
            rule?.kind ??
            args.text('kind'),
      ),
      accountId: account,
      categoryId: category,
      amount: amount,
      at: due,
      note: note?.isEmpty == true ? null : note,
    );
  }

  DateTime _tomorrow() {
    final today = clock().toLocal();
    return DateTime(today.year, today.month, today.day + 1);
  }

  Future<Map<String, Object?>> _names(int account, int category) async =>
      _references(
        await (db.select(
          db.accounts,
        )..where((row) => row.id.equals(account))).getSingleOrNull(),
        await (db.select(
          db.categories,
        )..where((row) => row.id.equals(category))).getSingleOrNull(),
      );
}

String _kind(String kind) {
  if (kind == 'expense' || kind == 'income') return kind;
  throw const ToolError('invalid_kind', 'Choose expense or income.');
}

UpcomingRepeat _repeat(
  WriteArgs args, [
  UpcomingRepeat fallback = UpcomingRepeat.none,
]) {
  final input = args.optionalText('repeat');
  if (input == null) return fallback;
  return UpcomingRepeat.values
          .where((rule) => rule.name == input)
          .firstOrNull ??
      (throw const ToolError(
        'invalid_repeat',
        'Choose none, weekly, monthly or yearly.',
      ));
}

DateTime _localDay(WriteArgs args, String name) {
  final text = args.text(name);
  if (!RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}$').hasMatch(text)) {
    throw ToolError('invalid_date', 'Use a local YYYY-MM-DD date for $name.');
  }
  return args.checked<DateTime>(optionalDate(args.input, name)!);
}

String _dayKey(DateTime value) =>
    value.toLocal().toIso8601String().split('T').first;

Money _positive(Money amount) {
  if (amount.minor > 0) return amount;
  throw const ToolError('invalid_amount', 'Enter a positive amount.');
}

Map<String, Object?> _references(Account? account, Category? category) => {
  'account_name': account?.name ?? 'Deleted account',
  'category_name': category?.name ?? 'Deleted category',
  'posting_blocked':
      account == null ||
      account.archived ||
      category == null ||
      category.archived,
};

Map<String, Object?> _draftJson(TransactionDraft draft) => {
  'kind': draft.kind,
  'due_day': _dayKey(draft.at),
  'amount': moneyJson(draft.amount),
  'account_id': draft.accountId,
  'category_id': draft.categoryId,
  'note': draft.note,
};

Map<String, Object?> _rule(UpcomingSchedule rule) => {
  'schedule_id': rule.id,
  'kind': rule.kind,
  'repeat': rule.repeat.name,
  'due_day': rule.anchorDay,
  'amount': moneyJson(Money(rule.amountMinor, rule.currency)),
  'account_id': rule.accountId,
  'category_id': rule.categoryId,
  'note': rule.note,
  'stopped': rule.repeat != UpcomingRepeat.none && rule.nextDueDay == null,
};

Map<String, Object?> _item(UpcomingOccurrence item) => {
  'occurrence_id': item.id,
  'schedule_id': item.scheduleId,
  'revision': item.revision,
  'kind': item.kind,
  'due_day': item.dueDay,
  'status': item.status,
  'amount': moneyJson(Money(item.amountMinor, item.currency)),
  'account_id': item.accountId,
  'category_id': item.categoryId,
  'note': item.note,
  'transaction_id': ?item.transactionId,
  if (item.postedAmountMinor case final amount?)
    'posted_amount': moneyJson(Money(amount, item.currency)),
  if (item.postedAt case final date?)
    'posted_at': date.toLocal().toIso8601String(),
};

WriteAction _action(
  String summary,
  Map<String, Object?> data,
  Future<ToolOk> Function() write,
) => WriteAction(summary, {...data, 'summary': summary}, write);

WriteAction _resolved(UpcomingOccurrence row) {
  final result = ToolOk({..._item(row), 'already_resolved': true});
  return WriteAction(
    'This item was already resolved',
    {},
    () async => result,
    resolved: result,
  );
}
