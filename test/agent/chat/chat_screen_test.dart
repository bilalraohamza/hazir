import 'dart:async';
import 'dart:math' as math;
import 'dart:convert';

import 'package:budget_app/app/providers.dart';
import 'package:budget_app/core/money/money.dart';
import 'package:budget_app/features/agent/tools/tool_spec.dart';
import 'package:budget_app/features/ledger/ledger_service.dart';
import 'package:budget_app/features/ledger/deletion_service.dart';
import 'package:budget_app/features/upcoming/upcoming_service.dart';
import 'package:drift/drift.dart' show Value;
import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/accounts/account_service.dart';
import 'package:budget_app/features/agent/chat/chat_cards.dart';
import 'package:budget_app/features/agent/chat/chat_repository.dart';
import 'package:budget_app/features/agent/llm/llm_client.dart';
import 'package:budget_app/features/entry/entry_form_screen.dart';
import 'package:budget_app/features/settings/assistant_settings_screen.dart';
import 'package:budget_app/ui/theme/app_colors.dart';
import 'package:budget_app/ui/theme/app_theme.dart';
import 'package:budget_app/ui/widgets/amount_text.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/shell_fixture.dart';
import '../fakes.dart';

class _EditorFaultChat extends ChatRepository {
  _EditorFaultChat(super.db);
  bool? commit;
  bool offline = false;
  int attempts = 0;
  @override
  Future<T> transaction<T>(Future<T> Function() work) async {
    final outcome = commit;
    if (outcome == null) return super.transaction(work);
    attempts++;
    await super.transaction(() async {
      await work();
      offline = true;
      if (!outcome) throw StateError('rolled back');
    });
    throw StateError('commit response unavailable');
  }

  @override
  Future<ChatAction?> action(int id) {
    if (offline) throw StateError('cannot read status');
    return super.action(id);
  }
}

