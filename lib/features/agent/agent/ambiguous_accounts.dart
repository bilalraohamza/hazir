import '../../../data/db/app_database.dart';

/// Account arguments the guard checks on entry writes.
const _accountFields = ['account_id', 'from_account_id', 'to_account_id'];

/// Words that name each currency in Rao's messages.
const _currencyWords = {
  'CNY': ['cny', 'rmb', 'yuan', 'kuai', '¥', '￥', '元', '块'],
  'PKR': ['pkr', 'rs', 'rs.', 'rupee', 'rupees', '₨'],
  'USD': ['usd', 'dollar', 'dollars', r'$', r'us$'],
};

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
      if (group.length > 1 && _mentions(text, base))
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
        _mentions(text, account.name.toLowerCase())) ||
    (_currencyWords[account.currency] ?? const [])
        .followedBy([account.currency.toLowerCase()])
        .any((word) => _mentions(text, word));

/// Whole-word match. Spaces in [phrase] match any whitespace, and letters
/// next to the match end it, so "cash" does not match "cashback".
bool _mentions(String text, String phrase) {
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
