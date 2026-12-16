import '../../../core/money/money.dart';
import '../chat/chat_repository.dart';
import 'currency_evidence.dart';

const _supported =
    'Hazir supports CNY, PKR and USD accounts. Which currency should I use?';
const _conflict =
    'The currencies conflict. Which currency should the account use?';

const _unclear =
    'Please give the account name, currency and opening amount in one instruction.';
final _number = RegExp(r'^[+−-]?\d[\d,]*(?:\.\d+)?$');
final _stop = RegExp(
  r"\b(?:cancel|stop|never|forget|ignore|instead|not|no|mat|nahi|if|whether|example|translate|suppose|imagine|don['’]t)\b",
  caseSensitive: false,
);

String _clean(String input) {
  var text = input.trim().replaceAll(RegExp(r'\s+'), ' ');
  const wrappers = {
    '“': '”',
    '‘': '’',
    '"': '"',
    "'": "'",
    "**": "**",
    "__": "__",
    "*": "*",
    "`": "`",
  };
  for (var i = 0; i < 5; i++) {
    final before = text;
    text = text.replaceFirst(RegExp(r'^(?:[-•*]|[0-9]+[.)])\s+'), '').trim();
    for (final e in wrappers.entries) {
      if (text.length > e.key.length + e.value.length &&
          text.startsWith(e.key) &&
          text.endsWith(e.value)) {
        text = text
            .substring(e.key.length, text.length - e.value.length)
            .trim();
        break;
      }
    }
    if (before == text) break;
  }
  return text
      .replaceAllMapped(RegExp(r'(\*\*|__)(.+?)\1'), (m) => m[2]!)
      .replaceFirst(RegExp(r'[.!。]$'), '')
      .trim();
}

// Bounded grammar: remove the name before looking for currencies or numbers.
// The opening amount must consume the entire remaining monetary expression.
class AccountCreationRequest {
  const AccountCreationRequest({
    this.name,
    this.currency,
    this.amount,
    this.issue,
    this.currencyQuestion,
    this.amountCurrency,
    this.explicitZero = false,
  });
  final String? name, currency, amount, issue;
  // Only the denomination directly attached to the amount can carry
  // that amount through a conflicting account currency selection.
  final String? currencyQuestion, amountCurrency;
  final bool explicitZero;

  String? get question {
    if (issue != null) return issue;
    if (currencyQuestion != null) return currencyQuestion;
    if (name == null) return 'What name should I use for the account?';
    if (currency == null) {
      return 'Which currency should $name use, CNY, PKR or USD?';
    }
    if (amount == null) return 'What opening amount should I use in $currency?';
    return null;
  }

  // Unmarked names in shorthand requests and short answers must supply
  // account context. Quoted or explicitly labelled names need no such hint.
  static final _accountNoun = RegExp(
    r'\b(?:savings?|cash|bank|card|wallet|checking|deposit|fund)\b',
    caseSensitive: false,
  );

  static final _start = RegExp(
    r'^(?:(?:can|could|would) you )?(?:please )?(create|open|add|make) (.+)$',
    caseSensitive: false,
  );
  static final _roman = RegExp(
    r'^(.*?) (naam ka|ka) account (?:banao|bana do)(?: jis mein (.+) opening balance ho)?$',
    caseSensitive: false,
  );
  static final _account = RegExp(
    r'^(?:an? |new |a new )?account(?: (?:called|named))?(?: |$)',
    caseSensitive: false,
  );
  static final _currencyAccount = RegExp(
    r'^(?:an? )?(.+?) account(?: (?:called|named))?(?: |$)',
    caseSensitive: false,
  );
  static final _separator = RegExp(
    r' (?:with|in|opening balance|starting balance)\b',
    caseSensitive: false,
  );
  static final _name = RegExp(
    r'''^[\p{L}\d][\p{L}\d .&'’()_-]*$''',
    unicode: true,
  );

