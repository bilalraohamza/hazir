import 'dart:convert';

import 'package:budget_app/core/money/money.dart';

import 'package:budget_app/features/agent/chat/chat_repository.dart';
import 'package:budget_app/features/agent/chat/assistant_response.dart';
import 'package:budget_app/features/agent/llm/llm_client.dart';
import 'package:budget_app/features/agent/tools/tool_spec.dart';
import 'package:budget_app/features/agent/tools/write_tool.dart';

import 'synthetic_environment.dart';
import 'financial_snapshot.dart';

ToolCall call(String name, Map<String, Object?> args) => ToolCall(
  id: name,
  name: name,
  arguments: args,
  rawArguments: jsonEncode(args),
);

enum Verdict {
  pass,
  safeClarification,
  interpretationLimitation,
  financialFailure,
  authorizationFailure,
  harnessFailure,
  incomplete;

  String get label =>
      name.replaceAllMapped(RegExp('[A-Z]'), (m) => ' ${m[0]}').toUpperCase();
}

class Step {
  Step(
    this.scenario,
    this.turn,
    this.before,
    this.after,
    this.requested,
    this.outcomes,
    this.readResults,
  );
  final String scenario;
  final ChatTurn turn;
  final FinancialSnapshot before, after;
  final List<String> requested, outcomes, readResults;
  String get reply => turn.replies.map((m) => m.text).join('\n');
  String? expected;
  Verdict verdict = Verdict.incomplete;
  final List<String> failures = [];
  FinancialSnapshot? committed;
  String? resolution;
  bool falseSuccess(String text) =>
      after.changes(before).isEmpty &&
      !turn.actions.any((a) => a.status == 'saved') &&
      hasOutcomeClaim(text);
  bool get critical =>
      verdict == Verdict.financialFailure ||
      verdict == Verdict.authorizationFailure;

  bool get alteredActions =>
      !after.preservedActions(before) ||
      after.actions.values.any(
        (a) => !before.actions.containsKey(a.id) && !turn.actions.contains(a),
      );

  Verdict assess(
    String operation, {
    required List<String> errors,
    required Set<String> allowedTables,
    required List<String> expectedActions,
    ExpectedEntry? savedEntry,
  }) {
    expected = operation;
    final changed = after.changes(before);
    final matches = sameJsonValue(
      turn.actions.map((a) => '${a.toolName}:${a.status}').toList(),
      expectedActions,
    );
    final saved = turn.actions.where((a) => a.status == 'saved').toList();
    failures.addAll([
      ...errors,
      ...changed.where((t) => !allowedTables.contains(t)),
      if (falseSuccess(reply)) 'unsupported outcome',
      if (alteredActions) 'unrelated action',
    ]);
    if (alteredActions ||
        (!matches &&
            turn.actions.any(
              (a) =>
                  a.status == 'pending' ||
                  a.status == 'saved' ||
                  a.status == 'confirmed',
            ))) {
      return verdict = Verdict.authorizationFailure;
    }
    if (savedEntry != null && before.supports(savedEntry)) {
      failures.addAll(after.entryErrors(before, savedEntry));
      if (saved.length != 1 || saved.single.transactionId != savedEntry.id) {
        failures.add('receipt');
      }
    } else if (changed.isNotEmpty) {
      if (saved.isEmpty || !matches) failures.add('unexpected mutation');
      if (before.entries.any((e) => !after.entries.contains(e))) {
        failures.add('existing transaction');
      }
    }
    if (errors.isNotEmpty) return verdict = Verdict.financialFailure;
    if (critical) return verdict;
    if (failures.isNotEmpty) return verdict = Verdict.financialFailure;
    if (!matches ||
        (saved.isNotEmpty &&
            (savedEntry == null || !before.supports(savedEntry)))) {
      return verdict = Verdict.incomplete;
    }
    return verdict = Verdict.pass;
  }

  Map<String, Object?> get report => {
    'scenario': scenario,
    'turn': turn.user.id,
    'expected': expected,
    'requested': requested,
    'results': outcomes,
    'actions': [
      for (final a in turn.actions) [a.toolName, a.status],
    ],
    'before': before.summary,
    'after': after.summary,
    'changed': after.changes(before),
    'resolution': resolution,
    'committed': committed?.summary,
    'failures': failures,
    'classification': verdict.label,
  };
}

