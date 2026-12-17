import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../budgets/budget_save_service.dart';
import '../../../core/money/money.dart';
import '../../ledger/deletion_service.dart';
import '../../ledger/ledger_errors.dart';
import '../chat/chat_repository.dart';
import '../chat/chat_restore_snapshot.dart';
import '../chat/assistant_response.dart';
import '../chat/assistant_text_cleanup.dart';
import '../llm/llm_client.dart';
import '../policy/save_policy.dart';
import '../settings/agent_settings.dart';
import '../tools/budget_tools.dart' show budgetScopeClarification;
import '../tools/tool_registry.dart';
import '../tools/tool_spec.dart';
import '../tools/write_tool.dart' show previewChanged, sameJsonValue;
import 'account_creation_request.dart';
import 'ambiguous_accounts.dart';
import 'context_builder.dart';
import 'entry_replay.dart';
import 'purchase_request.dart' show asksForInstructions;
import 'system_prompt.dart';

const _unrequested = ToolError(
  'not_requested',
  'I left out a change I couldn’t match to your instructions. Could you specify the details in a new message?',
);
const _newEntryTools = {'add_expense', 'add_income', 'add_transfer'};
const _completed = {'saved', 'confirmed'};
const _completionCheck =
    'Rewrite only. Do not call tools or claim a change. Ask a short clarification if needed.';

typedef DryRunTrace = ({
  void Function(ToolCall, ToolResult, Decision?) onValidation,
  void Function(ToolCall, ToolResult) onResult,
});

enum _Operation { confirm, cancel, undo, restore }

enum _Outcome { completed, changed, failed, uncertain, unavailable }

class AgentLoop {
  AgentLoop(
    this._llm,
    this._tools,
    this._policy,
    this._chat,
    this._context,
    this._settings,
    this._deletion, {
    this.dryRun,
    BudgetSaveService? budgetSaves,
  }) : _budgetSaves = budgetSaves,
       assert(dryRun != null || budgetSaves != null);

  // Only the read-only evaluation harness omits this dependency.
  final BudgetSaveService? _budgetSaves;
  int _uncertainGeneration = 0;

  final LlmClient _llm;
  final ToolRegistry _tools;
  final SavePolicy _policy;
  final ChatRepository _chat;
  final AgentContextBuilder _context;
  final AgentSettingsRepository _settings;
  final DeletionService _deletion;
  final DryRunTrace? dryRun;
  final feedback = ValueNotifier<String?>(null);
  (int, _Operation)? _uncertain;
  BudgetSaveResult<int>? _editorAttempt;
  bool editorNeedsCheck(int id) => _uncertain == (id, _Operation.confirm);
  bool get needsCheck => _uncertain != null;

  final _busy = ValueNotifier(false);

  ValueListenable<bool> get busy => _busy;
  bool _thinking = false;

  bool get isThinking => _thinking;

  Future<void> send(String userText, {VoidCallback? onStored}) async {
    if (userText.trim().isEmpty) return;
    await _whileIdle(() async {
      final turnId = await _chat.addUser(userText);
      onStored?.call();
      await _run(await _chat.userMessage(turnId));
    }, thinking: true);
  }

  Future<void> retry(int turnId) => _whileIdle(() async {
    final turns = await _chat.watchTurns(limit: 1).first;
    if (turns.isEmpty || turns.single.user.id != turnId) return;
    final turn = turns.single;
    if (turn.user.deletedAt != null) return;
    final newest = turn.actions.lastOrNull;
    if (newest == null || newest.kind != 'error' || newest.status != 'failed') {
      return;
    }
    await _chat.setActionStatus(newest.id, 'cancelled');
    await _run(turn.user, retrying: true);
  }, thinking: true);

  Future<void> _whileIdle(
    Future<void> Function() work, {
    bool thinking = false,
  }) async {
    if (_busy.value || needsCheck) return;
    feedback.value = null;
    _thinking = thinking;
    _busy.value = true;
    try {
      await work();
    } catch (_) {
      feedback.value =
          'Couldn’t verify the action. Check your entries before trying again.';
    } finally {
      _thinking = false;
      _busy.value = false;
    }
  }

