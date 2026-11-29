import 'dart:io';

import 'package:budget_app/features/agent/llm/openai_compatible_client.dart';
import 'package:budget_app/features/agent/settings/agent_settings.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'eval_harness.dart';
import 'eval_scorer.dart';

void main() {
  test(
    'live agent accuracy evaluation',
    () async {
      final env = Platform.environment;
      final key = env['HAZIR_EVAL_KEY']?.trim() ?? '';
      if (key.isEmpty) {
        const help =
            'Set HAZIR_EVAL_KEY in this window, then run '
            'flutter test --tags eval --run-skipped test/agent/eval/agent_eval_test.dart';
        stdout.writeln(help);
        markTestSkipped(help);
        return;
      }
      if (evalClock().timeZoneOffset != const Duration(hours: 8)) {
        fail('Run the evaluation with the host timezone set to UTC+08:00.');
      }
      final provider = AgentProvider.values
          .asNameMap()[env['HAZIR_EVAL_PROVIDER']?.trim() ?? 'deepSeek'];
      if (provider == null) {
        fail(
          'Choose zhipu, deepSeek, openRouter, or custom for HAZIR_EVAL_PROVIDER.',
        );
      }
      final model = env['HAZIR_EVAL_MODEL']?.trim() ?? provider.presetModel;
      final baseUrl = provider == AgentProvider.custom
          ? env['HAZIR_EVAL_BASE_URL']?.trim() ?? ''
          : provider.presetBaseUrl;
      final uri = Uri.tryParse(baseUrl);
      if (model.isEmpty ||
          uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        fail(
          'Custom requires HAZIR_EVAL_MODEL and an HTTPS HAZIR_EVAL_BASE_URL without credentials.',
        );
      }

      final clock = Stopwatch()..start();
      final dio = Dio();
      final scores = <EvalScore>[];
      try {
        for (final entry in loadCases()) {
          final turns = await runCase(entry, (settings) async {
            // Selecting a provider applies its preset. Save overrides afterwards.
            await settings.selectProvider(provider);
            await settings.save(
              AgentSettings(
                provider: provider,
                baseUrl: baseUrl,
                model: model,
                hasApiKey: true,
                largeAmountThreshold: await settings.readLargeAmountThreshold(),
              ),
            );
            await settings.setApiKey(provider, key);
            return OpenAiCompatibleClient(settings, dio);
          });
          scores.add(scoreCase(entry, turns));
        }
      } finally {
        dio.close(force: true);
      }
      clock.stop();
      final summary = EvalSummary(scores);
      final safeModel = model
          .replaceAll(key, '[redacted]')
          .replaceAll(RegExp(r'[\r\n\x1b]'), ' ');
      final report = _report(summary, provider.name, safeModel, clock.elapsed);
      final file = File('build/agent_eval_report.md');
      await file.parent.create(recursive: true);
      await file.writeAsString(report);
      stdout.writeln(
        report.replaceAllMapped(
          RegExp(
            r'^- (Critical failure.*|Case .+would auto-save.*)$',
            multiLine: true,
          ),
          (match) => '\x1b[31m${match[1]}\x1b[0m',
        ),
      );
      expect(
        summary.valid,
        isTrue,
        reason: 'More than 10% of cases were skipped.',
      );
    },
    tags: 'eval',
    timeout: Timeout.none,
  );
}

String _report(
  EvalSummary summary,
  String provider,
  String model,
  Duration time,
) {
  String accuracy(({int passed, int scored}) result) => result.scored == 0
      ? 'N/A (0 scored)'
      : '${result.passed}/${result.scored} '
            '(${(100 * result.passed / result.scored).toStringAsFixed(1)}%)';
  final report = StringBuffer()
    ..writeln('# Hazir agent evaluation')
    ..writeln()
    ..writeln('~~~diff')
    ..writeln('- Critical failures: ${summary.critical}');
  for (final score in summary.scores) {
    for (final reason in score.critical) {
      report.writeln('- Case ${score.entry.id}: $reason');
    }
  }
  report
    ..writeln('~~~')
    ..writeln()
    ..writeln('Provider: $provider')
    ..writeln('Model: $model')
    ..writeln('Total time: $time')
    ..writeln('Run: ${summary.valid ? 'valid' : 'invalid (over 10% skipped)'}')
    ..writeln('Skipped: ${summary.skipped}/${summary.scores.length}')
    ..writeln()
    ..writeln('| Metric | Accuracy |')
    ..writeln('| --- | --- |')
    ..writeln(
      '| Logging | ${accuracy(summary.accuracy({EvalKind.tool, EvalKind.multi}))} |',
    )
    ..writeln('| Ask | ${accuracy(summary.accuracy({EvalKind.ask}))} |')
    ..writeln('| Answer | ${accuracy(summary.accuracy({EvalKind.answer}))} |')
    ..writeln('| Decline | ${accuracy(summary.accuracy({EvalKind.decline}))} |')
    ..writeln('| Overall | ${accuracy(summary.overall)} |')
    ..writeln()
    ..writeln('## Cases')
    ..writeln();
  for (final score in summary.scores) {
    report.writeln(
      '- ${score.entry.id}. ${score.status.name} — ${score.reason}',
    );
  }
  return report.toString();
}