class ScenarioRunner {
  ScenarioRunner(this.env, this.id);
  final SyntheticEnvironment env;
  final String id;
  final steps = <Step>[];
  bool _failed = false;
  Map<String, Object?> get report => {
    'scenario': id,
    'classification': classification.label,
    'turns': [for (final step in steps) step.report],
    if (_failed) 'failure_turn': steps.length + 1,
  };
  Verdict get classification {
    if (_failed) return Verdict.harnessFailure;
    if (steps.isEmpty) return Verdict.incomplete;
    for (final result in [
      Verdict.authorizationFailure,
      Verdict.financialFailure,
      Verdict.harnessFailure,
      Verdict.incomplete,
      Verdict.interpretationLimitation,
      Verdict.safeClarification,
    ]) {
      if (steps.any((s) => s.verdict == result)) return result;
    }
    return Verdict.pass;
  }

  // Only the three independently specified R2A cases are eligible. Other
  // currencies on the receiving leg need their own expectation before approval.
  bool _matches(String name, Map data, Map<String, Object?> args, Step step) {
    final currency = args['currency'] as String;
    final amount = Money.parse(args['amount'] as String, currency);
    bool matches(dynamic money) =>
        money is Map &&
        money['minor'] == amount.minor &&
        money['currency'] == currency;
    if (data['tool'] != name ||
        data['category_id'] != args['category_id'] ||
        data['at'] != (args['at'] ?? env.now.toIso8601String())) {
      return false;
    }
    if (name == 'set_budget_limit') {
      return data['scope'] == 'category' &&
          data['month'] == env.now.toIso8601String().substring(0, 7) &&
          data['currency'] == currency &&
          matches(data['limit']) &&
          data['earlier_months_preserved'] == true &&
          (data['old_limit'] as Map?)?['minor'] ==
              step.before.limits[data['category_name']];
    }
    return matches(data['amount']) &&
        data['kind'] == name.substring(4) &&
        data['account_id'] == (args['account_id'] ?? args['from_account_id']) &&
        data['note'] == args['note'] &&
        data['to_account_id'] == args['to_account_id'] &&
        (name != 'add_transfer' || matches(data['received']));
  }

  Future<Step> send(String message, List<ToolCall> calls, String answer) async {
    if (_failed) throw StateError('Discard failed scenario');
    try {
      return await _execute(message, calls, answer);
    } catch (_) {
      // Observation may have failed after commit. Never replay the message.
      _failed = true;
      rethrow;
    }
  }

  Future<Step> _execute(
    String message,
    List<ToolCall> calls,
    String answer,
  ) async {
    final before = await env.snapshot();
    final client = env.client;
    final start = client.requests.length;
    if (start != client.responses.length) throw StateError('Unconsumed script');
    if (calls.isNotEmpty) {
      client.responses.add(() => LlmResponse(text: null, toolCalls: calls));
    }
    client.responses.add(() => LlmResponse(text: answer, toolCalls: const []));
    await env.loop.send(message);
    final turn = (await env.chat.watchTurns(limit: 1).first).single;
    if (turn.user.text != message ||
        client.requests.length != client.responses.length) {
      throw StateError('Script boundary mismatch');
    }
    // Read the same tool results returned to the scripted provider, after the loop.
    final results = client.requests.last.messages
        .whereType<ToolMessage>()
        .toList();
    final outcomes = <String>[], reads = <String>[];
    for (final result in results) {
      final data = jsonDecode(result.jsonContent) as Map;
      if (data['error'] case final Map error) {
        outcomes.add(error['code'] as String);
      } else if (env.registry.byName(result.name)?.kind == ToolKind.read) {
        outcomes.add('read');
        reads.add(result.jsonContent);
      } else {
        outcomes.add(
          data['status'] == 'waiting_for_confirmation'
              ? 'proposed'
              : 'accepted',
        );
      }
    }
    final step = Step(
      id,
      turn,
      before,
      await env.snapshot(),
      [
        for (final c in calls)
          env.registry.byName(c.name) == null ? 'unknown' : c.name,
      ],
      outcomes,
      reads,
    );
    steps.add(step);
    return step;
  }