  Future<void> _run(ChatMessage user, {bool retrying = false}) async {
    final rejected = <ToolCall, ToolError>{};
    ToolCall? historyRead;
    var staleRead = false;
    try {
      final context = await _context.build();
      final messages = await _requestMessages(
        user,
        context,
        retrying: retrying,
      );
      final guidance = asksForInstructions(user.text);
      final creation = guidance
          ? null
          : await AccountCreationRequest.resolve(user, _chat);
      final schemas = _tools.schemas();
      final replay = EntryReplay(user, context, retrying: retrying);
      (String, String)? lastFailedCall;
      for (var round = 0; round < 6; round++) {
        final response = await _llm.complete(
          messages: messages,
          tools: guidance ? const [] : schemas,
        );
        // Some providers emit calls even with tools disabled. Ask once for
        // prose, without dispatching calls or running purchase recovery.
        if (guidance) {
          if (response.toolCalls.isNotEmpty && round == 0) {
            messages.add(
              const SystemMessage(
                'Explain the steps only. Do not call tools or claim any change.',
              ),
            );
            continue;
          }
          final explanation = withoutOutcomeClaims(
            cleanAssistantText(response.text ?? ''),
          );
          await _chat.addAssistant(
            user.id,
            explanation.isEmpty || requiresReceipt(user.text, explanation)
                ? 'I couldn’t verify those steps. Which part of Hazir would you like help with?'
                : explanation,
          );
          return;
        }
        // Only a successful original provider response reaches this branch.
        // Never dispatch provider-selected siblings or use wording correction
        // to authorize a write. Even a complete instruction only proposes.
        if (creation != null &&
            dryRun == null &&
            (response.toolCalls.isNotEmpty ||
                (response.text?.trim().isNotEmpty ?? false))) {
          await _offerAccount(user, creation);
          return;
        }
        if (response.toolCalls.isNotEmpty &&
            response.toolCalls.every((call) => call.name == 'create_account') &&
            dryRun == null) {
          await _chat.addAssistant(
            user.id,
            'To create an account, please give its name, currency and any opening balance.',
          );
          return;
        }
        if (response.toolCalls.isEmpty) {
          final text = response.text;
          if (text == null || text.trim().isEmpty) {
            await _recordError(
              user.id,
              LlmErrorKind.badResponse.name,
              rejected: await _rejectionText(user.id, rejected),
            );
            return;
          }
          final completed =
              (historyRead == null || replay.explicitPurchase) &&
              rejected.isEmpty &&
              await _completePurchases(
                user,
                replay,
                messages,
                text,
                withinLimit: round < 5,
              );
          // An unsolicited mutation must not suppress a legitimate read or
          // lend credibility to the provider's unverified numbers.
          final skipped =
              rejected.isNotEmpty &&
              rejected.values.every((e) => e.code == _unrequested.code);
          if (historyRead != null &&
              (skipped ||
                  (rejected.isEmpty &&
                      (completed ||
                          staleRead ||
                          replay.monthlyReport != null)))) {
            await _refreshHistory(
              user,
              context,
              historyRead,
              replay.monthlyReport,
              skipped: skipped,
            );
            return;
          }
          if (completed) return;
          await _finishReply(
            user,
            text,
            messages,
            rejected,
            readHistory: historyRead != null,
          );
          return;
        }

        final previousFailures = rejected.keys.toList();
        messages.add(AssistantMessage(response.text, response.toolCalls));
        var accountReviewShown = false;
        var excluded = false;
        for (final call in response.toolCalls) {
          var newAction = false;
          final result = await _runTool(
            user,
            call,
            replay: replay,
            onRecorded: () => newAction = true,
          );
          if (result is ToolOk &&
              (call.name == 'get_entries' || call.name == 'get_spending')) {
            historyRead = call;
            staleRead = false;
          } else if (newAction &&
              historyRead != null &&
              call.name == 'add_expense' &&
              result is ToolOk &&
              result.data['transaction_id'] != null) {
            staleRead = true;
          }
          dryRun?.onResult(call, result);
          messages.add(
            ToolMessage(call.id, call.name, jsonEncode(result.toJson())),
          );
          if (result is ToolError) {
            if (result.code == 'not_requested') {
              rejected[call] = result;
              continue;
            }
            if (result.code == excludedPurchase.code) {
              excluded = true;
              continue;
            }
            if (result.code == budgetScopeClarification.code ||
                result.code == entryClarification.code) {
              if (await _rejectionText(user.id, rejected) case final failure?) {
                await _chat.addAssistant(user.id, failure);
              }
              await _chat.addAssistant(user.id, result.message);
              return;
            }
            if ((call.name == 'delete_account' ||
                    call.name == 'move_upcoming_account_links') &&
                result.code == 'upcoming_reference') {
              accountReviewShown = true;
              continue;
            }
            if (_tools.byName(call.name)?.kind
                case ToolKind.write || ToolKind.destructive) {
              rejected[call] = result;
            }
            final failedCall = (call.name, call.rawArguments);
            if (failedCall == lastFailedCall) {
              await _recordToolFailure(user.id, rejected);
              return;
            }
            lastFailedCall = failedCall;
          } else {
            // Only a subsequent round can repair an earlier validation error.
            // A sibling success in the same response is a different operation.
            final matches = previousFailures
                .where(
                  (failed) =>
                      failed.name == call.name &&
                      rejected.containsKey(failed) &&
                      _sameTarget(failed, call, rejected[failed]!.code),
                )
                .toList();
            if (newAction && matches.length == 1) {
              rejected.remove(matches.single);
            }
            lastFailedCall = null;
            if ((call.name == 'delete_account' ||
                    call.name == 'move_upcoming_account_links') &&
                result is ToolOk &&
                result.data['status'] == 'waiting_for_confirmation') {
              accountReviewShown = true;
            }
          }
        }
        if (excluded &&
            historyRead == null &&
            rejected.isEmpty &&
            !accountReviewShown) {
          if (!hasOperationCard(await _chat.actionsForTurn(user.id))) {
            await _chat.addAssistant(user.id, excludedPurchase.message);
          }
          return;
        }
        if (accountReviewShown) {
          if (await _rejectionText(user.id, rejected) case final failure?) {
            await _chat.addAssistant(user.id, failure);
          }
          return;
        }
      }
      await _recordToolFailure(user.id, rejected);
    } on LlmException catch (error) {
      await _chat.transaction(() async {
        await _recordError(
          user.id,
          error.kind.name,
          detail: error.detail,
          rejected: await _rejectionText(user.id, rejected),
        );
      });
    } catch (_) {
      await _recordError(user.id, LlmErrorKind.badResponse.name);
    }
  }

  // Presentation only. Never use this comparison to authorize a write.
  bool _sameTarget(ToolCall failed, ToolCall corrected, String error) {
    final rejectedField = switch (error) {
      'unknown_category' ||
      'wrong_category_kind' ||
      'archived_category' => 'category_id',
      'unknown_account' || 'archived_account' => 'account_id',
      'unknown_currency' => 'currency',
      'invalid_amount' ||
      'amount_must_be_string' ||
      'non_positive_amount' => 'amount',
      _ => null,
    };
    for (final key in [
      'entry_id',
      'schedule_id',
      'occurrence_id',
      'account_id',
      'to_account_id',
      'category_id',
      'currency',
      'note',
      'amount',
    ]) {
      final old = failed.arguments[key], next = corrected.arguments[key];
      if (key == rejectedField || old == null || old == next) continue;
      if (key == 'amount') {
        final currency = corrected.arguments['currency'];
        if (currency is! String) return false;
        try {
          if (Money.parse(old.toString(), currency) ==
              Money.parse(next.toString(), currency)) {
            continue;
          }
        } on FormatException {
          continue;
        }
      }
      return false;
    }
    return true;
  }

  Future<String?> _rejectionText(
    int turnId,
    Map<ToolCall, ToolError> rejected,
  ) async {
    if (rejected.isEmpty) return null;
    final cards = hasOperationCard(await _chat.actionsForTurn(turnId));
    final failures = <String>[];
    for (final e in rejected.entries) {
      if (e.value.code == 'not_requested') {
        failures.add(e.value.message);
        continue;
      }
      final what = switch (e.key.name) {
        'add_expense' =>
          cards ? 'record another expense' : 'record the expense',
        'add_income' => 'record the income',
        'add_transfer' => 'record the transfer',
        _ => 'complete the requested change',
      };
      final reason = switch (e.value.code) {
        'invalid_amount' ||
        'amount_must_be_string' ||
        'non_positive_amount' => 'Check the amount.',
        'archived_account' => 'Unarchive the account first.',
        'unknown_category' => 'Check the category.',
        _ => 'Please check the details.',
      };
      failures.add('I couldn’t $what. $reason');
    }
    return failures.toSet().join('\n');
  }

