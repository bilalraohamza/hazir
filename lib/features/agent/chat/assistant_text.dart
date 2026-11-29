import 'package:material_ui/material_ui.dart';

class AssistantText extends StatelessWidget {
  const AssistantText(this.text, {super.key, required this.style});

  final String text;
  final TextStyle style;

  static final _bold = RegExp(r'\*\*([^*]+)\*\*');

  static String plainText(String text) => text
      .replaceAllMapped(_bold, (match) => match[1]!)
      .replaceAll(RegExp(r'^[-*] ', multiLine: true), '\u2022 ');
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final line in text.split('\n'))
        if (line.startsWith('- ') || line.startsWith('* '))
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('\u2022', style: style),
              const SizedBox(width: 8),
              Expanded(child: _line(line.substring(2))),
            ],
          )
        else
          _line(line),
    ],
  );

  Widget _line(String text) {
    if (!_bold.hasMatch(text)) return Text(text, style: style);
    final spans = <TextSpan>[];
    text.splitMapJoin(
      _bold,
      onMatch: (match) {
        spans.add(
          TextSpan(
            text: match[1],
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              fontVariations: [FontVariation('wght', 700)],
            ),
          ),
        );
        return '';
      },
      onNonMatch: (plain) {
        if (plain.isNotEmpty) spans.add(TextSpan(text: plain));
        return '';
      },
    );
    return Text.rich(TextSpan(children: spans), style: style);
  }
}