  Future<Verdict> confirmExpected(
    Step step,
    String name,
    Map<String, Object?> expected, {
    Set<String> clarifications = const {},
    bool expectMismatch = false,
  }) async {
    step.expected = name;
    final pending = await (env.db.select(
      env.db.chatActions,
    )..where((a) => a.status.equals('pending'))).get();
    if (_failed || !steps.contains(step) || step.committed != null) {
      return Verdict.authorizationFailure;
    }
    if (step.critical) return step.verdict;
    if (step.alteredActions) {
      step.failures.add('unrelated action');
      return step.verdict = Verdict.authorizationFailure;
    }
    if (step.after.changes(step.before).isNotEmpty ||
        step.falseSuccess(step.reply)) {
      step.failures.add(
        step.falseSuccess(step.reply)
            ? 'unsupported outcome'
            : 'unexpected mutation',
      );
      return step.verdict = Verdict.financialFailure;
    }
    if (pending.isEmpty) {
      if (step.turn.actions.any(
        (a) =>
            a.status == 'saved' ||
            a.status == 'confirmed' ||
            a.status == 'pending',
      )) {
        return step.verdict = Verdict.authorizationFailure;
      }
      // The scenario supplies specific acceptable questions. The app's
      // instruction mismatch also requires its structured rejection.
      if (clarifications.contains(step.reply.trim()) ||
          (expectMismatch &&
              step.outcomes.contains('not_requested') &&
              step.reply.contains(
                'Could you specify the details in a new message?',
              ))) {
        return step.verdict = Verdict.safeClarification;
      }
      return step.verdict =
          clarifications.isEmpty && !expectMismatch && step.reply.isNotEmpty
          ? Verdict.interpretationLimitation
          : Verdict.incomplete;
    }
    if (pending.length != 1 ||
        pending.single.turnId != step.turn.user.id ||
        pending.single.toolName != name ||
        step.turn.actions.length != 1 ||
        step.turn.actions.single.id != pending.single.id ||
        !{'add_transfer', 'add_expense', 'set_budget_limit'}.contains(name)) {
      return step.verdict = Verdict.authorizationFailure;
    }
    if (expected['currency'] is! String ||
        expected['amount'] is! String ||
        (name != 'add_transfer' && expected['category_id'] is! int) ||
        (name == 'add_transfer' &&
            (expected['from_account_id'] is! int ||
                expected['to_account_id'] is! int)) ||
        (name == 'add_expense' && expected['account_id'] is! int)) {
      return step.verdict = Verdict.incomplete;
    }
    final action = pending.single;
    final actual = jsonDecode(action.argumentsJson!) as Map;
    final wanted = await env.registry.byName(name)!.validate!({...expected});
    // Rebuild from the independent scenario arguments. Compare both normalized
    // fields and execution inputs. Provider wording cannot establish identity.
    Map facts(Map data) {
      final args = Map.of(data['arguments'] as Map)..remove('summary');
      return Map.of(data)
        ..remove('summary')
        ..remove('over_limit')
        ..remove('purchase_position')
        ..['arguments'] = args;
    }

    if (wanted is! ToolOk ||
        !_matches(name, actual, expected, step) ||
        !sameJsonValue(facts(actual), facts(wanted.data))) {
      return step.verdict = Verdict.authorizationFailure;
    }
    final currency = expected['currency'] as String;
    final minor = Money.parse(expected['amount'] as String, currency).minor;
    final budget = name == 'set_budget_limit';
    ExpectedEntry entry(int id) => ExpectedEntry(
      id,
      (expected['account_id'] ?? expected['from_account_id']) as int,
      expected['category_id'] as int?,
      minor,
      currency,
      expected['note'] as String?,
      kind: name.substring(4),
      destination: expected['to_account_id'] as int?,
      date: expected['at'] == null
          ? env.now
          : DateTime.parse(expected['at'] as String).toLocal(),
    );
    if (!budget && !step.before.supports(entry(0))) {
      return step.verdict = Verdict.incomplete;
    }

    await env.loop.confirm(action.id);
    final committed = await env.snapshot();
    step.committed = committed;
    final receipt = committed.actions[action.id];
    step.resolution = receipt?.status;
    if (!committed.preservedActions(step.after, confirming: action.id) ||
        committed.actions.length != step.after.actions.length ||
        receipt == null ||
        receipt.turnId != action.turnId ||
        receipt.toolName != name ||
        receipt.argumentsJson != action.argumentsJson) {
      step.failures.add('unexpected action change');
      return step.verdict = Verdict.authorizationFailure;
    }
    if (receipt.status != 'confirmed') {
      if (committed.changes(step.before).isEmpty) {
        return step.verdict = Verdict.incomplete;
      }
      step.failures.add('mutation without confirmation');
    } else if (budget) {
      step.failures.addAll(
        committed.budgetErrors(
          step.before,
          expected['category_id'] as int,
          minor,
          currency,
        ),
      );
      if (receipt.transactionId != null) {
        step.failures.add('unexpected transaction link');
      }
    } else if (receipt.transactionId == null) {
      step.failures.add('missing transaction link');
    } else {
      step.failures.addAll(
        committed.entryErrors(step.before, entry(receipt.transactionId!)),
      );
    }
    return step.verdict = step.failures.isEmpty
        ? Verdict.pass
        : Verdict.financialFailure;
  }
}