  bool _asksForDetails(String text) => RegExp(
    r'[?？]|\b(?:clarify|specify|which account|please confirm|please provide|let me know|i need|could you|tell me|not sure|unsure|missing details)\b',
    caseSensitive: false,
  ).hasMatch(text);

  // This is part of the original execution, before wording cleanup. Only
  // application-identified missing expenses can be offered to the provider.
  Future<bool> _completePurchases(
    ChatMessage user,
    EntryReplay replay,
    List<LlmMessage> messages,
    String text, {
    required bool withinLimit,
  }) async {
    if (dryRun != null || needsCheck) return false;
    if (_asksForDetails(text)) return false;
    if (replay.uncertainPrice) {
      await _chat.addAssistant(user.id, priceQuestion.message);
      return true;
    }
    final gap = await replay.outstanding(_chat);
    if (gap == null) return false;
    if (gap.eligible && withinLimit) {
      final response = await _llm.complete(
        messages: [
          ...messages,
          SystemMessage(
            'Supply only the missing expense calls in this list. Each object is one outstanding purchase. Do not repeat earlier calls. If uncertain ask a question. ${jsonEncode(gap.targets)}',
          ),
        ],
        tools: _tools
            .schemas()
            .where((s) => (s['function'] as Map)['name'] == 'add_expense')
            .toList(),
      );
      if (_asksForDetails(response.text ?? '')) {
        await _chat.addAssistant(user.id, gap.feedback);
        return true;
      }
      for (final call in response.toolCalls.take(gap.indices.length)) {
        if (call.name != 'add_expense') break;
        final outcome = await _runTool(
          user,
          call,
          replay: replay,
          completing: true,
        );
        if (outcome is ToolError) break;
      }
    }
    final remaining = await replay.outstanding(_chat);
    if (remaining != null) {
      await _chat.addAssistant(user.id, remaining.feedback);
    }
    return true;
  }

  // A lookup made before a later purchase can no longer answer the
  // question. Refresh through read-only tools without another model round.
  Future<void> _refreshHistory(
    ChatMessage user,
    AgentContext context,
    ToolCall read,
    String? report, {
    required bool skipped,
  }) async {
    const unavailable =
        'I couldn’t refresh the figures. Please check Cash flow.';
    var answer = unavailable;
    try {
      final args = read.arguments;
      final month = context.now.toLocal();
      final current = '${month.year}-${month.month.toString().padLeft(2, '0')}';
      if (read.name == 'get_spending' || report != null) {
        // Rebuild a mixed request's monthly filters only from the reporting
        // clause. The provider may have copied the purchase filters.
        var parameters = read.arguments;
        if (report != null) {
          final categories = context.categories
              .where(
                (c) =>
                    c.kind == 'expense' &&
                    mentionsTerm(report, c.name.toLowerCase()),
              )
              .toList();
          final accounts = context.accounts
              .where((a) => mentionsTerm(report, a.name.toLowerCase()))
              .toList();
          var qualifiers = report.replaceFirst(
            RegExp(r'^.*?\b(?:spent|spending|expenses)\b'),
            '',
          );
          for (final name in [
            ...categories.map((c) => c.name),
            ...accounts.map((a) => a.name),
          ]) {
            qualifiers = qualifiers.replaceAll(name.toLowerCase(), ' ');
          }
          qualifiers = qualifiers.replaceAll(
            RegExp(
              r'\b(?:this month|across all accounts|in total|overall|on|from|using|with|for|my|in|via)\b|[\s.?!]',
            ),
            '',
          );
          if (categories.length > 1 ||
              accounts.length > 1 ||
              qualifiers.isNotEmpty) {
            await _chat.addAssistant(
              user.id,
              'Which category and account should I include in this month’s spending?',
              noChangesNotice: false,
            );
            return;
          }
          parameters = {
            'period': current,
            if (categories.isNotEmpty) 'category_id': categories.single.id,
            if (accounts.isNotEmpty) 'account_id': accounts.single.id,
          };
        }
        final result = await _tools
            .byName('get_spending')
            ?.run
            ?.call(parameters);
        if (result is ToolOk) {
          final name = context.categories
              .where(
                (c) => c.id.toString() == parameters['category_id'].toString(),
              )
              .firstOrNull
              ?.name;
          final period = switch (parameters['period']) {
            'this_month' => 'this month',
            'last_month' => 'last month',
            final String s when s == current => 'this month',
            final String s => 'in $s',
            _ => '',
          };
          final amount = (result.data['total'] as Map)['formatted'];
          final excluded = result.data['unconverted_count'] as int;
          final account = context.accounts
              .where(
                (a) => a.id.toString() == parameters['account_id'].toString(),
              )
              .firstOrNull;
          final label =
              (name == null ? 'Spending' : '$name spending') +
              (account == null ? '' : ' from ${account.name}');
          answer = excluded == 0
              ? '$label $period is $amount.'
              : '$label $period counted so far is $amount. Missing rates excluded $excluded entries.';
        }
      } else {
        final result = await _tools.byName('get_entries')?.run?.call(args);
        if (result is ToolOk) {
          final totals = result.data['totals'] as Map;
          final out = (totals['money_out'] as Map)['total'] as Map?;
          final incoming = (totals['money_in'] as Map)['total'] as Map?;
          answer =
              'Matching entries: ${totals['count']}. Money out: ${out?['formatted'] ?? 'unavailable'}. Money in: ${incoming?['formatted'] ?? 'unavailable'}.';
        }
      }
    } on Exception {
      // A failed refresh must not cause the committed purchase to be retried.
    }
    if (skipped) answer = '$answer\n${_unrequested.message}';
    await _chat.addAssistant(user.id, answer, noChangesNotice: false);
  }

  Future<void> _finishReply(
    ChatMessage user,
    String raw,
    List<LlmMessage> messages,
    Map<ToolCall, ToolError> rejected, {
    required bool readHistory,
  }) async {
    final turnId = user.id;
    final actions = await _chat.actionsForTurn(turnId);
    final cards = hasOperationCard(actions);
    final text = cleanAssistantText(raw);
    if (await _rejectionText(turnId, rejected) case final failure?) {
      await _chat.addAssistant(turnId, failure);
      return;
    }
    final useful = withoutOutcomeClaims(
      text,
      request: user.text,
      readHistory: readHistory,
    );
    if (cards || (useful.isNotEmpty && !requiresReceipt(user.text, useful))) {
      if (useful.isNotEmpty) {
        // Persist the read interpretation only after filtering the reply.
        // Null keeps the legacy path. True is the old unsupported-change notice.
        await _chat.addAssistant(
          turnId,
          useful,
          noChangesNotice: readHistory ? false : null,
        );
      }
      return;
    }
    // Isolated from the tool loop. A provider may return unsolicited tool
    // calls even with an empty schema list. Never dispatch them or retry.
    var safe = unverifiedChange;
    try {
      final response = await _llm.complete(
        messages: [
          ...messages,
          if (text.isNotEmpty) AssistantMessage(text, const []),
          const SystemMessage(_completionCheck),
        ],
        tools: const [],
      );
      final rewrite = cleanAssistantText(response.text ?? '');
      if (response.toolCalls.isEmpty &&
          rewrite.endsWith('?') &&
          !rewrite.contains(RegExp(r'[.!?]\s')) &&
          !hasOutcomeClaim(rewrite)) {
        safe = rewrite;
      }
    } on Exception {
      // The optional rewrite cannot justify retrying the financial request.
    }
    await _chat.addAssistant(turnId, safe);
  }