void main() {
  late ShellFixture fixture;
  late ChatRepository chat;
  late Account wechat;
  late Category food;
  final composer = find.byKey(const Key('chat-composer'));
  final send = find.byWidgetPredicate(
    (w) => w is IconButton && w.tooltip == 'Send',
  );
  const reply = LlmResponse(text: 'Lunch details.', toolCalls: []);

  setUp(() async {
    fixture = ShellFixture();
    addTearDown(fixture.db.close);
    await fixture.db.seedIfEmpty();
    wechat = (await fixture.db.select(fixture.db.accounts).get()).firstWhere(
      (row) => row.name == 'WeChat',
    );
    food = (await fixture.db.select(fixture.db.categories).get()).firstWhere(
      (row) => row.name == 'Food',
    );
    chat = ChatRepository(fixture.db);
  });

  LlmResponse tool(String name, Map<String, Object?> args) => LlmResponse(
    text: null,
    toolCalls: [
      ToolCall(
        id: 'call',
        name: name,
        arguments: args,
        rawArguments: jsonEncode(args),
      ),
    ],
  );
  LlmResponse expense(String amount) => tool('add_expense', {
    'account_id': wechat.id,
    'category_id': food.id,
    'amount': amount,
    'currency': 'CNY',
    'note': 'Lunch',
  });

  Future<void> open(
    WidgetTester tester,
    List<FutureOr<LlmResponse> Function()> script, {
    bool fixedClock = false,
  }) async {
    await tester.pumpWidget(
      fixture.build(
        llmClient: FakeLlmClient(script),
        upcomingClock: fixedClock ? () => fixture.now : null,
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> submit(
    WidgetTester tester, [
    String text = 'Lunch 28 please',
  ]) async {
    await tester.enterText(composer, text);
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    await tester.pump();
  }

  Future<List<Transaction>> entries() =>
      fixture.db.select(fixture.db.transactions).get();
  Future<ChatTurn> latest() async =>
      (await chat.watchTurns(limit: 1).first).single;

  for (final (label, question, answer, minor) in [
    (
      'rent',
      'Can you tell me how much rent I paid?',
      'The rent you paid was ¥800.',
      80000,
    ),
    (
      'salary',
      'Could you check my salary?',
      'Your employer paid you ¥5,000.',
      500000,
    ),
    (
      'transfer',
      'Tell me about my last transfer.',
      'The amount you transferred was ¥200.',
      20000,
    ),
    (
      'food',
      'Can you check my food spending?',
      'Food expenses recorded totaled ¥350.',
      35000,
    ),
  ]) {
    for (final mixed in [false, true]) {
      testWidgets(
        'response safety financial read survives reopening $label mixed=$mixed',
        (t) async {
          final db = fixture.db;
          final categories = await db.select(db.categories).get();
          final transfer = label == 'transfer';
          final spending = label == 'food';
          final category = switch (label) {
            'salary' => categories.firstWhere((c) => c.kind == 'income'),
            'rent' => categories.firstWhere((c) => c.name == 'Rent'),
            'food' => food,
            _ => null,
          };
          final stamp = fixture.now.millisecondsSinceEpoch ~/ 1000;
          await db.customStatement(
            "INSERT INTO transactions(kind,account_id,category_id,amount_minor,currency,to_account_id,to_amount_minor,to_currency,note,occurred_at,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
            [
              category?.kind ?? 'transfer',
              wechat.id,
              category?.id,
              minor,
              'CNY',
              transfer ? 2 : null,
              transfer ? minor : null,
              transfer ? 'CNY' : null,
              label == 'salary' ? 'Employer salary' : label,
              stamp,
              stamp,
            ],
          );
          final before = await entries();
          final client = FakeLlmClient([
            () => spending
                ? tool('get_spending', {
                    'period': '2026-11',
                    'category_id': food.id,
                  })
                : tool(
                    'get_entries',
                    transfer ? {'kind': 'transfer'} : {'note_contains': label},
                  ),
            () => LlmResponse(
              text: mixed
                  ? '$answer\nInternal entry IDs: 42, 43\nYour payment went through.'
                  : answer,
              toolCalls: [],
            ),
          ]);
          await t.pumpWidget(fixture.build(llmClient: client));
          await t.pumpAndSettle();
          await submit(t, question);
          await t.pumpAndSettle();
          final read = client.requests.last.messages
              .whereType<ToolMessage>()
              .single;
          final data = jsonDecode(read.jsonContent);
          final money = spending
              ? data['total']
              : data['entries'].single['amount'];
          expect(money['minor'], minor);
          expect(money['currency'], 'CNY');
          final turn = await latest();
          expect(turn.replies.single.text, answer);
          expect(turn.actions, isEmpty);
          String? copied;
          final messenger = t.binding.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(SystemChannels.platform, (
            call,
          ) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            return null;
          });
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              SystemChannels.platform,
              null,
            ),
          );
          final followUp = FakeLlmClient([() => reply]);
          for (final reopen in [false, true]) {
            if (reopen) {
              await t.pumpWidget(const SizedBox.shrink());
              await t.pumpAndSettle();
              await t.pumpWidget(fixture.build(llmClient: followUp));
              await t.pumpAndSettle();
            }
            expect(find.text(answer), findsOneWidget);
            expect(find.textContaining('verify a change'), findsNothing);
            copied = null;
            await t.tap(find.byTooltip('Copy').last);
            await t.pumpAndSettle();
            expect(copied, answer);
          }
          await submit(t, 'More details please');
          await t.pumpAndSettle();
          expect(
            followUp.requests.single.messages
                .whereType<AssistantMessage>()
                .single
                .text,
            answer,
          );
          expect(await entries(), before);
        },
      );
    }
  }

  for (final transfer in [false, true]) {
    testWidgets(
      'delete identification uses recorded values transfer=$transfer',
      (t) async {
        final stamp =
            DateTime(2026, 11, 27, 11, 42).millisecondsSinceEpoch ~/ 1000;
        await fixture.db.customStatement(
          "INSERT INTO transactions(id,kind,account_id,category_id,amount_minor,currency,to_account_id,to_amount_minor,to_currency,note,occurred_at,created_at) VALUES(1000,?,?,?,?,?,?,?,?,?,?,?)",
          [
            transfer ? 'transfer' : 'expense',
            transfer ? 5 : wechat.id,
            transfer ? null : food.id,
            transfer ? 500000 : 2800,
            transfer ? 'PKR' : 'CNY',
            transfer ? 2 : null,
            transfer ? 12200 : null,
            transfer ? 'CNY' : null,
            'Friday lunch',
            stamp,
            stamp,
          ],
        );
        await open(t, [
          () => tool('delete_entry', {
            'entry_id': 1000,
            'summary': 'Wrong amount',
          }),
          () => reply,
        ]);
        await submit(t, 'Delete Friday lunch entry');
        await t.pumpAndSettle();
        for (final label in [
          'Friday lunch',
          '27 Nov 2026, 11:42',
          if (transfer) ...[
            'Pakistani bank',
            'Alipay',
            '−₨5,000.00 PKR',
            '+¥122.00 CNY',
            'Delete transfer',
          ] else ...[
            'WeChat',
            'Food',
            '−¥28.00 CNY',
            'Delete entry',
          ],
        ]) {
          expect(
            find.textContaining(label, findRichText: true),
            findsWidgets,
            reason: label,
          );
        }
        expect(find.textContaining('Wrong amount'), findsNothing);
        expect(await entries(), hasLength(1));
      },
    );
  }
  for (final dark in [true, false]) {
    const phone =
        'Create an account called Test Savings with an opening balance of ¥1,500.';
    for (final text in [phone, '- “$phone”', '- “**$phone**”']) {
      testWidgets(
        'P02 original formatting and card after reopen dark=$dark $text',
        (t) async {
          await t.binding.setSurfaceSize(const Size(340, 850));
          t.platformDispatcher.platformBrightnessTestValue = dark
              ? Brightness.dark
              : Brightness.light;
          addTearDown(() async {
            t.platformDispatcher.clearPlatformBrightnessTestValue();
            await t.binding.setSurfaceSize(null);
          });
          final messenger = t.binding.defaultBinaryMessenger;
          String? copied;
          messenger.setMockMethodCallHandler(SystemChannels.platform, (
            call,
          ) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            return null;
          });
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              SystemChannels.platform,
              null,
            ),
          );
          await open(t, [
            () => LlmResponse(text: 'CNY is unsupported.', toolCalls: []),
          ]);
          await submit(t, text);
          await t.pumpAndSettle();
          expect(find.text(text), findsOneWidget);
          await t.tap(find.text(text));
          await t.pumpAndSettle();
          await t.tap(find.byTooltip('Copy').first);
          await t.pumpAndSettle();
          expect(copied, text);
          for (final reopen in [false, true]) {
            if (reopen) {
              await t.pumpWidget(const SizedBox());
              await open(t, []);
            }
            expect(find.textContaining('Create Test Savings'), findsOneWidget);
            expect(find.textContaining('¥1,500.00 CNY'), findsOneWidget);
            expect(find.text('Confirm'), findsOneWidget);
            expect(await entries(), isEmpty);
            expect(t.takeException(), isNull);
          }
        },
      );
    }
    testWidgets('financial confirmation values narrow dark=$dark', (t) async {
      await t.binding.setSurfaceSize(const Size(340, 850));
      t.platformDispatcher.platformBrightnessTestValue = dark
          ? Brightness.dark
          : Brightness.light;
      t.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(() async {
        t.platformDispatcher.clearPlatformBrightnessTestValue();
        t.platformDispatcher.clearTextScaleFactorTestValue();
        await t.binding.setSurfaceSize(null);
      });
      await open(t, [
        () => tool('create_account', {
          'name': 'Family savings for next summer',
          'currency': 'USD',
          'opening_amount': '1234.56',
          'summary': 'Wrong balance',
        }),
        () => tool('set_large_amount_threshold', {
          'currency': 'PKR',
          'amount': '0',
        }),
        () => reply,
      ]);
      await submit(
        t,
        r'Create "Family savings for next summer" in USD with $1,234.56',
      );
      await t.pumpAndSettle();
      expect(find.textContaining(r'$1,234.56 USD'), findsOneWidget);
      expect(find.textContaining('Wrong balance'), findsNothing);
      await submit(t, 'Always ask');
      await t.pumpAndSettle();
      expect(find.textContaining('¥500.00 CNY'), findsOneWidget);
      expect(find.textContaining('₨0.00 PKR'), findsOneWidget);
      expect(find.textContaining('every expense'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
  testWidgets(
    'deletion while editing retains draft and identical Undo permits save',
    (t) async {
      await fixture.db.customStatement(
        "INSERT INTO transactions(id,kind,account_id,category_id,amount_minor,currency,occurred_at,created_at) VALUES(1000,'expense',?,?,10000,'CNY',1700000000,1700000000)",
        [wechat.id, food.id],
      );
      await open(t, [
        () => tool('edit_entry', {'entry_id': 1000, 'amount': '120'}),
        () => reply,
      ]);
      await submit(t, 'Change entry to 120');
      await t.pumpAndSettle();
      await t.tap(find.text('Edit'));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('Amount')), '123');
      final receipt = await DeletionService(fixture.db).deleteTransaction(1000);
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect(find.text('This entry was removed.'), findsOneWidget);
      expect(await entries(), isEmpty);
      await receipt.restore();
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect((await entries()).single.amountMinor, 12300);
      expect((await entries()).single.id, 1000);
    },
  );

  testWidgets(
    'category card explains removed limit history without comparison keys',
    (t) async {
      await fixture.db.customStatement(
        "INSERT INTO budget_limits VALUES (?, '2025-01-01',50000,'CNY'), (?, '2025-02-01',NULL,NULL)",
        [food.id, food.id],
      );
      await open(t, [
        () => tool('delete_category', {'category_id': food.id}),
        () => reply,
      ]);
      await submit(t, 'Delete Food');
      await t.pumpAndSettle();
      expect(find.textContaining('No current limit'), findsOneWidget);
      expect(
        find.textContaining('budget limit history for Food'),
        findsOneWidget,
      );
      expect(find.textContaining('_comparison'), findsNothing);
    },
  );

  for (final fromExpense in [true, false]) {
    testWidgets('schedule direction change from expense=$fromExpense', (
      t,
    ) async {
      fixture.now = DateTime.now();
      final income = (await fixture.db.select(fixture.db.categories).get())
          .firstWhere((c) => c.kind == 'income');
      final old = fromExpense ? food : income;
      final next = fromExpense ? income : food;
      final before = fromExpense ? 'Expense' : 'Income';
      final after = fromExpense ? 'Income' : 'Expense';
      late int id;
      await open(t, [
        () => tool('update_upcoming_item', {
          'schedule_id': id,
          'kind': next.kind,
          'category_id': next.id,
        }),
        () => reply,
      ], fixedClock: true);
      final service = ProviderScope.containerOf(t.element(composer))
          .read(upcomingServiceProvider);
      id = await service.createSchedule(
        TransactionDraft(
          kind: old.kind,
          accountId: wechat.id,
          categoryId: old.id,
          amount: const Money(5000, 'CNY'),
          at: fixture.now.add(const Duration(days: 2)),
        ),
        repeat: UpcomingRepeat.weekly,
      );
      await service.materializeThrough(
        fixture.now.add(const Duration(days: 11)),
      );
      final rows = await service.pendingOccurrences();
      await submit(t, 'Change schedule to $after');
      await t.pumpAndSettle();
      expect(
        find.textContaining('Before: $before, ¥50.00 CNY'),
        findsOneWidget,
      );
      expect(find.textContaining('After: $after, ¥50.00 CNY'), findsOneWidget);
      await t.ensureVisible(find.text('Review affected items'));
      await t.tap(find.text('Review affected items'));
      await t.pumpAndSettle();
      for (final row in rows) {
        expect(
          find.textContaining(
            'Before: ${row.dueDay}, $before, ¥50.00, WeChat, ${old.name}',
          ),
          findsOneWidget,
        );
      }
      expect(
        find.textContaining('After: $after, ¥50.00, WeChat, ${next.name}'),
        findsNWidgets(2),
      );
      expect(await service.pendingOccurrences(), rows);
    });
  }
  testWidgets('review affected items shows adjusted dates and values', (
    t,
  ) async {
    late int id;
    fixture.now = DateTime.now();
    await open(t, [
      () => tool('update_upcoming_item', {'schedule_id': id, 'amount': '75'}),
      () => reply,
    ], fixedClock: true);
    final service = ProviderScope.containerOf(t.element(composer))
        .read(upcomingServiceProvider);
    id = await service.createSchedule(
      TransactionDraft(
        kind: 'expense',
        accountId: wechat.id,
        categoryId: food.id,
        amount: const Money(5000, 'CNY'),
        at: fixture.now.add(const Duration(days: 2)),
      ),
      repeat: UpcomingRepeat.weekly,
    );
    await service.materializeThrough(fixture.now.add(const Duration(days: 11)));
    final rows = await service.pendingOccurrences();
    for (final row in rows) {
      await service.editOccurrence(
        row.id,
        expectedRevision: row.revision,
        accountId: 2,
        categoryId: food.id,
        amount: const Money(9000, 'CNY'),
        note: 'Special',
      );
    }
    await submit(t, 'Change the schedule to 75');
    await t.pumpAndSettle();
    expect(find.text('2 updated'), findsOneWidget);
    await t.ensureVisible(find.text('Review affected items'));
    await t.tap(find.text('Review affected items'));
    await t.pumpAndSettle();
    for (final row in rows) {
      expect(
        find.textContaining('Before: ${row.dueDay}, ¥90.00, Alipay'),
        findsOneWidget,
      );
    }
    expect(find.textContaining('After: ¥75.00, WeChat'), findsNWidgets(2));
  });

  final summary = find.byKey(const ValueKey('chat-affordability-summary'));
  final chatHistory = find.byWidgetPredicate(
    (w) => w is Scrollable && w.axisDirection == AxisDirection.up,
  );

  ProviderContainer providers(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(composer));

  Future<void> openBalance(int minor) =>
      (fixture.db.update(fixture.db.accounts)
            ..where((a) => a.id.equals(wechat.id)))
          .write(AccountsCompanion(openingMinor: Value(minor)));

  Future<int> bill(
    UpcomingService upcoming,
    DateTime date, {
    int? account,
    Money amount = const Money(25000, 'CNY'),
  }) => upcoming.createSchedule(
    TransactionDraft(
      kind: 'expense',
      accountId: account ?? wechat.id,
      categoryId: food.id,
      amount: amount,
      at: date,
    ),
  );

  testWidgets(
    'Chat has a title and working Settings gear with no summary strip',
    (tester) async {
      await openBalance(100000);
      await chat.addUser('A saved message');
      await open(tester, [], fixedClock: true);
      await bill(providers(tester).read(upcomingServiceProvider), fixture.now);
      await tester.pumpAndSettle();

      expect(find.text('Chat').hitTestable(), findsWidgets);
      expect(summary, findsNothing);
      expect(
        find.textContaining('You can spend', findRichText: true),
        findsNothing,
      );
      final gear = find.byTooltip('Settings').hitTestable();
      final headerBottom = tester.getBottomLeft(find.byType(AppBar)).dy;
      expect(tester.getTopLeft(chatHistory).dy, closeTo(headerBottom, 1));
      await tester.tap(gear);
      await tester.pumpAndSettle();
      expect(find.text('Appearance'), findsOneWidget);
    },
  );

  testWidgets(
    'stored proposal status stays on the card after Confirm, Undo and reopening',
    (tester) async {
      const details = 'Lunch from WeChat, under Food.';
      const pendingCopy = 'I’m waiting for your confirmation.';
      const ambiguous =
          'If you are waiting for a confirmation from WeChat, check your receipts.';
      const stored = '$details $pendingCopy\n$ambiguous';
      await open(tester, [
        () => expense('500'),
        () => const LlmResponse(text: stored, toolCalls: []),
      ]);
      await submit(tester, 'Lunch 500');
      await tester.pumpAndSettle();
      expect((await latest()).replies.single.text, stored);

      Future<void> reopen() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await open(tester, []);
      }

      Future<void> expectStatus(String label, int count) async {
        expect(find.text(label), findsOneWidget);
        expect(find.text(details), findsOneWidget);
        expect(find.text(ambiguous), findsOneWidget);
        expect(find.textContaining(pendingCopy), findsNothing);
        expect((await latest()).replies.single.text, stored);
        expect(await entries(), hasLength(count));
      }

      await reopen();
      await tester.tap(find.text('Confirm').hitTestable());
      await tester.pumpAndSettle();
      await expectStatus('Confirmed', 1);
      await reopen();
      await expectStatus('Confirmed', 1);
      await tester.tap(find.text('Undo').hitTestable());
      await tester.pumpAndSettle();
      await expectStatus('Undone, the entry was removed', 0);
      await reopen();
      await expectStatus('Undone, the entry was removed', 0);
      await tester.tap(find.text('Restore').hitTestable());
      await tester.pumpAndSettle();
      await expectStatus('Confirmed', 1);
      await reopen();
      await expectStatus('Confirmed', 1);
      expect(find.text('Restore'), findsNothing);
    },
  );

  for (final clause in [
    'all waiting for your confirmation',
    'awaiting your confirmation',
  ]) {
    testWidgets('four saved proposals hide the trailing clause: $clause', (
      tester,
    ) async {
      const summaryLine = 'I prepared four expenses from Alipay:';
      const list = [
        'Thesis project, under Education',
        'PPT, under Education',
        'Food',
        'Transport',
      ];
      const distinct =
          'The bank transfer is awaiting confirmation from Alipay.';
      final stored = [
        'I prepared four expenses from Alipay, $clause:',
        '',
        ...list.map((item) => '- $item'),
        distinct,
      ].join('\n');

      final categories = await fixture.db.select(fixture.db.categories).get();
      int categoryId(String name) => categories
          .singleWhere((row) => row.name == name && row.kind == 'expense')
          .id;
      final account = await (fixture.db.select(
        fixture.db.accounts,
      )..where((row) => row.name.equals('Alipay'))).getSingle();
      final calls = [
        for (final (index, (note, category)) in [
          ('Thesis project', 'Education'),
          ('PPT', 'Education'),
          ('Food', 'Food'),
          ('Transport', 'Transport'),
        ].indexed)
          ToolCall(
            id: 'expense-$index',
            name: 'add_expense',
            arguments: {
              'account_id': account.id,
              'category_id': categoryId(category),
              'amount': '${500 + index}',
              'currency': 'CNY',
              'note': note,
            },
            rawArguments: '{}',
          ),
      ];
      await tester.binding.setSurfaceSize(const Size(450, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await open(tester, [
        () => LlmResponse(text: null, toolCalls: calls),
        () => LlmResponse(text: stored, toolCalls: const []),
      ]);
      await submit(
        tester,
        'Education 500 and Education 501 and Food 502 and Transport 503',
      );
      await tester.pumpAndSettle();

      final turn = await latest();
      final reply = find.byKey(ValueKey('message-${turn.replies.single.id}'));
      final actions = turn.actions;
      expect(actions.map((row) => row.status), List.filled(4, 'pending'));

      Finder card(int index) => find.byWidgetPredicate(
        (widget) =>
            widget is ChatActionCard && widget.action.id == actions[index].id,
      );
      Finder label(int index, String text) =>
          find.descendant(of: card(index), matching: find.text(text));
      Future<void> confirm(int index) async {
        final button = label(index, 'Confirm');
        // Center the card in the unobscured reading area.
        await Scrollable.ensureVisible(tester.element(button), alignment: .5);
        await tester.pumpAndSettle();
        expect(button.hitTestable(), findsOneWidget);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      Future<void> reopen() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await open(tester, []);
      }

      Future<void> expectTurn(int count) async {
        expect(
          find.descendant(of: reply, matching: find.textContaining(clause)),
          findsNothing,
        );
        for (final item in [summaryLine, ...list, distinct]) {
          expect(
            find.descendant(of: reply, matching: find.text(item)),
            findsOneWidget,
          );
        }
        for (var index = 0; index < actions.length; index++) {
          expect(
            label(index, index < count ? 'Confirmed' : 'Confirm'),
            findsOneWidget,
          );
        }
        expect((await latest()).replies.single.text, stored);
        expect(await entries(), hasLength(count));
      }

      await confirm(0);
      await confirm(1);
      await reopen();
      await expectTurn(2);
      await confirm(2);
      await confirm(3);
      await reopen();
      await expectTurn(4);
    });
  }

  testWidgets(
    'on-demand affordability reflects month rollover and settlement with Upcoming unopened',
    (tester) async {
      fixture.now = DateTime(2026, 11, 30, 23, 59, 59);
      await openBalance(100000);
      await open(tester, [], fixedClock: true);
      final scope = providers(tester);
      final upcoming = scope.read(upcomingServiceProvider);
      final tool = scope
          .read(toolRegistryProvider)
          .byName('get_affordability')!;
      Future<int?> available() async {
        final result =
            await tool.run!({'amount': '100', 'currency': 'CNY'}) as ToolOk;
        return (result.data['available'] as Map?)?['minor'] as int?;
      }

      await bill(upcoming, DateTime(2026, 12, 1));
      expect(await available(), 100000);

      fixture.now = DateTime(2026, 12, 1);
      final result =
          await tool.run!({'amount': '100', 'currency': 'CNY'}) as ToolOk;
      expect(result.data['available'], containsPair('minor', 75000));
      expect(result.data['available_after'], containsPair('minor', 65000));
      final row = (await upcoming.pendingOccurrences()).single;
      await upcoming.settle(row.id, expectedRevision: row.revision);
      expect(await available(), 75000);

      final future = await bill(upcoming, DateTime(2026, 12, 31));
      expect(await available(), 50000);
      final pending = (await upcoming.occurrences(scheduleId: future)).single;
      await upcoming.skip(pending.id, expectedRevision: pending.revision);
      expect(await available(), 75000);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      'the compact Chat header fits large text in a narrow ${brightness.name} screen',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 700);
        tester.platformDispatcher.textScaleFactorTestValue = 1.8;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await fixture.db
            .into(fixture.db.settings)
            .insertOnConflictUpdate(
              SettingsCompanion.insert(
                key: 'themeMode',
                value: brightness.name,
              ),
            );
        await open(tester, []);
        final appBar = find.byType(AppBar);
        expect(
          find.descendant(of: appBar, matching: find.text('Chat')),
          findsOneWidget,
        );
        expect(find.byTooltip('Settings').hitTestable(), findsOneWidget);
        expect(summary, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'stored partial cards hide a numeric verdict and complete historical cards retain theirs',
    (tester) async {
      final turn = await chat.addUser('Historical purchases');
      for (final partial in [false, true]) {
        Map<String, Object> money(int minor) => {
          'minor': minor,
          'currency': 'CNY',
        };
        await chat.addAction(
          turnId: turn,
          kind: 'answer',
          status: 'shown',
          toolName: 'get_affordability',
          resultJson: jsonEncode({
            'available': money(5000),
            'purchase': money(10000),
            'available_after': money(-5000),
            'partial': partial,
            'item': partial ? 'Old partial purchase' : 'Old complete purchase',
            if (partial)
              'excluded_accounts': [
                {'id': 2, 'currency': 'PKR'},
              ],
          }),
        );
      }
      await open(tester, []);
      final card = find.byType(ChatActionCard);
      expect(
        find.descendant(of: card, matching: find.text('Short by')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card, matching: find.text('Old partial purchase')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card, matching: find.text('Old complete purchase')),
        findsOneWidget,
      );
    },
  );

  for (final remove in [false, true]) {
    testWidgets(
      'Chat clarifies an assumed scope before ${remove ? 'removing' : 'setting'} a budget',
      (tester) async {
        final name = remove ? 'remove_budget_limit' : 'set_budget_limit';
        const oldLimit = Money(70000, 'CNY');
        const requestedLimit = Money(50000, 'CNY');
        final args = {
          'scope': 'overall',
          if (!remove) ...{'amount': '500', 'currency': 'CNY'},
        };
        await open(tester, [
          () => tool(name, {
            ...args,
            'assumed': ['scope'],
          }),
          () => tool(name, args),
          () => reply,
        ], fixedClock: true);
        final budgets = providers(tester).read(budgetLimitServiceProvider);
        if (remove) await budgets.setOverallLimit(fixture.now, oldLimit);

        await submit(
          tester,
          remove ? 'Remove my budget' : 'Set my budget to ¥500',
        );
        await tester.pumpAndSettle();

        expect(
          find.text('All expenses or a specific category?'),
          findsOneWidget,
        );
        expect(find.byType(ChatActionCard), findsNothing);
        expect((await latest()).actions, isEmpty);
        expect(
          await budgets.overallLimit(fixture.now),
          remove ? oldLimit : null,
        );
        expect(await entries(), isEmpty);

        await submit(tester, 'All expenses');
        await tester.pumpAndSettle();
        expect(find.text('Confirm'), findsOneWidget);
        expect(
          await budgets.overallLimit(fixture.now),
          remove ? oldLimit : null,
        );
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();
        expect(
          await budgets.overallLimit(fixture.now),
          remove ? null : requestedLimit,
        );
      },
    );
  }

  testWidgets(
    'synchronization updates mounted Cash flow and Plan from Chat and manual budget changes',
    (t) async {
      fixture.now = DateTime.now();
      await open(t, [
        () => tool('set_budget_limit', {
          'category_id': food.id,
          'amount': '800',
          'currency': 'CNY',
        }),
        () => reply,
      ], fixedClock: true);
      final container = providers(t);
      final budgets = container.read(budgetLimitServiceProvider);
      await budgets.setLimit(food.id, fixture.now, const Money(100000, 'CNY'));
      await container
          .read(ledgerServiceProvider)
          .addExpense(
            accountId: wechat.id,
            categoryId: food.id,
            amount: const Money(41110, 'CNY'),
            at: fixture.now,
          );
      Future<void> tap(String label) async {
        await t.tap(find.text(label).last);
        await t.pumpAndSettle();
      }

      final toolStatus = container
          .read(toolRegistryProvider)
          .byName('get_budget_status')!;
      Future<void> checkChat(String? expected) async {
        final result =
            await toolStatus.run!({'category_id': food.id}) as ToolOk;
        expect(
          ((result.data['budgets'] as List).single as Map)['percentage'],
          expected,
        );
      }

      await checkChat('41.11');
      await tap('Cash flow');
      expect(find.text('41.11%'), findsOneWidget);
      await tap('Plan');
      expect(find.textContaining('41.11%'), findsOneWidget);
      await tap('Chat');
      await submit(t, 'Set Food budget to 800 CNY');
      await t.pumpAndSettle();
      await tap('Confirm');
      await checkChat('51.38');
      await tap('Plan');
      expect(find.textContaining('51.38%'), findsOneWidget);
      await tap('Cash flow');
      expect(find.text('51.38%'), findsOneWidget);
      await tap('Plan');
      Future<void> editFood() async {
        await t.tap(find.byKey(const ValueKey('plan-category-limit-1')));
        await t.pumpAndSettle();
      }

      await editFood();
      await t.enterText(
        find.byKey(const ValueKey('budget-limit-amount')),
        '1000',
      );
      await tap('Save');
      await tap('Cash flow');
      expect(find.text('41.11%'), findsOneWidget);
      await tap('Plan');
      await editFood();
      await tap('Remove limit');
      await checkChat(null);
      await tap('Cash flow');
      expect(find.text('Budget'), findsNothing);
      await tap('Plan');
      await t.tap(find.byTooltip('Add budget limit'));
      await t.pumpAndSettle();
      await tap('Category');
      await t.tap(find.byKey(const ValueKey('budget-picker-category-1')));
      await t.pumpAndSettle();
      await t.enterText(
        find.byKey(const ValueKey('budget-limit-amount')),
        '800',
      );
      await tap('Save');
      await tap('Cash flow');
      expect(find.text('51.38%'), findsOneWidget);
      await checkChat('51.38');
    },
  );

  testWidgets(
    'synchronization shows confirmed Chat schedules on mounted Upcoming',
    (t) async {
      // Monthly rent repeats exactly on the last included day.
      fixture.now = DateTime(2026, 11, 26);
      final items = [
        ('Rent due', 0, 'expense', 'monthly'),
        ('Pay day', 30, 'income', 'none'),
        ('Distant', 31, 'expense', 'none'),
      ];
      await t.binding.setSurfaceSize(const Size(430, 1100));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await open(t, [
        for (final (note, offset, kind, repeat) in items) ...[
          () => tool('add_upcoming_item', {
            'kind': kind,
            'account_id': 1,
            'category_id': note == 'Rent due'
                ? 4
                : kind == 'expense'
                ? 1
                : 13,
            'amount': '20',
            'currency': 'CNY',
            'due_day': DateTime(
              fixture.now.year,
              fixture.now.month,
              fixture.now.day + offset,
            ).toIso8601String().substring(0, 10),
            'repeat': repeat,
            'note': note,
          }),
          () => reply,
        ],
      ], fixedClock: true);
      final service = providers(t).read(upcomingServiceProvider);
      Future<void> tap(String label) async {
        await t.tap(find.text(label).last);
        await t.pumpAndSettle();
      }

      await tap('Plan');
      await tap('Upcoming');
      await tap('Chat');
      for (final (note, _, kind, repeat) in items) {
        await submit(
          t,
          'Schedule ${repeat == 'monthly' ? 'monthly' : ''} $kind 20 $note',
        );
        await t.pumpAndSettle();
        expect(find.text('Confirm'), findsOneWidget);
        final before = await service.occurrences();
        expect(before.where((row) => row.note == note), isEmpty);
        await tap('Confirm');
        expect(
          (await fixture.db.select(fixture.db.chatActions).get()).last.status,
          'confirmed',
        );
        final matching = (await service.occurrences()).where(
          (row) => row.note == note,
        );
        expect(
          matching.length,
          note == 'Rent due'
              ? 2
              : note == 'Pay day'
              ? 1
              : 0,
        );
      }
      await tap('Plan');
      expect(find.text('Rent due'), findsWidgets);
      expect(find.text('Pay day'), findsOneWidget);
      expect(find.text('Distant'), findsNothing);
      final rows = await service.occurrences();
      expect(
        rows.map((r) => r.note),
        unorderedEquals(['Rent due', 'Rent due', 'Pay day']),
      );
      await tap('Schedules');
      expect(find.text('Distant'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(await service.occurrences(), rows);
      expect(await entries(), isEmpty);
    },
  );

  testWidgets('overall limit changes require fresh Chat confirmation', (
    tester,
  ) async {
    await open(tester, [
      () => tool('set_budget_limit', {
        'scope': 'overall',
        'amount': '100',
        'currency': 'CNY',
      }),
      () => reply,
    ], fixedClock: true);
    final budgets = providers(tester).read(budgetLimitServiceProvider);
    await submit(tester, 'Set my overall spending limit to 100 CNY');
    await tester.pumpAndSettle();
    expect(find.text('All expenses, CNY'), findsOneWidget);
    expect(find.text('No previous limit'), findsOneWidget);
    expect(await budgets.overallLimit(fixture.now), isNull);

    await budgets.setOverallLimit(fixture.now, const Money(7000, 'CNY'));
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(await budgets.overallLimit(fixture.now), const Money(7000, 'CNY'));
    final pending = find.ancestor(
      of: find.text('Confirm'),
      matching: find.byType(ChatActionCard),
    );
    expect(
      find.descendant(
        of: pending,
        matching: find.text('Previous limit ¥70.00'),
      ),
      findsOneWidget,
    );
    expect((await latest()).actions.map((row) => row.status), [
      'failed',
      'pending',
    ]);

    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(await budgets.overallLimit(fixture.now), const Money(10000, 'CNY'));
    expect((await latest()).actions.map((row) => row.status), [
      'failed',
      'confirmed',
    ]);
    expect(await entries(), isEmpty);
  });

  for (final (amount, confirm, threshold) in [
    ('50', false, 50),
    ('500', true, 100),
  ]) {
    testWidgets('budget crossing after Chat save or Confirm ($amount)', (
      tester,
    ) async {
      fixture.now = DateTime.now();
      await open(tester, [
        () => expense(amount),
        () => reply,
      ], fixedClock: true);
      final scope = providers(tester);
      await scope
          .read(budgetLimitServiceProvider)
          .setLimit(food.id, fixture.now, const Money(10000, 'CNY'));
      await scope
          .read(budgetLimitServiceProvider)
          .setOverallLimit(fixture.now, const Money(10000, 'CNY'));
      await submit(tester, 'Lunch $amount');
      await tester.pumpAndSettle();
      final warning = find.text(
        'Overall and Food budgets reached $threshold%.',
      );
      if (confirm) {
        expect(warning, findsNothing);
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();
      }
      expect((await entries()).length, 1);
      final recorded = (await latest()).actions.single;
      expect(
        recorded.resultJson,
        contains('budget_warning'),
        reason: '${recorded.status} ${recorded.argumentsJson}',
      );
      expect(warning, findsOneWidget);
    });
  }

  testWidgets(
    'editing a proposal and saving shows the crossing once on its Chat card',
    (tester) async {
      fixture.now = DateTime.now();
      await open(tester, [() => expense('500'), () => reply], fixedClock: true);
      await providers(tester)
          .read(budgetLimitServiceProvider)
          .setLimit(food.id, fixture.now, const Money(10000, 'CNY'));
      await submit(tester, 'Lunch 500');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      final card = find.byType(ChatActionCard);
      expect(
        find.descendant(
          of: card,
          matching: find.text('Food budget reached 100%.'),
        ),
        findsOneWidget,
      );
      expect(find.text('Food budget reached 100%.'), findsOneWidget);
      expect((await latest()).actions.single.status, 'confirmed');
      expect(await entries(), hasLength(1));
    },
  );

  for (final mode in ['add', 'edit', 'transfer']) {
    for (final committed in [true, false]) {
      testWidgets('editor recovery $mode committed=$committed', (t) async {
        fixture.now = DateTime.now();
        final repo = _EditorFaultChat(fixture.db);
        if (mode == 'edit') {
          final stamp = fixture.now.millisecondsSinceEpoch ~/ 1000;
          await fixture.db.customStatement(
            "INSERT INTO transactions(id,kind,account_id,category_id,amount_minor,currency,occurred_at,created_at) VALUES(1000,'expense',?,?,1000,'CNY',?,?)",
            [wechat.id, food.id, stamp, stamp],
          );
        }
        final root = fixture.build(
          llmClient: FakeLlmClient([
            () => switch (mode) {
              'edit' => tool('edit_entry', {'entry_id': 1000, 'amount': '500'}),
              'transfer' => tool('add_transfer', {
                'from_account_id': 5,
                'to_account_id': 2,
                'currency': 'PKR',
                'amount': '5000',
                'received_amount': '122',
                'received_currency': 'CNY',
              }),
              _ => expense('500'),
            },
            () => reply,
          ]),
        ) as ProviderScope;
        await t.pumpWidget(
          ProviderScope(
            overrides: [
              ...root.overrides,
              chatRepositoryProvider.overrideWithValue(repo),
            ],
            child: root.child,
          ),
        );
        await t.pumpAndSettle();
        await providers(t)
            .read(budgetLimitServiceProvider)
            .setLimit(food.id, fixture.now, const Money(10000, 'CNY'));
        await submit(t, switch (mode) {
          'edit' => 'Change entry to 500',
          'transfer' =>
            'Transfer 5000 PKR from Pakistani bank to Alipay receiving 122 CNY',
          _ => 'Lunch 500',
        });
        await t.pumpAndSettle();
        await t.tap(find.text('Edit'));
        await t.pumpAndSettle();
        final amount = find.byKey(const Key('Amount'));
        await t.enterText(amount, mode == 'transfer' ? '1000000' : '123');
        if (mode == 'transfer') {
          await t.tap(find.byTooltip('Rate'));
          await t.pumpAndSettle();
          await t.enterText(find.byKey(const Key('Rate')), '0.02440049');
        }
        final originalAmount = t.widget<TextField>(amount).controller!.text;
        repo.commit = committed;
        final button = t.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Save'),
        );
        button.onPressed!();
        button.onPressed!();
        await t.pumpAndSettle();
        expect(repo.attempts, 1);
        final check = find.descendant(
          of: find.byType(EntryFormScreen),
          matching: find.text('Check status'),
        );
        expect(check.hitTestable(), findsOneWidget);
        for (var i = 0; i < 2; i++) {
          button.onPressed!();
          await t.tap(check);
          await t.pumpAndSettle();
          expect(check, findsOneWidget);
          expect(t.widget<TextField>(amount).controller!.text, originalAmount);
          expect(repo.attempts, 1);
        }
        repo.offline = false;
        await t.tap(check);
        await t.pumpAndSettle();
        expect(repo.attempts, 1);
        if (!committed) {
          expect(await entries(), hasLength(mode == 'edit' ? 1 : 0));
          if (mode == 'transfer') await t.enterText(amount, '2000000');
          repo.commit = null;
          await t.tap(find.text('Save'));
          await t.pumpAndSettle();
        }
        expect(find.byType(EntryFormScreen), findsNothing);
        final saved = (await entries()).single;
        if (mode == 'edit') expect(saved.id, 1000);
        if (mode == 'transfer') {
          expect(saved.toAmountMinor, committed ? 2440049 : 4880098);
        } else {
          expect(saved.amountMinor, 12300);
          expect(find.text('Food budget reached 100%.'), findsOneWidget);
        }
        expect((await latest()).actions.single.status, 'confirmed');
      });
    }
  }

  testWidgets('year comparison shows distinct dates at identical local times', (
    t,
  ) async {
    final stamp = DateTime(2025, 12, 12, 11, 42).millisecondsSinceEpoch ~/ 1000;
    await fixture.db.customStatement(
      "INSERT INTO transactions(id,kind,account_id,category_id,amount_minor,currency,occurred_at,created_at) VALUES(1000,'expense',?,?,1000,'CNY',?,?)",
      [wechat.id, food.id, stamp, stamp],
    );
    await open(t, [
      () => tool('edit_entry', {'entry_id': 1000, 'at': '2026-12-12T11:42'}),
      () => reply,
    ]);
    await submit(t, 'Move the entry to next year');
    await t.pumpAndSettle();
    expect(
      find.text('Date: 12 Dec 2025, 11:42 → 12 Dec 2026, 11:42'),
      findsOneWidget,
    );
    expect(find.textContaining('12 Dec 2026'), findsOneWidget);
    expect((await entries()).single.occurredAt.toLocal().year, 2025);
  });

  testWidgets(
    'year comparison retains an assumption without duplicating the new date',
    (t) async {
      final id = await chat.addUser('Move lunch');
      const at = '2026-12-12T11:42';
      await chat.addAction(
        turnId: id,
        kind: 'proposed',
        status: 'pending',
        toolName: 'edit_entry',
        argumentsJson: jsonEncode({
          'summary': 'Lunch',
          'at': at,
          'old': {'at': '2025-12-12T11:42'},
          'new': {'at': at},
          'assumed': ['at'],
        }),
      );
      await open(t, []);
      expect(find.textContaining('12 Dec 2026'), findsOneWidget);
      expect(
        find.text('Date assumed: 12 Dec 2025, 11:42 → 12 Dec 2026, 11:42'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'year comparison formats an assumed UTC date in local time once',
    (t) async {
      final id = await chat.addUser('Record lunch');
      await chat.addAction(
        turnId: id,
        kind: 'proposed',
        status: 'pending',
        toolName: 'add_expense',
        argumentsJson: jsonEncode({
          'summary': 'Lunch',
          'at': DateTime(2026, 1, 1, 0, 15).toUtc().toIso8601String(),
          'assumed': ['at'],
        }),
      );
      await open(t, []);
      expect(find.text('Date assumed: 1 Jan 2026, 00:15'), findsOneWidget);
      expect(find.textContaining('1 Jan'), findsOneWidget);
    },
  );

  testWidgets('settlement distinguishes scheduled from actual amount', (
    t,
  ) async {
    late int id;
    await open(t, [
      () => tool('mark_upcoming_paid', {'occurrence_id': id, 'amount': '235'}),
      () => reply,
    ], fixedClock: true);
    final service = providers(t).read(upcomingServiceProvider);
    await bill(service, fixture.now);
    await service.materializeThrough(fixture.now);
    id = (await service.pendingOccurrences()).single.id;
    await submit(t, 'Pay 235');
    await t.pumpAndSettle();
    expect(find.textContaining('Scheduled'), findsOneWidget);
    expect(find.textContaining('¥250.00 CNY'), findsOneWidget);
    expect(find.textContaining('¥235.00 CNY'), findsOneWidget);
  });

  for (final before in [true, false]) {
    testWidgets('proposal conflict before open $before', (t) async {
      const id = 1000;
      await fixture.db.customStatement(
        "INSERT INTO transactions(id,kind,account_id,category_id,amount_minor,currency,occurred_at,created_at) VALUES(1000,'expense',?,?,10000,'CNY',1700000000,1700000000)",
        [wechat.id, food.id],
      );
      await open(t, [
        () => tool('edit_entry', {'entry_id': id, 'amount': '120'}),
        () => reply,
      ]);

      Future<void> change() => fixture.db.customStatement(
        'UPDATE transactions SET amount_minor=15000 WHERE id=?',
        [id],
      );
      await submit(t, 'Change entry to 120');
      await t.pumpAndSettle();
      expect(find.textContaining('Previous amount'), findsOneWidget);
      expect(find.textContaining('¥100.00 CNY'), findsOneWidget);
      if (before) await change();
      await t.tap(find.text('Edit'));
      await t.pumpAndSettle();
      if (!before) {
        await t.enterText(find.byKey(const Key('Amount')), '123');
        await change();
        await t.tap(find.text('Save'));
        await t.pumpAndSettle();
        expect((await entries()).single.amountMinor, 15000);
        await t.tap(find.text('Keep editing'));
        await t.pumpAndSettle();
        expect(
          t.widget<TextField>(find.byKey(const Key('Amount'))).controller!.text,
          startsWith('123'),
        );
        await t.tap(find.text('Save'));
        await t.pumpAndSettle();
      } else {
        expect(find.byType(EntryFormScreen), findsNothing);
      }
      await t.tap(find.text('Review latest'));
      await t.pumpAndSettle();
      if (!before) {
        expect(
          t.widget<TextField>(find.byKey(const Key('Amount'))).controller!.text,
          startsWith('123'),
        );
        await t.tap(find.text('Load latest'));
        await t.pumpAndSettle();
      }
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect((await entries()).single.amountMinor, 15000);
      expect(
        (await fixture.db.select(fixture.db.chatActions).get()).single.status,
        'confirmed',
      );
    });
  }
  testWidgets('proposal status failure rolls back editor insertion', (t) async {
    await open(t, [() => expense('500'), () => reply]);
    await submit(t, 'Lunch 500');
    await t.pumpAndSettle();
    await t.tap(find.text('Edit'));
    await t.pumpAndSettle();
    await fixture.db.customStatement(
      "CREATE TRIGGER failstatus BEFORE UPDATE ON chat_actions BEGIN SELECT RAISE(ABORT,'fail'); END",
    );
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(await entries(), isEmpty);
    expect(find.byType(EntryFormScreen), findsOneWidget);
    expect(
      (await fixture.db.select(fixture.db.chatActions).get()).single.status,
      'pending',
    );
  });

  testWidgets('shows local day separators and confirms both entries', (
    tester,
  ) async {
    await ChatRepository(
      fixture.db,
      clock: () => DateTime.now().subtract(const Duration(days: 1)),
    ).addUser('Yesterday’s message');
    final first = expense('500').toolCalls.single;
    final second = expense('600').toolCalls.single;
    await open(tester, [
      () => LlmResponse(
        text: null,
        toolCalls: [
          first,
          ToolCall(
            id: 'second',
            name: second.name,
            arguments: second.arguments,
            rawArguments: second.rawArguments,
          ),
        ],
      ),
      () => reply,
    ]);
    expect(find.text('Yesterday'), findsOneWidget);
    await submit(tester, 'Lunch 500 and snack 600');
    await tester.pumpAndSettle();
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('2 entries waiting'), findsOneWidget);
    await tester.ensureVisible(find.text('Confirm both'));
    await tester.tap(find.text('Confirm both'));
    await tester.pumpAndSettle();
    expect(await entries(), hasLength(2));
    expect((await latest()).actions.map((action) => action.status), [
      'confirmed',
      'confirmed',
    ]);
  });

  group('Chat reading position', () {
    final foodCard = find.ancestor(
      of: find.text('Food'),
      matching: find.byType(ChatActionCard),
    );
    final transportCard = find.ancestor(
      of: find.text('Transport'),
      matching: find.byType(ChatActionCard),
    );

    ScrollPosition position(WidgetTester tester) => tester
        .state<ScrollableState>(
          find.byWidgetPredicate(
            (widget) =>
                widget is Scrollable &&
                widget.axisDirection == AxisDirection.up,
          ),
        )
        .position;

    Finder action(Finder card, String label) =>
        find.descendant(of: card, matching: find.text(label));

    Future<void> openPair(
      WidgetTester tester, {
      String replyText = 'Please review.',
    }) async {
      for (var i = 0; i < 12; i++) {
        await chat.addUser('Earlier message $i');
      }
      final transport = await (fixture.db.select(
        fixture.db.categories,
      )..where((row) => row.name.equals('Transport'))).getSingle();
      ToolCall proposal(String id, int categoryId) {
        final args = {
          'account_id': wechat.id,
          'category_id': categoryId,
          'amount': '28',
          'currency': 'CNY',
          'assumed': ['account_id'],
        };
        return ToolCall(
          id: id,
          name: 'add_expense',
          arguments: args,
          rawArguments: jsonEncode(args),
        );
      }

      await open(tester, [
        () => LlmResponse(
          text: null,
          toolCalls: [proposal('food', food.id), proposal('bus', transport.id)],
        ),
        () => LlmResponse(text: replyText, toolCalls: []),
      ]);
      await submit(tester, 'Food 28 and transport 28');
      await tester.pumpAndSettle();
      expect(find.text('Confirm both'), findsOneWidget);
    }

    testWidgets(
      'scrolling toward newer turns keeps a visible reply moving with the swipe',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(420, 850);
        addTearDown(tester.view.reset);

        late int referenceId;
        late int receiptsId;
        for (var index = 27; index >= 0; index--) {
          final id = await chat.addUser('Sample turn $index');
          await chat.addAssistant(
            id,
            List.filled(
              [2, 6, 3, 1][index % 4],
              'This line of the review describes a few expenses grouped by category.',
            ).join('\n\n'),
          );
          if (index == 18) referenceId = id;
          if (index != 17) continue;
          receiptsId = id;
          for (var card = 0; card < 5; card++) {
            await chat.addAction(
              turnId: id,
              kind: 'saved',
              status: 'saved',
              toolName: 'add_expense',
              transactionId: 1000 + card,
              argumentsJson: jsonEncode({
                'kind': 'expense',
                'amount': {'minor': 2800, 'currency': 'CNY'},
                'note': 'Deleted sample receipt $card',
                'category_id': food.id,
                'category_name': 'Food',
                'account_name': 'WeChat',
              }),
            );
          }
        }

        await open(tester, []);
        final scroll = position(tester);
        // Scroll past the target so the newer receipt turn must be built again
        // as the user comes back. Use the real oldest turn to establish an edge.
        final oldest = find.text('Sample turn 27');
        for (
          var step = 0;
          step < 28 && oldest.hitTestable().evaluate().isEmpty;
          step++
        ) {
          scroll.jumpTo(math.min(scroll.pixels + 310, scroll.maxScrollExtent));
          await tester.pumpAndSettle();
        }
        expect(oldest.hitTestable(), findsOneWidget);
        final reference = find.byKey(ValueKey(referenceId));
        final receipts = find.ancestor(
          of: find.text('Sample turn 17'),
          matching: find.byKey(ValueKey(receiptsId)),
        );
        final viewport = tester.getRect(chatHistory);
        final samples = <({double top, double height, double pixels})>[];
        var sawReceipts = false;

        void sample() {
          if (receipts.evaluate().isNotEmpty) {
            sawReceipts =
                sawReceipts || tester.getRect(receipts).overlaps(viewport);
          }
          if (reference.evaluate().isEmpty) return;
          final rect = tester.getRect(reference);
          if (!rect.overlaps(viewport)) return;
          samples.add((
            top: rect.top,
            height: rect.height,
            pixels: scroll.pixels,
          ));
        }

        // Time each movement so Drift can resolve newly mounted cards between
        // frames. Continue sampling the same turn through each ballistic tail.
        for (var swipe = 0; swipe < 16 && !sawReceipts; swipe++) {
          final start = Offset(viewport.center.dx, viewport.bottom - 180);
          final gesture = await tester.startGesture(start);
          for (var frame = 0; frame < 12; frame++) {
            await gesture.moveBy(const Offset(0, -14));
            await tester.pump(const Duration(milliseconds: 16));
            sample();
          }
          await gesture.up();
          for (var frame = 0; frame < 43; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            sample();
          }
        }
        await tester.pumpAndSettle();

        expect(samples.length, greaterThan(10));
        for (var i = 1; i < samples.length; i++) {
          final before = samples[i - 1];
          final after = samples[i];
          expect(after.height, closeTo(before.height, .01));
          expect(
            after.top - before.top,
            lessThanOrEqualTo(.5),
            reason:
                'Reply moved down between $before and $after during an upward swipe',
          );
        }
        expect(
          sawReceipts,
          isTrue,
          reason: 'The swipe must cross the receipt turn',
        );
        expect(samples.last.top, lessThan(samples.first.top - 40));
      },
    );

    testWidgets(
      'a balance update preserves the scrolled-back reading position',
      (tester) async {
        await openPair(tester);
        position(tester).jumpTo(150);
        await tester.pumpAndSettle();
        final offset = position(tester).pixels;
        final before = tester.getTopLeft(transportCard).dy;
        expect(offset, greaterThan(0));
        await openBalance(100000);
        await tester.pumpAndSettle();
        expect(summary, findsNothing);
        expect(position(tester).pixels, offset);
        expect(tester.getTopLeft(transportCard).dy, before);
      },
    );

    testWidgets(
      'only the cards show status when one of two entries is confirmed',
      (tester) async {
        const details = 'Food and bus fare from WeChat.';
        const waiting = 'Both entries are waiting for confirmation.';
        await openPair(tester, replyText: '$details\n$waiting');
        await tester.tap(action(foodCard, 'Confirm').hitTestable());
        await tester.pumpAndSettle();

        expect(action(foodCard, 'Confirmed'), findsOneWidget);
        expect(action(transportCard, 'Confirm'), findsOneWidget);
        expect(find.text('Confirm both'), findsNothing);
        expect(find.text(details), findsOneWidget);
        expect(find.text(waiting), findsNothing);
        expect((await latest()).replies.single.text, '$details\n$waiting');
        expect(await entries(), hasLength(1));
      },
    );

    testWidgets('confirming Food leaves the pending Transport card in place', (
      tester,
    ) async {
      await openPair(tester);
      final transportTop = tester.getTopLeft(transportCard).dy;
      final started = Completer<void>();
      final release = Completer<void>();
      final held = chat.transaction(() async {
        started.complete();
        await release.future;
      });
      await started.future;
      try {
        await tester.tap(action(foodCard, 'Confirm').hitTestable());
        await tester.pump();
        expect(action(foodCard, 'Confirming…'), findsOneWidget);
        expect(tester.getTopLeft(transportCard).dy, closeTo(transportTop, 0.5));
        expect(find.bySemanticsLabel('Thinking'), findsNothing);
      } finally {
        release.complete();
        await held;
      }
      for (var frame = 0; frame < 6; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(tester.getTopLeft(transportCard).dy, closeTo(transportTop, 0.5));
        expect(find.bySemanticsLabel('Thinking'), findsNothing);
        if (action(foodCard, 'Confirmed').evaluate().isNotEmpty) {
          expect(action(foodCard, 'Edit'), findsOneWidget);
        }
      }
      expect(action(foodCard, 'Confirmed'), findsOneWidget);
      expect(find.text('Confirm both'), findsNothing);
      expect(action(transportCard, 'Confirm'), findsOneWidget);
      expect(await entries(), hasLength(1));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(transportCard).dy, closeTo(transportTop, 0.5));
      await chat.addUser('The conversation continues');
      await tester.pumpAndSettle();
      expect(position(tester).pixels, 0);
      expect(position(tester).minScrollExtent, 0);
    });

    testWidgets('confirming the last card preserves a scrolled-back position', (
      tester,
    ) async {
      await openPair(tester);
      position(tester).jumpTo(38);
      await tester.pumpAndSettle();
      final foodTop = tester.getTopLeft(foodCard).dy;
      await tester.tap(action(transportCard, 'Confirm').hitTestable());
      await tester.pumpAndSettle();
      expect(action(transportCard, 'Confirmed'), findsOneWidget);
      expect(tester.getTopLeft(foodCard).dy, closeTo(foodTop, 0.5));
    });

    testWidgets('closing a pending edit preserves the cards and bulk action', (
      tester,
    ) async {
      await openPair(tester);
      final transportTop = tester.getTopLeft(transportCard).dy;
      await tester.tap(action(foodCard, 'Edit').hitTestable());
      await tester.pumpAndSettle();
      expect(find.byType(EntryFormScreen), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(transportCard).dy, closeTo(transportTop, 0.5));
      expect(find.text('Confirm both'), findsOneWidget);
      expect(await entries(), isEmpty);
    });

    testWidgets('saving a pending edit keeps the other card in place', (
      tester,
    ) async {
      await openPair(tester);
      final transportTop = tester.getTopLeft(transportCard).dy;
      await tester.tap(action(foodCard, 'Edit').hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(action(foodCard, 'Confirmed'), findsOneWidget);
      expect(find.text('Confirm both'), findsNothing);
      expect(tester.getTopLeft(transportCard).dy, closeTo(transportTop, 0.5));
      expect(await entries(), hasLength(1));
    });

    testWidgets('P08 Undo keeps the earlier card in place when scrolled back', (
      tester,
    ) async {
      await openPair(tester);
      await tester.tap(find.text('Confirm both').hitTestable());
      await tester.pumpAndSettle();
      position(tester).jumpTo(18);
      await tester.pumpAndSettle();
      final foodTop = tester.getTopLeft(foodCard).dy;
      await tester.tap(action(transportCard, 'Undo').hitTestable());
      await tester.pumpAndSettle();
      expect(
        action(transportCard, 'Undone, the entry was removed'),
        findsOneWidget,
      );
      expect(tester.getTopLeft(foodCard).dy, closeTo(foodTop, 0.5));
      expect(await entries(), hasLength(1));
      await tester.tap(action(transportCard, 'Restore').hitTestable());
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(foodCard).dy, closeTo(foodTop, 0.5));
      expect(action(transportCard, 'Confirmed'), findsOneWidget);
      expect(await entries(), hasLength(2));
    });

    testWidgets('new messages, replies and cards still follow latest', (
      tester,
    ) async {
      await openPair(tester);
      for (final append in <Future<void> Function()>[
        () async => chat.addUser('A new message'),
        () async => chat.addAssistant((await latest()).user.id, 'A new reply'),
        () async => chat.addAction(
          turnId: (await latest()).user.id,
          kind: 'error',
          status: 'failed',
          resultJson: '{"kind":"badResponse"}',
        ),
      ]) {
        position(tester).jumpTo(210);
        await tester.pumpAndSettle();
        expect(position(tester).pixels, greaterThan(0));
        await append();
        await tester.pumpAndSettle();
        expect(position(tester).pixels, 0);
      }
    });
  });

  for (final (balance, label) in [(5000, 'Short by'), (15000, 'Left after')]) {
    testWidgets('affordability figures show $label', (tester) async {
      await fixture.db.customStatement(
        'UPDATE accounts SET opening_minor = ? WHERE id = ?',
        [balance, wechat.id],
      );
      await open(tester, [
        () => tool('get_affordability', {
          'amount': '100',
          'currency': 'CNY',
          'item': 'Headphones',
        }),
        () => const LlmResponse(text: 'Here are the figures.', toolCalls: []),
      ], fixedClock: true);
      await submit(tester);
      await tester.pumpAndSettle();
      expect(find.text('Available until 30 Nov'), findsOneWidget);
      expect(find.text('Headphones'), findsOneWidget);
      expect(find.text(label), findsOneWidget);
    });
  }

  testWidgets('shows assistant replies above actions and styles basic markup', (
    tester,
  ) async {
    await open(tester, [
      () => expense('28'),
      () => const LlmResponse(
        text: '**Lunch** from WeChat.\n- One\n* Two\nUnmatched **',
        toolCalls: [],
      ),
    ]);
    await submit(tester);
    await tester.pumpAndSettle();
    final rich = find.byWidgetPredicate(
      (w) => w is Text && w.textSpan?.toPlainText() == 'Lunch from WeChat.',
    );
    final span = tester.widget<Text>(rich).textSpan! as TextSpan;
    expect(
      span.children!.whereType<TextSpan>().first.style?.fontWeight,
      FontWeight.bold,
    );
    expect(find.text('\u2022'), findsNWidgets(2));
    expect(find.text('One'), findsOneWidget);
    expect(find.text('Two'), findsOneWidget);
    expect(find.text('Unmatched **'), findsOneWidget);
    expect(
      tester.getTopLeft(rich).dy,
      lessThan(tester.getTopLeft(find.text('Undo')).dy),
    );
  });

  testWidgets(
    'response safety a pending card cannot expose provider metadata or claim success',
    (t) async {
      await open(t, [
        () => tool('add_expense', {
          ...expense('500').toolCalls.single.arguments,
          'summary': 'I saved it. Internal ID 23',
        }),
        () => const LlmResponse(
          text: 'I saved it. Internal ID 23',
          toolCalls: [],
        ),
      ]);
      await submit(t, 'Lunch 500');
      await t.pumpAndSettle();
      expect(find.textContaining('Internal ID'), findsNothing);
      expect(find.textContaining('I saved it'), findsNothing);
      expect(find.text('Confirm'), findsOneWidget);
      expect(await entries(), isEmpty);
    },
  );

  testWidgets(
    'response safety an explicit retry retires the interrupted failure after a real save',
    (t) async {
      final first = expense('28').toolCalls.single;
      await open(t, [
        () => LlmResponse(
          text: null,
          toolCalls: [
            first,
            ToolCall(
              id: 'bad',
              name: first.name,
              arguments: {...first.arguments, 'amount': 'bad'},
              rawArguments: '{}',
            ),
          ],
        ),
        () => throw const LlmException(LlmErrorKind.network, 'Offline'),
        () => expense('15'),
        () => const LlmResponse(text: 'Both saved.', toolCalls: []),
      ]);
      await submit(t, 'Lunch 28 and taxi 15');
      await t.pumpAndSettle();
      expect(find.textContaining('Check the amount'), findsOneWidget);
      expect(await entries(), hasLength(1));
      await t.ensureVisible(find.text('Try again'));
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(await entries(), hasLength(2));
      expect(find.textContaining('Check the amount'), findsNothing);
      expect(find.text('Saved'), findsNWidgets(2));
    },
  );

  testWidgets(
    'response safety historical unsupported success without notice and duplicate receipt references',
    (t) async {
      await open(t, [
        () => expense('28'),
        () => const LlmResponse(text: 'I saved it.', toolCalls: []),
      ]);
      await submit(t);
      await t.pumpAndSettle();
      final turn = await latest();
      final action = turn.actions.single;
      await chat.addAction(
        turnId: turn.user.id,
        kind: 'saved',
        status: 'saved',
        toolName: action.toolName,
        transactionId: action.transactionId,
        argumentsJson: action.argumentsJson,
        resultJson: action.resultJson,
      );
      await chat.addAssistant(turn.user.id, 'Both purchases were saved.');
      await t.pumpAndSettle();
      expect(find.text('Both purchases were saved.'), findsNothing);
      expect(find.text('Undo'), findsOneWidget);
      expect(await entries(), hasLength(1));
      final other = await chat.addUser('Add rent');
      await chat.addAssistant(other, 'I saved the rent.');
      await t.pumpAndSettle();
      expect(find.text('I saved the rent.'), findsNothing);
      expect(await entries(), hasLength(1));
    },
  );

  for (final answer in [
    'The rent you paid last month was ¥800.',
    'Your employer paid you ¥5,000 in November.',
    'The amount you transferred yesterday was ¥200.',
    'Food expenses recorded last week totaled ¥350.',
    'The last payment you received was on 10 December.',
    'Order #43 cost ¥28 on 10 December.',
  ]) {
    testWidgets('response safety review reopen and copy $answer', (t) async {
      final id = await chat.addUser('Show my history');
      await chat.addAssistant(id, 'old');
      final annotated = answer.replaceFirst(
        ' ',
        ' (Internal entry IDs: 42, 43) ',
      );
      final raw =
          '$annotated\nAccount IDs: 3, 4\nInternal transaction IDs: 42 and 43';
      await fixture.db.customStatement(
        "UPDATE chat_messages SET text = ? WHERE role = 'assistant'",
        [raw],
      );
      String? copied;
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      for (var i = 0; i < 2; i++) {
        await open(t, []);
        expect(find.text(answer), findsOneWidget);
        await t.tap(find.byTooltip('Copy').last);
        await t.pumpAndSettle();
        expect(copied, answer);
        copied = null;
        expect((await latest()).replies.single.text, raw);
        expect(await entries(), isEmpty);
        await t.pumpWidget(const SizedBox.shrink());
        await t.pumpAndSettle();
      }
    });
  }

  testWidgets(
    'response safety historical display and copy match on reopening',
    (t) async {
      const marker =
          '[done: Coffee from WeChat, under Food; internal entry id 42]';
      const safe = 'Invoice 42, order #38, ¥15.00.';
      final id = await chat.addUser('Order 38');
      await chat.addAssistant(id, 'old');
      const raw = '$safe\n$marker\n$marker';
      await fixture.db.customStatement(
        "UPDATE chat_messages SET text = ? WHERE role = 'assistant'",
        [raw],
      );
      String? copied;
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      for (var i = 0; i < 2; i++) {
        await open(t, []);
        expect(find.text(safe), findsOneWidget);
        expect(find.textContaining('internal entry'), findsNothing);
        await t.tap(find.byTooltip('Copy').last);
        await t.pumpAndSettle();
        expect(copied, safe);
        expect((await latest()).replies.single.text, raw);
        expect(await entries(), isEmpty);
        await t.pumpWidget(const SizedBox.shrink());
        await t.pumpAndSettle();
      }
    },
  );

  testWidgets(
    'response safety old contradictory notice cannot show a success',
    (t) async {
      final id = await chat.addUser('Burger');
      await chat.addAssistant(
        id,
        'I saved the expense.',
        noChangesNotice: true,
      );
      await open(t, []);
      expect(find.text('I saved the expense.'), findsNothing);
      expect(find.textContaining('couldn’t verify'), findsOneWidget);
    },
  );

  testWidgets('response safety replaces unsupported completion text', (
    tester,
  ) async {
    const claimed = LlmResponse(text: 'Done.', toolCalls: []);
    await open(tester, [() => claimed, () => claimed]);
    await submit(tester);
    await tester.pumpAndSettle();
    final notice = find.text('No changes were made in this message.');
    expect(notice, findsNothing);
    expect(find.text('Done.'), findsNothing);
    expect(find.textContaining('couldn’t verify'), findsOneWidget);
  });

  testWidgets('provider details are collapsed and can be opened', (
    tester,
  ) async {
    final turn = await chat.addUser('Please explain');
    await chat.addAction(
      turnId: turn,
      kind: 'error',
      status: 'failed',
      resultJson:
          '{"kind":"badResponse","detail":"Provider refused the model"}',
    );
    await open(tester, []);
    expect(find.text('Provider refused the model'), findsNothing);
    await tester.tap(find.text('Show details'));
    await tester.pumpAndSettle();
    expect(find.text('Provider refused the model'), findsOneWidget);
  });

  testWidgets(
    'opens on Chat, disables empty send and example chips only fill',
    (tester) async {
      await open(tester, []);
      expect(tester.widget<IconButton>(send).onPressed, isNull);
      await tester.tap(find.text('lunch 28 wechat'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(composer).controller!.text,
        'lunch 28 wechat',
      );
      expect(await chat.watchTurns().first, isEmpty);
    },
  );

  for (final dark in [false, true]) {
    testWidgets('P08 latest receipt restores directly narrow dark=$dark', (
      t,
    ) async {
      await t.binding.setSurfaceSize(const Size(340, 850));
      t.platformDispatcher.platformBrightnessTestValue = dark
          ? Brightness.dark
          : Brightness.light;
      t.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(() async {
        t.platformDispatcher.clearPlatformBrightnessTestValue();
        t.platformDispatcher.clearTextScaleFactorTestValue();
        await t.binding.setSurfaceSize(null);
      });
      await open(t, [() => expense('15'), () => reply]);
      await submit(t, 'Lunch 15 WeChat');
      await t.pumpAndSettle();
      await t.tap(find.text('Edit'));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('Amount')), '20');
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      final edited = (await entries()).single;
      expect(edited.amountMinor, 2000);
      await t.tap(find.text('Undo'));
      await t.pumpAndSettle();
      expect(find.text('Restore'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is AmountText &&
              w.m == const Money(-2000, 'CNY') &&
              w.decoration == TextDecoration.lineThrough,
        ),
        findsOneWidget,
      );
      final gate = Completer<void>();
      final waiting = fixture.db.transaction(() => gate.future);
      await t.pump();
      try {
        await t.tap(find.text('Restore'));
        await t.pump();
        expect(find.text('Restoring…'), findsOneWidget);
      } finally {
        gate.complete();
        await waiting;
      }
      await t.pumpAndSettle();
      expect(await entries(), [edited]);
      expect(find.text('Restore'), findsNothing);
      expect(find.text('Undo'), findsOneWidget);
      expect(find.text('Edit'), findsOneWidget);
      expect(find.byType(ChatActionCard), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
  testWidgets('P08 damaged JSON never crashes Chat or enables a write', (
    t,
  ) async {
    await chat.addAction(
      turnId: await chat.addUser('Coffee'),
      kind: 'saved',
      status: 'undone',
      toolName: 'add_expense',
      transactionId: 812,
      resultJson: '{"_restore":',
    );
    await open(t, []);
    expect(t.takeException(), isNull);
    expect(find.text('Restore unavailable for this entry.'), findsOneWidget);
    expect(find.text('Restore'), findsNothing);
  });
  testWidgets('P08 legacy undone card has no executable Restore', (t) async {
    await chat.addAction(
      turnId: await chat.addUser('Lunch'),
      kind: 'saved',
      status: 'undone',
      toolName: 'add_expense',
      transactionId: 999,
    );
    await open(t, []);
    await t.pumpAndSettle();
    expect(find.text('Restore unavailable for this entry.'), findsOneWidget);
    expect(find.text('Restore'), findsNothing);
  });
  testWidgets('P04 phone pair renders independent Edit and Undo receipts', (
    t,
  ) async {
    final coffee = tool('add_expense', {
      'amount': '15',
      'currency': 'CNY',
      'account_id': wechat.id,
      'category_id': food.id,
      'note': 'Coffee',
    }).toolCalls.single;
    await open(t, [
      () => LlmResponse(text: null, toolCalls: [coffee, coffee]),
      () => const LlmResponse(text: 'Both saved.', toolCalls: []),
    ]);
    await submit(t, 'I bought two separate coffees, 15rmb eavh from Wechat');
    await t.pumpAndSettle();
    expect(find.byType(ChatActionCard), findsNWidgets(2));
    expect(find.text('Edit'), findsNWidgets(2));
    expect(find.text('Undo'), findsNWidgets(2));
    final turn = await latest();
    await t.tap(find.text('Edit').last);
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('Amount')), '20');
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    final values = {for (final row in await entries()) row.id: row.amountMinor};
    expect(values[turn.actions.first.transactionId], 1500);
    expect(values[turn.actions.last.transactionId], 2000);
    await t.tap(find.text('Undo').first);
    await t.pumpAndSettle();
    expect((await entries()).single.id, turn.actions.last.transactionId);
    expect((await latest()).actions.map((a) => a.status), ['undone', 'saved']);
  });

  testWidgets(
    'shows the stored user message, thinking and saved receipt, then undoes it',
    (tester) async {
      final pending = Completer<LlmResponse>();
      await open(tester, [() => pending.future, () => reply]);
      await submit(tester);
      expect(find.bySemanticsLabel('Thinking'), findsOneWidget);
      expect(find.text('Lunch 28 please'), findsOneWidget);
      expect(tester.widget<TextField>(composer).enabled, isFalse);
      pending.complete(expense('28'));
      await tester.pumpAndSettle();
      expect(find.text('Lunch'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ChatActionCard),
          matching: find.byWidgetPredicate(
            (w) => w is AmountText && w.m == const Money(-2800, 'CNY'),
          ),
        ),
        findsOneWidget,
      );
      expect((await entries()).single.amountMinor, 2800);
      expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('Undone, the entry was removed'), findsOneWidget);
      expect(await entries(), isEmpty);
    },
  );

  for (final action in [
    'Confirm',
    'Cancel',
    'Edit and save',
    'Edit and close',
  ]) {
    testWidgets('pending entry proposal: $action', (tester) async {
      await open(tester, [() => expense('500'), () => reply]);
      await submit(tester, 'Lunch 500');
      await tester.pumpAndSettle();
      expect(await entries(), isEmpty);
      await tester.tap(find.text(action.startsWith('Edit') ? 'Edit' : action));
      await tester.pumpAndSettle();
      if (action.startsWith('Edit')) {
        expect(find.byType(EntryFormScreen), findsOneWidget);
        expect(find.text('Lunch'), findsOneWidget);
        if (action == 'Edit and save') {
          await tester.tap(find.text('Save'));
        } else {
          await tester.tap(find.byTooltip('Close'));
        }
        await tester.pumpAndSettle();
      }
      final stored = (await latest()).actions.single;
      if (action == 'Confirm' || action == 'Edit and save') {
        expect(stored.status, 'confirmed');
        expect(stored.transactionId, (await entries()).single.id);
        expect((await entries()).single.amountMinor, 50000);
      } else {
        expect(stored.status, action == 'Cancel' ? 'cancelled' : 'pending');
        expect(await entries(), isEmpty);
      }
    });
  }

  testWidgets(
    'no-key error opens Assistant settings and prefills the manual note',
    (tester) async {
      await open(tester, [
        () => throw const LlmException(LlmErrorKind.noApiKey, ''),
      ]);
      await submit(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open settings'));
      await tester.pumpAndSettle();
      expect(find.byType(AssistantSettingsScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add manually'));
      await tester.pumpAndSettle();
      expect(find.byType(EntryFormScreen), findsOneWidget);
      expect(find.text('Lunch 28 please'), findsOneWidget);
    },
  );

  testWidgets('retry hides the cancelled error from the same turn', (
    tester,
  ) async {
    await open(tester, [
      () => throw const LlmException(LlmErrorKind.network, ''),
      () => reply,
    ]);
    await submit(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsNothing);
    expect(find.text('Add manually'), findsNothing);
    expect(find.text('Lunch 28 please'), findsOneWidget);
    expect(find.text('Lunch details.'), findsOneWidget);
  });

  testWidgets('a proposal shows the preview name for an assumed account', (
    tester,
  ) async {
    await open(tester, [
      () => tool('add_expense', {
        ...expense('28').toolCalls.single.arguments,
        'assumed': ['account_id'],
      }),
      () => reply,
    ]);
    await submit(tester);
    await tester.pumpAndSettle();
    expect(find.text('Account assumed: WeChat'), findsOneWidget);
    expect(await entries(), isEmpty);
  });

  testWidgets('a stored assumption sentence is hidden on a proposal', (
    tester,
  ) async {
    final turnId = await chat.addUser('Remove WeChat');
    await chat.addAction(
      turnId: turnId,
      kind: 'proposed',
      status: 'pending',
      toolName: 'archive_account',
      argumentsJson: jsonEncode({
        'summary': 'Archive WeChat',
        'account_name': 'WeChat',
        'assumed': ['Archive instead of delete, to keep history'],
      }),
    );
    await open(tester, []);
    expect(find.textContaining('keep history'), findsNothing);
  });

  testWidgets('a receipt updates after deletion elsewhere', (tester) async {
    await open(tester, [() => expense('28'), () => reply]);
    await submit(tester);
    await tester.pumpAndSettle();
    await fixture.db.delete(fixture.db.transactions).go();
    await tester.pumpAndSettle();
    expect(find.text('Deleted'), findsOneWidget);
    expect(find.text('Restore'), findsNothing);
    expect(find.text('Undo'), findsNothing);
    expect(find.text('Edit'), findsNothing);
  });

  testWidgets(
    'new Upcoming blocker replaces the open Alipay deletion proposal',
    (tester) async {
      await open(tester, [
        () => tool('add_expense', {
          ...expense('28').toolCalls.single.arguments,
          'account_id': 2,
        }),
        () => reply,
        () => tool('delete_account', {'account_id': 2}),
        () => reply,
      ], fixedClock: true);
      await submit(tester, 'Lunch 28 from Alipay');
      await tester.pumpAndSettle();
      await submit(tester, 'Delete Alipay');
      await tester.pumpAndSettle();
      final button = find.text('Delete account and 1 entry');
      expect(button, findsOneWidget);
      final scope = ProviderScope.containerOf(tester.element(button));
      await scope
          .read(upcomingServiceProvider)
          .createSchedule(
            TransactionDraft(
              kind: 'expense',
              accountId: 2,
              categoryId: food.id,
              amount: const Money(5000, 'CNY'),
              at: fixture.now,
            ),
          );
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Deletion blocked. Alipay is used by upcoming items. Your account and entries are intact.',
        ),
        findsOneWidget,
      );
      expect(find.text('Move Upcoming'), findsOneWidget);
      expect(find.text('Review items'), findsOneWidget);
      expect(find.text('Archive account'), findsOneWidget);
      expect((await entries()).single.accountId, 2);
      expect(
        (await fixture.db.select(fixture.db.accounts).get()).any(
          (a) => a.id == 2,
        ),
        isTrue,
      );
    },
  );

  for (final (request, toolName, opensPreview) in [
    ('Delete Alipay. I use WeChat for groceries.', 'delete_account', false),
    (
      'Move Upcoming from Alipay to my WeChat account.',
      'move_upcoming_account_links',
      true,
    ),
  ]) {
    testWidgets('Upcoming destination intent: $request', (tester) async {
      final alipay = (await fixture.db.select(fixture.db.accounts).get())
          .singleWhere((account) => account.name == 'Alipay');
      await open(tester, [
        () => tool(toolName, {
          'account_id': alipay.id,
          'to_account_id': wechat.id,
        }),
        () => reply,
      ], fixedClock: true);
      final scope = providers(tester);
      final upcoming = scope.read(upcomingServiceProvider);
      final firstDue = fixture.now.subtract(const Duration(days: 7));
      await upcoming.createSchedule(
        TransactionDraft(
          kind: 'expense',
          accountId: alipay.id,
          categoryId: food.id,
          amount: const Money(5000, 'CNY'),
          at: firstDue,
          note: 'Internet bill',
        ),
        repeat: UpcomingRepeat.weekly,
      );
      await upcoming.materializeThrough(firstDue);
      await scope
          .read(ledgerServiceProvider)
          .addExpense(
            accountId: alipay.id,
            categoryId: food.id,
            amount: const Money(2800, 'CNY'),
            at: fixture.now,
          );
      final schedulesBefore = await fixture.db
          .select(fixture.db.upcomingSchedules)
          .get();
      final occurrencesBefore = await upcoming.occurrences();
      final entriesBefore = await entries();
      expect(occurrencesBefore, hasLength(1));

      await submit(tester, request);
      await tester.pumpAndSettle();

      if (opensPreview) {
        expect(
          find.text('Move Upcoming from Alipay to WeChat'),
          findsOneWidget,
        );
        expect(find.text('Confirm move'), findsOneWidget);
        expect((await latest()).actions.single.status, 'pending');
      } else {
        expect(
          find.text(
            'Deletion blocked. Alipay is used by upcoming items. Your account and entries are intact.',
          ),
          findsOneWidget,
        );
        expect(find.text('Move Upcoming'), findsOneWidget);
        expect(find.text('Confirm move'), findsNothing);
      }
      expect(find.text('Delete account and 1 entry'), findsNothing);
      expect(
        await fixture.db.select(fixture.db.upcomingSchedules).get(),
        schedulesBefore,
      );
      expect(await upcoming.occurrences(), occurrencesBefore);
      expect(await entries(), entriesBefore);
    });
  }

  for (final destination in [
    'from picker',
    'to named destination',
    'named in a follow-up',
  ]) {
    final named = destination == 'to named destination';
    final followup = destination == 'named in a follow-up';
    testWidgets(
      'moves linked Upcoming $destination and reviews deletion separately',
      (tester) async {
        await open(tester, [
          () => tool('add_expense', {
            ...expense('28').toolCalls.single.arguments,
            'account_id': 2,
          }),
          () => reply,
          () => tool('delete_account', {
            'account_id': 2,
            if (named) 'to_account_id': 1,
          }),
          if (followup)
            () => tool('move_upcoming_account_links', {
              'account_id': 2,
              'to_account_id': 1,
            }),
          () => reply,
        ], fixedClock: true);
        await submit(tester, 'Lunch 28 from Alipay');
        await tester.pumpAndSettle();
        final scope = ProviderScope.containerOf(tester.element(composer));
        final upcoming = scope.read(upcomingServiceProvider);
        final rule = await upcoming.createSchedule(
          TransactionDraft(
            kind: 'expense',
            accountId: 2,
            categoryId: food.id,
            amount: const Money(5000, 'CNY'),
            at: fixture.now.subtract(const Duration(days: 1)),
            note: 'Internet bill',
          ),
          repeat: UpcomingRepeat.monthly,
        );
        await submit(
          tester,
          named
              ? 'Delete Alipay after moving Upcoming to WeChat'
              : 'Delete Alipay',
        );
        await tester.pumpAndSettle();
        if (!named) {
          expect(
            find.text(
              'Deletion blocked. Alipay is used by upcoming items. Your account and entries are intact.',
            ),
            findsOneWidget,
          );
          await tester.tap(find.text('Review items'));
          await tester.pumpAndSettle();
          expect(find.text('Internet bill'), findsOneWidget);
          await tester.tap(find.text('Close'));
          await tester.pumpAndSettle();
          if (followup) {
            await submit(tester, 'WeChat');
          } else {
            await tester.tap(find.text('Move Upcoming'));
            await tester.pumpAndSettle();
            expect(find.text('Pakistani bank'), findsNothing);
            await tester.tap(find.widgetWithText(ListTile, 'WeChat'));
          }
          await tester.pumpAndSettle();
        }
        expect(
          find.text('Move Upcoming from Alipay to WeChat'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Internet bill, ¥50.00, due'),
          findsOneWidget,
        );
        expect(await upcoming.occurrences(), isEmpty);
        expect(find.text('Delete account and 1 entry'), findsNothing);
        if (destination == 'from picker') {
          await upcoming.createSchedule(
            TransactionDraft(
              kind: 'expense',
              accountId: 2,
              categoryId: food.id,
              amount: const Money(2200, 'CNY'),
              at: fixture.now.add(const Duration(days: 40)),
              note: 'New bill',
            ),
          );
          await tester.ensureVisible(find.text('Confirm move'));
          await tester.tap(find.text('Confirm move'));
          await tester.pumpAndSettle();
          expect(
            find.text(
              'Changed before you confirmed, see the new version below',
            ),
            findsOneWidget,
          );
          expect(find.textContaining('New bill, ¥22.00'), findsOneWidget);
          expect((await upcoming.schedule(rule))!.accountId, 2);
          expect(await upcoming.occurrences(), isEmpty);
        }
        await tester.ensureVisible(find.text('Confirm move'));
        await tester.tap(find.text('Confirm move'));
        await tester.pumpAndSettle();
        expect((await upcoming.schedule(rule))!.accountId, 1);
        expect((await upcoming.occurrences()).single.accountId, 1);
        expect((await entries()).single.accountId, 2);
        expect(find.text('Upcoming moved'), findsOneWidget);
        await tester.tap(find.text('Review deletion'));
        await tester.pumpAndSettle();
        expect(find.text('Delete account and 1 entry'), findsOneWidget);
        expect(await entries(), hasLength(1));
        if (destination == 'from picker') {
          await upcoming.createSchedule(
            TransactionDraft(
              kind: 'expense',
              accountId: 2,
              categoryId: food.id,
              amount: const Money(1230, 'CNY'),
              at: fixture.now,
            ),
          );
        }
        await tester.tap(find.text('Delete account and 1 entry'));
        await tester.pumpAndSettle();
        if (destination == 'from picker') {
          expect(
            find.text(
              'Deletion blocked. Alipay is used by upcoming items. Your account and entries are intact.',
            ),
            findsWidgets,
          );
          expect(find.text('Move Upcoming'), findsWidgets);
          expect((await entries()).single.accountId, 2);
          expect(
            (await fixture.db.select(fixture.db.accounts).get()).any(
              (a) => a.id == 2,
            ),
            isTrue,
          );
          return;
        }
        expect(await entries(), isEmpty);
        expect(
          (await fixture.db.select(fixture.db.accounts).get()).any(
            (a) => a.id == 2,
          ),
          isFalse,
        );
        expect((await upcoming.occurrences()).single.accountId, 1);
      },
    );
  }
  testWidgets('a destructive proposal shows the shared warning and label', (
    tester,
  ) async {
    await open(tester, [
      () => expense('28'),
      () => reply,
      () => tool('delete_account', {'account_id': wechat.id}),
      () => reply,
    ]);
    await submit(tester);
    await tester.pumpAndSettle();
    await submit(tester, 'Delete WeChat');
    await tester.pumpAndSettle();
    final proposal = find.byWidgetPredicate(
      (w) => w is ChatActionCard && w.action.status == 'pending',
    );
    expect(
      find.text('This permanently deletes the account and its 1 entry.'),
      findsOneWidget,
    );
    final destructive = find.widgetWithText(
      FilledButton,
      'Delete account and 1 entry',
    );
    final colors = Theme.of(tester.element(destructive))
        .extension<AppColors>()!;
    expect(
      tester
          .widget<FilledButton>(destructive)
          .style!
          .backgroundColor!
          .resolve({}),
      colors.warning,
    );
    expect(
      find.descendant(of: proposal, matching: find.text('Edit')),
      findsNothing,
    );
    expect((await entries()).single.accountId, wechat.id);
  });

  testWidgets('editing a pending edit confirms the same entry without Undo', (
    tester,
  ) async {
    await open(tester, [
      () => expense('28'),
      () => reply,
      () async => tool('edit_entry', {
        'entry_id': (await entries()).single.id,
        'note': 'Updated lunch',
      }),
      () => reply,
    ]);
    await submit(tester);
    await tester.pumpAndSettle();
    final id = (await entries()).single.id;
    await submit(tester, 'Change the lunch note to Updated lunch');
    await tester.pumpAndSettle();
    final editCard = find.byWidgetPredicate(
      (w) => w is ChatActionCard && w.action.toolName == 'edit_entry',
    );
    await tester.tap(
      find.descendant(of: editCard, matching: find.text('Edit')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Updated lunch'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect((await latest()).actions.single.status, 'confirmed');
    expect((await latest()).actions.single.transactionId, id);
    expect((await entries()).single.note, 'Updated lunch');
    expect(
      find.descendant(of: editCard, matching: find.text('Done')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: editCard, matching: find.text('Undo')),
      findsNothing,
    );
    final originalCard = find.byWidgetPredicate(
      (w) => w is ChatActionCard && w.action.toolName == 'add_expense',
    );
    final updated = find.descendant(
      of: originalCard,
      matching: find.text('Updated lunch'),
    );
    await tester.scrollUntilVisible(updated, 90, scrollable: chatHistory);
    expect(updated, findsOneWidget);
  });

  testWidgets(
    'a changed proposal explains the failure above the fresh version',
    (tester) async {
      await open(tester, [() => expense('500'), () => reply]);
      await submit(tester, 'Lunch 500');
      await tester.pumpAndSettle();
      await AccountService(fixture.db)
          .renameAccount(wechat.id, 'WeChat wallet');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      final old = find.text(
        'Changed before you confirmed, see the new version below',
      );
      final fresh = find.textContaining('WeChat wallet').first;
      expect(old, findsOneWidget);
      expect(tester.getTopLeft(old).dy, lessThan(tester.getTopLeft(fresh).dy));
      expect(find.text('Confirm'), findsOneWidget);
      expect(await entries(), isEmpty);
    },
  );

  testWidgets(
    'busy disables card actions and an ignored send keeps the draft',
    (tester) async {
      final pending = Completer<LlmResponse>();
      await open(tester, [
        () => expense('28'),
        () => reply,
        () => expense('500'),
        () => reply,
        () => pending.future,
      ]);
      await submit(tester);
      await tester.pumpAndSettle();
      await submit(tester, 'Large lunch 500');
      await tester.pumpAndSettle();
      await tester.enterText(composer, 'Keep this draft');
      await tester.pump();
      final oldSend = tester.widget<IconButton>(send).onPressed!;
      final loop = ProviderScope.containerOf(tester.element(composer))
          .read(agentLoopProvider);
      final running = loop.send('Hold');
      oldSend();
      await tester.pump();
      await tester.pump();
      expect(tester.widget<IconButton>(send).onPressed, isNull);
      expect(tester.widget<TextField>(composer).enabled, isFalse);
      expect(
        tester.widget<TextField>(composer).controller!.text,
        'Keep this draft',
      );
      for (final label in ['Edit', 'Confirm', 'Cancel', 'Undo']) {
        final action = find.text(label);
        if (action.evaluate().isEmpty) {
          await tester.scrollUntilVisible(action, 90, scrollable: chatHistory);
        }
        final buttons = find.ancestor(
          of: action,
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        );
        expect(buttons, findsWidgets);
        expect(
          tester
              .widgetList<ButtonStyleButton>(buttons)
              .every((button) => button.onPressed == null),
          isTrue,
        );
      }
      pending.complete(reply);
      await running;
      await tester.pumpAndSettle();
      expect((await chat.watchTurns().first).map((turn) => turn.user.text), [
        'Lunch 28 please',
        'Large lunch 500',
        'Hold',
      ]);
      expect(
        tester.widget<TextField>(composer).controller!.text,
        'Keep this draft',
      );
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('all action cards build in ${brightness.name}', (tester) async {
      final turnId = await chat.addUser('Card examples');
      final preview = jsonEncode({
        'summary': 'Lunch at WeChat',
        'kind': 'expense',
        'amount': {'minor': 2800, 'currency': 'CNY'},
        'account_name': 'WeChat',
        'category_name': 'Food',
        'at': '2026-11-28T12:41:00',
      });
      for (final state in [
        (kind: 'saved', status: 'saved', tool: 'add_expense'),
        (kind: 'saved', status: 'undone', tool: 'add_expense'),
        (kind: 'proposed', status: 'confirmed', tool: 'add_transfer'),
        (kind: 'proposed', status: 'pending', tool: 'add_expense'),
        (kind: 'proposed', status: 'cancelled', tool: 'add_expense'),
        (kind: 'proposed', status: 'failed', tool: 'add_expense'),
        (kind: 'proposed', status: 'confirmed', tool: 'delete_account'),
        (kind: 'error', status: 'failed', tool: null),
      ]) {
        await chat.addAction(
          turnId: turnId,
          kind: state.kind,
          status: state.status,
          toolName: state.tool,
          argumentsJson: state.tool == 'add_transfer'
              ? jsonEncode({
                  ...jsonDecode(preview) as Map<String, Object?>,
                  'kind': 'transfer',
                  'to_account_name': 'Alipay',
                  'received': {'minor': 2800, 'currency': 'CNY'},
                })
              : preview,
          resultJson: '{"kind":"network"}',
        );
      }
      final actions = await chat.actionsForTurn(turnId);
      await tester.pumpWidget(
        fixture.build(
          child: MaterialApp(
            theme: buildTheme(brightness),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    for (final action in actions)
                      ChatActionCard(
                        action: action,
                        userText: 'Card examples',
                        newest: true,
                        busy: false,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(ChatActionCard), findsNWidgets(actions.length));
      expect(find.text('Undone, the entry was removed'), findsOneWidget);
      expect(find.text('Cancelled'), findsOneWidget);
      expect(find.text('Done'), findsOneWidget);
      expect(find.text('Transfer'), findsOneWidget);
      expect(find.text('WeChat to Alipay'), findsOneWidget);
      expect(find.text('received ¥28.00'), findsOneWidget);
      expect(find.text('Add manually'), findsOneWidget);
    });
  }

  List<double> dotAlphas(WidgetTester tester) => [
    for (var i = 0; i < 3; i++)
      ((tester
                      .widget<Container>(
                        find.byKey(ValueKey('thinking-dot-$i')),
                      )
                      .decoration
                  as BoxDecoration)
              .color!)
          .a,
  ];

  testWidgets('thinking dots pulse in sequence when animations are allowed', (
    tester,
  ) async {
    final pending = Completer<LlmResponse>();
    await open(tester, [() => pending.future]);
    await submit(tester);
    expect(find.byKey(const ValueKey('thinking-fade')), findsNothing);

    // Dot 0 peaks at the start of the cycle, then dots 1 and 2 follow.
    final start = dotAlphas(tester);
    expect(start[0], greaterThan(start[1]));
    expect(start[0], greaterThan(start[2]));
    await tester.pump(const Duration(milliseconds: 300));
    final second = dotAlphas(tester);
    expect(second[1], greaterThan(second[0]));
    expect(second[1], greaterThan(second[2]));
    await tester.pump(const Duration(milliseconds: 300));
    final third = dotAlphas(tester);
    expect(third[2], greaterThan(third[0]));
    expect(third[2], greaterThan(third[1]));
    // The pulse is clearly visible, not a few percent.
    final all = [...start, ...second, ...third];
    expect(all.reduce(math.max) - all.reduce(math.min), greaterThan(.5));
    // It repeats after a full cycle.
    await tester.pump(const Duration(milliseconds: 300));
    expect(dotAlphas(tester)[0], closeTo(start[0], .02));
    expect(find.bySemanticsLabel('Thinking'), findsOneWidget);
    expect(find.textContaining('Thinking'), findsNothing);
    pending.complete(reply);
    await tester.pumpAndSettle();
  });

  testWidgets('with animations off the whole row fades slowly and stays put', (
    tester,
  ) async {
    final pending = Completer<LlmResponse>();
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await open(tester, [() => pending.future]);
    await submit(tester);
    double rowOpacity() => tester
        .widget<Opacity>(find.byKey(const ValueKey('thinking-fade')))
        .opacity;
    final position = tester.getTopLeft(
      find.byKey(const ValueKey('thinking-dot-1')),
    );
    final samples = <double>[rowOpacity()];
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 200));
      samples.add(rowOpacity());
      // No movement and no per-dot change: all dots stay at full brass.
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('thinking-dot-1'))),
        position,
      );
      expect(dotAlphas(tester), everyElement(1.0));
    }
    // One 1.2 s cycle: starts dim, brightens to full at 0.6 s, dims again.
    expect(samples.first, closeTo(.35, .02));
    expect(samples[3], closeTo(1, .02));
    expect(samples.last, closeTo(.35, .02));
    expect(
      samples.reduce(math.max) - samples.reduce(math.min),
      greaterThan(.5),
    );
    expect(find.bySemanticsLabel('Thinking'), findsOneWidget);
    pending.complete(reply);
    await tester.pumpAndSettle();
  });

  testWidgets('copies plain assistant text and dismisses the Copied pill', (
    tester,
  ) async {
    final turn = await chat.addUser('Question');
    await chat.addAssistant(turn, '**Total**\n- One item');
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await open(tester, []);
    expect(find.byTooltip('Copy'), findsNWidgets(2));
    await tester.enterText(composer, 'Draft\nLine two\nLine three\nLine four');
    await tester.pumpAndSettle();
    final assistantCopy = find.byTooltip('Copy').hitTestable().last;
    await tester.tap(assistantCopy);
    await tester.pump();
    expect(copied, 'Total\n• One item');
    expect(find.text('Copied'), findsOneWidget);
    expect(
      tester.getBottomLeft(find.text('Copied')).dy,
      lessThan(tester.getTopLeft(composer).dy),
    );
    await tester.pump(const Duration(milliseconds: 1500));
    expect(find.text('Copied'), findsNothing);
  });

  testWidgets('deletes message text and preserves replies, cards and ledger', (
    tester,
  ) async {
    await open(tester, [() => expense('28'), () => reply]);
    await submit(tester);
    await tester.pumpAndSettle();
    final before = await entries();
    final ledger = ProviderScope.containerOf(tester.element(composer))
        .read(ledgerServiceProvider);
    final balance = await ledger.watchBalances().first;
    final turn = await latest();
    await tester.tap(find.byTooltip('Delete message').first);
    await tester.pumpAndSettle();
    expect(find.text('Delete this message?'), findsOneWidget);
    expect(
      find.text(
        'Only the message is removed from Chat. Your entries and your balances stay as they are.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Lunch 28 please'), findsNothing);
    expect(find.text('Lunch details.'), findsOneWidget);
    expect(find.text('Saved'), findsOneWidget);
    expect(await entries(), before);
    expect(
      (await ledger.watchBalances().first).map((row) => row.balance),
      balance.map((row) => row.balance),
    );
    expect(await chat.actionsForTurn(turn.user.id), turn.actions);
  });

  testWidgets('reveals only the tapped older message actions', (tester) async {
    await chat.addUser('Older one');
    await chat.addUser('Older two');
    await chat.addUser('Newest message');
    await open(tester, []);
    expect(find.text('Tap a message to copy or delete it.'), findsNothing);
    expect(find.byTooltip('Copy'), findsOneWidget);
    await tester.tap(find.text('Older one'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Copy'), findsNWidgets(2));
    await tester.tap(find.text('Older two'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Copy'), findsNWidgets(2));
    await tester.tap(find.text('Today'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Copy'), findsOneWidget);
  });

  testWidgets('composer Enter inserts a newline and only Send submits', (
    tester,
  ) async {
    await open(tester, [() => reply]);
    await tester.enterText(composer, 'First line');
    final field = tester.widget<TextField>(composer);
    expect(field.textInputAction, TextInputAction.newline);
    await tester.testTextInput.receiveAction(TextInputAction.newline);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'First line\nSecond line',
        selection: TextSelection.collapsed(offset: 22),
      ),
    );
    await tester.pump();
    expect(await chat.watchTurns().first, isEmpty);
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect((await latest()).user.text, 'First line\nSecond line');
  });
  group('Chat keyboard transition', () {
    void useAndroidViewport(WidgetTester tester, double safeBottom) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 840);
      tester.view.viewPadding = FakeViewPadding(bottom: safeBottom);
      tester.view.padding = FakeViewPadding(bottom: safeBottom);
      addTearDown(tester.view.reset);
    }

    Future<void> keyboardFrame(
      WidgetTester tester,
      double inset,
      double safeBottom,
    ) async {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      tester.view.padding = FakeViewPadding(
        bottom: math.max(0, safeBottom - inset),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }

    Finder editableComposer() =>
        find.descendant(of: composer, matching: find.byType(EditableText));

    Finder wealthTab() =>
        find.ancestor(of: find.text('Wealth'), matching: find.byType(InkWell));

    Finder tabBar(WidgetTester tester) {
      final shell = tester
          .widgetList<Scaffold>(find.byType(Scaffold))
          .singleWhere((scaffold) => scaffold.bottomNavigationBar != null);
      return find.byWidget(shell.bottomNavigationBar!);
    }

    Future<Finder> openWithComposerHistory(WidgetTester tester) async {
      for (var index = 0; index < 18; index++) {
        await chat.addUser('Earlier composer message $index');
      }
      await open(tester, [() => expense('28'), () => reply, () => reply]);
      await submit(tester);
      await tester.pumpAndSettle();
      return find.byType(ChatActionCard);
    }

    ScrollPosition chatPosition(WidgetTester tester) =>
        tester.state<ScrollableState>(chatHistory).position;

    for (final brightness in Brightness.values) {
      testWidgets(
        'the ${brightness.name} composer clips translucent blur over a card',
        (tester) async {
          useAndroidViewport(tester, 24);
          await fixture.db
              .into(fixture.db.settings)
              .insertOnConflictUpdate(
                SettingsCompanion.insert(
                  key: 'themeMode',
                  value: brightness.name,
                ),
              );
          final card = await openWithComposerHistory(tester);

          for (final inset in [0.0, 280.0, 0.0]) {
            await keyboardFrame(tester, inset, 24);
            final filter = find.ancestor(
              of: composer,
              matching: find.byType(BackdropFilter),
            );
            expect(filter, findsOneWidget);
            final clip = find.ancestor(
              of: filter,
              matching: find.byType(ClipRRect),
            );
            expect(clip, findsOneWidget);
            final pillRect = tester.getRect(clip);
            final filtered = tester.widget<BackdropFilter>(filter);
            final pillFill =
                (filtered.child! as DecoratedBox).decoration as BoxDecoration;
            final colors = Theme.of(tester.element(composer))
                .extension<AppColors>()!;
            expect(pillFill.color!.a, lessThan(1));
            expect(pillFill.border, Border.all(color: colors.rule, width: .7));
            expect(
              pillRect.contains(tester.getCenter(find.byTooltip('Add entry'))),
              isTrue,
            );
            expect(pillRect.overlaps(tester.getRect(send)), isFalse);
            final button = tester.widget<IconButton>(send);
            expect(button.style!.shape!.resolve({}), isA<CircleBorder>());
            expect(
              tester.getRect(chatHistory).bottom,
              greaterThanOrEqualTo(pillRect.bottom),
            );

            final position = chatPosition(tester);
            position.jumpTo(0);
            await tester.pump();
            final moveBehind =
                pillRect.center.dy - tester.getBottomLeft(card).dy + 10;
            position.jumpTo(moveBehind);
            await tester.pump();
            expect(tester.getRect(card).overlaps(pillRect), isTrue);
          }

          await tester.tap(find.byTooltip('Add entry'));
          await tester.pumpAndSettle();
          expect(find.byType(EntryFormScreen), findsOneWidget);
          Navigator.of(tester.element(find.byType(EntryFormScreen))).pop();
          await tester.pumpAndSettle();
          await submit(tester, 'Draft from the translucent composer');
          await tester.pumpAndSettle();
          expect(
            (await latest()).user.text,
            'Draft from the translucent composer',
          );
        },
      );
    }

    testWidgets(
      'growing the scrolled-back draft keeps reading position and clears the latest card',
      (tester) async {
        useAndroidViewport(tester, 24);
        final card = await openWithComposerHistory(tester);
        await tester.enterText(composer, 'Line 1');
        await keyboardFrame(tester, 245, 24);
        chatPosition(tester).jumpTo(145);
        await tester.pump();
        final anchor = find.text('Earlier composer message 17');
        final anchorTop = tester.getTopLeft(anchor).dy;
        final oneLine = tester.getRect(composer);
        expect(
          tester.getRect(chatHistory).overlaps(tester.getRect(anchor)),
          isTrue,
        );

        for (var lines = 2; lines <= 4; lines++) {
          await tester.enterText(
            composer,
            List.generate(lines, (index) => 'Line ${index + 1}').join('\n'),
          );
          await tester.pump();
          expect(tester.getTopLeft(anchor).dy, closeTo(anchorTop, .01));
          expect(
            tester.getBottomLeft(composer).dy,
            closeTo(oneLine.bottom, .01),
          );
        }
        expect(tester.getSize(composer).height, greaterThan(oneLine.height));
        chatPosition(tester).jumpTo(0);
        await tester.pump();
        expect(
          tester.getBottomLeft(card).dy,
          lessThanOrEqualTo(tester.getTopLeft(composer).dy),
        );
      },
    );

    for (final safeBottom in [0.0, 24.0]) {
      testWidgets(
        'composer follows opening and dismissal in one transition with '
        '$safeBottom pixels of system navigation',
        (tester) async {
          useAndroidViewport(tester, safeBottom);
          await open(tester, []);
          await tester.tap(composer);
          await tester.pump();

          final field = tester.widget<EditableText>(editableComposer());
          expect(field.focusNode.hasFocus, isTrue);
          final bar = tester.getRect(tabBar(tester));
          final screenBottom = tester.view.physicalSize.height;
          final closedBottom = tester.getBottomLeft(composer).dy;
          final composerGap = bar.top - closedBottom;
          final barSafeArea = find.descendant(
            of: tabBar(tester),
            matching: find.byType(SafeArea),
          );
          final row = find.byWidget(tester.widget<SafeArea>(barSafeArea).child);
          expect(bar.bottom - tester.getRect(row).bottom, safeBottom);
          final frames = <double>[
            0,
            1,
            bar.height - 1,
            bar.height,
            bar.height + 1,
            bar.height + 32,
            280,
          ];

          for (final (direction, insets) in [
            ('dismissing', frames.reversed),
            ('opening', frames),
          ]) {
            final positions = <double>[];
            for (final inset in insets) {
              await keyboardFrame(tester, inset, safeBottom);
              positions.add(tester.getBottomLeft(composer).dy);
            }
            expect(
              positions,
              orderedEquals([
                for (final inset in insets)
                  closeTo(
                    screenBottom - math.max(bar.height, inset) - composerGap,
                    .01,
                  ),
              ]),
              reason: '$direction with keyboard insets $insets',
            );
          }
          await keyboardFrame(tester, 0, safeBottom);
          expect(field.focusNode.hasFocus, isTrue);
          expect(tester.getBottomLeft(composer).dy, closeTo(closedBottom, .01));
          expect(wealthTab().hitTestable(), findsOneWidget);
        },
      );
    }

    testWidgets('covered tabs cannot be tapped and work after dismissal', (
      tester,
    ) async {
      const safeBottom = 24.0;
      useAndroidViewport(tester, safeBottom);
      await open(tester, []);
      final bar = tester.getRect(tabBar(tester));
      final wealth = tester.getRect(wealthTab());
      await tester.tap(composer);
      await tester.pump();

      for (final inset in [280.0, bar.height - 16]) {
        await keyboardFrame(tester, inset, safeBottom);
        expect(wealthTab().hitTestable(), findsNothing);
        // Also try the exposed part of a control during partial overlap.
        await tester.tapAt(Offset(wealth.center.dx, wealth.top + 8));
        await tester.tapAt(wealth.center);
        await tester.pump();
        expect(composer, findsOneWidget);
      }

      await keyboardFrame(tester, 0, safeBottom);
      expect(
        tester.widget<EditableText>(editableComposer()).focusNode.hasFocus,
        isTrue,
      );
      await tester.tapAt(wealth.center);
      await tester.pumpAndSettle();
      expect(composer, findsNothing);
      expect(find.text('Everything you have, in yuan'), findsOneWidget);
    });
  });
}
