enum PlanSection {
  budgets('Budgets'),
  upcoming('Upcoming'),
  savings('Savings goals');

  const PlanSection(this.label);

  final String label;

  static const path = '/plan';

  String get location => this == budgets ? path : '$path?section=$name';

  static PlanSection fromUri(Uri uri) =>
      switch (uri.queryParameters['section']) {
        'upcoming' => upcoming,
        'savings' => savings,
        _ => budgets,
      };

  String redirectFrom(Uri uri) => uri
      .replace(
        path: path,
        queryParameters: {...uri.queryParameters, 'section': name},
      )
      .toString();
}
