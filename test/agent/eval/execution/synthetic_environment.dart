import 'dart:io';
import 'dart:math';

import 'package:budget_app/app/providers.dart';
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/agent/agent/agent_loop.dart';
import 'package:budget_app/features/agent/agent/context_builder.dart';
import 'package:budget_app/features/agent/chat/chat_repository.dart';
import 'package:budget_app/features/agent/llm/openai_compatible_client.dart';
import 'package:budget_app/features/agent/settings/agent_settings.dart';
import 'package:budget_app/features/agent/tools/tool_registry.dart';
import 'package:budget_app/features/budgets/budget_limit_service.dart';
import 'package:budget_app/features/fx/fx_service.dart';
import 'package:budget_app/features/fx/rates_api.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/upcoming/upcoming_service.dart';
import 'package:decimal/decimal.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../fakes.dart';
import '../eval_connection.dart' show EvalKeyStore;
import 'financial_snapshot.dart';

class _Rates implements RatesApi {
  @override
  Future<Map<String, Decimal>> latestPerUsd() async => {
    'USD': Decimal.one,
    'CNY': Decimal.parse('7.10'),
    'PKR': Decimal.parse('278.32'),
  };
}

class SyntheticEnvironment {
  SyntheticEnvironment._(this.folder, this.now);
  final Directory? folder;
  final DateTime now;
  static const standard = {
    'Bank card': 500000,
    'WeChat': 200000,
    'Alipay': 100000,
    'Pakistani bank': 10000000,
    'USD account': 50000,
  };
  final _token = List.generate(
    24,
    (_) => Random.secure().nextInt(256),
  ).join('-');
  File get _marker => File('${folder!.path}/owner');
  File get _file => File('${folder!.path}/scenario.sqlite');
  late AppDatabase db;
  late ProviderContainer container;
  late FakeLlmClient client;
  late Map<String, int> _accounts, _categories;
  int account(String name) => _accounts[name]!;
  int category(String name) => _categories[name]!;
  AgentLoop get loop => container.read(agentLoopProvider);
  ToolRegistry get registry => container.read(toolRegistryProvider);
  LedgerService get ledger => container.read(ledgerServiceProvider);
  ChatRepository get chat => container.read(chatRepositoryProvider);
  BudgetLimitService get budgets => container.read(budgetLimitServiceProvider);
  UpcomingService get upcoming => container.read(upcomingServiceProvider);
  Future<FinancialSnapshot> snapshot() =>
      FinancialSnapshot.capture(db, ledger, budgets, now);
  bool _open = false;
  bool _closed = false;
  static Future<SyntheticEnvironment> create({
    bool persistent = false,
    Map<String, int> openings = standard,
    DateTime? date,
  }) async {
    final now = date ?? DateTime(2026, 11, 29, 14);
    if (now.timeZoneOffset != const Duration(hours: 8)) {
      throw StateError('Use a UTC+08:00 local clock.');
    }
    final env = SyntheticEnvironment._(
      persistent ? await Directory.systemTemp.createTemp('hazir-r2-') : null,
      now,
    );
    try {
      if (persistent) {
        await env._marker.writeAsString(env._token, flush: true);
        await env._file.create(exclusive: true);
      }
      await env._start(openings);
      return env;
    } catch (_) {
      await env.close();
      rethrow;
    }
  }

  void _verify() {
    if (folder == null ||
        _closed ||
        FileSystemEntity.typeSync(folder!.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        FileSystemEntity.typeSync(_marker.path, followLinks: false) !=
            FileSystemEntityType.file ||
        _marker.readAsStringSync() != _token ||
        FileSystemEntity.typeSync(_file.path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw StateError('Unowned evaluation database');
    }
  }

  Future<void> _start(Map<String, int>? openings) async {
    if (folder != null) _verify();
    db = AppDatabase(
      folder == null ? NativeDatabase.memory() : NativeDatabase(_file),
    );
    final fx = FxService(db, _Rates(), clock: () => now);
    final settings = AgentSettingsRepository(db, EvalKeyStore());
    client = FakeLlmClient([]);
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        fxServiceProvider.overrideWithValue(fx),
        ledgerServiceProvider.overrideWithValue(
          LedgerService(db, fx, clock: () => now),
        ),
        upcomingClockProvider.overrideWithValue(() => now),
        agentSettingsRepositoryProvider.overrideWithValue(settings),
        llmClientProvider.overrideWithValue(client),
        agentContextBuilderProvider.overrideWithValue(
          AgentContextBuilder(db, settings, clock: () => now),
        ),
        chatRepositoryProvider.overrideWithValue(
          ChatRepository(db, clock: () => now),
        ),
        reminderBridgeProvider.overrideWith(
          (_) => throw StateError('No Android bridge in evaluation'),
        ),
      ],
    );
    _open = true;
    if (openings != null) {
      await db.seedIfEmpty();
      for (final e in openings.entries) {
        final count =
            await (db.update(db.accounts)..where((a) => a.name.equals(e.key)))
                .write(AccountsCompanion(openingMinor: Value(e.value)));
        if (count != 1) throw StateError('Unknown synthetic account');
      }
      await fx.refreshIfNeeded();
    }
    _accounts = {
      for (final a in await db.select(db.accounts).get()) a.name: a.id,
    };
    _categories = {
      for (final c in await db.select(db.categories).get())
        if (c.kind == 'expense') c.name: c.id,
    };
  }

  Future<void> _shutdown() async {
    if (!_open) return;
    container.dispose();
    await db.close();
    _open = false;
  }

  Future<void> reopen() async {
    _verify();
    await _shutdown();
    await _start(null);
  }

  Future<void> close() async {
    if (_closed) return;
    await _shutdown();
    if (folder != null) {
      _verify();
      // Never recursively remove an arbitrary tree or follow a link.
      for (final suffix in ['-wal', '-shm', '-journal', '']) {
        final file = File('${_file.path}$suffix');
        if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await file.delete();
        }
      }
      await _marker.delete();
      await folder!.delete();
    }
    _closed = true;
  }
}