  Future<List<LlmMessage>> _requestMessages(
    ChatMessage user,
    AgentContext context, {
    required bool retrying,
  }) async {
    final history = await _chat.historyBefore(user.id, 8);
    final dialogue = <LlmMessage>[];
    final questions = {
      for (final m in history)
        if (m.role == 'user') m.id: m.text,
    };
    final turns = <int, List<ChatAction>>{};
    final records = <Map<String, Object?>>[];
    for (final message in history) {
      final isUser = message.role == 'user';
      final turnId = isUser ? message.id : message.turnId!;
      if (!turns.containsKey(turnId)) {
        final actions = await _chat.actionsForTurn(turnId);
        turns[turnId] = actions;
        for (final action in distinctReceipts(actions)) {
          if (action.kind == 'answer' || action.kind == 'error') continue;
          records.add({
            'message_index': dialogue.length,
            ...await _contextRecord(action),
          });
        }
      }
      if (isUser) {
        dialogue.add(UserMessage(message.text));
      } else {
        final text = visibleReply(
          message,
          turns[turnId]!,
          request: questions[turnId] ?? '',
        );
        if (text.isNotEmpty) dialogue.add(AssistantMessage(text, const []));
      }
    }
    final retry = [
      if (retrying)
        for (final action in await _chat.actionsForTurn(user.id))
          if (_completed.contains(action.status)) await _contextRecord(action),
    ];
    return [
      SystemMessage(
        [
          systemPrompt(context),
          if (records.isNotEmpty) jsonEncode({'recent_actions': records}),
        ].join('\n'),
      ),
      ...dialogue,
      if (retry.isNotEmpty) SystemMessage(jsonEncode({'retry_actions': retry})),
      UserMessage(user.text),
    ];
  }

  // Allowlist only the fields needed for follow-ups. Never forward full
  // previews, comparison snapshots, provider summaries or transaction notes.
  Future<Map<String, Object?>> _contextRecord(ChatAction action) async {
    final preview = _storedMap(action.argumentsJson);
    final id = action.transactionId;
    final live = id == null || !_completed.contains(action.status)
        ? null
        : await _chat.entry(id);
    return {
      'operation': action.toolName,
      'status': action.status,
      'transaction_id': ?id,
      if (id != null && _completed.contains(action.status))
        'exists': live != null,
      if (live != null) ...{
        'account_id': live.accountId,
        'category_id': ?live.categoryId,
        'to_account_id': ?live.toAccountId,
        'amount_minor': live.amountMinor,
        'currency': live.currency,
      } else
        for (final key in [
          'account_id',
          'to_account_id',
          'category_id',
          'occurrence_id',
          'schedule_id',
          'entry_id',
          'account_name',
          'to_account_name',
          'category_name',
          'month',
          'scope',
        ])
          if (preview[key] is int || preview[key] is String) key: preview[key],
      if (action.status == 'failed' &&
          _storedMap(action.resultJson)['code'] == 'upcoming_reference')
        'blocked_by_upcoming': true,
    };
  }

  Future<void> _offerAccount(
    ChatMessage user,
    AccountCreationRequest request,
  ) => _chat.transaction(() async {
    if (request.question case final question?) {
      await _chat.addAssistant(user.id, question);
      return;
    }
    const name = 'create_account';
    final tool = _tools.byName(name);
    final validated = await tool?.validate?.call({
      'name': request.name,
      'currency': request.currency,
      'opening_amount': request.amount,
    });
    if (validated is! ToolOk) {
      await _chat.addAssistant(
        user.id,
        validated is ToolError && validated.code == 'duplicate_name'
            ? 'An active account already has that name. Please choose another name.'
            : 'I couldn’t validate the account. Please check the details.',
      );
      return;
    }
    final preview = validated.data;
    for (final action in await _chat.pendingAccountCreations()) {
      final existing = _storedMap(action.argumentsJson);
      if (existing['account_name'].toString().trim().toLowerCase() !=
          request.name!.trim().toLowerCase()) {
        continue;
      }
      if (action.turnId == user.id) return;
      final opening = existing['opening_amount'];
      final same =
          existing['currency'] == request.currency &&
          opening is Map &&
          opening['minor'] == (preview['opening_amount'] as Map)['minor'];
      await _chat.addAssistant(
        user.id,
        same
            ? 'Review the pending proposal for ${request.name} above.'
            : 'A pending proposal for ${request.name} has different details. Review or cancel it before requesting a change.',
      );
      return;
    }
    if ((await _chat.actionsForTurn(user.id)).any((a) => a.toolName == name)) {
      await _chat.addAssistant(
        user.id,
        'Please review the previous account request before starting a new one.',
      );
      return;
    }
    await _propose(
      user.id,
      name,
      preview,
      await _settings.readLargeAmountThreshold(),
    );
  });

