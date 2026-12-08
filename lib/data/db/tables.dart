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
