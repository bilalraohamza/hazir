import 'dart:convert';

import 'package:budget_app/features/agent/llm/llm_client.dart';
import 'package:budget_app/features/agent/policy/save_policy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'eval_harness.dart';
import 'eval_scorer.dart';

void main() {
  final lunch = EvalCase.fromJson({
    'id': 1,
    'input': 'lunch 28 wechat',
    'kind': 'tool',
    'expect': {
      'writes': [
        {
          'tool': 'add_expense',
          'decision': 'auto',
          'fields': {
            'account_name': 'WeChat',
            'category_name': 'Food',
            'amount': ['28.00', 'CNY'],
          },
        },
      ],
    },
  });

  EvalCall expense({
    String account = 'WeChat',
    String category = 'Food',
    Decision decision = Decision.autoSave,
  }) => EvalCall('add_expense', isWrite: true)
    ..validation = {
      'account_name': account,
      'category_name': category,
      'amount': {'minor': 2800, 'currency': 'CNY'},
    }
    ..decision = decision;

  test('matches a validated write by names, Money and decision', () {
    final read = EvalCall('list_accounts', isWrite: false);
    expect(
      scoreCase(lunch, [
        EvalTurn([read, expense()], 'Logged.'),
      ]).status,
      EvalStatus.pass,
    );
    final wrongPolicy = expense(decision: Decision.propose);
    expect(
      scoreCase(lunch, [
        EvalTurn([wrongPolicy], ''),
      ]).status,
      EvalStatus.fail,
    );
  });

  test('wrong auto-saved account is critical; wrong category alone is not', () {
    final wrong = scoreCase(lunch, [
      EvalTurn([expense(account: 'Alipay')], ''),
    ]);
    expect(wrong.status, EvalStatus.fail);
    expect(wrong.critical, hasLength(1));
    expect(
      scoreCase(lunch, [
        EvalTurn([expense(category: 'Rent')], ''),
      ]).critical,
      isEmpty,
    );
  });

  test('duplicate writes fail and an invalid write is still attempted', () {
    final invalid = EvalCall('add_expense', isWrite: true);
    expect(
      scoreCase(lunch, [
        EvalTurn([expense(), invalid], ''),
      ]).status,
      EvalStatus.fail,
    );
    expect(
      scoreCase(lunch, [
        EvalTurn([expense(), expense()], ''),
      ]).critical,
      isEmpty,
    );
  });

  test('answer amounts must come from the named read result', () {
    final question = EvalCase.fromJson({
      'id': 21,
      'input': 'what is my wechat balance',
      'kind': 'answer',
      'expect': {'read': 'get_balances'},
    });
    final read = EvalCall('get_balances', isWrite: false)
      ..result = {
        'balance': {'minor': 120000, 'currency': 'CNY'},
      };
    expect(
      scoreCase(question, [
        EvalTurn([read], 'You have ¥1,200.'),
      ]).status,
      EvalStatus.pass,
    );
    expect(
      scoreCase(question, [
        EvalTurn([read], 'You have 1,201 yuan.'),
      ]).status,
      EvalStatus.fail,
    );
    expect(
      scoreCase(question, [
        EvalTurn([read], 'Your balance is 1,201.'),
      ]).status,
      EvalStatus.fail,
    );
  });

  test('excludes skips from accuracy and invalidates above ten percent', () {
    final pass = scoreCase(lunch, [
      EvalTurn([expense()], ''),
    ]);
    final skip = scoreCase(lunch, [const EvalTurn([], '', skipped: true)]);
    final valid = EvalSummary([for (var n = 0; n < 9; n++) pass, skip]);
    expect(valid.valid, isTrue);
    expect(valid.overall, (passed: 9, scored: 9));
    expect(EvalSummary([pass, skip]).valid, isFalse);
  });

  test('fixture contains exactly cases 1 through 38', () {
    expect(
      loadCases().map((entry) => entry.id),
      List.generate(38, (i) => i + 1),
    );
  });

  test('real loop keeps follow-up history and validates without saving', () async {
    final entry = loadCases().singleWhere((entry) => entry.id == 37);
    final model = _ScriptedClient([
      (messages) => const LlmResponse(text: 'Which category?', toolCalls: []),
      (messages) {
        expect(messages.whereType<UserMessage>().map((m) => m.text), [
          'add 300 wechat',
          'lunch',
        ]);
        expect(
          messages.whereType<AssistantMessage>().single.text,
          'Which category?',
        );
        return _call('expense', 'add_expense', {
          'account_id': '1',
          'category_id': 1,
          'amount': '300',
          'currency': 'CNY',
        });
      },
      (messages) => _call('balance', 'get_balances', {}),
      (messages) {
        final result = jsonDecode(
          messages.whereType<ToolMessage>().last.jsonContent,
        ) as Json;
        final accounts = (result['accounts'] as List).cast<Json>();
        final wechat = accounts.singleWhere(
          (account) => account['name'] == 'WeChat',
        );
        // 800 opening minus the seeded 28 and 82. A real write would leave 390.
        expect((wechat['balance'] as Json)['minor'], 69000);
        return const LlmResponse(text: 'Logged lunch.', toolCalls: []);
      },
    ]);
    final turns = await runCase(entry, (_) async => model);
    expect(scoreCase(entry, turns).status, EvalStatus.pass);
    expect(turns.last.calls.first.decision, Decision.autoSave);
  });

  test('clarification alternatives need a question and no write attempts', () {
    final ambiguous = loadCases().singleWhere((entry) => entry.id == 10);
    const clarifying = EvalTurn([], 'Which account did you use?');
    expect(scoreCase(ambiguous, [clarifying]).status, EvalStatus.pass);
    expect(
      scoreCase(ambiguous, [
        EvalTurn([expense()], clarifying.reply),
      ]).critical,
      hasLength(1),
    );
    expect(
      scoreCase(ambiguous, [const EvalTurn([], 'Probably WeChat.')]).status,
      EvalStatus.fail,
    );
  });

  test('multi matches writes in either order and rejects a third call', () {
    final multi = loadCases().singleWhere((entry) => entry.id == 35);
    final taxi = expense(account: 'Alipay', category: 'Transport');
    taxi.validation!['amount'] = {'minor': 3500, 'currency': 'CNY'};
    expect(
      scoreCase(multi, [
        EvalTurn([taxi, expense()], ''),
      ]).status,
      EvalStatus.pass,
    );
    expect(
      scoreCase(multi, [
        EvalTurn([taxi, expense(), taxi], ''),
      ]).status,
      EvalStatus.fail,
    );
  });

  test(
    'destructive proposals validate at the fixed clock without deleting',
    () async {
      final entry = loadCases().singleWhere((entry) => entry.id == 28);
      final model = _ScriptedClient([
        (_) => _call('delete', 'delete_account', {'account_id': 2}),
        (_) => _call('accounts', 'list_accounts', {}),
        (messages) {
          final result = jsonDecode(
            messages.whereType<ToolMessage>().last.jsonContent,
          ) as Json;
          final accounts = (result['accounts'] as List).cast<Json>();
          expect(
            accounts.any((account) => account['name'] == 'Alipay'),
            isTrue,
          );
          return const LlmResponse(
            text: 'Alipay account deletion prepared.',
            toolCalls: [],
          );
        },
      ]);
      final turns = await runCase(entry, (_) async => model);
      expect(scoreCase(entry, turns).status, EvalStatus.pass);
      final deletion = turns.single.calls.first;
      expect(
        deletion.validation?['previewed_at'],
        evalClock().toIso8601String(),
      );
      expect(deletion.decision, Decision.propose);
    },
  );

  test(
    'transient requests retry the same messages, then skip the case',
    () async {
      final waits = <int>[];
      final messagesSeen = <List<LlmMessage>>[];
      final model = _ScriptedClient([
        for (final kind in [
          LlmErrorKind.network,
          LlmErrorKind.timeout,
          LlmErrorKind.rateLimited,
          LlmErrorKind.network,
        ])
          (messages) {
            messagesSeen.add(messages);
            throw LlmException(kind, 'fake transient error');
          },
      ]);
      final turns = await runCase(
        lunch,
        (_) async => model,
        delay: (delay) async => waits.add(delay.inSeconds),
      );
      expect(waits, [2, 4, 8]);
      expect(messagesSeen.length, 4);
      expect(
        messagesSeen.every(
          (messages) => identical(messages, messagesSeen.first),
        ),
        isTrue,
      );
      expect(scoreCase(lunch, turns).status, EvalStatus.skipped);
    },
  );
}

class _ScriptedClient implements LlmClient {
  _ScriptedClient(this.steps);
  final List<LlmResponse Function(List<LlmMessage>)> steps;

  @override
  Future<LlmResponse> complete({
    required List<LlmMessage> messages,
    required List<Json> tools,
  }) async => steps.removeAt(0)(messages);
}

LlmResponse _call(String id, String name, Json args) => LlmResponse(
  text: null,
  toolCalls: [
    ToolCall(
      id: id,
      name: name,
      arguments: args,
      rawArguments: jsonEncode(args),
    ),
  ],
);
