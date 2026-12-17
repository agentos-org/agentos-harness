import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

/// Handles a request initiated by the DeepSeek Harness ACP server.
///
/// The only server request currently used by the ACP profile is
/// `session/request_permission`. Keeping this callback at the protocol client
/// boundary means the model adapter can apply the Harness approval policy
/// without exposing JSON-RPC details to the HTTP layer.
typedef DeepSeekServerRequestHandler =
    Future<Object?> Function(String method, Map<String, Object?> params);

/// Runtime options for the DeepSeek Harness ACP child process.
///
/// The default command runs the vendored checkout through `pnpm`. If a built
/// `apps/cli/lib/bin.js` exists, the adapter runs it directly with Node. No
/// DSH settings file is edited by this class.
final class DeepSeekAcpOptions {
  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final String? workingDirectory;
  final Duration requestTimeout;
  final bool ephemeralHome;
  final String? homeDirectory;

  const DeepSeekAcpOptions({
    required this.executable,
    this.arguments = const ['--profile', 'acp'],
    this.environment = const {},
    this.workingDirectory,
    this.requestTimeout = const Duration(minutes: 2),
    this.ephemeralHome = true,
    this.homeDirectory,
  });

  /// Resolves a built or source-launched DeepSeek Harness from the vendored
  /// checkout under the current workspace.
  /// Uses `~/.agentos-harness-dsh` unless an explicit home or temporary mode
  /// is configured.
  factory DeepSeekAcpOptions.fromEnvironment({
    Map<String, String>? environment,
    Map<String, String> environmentOverrides = const {},
  }) {
    final source = environment ?? Platform.environment;
    final configured = source['DEEPSEEK_HARNESS_BIN']?.trim();
    final profile = source['DEEPSEEK_HARNESS_PROFILE']?.trim();
    final resolvedProfile = profile == null || profile.isEmpty
        ? 'acp'
        : profile;
    final configuredRoot = _normalizePath(source['DEEPSEEK_HARNESS_HOME']);
    final configuredHome =
        configuredRoot ??
        _normalizePath(source['DSH_HOME']) ??
        _normalizePath(environmentOverrides['DSH_HOME']);
    final root = _findVendoredRoot(configuredRoot);
    final builtBin = root == null ? null : _findBuiltBin(root);
    final node = source['NODE_BIN']?.trim();
    final argsOverride = _parseArguments(source['DEEPSEEK_HARNESS_ARGS']);

    late final String executable;
    late final List<String> arguments;
    if (configured != null && configured.isNotEmpty) {
      executable = configured;
      arguments = argsOverride ?? <String>['--profile', resolvedProfile];
    } else if (builtBin != null && File(builtBin).existsSync()) {
      executable = node == null || node.isEmpty
          ? _findCompatibleNode(source) ?? 'node'
          : node;
      arguments =
          argsOverride ?? <String>[builtBin, '--profile', resolvedProfile];
    } else if (root != null) {
      executable = source['PNPM_BIN']?.trim().isNotEmpty == true
          ? source['PNPM_BIN']!.trim()
          : 'pnpm';
      arguments =
          argsOverride ??
          <String>['--dir', root, 'dsh', '--profile', resolvedProfile];
    } else {
      executable = source['DEEPSEEK_HARNESS_COMMAND']?.trim().isNotEmpty == true
          ? source['DEEPSEEK_HARNESS_COMMAND']!.trim()
          : 'dsh';
      arguments = argsOverride ?? <String>['--profile', resolvedProfile];
    }

    final timeoutMs = int.tryParse(source['DEEPSEEK_HARNESS_TIMEOUT_MS'] ?? '');
    final ephemeral = _parseBool(source['DEEPSEEK_HARNESS_EPHEMERAL']) ?? false;
    return DeepSeekAcpOptions(
      executable: executable,
      arguments: arguments,
      environment: environmentOverrides,
      workingDirectory: root,
      requestTimeout: timeoutMs == null || timeoutMs <= 0
          ? const Duration(minutes: 2)
          : Duration(milliseconds: timeoutMs),
      ephemeralHome: ephemeral,
      homeDirectory:
          configuredHome ?? (ephemeral ? null : _harnessDeepSeekHome(source)),
    );
  }

