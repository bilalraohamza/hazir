import '../../../core/money/money.dart';
import '../chat/chat_repository.dart';
import 'ambiguous_accounts.dart' show mentionsTerm;
import 'context_builder.dart';
import 'currency_evidence.dart';

const _numbers = {
  'do': 2,
  'two': 2,
  'three': 3,
  'four': 4,
  'five': 5,
  'six': 6,
  'seven': 7,
  'eight': 8,
  'nine': 9,
  'ten': 10,
};
final _count = RegExp(
  r'\b(do(?!\s+(?:not|baar))|two|three|four|five|six|seven|eight|nine|ten|[2-9]|[1-9]\d+)\s+(?:identical |separate |alag )?[a-z]+',
);
final _number = RegExp(r'\d+(?:,\d{3})*(?:\.\d+)?');
// Exclude nonfinancial numbers from the interpretation copy only, before
// binding quantities, monetary amounts and restated totals.
final _reference = RegExp(
  r'\b(?:order|invoice|receipt|reference)\s*(?:number|no\.?|id)?\s*[:#-]?\s*\d+(?:[-/]\d+)*\b'
  r'|#\s*\d+\b|\b\d{1,2}:\d{2}(?::\d{2})?(?:\s*(?:am|pm))?\b',
);

final _uncertain = RegExp(
  r'\b(maybe|perhaps|not sure|either|once or twice|one or two|shayad)\b|可能',
);
final _negative = RegExp(
  r"\b(don['’]t|do not|not|never|avoid|mat|nahi)\b|不要|别",
);
final _twice = RegExp(r'\b(twice|(?:do|2) baar|2 times)\b|[两二2]次');
final _perItem = RegExp(
  r'\b(each|apiece|ek ek|har ek|identical|separate|separately|alag)\b',
);
final _unitTypo = RegExp(r'\b(?:eavh|eahc)\b');
final _restatement = RegExp(
  r'^\s*(?:total\b|in total\b|altogether\b|overall\b|that is\b|合计|总计|共)',
);
final _separator = RegExp(r'\s+(?:and|aur|but|lekin)\s+|[;\n，、]|,\s+');

DateTime? purchaseDay(Map<String, Object?> entry) {
  final at = DateTime.tryParse(entry['at'].toString())?.toLocal();
  return at == null ? null : DateTime(at.year, at.month, at.day);
}

// A price may be repeated, but a named account or day reserves its share
// of the count. Replaying a WeChat call cannot consume an Alipay purchase.
class PurchaseClaim {
  const PurchaseClaim(
    this.price,
    this.description,
    this.currency,
    this.quantity,
    this.account,
    this.category,
    this.day, {
    this.hint,
  });
  final String price, description;
  final String? currency;
  final int quantity;
  final int? account, category, hint;
  int? get targetCategory => category ?? hint;
  final DateTime? day;

  bool hasPrice(Money amount) => matchesNumber(price, amount);
  bool matchesNumber(String price, Money amount) {
    try {
      return Money.parse(price, amount.currency) == amount;
    } on FormatException {
      return false;
    }
  }

  bool accepts(Map<String, Object?> entry) =>
      (currency == null ||
          (entry['amount'] as Map?)?['currency'] == currency) &&
      (account == null || entry['account_id'] == account) &&
      (category == null || entry['category_id'] == category) &&
      (day == null || purchaseDay(entry) == day);
}

final _date = RegExp(r'\b(?:yesterday|today|\d{4}-\d{2}-\d{2})\b');
final _total = RegExp(r'\b(?:total|altogether|in total)\b');

// A how-to question governs its coordinated verbs too. Do this before
// splitting the request, including before account creation and gap recovery.
bool asksForInstructions(String text) => RegExp(
  r'\b(?:how\s+(?:to|(?:do|can|could|would|should|might)\s+(?:i|we|you))|(?:what|which)\s+(?:are\s+the\s+)?steps|(?:an?\s+)?example\s+of|instructions?\s+(?:for|on|to))\b',
  caseSensitive: false,
).hasMatch(text);

// Keep numbers/account names from a leading inquiry out of the write.
String purchaseInstruction(String text) {
  if (asksForInstructions(text)) return text;
  if (!RegExp(r'^(?:how|show|what|list|tell|check)\b').hasMatch(text) ||
      RegExp(
        r"\b(?:if|whether|suppose|imagine|never|do not|don['’]t|without|would)\b",
      ).hasMatch(text)) {
    return text;
  }
  final boundary = RegExp(
    r'\b(?:and|then)\s+(?:please\s+)?(?=(?:record|log|add|save)\b)',
  ).firstMatch(text);
  return boundary == null ? text : text.substring(boundary.end);
}

