import 'package:material_ui/material_ui.dart';

class AssistantText extends StatelessWidget {
  const AssistantText(this.text, {super.key, required this.style});

  final String text;
  final TextStyle style;

  static final _bold = RegExp(r'\*\*([^*]+)\*\*');

  static String plainText(String text) => text
      .replaceAllMapped(_bold, (match) => match[1]!)
      .replaceAll(RegExp(r'^[-*] ', multiLine: true), '\u2022 ');
  // Match complete status sentences. A clause with a condition, quotation or
  // transaction detail stays in the reply as written.
  static final _sentenceBreak = RegExp(r'(?<=[.!?])[ \t]+');
  static final _bullet = RegExp(r'^[-*][ \t]+');
  static final _confirmationStatus = RegExp(
    r"^(?:"
    r"(?:i['’]m|i am) (?:waiting for|awaiting) (?:your )?confirmation"
    r"|(?:awaiting|waiting for) (?:your )?confirmation"
    r"|(?:(?:both|the|these) entries are|(?:the|this) (?:entry|transaction) is"
    r"|it['’]s|it is) (?:waiting for|awaiting|pending) (?:your )?confirmation"
    r"|please confirm(?: (?:it|them|(?:the|this) (?:entry|transaction)"
    r"|(?:both|the|these) entries))?"
    r"|(?:please )?tap confirm(?: below)?"
    r")[.!]*$",
    caseSensitive: false,
  );

  static final _preparedConfirmation = RegExp(
    r"^((?:[-*][ \t]+)?(?:i prepared|i['’]ve prepared) .+?),[ \t]+"
    r"(?:all )?(?:waiting for|awaiting) your confirmation([:.!?]?)$",
    caseSensitive: false,
  );

  static String withoutConfirmationStatus(String text) {
    var removed = false;
    final lines = <String>[];
    for (final line in text.split('\n')) {
      final kept = <String>[];
      var lineChanged = false;
      for (final sentence in line.split(_sentenceBreak)) {
        final plain = sentence
            .trim()
            .replaceFirst(_bullet, '')
            .replaceAllMapped(_bold, (match) => match[1]!);
        if (_confirmationStatus.hasMatch(plain)) {
          lineChanged = true;
          continue;
        }
        final details = sentence.replaceFirstMapped(
          _preparedConfirmation,
          (match) => '${match[1]}${match[2]}',
        );
        lineChanged = lineChanged || details != sentence;
        kept.add(details);
      }
      if (!lineChanged) {
        lines.add(line);
      } else {
        removed = true;
        if (kept.isNotEmpty) {
          final bullet = _bullet.firstMatch(line)?.group(0);
          lines.add(
            [
              if (bullet != null && !kept.first.startsWith(bullet)) bullet,
              kept.join(' '),
            ].join(),
          );
        }
      }
    }
    return removed ? lines.join('\n').trim() : text;
  }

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
