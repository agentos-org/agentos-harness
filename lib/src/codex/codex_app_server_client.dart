import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

/// Handles a JSON-RPC request sent by the Codex app-server.
///
/// The handler returns the JSON-serializable result that should be sent back
/// to Codex. Throwing produces a JSON-RPC error response.
typedef CodexServerRequestHandler = Future<Object?> Function(
  String method,
  Map<String, Object?> params,
);

/// Runtime options for the Codex app-server child process.
final class CodexAppServerOptions {
  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final String? workingDirectory;
  final Duration requestTimeout;
  final bool createCodexHome;

  const CodexAppServerOptions({
    required this.executable,
    this.arguments = const ['--listen', 'stdio://'],
    this.environment = const {},
    this.workingDirectory,
    this.requestTimeout = const Duration(minutes: 2),
    this.createCodexHome = false,
  });

  /// Builds options from the current process environment.
  ///
  /// `CODEX_APP_SERVER_BIN` may point at a built `codex-app-server` binary.
  /// When it is absent, a binary built in the vendored Codex checkout is used
  /// if present, followed by the executable available on `PATH`.
  /// `HARNESS_CODEX_HOME` overrides the default `~/.agentos-harness-codex`.
  /// A caller may supply an explicit `CODEX_HOME` for an existing session.
  factory CodexAppServerOptions.fromEnvironment({
    Map<String, String>? environment,
    Map<String, String> environmentOverrides = const {},
  }) {
    final source = environment ?? Platform.environment;
    final configured = source['CODEX_APP_SERVER_BIN']?.trim();
    final executable = configured == null || configured.isEmpty
        ? _findVendoredExecutable() ?? 'codex-app-server'
        : configured;
    final timeoutMs = int.tryParse(source['CODEX_APP_SERVER_TIMEOUT_MS'] ?? '');
    final explicitHome = environmentOverrides['CODEX_HOME'];
    final useHarnessHome = explicitHome == null || explicitHome.trim().isEmpty;
    return CodexAppServerOptions(
      executable: executable,
      environment: {
        ...environmentOverrides,
        if (useHarnessHome) 'CODEX_HOME': _harnessCodexHome(source),
      },
      requestTimeout: timeoutMs == null || timeoutMs <= 0
          ? const Duration(minutes: 2)
          : Duration(milliseconds: timeoutMs),
      createCodexHome: useHarnessHome,
    );
  }

  static String _harnessCodexHome(Map<String, String> environment) {
    final configured = environment['HARNESS_CODEX_HOME']?.trim();
    if (configured != null && configured.isNotEmpty) {
      return path.absolute(configured);
    }
    final homeVariable = Platform.isWindows ? 'USERPROFILE' : 'HOME';
    final userDirectory =
        (environment[homeVariable] ?? Platform.environment[homeVariable])
            ?.trim();
    if (userDirectory == null || !path.isAbsolute(userDirectory)) {
      throw StateError(
        'Cannot locate the user directory for Harness Codex. '
        'Set HARNESS_CODEX_HOME to a directory.',
      );
    }
    return path.join(userDirectory, '.agentos-harness-codex');
  }

  String get commandDescription =>
      ([executable, ...arguments]).map(_quoteForDisplay).join(' ');
}

/// A small process-backed client for Codex's stdio app-server transport.
///
/// Codex deliberately uses newline-delimited JSON for this transport. The
/// client supports normal request/response traffic, server-initiated requests
/// (for dynamic tools and approvals), and notifications.
final class CodexAppServerClient {
  final CodexAppServerOptions options;
  final StreamController<Map<String, Object?>> _notifications =
      StreamController<Map<String, Object?>>.broadcast();
  final Map<int, Completer<Object?>> _pending = <int, Completer<Object?>>{};

  Process? _process;
  IOSink? _stdin;
  StreamSubscription<String>? _stdoutSubscription;
  StreamSubscription<String>? _stderrSubscription;
  Future<void>? _startFuture;
  Future<void> _writeTail = Future<void>.value();
  CodexServerRequestHandler? _serverRequestHandler;
  Object? _lastProcessError;
  String? _apiKey;
  int _nextRequestId = 1;
  bool _initialized = false;
  String? _codexHome;
  bool _closed = false;
  bool _processExitHandled = false;

  CodexAppServerClient({
    CodexAppServerOptions? options,
    CodexServerRequestHandler? serverRequestHandler,
  }) : options = options ?? CodexAppServerOptions.fromEnvironment(),
       _serverRequestHandler = serverRequestHandler;

