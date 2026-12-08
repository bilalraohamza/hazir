import 'package:decimal/decimal.dart';

import '../../core/money/convert.dart';
import '../../core/money/money.dart';
import '../../data/db/app_database.dart';
import '../fx/fx_service.dart';
import '../ledger/ledger_service.dart';
import 'upcoming_service.dart';

class AffordabilitySummary {
  const AffordabilitySummary({
    required this.day,
    required this.through,
    required this.knownBalance,
    required this.knownDue,
    required this.excludedAccounts,
    required this.excludedBills,
    required this.convertedPurchase,
    required this.purchaseRateMissing,
  });

  final DateTime day;
  final DateTime through;
  final Money knownBalance;
  final Money knownDue;
  final List<Account> excludedAccounts;
  final List<UpcomingOccurrence> excludedBills;
  final Money? convertedPurchase;
  final bool purchaseRateMissing;

  Money? get available => excludedAccounts.isEmpty && excludedBills.isEmpty
      ? knownBalance - knownDue
      : null;

  Money? get availableAfter {
    final funds = available;
    final purchase = convertedPurchase;
    return funds == null || purchase == null ? null : funds - purchase;
  }

  bool get partial =>
      excludedAccounts.isNotEmpty ||
      excludedBills.isNotEmpty ||
      purchaseRateMissing;
}

class AffordabilityService {
  AffordabilityService(
    this._db,
    this._ledger,
    this._fx,
    this._upcoming, {
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final AppDatabase _db;
  final LedgerService _ledger;
  final FxService _fx;
  final UpcomingService _upcoming;
  final DateTime Function() _clock;

  Stream<AffordabilitySummary> watch() => _db
      .customSelect(
        // Drift shares streams by SQL and arguments, so keep this key distinct.
        'SELECT 1 AS affordability_update',
        readsFrom: {
          _db.accounts,
          _db.transactions,
          _db.settings,
          _db.fxSnapshots,
          _db.upcomingSchedules,
          _db.upcomingOccurrences,
        },
      )
      .watch()
      .asyncMap((_) => calculate());

  Future<AffordabilitySummary> calculate({
    Money? purchase,
  }) => _db.transaction(() async {
    final now = _clock().toLocal();
    final day = DateTime(now.year, now.month, now.day);
    final through = DateTime(now.year, now.month + 1, 0);
    final end = through.toIso8601String().split('T').first;
    // Generate obligations even when the Upcoming tab and reminders are off.
    await _upcoming.materializeThrough(through);
    final accounts = (await _ledger.balances())
        .where(_availableAccount)
        .toList();
    final worth = await _ledger.worth(
      accountIds: [for (final row in accounts) row.account.id],
      fxAt: day,
    );
    final balance = worth.convertedTotal!;
    final main = balance.currency;
    final snapshotDay = worth.snapshotDay;
    final rates = <String, Future<Decimal?>>{};

    Future<Money?> inMain(Money amount) async {
      if (amount.currency == main) return amount;
      if (snapshotDay == null) return null;
      final rate = await rates.putIfAbsent(
        amount.currency,
        () => _fx.rateForDay(amount.currency, main, snapshotDay),
      );
      return rate == null ? null : convert(amount, rate, main);
    }

    var due = Money(0, main);
    final excludedBills = <UpcomingOccurrence>[];
    for (final bill in await _upcoming.pendingOccurrences()) {
      if (bill.kind != 'expense' || bill.dueDay.compareTo(end) > 0) continue;
      final converted = await inMain(Money(bill.amountMinor, bill.currency));
      if (converted == null) {
        excludedBills.add(bill);
      } else {
        due += converted;
      }
    }
    final convertedPurchase = purchase == null ? null : await inMain(purchase);
    return AffordabilitySummary(
      day: day,
      through: through,
      knownBalance: balance,
      knownDue: due,
      excludedAccounts: [
        for (final row in accounts)
          if (row.balance.minor != 0 &&
              worth.missingCurrencies.contains(row.balance.currency))
            row.account,
      ],
      excludedBills: excludedBills,
      convertedPurchase: convertedPurchase,
      purchaseRateMissing: purchase != null && convertedPurchase == null,
    );
  });

  static bool _availableAccount(AccountBalance row) => !row.account.archived;
}
