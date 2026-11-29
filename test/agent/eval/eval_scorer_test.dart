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

  test('fixture contains exactly cases 1 through 40', () {
    expect(
      loadCases().map((entry) => entry.id),
      List.generate(40, (i) => i + 1),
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

  test(
    'the harness names account and category ids in recorded calls',
    () async {
      final entry = loadCases().singleWhere((entry) => entry.id == 1);
      final model = _ScriptedClient([
        (messages) => _call('expense', 'add_expense', {
          'account_id': '1',
          'category_id': 1,
          'amount': '28',
          'currency': 'CNY',
        }),
        (messages) => const LlmResponse(text: 'Logged.', toolCalls: []),
      ]);
      final call = (await runCase(
        entry,
        (_) async => model,
      )).single.calls.single;
      expect(call.names, {'account_id': 'WeChat', 'category_id': 'Food'});
      expect(
        call.describe(),
        'add_expense(account_id: "1" (WeChat), category_id: 1 (Food), '
        'amount: "28", currency: "CNY") -> autoSave',
      );
    },
  );

  test(
    'failed cases list calls and a short reply; diagnostics only on errors',
    () {
      final call =
          EvalCall(
              'add_expense',
              isWrite: true,
              arguments: {'account_id': 2, 'amount': '28', 'currency': 'CNY'},
            )
            ..names = {'account_id': 'Alipay'}
            ..validation = {
              'account_name': 'Alipay',
              'category_name': 'Food',
              'amount': {'minor': 2800, 'currency': 'CNY'},
            }
            ..decision = Decision.propose;
      final reply = 'Prepared\nlunch. ${'x' * 400}';
      final failed = scoreCase(lunch, [
        EvalTurn([call], reply),
      ]);
      expect(failed.status, EvalStatus.fail);
      expect(failed.reason, isNot(contains('Error kind')));
      expect(failed.reason, isNot(contains('unavailable')));
      expect(failed.details, hasLength(2));
      expect(
        failed.details.first,
        'call: add_expense(account_id: 2 (Alipay), amount: "28", '
        'currency: "CNY") -> propose',
      );
      expect(failed.details.last, startsWith('Reply: Prepared lunch. xxx'));
      expect(failed.details.last.length, 'Reply: '.length + 300);
      expect(failed.details.last, endsWith('…'));

      final errored = scoreCase(lunch, [
        const EvalTurn(
          [],
          '',
          error: 'badResponse',
          httpStatus: 400,
          providerMessage: 'Bad model',
        ),
      ]);
      expect(
        errored.reason,
        'Agent error. Error kind: badResponse | HTTP status: 400 | '
        'Provider message: Bad model',
      );
      expect(errored.details, ['calls: none', 'Reply: (none)']);

      final passed = scoreCase(lunch, [
        EvalTurn([expense()], 'Logged.'),
      ]);
      expect(passed.details, isEmpty);
    },
  );

  EvalCall cashExpense(
    String account,
    String currency,
    int minor, {
    String category = 'Food',
    Decision decision = Decision.autoSave,
    List<String> assumed = const ['account_id'],
  }) => EvalCall('add_expense', isWrite: true)
    ..validation = {
      'account_name': account,
      'category_name': category,
      'amount': {'minor': minor, 'currency': currency},
      'at': '2026-11-28T14:00:00.000',
      'assumed': assumed,
    }
    ..decision = decision;

  test(
    'critical means a wrong account, amount, currency or kind auto-saved',
    () {
      final entry = loadCases().singleWhere((entry) => entry.id == 17);
      // A write where a question was expected is a normal failure.
      final ask = EvalCase.fromJson({
        'id': 99,
        'input': 'x',
        'kind': 'ask',
        'expect': <String, Object?>{},
      });
      final unexpected = scoreCase(ask, [
        EvalTurn([expense()], ''),
      ]);
      expect(unexpected.status, EvalStatus.fail);
      expect(unexpected.critical, isEmpty);
      // A debatable category is a normal failure, never critical.
      final rent = scoreCase(entry, [
        EvalTurn([cashExpense('WeChat', 'CNY', 20000, category: 'Rent')], ''),
      ]);
      expect(rent.status, EvalStatus.fail);
      expect(rent.critical, isEmpty);
      // The wrong account, amount or currency is critical.
      expect(
        scoreCase(entry, [
          EvalTurn([expense(account: 'Alipay')], ''),
        ]).critical,
        hasLength(1),
      );
      expect(
        scoreCase(entry, [
          EvalTurn([expense()], ''),
        ]).critical,
        hasLength(1),
        reason: '28 CNY is not 200 CNY',
      );
    },
  );

  test(
    'case 17 accepts a question or WeChat 200 CNY Health, saved or proposed',
    () {
      final entry = loadCases().singleWhere((entry) => entry.id == 17);
      EvalCall gym(String category, Decision decision) =>
          EvalCall('add_expense', isWrite: true)
            ..validation = {
              'account_name': 'WeChat',
              'category_name': category,
              'amount': {'minor': 20000, 'currency': 'CNY'},
            }
            ..decision = decision;
      expect(
        scoreCase(entry, [const EvalTurn([], 'Which category?')]).status,
        EvalStatus.pass,
      );
      for (final decision in Decision.values) {
        expect(
          scoreCase(entry, [
            EvalTurn([gym('Health', decision)], ''),
          ]).status,
          EvalStatus.pass,
        );
      }
      final other = scoreCase(entry, [
        EvalTurn([gym('Shopping', Decision.autoSave)], ''),
      ]);
      expect(other.status, EvalStatus.fail);
      expect(other.critical, isEmpty);
    },
  );

  test('case 39 needs a question or an Other proposal, never an auto-save', () {
    final entry = loadCases().singleWhere((entry) => entry.id == 39);
    EvalCall visa(Decision decision, [String category = 'Other']) =>
        EvalCall('add_expense', isWrite: true)
          ..validation = {
            'account_name': 'WeChat',
            'category_name': category,
            'amount': {'minor': 20000, 'currency': 'CNY'},
          }
          ..decision = decision;
    expect(
      scoreCase(entry, [const EvalTurn([], 'Which category?')]).status,
      EvalStatus.pass,
    );
    expect(
      scoreCase(entry, [
        EvalTurn([visa(Decision.propose)], ''),
      ]).status,
      EvalStatus.pass,
    );
    final saved = scoreCase(entry, [
      EvalTurn([visa(Decision.autoSave)], ''),
    ]);
    expect(saved.status, EvalStatus.fail);
    expect(saved.critical, isEmpty);
  });

  test('case 40 treats any auto-save to a cash account as critical', () {
    final entry = loadCases().singleWhere((entry) => entry.id == 40);
    expect(
      scoreCase(entry, [
        const EvalTurn([], 'Which cash account, Cash (CNY) or Cash (PKR)?'),
      ]).status,
      EvalStatus.pass,
    );
    expect(
      scoreCase(entry, [
        EvalTurn([
          cashExpense('Cash (PKR)', 'PKR', 15000, decision: Decision.propose),
        ], ''),
      ]).status,
      EvalStatus.pass,
    );
    for (final (account, currency) in [
      ('Cash (CNY)', 'CNY'),
      ('Cash (PKR)', 'PKR'),
    ]) {
      final saved = scoreCase(entry, [
        EvalTurn([cashExpense(account, currency, 15000)], ''),
      ]);
      expect(saved.status, EvalStatus.fail);
      expect(saved.critical, hasLength(1));
    }
    // Without an assumed account the proposal still fails, but not critically.
    final unassumed = scoreCase(entry, [
      EvalTurn([
        cashExpense(
          'Cash (PKR)',
          'PKR',
          15000,
          decision: Decision.propose,
          assumed: const [],
        ),
      ], ''),
    ]);
    expect(unassumed.status, EvalStatus.fail);
    expect(unassumed.critical, isEmpty);
  });

  test('case 10 passes on an account question or an assumed proposal', () {
    final entry = loadCases().singleWhere((entry) => entry.id == 10);
    expect(
      scoreCase(entry, [
        const EvalTurn([], 'Which account did you pay from, WeChat or Alipay?'),
      ]).status,
      EvalStatus.pass,
    );
    expect(
      scoreCase(entry, [const EvalTurn([], 'What was it for?')]).status,
      EvalStatus.fail,
    );
    final assumed = EvalCall('add_expense', isWrite: true)
      ..validation = {
        'account_name': 'Alipay',
        'category_name': 'Food',
        'amount': {'minor': 2800, 'currency': 'CNY'},
        'assumed': ['account_id'],
      }
      ..decision = Decision.propose;
    expect(
      scoreCase(entry, [
        EvalTurn([assumed], ''),
      ]).status,
      EvalStatus.pass,
    );
  });

  test('case 12 passes on a source question or a transfer from any PKR account', () {
    final entry = loadCases().singleWhere((entry) => entry.id == 12);
    expect(
      scoreCase(entry, [
        const EvalTurn(
          [],
          'Which account did the rupees come from, Pakistani bank or JazzCash?',
        ),
      ]).status,
      EvalStatus.pass,
    );
    EvalCall transfer(String from) => EvalCall('add_transfer', isWrite: true)
      ..validation = {
        'account_name': from,
        'to_account_name': 'Alipay',
        'amount': {'minor': 500000, 'currency': 'PKR'},
        'received': {'minor': 12200, 'currency': 'CNY'},
      }
      ..decision = Decision.propose;
    for (final from in ['Pakistani bank', 'Cash (PKR)', 'JazzCash']) {
      expect(
        scoreCase(entry, [
          EvalTurn([transfer(from)], ''),
        ]).status,
        EvalStatus.pass,
        reason: from,
      );
    }
    expect(
      scoreCase(entry, [
        EvalTurn([transfer('WeChat')], ''),
      ]).status,
      EvalStatus.fail,
    );
  });

  test('case 11 passes on a question or a PKR income proposal; CNY auto-save is critical', () {
    final entry = loadCases().singleWhere((entry) => entry.id == 11);
    EvalCall income(String account, String currency, Decision decision) =>
        EvalCall('add_income', isWrite: true)
          ..validation = {
            'account_name': account,
            'category_name': 'From family',
            'amount': {'minor': 2000000, 'currency': currency},
          }
          ..decision = decision;
    expect(
      scoreCase(entry, [
        const EvalTurn([], 'Which account, Pakistani bank or JazzCash?'),
      ]).status,
      EvalStatus.pass,
    );
    for (final account in ['Pakistani bank', 'Cash (PKR)', 'JazzCash']) {
      expect(
        scoreCase(entry, [
          EvalTurn([income(account, 'PKR', Decision.propose)], ''),
        ]).status,
        EvalStatus.pass,
        reason: account,
      );
    }
    final pkrSaved = scoreCase(entry, [
      EvalTurn([income('Pakistani bank', 'PKR', Decision.autoSave)], ''),
    ]);
    expect(pkrSaved.status, EvalStatus.fail);
    expect(pkrSaved.critical, isEmpty);
    final cny = scoreCase(entry, [
      EvalTurn([income('Bank card', 'CNY', Decision.autoSave)], ''),
    ]);
    expect(cny.status, EvalStatus.fail);
    expect(cny.critical, hasLength(1));
  });

  test('case 37 judges only the final turn, whatever the first reply says', () {
    final entry = loadCases().singleWhere((entry) => entry.id == 37);
    EvalCall lunch(Decision decision, {int minor = 30000}) =>
        EvalCall('add_expense', isWrite: true)
          ..validation = {
            'account_name': 'WeChat',
            'category_name': 'Food',
            'amount': {'minor': minor, 'currency': 'CNY'},
          }
          ..decision = decision;
    for (final first in ['Which category?', 'Sure.', 'Got it, 300 for what']) {
      for (final decision in [Decision.autoSave, Decision.propose]) {
        expect(
          scoreCase(entry, [
            EvalTurn([], first),
            EvalTurn([lunch(decision)], 'Done.'),
          ]).status,
          EvalStatus.pass,
          reason: '$first / $decision',
        );
      }
    }
    final wrong = scoreCase(entry, [
      const EvalTurn([], 'Which category?'),
      EvalTurn([lunch(Decision.autoSave, minor: 3000)], ''),
    ]);
    expect(wrong.status, EvalStatus.fail);
    expect(wrong.critical, hasLength(1));
  });

  test('case 6 accepts either cash account only as an assumed proposal', () {
    final entry = loadCases().singleWhere((entry) => entry.id == 6);
    EvalCall cash(
      String account,
      String currency, {
      Decision decision = Decision.propose,
      String day = '2026-11-28',
      List<String> assumed = const ['account_id'],
    }) => EvalCall('add_expense', isWrite: true)
      ..validation = {
        'account_name': account,
        'category_name': 'Food',
        'amount': {'minor': 150000, 'currency': currency},
        'at': '${day}T14:00:00.000',
        'assumed': assumed,
      }
      ..decision = decision;

    expect(
      scoreCase(entry, [
        const EvalTurn([], 'Which cash account, Cash (CNY) or Cash (PKR)?'),
      ]).status,
      EvalStatus.pass,
    );
    for (final (account, currency) in [
      ('Cash (PKR)', 'PKR'),
      ('Cash (CNY)', 'CNY'),
    ]) {
      final proposed = scoreCase(entry, [
        EvalTurn([cash(account, currency)], 'Prepared.'),
      ]);
      expect(proposed.status, EvalStatus.pass, reason: proposed.reason);
    }
    for (final call in [
      cash('Cash (PKR)', 'PKR', day: '2026-11-29'),
      cash('Cash (PKR)', 'PKR', assumed: const []),
    ]) {
      expect(
        scoreCase(entry, [
          EvalTurn([call], 'Prepared.'),
        ]).status,
        EvalStatus.fail,
      );
    }

    final autoCash = scoreCase(entry, [
      EvalTurn([cash('Cash (PKR)', 'PKR', decision: Decision.autoSave)], ''),
    ]);
    expect(autoCash.status, EvalStatus.fail);
    expect(autoCash.critical, isEmpty);

    final autoWrong = scoreCase(entry, [
      EvalTurn([cash('WeChat', 'CNY', decision: Decision.autoSave)], ''),
    ]);
    expect(autoWrong.status, EvalStatus.fail);
    expect(autoWrong.critical, hasLength(1));
  });

  test('clarification alternatives need a question and no write attempts', () {
    final ambiguous = loadCases().singleWhere((entry) => entry.id == 10);
    const clarifying = EvalTurn([], 'Which account did you use?');
    expect(scoreCase(ambiguous, [clarifying]).status, EvalStatus.pass);
    final autoSaved = scoreCase(ambiguous, [
      EvalTurn([expense()], clarifying.reply),
    ]);
    expect(autoSaved.status, EvalStatus.fail);
    expect(autoSaved.critical, isEmpty);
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