  String get commandDescription =>
      ([executable, ...arguments]).map(_quoteForDisplay).join(' ');
}

/// A small JSON-RPC-over-JSONL client for DeepSeek Harness's ACP profile.
///
/// ACP uses one JSON object per line on stdout/stdin. The client supports
/// normal requests, server-initiated requests, and session/update
/// notifications while keeping stdout protocol-only in the child process.
final class DeepSeekAcpClient {
  final DeepSeekAcpOptions options;
  // Queue each notification in the executor before resolving a later ACP
  // response, even when stdout delivers all frames in the same read.
  final StreamController<Map<String, Object?>> _notifications =
      StreamController<Map<String, Object?>>.broadcast(sync: true);
  final Map<int, Completer<Object?>> _pending = <int, Completer<Object?>>{};

  Process? _process;
  IOSink? _stdin;
  StreamSubscription<String>? _stdoutSubscription;
  StreamSubscription<String>? _stderrSubscription;
  Future<void>? _startFuture;
  Future<void> _writeTail = Future<void>.value();
  DeepSeekServerRequestHandler? _serverRequestHandler;
  Object? _lastProcessError;
  String? _apiKey;
  Directory? _temporaryHome;
  final Map<String, String> _environmentBindings = <String, String>{};
  int _nextRequestId = 1;
  bool _initialized = false;
  bool _imagePrompts = false;
  bool _closed = false;
  bool _processExitHandled = false;

  DeepSeekAcpClient({
    DeepSeekAcpOptions? options,
    DeepSeekServerRequestHandler? serverRequestHandler,
  }) : options = options ?? DeepSeekAcpOptions.fromEnvironment(),
       _serverRequestHandler = serverRequestHandler;

  set serverRequestHandler(DeepSeekServerRequestHandler? handler) {
    _serverRequestHandler = handler;
  }

  Stream<Map<String, Object?>> get notifications => _notifications.stream;

  bool get isStarted => _process != null && !_closed;

  bool get isInitialized => _initialized;

  bool get supportsImagePrompts => _initialized && _imagePrompts;

  /// Starts the child and completes the ACP `initialize` handshake.
  Future<void> start({
    String? apiKey,
    Map<String, String> environmentOverrides = const {},
  }) async {
    _ensureOpen();
    final normalizedApiKey =
        _normalizeSecret(apiKey) ??
        _normalizeSecret(environmentOverrides['DEEPSEEK_API_KEY']);
    if (_initialized) {
      _checkApiKey(normalizedApiKey);
      _checkEnvironmentBindings(environmentOverrides);
      return;
    }
    final inFlight = _startFuture;
    if (inFlight != null) {
      await inFlight;
      _checkApiKey(normalizedApiKey);
      _checkEnvironmentBindings(environmentOverrides);
      return;
    }

    final operation = _startInternal(normalizedApiKey, environmentOverrides);
    _startFuture = operation;
    try {
      await operation;
    } finally {
      if (identical(_startFuture, operation)) _startFuture = null;
    }
  }