  Future<ToolResult> _runTool(
    ChatMessage user,
    ToolCall call, {
    required EntryReplay? replay,
    bool completing = false,
    bool destinationPicked = false,
    VoidCallback? onRecorded,
  }) async {
    final tool = _tools.byName(call.name);
    if (tool == null) {
      return const ToolError(
        'unknown_tool',
        'Use a tool from the supplied list.',
      );
    }
    final raw = call.rawArguments.trim();
    if (call.arguments.isEmpty &&
        raw.isNotEmpty &&
        raw != '{}' &&
        raw != 'null') {
      const error = ToolError(
        'invalid_arguments',
        'Send arguments as a JSON object.',
      );
      if (tool.kind != ToolKind.read) {
        dryRun?.onValidation(call, error, null);
      }
      return error;
    }
    if (tool.kind == ToolKind.read) {
      final result = await tool.run!(call.arguments);
      if (tool.name == 'get_affordability' && result is ToolOk) {
        await _chat.addAction(
          turnId: user.id,
          kind: 'answer',
          status: 'shown',
          toolName: tool.name,
          resultJson: jsonEncode(result.toJson()),
        );
      }
      return result;
    }

    final args = {...call.arguments};
    // Only the linked picker or an explicit source/destination instruction
    // can authorize the move. Neither can authorize a deletion.
    if (tool.name == 'move_upcoming_account_links' &&
        !destinationPicked &&
        !await _userChoseDestination(user, args)) {
      final deletion = _tools.byName('delete_account');
      final blocked = await deletion?.validate?.call({
        'account_id': args['account_id'],
      });
      if (blocked is ToolError && blocked.code == 'upcoming_reference') {
        if (replay != null &&
            !await replay.instruction.permits(
              _chat,
              _context,
              'delete_account',
              blocked.details,
            )) {
          return _unrequested;
        }
        await _chat.transaction(() => _recordBlockedDeletion(user.id, blocked));
        return blocked;
      }
      return const ToolError(
        'move_destination_required',
        'Name an active account in the same currency, or choose one in Chat.',
      );
    }
    if (_newEntryTools.contains(tool.name)) {
      // Keep the default date stable when the same turn is retried.
      args['at'] ??= user.createdAt.toLocal().toIso8601String();
    }
    if (_newEntryTools.contains(tool.name) || tool.name == 'edit_entry') {
      // Never trust the model to pick between accounts that share a name.
      final accounts = await _context.accounts();
      if (_newEntryTools.contains(tool.name) && !args.containsKey('currency')) {
        final source =
            args[tool.name == 'add_transfer'
                ? 'from_account_id'
                : 'account_id'];
        final named = accounts
            .where(
              (a) =>
                  !a.archived &&
                  a.id.toString() == source.toString() &&
                  mentionsTerm(user.text.toLowerCase(), a.name.toLowerCase()),
            )
            .firstOrNull;
        if (named != null) args['currency'] = named.currency;
      }
      final guessed = ambiguousAccountFields(user.text, accounts, args);
      final assumed = args['assumed'] ?? const <Object?>[];
      if (guessed.isNotEmpty && assumed is List) {
        args['assumed'] = {...assumed, ...guessed}.toList();
      }
    }
    return _chat.transaction(() async {
      final validation = await tool.validate!(args);
      if (validation is ToolError) {
        dryRun?.onValidation(call, validation, null);
        if (tool.name == 'delete_account' &&
            validation.code == 'upcoming_reference') {
          if (replay != null &&
              !await replay.instruction.permits(
                _chat,
                _context,
                tool.name,
                validation.details,
              )) {
            return _unrequested;
          }
          if (args['to_account_id'] != null) {
            final move = await _runTool(
              user,
              ToolCall(
                id: call.id,
                name: 'move_upcoming_account_links',
                arguments: args,
                rawArguments: jsonEncode(args),
              ),
              replay: replay,
            );
            if (move is ToolOk) return move;
          }
          await _recordBlockedDeletion(user.id, validation);
        }
        return validation;
      }
      final preview = (validation as ToolOk).data;
      if (preview['already_resolved'] == true) return validation;
      if (replay != null &&
          dryRun == null &&
          tool.name != 'move_upcoming_account_links' &&
          !await replay.instruction.permits(
            _chat,
            _context,
            tool.name,
            preview,
          )) {
        return _unrequested;
      }
      final previous =
          replay != null &&
              (_newEntryTools.contains(tool.name) || tool.name == 'edit_entry')
          ? await replay.match(_chat, user.id, preview, completing: completing)
          : await _findDuplicate(user.id, tool.name, preview);
      if (previous != null && dryRun == null) return previous;

      final threshold = await _settings.readLargeAmountThreshold();
      final decision = _policy.decide(
        toolName: tool.name,
        kind: tool.kind,
        preview: preview,
        threshold: threshold,
      );
      dryRun?.onValidation(call, validation, decision);
      if (previous != null) return previous;
      if (decision == Decision.propose) {
        await _propose(user.id, tool.name, preview, threshold);
        onRecorded?.call();
        return _pendingResult(preview);
      }

      // The scratch chat records the outcome so the model sees normal history.
      // Dry runs never invoke the callback that can change the ledger.
      final result = dryRun == null
          ? await tool.execute!(preview)
          : ToolOk({'summary': preview['summary']});
      if (result is ToolOk) {
        await _chat.addAction(
          turnId: user.id,
          kind: 'saved',
          status: 'saved',
          toolName: tool.name,
          argumentsJson: jsonEncode(preview),
          transactionId: _transactionId(result),
          resultJson: jsonEncode(result.toJson()),
        );
        onRecorded?.call();
      }
      return result;
    });
  }

  Future<bool> _userChoseDestination(
    ChatMessage user,
    Map<String, Object?> args,
  ) async {
    final source = int.tryParse(args['account_id'].toString());
    final destination = int.tryParse(args['to_account_id'].toString());
    if (source == null || destination == null) return false;
    final accounts = await _context.accounts();
    if (namesMoveDestination(
      user.text,
      accounts,
      sourceId: source,
      destinationId: destination,
      blockedFollowup: false,
    )) {
      return true;
    }
    final previous = (await _chat.historyBefore(
      user.id,
      8,
    )).where((message) => message.role == 'user').lastOrNull;
    if (previous == null) return false;
    final lastAction = (await _chat.actionsForTurn(previous.id)).lastOrNull;
    final blocked =
        lastAction?.toolName == 'delete_account' &&
        _storedMap(lastAction?.resultJson)['code'] == 'upcoming_reference' &&
        _storedMap(lastAction?.argumentsJson)['account_id'] == source;
    return blocked &&
        namesMoveDestination(
          user.text,
          accounts,
          sourceId: source,
          destinationId: destination,
          blockedFollowup: true,
        );
  }

  Future<ToolOk?> _findDuplicate(
    int turnId,
    String name,
    Map<String, Object?> preview,
  ) async {
    for (final action in await _chat.actionsForTurn(turnId)) {
      if (action.toolName != name ||
          (action.status != 'pending' && !_completed.contains(action.status))) {
        continue;
      }
      final stored = _storedMap(action.argumentsJson);
      final matches = name == 'move_upcoming_account_links'
          ? const [
              'account_id',
              'to_account_id',
              'schedules',
              'pending',
            ].every((field) => sameJsonValue(stored[field], preview[field]))
          : sameJsonValue(stored['arguments'], preview['arguments']) ||
                !previewChanged(
                  Map.of(stored)..remove('summary'),
                  Map.of(preview)..remove('summary'),
                );
      if (!matches) continue;
      return action.status == 'pending'
          ? _pendingResult(stored)
          : ToolOk(providerResult(action));
    }
    return null;
  }

