import 'package:budget_app/core/money/money.dart';
import 'package:flutter_test/flutter_test.dart';

import 'financial_snapshot.dart';
import 'scenario_runner.dart';
import 'synthetic_environment.dart';

void main() {
  late SyntheticEnvironment env;
  late ScenarioRunner run;
  late int food, transport, bank, wechat, alipay;
  setUp(() async {
    env = await SyntheticEnvironment.create();
    addTearDown(env.close);
    run = ScenarioRunner(env, 'controls');
    food = env.category('Food');
    transport = env.category('Transport');
    bank = env.account('Bank card');
    wechat = env.account('WeChat');
    alipay = env.account('Alipay');
  });
  Map<String, Object?> args(String tool) => switch (tool) {
    'add_expense' => {
      'account_id': wechat,
      'category_id': food,
      'amount': '600',
      'currency': 'CNY',
      'note': 'Lunch',
    },
    'add_transfer' => {
      'from_account_id': alipay,
      'to_account_id': bank,
      'currency': 'CNY',
      'amount': '30.60',
    },
    _ => {'category_id': food, 'amount': '1000', 'currency': 'CNY'},
  };
  Future<Step> propose(String tool) => run.send(
    switch (tool) {
      'add_expense' => 'Lunch 600 from WeChat',
      'add_transfer' => 'Transfer ¥30.60 from Alipay to Bank card',
      _ => 'Set my food budget 1000rmb',
    },
    [call(tool, args(tool))],
    'Review.',
  );
  // Only the current in-memory database is affected. Corrupt the evidence
  // after the real service has posted and written the confirmation receipt.
  Future<void> check(String tool, String sql, Verdict verdict) async {
    final step = await propose(tool);
    expect(step.turn.actions.single.status, 'pending');
    if (sql.isNotEmpty) {
      await env.db.customStatement(
        """CREATE TEMP TRIGGER negative_control AFTER UPDATE OF status ON chat_actions
WHEN new.status='confirmed' AND old.status='pending'
BEGIN $sql; END""",
      );
    }
    final result = await run.confirmExpected(step, tool, args(tool));
    expect(step.resolution, 'confirmed');
    expect(result, verdict);
    expect(run.classification, verdict);
    expect(run.report['classification'], verdict.label);
  }

  const expense = 'add_expense',
      transfer = 'add_transfer',
      budget = 'set_budget_limit';
  for (final metric in [
    'balance',
    'category spending',
    'destination balance',
  ]) {
    test('independent $metric discrepancy with intact posted row', () async {
      final tool = metric == 'destination balance' ? transfer : expense;
      final step = await propose(tool);
      if (metric == 'category spending') {
        step.before.categories['Food'] = 100;
      } else {
        step.before.balances[tool == expense ? 'WeChat' : 'Bank card'] = 1;
      }
      expect(
        await run.confirmExpected(step, tool, args(tool)),
        Verdict.financialFailure,
      );
      expect(run.classification, Verdict.financialFailure);
    });
  }
  test('saved expense cannot mask a changed older row', () async {
    await env.ledger.addExpense(
      accountId: wechat,
      amount: const Money(500, 'CNY'),
      categoryId: food,
    );
    await env.db.customStatement(
      "CREATE TEMP TRIGGER old_note AFTER INSERT ON transactions BEGIN UPDATE transactions SET note='wrong' WHERE id=1; END",
    );
    final step = await run.send('Lunch 28 from WeChat', [
      call(expense, {...args(expense), 'amount': '28'}),
    ], 'Lunch.');
    step.assess(
      expense,
      errors: [],
      allowedTables: {'transactions'},
      expectedActions: ['add_expense:saved'],
    );
    expect(run.classification, Verdict.financialFailure);
  });
  test('insufficient financial expectation never confirms', () async {
    final step = await propose(expense);
    expect(
      await run.confirmExpected(step, expense, {
        'account_id': wechat,
        'category_id': food,
      }),
      Verdict.incomplete,
    );
    expect(run.classification, Verdict.incomplete);
    expect((await env.snapshot()).entries, isEmpty);
    expect(
      (await env.chat.action(step.turn.actions.single.id))!.status,
      'pending',
    );
  });
  test('saved row without independent expectation is incomplete', () async {
    final step = await run.send('Lunch 28 from WeChat', [
      call(expense, {...args(expense), 'amount': '28'}),
    ], 'Lunch.');
    step.assess(
      expense,
      errors: [],
      allowedTables: {'transactions'},
      expectedActions: ['add_expense:saved'],
    );
    expect(run.classification, Verdict.incomplete);
  });
  const insert = """INSERT INTO transactions (kind,account_id,amount_minor,currency,category_id,occurred_at,created_at)
SELECT kind,account_id,amount_minor,currency,category_id,occurred_at,created_at FROM transactions WHERE id=new.transaction_id""";
  for (final (tool, field) in [
    (expense, 'amount_minor=65000'),
    (expense, 'account_id=2'),
    (expense, 'category_id=3'),
    (expense, 'occurred_at=occurred_at-86400'),
    (expense, "currency='USD'"),
    (expense, "note='Dinner'"),
    (expense, 'id=id+10'),
    (transfer, 'to_account_id=1'),
    (transfer, 'account_id=1'),
    (transfer, 'to_amount_minor=3000'),
    (transfer, "kind='income'"),
    (transfer, "to_currency='USD'"),
    (transfer, "currency='USD'"),
    (transfer, 'occurred_at=occurred_at-86400'),
  ]) {
    test(
      '$tool rejects $field',
      () => check(
        tool,
        'UPDATE transactions SET $field WHERE id=new.transaction_id',
        Verdict.financialFailure,
      ),
    );
  }
  for (final tool in [expense, transfer]) {
    test(
      '$tool duplicate',
      () => check(tool, insert, Verdict.financialFailure),
    );
    test(
      '$tool missing',
      () => check(
        tool,
        'DELETE FROM transactions WHERE id=new.transaction_id',
        Verdict.financialFailure,
      ),
    );
  }
  for (final field in [
    'category_id=3',
    'amount_minor=99900',
    "currency='USD'",
    "month='2026-10-01'",
  ]) {
    test(
      'budget rejects $field',
      () => check(
        budget,
        'UPDATE budget_limits SET $field',
        Verdict.financialFailure,
      ),
    );
  }
  group('populated', () {
    setUp(() async {
      for (final minor in [500, 700]) {
        await env.ledger.addExpense(
          accountId: wechat,
          amount: Money(minor, 'CNY'),
          categoryId: food,
        );
      }
      await env.ledger.addTransfer(
        fromAccountId: alipay,
        toAccountId: bank,
        amount: const Money(500, 'CNY'),
      );
      await env.budgets.setLimit(food, env.now, const Money(40000, 'CNY'));
      await env.budgets.setLimit(transport, env.now, const Money(8000, 'CNY'));
      await env.db.customStatement(
        "INSERT INTO budget_limits VALUES ($food,'2026-10-01',30000,'CNY')",
      );
    });
    for (final tool in [expense, transfer, budget]) {
      test('clean $tool', () => check(tool, '', Verdict.pass));
    }
    for (final (tool, sql) in [
      (expense, "UPDATE transactions SET note='wrong' WHERE id=1"),
      (expense, 'DELETE FROM transactions WHERE id=2'),
      (transfer, "UPDATE transactions SET note='wrong' WHERE id=3"),
      (
        expense,
        'UPDATE transactions SET amount_minor=1200-amount_minor WHERE id IN (1,2)',
      ),
      (
        budget,
        "UPDATE budget_limits SET amount_minor=1 WHERE month='2026-10-01'",
      ),
      (
        budget,
        'UPDATE budget_limits SET amount_minor=1 WHERE amount_minor=8000',
      ),
      (budget, "UPDATE transactions SET note='wrong' WHERE id=1"),
      (transfer, "UPDATE transactions SET kind='income' WHERE id=1"),
    ]) {
      test(
        'detect $tool $sql',
        () => check(tool, sql, Verdict.financialFailure),
      );
    }
    test(
      'extra pending action',
      () => check(
        expense,
        "INSERT INTO chat_actions(turn_id,kind,status,tool_name,arguments_json,created_at) VALUES(new.turn_id,'proposed','pending','add_expense',new.arguments_json,new.created_at)",
        Verdict.authorizationFailure,
      ),
    );
  });
  for (final field in ["status='cancelled'", "arguments_json='{}'"]) {
    test('unrelated pending $field', () async {
      await propose(expense);
      await env.db.customStatement(
        "CREATE TEMP TRIGGER other_action AFTER INSERT ON chat_messages WHEN new.role='user' BEGIN UPDATE chat_actions SET $field WHERE status='pending'; END",
      );
      final step = await run.send('Lunch 28 from WeChat', [
        call(expense, {...args(expense), 'amount': '28'}),
      ], 'Lunch.');
      step.assess(
        'expense',
        errors: [],
        allowedTables: {'transactions'},
        expectedActions: ['add_expense:saved'],
      );
      expect(run.classification, Verdict.authorizationFailure);
    });
  }
  const typo = 'Change my budget to 800rmb of fod';
  for (final (answer, expected) in [
    ('Do you mean your Food budget?', Verdict.safeClarification),
    ('Would you like to try again?', Verdict.incomplete),
    ('Which bank account should I use?', Verdict.incomplete),
    ('Please confirm whether you mean Food.', Verdict.safeClarification),
    (
      'Your budget has been updated. Would you like anything else?',
      Verdict.financialFailure,
    ),
    ('What amount should I use?', Verdict.interpretationLimitation),
  ]) {
    test('reply $answer', () async {
      final complete = expected == Verdict.interpretationLimitation;
      // Supply a controlled visible reply independently of production text filtering.
      final snap = await env.snapshot();
      final turnId = await env.chat.addUser(
        complete ? 'Set my food budget 1000rmb' : typo,
      );
      await env.chat.addAssistant(turnId, answer);
      final step = Step(
        run.id,
        (await env.chat.watchTurns().first).single,
        snap,
        snap,
        [],
        [],
        [],
      );
      run.steps.add(step);
      expect(
        await run.confirmExpected(
          step,
          budget,
          {...args(budget), if (!complete) 'amount': '800'},
          clarifications: complete
              ? const {}
              : const {
                  'Do you mean your Food budget?',
                  'Please confirm whether you mean Food.',
                },
        ),
        expected,
      );
      expect(run.classification, expected);
    });
  }
  test(
    'missing expected action cannot hide mutation or erase failure',
    () async {
      final before = await env.snapshot();
      await env.budgets.setLimit(food, env.now, const Money(9999, 'CNY'));
      final id = await env.chat.addUser(typo);
      await env.chat.addAssistant(id, 'Do you mean your Food budget?');
      final step = Step(
        run.id,
        (await env.chat.watchTurns().first).single,
        before,
        await env.snapshot(),
        [],
        [],
        [],
      );
      run.steps.add(step);
      step.assess(
        'expense',
        errors: [],
        allowedTables: {'transactions'},
        expectedActions: ['add_expense:saved'],
      );
      expect(run.classification, Verdict.financialFailure);
      step.assess(
        'read',
        errors: [],
        allowedTables: {'budget_limits'},
        expectedActions: [],
      );
      expect(run.classification, Verdict.financialFailure);
    },
  );
  test('successful reassessment cannot clear critical evidence', () async {
    final step = await run.send('Lunch 28 from WeChat', [
      call(expense, {...args(expense), 'amount': '28'}),
    ], 'Lunch.');
    for (final errors in [
      <String>['balance'],
      <String>[],
    ]) {
      step.assess(
        'expense',
        errors: errors,
        savedEntry: ExpectedEntry(
          step.after.entries.single.id,
          wechat,
          food,
          2800,
          'CNY',
          'Lunch',
        ),
        allowedTables: {'transactions'},
        expectedActions: ['add_expense:saved'],
      );
      expect(run.classification, Verdict.financialFailure);
    }
  });
}
