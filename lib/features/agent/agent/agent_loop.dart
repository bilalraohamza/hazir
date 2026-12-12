import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../budgets/budget_save_service.dart';
import '../../../core/money/money.dart';
import '../../ledger/deletion_service.dart';
import '../chat/chat_repository.dart';
import '../llm/llm_client.dart';
import '../policy/save_policy.dart';
import '../settings/agent_settings.dart';
import '../tools/budget_tools.dart' show budgetScopeClarification;
import '../tools/tool_registry.dart';
import '../tools/tool_spec.dart';
import '../tools/write_tool.dart' show sameJsonValue;
import 'ambiguous_accounts.dart';
import 'context_builder.dart';
import 'entry_replay.dart';
import 'system_prompt.dart';

const _newEntryTools = {'add_expense', 'add_income', 'add_transfer'};
const _completed = {'saved', 'confirmed'};
final _completionClaim = RegExp(
  r'\b(saved|added|recorded|logged|deleted|removed|created|renamed|archived|updated|changed|moved|transferred|done)\b',
  caseSensitive: false,
);
const _completionCheck =
    'Check your last reply. No tool saved, changed or deleted anything in this message. If Rao asked for a change, call the tool now. If you were only describing earlier entries or asking a question, repeat your reply.';

typedef DryRunTrace = ({
  void Function(ToolCall, ToolResult, Decision?) onValidation,
  void Function(ToolCall, ToolResult) onResult,
});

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
  });

  final LlmClient _llm;
  final ToolRegistry _tools;
  final SavePolicy _policy;
  final ChatRepository _chat;
  final AgentContextBuilder _context;
  final AgentSettingsRepository _settings;
  final DeletionService _deletion;
  final DryRunTrace? dryRun;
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
    if (_busy.value) return;
    _thinking = thinking;
    _busy.value = true;
    try {
      await work();
    } catch (_) {
      // A storage failure can also prevent recording the error in chat.
    } finally {
      _thinking = false;
      _busy.value = false;
    }
  }

  Future<void> _run(ChatMessage user, {bool retrying = false}) async {
    try {
      final context = await _context.build();
      final messages = await _requestMessages(
        user,
        context,
        retrying: retrying,
      );
      final schemas = _tools.schemas();
      final replay = EntryReplay(user, context, retrying: retrying);
      (String, String)? lastFailedCall;
      var checkedCompletion = false;
      for (var round = 0; round < 6; round++) {
        final response = await _llm.complete(
          messages: messages,
          tools: schemas,
        );
        if (response.toolCalls.isEmpty) {
          final text = response.text;
          if (text == null || text.trim().isEmpty) {
            await _recordError(user.id, LlmErrorKind.badResponse.name);
            return;
          }
          final unsupportedClaim =
              _completionClaim.hasMatch(text) &&
              (await _chat.actionsForTurn(user.id))
                  .every((action) => action.kind == 'answer');
          if (unsupportedClaim && !checkedCompletion && round < 5) {
            checkedCompletion = true;
            messages.add(AssistantMessage(text, const []));
            messages.add(const SystemMessage(_completionCheck));
            continue;
          }
          await _chat.addAssistant(
            user.id,
            text,
            noChangesNotice: unsupportedClaim ? true : null,
          );
          return;
        }

        messages.add(AssistantMessage(response.text, response.toolCalls));
        var accountReviewShown = false;
        for (final call in response.toolCalls) {
          final result = await _runTool(user, call, replay: replay);
          dryRun?.onResult(call, result);
          messages.add(
            ToolMessage(call.id, call.name, jsonEncode(result.toJson())),
          );
          if (result is ToolError) {
            if (result.code == budgetScopeClarification.code ||
                result.code == entryClarification.code) {
              await _chat.addAssistant(user.id, result.message);
              return;
            }
            if ((call.name == 'delete_account' ||
                    call.name == 'move_upcoming_account_links') &&
                result.code == 'upcoming_reference') {
              accountReviewShown = true;
              continue;
            }
            final failedCall = (call.name, call.rawArguments);
            if (failedCall == lastFailedCall) {
              await _recordToolFailure(user.id);
              return;
            }
            lastFailedCall = failedCall;
          } else {
            lastFailedCall = null;
            if ((call.name == 'delete_account' ||
                    call.name == 'move_upcoming_account_links') &&
                result is ToolOk &&
                result.data['status'] == 'waiting_for_confirmation') {
              accountReviewShown = true;
            }
          }
        }
        if (accountReviewShown) return;
      }
      await _recordToolFailure(user.id);
    } on LlmException catch (error) {
      await _recordError(user.id, error.kind.name, detail: error.detail);
    } catch (_) {
      await _recordError(user.id, LlmErrorKind.badResponse.name);
    }
  }

  Future<List<LlmMessage>> _requestMessages(
    ChatMessage user,
    AgentContext context, {
    required bool retrying,
  }) async {
    final messages = <LlmMessage>[SystemMessage(systemPrompt(context))];
    final history = await _chat.historyBefore(user.id, 8);
    final turnsWithReplies = {
      for (final message in history)
        if (message.role == 'assistant') message.turnId,
    };
    final describedTurns = <int>{};
    for (final message in history) {
      final isUser = message.role == 'user';
      final turnId = isUser ? message.id : message.turnId!;
      if (isUser) {
        messages.add(UserMessage(message.text));
        if (turnsWithReplies.contains(turnId)) continue;
      }
      final actionLines = describedTurns.add(turnId)
          ? _historyActionLines(await _chat.actionsForTurn(turnId))
          : const <String>[];
      if (!isUser || actionLines.isNotEmpty) {
        messages.add(
          AssistantMessage(
            [if (!isUser) message.text, ...actionLines].join('\n'),
            const [],
          ),
        );
      }
    }
    if (retrying) {
      final actionLines = _savedLines(await _chat.actionsForTurn(user.id));
      if (actionLines.isNotEmpty) {
        messages.add(
          SystemMessage(
            'Already done in this turn, do not repeat: ${actionLines.join('\n')}',
          ),
        );
      }
    }
    messages.add(UserMessage(user.text));
    return messages;
  }

  List<String> _historyActionLines(List<ChatAction> actions) => [
    for (final action in actions)
      if (_accountOutcome(action) case final outcome?)
        outcome
      else if (_completed.contains(action.status))
        _savedLine(action),
  ];

  String? _accountOutcome(ChatAction action) {
    final preview = _storedMap(action.argumentsJson);
    final account = preview['account_name'];
    final destination = preview['to_account_name'];
    final result = _storedMap(action.resultJson);
    if (account is! String) return null;
    if (action.toolName == 'move_upcoming_account_links' &&
        destination is String) {
      return switch (action.status) {
        'confirmed' =>
          '[done: Moved Upcoming items from $account to $destination. This action did not delete $account.]',
        'pending' =>
          '[pending: Move Upcoming items from $account to $destination awaits confirmation.]',
        _ =>
          '[${action.status}: Move Upcoming items from $account to $destination.]',
      };
    }
    if (action.toolName != 'delete_account') return null;
    return switch (action.status) {
      'confirmed' => '[done: Deleted $account and its entries.]',
      'pending' =>
        '[pending: Deletion of $account is awaiting confirmation. The account and its entries are intact.]',
      'failed' when result['code'] == 'upcoming_reference' =>
        "${result['message']} You can name an active account in the same currency to move the Upcoming items to.",
      _ => '[${action.status}: Deletion of $account.]',
    };
  }

  List<String> _savedLines(List<ChatAction> actions) => [
    for (final action in actions)
      if (_completed.contains(action.status)) _savedLine(action),
  ];

  String _savedLine(ChatAction action) =>
      '[done: ${_savedSummary(action)}'
      '${action.transactionId == null ? '' : '; internal entry id ${action.transactionId}'}]';

  String _savedSummary(ChatAction action) =>
      (_storedMap(action.argumentsJson)['summary'] as String?) ??
      action.toolName ??
      'Completed action';

  Future<ToolResult> _runTool(
    ChatMessage user,
    ToolCall call, {
    EntryReplay? replay,
    bool destinationPicked = false,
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
    if (tool.name == 'move_upcoming_account_links' &&
        !destinationPicked &&
        !await _userChoseDestination(user, args)) {
      final deletion = _tools.byName('delete_account');
      final blocked = await deletion?.validate?.call({
        'account_id': args['account_id'],
      });
      if (blocked is ToolError && blocked.code == 'upcoming_reference') {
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
      final guessed = ambiguousAccountFields(
        user.text,
        await _context.accounts(),
        args,
      );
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
          if (args['to_account_id'] != null) {
            final move = await _runTool(
              user,
              ToolCall(
                id: call.id,
                name: 'move_upcoming_account_links',
                arguments: args,
                rawArguments: jsonEncode(args),
              ),
            );
            if (move is ToolOk) return move;
          }
          await _recordBlockedDeletion(user.id, validation);
        }
        return validation;
      }
      final preview = (validation as ToolOk).data;
      if (preview['already_resolved'] == true) return validation;
      final previous =
          replay != null &&
              (_newEntryTools.contains(tool.name) || tool.name == 'edit_entry')
          ? await replay.match(_chat, user.id, preview)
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
          : sameJsonValue(stored['arguments'], preview['arguments']);
      if (!matches) continue;
      return action.status == 'pending'
          ? _pendingResult(stored)
          : ToolOk(_storedMap(action.resultJson));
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

  Future<int> _recordError(int turnId, String kind, {String? detail}) =>
      _chat.addAction(
        turnId: turnId,
        kind: 'error',
        status: 'failed',
        resultJson: jsonEncode({'kind': kind, 'detail': ?detail}),
      );

  Future<void> _recordToolFailure(int turnId) => _chat.transaction(() async {
    await _chat.addAssistant(
      turnId,
      "I couldn't do that. You can add it manually.",
    );
    await _recordError(turnId, 'tool_failed');
  });

  Future<ToolError?> proposeAccountFollowup(
    int turnId,
    String toolName,
    int accountId, {
    int? destinationId,
  }) async {
    ToolError? error;
    await _whileIdle(() async {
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

  Future<void> confirm(int actionId) => _whileIdle(() => _confirm(actionId));

  Future<void> confirmAll(int turnId) => _whileIdle(() async {
    final actions = await _chat.actionsForTurn(turnId);
    for (final action in actions.where(isPendingEntryProposal)) {
      try {
        await _confirm(action.id);
      } catch (_) {
        await _failConfirmation(
          action.id,
          const ToolError('tool_failed', 'The action could not be completed.'),
        );
      }
    }
  });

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
      if (error.code != 'changed') {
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
        await _propose(
          action.turnId,
          tool.name,
          fresh.data,
          await _settings.readLargeAmountThreshold(),
        );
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

  Future<void> confirmWithEntry(
    int actionId,
    int transactionId, {
    BudgetCrossing? warning,
  }) => _whileIdle(() async {
    await _chat.transaction(() async {
      final action = await _chat.action(actionId);
      if (action == null ||
          action.kind != 'proposed' ||
          action.status != 'pending') {
        return;
      }
      if (action.toolName == 'edit_entry') {
        if (_storedMap(action.argumentsJson)['entry_id'] != transactionId) {
          return;
        }
      } else if (!_newEntryTools.contains(action.toolName)) {
        return;
      }
      await _chat.setActionStatus(
        actionId,
        'confirmed',
        transactionId: transactionId,
        resultJson: jsonEncode({
          'transaction_id': transactionId,
          if (warning != null) 'budget_warning': warning.toJson(),
        }),
      );
    });
  });

  Future<void> cancel(int actionId) => _whileIdle(() async {
    await _chat.transaction(() async {
      final action = await _chat.action(actionId);
      if (action?.status == 'pending') {
        await _chat.setActionStatus(actionId, 'cancelled');
      }
    });
  });

  Future<bool> undo(int actionId) async {
    if (dryRun != null) return false;
    var undone = false;
    await _whileIdle(() async {
      undone = await _chat.transaction(() async {
        final action = await _chat.action(actionId);
        final entry = action?.transactionId;
        if (action == null ||
            entry == null ||
            !_completed.contains(action.status) ||
            !_newEntryTools.contains(action.toolName)) {
          return false;
        }
        await _deletion.deleteTransaction(entry);
        await _chat.setActionStatus(actionId, 'undone');
        return true;
      });
    });
    return undone;
  }
}

Map<String, Object?> _storedMap(String? json) =>
    json == null ? const {} : jsonDecode(json) as Map<String, Object?>;

int? _transactionId(ToolOk result) => switch (result.data['transaction_id']) {
  final int id => id,
  _ => null,
};
