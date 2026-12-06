import 'package:budget_app/ui/theme/app_theme.dart';
import 'package:budget_app/ui/widgets/brass_toggle.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  for (final reducedMotion in [false, true]) {
    testWidgets('one indicator changes position with stable labels '
        '(reduced motion: $reducedMotion)', (tester) async {
      const labels = ['All', 'Spending', 'Income', 'Transfers'];
      var selected = 'All';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(reducedMotion ? Brightness.dark : Brightness.light),
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reducedMotion),
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 360,
                  child: StatefulBuilder(
                    builder: (context, setState) => BrassToggle(
                      options: [for (final label in labels) (label, label)],
                      selected: selected,
                      onChanged: (value) => setState(() => selected = value),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final indicator = find.byKey(const Key('brass-toggle-indicator'));
      final all = find.text('All');
      final income = find.text('Income');
      final transfers = find.text('Transfers');
      final labelRects = [
        for (final label in labels) tester.getRect(find.text(label)),
      ];
      TextStyle? metrics(String label) => tester
          .renderObject<RenderParagraph>(find.text(label))
          .text
          .style
          ?.copyWith(color: Colors.transparent);
      final styles = labels.map(metrics).toList();

      void expectStableLabels() {
        expect([
          for (final label in labels) tester.getRect(find.text(label)),
        ], labelRects);
        expect(labels.map(metrics).toList(), styles);
      }

      expect(indicator, findsOneWidget);
      final start = tester.getCenter(indicator).dx;
      expect(start, closeTo(tester.getCenter(all).dx, .01));
      await tester.tap(transfers);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      expectStableLabels();
      final middle = tester.getCenter(indicator).dx;
      final end = tester.getCenter(transfers).dx;
      if (reducedMotion) {
        expect(middle, closeTo(end, .01));
      } else {
        expect(middle, inExclusiveRange(start, end));
      }
      await tester.tap(income);
      await tester.pumpAndSettle();
      expect(indicator, findsOneWidget);
      expect(
        tester.getCenter(indicator).dx,
        closeTo(tester.getCenter(income).dx, .01),
      );
      expectStableLabels();
    });
  }
}
