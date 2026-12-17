import 'dart:async';
import 'dart:convert';
import 'dart:io';

final _serverRequestResponses = <int, Completer<Map<String, Object?>>>{};
Future<void> _writeTail = Future<void>.value();
var _threadCounter = 0;
var _turnCounter = 0;
var _serverRequestCounter = 100;
var _hasEchoDynamicTool = false;
var _resumedThread = false;
String? _threadStartBaseUrl;
Object? _threadStartRequestCompression;
Map<String, Object?> _threadProvider = {};

Future<void> main() async {
  final lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    if (line.trim().isEmpty) continue;
    final decoded = jsonDecode(line);
    if (decoded is! Map) continue;
    unawaited(_handle(_asObjectMap(decoded)));
  }
  final dir = Platform.environment['HARNESS_TEST_PROCESS_DIR'];
  if (dir != null) await File('$dir/$pid.closed').writeAsString('');
}

Future<void> _handle(Map<String, Object?> message) async {
  final method = message['method'];
  if (method is! String) {
    final id = _asInt(message['id']);
    final pending = id == null ? null : _serverRequestResponses.remove(id);
    if (pending != null && !pending.isCompleted) {
      pending.complete(_asObjectMap(message));
    }
    return;
  }

  final id = _asInt(message['id']);
  final params = _asObjectMap(message['params']);
  switch (method) {
    case 'initialize':
      if (id != null) {
        await _write(<String, Object?>{
          'id': id,
          'result': <String, Object?>{
            'userAgent': 'fake-codex',
            'codexHome': '/tmp/fake-codex-home',
            'platformFamily': 'unix',
            'platformOs': 'macos',
          },
        });
      }
    case 'initialized':
      return;
    case 'thread/start':
      _resumedThread = false;
      final dynamicTools = params['dynamicTools'];
      _hasEchoDynamicTool =
          dynamicTools is List &&
          dynamicTools.any((tool) => _asObjectMap(tool)['name'] == 'echo');
      final threadConfig = _asObjectMap(params['config']);
      _threadStartBaseUrl = threadConfig['openai_base_url'] as String?;
      _threadStartRequestCompression =
          threadConfig['features.enable_request_compression'];
      _threadProvider = _asObjectMap(
        threadConfig['model_providers.${params['modelProvider']}'],
      );
      if (id != null) {
        await _write(<String, Object?>{
          'id': id,
          'result': <String, Object?>{
            'thread': <String, Object?>{
              'id': 'codex-thread-${++_threadCounter}',
            },
            'model': params['model'],
            'modelProvider': params['modelProvider'],
          },
        });
      }
    case 'thread/resume':
      if (params['threadId'] == 'missing-lazy-session') {
        if (id != null) {
          await _write(<String, Object?>{
            'id': id,
            'error': <String, Object?>{
              'code': -32600,
              'message': 'no rollout found for thread id missing-lazy-session',
            },
          });
        }
        return;
      }
      _resumedThread = true;
      if (id != null) {
        await _write(<String, Object?>{
          'id': id,
          'result': <String, Object?>{
            'thread': <String, Object?>{'id': params['threadId']},
          },
        });
      }
    case 'turn/start':
      await _handleTurnStart(id, params);
    case 'thread/unsubscribe':
    case 'turn/interrupt':
      if (id != null) {
        await _write(<String, Object?>{
          'id': id,
          'result': <String, Object?>{},
        });
      }
    default:
      if (id != null) {
        await _write(<String, Object?>{
          'id': id,
          'error': <String, Object?>{
            'code': -32601,
            'message': 'Unknown fake method $method',
          },
        });
      }
  }
}

Future<void> _handleTurnStart(
  int? requestId,
  Map<String, Object?> params,
) async {
  final threadId = params['threadId'] as String? ?? 'missing-thread';
  final turnId = 'codex-turn-${++_turnCounter}';
  if (requestId != null) {
    await _write(<String, Object?>{
      'id': requestId,
      'result': <String, Object?>{
        'turn': <String, Object?>{
          'id': turnId,
          'status': 'inProgress',
          'items': const <Object?>[],
          'error': null,
        },
      },
    });
  }
  await _write(<String, Object?>{
    'method': 'turn/started',
    'params': <String, Object?>{
      'threadId': threadId,
      'turn': <String, Object?>{
        'id': turnId,
        'status': 'inProgress',
        'items': const <Object?>[],
        'error': null,
      },
    },
  });

  if (params['model'] == 'exit-during-turn') exit(17);
  if (params['model'] == 'inspect-pid') {
    await _finishTurn(threadId, turnId, '$pid');
    return;
  }
  if (params['model'] == 'inspect-input') {
    await _finishTurn(threadId, turnId, jsonEncode(params['input']));
    return;
  }
  final prompt = _asObjectMap((params['input'] as List?)?.first);
  final promptText = prompt['text'] as String? ?? '';
  if (_hasEchoDynamicTool && promptText.contains('USE_FAKE_TOOL')) {
    final serverRequestId = _serverRequestCounter++;
    final responseCompleter = Completer<Map<String, Object?>>();
    _serverRequestResponses[serverRequestId] = responseCompleter;
    await _write(<String, Object?>{
      'id': serverRequestId,
      'method': 'item/tool/call',
      'params': <String, Object?>{
        'threadId': threadId,
        'turnId': turnId,
        'callId': 'codex-call-$_turnCounter',
        'namespace': null,
        'tool': 'echo',
        'arguments': <String, Object?>{'value': 'from-codex'},
      },
    });
    final response = await responseCompleter.future.timeout(
      const Duration(seconds: 10),
    );
    final result = _asObjectMap(response['result']);
    final contentItems = result['contentItems'] as List? ?? const [];
    final content = contentItems.isEmpty
        ? 'tool failed'
        : _asObjectMap(contentItems.first)['text'] as String? ?? 'tool failed';
    await _finishTurn(threadId, turnId, 'tool=$content');
    return;
  }
  final text = promptText.contains('RECORD_PROMPT')
      ? 'resumed=$_resumedThread;$promptText'
      : promptText.contains('RECORD_HTTP_PROVIDER')
      ? 'base=${_threadProvider['base_url']};wire=${_threadProvider['wire_api']};websockets=${_threadProvider['supports_websockets']};compression=$_threadStartRequestCompression'
      : promptText.contains('RECORD_BASE_URL')
      ? 'base=${_threadStartBaseUrl ?? 'none'};compression=${_threadStartRequestCompression ?? 'unset'}'
      : 'model=${params['model'] ?? 'unknown'}';
  await _finishTurn(threadId, turnId, text);
}

Future<void> _finishTurn(String threadId, String turnId, String text) async {
  await _write(<String, Object?>{
    'method': 'item/agentMessage/delta',
    'params': <String, Object?>{
      'threadId': threadId,
      'turnId': turnId,
      'itemId': 'codex-item-$turnId',
      'delta': text,
    },
  });
  await _write(<String, Object?>{
    'method': 'item/completed',
    'params': <String, Object?>{
      'threadId': threadId,
      'turnId': turnId,
      'item': <String, Object?>{
        'type': 'agentMessage',
        'id': 'codex-item-$turnId',
        'text': text,
      },
    },
  });
  await _write(<String, Object?>{
    'method': 'turn/completed',
    'params': <String, Object?>{
      'threadId': threadId,
      'turn': <String, Object?>{
        'id': turnId,
        'status': 'completed',
        'items': <Map<String, Object?>>[
          <String, Object?>{
            'type': 'agentMessage',
            'id': 'codex-item-$turnId',
            'text': text,
          },
        ],
        'error': null,
      },
    },
  });
}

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
