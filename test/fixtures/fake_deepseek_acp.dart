import 'dart:async';
import 'dart:convert';
import 'dart:io';

final _sessions = <String, String?>{};
final _promptIds = <String, int>{};
final _cancelled = <String>{};
final _resumedSessions = <String>{};
final _exitOnClose = <String>{};
Future<void> _writeTail = Future<void>.value();
var _sessionCounter = 0;
String _modelValue = jsonEncode(<String>['deepseek-official', 'test-model']);
String? _modelKitValue;
bool _supportsImages = false;

Future<void> main(List<String> args) async {
  final patchIndex = args.indexOf('--patch');
  if (patchIndex != -1) {
    final patch =
        jsonDecode(await File(args[patchIndex + 1]).readAsString()) as List;
    final provider =
        patch.singleWhere(
              (entry) => entry['id'] == 'llm-pi-ai',
            )['config']['providers']['agentos-modelkit']
            as Map;
    if (provider['api'] != 'openai-completions' ||
        provider['baseURL'] != Platform.environment['DEEPSEEK_BASE_URL'] ||
        provider['apiKeyEnv'] != 'DEEPSEEK_API_KEY') {
      throw StateError('Invalid ModelKit ACP provider configuration');
    }
    _modelKitValue = jsonEncode([
      'agentos-modelkit',
      provider['models'].single['id'],
    ]);
    final acp = patch.singleWhere((entry) => entry['id'] == 'acp')['config'];
    if (jsonEncode([acp['provider'], acp['model']]) != _modelKitValue) {
      throw StateError(
        'ACP must initialize against the selected ModelKit route',
      );
    }
    _supportsImages = provider['models'].single['input'].contains('image');
  }
  final lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    if (line.trim().isEmpty) continue;
    final decoded = jsonDecode(line);
    if (decoded is Map) unawaited(_handle(_asObjectMap(decoded)));
  }
}

Future<void> _handle(Map<String, Object?> message) async {
  final method = message['method'];
  final id = _asInt(message['id']);
  final params = _asObjectMap(message['params']);
  if (method is! String) return;

  switch (method) {
    case 'initialize':
      if (id != null) {
        await _write(<String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'result': <String, Object?>{
            'protocolVersion': 1,
            'agentInfo': <String, Object?>{
              'name': 'fake-deepseek-harness',
              'version': 'test',
            },
            'agentCapabilities': <String, Object?>{
              'mcpCapabilities': <String, Object?>{'http': true},
              'promptCapabilities': <String, Object?>{
                'image': _supportsImages,
                'audio': false,
                'embeddedContext': false,
              },
              'sessionCapabilities': <String, Object?>{
                'close': <String, Object?>{},
                'list': <String, Object?>{},
                'resume': <String, Object?>{},
              },
            },
            'authMethods': const <Object?>[],
          },
        });
      }
    case 'test/runtime_home':
      if (id != null) {
        await _write(_response(id, Platform.environment['DSH_HOME']));
      }
    case 'session/new':
      await _newSession(id, params);
    case 'session/resume':
      final sessionId = params['sessionId'] as String;
      final servers = params['mcpServers'];
      final mcpUrl = servers is List && servers.isNotEmpty
          ? _asObjectMap(servers.first)['url'] as String?
          : null;
      _sessions[sessionId] = mcpUrl;
      _resumedSessions.add(sessionId);
      if (mcpUrl != null) await _mcpInitializeAndList(mcpUrl);
      if (id != null) {
        await _write(_response(id, {'configOptions': _configOptions()}));
      }
    case 'session/set_config_option':
      _modelValue = params['value'] as String? ?? _modelValue;
      if (id != null) await _write(_response(id, _configOptions()));
    case 'session/prompt':
      await _prompt(id, params);
    case 'session/cancel':
      final sessionId = params['sessionId'] as String?;
      if (sessionId != null) {
        _cancelled.add(sessionId);
        final promptId = _promptIds[sessionId];
        if (promptId != null) {
          await _write(<String, Object?>{
            'jsonrpc': '2.0',
            'id': promptId,
            'result': <String, Object?>{'stopReason': 'cancelled'},
          });
          _promptIds.remove(sessionId);
        }
      }
    case 'session/close':
      final sessionId = params['sessionId'] as String?;
      if (_exitOnClose.contains(sessionId)) {
        await stdout.flush();
        exit(0);
      }
      if (sessionId != null) _sessions.remove(sessionId);
      if (id != null) await _write(_response(id, const <String, Object?>{}));
    default:
      if (id != null) {
        await _write(<String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'error': <String, Object?>{
            'code': -32601,
            'message': 'Unknown fake ACP method $method',
          },
        });
      }
  }
}