// Parse the user's clauses once per turn, independently of tool order.
// A comma before a unit price is punctuation, not a second purchase.
class PurchaseRequest {
  final claims = <PurchaseClaim>[];
  final _income = <PurchaseClaim>[];
  bool hasOtherAmounts = false;
  bool conflictingCurrency = false;
  bool ambiguousAccount = false;
  bool hasNumberedAccount = false;
  bool ambiguous = false;
  bool explicitTotal = false;
  bool uncertainPrice = false;
  final _prohibited = <({String text, int? account})>[];
  bool get hasProhibition => _prohibited.isNotEmpty;
  bool hasReferences = false;
  bool unresolvedDate = false;
  bool informational = false;
  bool explicitLogging = false;
  String? monthlyReport;
  final positions = <PurchaseClaim>[];

  PurchaseRequest(ChatMessage user, AgentContext context) {
    final anchor = user.createdAt.toLocal();
    // Classify the clause before counting possible purchases. Neither a
    // transfer's two accounts nor a balance belongs to an expense.
    final parts = <({String text, Set<int> accounts})>[];
    // Match complete labels first: "Bank Card 1234" supersedes "Bank card".
    // Keep identities alongside each clause, outside the number parser.
    final labels = {
      for (final account in context.accounts)
        account.name.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' '):
            account.id,
    };
    final names = labels.keys.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    final pattern = names
        .map((n) => n.split(' ').map(RegExp.escape).join(r'\s+'))
        .join('|');
    final namedAccount = RegExp(
      '(?<![\\p{L}\\d])(?:$pattern)(?![\\p{L}\\d])',
      unicode: true,
    );
    final numbered = <String, int>{};
    for (final name in names) {
      final base = name.replaceFirst(RegExp(r'\s+\d+$'), '');
      if (base != name) numbered[base] = (numbered[base] ?? 0) + 1;
    }
    final original = purchaseInstruction(user.text.trim().toLowerCase());
    hasReferences = _reference.hasMatch(original);
    final text = original
        .replaceAll(_reference, ' ')
        .replaceAllMapped(
          RegExp(
            r'\b([2-9])(?=(?:coffees?|lunches|items|purchases|expenses)\b)',
          ),
          (m) => '${m[1]} ',
        );
    unresolvedDate = RegExp(
      r'\b(?:last|ago|tomorrow|kal|earlier|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b',
    ).hasMatch(text);
    final negative = _negative.hasMatch(text);
    // A duplicate guard modifies an affirmative purchase. Other negated
    // clauses supply no amount, account or category for an authorization.
    final duplicateGuard = RegExp(
      r"\b(?:do baar|2 baar|twice)\s+mat\s+(?:likhna|likho|karna)\b"
      r"|\b(?:don['’]t|do not|never)\s+(?:save|record|add|log|count)\s+(?:it\s+)?twice\b",
    );
    // A polite modal addressed to Hazir still needs a direct write verb.
    // "Can I afford..." and "Could you tell me..." remain inquiries.
    final command =
        RegExp(
          r'^\s*(?:(?:can|could|would)\s+you\s+)?(?:please\s+)?(?:record|log|add|save)\b',
        ).hasMatch(text) &&
        !RegExp(r'\b(?:if|whether|suppose|imagine)\b').hasMatch(text);
    explicitLogging =
        command ||
        RegExp(r'^\s*(?:please\s+)?(?:i bought|i paid|i spent|maine)\b')
            .hasMatch(text);
    final inquiry = RegExp(
      r'^\s*(?:please\s+)?(?:show|tell|review|find|list|check|if|did|can|could|would|what|how|when|which|is|are|suppose|imagine)\b',
    );
    final clauses = text.split(_separator);
    if (explicitLogging) {
      final start = clauses.indexWhere(inquiry.hasMatch, 1);
      if (start != -1) {
        // A following prohibition still constrains the purchase.
        final boundary = clauses.indexWhere(_negative.hasMatch, start + 1);
        final end = boundary < 0 ? clauses.length : boundary;
        final report = clauses.sublist(start, end).join(' and ');
        clauses.removeRange(start, end);
        if (report.contains('this month') &&
            RegExp(r'\b(?:spent|spending|expenses)\b').hasMatch(report)) {
          monthlyReport = report;
        }
      }
    }
    // Keep an appended question out of the purchase clause, including its
    // numbers, category names and question mark.
    final purchaseText = clauses.join(' ');
    informational =
        !command &&
        (purchaseText.contains('?') ||
            purchaseText.contains('？') ||
            inquiry.hasMatch(text));
    explicitTotal =
        _total.hasMatch(text) ||
        RegExp(
          r'\bspent\s+\D{0,4}\d[\d.,]*\s+(?:on|for)\s+(?:two|three|four|[2-9])\b',
        ).hasMatch(text);
    var prohibited = false;
    for (final raw in clauses) {
      final named = <int>{};
      final cleaned = raw.replaceAll(duplicateGuard, ' ').trim();
      final part =
          (names.isEmpty
                  ? cleaned
                  : cleaned.replaceAllMapped(namedAccount, (match) {
                      final label = match[0]!.replaceAll(RegExp(r'\s+'), ' ');
                      named.add(labels[label]!);
                      if (_number.hasMatch(label)) hasNumberedAccount = true;
                      return ' ';
                    }))
              .trim();
      if (part.isEmpty && named.isEmpty) continue;
      if (_negative.hasMatch(part)) {
        _prohibited.add((
          text: part,
          account: named.length == 1 ? named.single : null,
        ));
        prohibited = true;
        continue;
      }
      if (prohibited && !RegExp(r'^(?:record|add|log|save)\b').hasMatch(part)) {
        continue;
      }
      prohibited = false;
      final info =
          mentionsTerm(part, 'balance') || mentionsTerm(part, 'transfer');
      if ((info || mentionsTerm(part, 'income')) && _number.hasMatch(part)) {
        hasOtherAmounts = true;
      }
      if (!info) {
        if (numbered.entries.any(
          (e) => e.value > 1 && mentionsTerm(part, e.key),
        )) {
          ambiguousAccount = true;
        }
        parts.add((text: part, accounts: named));
      }
    }
    final expenses = parts.where((p) => !mentionsTerm(p.text, 'income'));
    final expenseText = expenses.map((p) => p.text).join(' ');
    final accounts = expenses.expand((p) => p.accounts).toSet();
    final categories = context.categories
        .where(
          (c) =>
              c.kind == 'expense' &&
              mentionsTerm(expenseText, c.name.toLowerCase()),
        )
        .toList();
    String? restatedTotal;
    for (var i = 0; i < parts.length; i++) {
      var clause = parts[i].text;
      final named = {...parts[i].accounts};
      if (_restatement.hasMatch(clause) ||
          (i > 0 &&
              RegExp(r'^[¥￥$]?\s*\d[\d.,]*\s*(?:rmb|cny|pkr|usd)?\s*total\b')
                  .hasMatch(clause))) {
        restatedTotal = _number.firstMatch(clause)?[0];
        continue;
      }
      final isIncome = mentionsTerm(clause, 'income');
      final count = _count.allMatches(clause).where((m) {
        // A price followed by "RMB" or "yesterday" is not a count.
        if (_numbers.containsKey(m[1])) return true;
        if (m.start > 0 && RegExp(r'[¥￥$.,-]').hasMatch(clause[m.start - 1])) {
          return false;
        }
        return !RegExp(
          r'^\d+\s+(?:rmb|cny|usd|pkr|yuan|today|yesterday|from|on|for|each|at|in|with|and|to)\b',
        ).hasMatch(m[0]!);
      }).firstOrNull;
      // A quantity and a unit price can straddle punctuation. A spelling
      // slip alone is never evidence that a price applies to each item.
      final adjacent = i + 1 < parts.length ? parts[i + 1].text : '';
      final separate = _perItem.hasMatch(clause);
      final unitSlip = separate && _unitTypo.hasMatch(adjacent);
      final adjacentPrice = RegExp(r'^\s*(?:[¥￥$]\s*)?\d').hasMatch(adjacent);
      if (count != null &&
          i + 1 < parts.length &&
          !mentionsTerm(adjacent, 'income') &&
          (_perItem.hasMatch(adjacent) ||
              unitSlip ||
              (adjacentPrice && !_restatement.hasMatch(adjacent))) &&
          !_number.hasMatch(clause.substring(count.end))) {
        clause = '$clause $adjacent';
        named.addAll(parts[++i].accounts);
      }
      final twice = _twice.hasMatch(clause);
      if (_uncertain.hasMatch(clause) &&
          (twice || count != null || clause.contains(' or '))) {
        ambiguous = true;
        return;
      }
      final dates = _date.allMatches(clause).toList();
      // Keep offsets stable for dates before a quantity. Classify the
      // quantity and repeat count separately from monetary candidates.
      final excluded = [...dates, ..._twice.allMatches(clause)];
      final numeric = _number
          .allMatches(clause)
          .where(
            (n) => !excluded.any((d) => n.start >= d.start && n.start < d.end),
          )
          .toList();
      // An explicit quantity cannot double as its own unit price.
      if (numeric.length == 1 &&
          numeric.single.start == count?.start &&
          (separate || hasReferences)) {
        ambiguous = true;
        return;
      }
      final prices = numeric
          .where((n) => n.start != count?.start || numeric.length == 1)
          .toList();
      if (prices.isEmpty) continue;
      if (prices.length > 1) {
        ambiguous = true;
        return;
      }
      final day = switch (dates.firstOrNull?[0]) {
        'today' => DateTime(anchor.year, anchor.month, anchor.day),
        'yesterday' => DateTime(anchor.year, anchor.month, anchor.day - 1),
        final String iso => DateTime.tryParse(iso),
        _ => null,
      };
      final price = prices.single;
      final rawCount = count?[1];
      final units = _numbers[rawCount] ?? int.tryParse(rawCount ?? '') ?? 1;
      final quantified =
          count != null && count.start < price.start && units > 1;
      final combined =
          _total.hasMatch(clause) ||
          (explicitTotal &&
              !_perItem.hasMatch(clause) &&
              parts.any((p) => _restatement.hasMatch(p.text)));
      if (quantified && !combined && !_perItem.hasMatch(clause) && !twice) {
        uncertainPrice = true;
        return;
      }
      if (quantified && units > 10 && !combined) {
        ambiguous = true;
        return;
      }
      final evidence = CurrencyEvidence(clause);
      if (evidence.unsupported || evidence.codes.length > 1) {
        conflictingCurrency = true;
        ambiguous = true;
        return;
      }
      final currencies = evidence.codes;
      // A bare leading quantity ("2 coffees") is not evidence of a price.
      if (prices.length == 1 &&
          price.start == 0 &&
          currencies.isEmpty &&
          count?.start == 0 &&
          !(named.length == 1 &&
              categories.length == 1 &&
              !RegExp(r'^\d+\s+\w+s\b').hasMatch(clause)) &&
          !_perItem.hasMatch(clause) &&
          !twice) {
        continue;
      }
      final currency = currencies.firstOrNull;
      var quantity = 1;
      if (!combined) {
        if (twice) {
          quantity = 2;
        } else if (quantified && _perItem.hasMatch(clause)) {
          quantity = units;
        }
      }
      if (named.length > 1) {
        ambiguousAccount = true;
        return;
      }
      if (isIncome) {
        if (prices.length == 1 &&
            named.length <= 1 &&
            dates.length <= 1 &&
            quantity == 1) {
          _income.add(
            PurchaseClaim(
              price[0]!,
              clause,
              currency,
              1,
              named.firstOrNull,
              null,
              day,
            ),
          );
        }
        continue;
      }
      final kinds = categories
          .where((c) => mentionsTerm(clause, c.name.toLowerCase()))
          .toList();
      if (dates.length > 1 || kinds.length > 1) {
        ambiguous = true;
        return;
      }
      // Resolve only grounded descriptions. Unknown equal-price descriptions
      // continue through conservative clarification.
      final hint = _categoryHint(clause);
      final inferred = context.categories
          .where((c) => c.kind == 'expense' && c.name == hint)
          .firstOrNull;
      // A shared unit price can be followed by a list of accounts.
      final splitAccounts =
          quantity > 1 &&
          named.isEmpty &&
          accounts.length == quantity &&
          i + 1 < parts.length &&
          parts.skip(i + 1).every((p) => !_number.hasMatch(p.text));
      final Iterable<int?> targets = splitAccounts
          ? accounts
          : [named.firstOrNull];
      for (final target in targets) {
        claims.add(
          PurchaseClaim(
            price[0]!,
            clause.replaceAll(_number, '').trim(),
            currency,
            splitAccounts ? 1 : quantity,
            target,
            kinds.firstOrNull?.id,
            day,
            hint: inferred?.id,
          ),
        );
      }
    }
    // Expand only explicit repetitions or separately grounded purchases.
    // A detached monetary figure must never become an extra authorization.
    if (negative || hasOtherAmounts || claims.isEmpty) return;
    final repeated = claims.any((c) => c.quantity > 1);
    if (restatedTotal != null && repeated) {
      final codes = claims.map((c) => c.currency).nonNulls.toSet();
      final code = codes.firstOrNull ?? context.mainCurrency;
      try {
        final sum = claims.fold<int>(
          0,
          (sum, c) => sum + Money.parse(c.price, code).minor * c.quantity,
        );
        if (codes.length > 1 || sum != Money.parse(restatedTotal, code).minor) {
          ambiguous = true;
          return;
        }
      } on FormatException {
        ambiguous = true;
        return;
      }
    }
    final distinct =
        claims.length > 1 && claims.every((c) => c.targetCategory != null);
    final individual =
        claims.length == 2 &&
        RegExp(r'\bone\b').hasMatch(claims.first.description) &&
        RegExp(r'\banother\b').hasMatch(claims.last.description) &&
        claims.first.price != claims.last.price;
    final restricted = repeated || distinct || individual;
    if (restricted) {
      for (final claim in claims) {
        // Extra unexplained figures cannot extend an explicit item count.
        if (repeated &&
            claim.quantity == 1 &&
            claim.targetCategory == null &&
            claim.account == null &&
            claim.day == null &&
            !RegExp(r'\b(?:snack|groceries|lunch|dinner|breakfast)\b')
                .hasMatch(claim.description)) {
          continue;
        }
        for (var i = 0; i < claim.quantity; i++) {
          positions.add(claim);
        }
      }
    }
  }

  String? _categoryHint(String clause) {
    if (RegExp(r'\bcoffees?\b').hasMatch(clause) ||
        (hasProhibition && RegExp(r'\b(?:lunch|dinner)\b').hasMatch(clause))) {
      return 'Food';
    }
    return RegExp(r'\btaxi\b').hasMatch(clause) ? 'Transport' : null;
  }

  // A note can disambiguate a permitted purchase, never add a position.
  // A missing or generic note cannot distinguish two same-category meals.
  bool? permits(PurchaseClaim claim, Money amount, Map<String, Object?> entry) {
    if (!claim.accepts(entry) ||
        (claim.targetCategory != null &&
            claim.targetCategory != entry['category_id'])) {
      return false;
    }
    final note = (entry['note'] as String? ?? '').toLowerCase();
    for (final blocked in _prohibited) {
      if (blocked.account != null && blocked.account != entry['account_id']) {
        continue;
      }
      final other = blocked.text;
      final numbers = _number.allMatches(other);
      if (numbers.isNotEmpty &&
          !numbers.any((n) => claim.matchesNumber(n[0]!, amount))) {
        continue;
      }
      final hint = _categoryHint(other);
      if (hint != null && entry['category_name'] != hint) continue;
      final words = RegExp(r'\b[a-z]+\b');
      Set<String> terms(String part) => words
          .allMatches(part)
          .map((m) => m[0]!)
          .where(
            (word) => !const {
              'do',
              'not',
              'record',
              'add',
              'log',
              'save',
              'please',
              'from',
              'my',
              'a',
              'the',
              'expense',
            }.contains(word),
          )
          .toSet();
      final yes = terms(claim.description);
      final no = terms(other);
      if (no.difference(yes).any((term) => mentionsTerm(note, term))) {
        return false;
      }
      if (!yes.difference(no).any((term) => mentionsTerm(note, term))) {
        return null;
      }
    }
    return true;
  }

  List<PurchaseClaim> forAmount(Money amount) =>
      claims.where((claim) => claim.hasPrice(amount)).toList();

  bool matchesNumberedIncome(Money amount, Map<String, Object?> preview) =>
      (_income.isEmpty ? claims : _income).any(
        (claim) => claim.hasPrice(amount) && claim.accepts(preview),
      );

  bool conflictsWithIncome(Money value) {
    final candidates = _income.isEmpty ? claims : _income;
    final priced = candidates.where((c) => c.hasPrice(value));
    return priced.isNotEmpty &&
        priced.every((c) => c.currency != null && c.currency != value.currency);
  }

  bool hasSingleIncome(Money amount, Map<String, Object?> preview) =>
      !ambiguous &&
      _income.length == 1 &&
      _income.single.hasPrice(amount) &&
      _income.single.accepts(preview);
}
