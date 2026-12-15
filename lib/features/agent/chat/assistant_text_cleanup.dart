final _heading = RegExp(r'^[ \t]*#{1,6}(?:[ \t]+|$)', multiLine: true);
final _link = RegExp(r'\[([^\]\n]*)\]\((?:[^()\n]|\([^()\n]*\))*\)');
final _dash = RegExp(r'[ \t]*[\u2013\u2014][ \t]*');

// Only assistant output passes through this boundary. Do not filter user
// messages, stored notes, currency amounts, order numbers or invoice numbers.
final _marker = RegExp(
  r'\[(?:done|pending|saved|confirmed|cancelled|undone|failed|replayed|error)\s*:[^\]]*(?:\]|$)',
  caseSensitive: false,
);
// Only strip labelled app identifiers. Bare numbers, invoice IDs and order
// references may be part of the answer. Remove the whole list as one unit.
const _idLabel =
    r'\b(?:internal[ \t_-]+)?(?:entry|transaction|account|category|schedule|occurrence|turn|action|database|tool[_ ]?call)[ \t_-]*ids?\b';
const _idList =
    _idLabel +
    r'[ \t]*[:=：-]?[ \t]*\[?#?\d+(?:[ \t]*(?:,(?:[ \t]*and\b)?|;|/|&|\band\b)[ \t]*#?\d+)*\]?';
final _inlineId = RegExp(
  r'[ \t]*\([ \t]*' + _idList + r'[ \t]*\)|' + _idList,
  caseSensitive: false,
);
final _metadata = RegExp(
  '$_idLabel'
  r'|\bto[_ ]?account[_ ]?ids?\b'
  r'|\b(?:waiting_for_confirmation|recent_actions|retry_actions|tool_calls?|tool_name|arguments_json|result_json|original_record|policy_amount|replay_key)\b'
  r'|\b(?:add|edit|delete|move|create|list|get|set|update|remove|archive|skip|mark|rename|merge)_[a-z_]+\b'
  r'|\b(?:entry|transaction|account|category|occurrence|schedule)\s*#\s*\d+'
  r'|(?:\bcall\s+|^\s*)id\s*[:=]\s*[\w-]+|^\s*(?:active accounts|active categories|private data only)\b'
  r'|\[\s*\d+\s*,\s*"[^"]*"\s*,\s*"(?:expense|income|CNY|PKR|USD)"\s*\]'
  r'|\b(?:message_index|amount_minor|due_day|result_json|call_id|transaction_ids|replay_record|tool_result|tool_call_id|raw_arguments)\b'
  r'|\binternal\s+(?:id|reference|record|key)\b|already done in this turn|private action data',
  caseSensitive: false,
);
final _technicalObject = RegExp(
  r'"(?:id|role|operation|status|tool|function|arguments|name|minor|account_id|transaction_id|summary|assumed|kind|code)"\s*:',
  caseSensitive: false,
);
final _sentences = RegExp(r'(?<=[.!?])\s+');

String publicAssistantText(String source) {
  final text = source.replaceAll(_marker, '').replaceAll('`', '');
  // A tool payload may span several lines. Do not keep individual fields
  // from a private object, even if the provider returned malformed JSON.
  final start = text.indexOf('{');
  final end = text.lastIndexOf('}');
  final prose =
      start >= 0 &&
          (_technicalObject.hasMatch(text) ||
              _metadata.hasMatch(text.substring(start)))
      ? text.replaceRange(start, end < start ? text.length : end + 1, '')
      : text;
  return prose
      .replaceAll(_inlineId, '')
      .split('\n')
      .map((line) {
        if (RegExp(r'^[ \t]*[.,;:]*[ \t]*$').hasMatch(line)) return '';
        if (!_metadata.hasMatch(line)) return line.trimRight();
        return line
            .split(_sentences)
            .where((s) => !_metadata.hasMatch(s))
            .join(' ')
            .trimRight();
      })
      .join('\n')
      .trim();
}

String cleanAssistantText(String text) =>
    publicAssistantText(text)
        .replaceAll(_heading, '')
        .replaceAllMapped(_link, (match) => match[1]!)
        .replaceAll('`', '')
        .replaceAll(_dash, ', ');