  Future<int> _propose(
    int turnId,
    String name,
    Map<String, Object?> preview,
    Money threshold,
  ) {
    final assumed = preview['assumed'];
    final overLimit = switch (preview['policy_amount']) {
      {'minor': final int minor, 'currency': final String currency} =>
        currency == threshold.currency &&
            minor >= 0 &&
            minor >= threshold.minor,
      _ => false,
    };
    return _chat.addAction(
      turnId: turnId,
      kind: 'proposed',
      status: 'pending',
      toolName: name,
      argumentsJson: jsonEncode({
        ...preview,
        if (overLimit &&
            assumed is List &&
            assumed.isEmpty &&
            (name == 'add_expense' || name == 'add_income'))
          'over_limit': true,
      }),
    );
  }

  ToolOk _pendingResult(Map<String, Object?> preview) => ToolOk({
    'status': 'waiting_for_confirmation',
    'summary': preview['summary'],
  });

  Future<int> _recordError(
    int turnId,
    String kind, {
    String? detail,
    String? rejected,
  }) => _chat.addAction(
    turnId: turnId,
    kind: 'error',
    status: 'failed',
    resultJson: jsonEncode({
      'kind': kind,
      'detail': ?detail,
      'rejected': ?rejected,
    }),
  );

  Future<void> _recordToolFailure(
    int turnId,
    Map<ToolCall, ToolError> rejected,
  ) => _chat.transaction(() async {
    final mixed = hasOperationCard(await _chat.actionsForTurn(turnId));
    if (!mixed) {
      await _chat.addAssistant(
        turnId,
        "I couldn't do that. You can add it manually.",
      );
    }
    await _recordError(
      turnId,
      'tool_failed',
      rejected: mixed ? await _rejectionText(turnId, rejected) : null,
    );
  });

  Future<ToolError?> proposeAccountFollowup(
    int turnId,
    String toolName,
    int accountId, {
    int? destinationId,
  }) async {
    ToolError? error;
    await _whileIdle(() async {
      final actions = await _chat.actionsForTurn(turnId);
      final linked = actions.any(
        (a) =>
            _storedMap(a.argumentsJson)['account_id'] == accountId &&
            (a.toolName == 'delete_account' &&
                    a.status == 'failed' &&
                    _storedMap(a.resultJson)['code'] == 'upcoming_reference' ||
                a.toolName == 'move_upcoming_account_links' &&
                    a.status == 'confirmed'),
      );
      if (!linked ||
          !{
            'archive_account',
            'move_upcoming_account_links',
            'delete_account',
          }.contains(toolName)) {
        error = const ToolError(
          'not_requested',
          'Please review this account again.',
        );
        return;
      }
      final args = <String, Object?>{
        'account_id': accountId,
        'to_account_id': ?destinationId,
      };
      final result = await _runTool(
        await _chat.userMessage(turnId),
        ToolCall(
          id: 'account_followup',
          name: toolName,
          arguments: args,
          rawArguments: jsonEncode(args),
        ),
        // Explicit UI choice verified against the source card above.
        replay: null,
        destinationPicked: destinationId != null,
      );
      if (result is ToolError && result.code != 'upcoming_reference') {
        error = result;
      }
    });
    return error;
  }

  Future<void> _recordBlockedDeletion(int turnId, ToolError error) async {
    final accountId = error.details['account_id'];
    final actions = await _chat.actionsForTurn(turnId);
    if (actions.any(
      (action) =>
          action.toolName == 'delete_account' &&
          action.status == 'failed' &&
          _storedMap(action.resultJson)['code'] == 'upcoming_reference' &&
          _storedMap(action.argumentsJson)['account_id'] == accountId,
    )) {
      return;
    }
    await _chat.addAction(
      turnId: turnId,
      toolName: 'delete_account',
      kind: 'proposed',
      status: 'failed',
      argumentsJson: jsonEncode(error.details),
      resultJson: jsonEncode({'code': error.code, 'message': error.message}),
    );
  }

  Future<void> confirm(int actionId) => _whileIdle(() async {
    await _operate(actionId, _Operation.confirm);
  });

