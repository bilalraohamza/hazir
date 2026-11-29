import 'dart:convert';
import 'dart:typed_data';

import 'package:budget_app/features/agent/llm/llm_client.dart';
import 'package:budget_app/features/agent/settings/agent_settings.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'eval_connection.dart';
import 'eval_harness.dart';
import 'eval_scorer.dart';

void main() {
  final fakeKey = List.filled(3, 'offline-placeholder').join('-');
  late _Adapter adapter;
  late EvalConnection connection;
  late List<String> lines;
  late int started;

  setUp(() {
    adapter = _Adapter();
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    connection = EvalConnection(
      dio,
      provider: AgentProvider.deepSeek,
      model: 'offline-model',
      baseUrl: 'https://offline.invalid',
      key: fakeKey,
    );
    lines = [];
    started = 0;
  });

  Future<void> start() => connection.runWithPreflight(
    log: lines.add,
    runCases: () async {
      started++;
    },
  );

  test(
    'preflight sends only the Test connection prompt and logs key length',
    () async {
      adapter.body = {
        'choices': [
          {
            'message': {'content': 'OK'},
          },
        ],
      };
      await start();
      expect(lines.first, 'Key: ${fakeKey.length} characters');
      expect(lines.join('\n'), isNot(contains(fakeKey)));
      expect(started, 1);
      final request = adapter.requests.single;
      final data = request.data as Map;
      expect(data['model'], 'offline-model');
      expect(data['messages'], [
        {'role': 'user', 'content': 'Reply with OK.'},
      ]);
      expect(data, isNot(contains('tools')));
    },
  );

  test(
    'unauthorized preflight prints safe diagnostics and stops before cases',
    () async {
      adapter
        ..status = 401
        ..body = {
          'error': {'message': 'Rejected credential $fakeKey. Try another.'},
        };
      await expectLater(start(), throwsA(isA<LlmException>()));
      expect(adapter.requests, hasLength(1));
      expect(started, 0);
      final printed = lines.join('\n');
      expect(printed, contains('unauthorized'));
      expect(printed, contains('HTTP status: 401'));
      expect(printed, contains('Rejected credential'));
      expect(printed, contains('check the key'));
      expect(printed, isNot(contains(fakeKey)));
    },
  );

  test('other preflight HTTP failures stop and point to the network', () async {
    adapter
      ..status = 400
      ..body = {'message': 'Invalid provider parameters'};
    await expectLater(start(), throwsA(isA<LlmException>()));
    expect(started, 0);
    expect(
      lines.join('\n'),
      allOf(
        contains('badResponse'),
        contains('HTTP status: 400'),
        contains('Invalid provider parameters'),
        contains('check the network'),
      ),
    );
  });

  test(
    'failed and skipped case scores keep redacted response diagnostics',
    () async {
      final entry = loadCases().first;
      for (final (httpStatus, status, kind, requests) in [
        (400, EvalStatus.fail, 'badResponse', 1),
        (429, EvalStatus.skipped, 'rateLimited', 4),
      ]) {
        adapter.requests.clear();
        adapter
          ..status = httpStatus
          ..body = {
            'error': {'message': 'Rejected $fakeKey: ${'x' * 220}'},
          };
        final turns = await runCase(
          entry,
          connection.connect,
          delay: (_) async {},
        );
        final score = scoreCase(entry, turns);
        expect(score.status, status);
        expect(adapter.requests, hasLength(requests));
        expect(score.reason, contains('Error kind: $kind'));
        expect(score.reason, contains('HTTP status: $httpStatus'));
        final message = score.reason.split('Provider message: ').last;
        expect(message, startsWith('Rejected'));
        expect(message.runes.length, 200);
        expect(message, isNot(contains(fakeKey)));
      }
    },
  );

  test(
    'scoring failures after a successful HTTP response show no error noise',
    () async {
      adapter.body = {
        'choices': [
          {
            'message': {'content': 'Can you clarify?'},
          },
        ],
      };
      final entry = loadCases().first;
      final score = scoreCase(entry, await runCase(entry, connection.connect));
      expect(score.status, EvalStatus.fail);
      expect(score.reason, isNot(contains('Error kind')));
      expect(score.reason, isNot(contains('HTTP status')));
      expect(score.details, ['calls: none', 'Reply: Can you clarify?']);
    },
  );
}

class _Adapter implements HttpClientAdapter {
  int status = 200;
  Object? body;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