  /// Receives requests initiated by Codex, such as `item/tool/call`.
  set serverRequestHandler(CodexServerRequestHandler? handler) {
    _serverRequestHandler = handler;
  }

  Stream<Map<String, Object?>> get notifications => _notifications.stream;

  /// Completes outstanding provider turns when the stdio connection is lost.
  void Function(Object error)? onDisconnect;

  bool get isStarted => _process != null && !_closed;

  bool get isInitialized => _initialized;

  /// The storage root reported by the initialized Codex app-server.
  String? get codexHome => _codexHome;

  /// Starts the child process and performs the app-server handshake.
  Future<void> start({String? apiKey}) async {
    _ensureOpen();
    final normalizedApiKey = _normalizeSecret(apiKey);
    if (_initialized) {
      _checkApiKey(normalizedApiKey);
      return;
    }
    final inFlight = _startFuture;
    if (inFlight != null) {
      await inFlight;
      _checkApiKey(normalizedApiKey);
      return;
    }

    final operation = _startInternal(normalizedApiKey);
    _startFuture = operation;
    try {
      await operation;
    } finally {
      if (identical(_startFuture, operation)) _startFuture = null;
    }
  }

  /// Sends a request after ensuring the process is initialized.
  Future<Object?> request(
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
  ]) async {
    await start();
    return _requestInternal(method, params);
  }

  /// Sends a notification after ensuring the process is initialized.
  Future<void> notify(
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
  ]) async {
    await start();
    await _write(<String, Object?>{
      'method': method,
      if (params.isNotEmpty) 'params': params,
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _initialized = false;
    final error = CodexProtocolException('Codex app-server client closed');
    _completePendingWithError(error);
    await _stdoutSubscription?.cancel();
    await _stderrSubscription?.cancel();
    _stdoutSubscription = null;
    _stderrSubscription = null;

    final process = _process;
    _process = null;
    if (process != null) {
      await _stopProcess(process);
      _stdin = null;
    }
    await _notifications.close();
  }

  Future<void> _startInternal(String? apiKey) async {
    _apiKey =
        apiKey ??
        _normalizeSecret(options.environment['CODEX_API_KEY']) ??
        _normalizeSecret(Platform.environment['CODEX_API_KEY']);
    _lastProcessError = null;
    _processExitHandled = false;
    final processEnvironment = <String, String>{
      ...options.environment,
      if (apiKey != null) 'CODEX_API_KEY': apiKey,
    };

    Process process;
    try {
      final codexHome = processEnvironment['CODEX_HOME'];
      if (options.createCodexHome && codexHome != null) {
        await Directory(codexHome).create(recursive: true);
      }
      process = await Process.start(
        options.executable,
        options.arguments,
        environment: processEnvironment,
        includeParentEnvironment:
            processEnvironment['AGENTOS_HARNESS_CLOUD_NATIVE'] != '1',
        workingDirectory: options.workingDirectory,
      );
    } catch (error, stackTrace) {
      throw CodexProtocolException(
        'Unable to start Codex app-server (${options.commandDescription}): '
        '$error',
        cause: error,
        stackTrace: stackTrace,
      );
    }

    if (_closed) {
      await _stopProcess(process);
      throw const CodexProtocolException(
        'Codex app-server client closed during startup',
      );
    }
    _process = process;
    _stdin = process.stdin;
    _stdoutSubscription = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _handleLine,
          onDone: () {
            if (identical(_process, process)) _handleProcessOutputClosed();
          },
        );
    _stderrSubscription = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((_) {});
    unawaited(
      process.exitCode.then<void>((code) {
        if (identical(_process, process)) _handleProcessExit(code);
      }),
    );

    try {
      final initialization = await _requestInternal(
        'initialize',
        <String, Object?>{
          'clientInfo': <String, Object?>{
            'name': 'agentos-harness',
            'title': 'AgentOS Harness Codex Adapter',
            'version': '0.1.0',
          },
          'capabilities': <String, Object?>{'experimentalApi': true},
        },
      );
      final home = _asObjectMap(initialization)['codexHome'];
      if (home is String && home.trim().isNotEmpty) _codexHome = home;
      await _write(<String, Object?>{'method': 'initialized'});
      _initialized = true;
    } catch (error, stackTrace) {
      await close();
      if (error is CodexProtocolException) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      Error.throwWithStackTrace(
        CodexProtocolException(
          'Codex app-server initialization failed: $error',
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
    final process = _process;
    if (process == null) {
      throw const CodexProtocolException(
        'Codex app-server process has not been started',
      );
    }
    final id = _nextRequestId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    try {
      await _write(<String, Object?>{
        'id': id,
        'method': method,
        if (params.isNotEmpty) 'params': params,
      });
      try {
        return await completer.future.timeout(options.requestTimeout);
      } on TimeoutException catch (error, stackTrace) {
        throw CodexProtocolException(
          'Timed out waiting for Codex app-server response to $method',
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
        throw const CodexProtocolException(
          'Codex app-server stdin is not available',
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
        CodexProtocolException(
          'Codex returned invalid JSON: $line',
          cause: error,
          stackTrace: stackTrace,
        ),
      );
      return;
    }
    if (decoded is! Map) {
      _failProcess(
        CodexProtocolException('Codex returned a non-object JSON message'),
      );
      return;
    }
    final message = _asObjectMap(decoded);
    final method = message['method'];
    if (method is String) {
      final id = message['id'];
      final params = _asObjectMap(message['params']);
      if (id != null) {
        unawaited(_handleServerRequest(id, method, params));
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
        CodexProtocolException(
          'Codex app-server request failed: '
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
        throw CodexProtocolException(
          'No handler is registered for Codex server request $method',
        );
      }
      final result = await handler(method, params);
      await _write(<String, Object?>{'id': id, 'result': result});
    } catch (error) {
      await _write(<String, Object?>{
        'id': id,
        'error': <String, Object?>{'code': -32000, 'message': error.toString()},
      });
    }
  }

  void _handleProcessOutputClosed() {
    if (_closed || _processExitHandled) return;
    // exitCode normally follows shortly; keep the pending request failure
    // deterministic even when a test double closes stdout first.
    _failProcess(
      CodexProtocolException('Codex app-server stdout closed unexpectedly'),
    );
  }

  void _handleProcessExit(int code) {
    if (_closed || _processExitHandled) return;
    _processExitHandled = true;
    _failProcess(
      CodexProtocolException(
        'Codex app-server exited with code $code',
        cause: _lastProcessError,
      ),
    );
  }

  void _failProcess(Object error) {
    if (_closed) return;
    _lastProcessError = error;
    _initialized = false;
    _completePendingWithError(error);
    onDisconnect?.call(error);
  }

  void _completePendingWithError(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
  }

  void _checkApiKey(String? apiKey) {
    if (apiKey != null && apiKey != _apiKey) {
      throw const CodexProtocolException(
        'A Codex app-server process cannot switch API keys at runtime; '
        'create a new client instead',
      );
    }
  }

  void _ensureOpen() {
    if (_closed) {
      throw const CodexProtocolException('Codex app-server client is closed');
    }
  }

  static Future<void> _stopProcess(Process process) async {
    const grace = Duration(seconds: 1);
    try {
      await process.stdin.close().timeout(grace);
    } on IOException {
      // The peer may already have closed the pipe.
    } on TimeoutException {
      // Continue to termination if the child stopped reading.
    }
    if (await _waitForExit(process, grace)) return;
    process.kill(ProcessSignal.sigterm);
    if (await _waitForExit(process, grace)) return;
    process.kill(ProcessSignal.sigkill);
    await process.exitCode.timeout(grace);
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

final class CodexProtocolException implements Exception {
  final String message;
  final int? code;
  final Object? data;
  final Object? cause;
  final StackTrace? stackTrace;

  const CodexProtocolException(
    this.message, {
    this.code,
    this.data,
    this.cause,
    this.stackTrace,
  });

  @override
  String toString() => 'CodexProtocolException: $message';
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

String? _findVendoredExecutable() {
  var directory = Directory.current.absolute;
  for (var depth = 0; depth < 6; depth++) {
    final root = directory.path;
    final candidates = <String>[
      path.join(
        root,
        'vendor',
        'codex',
        'codex-rs',
        'target',
        'debug',
        'codex-app-server',
      ),
      path.join(
        root,
        'vendor',
        'codex',
        'codex-rs',
        'target',
        'release',
        'codex-app-server',
      ),
      path.join(root, 'vendor', 'codex', 'target', 'debug', 'codex-app-server'),
      path.join(
        root,
        'vendor',
        'codex',
        'target',
        'release',
        'codex-app-server',
      ),
    ];
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) return candidate;
    }
    final parent = directory.parent;
    if (parent.path == directory.path) break;
    directory = parent;
  }
  return null;
}

String _quoteForDisplay(String value) {
  if (value.contains(RegExp(r'''[\s"']'''))) return '"$value"';
  return value;
}