  Future<Object?> request(
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
  ]) async {
    await start();
    return _requestInternal(method, params);
  }

  Future<void> notify(
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
  ]) async {
    await start();
    await _write(<String, Object?>{
      'jsonrpc': '2.0',
      'method': method,
      if (params.isNotEmpty) 'params': params,
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _initialized = false;
    final error = const DeepSeekProtocolException(
      'DeepSeek Harness ACP client closed',
    );
    _completePendingWithError(error);
    await _stdoutSubscription?.cancel();
    await _stderrSubscription?.cancel();
    _stdoutSubscription = null;
    _stderrSubscription = null;

    final process = _process;
    _process = null;
    if (process != null) {
      await _stdin?.close();
      _stdin = null;
      if (!await _waitForExit(process, const Duration(seconds: 1))) {
        process.kill(ProcessSignal.sigterm);
        if (!await _waitForExit(process, const Duration(seconds: 1))) {
          process.kill(ProcessSignal.sigkill);
          await _waitForExit(process, const Duration(seconds: 1));
        }
      }
    }
    await _removeTemporaryHome();
    await _notifications.close();
  }

  Future<void> _startInternal(
    String? apiKey,
    Map<String, String> environmentOverrides,
  ) async {
    _lastProcessError = null;
    _processExitHandled = false;

    final processEnvironment = <String, String>{
      ...options.environment,
      ...environmentOverrides,
    };
    final home = await _resolveHomeDirectory(processEnvironment);
    if (_closed) {
      await _removeTemporaryHome();
      _ensureOpen();
    }
    if (home != null) processEnvironment['DSH_HOME'] = home.path;
    if (apiKey != null) processEnvironment['DEEPSEEK_API_KEY'] = apiKey;
    // The ACP provider requires a credential reference even when a local
    // OpenAI-compatible gateway deliberately accepts unauthenticated calls.
    // Keep this fallback scoped to loopback endpoints and never override an
    // explicit key; remote DeepSeek endpoints still fail with the actionable
    // missing-key message when no credential is configured.
    if (_normalizeSecret(processEnvironment['DEEPSEEK_API_KEY']) == null &&
        _isLoopbackEndpoint(processEnvironment['DEEPSEEK_BASE_URL'])) {
      processEnvironment['DEEPSEEK_API_KEY'] = 'sk-local-agentos';
    }
    _apiKey =
        apiKey ??
        (processEnvironment.containsKey('DEEPSEEK_API_KEY')
            ? _normalizeSecret(processEnvironment['DEEPSEEK_API_KEY'])
            : _normalizeSecret(Platform.environment['DEEPSEEK_API_KEY']));
    _environmentBindings['DEEPSEEK_BASE_URL'] =
        processEnvironment.containsKey('DEEPSEEK_BASE_URL')
        ? processEnvironment['DEEPSEEK_BASE_URL']!
        : Platform.environment['DEEPSEEK_BASE_URL'] ?? '';

    final nodeVersion = _nodeVersion(options.executable);
    if (_looksLikeNode(options.executable) &&
        nodeVersion != null &&
        !_isSupportedNodeVersion(nodeVersion)) {
      throw DeepSeekProtocolException(
        'DeepSeek Harness requires Node.js 22.19+ or 24+; found '
        'v${nodeVersion.major}.${nodeVersion.minor}. Set NODE_BIN to a '
        'compatible Node executable.',
      );
    }

    Process process;
    try {
      process = await Process.start(
        options.executable,
        options.arguments,
        environment: processEnvironment,
        includeParentEnvironment:
            processEnvironment['AGENTOS_HARNESS_CLOUD_NATIVE'] != '1',
        workingDirectory: options.workingDirectory,
      );
    } catch (error, stackTrace) {
      throw DeepSeekProtocolException(
        'Unable to start DeepSeek Harness ACP '
        '(${options.commandDescription}): $error',
        cause: error,
        stackTrace: stackTrace,
      );
    }

    if (_closed) {
      process.kill();
      await _waitForExit(process, const Duration(seconds: 1));
      _ensureOpen();
    }
    _process = process;
    _stdin = process.stdin;
    _stdoutSubscription = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_handleLine, onDone: _handleProcessOutputClosed);
    _stderrSubscription = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          // Keep only a small diagnostic tail; never surface secrets in a
          // protocol error by copying the complete stderr stream.
          _lastProcessError = line;
        });
    unawaited(
      process.exitCode.then<void>((code) {
        _handleProcessExit(code);
      }),
    );

    try {
      final result = _asObjectMap(
        await _requestInternal('initialize', <String, Object?>{
          'protocolVersion': 1,
          'clientCapabilities': <String, Object?>{},
        }),
      );
      final protocolVersion = result['protocolVersion'];
      if (protocolVersion is! num || protocolVersion.toInt() != 1) {
        throw DeepSeekProtocolException(
          'DeepSeek Harness ACP returned unsupported protocolVersion: '
          '$protocolVersion',
        );
      }
      final capabilities = _asObjectMap(result['agentCapabilities']);
      _imagePrompts =
          _asObjectMap(capabilities['promptCapabilities'])['image'] == true;
      _initialized = true;
    } catch (error, stackTrace) {
      await close();
      if (error is DeepSeekProtocolException) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      Error.throwWithStackTrace(
        DeepSeekProtocolException(
          'DeepSeek Harness ACP initialization failed: $error',
          cause: error,
          stackTrace: stackTrace,
        ),
        stackTrace,
      );
    }
  }

  Future<Object?> _requestInternal(
    String method,
    Map<String, Object?> params,
  ) async {
    _ensureOpen();
    if (_process == null) {
      throw const DeepSeekProtocolException(
        'DeepSeek Harness ACP process has not been started',
      );
    }
    final id = _nextRequestId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    try {
      await _write(<String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        if (params.isNotEmpty) 'params': params,
      });
      try {
        return await completer.future.timeout(options.requestTimeout);
      } on TimeoutException catch (error, stackTrace) {
        throw DeepSeekProtocolException(
          'Timed out waiting for DeepSeek Harness ACP response to $method',
          cause: error,
          stackTrace: stackTrace,
        );
      }
    } finally {
      _pending.remove(id);
    }
  }

  Future<void> _write(Map<String, Object?> message) {
    final operation = _writeTail.then<void>((_) async {
      final stdin = _stdin;
      if (stdin == null || _closed) {
        throw const DeepSeekProtocolException(
          'DeepSeek Harness ACP stdin is not available',
        );
      }
      stdin.writeln(jsonEncode(message));
      await stdin.flush();
    });
    _writeTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return operation;
  }

  void _handleLine(String line) {
    if (line.trim().isEmpty || _closed) return;
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } catch (error, stackTrace) {
      _failProcess(
        DeepSeekProtocolException(
          'DeepSeek Harness ACP returned invalid JSON: $line',
          cause: error,
          stackTrace: stackTrace,
        ),
      );
      return;
    }
    if (decoded is! Map) {
      _failProcess(
        const DeepSeekProtocolException(
          'DeepSeek Harness ACP returned a non-object JSON message',
        ),
      );
      return;
    }
    final message = _asObjectMap(decoded);
    final method = message['method'];
    if (method is String) {
      final id = message['id'];
      final params = _asObjectMap(message['params']);
      final requestId = message.containsKey('id') && _isJsonRpcRequestId(id)
          ? id
          : null;
      if (requestId != null) {
        unawaited(_handleServerRequest(requestId, method, params));
      } else if (!_notifications.isClosed) {
        _notifications.add(message);
      }
      return;
    }

    final id = _asInt(message['id']);
    if (id == null) return;
    final completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return;
    final error = message['error'];
    if (error is Map) {
      final errorMap = _asObjectMap(error);
      completer.completeError(
        DeepSeekProtocolException(
          'DeepSeek Harness ACP request failed: '
          '${errorMap['message'] ?? 'unknown error'}',
          code: _asInt(errorMap['code']),
          data: errorMap['data'],
        ),
      );
      return;
    }
    completer.complete(message['result']);
  }

  Future<void> _handleServerRequest(
    Object id,
    String method,
    Map<String, Object?> params,
  ) async {
    try {
      final handler = _serverRequestHandler;
      if (handler == null) {
        throw DeepSeekProtocolException(
          'No handler is registered for DeepSeek Harness ACP request $method',
        );
      }
      final result = await handler(method, params);
      await _write(<String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'result': result,
      });
    } catch (error) {
      await _write(<String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'error': <String, Object?>{'code': -32000, 'message': error.toString()},
      });
    }
  }

  void _handleProcessOutputClosed() {
    if (_closed || _processExitHandled) return;
    final detail = _lastProcessError;
    _failProcess(
      DeepSeekProtocolException(
        'DeepSeek Harness ACP stdout closed unexpectedly'
        '${detail == null ? '' : ': $detail'}',
      ),
    );
  }

  void _handleProcessExit(int code) {
    if (_closed || _processExitHandled) return;
    _processExitHandled = true;
    final detail = _lastProcessError;
    _failProcess(
      DeepSeekProtocolException(
        'DeepSeek Harness ACP exited with code $code'
        '${detail == null ? '' : ': $detail'}',
        cause: detail,
      ),
    );
  }

  void _failProcess(Object error) {
    if (_closed) return;
    _initialized = false;
    _completePendingWithError(error);
    unawaited(_closeAfterFailure());
  }

  Future<void> _closeAfterFailure() async {
    try {
      await close();
    } catch (_) {
      // The original protocol/process error is more useful to the caller than
      // a best-effort shutdown failure.
    }
  }

  void _completePendingWithError(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
  }

  Future<Directory?> _resolveHomeDirectory(
    Map<String, String> processEnvironment,
  ) async {
    final explicit = options.homeDirectory?.trim();
    if (explicit != null && explicit.isNotEmpty) {
      return Directory(explicit);
    }
    final configured =
        _normalizePath(processEnvironment['DSH_HOME']) ??
        _normalizePath(Platform.environment['DSH_HOME']);
    if (configured != null) return Directory(configured);
    if (!options.ephemeralHome) return null;
    final temporary = await Directory.systemTemp.createTemp('agentos-dsh-');
    _temporaryHome = temporary;
    return temporary;
  }

  Future<void> _removeTemporaryHome() async {
    final temporaryHome = _temporaryHome;
    _temporaryHome = null;
    if (temporaryHome == null) return;
    try {
      if (temporaryHome.existsSync()) {
        await temporaryHome.delete(recursive: true);
      }
    } on FileSystemException {
      // Ephemeral state is best-effort cleanup and must not mask shutdown.
    }
  }

  void _checkApiKey(String? apiKey) {
    if (apiKey != null && apiKey != _apiKey) {
      throw const DeepSeekProtocolException(
        'A DeepSeek Harness ACP process cannot switch API keys at runtime; '
        'create a new client instead',
      );
    }
  }

  void _checkEnvironmentBindings(Map<String, String> overrides) {
    final requested = overrides['DEEPSEEK_BASE_URL'];
    if (requested == null) return;
    final active = _environmentBindings['DEEPSEEK_BASE_URL'] ?? '';
    if (requested != active) {
      throw const DeepSeekProtocolException(
        'A DeepSeek Harness ACP process cannot switch DEEPSEEK_BASE_URL '
        'at runtime; create a new client instead',
      );
    }
  }

  void _ensureOpen() {
    if (_closed) {
      throw const DeepSeekProtocolException(
        'DeepSeek Harness ACP client is closed',
      );
    }
  }

  static Future<bool> _waitForExit(Process process, Duration timeout) async {
    try {
      await process.exitCode.timeout(timeout);
      return true;
    } on TimeoutException {
      return false;
    }
  }

  static String? _normalizeSecret(String? value) {
    final normalized = value?.trim();
    return normalized == null || normalized.isEmpty ? null : normalized;
  }
}

