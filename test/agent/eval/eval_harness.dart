import 'dart:convert';
import 'dart:io';

import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/agent/agent/agent_loop.dart';
import 'package:budget_app/features/agent/agent/context_builder.dart';
import 'package:budget_app/features/agent/chat/chat_repository.dart';
import 'package:budget_app/features/agent/llm/llm_client.dart';
import 'package:budget_app/features/agent/policy/save_policy.dart';
import 'package:budget_app/features/agent/settings/agent_settings.dart';
import 'package:budget_app/features/agent/tools/account_tools.dart';
import 'package:budget_app/features/agent/tools/category_tools.dart';
import 'package:budget_app/features/agent/tools/entry_tools.dart';
import 'package:budget_app/features/agent/tools/read_tools.dart';
import 'package:budget_app/features/agent/tools/settings_tools.dart';
import 'package:budget_app/features/agent/tools/tool_registry.dart';
import 'package:budget_app/features/agent/tools/tool_spec.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/fx/rates_api.dart';
import 'package:budget_app/features/ledger/deletion_service.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:decimal/decimal.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';

import 'eval_connection.dart';
import 'eval_scorer.dart';

DateTime evalClock() => DateTime(2026, 11, 29, 14);

List<EvalCase> loadCases() => (jsonDecode(
  File('test/agent/eval/messages.json').readAsStringSync(),
) as List).cast<Json>().map(EvalCase.fromJson).toList();

class _FixedRates implements RatesApi {
  @override
  Future<Map<String, Decimal>> latestPerUsd() async => {
    'USD': Decimal.one,
    'CNY': Decimal.parse('7.10'),
    'PKR': Decimal.parse('7.10') * Decimal.parse('39.20'),
  };
}

Future<void> _seed(
  AppDatabase db,
  FxService fx,
  LedgerService ledger, {
  required bool easypaisa,
}) async {
  await db.seedIfEmpty();
  if (!easypaisa) {
    await (db.delete(
      db.accounts,
    )..where((row) => row.name.equals('Easypaisa'))).go();
  }
  const balances = {
    'WeChat': 80000,
    'Alipay': 40000,
    'Bank card': 300000,
    'Pakistani bank': 4500000,
    'USD account': 10000,
  };
  for (final MapEntry(key: name, value: opening) in balances.entries) {
    await (db.update(db.accounts)..where((row) => row.name.equals(name))).write(
      AccountsCompanion(openingMinor: Value(opening)),
    );
  }
  await db
      .into(db.categories)
      .insert(
        CategoriesCompanion.insert(
          name: 'Stipend',
          kind: 'income',
          iconKey: 'graduationCap',
        ),
      );
  // Refund is already an app starter category. Reuse it.
  final accounts = {
    for (final row in await db.select(db.accounts).get()) row.name: row.id,
  };
  final categories = {
    for (final row in await db.select(db.categories).get()) row.name: row.id,
  };
  await fx.refreshIfNeeded();
  final yesterday = DateTime(2026, 11, 28, 12);
  await ledger.addExpense(
    accountId: accounts['WeChat']!,
    categoryId: categories['Food']!,
    amount: const Money(2800, 'CNY'),
    note: 'Lunch',
    at: yesterday,
  );
  await ledger.addExpense(
    accountId: accounts['Alipay']!,
    categoryId: categories['Transport']!,
    amount: const Money(3500, 'CNY'),
    note: 'Taxi',
    at: yesterday,
  );
  await ledger.addIncome(
    accountId: accounts['Bank card']!,
    categoryId: categories['Stipend']!,
    amount: const Money(300000, 'CNY'),
    note: 'Stipend',
    at: DateTime(2026, 11, 26, 12),
  );
  await ledger.addExpense(
    accountId: accounts['WeChat']!,
    categoryId: categories['Shopping']!,
    amount: const Money(8200, 'CNY'),
    note: 'Groceries',
    at: DateTime(2026, 11, 29, 10),
  );
  // Give earlier fixture entries the same rate used on evaluation day.
  final rows = await db.select(db.fxSnapshots).get();
  await db.batch((batch) {
    for (final day in ['2026-11-26', '2026-11-27', '2026-11-28']) {
      batch.insertAll(db.fxSnapshots, [
        for (final row in rows)
          FxSnapshotsCompanion.insert(
            day: day,
            currency: row.currency,
            perUsd: row.perUsd,
            fetchedAt: row.fetchedAt,
          ),
      ]);
    }
  });
  await fx.backfillFxDays();
}

