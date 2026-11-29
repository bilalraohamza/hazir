import 'dart:convert';

import 'package:budget_app/data/db/app_database.dart';
import 'package:budget_app/features/agent/llm/llm_client.dart';
import 'package:budget_app/features/agent/llm/openai_compatible_client.dart';
import 'package:budget_app/features/agent/settings/agent_settings.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';

import 'eval_scorer.dart';

class EvalKeyStore implements AgentKeyStore {
  String? _key;

  @override
  Future<String?> read(String key) async => _key;

  @override
  Future<void> write(String key, String value) async => _key = value;

  @override
  Future<void> delete(String key) async => _key = null;
}

class EvalConnection {
  EvalConnection(
    this._dio, {
    required this.provider,
    required this.model,
    required this.baseUrl,
    required String key,
  }) : _key = key.trim() {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onResponse: (response, handler) {
          _capture(response);
          handler.next(response);
        },
        onError: (error, handler) {
          _capture(error.response);
          handler.next(error);
        },
      ),
    );
  }

  final Dio _dio;
  final AgentProvider provider;
  final String model;
  final String baseUrl;
  final String _key;

  // The eval executes one request at a time, including retries.
  int? _status;
  String? _providerMessage;

  Future<LlmClient> connect(AgentSettingsRepository settings) async {
    // Selecting a provider applies its preset. Save overrides afterwards.
    await settings.selectProvider(provider);
    await settings.save(
      AgentSettings(
        provider: provider,
        baseUrl: baseUrl,
        model: model,
        hasApiKey: _key.isNotEmpty,
        largeAmountThreshold: await settings.readLargeAmountThreshold(),
      ),
    );
    if (_key.isNotEmpty) await settings.setApiKey(provider, _key);
    return EvalHttpClient._(settings, _dio, this);
  }

  Future<void> runWithPreflight({
    required void Function(String) log,
    required Future<void> Function() runCases,
  }) async {
    log('Key: ${_key.runes.length} characters');
    final db = AppDatabase(NativeDatabase.memory());
    try {
      final client = await connect(AgentSettingsRepository(db, EvalKeyStore()));
      await client.complete(
        messages: const [UserMessage('Reply with OK.')],
        tools: const [],
      );
    } on EvalRequestException catch (error) {
      log(
        'Preflight failed. ${evalDiagnostics(error.kind.name, error.httpStatus, error.detail)}',
      );
      log(
        error.kind == LlmErrorKind.unauthorized
            ? 'Hint: check the key.'
            : 'Hint: check the network.',
      );
      rethrow;
    } finally {
      await db.close();
    }
    await runCases();
  }

  void _capture(Response<dynamic>? response) {
    _status = response?.statusCode;
    final data = response?.data;
    if (data is! String || !data.trimLeft().startsWith('{')) return;
    try {
      // The real client handles the usual error envelope. Some compatible
      // endpoints put the message at the top level instead.
      if (jsonDecode(data) case {'message': final String message}) {
        _providerMessage = _safeMessage(message);
      }
    } on FormatException {
      // A non-JSON body has no structured provider message.
    }
  }

  String? _safeMessage(String? message) {
    if (message == null) return null;
    final echoStart = _requestEcho.firstMatch(message)?.start ?? message.length;
    var safe = message.substring(0, echoStart);
    if (_key.isNotEmpty) {
      final encoded = jsonEncode(_key);
      safe = safe
          .replaceAll(encoded.substring(1, encoded.length - 1), '')
          .replaceAll(Uri.encodeComponent(_key), '')
          .replaceAll(Uri.encodeQueryComponent(_key), '')
          .replaceAll(_key, '');
    }
    safe = safe.replaceAll(RegExp(r'[\x00-\x1f\x7f]+'), ' ').trim();
    return safe.isEmpty ? null : String.fromCharCodes(safe.runes.take(200));
  }
}

final _requestEcho = RegExp(
  r'\b(?:authorization|proxy-authorization|content-type|x-api-key|api-key|cookie|request[ _-]?(?:headers|body|data|payload)|headers|payload)\s*["\x27]?\s*[:=]|\bbearer\s+|\{\s*"(?:messages|model)"\s*:',
  caseSensitive: false,
);

class EvalRequestException extends LlmException {
  const EvalRequestException(
    super.kind,
    super.message,
    this.httpStatus, {
    super.detail,
  });

  final int? httpStatus;
}

class EvalHttpClient extends OpenAiCompatibleClient {
  EvalHttpClient._(super.repository, super.dio, this._connection);

  final EvalConnection _connection;
  int? get httpStatus => _connection._status;

  @override
  Future<LlmResponse> complete({
    required List<LlmMessage> messages,
    required List<Json> tools,
  }) async {
    _connection
      .._status = null
      .._providerMessage = null;
    try {
      return await super.complete(messages: messages, tools: tools);
    } on LlmException catch (error) {
      throw EvalRequestException(
        error.kind,
        error.message,
        _connection._status,
        detail:
            _connection._safeMessage(error.detail) ??
            _connection._providerMessage,
      );
    }
  }
}
