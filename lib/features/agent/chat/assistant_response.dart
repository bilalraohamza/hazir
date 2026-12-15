import 'assistant_text.dart';
import 'assistant_text_cleanup.dart';
import 'chat_repository.dart';

const unverifiedChange =
    'I couldn’t verify a change. Check your entries before trying again.';

// Cards own operation outcomes. Preserve explanations, quoted history and
// questions rather than treating every occurrence of "changed" as a write.
final _outcome = RegExp(
  r'\b(saved|added|recorded|logged|deleted|removed|created|renamed|archived|updated|changed|moved|transferred|done|confirmed|cancelled|undone|posted|skipped|completed?|successful(?:ly)?|processed|booked|paid|received|all set|now in your ledger|no changes?|nothing went through)\b',
  caseSensitive: false,
);
// A read can support a report, never a claim that a new change succeeded.
// Old conversations don't store get_entries results. Use the original
// question and date/amount evidence when projecting those replies.
final _period = RegExp(
  r'\b(?:last|yesterday|previously|earlier|during|in (?:\d{4}|January|February|March|April|May|June|July|August|September|October|November|December)|on \d{1,2})\b',
  caseSensitive: false,
);
final _historyQuestion = RegExp(
  r'^(?:how much|what|when|which|show|review|list|find|summari[sz]e|did I|where)\b',
  caseSensitive: false,
);
final _mutation = RegExp(
  r'^(?:please\s+)?(?:add|record|log|post|save|delete|remove|transfer|mark|change|edit|update|move|set|create|archive|cancel|undo)\b',
  caseSensitive: false,
);
final _resultState = RegExp(
  r'\b(?:(?:went|gone|going) through|on file|in (?:your|the) (?:ledger|books|records)|all taken care of|all sorted|taken care of|succeeded|success|went ahead|went well)\b',
  caseSensitive: false,
);
final _historicalSubject = RegExp(
  r'\b(?:you (?:paid|received|transferred|recorded|saved|added|logged)|paid you|(?:income|expenses?|entries|transactions) recorded|(?:balance|income|spending|savings|rate|total|budget) (?:has )?changed)\b',
  caseSensitive: false,
);
final _break = RegExp(r'(?<=[.!?])[ \t]+');

bool _claim(String sentence, {required bool reporting}) {
  final plain = sentence.replaceAll('**', '').trim();
  if (_resultState.hasMatch(plain)) return true;
  if (!_outcome.hasMatch(plain)) return false;
  if (plain.endsWith('?') &&
      RegExp(
        r'^(?:what|when|which|how|why|where|would|do|does|did|can|could|should|is|are)\b',
        caseSensitive: false,
      ).hasMatch(plain)) {
    return false;
  }
  if (RegExp(
    r'^(?:you have no recorded\b|your saved (?:entries|receipts|transactions)\b)',
    caseSensitive: false,
  ).hasMatch(plain)) {
    return false;
  }
  if (_historicalSubject.hasMatch(plain) &&
      !RegExp(
        r'\b(?:I|we|just|now|successfully)\b',
        caseSensitive: false,
      ).hasMatch(plain) &&
      (_period.hasMatch(plain) ||
          (reporting &&
              RegExp(
                r'(?:[¥$]|(?:CNY|PKR|USD|Rs)\b)\s*[\d,]+',
                caseSensitive: false,
              ).hasMatch(plain)))) {
    return false;
  }
  return true;
}

bool hasOutcomeClaim(String text) => text
    .split('\n')
    .any((line) => line.split(_break).any((s) => _claim(s, reporting: false)));

String withoutOutcomeClaims(
  String text, {
  String request = '',
  bool readHistory = false,
}) {
  final reporting = readHistory || _historyQuestion.hasMatch(request.trim());
  return text
      .split('\n')
      .map(
        (line) => line
            .split(_break)
            .where((s) => !_claim(s, reporting: reporting))
            .join(' '),
      )
      .join('\n')
      .trim();
}

// With an explicit write request and no receipt, even unfamiliar affirmative
// phrasing needs a clarification. No such inference ever dispatches a tool.
bool requiresReceipt(String request, String answer) =>
    _mutation.hasMatch(request.trim()) &&
    !answer.endsWith('?') &&
    !RegExp(
      r"^(?:I (?:can.t|couldn.t|cannot|need)|please|sorry|which|what)\b",
      caseSensitive: false,
    ).hasMatch(answer);

bool hasOperationCard(List<ChatAction> actions) =>
    actions.any((a) => a.kind == 'saved' || a.kind == 'proposed');

// Read-time projection only. Old messages are never migrated or rewritten.
String visibleReply(
  ChatMessage message,
  List<ChatAction> actions, {
  required String request,
}) {
  final cards = hasOperationCard(actions);
  final text = cleanAssistantText(message.text);
  // Explicit false preserves read context, never a write receipt. Apply
  // the same sentence checks even when the original question is out of view.
  final filtered = withoutOutcomeClaims(
    text,
    request: request,
    readHistory: message.noChangesNotice == false,
  );
  final visible = actions.any(isEntryProposal)
      ? AssistantText.withoutConfirmationStatus(filtered)
      : filtered;
  if (visible.isEmpty &&
      !cards &&
      (message.noChangesNotice == true || hasOutcomeClaim(text))) {
    return unverifiedChange;
  }
  return visible;
}

// Count a created transaction once even when a legacy turn references it
// repeatedly. A subsequent edit, proposal or failure remains a separate action.
Iterable<ChatAction> distinctReceipts(List<ChatAction> actions) sync* {
  final creations = <int>{};
  for (final action in actions) {
    if (action.transactionId case final id?) {
      if (const {
            'add_expense',
            'add_income',
            'add_transfer',
          }.contains(action.toolName) &&
          const {'saved', 'confirmed', 'undone'}.contains(action.status) &&
          !creations.add(id)) {
        continue;
      }
    }
    yield action;
  }
}