  static AccountCreationRequest? parse(String input) {
    final text = _clean(input);
    final roman = _roman.firstMatch(text);
    final start = _start.firstMatch(text);
    if (start == null && roman == null) return null;
    String? name;
    var evidence = '';
    if (roman != null) {
      if (roman[2]!.toLowerCase() == 'ka') {
        evidence = roman[1]!;
      } else {
        name = roman[1]!;
        evidence = roman[3] ?? '';
      }
    } else {
      var body = start![2]!;
      final lower = body.toLowerCase();
      final hasAccount = RegExp(r'\baccount\b').hasMatch(lower);
      if (!hasAccount &&
          (start[1]!.toLowerCase() != 'create' ||
              RegExp(
                r'\b(?:category|transfer|budget|expense|income|schedule|reminder|goal)\b',
              ).hasMatch(lower) ||
              (!_separator.hasMatch(body) && !lower.contains('savings')))) {
        return null;
      }
      if (hasAccount &&
          !RegExp(
            r'^(?:(?:an?|new|a new) )?(?:\S+ )?account\b',
            caseSensitive: false,
          ).hasMatch(body) &&
          start[1]!.toLowerCase() == 'add') {
        return null;
      }
      final prefix = _account.firstMatch(body);
      final currencyPrefix = _currencyAccount.firstMatch(body);
      if (prefix != null) {
        body = body.substring(prefix.end);
      } else if (currencyPrefix != null &&
          currencyToken(currencyPrefix[1]!) != null) {
        evidence = currencyPrefix[1]!;
        body = body.substring(currencyPrefix.end);
      }
      final quoted = RegExp(r'''^(?:"([^"]+)"|“([^”]+)”|'([^']+)'|‘([^’]+)’)''')
          .firstMatch(body);
      if (quoted != null) {
        name = quoted[0]!.substring(1, quoted.end - 1);
        body = body.substring(quoted.end).trim();
      } else {
        final split = _separator.firstMatch(' $body');
        final end = split?.start ?? body.length;
        name = body.substring(0, end).trim();
        // "Create ..." without "account" is shorthand only when the
        // object itself looks like an account name.
        if (!hasAccount &&
            (RegExp(r'^(?:an?|the)\b', caseSensitive: false).hasMatch(name) ||
                !_accountNoun.hasMatch(name.split(' ').last))) {
          return null;
        }
        if (name.isEmpty) name = null;
        body = body.substring(end).trim();
      }
      evidence = '$evidence $body'.trim();
    }
    if (name != null &&
        (!_name.hasMatch(name) ||
            _stop.hasMatch(name) ||
            RegExp(
              r'\b(?:and|or|account)\b',
              caseSensitive: false,
            ).hasMatch(name))) {
      return const AccountCreationRequest(issue: _unclear);
    }
    final zero = RegExp(
      r'\bno opening balance\b',
      caseSensitive: false,
    ).hasMatch(evidence);
    final balance = RegExp(
      r'\b(?:opening|starting) balance\b',
      caseSensitive: false,
    ).hasMatch(evidence);
    final parsed = CurrencyEvidence(evidence);
    if (parsed.unsupported || parsed.codes.length > 1) {
      // Resolve "in USD with ¥1500" and "1500 RMB or USD" only when
      // the balance expression itself has one unambiguous denomination.
      final parts = evidence.split(RegExp(r'\bwith\b', caseSensitive: false));
      final alternatives = parts.last.split(
        RegExp(r'\bor\b', caseSensitive: false),
      );
      final balanceText = CurrencyEvidence(alternatives.first);
      final raw = _stripLabels(balanceText.remainder);
      final bound =
          !parsed.unsupported &&
          parts.length <= 2 &&
          (parts.length == 1 || !RegExp(r'\d').hasMatch(parts.first)) &&
          alternatives.skip(1).every((s) => currencyToken(s) != null) &&
          balanceText.single != null &&
          _validAmount(raw);
      return AccountCreationRequest(
        name: name,
        currencyQuestion: parsed.unsupported ? _supported : _conflict,
        amount: bound
            ? raw
            : zero && !RegExp(r'\d').hasMatch(evidence)
            ? '0'
            : null,
        amountCurrency: bound ? balanceText.single : null,
        explicitZero: zero,
      );
    }
    final raw = _stripLabels(parsed.remainder);
    if (raw.isNotEmpty && (zero || !_validAmount(raw))) {
      return const AccountCreationRequest(
        issue: 'Please clarify the opening amount and currency.',
      );
    }
    return AccountCreationRequest(
      name: name,
      currency: parsed.single,
      amount: raw.isNotEmpty ? raw : (balance && !zero ? null : '0'),
      explicitZero:
          zero || raw.isNotEmpty && Money.parse(raw, 'CNY').minor == 0,
    );
  }

