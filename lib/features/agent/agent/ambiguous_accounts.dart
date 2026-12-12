import '../../../data/db/app_database.dart';

/// Account arguments the guard checks on entry writes.
const _accountFields = ['account_id', 'from_account_id', 'to_account_id'];

/// Words that name each currency in Rao's messages.
const _currencyWords = {
  'CNY': ['cny', 'rmb', 'yuan', 'kuai', '¥', '￥', '元', '块'],
  'PKR': ['pkr', 'rs', 'rs.', 'rupee', 'rupees', '₨'],
  'USD': ['usd', 'dollar', 'dollars', r'$', r'us$'],
};

/// Explicit currency evidence shared by account disambiguation and retries.
Iterable<String> mentionedCurrencies(String text) => _currencyWords.entries
    .where((entry) => entry.value.any((word) => mentionsTerm(text, word)))
    .map((entry) => entry.key);

/// The account name without any bracketed part, lowercased:
/// "Cash (CNY)" and "Cash (PKR)" both give "cash".
String accountBaseName(String name) => name
    .toLowerCase()
    .replaceAll(RegExp(r'\s*[(（][^)）]*[)）]'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Returns the account arguments of [arguments] that the model chose from
/// several accounts sharing a base name in [message], when Rao named neither
/// that account's currency nor its full name. Those fields must be treated as
/// assumed so the entry is proposed, never saved silently.
List<String> ambiguousAccountFields(
  String message,
  List<Account> accounts,
  Map<String, Object?> arguments,
) {
  final text = message.toLowerCase();
  final groups = <String, List<Account>>{};
  for (final account in accounts.where((account) => !account.archived)) {
    final base = accountBaseName(account.name);
    if (base.isNotEmpty) (groups[base] ??= []).add(account);
  }
  final ambiguous = <int>{
    for (final MapEntry(key: base, value: group) in groups.entries)
      if (group.length > 1 && mentionsTerm(text, base))
        for (final account in group) account.id,
  };
  if (ambiguous.isEmpty) return const [];

  final byId = {for (final account in accounts) account.id: account};
  return [
    for (final field in _accountFields)
      if (_id(arguments[field]) case final id?
          when ambiguous.contains(id) && !_namesAccount(text, byId[id]!))
        field,
  ];
}

/// A full name only settles it when it says more than the shared base name:
/// "cash (pkr)" does, but "bank card" next to "Bank card (USD)" does not.
bool _namesAccount(String text, Account account) =>
    (accountBaseName(account.name) !=
            account.name.toLowerCase().replaceAll(RegExp(r'\s+'), ' ').trim() &&
        mentionsTerm(text, account.name.toLowerCase())) ||
    (_currencyWords[account.currency] ?? const [])
        .followedBy([account.currency.toLowerCase()])
        .any((word) => mentionsTerm(text, word));

/// Whole-word match. Spaces in [phrase] match any whitespace, and letters
/// next to the match end it, so "cash" does not match "cashback".
bool mentionsTerm(String text, String phrase) {
  // Symbols and CJK words have no word boundaries to check.
  if (!phrase.contains(RegExp('[a-z]'))) return text.contains(phrase);
  final words = phrase.trim().split(RegExp(r'\s+')).map(RegExp.escape);
  final pattern = words.join(r'\s+');
  if (pattern.isEmpty) return false;
  return RegExp(
    '(?<![\\p{L}])$pattern(?![\\p{L}])',
    unicode: true,
  ).hasMatch(text);
}

int? _id(Object? value) => switch (value) {
  final int id => id,
  final String text => int.tryParse(text.trim()),
  _ => null,
};

/// A model-provided ID is only a candidate. Match it to the user's words.
bool namesMoveDestination(
  String message,
  List<Account> accounts, {
  required int sourceId,
  required int destinationId,
  required bool blockedFollowup,
}) {
  final text = message.toLowerCase().replaceAll('’', "'").trim();
  final source = accounts.where((row) => row.id == sourceId).firstOrNull;
  final named = accounts.where(
    (row) =>
        row.id != sourceId &&
        !row.archived &&
        mentionsTerm(text, row.name.toLowerCase()),
  );
  if (source == null ||
      named.length != 1 ||
      named.single.id != destinationId ||
      named.single.currency != source.currency) {
    return false;
  }
  if (!blockedFollowup && !mentionsTerm(text, source.name.toLowerCase())) {
    return false;
  }
  final name = named.single.name.toLowerCase();
  final phrase = name.split(RegExp(r'\s+')).map(RegExp.escape).join(r'\s+');
  final target =
      r'(?:(?:the|my)\s+)?'
      '$phrase'
      r'(?![\p{L}])';
  final negative = RegExp(
    r"(?:\bnot|\bdon't|\bdo not|\bnever|\binstead of)\s+"
    r'(?:(?:move|reassign|use|pick|choose)\b[^,.!?]*?\s+)?(?:to\s+)?'
    '$target',
    unicode: true,
  );
  if (negative.hasMatch(text)) return false;

  // A short reply can choose an account when the previous turn was blocked.
  if (blockedFollowup &&
      RegExp(
        r'^(?:please\s+)?(?:(?:to|into|use|choose|pick|destination(?: is|:)?)\s+)?'
        '$target'
        r'(?:\s+account)?(?:,?\s+please)?[.!]?$',
        unicode: true,
      ).hasMatch(text)) {
    return true;
  }

  // Require the destination to belong to the same instruction as the move.
  return RegExp(
    r'(?:^|[.!?;\n]\s*)(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?'
    r'(?:(?:delete|remove)\s+[^.!?;\n]*?(?:,\s*|\b(?:after|and|then|by)\s+))?'
    r'(?:move|moving|reassign|reassigning)\b[^.!?;\n]*?'
    r'\b(?:upcoming|items|schedules|bills|them)\b[^.!?;\n]*?'
    r'\b(?:to|into)\s+'
    '$target',
    unicode: true,
  ).hasMatch(text);
}
