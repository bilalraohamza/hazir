import 'package:drift/drift.dart';

class Accounts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get currency => text()();
  IntColumn get openingMinor => integer().withDefault(const Constant(0))();
  BoolColumn get isCredit => boolean().withDefault(const Constant(false))();
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
  IntColumn get sortOrder => integer()();
}

@DataClassName('Category')
class Categories extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get kind => text()();
  TextColumn get iconKey => text()();
  BoolColumn get archived => boolean().withDefault(const Constant(false))();

  /// Stable key of a seeded category, kept when Rao renames it.
  /// 'other' marks the catch-all category of its kind.
  TextColumn get seedKey => text().nullable()();

  @override
  List<String> get customConstraints => [
    "CHECK (kind IN ('expense', 'income'))",
  ];
}

class Transactions extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get kind => text()();
  IntColumn get accountId => integer().references(Accounts, #id)();
  IntColumn get amountMinor => integer()();
  TextColumn get currency => text()();
  IntColumn get categoryId =>
      integer().nullable().references(Categories, #id)();
  @ReferenceName('incomingTransfers')
  IntColumn get toAccountId => integer().nullable().references(Accounts, #id)();
  IntColumn get toAmountMinor => integer().nullable()();
  TextColumn get toCurrency => text().nullable()();
  TextColumn get note => text().nullable()();
  DateTimeColumn get occurredAt => dateTime()();
  DateTimeColumn get createdAt => dateTime()();
  TextColumn get fxDay => text().nullable()();

  @override
  List<String> get customConstraints => [
    "CHECK (kind IN ('expense', 'income', 'transfer'))",
    'CHECK (amount_minor > 0)',
    'CHECK (to_amount_minor > 0)',
    "CHECK (fx_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]')",
  ];
}

class FxSnapshots extends Table {
  TextColumn get day => text()();
  TextColumn get currency => text()();
  TextColumn get perUsd => text()();
  DateTimeColumn get fetchedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {day, currency};

  @override
  List<String> get customConstraints => [
    "CHECK (day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]')",
  ];
}

class Settings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

class BudgetLimits extends Table {
  IntColumn get categoryId => integer().references(Categories, #id)();
  TextColumn get month => text()();
  IntColumn get amountMinor => integer().nullable()();
  TextColumn get currency => text().nullable()();

  @override
  Set<Column> get primaryKey => {categoryId, month};

  @override
  List<String> get customConstraints => [
    "CHECK (month GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-01')",
    'CHECK ((amount_minor IS NULL AND currency IS NULL) OR '
        '(amount_minor IS NOT NULL AND amount_minor > 0 AND currency IS NOT NULL))',
  ];
}

class OverallBudgetLimits extends Table {
  TextColumn get month => text()();
  IntColumn get amountMinor => integer().nullable()();
  TextColumn get currency => text().nullable()();

  @override
  Set<Column> get primaryKey => {month};

  @override
  List<String> get customConstraints => [
    "CHECK (month GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-01')",
    'CHECK ((amount_minor IS NULL AND currency IS NULL) OR '
        '(amount_minor IS NOT NULL AND amount_minor > 0 AND currency IS NOT NULL))',
  ];
}

enum UpcomingRepeat { none, weekly, monthly, yearly }

class UpcomingSchedules extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get kind => text()();
  // The deletion service protects live references while allowing resolved history.
  IntColumn get accountId => integer()();
  IntColumn get categoryId => integer()();
  IntColumn get amountMinor => integer()();
  TextColumn get currency => text()();
  TextColumn get note => text().nullable()();
  TextColumn get anchorDay => text()();
  TextColumn get repeat => textEnum<UpcomingRepeat>()();
  // Null means the rule has no more dates to generate.
  TextColumn get nextDueDay => text().nullable()();

  @override
  List<String> get customConstraints => [
    "CHECK (kind IN ('expense', 'income'))",
    "CHECK (repeat IN ('none', 'weekly', 'monthly', 'yearly'))",
    'CHECK (amount_minor > 0)',
    "CHECK (anchor_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]')",
    "CHECK (next_due_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]')",
  ];
}

class UpcomingOccurrences extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get scheduleId => integer().references(UpcomingSchedules, #id)();
  TextColumn get dueDay => text()();
  TextColumn get kind => text()();
  IntColumn get accountId => integer()();
  IntColumn get categoryId => integer()();
  IntColumn get amountMinor => integer()();
  TextColumn get currency => text()();
  TextColumn get note => text().nullable()();
  IntColumn get revision => integer().withDefault(const Constant(0))();
  TextColumn get status => text().withDefault(const Constant('pending'))();
  // A historical ID can refer to an entry that was deleted and later restored.
  IntColumn get transactionId => integer().nullable()();
  IntColumn get postedAmountMinor => integer().nullable()();
  DateTimeColumn get postedAt => dateTime().nullable()();

  @override
  List<Set<Column>> get uniqueKeys => [
    {scheduleId, dueDay},
  ];

  @override
  List<String> get customConstraints => [
    "CHECK (due_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]')",
    "CHECK (kind IN ('expense', 'income'))",
    'CHECK (amount_minor > 0)',
    'CHECK (revision >= 0)',
    "CHECK ((status = 'posted' AND transaction_id IS NOT NULL AND "
        'posted_amount_minor IS NOT NULL AND posted_amount_minor > 0 AND posted_at IS NOT NULL) OR '
        "(status IN ('pending', 'skipped', 'cancelled') AND transaction_id IS NULL AND "
        'posted_amount_minor IS NULL AND posted_at IS NULL))',
  ];
}

class ChatValueConverter extends TypeConverter<String, String> {
  const ChatValueConverter(this.field, this.allowed);

  final String field;
  final Set<String> allowed;

  @override
  String toSql(String value) {
    if (!allowed.contains(value)) {
      throw ArgumentError.value(value, field, 'Unknown chat $field');
    }
    return value;
  }

  @override
  String fromSql(String value) => toSql(value);
}

class ChatMessages extends Table {
  static const roles = ChatValueConverter('role', {'user', 'assistant'});

  IntColumn get id => integer().autoIncrement()();
  TextColumn get role => text().map(ChatMessages.roles)();
  TextColumn get messageText => text().named('text')();
  IntColumn get turnId => integer().nullable().references(ChatMessages, #id)();
  BoolColumn get noChangesNotice => boolean().nullable()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get deletedAt => dateTime().nullable()();

  @override
  List<String> get customConstraints => [
    "CHECK ((role = 'user' AND turn_id IS NULL) OR "
        "(role = 'assistant' AND turn_id IS NOT NULL))",
  ];
}

class ChatActions extends Table {
  static const kinds = ChatValueConverter('kind', {
    'saved',
    'proposed',
    'error',
    'answer',
  });
  static const statuses = ChatValueConverter('status', {
    'saved',
    'undone',
    'pending',
    'confirmed',
    'cancelled',
    'failed',
    'shown',
  });

  IntColumn get id => integer().autoIncrement()();
  IntColumn get turnId => integer().references(ChatMessages, #id)();
  TextColumn get kind => text().map(ChatActions.kinds)();
  TextColumn get toolName => text().nullable()();
  TextColumn get argumentsJson => text().nullable()();
  TextColumn get status => text().map(ChatActions.statuses)();
  IntColumn get transactionId => integer().nullable()();
  TextColumn get resultJson => text().nullable()();
  DateTimeColumn get createdAt => dateTime()();

  @override
  List<String> get customConstraints => [
    "CHECK (kind IN ('saved', 'proposed', 'error', 'answer'))",
    "CHECK (status IN ('saved', 'undone', 'pending', 'confirmed', 'cancelled', 'failed', 'shown'))",
  ];
}
