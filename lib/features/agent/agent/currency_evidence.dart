// Chat vocabulary only. Financial services still receive canonical codes.
const _aliases = {
  'CNY': [
    'chinese yuan',
    'renminbi',
    'cny',
    'rmb',
    'yuan',
    'kuai',
    '¥',
    '￥',
    '元',
    '块',
  ],
  'PKR': [
    'pakistani rupees',
    'pakistani rupee',
    'pkr',
    'rs.',
    'rs',
    'rupees',
    'rupee',
    '₨',
  ],
  'USD': ['us dollars', 'us dollar', 'usd', 'dollars', 'dollar', r'us$', r'$'],
};

String _normalize(String text) =>
    text.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');

String? currencyToken(String value) {
  final token = _normalize(value);
  for (final group in _aliases.entries) {
    if (group.value.contains(token)) return group.key;
  }
  return null;
}

// Letters delimit words. Digits and currency symbols may touch the price.
final _tokens = RegExp(
  _aliases.values
      .expand((group) => group)
      .map((word) {
        final pattern = RegExp.escape(word).replaceAll(' ', r'\s+');
        return word.contains(RegExp('[a-z]'))
            ? '(?<![\\p{L}])$pattern(?![\\p{L}])'
            : pattern;
      })
      .join('|'),
  caseSensitive: false,
  unicode: true,
);

final _foreign = RegExp(
  r'(?<![a-z])(?:eur|gbp|jpy|inr|cad|aud|hkd|sgd|nzd|twd|aed|sar|chf|krw|rub|bdt|lkr|npr|mxn|euros?|yen|pounds?|japanese|indian|canadian|australian|singapore|hong kong|new zealand|taiwanese|sri lankan|nepalese|mexican)(?![a-z])|[€£₹₩]|(?:CA?|AU?|HK|SG|NZ)\$',
  caseSensitive: false,
);

class CurrencyEvidence {
  CurrencyEvidence(String text) : unsupported = _foreign.hasMatch(text) {
    remainder = text.replaceAllMapped(_tokens, (m) {
      codes.add(currencyToken(m[0]!)!);
      return ' ';
    }).trim();
  }

  final bool unsupported;
  final codes = <String>{};
  late final String remainder;
  String? get single => !unsupported && codes.length == 1 ? codes.single : null;
}

Iterable<String> mentionedCurrencies(String text) {
  final evidence = CurrencyEvidence(text);
  return evidence.unsupported ? const [] : evidence.codes;
}