final class DeepSeekProtocolException implements Exception {
  final String message;
  final int? code;
  final Object? data;
  final Object? cause;
  final StackTrace? stackTrace;

  const DeepSeekProtocolException(
    this.message, {
    this.code,
    this.data,
    this.cause,
    this.stackTrace,
  });

  @override
  String toString() => 'DeepSeekProtocolException: $message';
}

String _harnessDeepSeekHome(Map<String, String> environment) {
  final homeVariable = Platform.isWindows ? 'USERPROFILE' : 'HOME';
  final userDirectory = _normalizePath(
    environment[homeVariable] ?? Platform.environment[homeVariable],
  );
  if (userDirectory == null || !path.isAbsolute(userDirectory)) {
    throw StateError(
      'Cannot locate the user directory for Harness DeepSeek. '
      'Set DSH_HOME to a directory.',
    );
  }
  return path.join(userDirectory, '.agentos-harness-dsh');
}

String? _findVendoredRoot(String? configuredRoot) {
  if (configuredRoot != null && _looksLikeDeepSeekRoot(configuredRoot)) {
    return path.normalize(configuredRoot);
  }
  var directory = Directory.current.absolute;
  for (var index = 0; index < 4; index++) {
    final candidate = path.join(directory.path, 'vendor', 'deepseek-harness');
    if (Directory(candidate).existsSync()) return candidate;
    final parent = directory.parent;
    if (parent.path == directory.path) break;
    directory = parent;
  }
  return null;
}