Future<void> _newSession(int? id, Map<String, Object?> params) async {
  final sessionId = 'deepseek-session-${++_sessionCounter}';
  String? mcpUrl;
  final servers = params['mcpServers'];
  if (servers is List && servers.isNotEmpty) {
    mcpUrl = _asObjectMap(servers.first)['url'] as String?;
  }
  _sessions[sessionId] = mcpUrl;
  if (mcpUrl != null) {
    await _mcpInitializeAndList(mcpUrl);
  }
  if (id != null) {
    await _write(
      _response(id, <String, Object?>{
        'sessionId': sessionId,
        'configOptions': _configOptions(),
      }),
    );
  }
}

Future<void> _prompt(int? id, Map<String, Object?> params) async {
  final sessionId = params['sessionId'] as String? ?? 'missing-session';
  if (id == null) return;
  _promptIds[sessionId] = id;
  final prompt = params['prompt'];
  final text = prompt is List && prompt.isNotEmpty
      ? _asObjectMap(prompt.first)['text'] as String? ?? ''
      : '';
  final mcpUrl = _sessions[sessionId];
  if (text.contains('COALESCED_OUTPUT_LIMIT')) {
    final frames = [
      for (var i = 0; i < 12; i++) _textFrame(sessionId, 'part-$i.'),
      _response(id, {'stopReason': 'max_tokens'}),
    ];
    stdout.writeln(frames.map(jsonEncode).join('\n'));
    await stdout.flush();
    _promptIds.remove(sessionId);
    return;
  }
  if (text.contains('CANCEL_FAKE')) {
    return;
  }
  if (_modelValue == '["agentos-modelkit","inspect-input"]') {
    await _message(sessionId, jsonEncode(prompt));
  } else if (mcpUrl != null && text.contains('USE_FAKE_TOOL')) {
    const callId = 'deepseek-call-1';
    await _write(<String, Object?>{
      'jsonrpc': '2.0',
      'method': 'session/update',
      'params': <String, Object?>{
        'sessionId': sessionId,
        'update': <String, Object?>{
          'sessionUpdate': 'tool_call',
          'toolCallId': callId,
          'title': 'mcp__agentos__echo',
          'kind': 'other',
          'status': 'in_progress',
          'rawInput': <String, Object?>{'value': 'from-deepseek'},
        },
      },
    });
    final result = await _mcpCall(mcpUrl, 'echo', <String, Object?>{
      'value': 'from-deepseek',
    });
    final structured = _asObjectMap(
      _asObjectMap(result['result'])['structuredContent'],
    );
    await _write(<String, Object?>{
      'jsonrpc': '2.0',
      'method': 'session/update',
      'params': <String, Object?>{
        'sessionId': sessionId,
        'update': <String, Object?>{
          'sessionUpdate': 'tool_call_update',
          'toolCallId': callId,
          'status': 'completed',
          'content': <Object?>[
            <String, Object?>{
              'type': 'content',
              'content': <String, Object?>{
                'type': 'text',
                'text': jsonEncode(structured),
              },
            },
          ],
        },
      },
    });
    await _message(sessionId, 'tool=${jsonEncode(structured)}');
  } else if (text.contains('RECORD_PROMPT')) {
    await _message(
      sessionId,
      'resumed=${_resumedSessions.contains(sessionId)};$text',
    );
  } else if (text.contains('RECORD_PROCESS')) {
    if (text.contains('EXIT_ON_CLOSE')) _exitOnClose.add(sessionId);
    await _message(sessionId, 'model=$_modelValue;pid=$pid');
  } else {
    await _message(sessionId, 'model=$_modelValue');
  }
  if (_cancelled.contains(sessionId)) return;
  await _write(<String, Object?>{
    'jsonrpc': '2.0',
    'id': id,
    'result': <String, Object?>{'stopReason': 'end_turn'},
  });
  _promptIds.remove(sessionId);
}