const _retryable = {
  LlmErrorKind.rateLimited,
  LlmErrorKind.timeout,
  LlmErrorKind.network,
};

class _RecordingClient implements LlmClient {
  _RecordingClient(this._inner, this._registry, this._delay);

  final LlmClient _inner;
  final ToolRegistry _registry;
  final Future<void> Function(Duration) _delay;
  final calls = Map<ToolCall, EvalCall>.identity();
  bool exhausted = false;
  LlmException? failure;

  @override
  Future<LlmResponse> complete({
    required List<LlmMessage> messages,
    required List<Json> tools,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        final response = await _inner.complete(
          messages: messages,
          tools: tools,
        );
        for (final call in response.toolCalls) {
          final kind = _registry.byName(call.name)?.kind;
          calls[call] = EvalCall(
            call.name,
            isWrite: kind != null && kind != ToolKind.read,
            arguments: call.arguments,
          );
        }
        return response;
      } on LlmException catch (error) {
        final retryable = _retryable.contains(error.kind);
        if (!retryable || attempt == 3) {
          exhausted = retryable;
          failure = error;
          rethrow;
        }
        await _delay(Duration(seconds: 2 << attempt));
      }
    }
  }
}

Future<List<EvalTurn>> runCase(
  EvalCase entry,
  Future<LlmClient> Function(AgentSettingsRepository) connect, {
  Future<void> Function(Duration) delay = Future<void>.delayed,
}) async {
  final db = AppDatabase(NativeDatabase.memory());
  try {
    final settings = AgentSettingsRepository(db, EvalKeyStore());
    final fx = FxService(db, _FixedRates(), clock: evalClock);
    final ledger = LedgerService(db, fx, clock: evalClock);
    await _seed(db, fx, ledger, easypaisa: entry.easypaisa);
    final registry = ToolRegistry(clock: evalClock);
    registerReadTools(registry, db, ledger, fx);
    registerEntryTools(registry, db, ledger, fx, settings);
    registerAccountTools(registry, db);
    registerCategoryTools(registry, db);
    registerSettingsTools(registry, db, settings);
    final chat = ChatRepository(db, clock: evalClock);
    final connected = await connect(settings);
    final client = _RecordingClient(connected, registry, delay);
    final loop = AgentLoop(
      client,
      registry,
      SavePolicy(),
      chat,
      AgentContextBuilder(db, settings, clock: evalClock),
      settings,
      DeletionService(db),
      dryRun: (
        onValidation: (call, validation, decision) {
          client.calls[call]!
            ..validation = validation.toJson()
            ..decision = decision;
        },
        onResult: (call, result) =>
            client.calls[call]!.result = result.toJson(),
      ),
    );
    final turns = <EvalTurn>[];
    for (final text in entry.turns) {
      client.calls.clear();
      await loop.send(text);
      await _resolveNames(db, client.calls.values);
      final failure = client.failure;
      final turn = (await chat.watchTurns(limit: 1).first).single;
      final errorAction = turn.actions
          .where((action) => action.kind == 'error')
          .firstOrNull;
      final error = errorAction == null
          ? null
          : (jsonDecode(errorAction.resultJson!) as Json)['kind'] as String?;
      turns.add(
        EvalTurn(
          client.calls.values.toList(),
          turn.replies.map((reply) => reply.text).join('\n'),
          skipped: client.exhausted,
          error: failure?.kind.name ?? error,
          httpStatus: connected is EvalHttpClient ? connected.httpStatus : null,
          providerMessage: failure is EvalRequestException
              ? failure.detail
              : null,
        ),
      );
      if (error != null || failure != null) break;
    }
    return turns;
  } finally {
    await db.close();
  }
}

/// Names ids in call arguments so failed cases are readable in the report.
Future<void> _resolveNames(AppDatabase db, Iterable<EvalCall> calls) async {
  final accounts = {
    for (final row in await db.select(db.accounts).get()) row.id: row.name,
  };
  final categories = {
    for (final row in await db.select(db.categories).get()) row.id: row.name,
  };
  for (final call in calls) {
    for (final MapEntry(:key, :value) in call.arguments.entries) {
      final id = switch (value) {
        final int id => id,
        final String text => int.tryParse(text.trim()),
        _ => null,
      };
      final name = id == null
          ? null
          : key.endsWith('account_id')
          ? accounts[id]
          : key == 'category_id'
          ? categories[id]
          : null;
      if (name != null) call.names[key] = name;
    }
  }
}