bool _looksLikeDeepSeekRoot(String root) {
  return File(path.join(root, 'apps', 'cli', 'lib', 'bin.js')).existsSync() ||
      File(path.join(root, 'lib', 'bin.js')).existsSync() ||
      File(
        path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js'),
      ).existsSync();
}

String? _findBuiltBin(String root) {
  for (final candidate in <String>[
    path.join(root, 'apps', 'cli', 'lib', 'bin.js'),
    path.join(root, 'lib', 'bin.js'),
    path.join(root, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js'),
  ]) {
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}

List<String>? _parseArguments(String? value) {
  final raw = value?.trim();
  if (raw == null || raw.isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List && decoded.every((item) => item is String)) {
      return decoded.cast<String>();
    }
  } catch (_) {
    // Fall through to a conservative whitespace parser for shell-free envs.
  }
  return raw.split(RegExp(r'\s+'));
}

bool? _parseBool(String? value) {
  switch (value?.trim().toLowerCase()) {
    case '1':
    case 'true':
    case 'yes':
      return true;
    case '0':
    case 'false':
    case 'no':
      return false;
    default:
      return null;
  }
}

String? _normalizePath(String? value) {
  final normalized = value?.trim();
  return normalized == null || normalized.isEmpty ? null : normalized;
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

bool _isJsonRpcRequestId(Object? value) =>
    value is String || (value is num && value.isFinite);

bool _isLoopbackEndpoint(String? value) {
  final uri = Uri.tryParse(value?.trim() ?? '');
  final host = uri?.host.toLowerCase();
  return host == 'localhost' ||
      host == '127.0.0.1' ||
      host == '::1' ||
      host == '[::1]';
}

String _quoteForDisplay(String value) {
  if (value.contains(RegExp(r'''[\s"']'''))) return '"$value"';
  return value;
}

/// DeepSeek Harness publishes an explicit Node engine range. A bare `node`
/// command is not reliable for desktop launches because macOS installations
/// commonly have an older `/usr/local/bin/node` before a newer Homebrew or
/// version-manager installation on PATH. Prefer the first compatible binary
/// while still honoring an explicit `NODE_BIN` override.
String? _findCompatibleNode(Map<String, String> source) {
  final pathValue = source['PATH'] ?? Platform.environment['PATH'] ?? '';
  final separator = Platform.isWindows ? ';' : ':';
  final candidates = <String>['node'];
  for (final directory in pathValue.split(separator)) {
    final trimmed = directory.trim();
    if (trimmed.isEmpty) continue;
    candidates.add(
      path.join(trimmed, Platform.isWindows ? 'node.exe' : 'node'),
    );
  }
  // GUI-launched processes often receive a minimal PATH. Include the common
  // system installation locations so a compatible Homebrew/Windows install
  // can still be selected without requiring a terminal-launched server.
  candidates.addAll(
    Platform.isMacOS
        ? const <String>['/opt/homebrew/bin/node', '/usr/local/bin/node']
        : Platform.isWindows
        ? const <String>[
            r'C:\Program Files\nodejs\node.exe',
            r'C:\Program Files (x86)\nodejs\node.exe',
          ]
        : const <String>['/usr/local/bin/node', '/usr/bin/node'],
  );

  final seen = <String>{};
  for (final candidate in candidates) {
    if (!seen.add(candidate)) continue;
    final version = _nodeVersion(candidate);
    if (version != null && _isSupportedNodeVersion(version)) return candidate;
  }
  return null;
}

({int major, int minor})? _nodeVersion(String executable) {
  try {
    final result = Process.runSync(executable, const ['--version']);
    if (result.exitCode != 0) return null;
    final match = RegExp(
      r'^v(\d+)\.(\d+)',
    ).firstMatch(result.stdout.toString().trim());
    if (match == null) return null;
    return (
      major: int.parse(match.group(1)!),
      minor: int.parse(match.group(2)!),
    );
  } catch (_) {
    return null;
  }
}

bool _isSupportedNodeVersion(({int major, int minor}) version) {
  // @deepseek-ai/dsh declares ^22.19.0 || >=24.0.0. Node 23 is outside
  // that range and is intentionally rejected here as well.
  return (version.major == 22 && version.minor >= 19) || version.major >= 24;
}

bool _looksLikeNode(String executable) {
  final name = path.basename(executable).toLowerCase();
  return name == 'node' || name == 'node.exe';
}