Future<void> _message(String sessionId, String text) =>
    _write(_textFrame(sessionId, text));

Map<String, Object?> _textFrame(String sessionId, String text) =>
    <String, Object?>{
      'jsonrpc': '2.0',
      'method': 'session/update',
      'params': <String, Object?>{
        'sessionId': sessionId,
        'update': <String, Object?>{
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'message-$sessionId',
          'content': <String, Object?>{'type': 'text', 'text': text},
        },
      },
    };

List<Map<String, Object?>> _configOptions() => <Map<String, Object?>>[
  <String, Object?>{
    'id': 'model',
    'name': 'Model',
    'category': 'model',
    'type': 'select',
    'currentValue': _modelValue,
    'options': <Map<String, Object?>>[
      if (_modelKitValue case final value?)
        <String, Object?>{
          'group': 'agentos-modelkit',
          'name': 'ModelKit',
          'options': [
            <String, Object?>{'value': value, 'name': 'ModelKit model'},
          ],
        },
      <String, Object?>{
        'group': 'deepseek-official',
        'name': 'DeepSeek',
        'options': <Map<String, Object?>>[
          <String, Object?>{
            'value': jsonEncode(<String>['deepseek-official', 'test-model']),
            'name': 'test-model',
          },
          <String, Object?>{
            'value': jsonEncode(<String>['deepseek-official', 'other-model']),
            'name': 'other-model',
          },
        ],
      },
    ],
  },
];

Future<void> _mcpInitializeAndList(String url) async {
  await _mcpCallRaw(url, <String, Object?>{
    'jsonrpc': '2.0',
    'id': 1,
    'method': 'initialize',
    'params': <String, Object?>{
      'protocolVersion': '2025-06-18',
      'capabilities': <String, Object?>{},
      'clientInfo': <String, Object?>{'name': 'fake-dsh', 'version': 'test'},
    },
  });
  await _mcpNotification(url, 'notifications/initialized');
  await _mcpCallRaw(url, <String, Object?>{
    'jsonrpc': '2.0',
    'id': 2,
    'method': 'tools/list',
    'params': <String, Object?>{},
  });
}

Future<Map<String, Object?>> _mcpCall(
  String url,
  String name,
  Map<String, Object?> arguments,
) => _mcpCallRaw(url, <String, Object?>{
  'jsonrpc': '2.0',
  'id': 3,
  'method': 'tools/call',
  'params': <String, Object?>{'name': name, 'arguments': arguments},
});

Future<Map<String, Object?>> _mcpCallRaw(
  String url,
  Map<String, Object?> message,
) async {
  final http = HttpClient();
  try {
    final request = await http.postUrl(Uri.parse(url));
    request.headers.contentType = ContentType.json;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    request.add(utf8.encode(jsonEncode(message)));
    final response = await request.close();
    final body = await utf8.decoder.bind(response).join();
    if (body.trim().isEmpty) return const <String, Object?>{};
    return _asObjectMap(jsonDecode(body));
  } finally {
    http.close(force: true);
  }
}

Future<void> _mcpNotification(String url, String method) async {
  final http = HttpClient();
  try {
    final request = await http.postUrl(Uri.parse(url));
    request.headers.contentType = ContentType.json;
    request.add(
      utf8.encode(
        jsonEncode(<String, Object?>{'jsonrpc': '2.0', 'method': method}),
      ),
    );
    await request.close();
  } finally {
    http.close(force: true);
  }
}

Map<String, Object?> _response(int id, Object? result) => <String, Object?>{
  'jsonrpc': '2.0',
  'id': id,
  'result': result,
};

Future<void> _write(Map<String, Object?> message) {
  final operation = _writeTail.then<void>((_) async {
    stdout.writeln(jsonEncode(message));
    await stdout.flush();
  });
  _writeTail = operation.then<void>(
    (_) {},
    onError: (Object _, StackTrace __) {},
  );
  return operation;
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return const <String, Object?>{};
}

int? _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return value is String ? int.tryParse(value) : null;
}