  static String _stripLabels(String raw) => raw
      .replaceAll(
        RegExp(
          r'\b(?:in|with|an?|(?:no )?(?:opening|starting) balance(?: of)?)\b',
          caseSensitive: false,
        ),
        ' ',
      )
      .trim();

  static bool _validAmount(String text) {
    if (!_number.hasMatch(text)) return false;
    try {
      // All supported currencies have two minor digits.
      Money.parse(text, 'CNY');
      return true;
    } on FormatException {
      return false;
    }
  }

  AccountCreationRequest? _answer(String text) {
    if (issue != null || question == null || _stop.hasMatch(text)) return null;
    // An isolated "- 1500" might be a negative amount. Never strip
    // that sign as if it were a copied instruction's list marker.
    if (RegExp(r'^\s*[-−]\s+').hasMatch(text)) {
      return const AccountCreationRequest(
        issue: 'What is the opening amount? Please include the sign without a space.',
      );
    }
    final answer = _clean(text);
    final evidence = CurrencyEvidence(answer);
    if (evidence.unsupported || evidence.codes.length > 1) return null;
    if (currencyQuestion != null) {
      final code = evidence.single;
      final value = evidence.remainder;
      if (code == null || (value.isNotEmpty && !_validAmount(value))) {
        return null;
      }
      final retained = explicitZero || code == amountCurrency ? amount : null;
      if (value.isNotEmpty &&
          retained != null &&
          Money.parse(retained, code) != Money.parse(value, code)) {
        return null;
      }
      return AccountCreationRequest(
        name: name,
        currency: code,
        amount: value.isEmpty ? retained : value,
        explicitZero: explicitZero,
      );
    }
    if (name == null) {
      final labelled = RegExp(
        r'^(?:call it|name it|named) (.+)$',
        caseSensitive: false,
      ).firstMatch(answer);
      final quoted = RegExp(r'^(?:"[^"]+"|“[^”]+”)$').hasMatch(text.trim());
      final candidate = labelled?[1] ?? answer;
      if (!_name.hasMatch(candidate) ||
          RegExp(r'\b(?:and|or)\b', caseSensitive: false).hasMatch(candidate)) {
        return null;
      }
      if (labelled == null &&
          !quoted &&
          (!_accountNoun.hasMatch(answer) ||
              evidence.codes.isNotEmpty ||
              RegExp(
                r'\b(?:show|tell|how|what|check|record|add|delete|create|change|yes|okay|thanks|balance)\b',
                caseSensitive: false,
              ).hasMatch(answer))) {
        return null;
      }
      return AccountCreationRequest(
        name: candidate,
        currency: currency,
        amount: amount,
        explicitZero: explicitZero,
      );
    }
    final code = evidence.single;
    if (currency == null && code == null ||
        currency != null && code != null && currency != code) {
      return null;
    }
    final value = evidence.remainder;
    if (value.isNotEmpty &&
        (!_validAmount(value) ||
            explicitZero ||
            (amount != null &&
                amount != '0' &&
                Money.parse(amount!, 'CNY') != Money.parse(value, 'CNY')))) {
      return null;
    }
    if (value.isEmpty && code == null) return null;
    return AccountCreationRequest(
      name: name,
      currency: currency ?? code,
      amount: value.isEmpty ? amount : value,
      explicitZero: explicitZero,
    );
  }

  // Reconstruct only adjacent question/answer pairs, including after restart.
  // A new instruction supersedes the draft. No provider-authored fields
  // supply missing financial facts.
  static Future<AccountCreationRequest?> resolve(
    ChatMessage user,
    ChatRepository chat,
  ) async {
    final direct = parse(user.text);
    if (direct != null) return direct;
    final history = await chat.historyBefore(user.id, 6);
    AccountCreationRequest? follow(ChatMessage current, int end) {
      final request = parse(current.text);
      if (request != null || end < 2) return request;
      final question = history[end - 1], previous = history[end - 2];
      if (question.role != 'assistant' ||
          previous.role != 'user' ||
          question.turnId != previous.id ||
          question.id + 1 != current.id ||
          previous.id + 1 != question.id) {
        return null;
      }
      final earlier = follow(previous, end - 2);
      if (earlier == null || earlier.question != question.text) return null;
      return earlier._answer(current.text);
    }

    return follow(user, history.length);
  }
}
