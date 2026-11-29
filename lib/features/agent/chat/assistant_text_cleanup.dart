final _heading = RegExp(r'^[ \t]*#{1,6}(?:[ \t]+|$)', multiLine: true);
final _link = RegExp(r'\[([^\]\n]*)\]\((?:[^()\n]|\([^()\n]*\))*\)');
final _dash = RegExp(r'[ \t]*[\u2013\u2014][ \t]*');

String cleanAssistantText(String text) => text
    .replaceAll(_heading, '')
    .replaceAllMapped(_link, (match) => match[1]!)
    .replaceAll('`', '')
    .replaceAll(_dash, ', ');