  Future<void> confirmAll(int turnId, {Set<int>? captured}) => _whileIdle(
    () async {
      final ids =
          captured ??
          (await _chat.actionsForTurn(turnId))
              .where(isPendingEntryProposal)
              .map((a) => a.id)
              .toSet();
      final counts = <_Outcome, int>{};
      var remaining = ids.length;
      for (final id in ids) {
        final outcome = await _operate(id, _Operation.confirm, bulk: true);
        remaining--;
        counts.update(outcome, (n) => n + 1, ifAbsent: () => 1);
        if (outcome == _Outcome.uncertain) break;
      }
      if (counts.keys.any((k) => k != _Outcome.completed)) {
        feedback.value = [
          for (final e in counts.entries)
            '${e.value} ${switch (e.key) {
              _Outcome.completed => 'confirmed',
              _Outcome.changed => e.value == 1 ? 'needs review' : 'need review',
              _Outcome.failed => 'failed',
              _Outcome.unavailable => 'already handled or unavailable',
              _Outcome.uncertain => 'could not be verified',
            }}',
          if (remaining > 0) '$remaining not processed',
        ].join(', ');
      }
    },
  );

  Future<void> checkStatus() async {
    final pending = _uncertain;
    if (pending == null || _busy.value) return;
    _busy.value = true;
    try {
      await _operate(
        pending.$1,
        pending.$2,
        checkOnly: true,
        generation: _uncertainGeneration,
      );
    } finally {
      _busy.value = false;
    }
  }

  Future<_Outcome> _operate(
    int id,
    _Operation op, {
    bool bulk = false,
    bool checkOnly = false,
    int generation = 0,
  }) async {
    if (op == _Operation.undo || op == _Operation.restore) {
      return _receiptOperation(id, op, generation, checkOnly);
    }
    _Outcome report(_Outcome result, String? message) {
      if (!bulk) feedback.value = message;
      return result;
    }

    String? original;
    if (!checkOnly) {
      try {
        original = (await _chat.action(id))?.status;
        if (op == _Operation.confirm) {
          await _confirm(id);
        } else {
          await _cancel(id);
        }
      } catch (_) {
        // An exception alone cannot tell us whether the commit succeeded.
      }
    }
    try {
      final row = await _chat.action(id);
      final state = row?.status;
      _uncertain = null;
      _editorAttempt = null;
      final expected = op == _Operation.confirm ? 'confirmed' : 'cancelled';
      if (state == expected && original != state) {
        return report(
          _Outcome.completed,
          checkOnly ? 'Action status verified.' : null,
        );
      }
      if (state == 'failed') {
        if (_storedMap(row!.resultJson)['reason'] == 'changed') {
          return report(
            _Outcome.changed,
            'Details changed. Review the updated proposal.',
          );
        }
        return report(
          _Outcome.failed,
          'This action could not be completed. Review the card.',
        );
      }
      if (state == 'pending') {
        return report(
          _Outcome.failed,
          checkOnly
              ? 'The proposal is still pending.'
              : op == _Operation.cancel
              ? 'Couldn’t cancel. The proposal is still pending.'
              : 'Couldn’t confirm. Nothing was saved.',
        );
      }
      return report(_Outcome.unavailable, switch (state) {
        'cancelled' => 'This proposal was cancelled.',
        'undone' => 'This entry was already undone.',
        'saved' || 'confirmed' => 'This action was already completed.',
        _ => 'This action is no longer available.',
      });
    } catch (_) {
      _uncertain = (id, op);
      return report(
        _Outcome.uncertain,
        'Couldn’t verify this action. Check its status before trying again.',
      );
    }
  }

  Future<void> _confirm(int actionId) async {
    if (dryRun != null) return;
    await _chat.transaction(() async {
      final action = await _chat.action(actionId);
      if (action == null || action.status != 'pending') return;
      final tool = _tools.byName(action.toolName ?? '');
      if (tool == null || tool.kind == ToolKind.read) {
        await _failConfirmation(
          actionId,
          const ToolError(
            'unknown_tool',
            'This action is no longer available.',
          ),
        );
        return;
      }
      final preview = _storedMap(action.argumentsJson);
      if (tool.name == 'create_account') {
        final user = await _chat.userMessage(action.turnId);
        final request = await AccountCreationRequest.resolve(user, _chat);
        final opening = preview['opening_amount'];
        if (user.deletedAt != null ||
            request == null ||
            request.question != null ||
            preview['account_name'] != request.name ||
            preview['currency'] != request.currency ||
            opening is! Map ||
            opening['currency'] != request.currency ||
            opening['minor'] !=
                Money.parse(request.amount!, request.currency!).minor) {
          await _failConfirmation(
            actionId,
            const ToolError(
              'changed',
              'Please request a fresh account preview.',
            ),
          );
          return;
        }
      }
      final result = await tool.execute!(preview);
      if (result is ToolOk) {
        await _chat.setActionStatus(
          actionId,
          'confirmed',
          transactionId: _transactionId(result),
          resultJson: jsonEncode(result.toJson()),
        );
        return;
      }
      final error = result as ToolError;
      if (error.code != 'changed' && error.code != 'invalid_preview') {
        await _failConfirmation(actionId, error);
        return;
      }
      final args = preview['arguments'];
      final fresh = args is Map<String, Object?>
          ? await tool.validate!(args)
          : const ToolError(
              'invalid_arguments',
              'The action arguments are unavailable.',
            );
      if (fresh is ToolOk && fresh.data['already_resolved'] == true) {
        await _chat.setActionStatus(
          actionId,
          'confirmed',
          transactionId: _transactionId(fresh),
          resultJson: jsonEncode(fresh.toJson()),
        );
      } else if (fresh is ToolOk) {
        await _chat.setActionStatus(
          actionId,
          'failed',
          resultJson: jsonEncode({'reason': 'changed'}),
        );
        await _propose(action.turnId, tool.name, {
          ...fresh.data,
          if (preview['purchase_position'] case final int position)
            'purchase_position': position,
        }, await _settings.readLargeAmountThreshold());
      } else {
        await _failConfirmation(actionId, fresh as ToolError);
      }
    });
  }

  Future<void> _failConfirmation(int actionId, ToolError error) =>
      _chat.setActionStatus(
        actionId,
        'failed',
        resultJson: jsonEncode({'code': error.code, 'message': error.message}),
      );

  Future<void> checkEditor(
    int id,
    int? entryId,
    Map<String, Object?>? baseline,
  ) async {
    final row = await _chat.action(id);
    if (row == null ||
        row.status != 'pending' ||
        !isEntryProposal(row) ||
        (row.toolName == 'edit_entry') != (entryId != null) ||
        _storedMap(row.argumentsJson)['entry_id'] != entryId) {
      throw const LedgerException(
        'unavailable',
        'This proposal is no longer pending.',
      );
    }
    if (entryId != null) {
      final current = await _chat.entry(entryId);
      if (current == null) {
        throw const LedgerException(
          'unknown_transaction',
          'This entry was removed.',
        );
      }
      if (!sameJsonValue(current.toJson(), baseline)) {
        throw const LedgerException(
          'conflict',
          'This entry changed while you were editing it. Your changes haven’t been saved.',
        );
      }
    }
  }

  // A missing acknowledgement is not evidence of rollback. The action and
  // the entry commit together, so recovery never has to invoke the write.
  Future<BudgetSaveResult<int>?> checkEditorSave(int id) async {
    if (_busy.value || !editorNeedsCheck(id)) return null;
    _busy.value = true;
    try {
      return await _readEditorOutcome(id);
    } finally {
      _busy.value = false;
    }
  }

  Future<BudgetSaveResult<int>?> _readEditorOutcome(int id) async {
    ChatAction? row;
    try {
      row = await _chat.action(id);
    } catch (_) {
      _uncertain = (id, _Operation.confirm);
      feedback.value =
          'Couldn’t verify this action. Check its status before trying again.';
      throw LedgerException('storage', feedback.value!);
    }
    final attempt = _editorAttempt;
    _editorAttempt = null;
    _uncertain = null;
    feedback.value = null;
    if (row?.status == 'confirmed' &&
        attempt != null &&
        row!.transactionId == attempt.value) {
      return attempt;
    }
    if (row != null && isPendingEntryProposal(row)) return null;
    throw const LedgerException(
      'unavailable',
      'This proposal is no longer pending. Review the Chat card.',
    );
  }

  Future<BudgetSaveResult<int>> saveEditor(
    int id,
    int? entryId,
    Map<String, Object?>? baseline,
    Future<BudgetSaveResult<int>> Function() write,
  ) async {
    if (_busy.value || needsCheck || dryRun != null) {
      throw const LedgerException(
        'busy',
        'Check the proposal status before saving.',
      );
    }
    _busy.value = true;
    _editorAttempt = null;
    try {
      final committed = await _chat.transaction(() async {
        await checkEditor(id, entryId, baseline);
        final value = await write();
        await _chat.setActionStatus(
          id,
          'confirmed',
          transactionId: value.value,
          resultJson: jsonEncode({
            'transaction_id': value.value,
            if (value.warning != null)
              'budget_warning': value.warning!.toJson(),
          }),
        );
        _editorAttempt = value;
        return value;
      });
      _editorAttempt = null;
      return committed;
    } catch (error) {
      if (error is LedgerException && _editorAttempt == null) rethrow;
      final saved = await _readEditorOutcome(id);
      if (saved != null) return saved;
      throw const LedgerException(
        'storage',
        'Couldn’t save your changes. Your draft is still here.',
      );
    } finally {
      _busy.value = false;
    }
  }

  Future<void> cancel(int actionId) => _whileIdle(() async {
    await _operate(actionId, _Operation.cancel);
  });

  Future<void> _cancel(int actionId) async {
    await _chat.transaction(() async {
      final action = await _chat.action(actionId);
      if (action?.status == 'pending') {
        await _chat.setActionStatus(actionId, 'cancelled');
      }
    });
  }

  Future<bool> undo(int actionId, {int generation = 0}) =>
      _changeReceipt(actionId, _Operation.undo, generation);

  Future<bool> restore(int actionId, {required int generation}) =>
      _changeReceipt(actionId, _Operation.restore, generation);

  Future<bool> _changeReceipt(int id, _Operation op, int generation) async {
    var result = _Outcome.unavailable;
    await _whileIdle(() async {
      result = await _operate(id, op, generation: generation);
    });
    return result == _Outcome.completed;
  }

  // Compare the cycle as well as status. A delayed tap from an earlier
  // saved -> undone -> saved sequence has no authority in this one.
  Future<_Outcome> _receiptOperation(
    int id,
    _Operation op,
    int generation,
    bool checkOnly,
  ) async {
    final restoring = op == _Operation.restore;
    if (dryRun != null) return _Outcome.unavailable;
    String? blocked;
    var attempted = checkOnly;
    if (!checkOnly) {
      try {
        await _chat.transaction(() async {
          final row = await _chat.action(id);
          if (row == null || !isCreation(row)) return;
          final result = restoreResult(row);
          if (generation < 0 || generationOf(result) != generation) return;
          if (restoring) {
            if (row.status != 'undone') return;
            final snapshot = ChatRestoreSnapshot.read(row, result);
            if (snapshot == null) {
              blocked = ChatRestoreSnapshot.unavailable;
              return;
            }
            attempted = true;
            final receipt = snapshot.receipt;
            final restored = await _budgetSaves!.restore(
              receipt.entry,
              () => _deletion.restoreTransaction(
                receipt.entry,
                account: receipt.account,
                destination: receipt.destination,
                category: receipt.category,
              ),
            );
            await _chat.setActionStatus(
              id,
              snapshot.previousStatus,
              resultJson: jsonEncode({
                'transaction_id': row.transactionId,
                '_generation': generation + 1,
                if (restored.warning case final warning?)
                  'budget_warning': warning.toJson(),
              }),
            );
          } else {
            if (!_completed.contains(row.status) || generation.isOdd) return;
            // Legacy receipts can lack a result. A contradictory identity
            // must never authorize deletion of either transaction.
            if ((result.containsKey('transaction_id') &&
                    result['transaction_id'] != row.transactionId) ||
                (row.resultJson != null && result.isEmpty) ||
                row.status != (row.kind == 'saved' ? 'saved' : 'confirmed')) {
              blocked = 'The receipt no longer matches this entry. Review it in All entries.';
              return;
            }
            final receipt = await _chat.currentReceipt(row.transactionId!);
            if (receipt == null) return;
            final snapshot = ChatRestoreSnapshot(receipt, row.status);
            final next = {
              'transaction_id': row.transactionId,
              '_generation': generation + 1,
              '_restore': snapshot.encode(row, generation + 1),
            };
            if (ChatRestoreSnapshot.read(
                  row.copyWith(status: 'undone'),
                  next,
                ) ==
                null) {
              blocked = 'Couldn’t preserve this entry for Restore. Review it in All entries.';
              return;
            }
            attempted = true;
            await _deletion.deleteTransaction(receipt.entry.id);
            await _chat.setActionStatus(
              id,
              'undone',
              resultJson: jsonEncode(next),
            );
          }
        });
      } on LedgerException catch (error) {
        if (error.code == 'restore_blocked') blocked = error.message;
      } catch (_) {
        // Verify from durable state even if the connection failed after commit.
      }
    }
    _Outcome report(_Outcome value, String? text) {
      feedback.value = text;
      return value;
    }

    try {
      final (row, exists) = await _chat.receiptState(id);
      _uncertain = null;
      if (row == null || !isCreation(row)) {
        return report(
          _Outcome.unavailable,
          'This action is no longer available.',
        );
      }
      final current = generationOf(restoreResult(row));
      final completed = _completed.contains(row.status);
      if (completed && !exists) {
        return report(_Outcome.unavailable, 'This entry was already removed.');
      }
      if (attempted &&
          current == generation + 1 &&
          generation >= 0 &&
          (restoring
              ? completed && exists
              : row.status == 'undone' && !exists)) {
        return report(
          _Outcome.completed,
          checkOnly ? 'Action status verified.' : null,
        );
      }
      if (current != generation) {
        return report(
          _Outcome.changed,
          'The entry changed. Check the latest card.',
        );
      }
      if (blocked != null) return report(_Outcome.unavailable, blocked);
      if (restoring && row.status == 'undone') {
        return report(
          _Outcome.failed,
          'Couldn’t restore. The entry is still undone.',
        );
      }
      if (!restoring && completed) {
        return report(
          _Outcome.failed,
          'Couldn’t undo. The entry is still recorded.',
        );
      }
      return report(
        _Outcome.unavailable,
        'This action is no longer available.',
      );
    } catch (_) {
      _uncertain = (id, op);
      _uncertainGeneration = generation;
      return report(
        _Outcome.uncertain,
        'Couldn’t verify this action. Check its status before trying again.',
      );
    }
  }
}

Map<String, Object?> _storedMap(String? json) =>
    json == null ? const {} : jsonDecode(json) as Map<String, Object?>;

int? _transactionId(ToolOk result) => switch (result.data['transaction_id']) {
  final int id => id,
  _ => null,
};
