import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

import 'codex_process_retention.dart';

/// Runtime options for the Responses-to-Chat relay used by Codex.
///
/// The relay is intentionally configured through process arguments and
/// environment variables rather than `.codex` files. [baseUrl] may point at
/// an already running relay; otherwise [CodexRelaySupervisor] starts the
/// vendored (or configured) binary on demand.
final class CodexRelayOptions {
  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final String bind;
  final int port;
  final String? baseUrl;
  final String? upstreamBaseUrl;
  final String? apiKey;
  final bool autoStart;
  final Duration startupTimeout;
  final Duration readinessPollInterval;

  CodexRelayOptions({
    required this.executable,
    this.arguments = const <String>[],
    Map<String, String> environment = const <String, String>{},
    this.bind = '127.0.0.1',
    this.port = 0,
    this.baseUrl,
    this.upstreamBaseUrl,
    this.apiKey,
    this.autoStart = true,
    this.startupTimeout = const Duration(seconds: 15),
    this.readinessPollInterval = const Duration(milliseconds: 50),
  }) : environment = Map.unmodifiable(environment) {
    if (port < 0 || port > 65535) {
      throw ArgumentError.value(port, 'port', 'must be in the range 0..65535');
    }
    if (startupTimeout <= Duration.zero) {
      throw ArgumentError.value(
        startupTimeout,
        'startupTimeout',
        'must be greater than zero',
      );
    }
    if (readinessPollInterval <= Duration.zero) {
      throw ArgumentError.value(
        readinessPollInterval,
        'readinessPollInterval',
        'must be greater than zero',
      );
    }
  }

  /// Builds relay options from the current process environment.
  ///
  /// [defaultUpstreamBaseUrl] and [defaultApiKey] are useful for the Harness
  /// server: request-level LLM configs still win, while these values provide
  /// a process-level fallback when a request omits them.
  factory CodexRelayOptions.fromEnvironment({
    Map<String, String>? environment,
    Map<String, String> environmentOverrides = const <String, String>{},
    String? defaultUpstreamBaseUrl,
    String? defaultApiKey,
  }) {
    final source = environment ?? Platform.environment;
    final configured = _nonEmpty(source['CODEX_RELAY_BIN']);
    final executable = configured ?? _findVendoredExecutable() ?? 'codex-relay';
    final configuredPort = int.tryParse(source['CODEX_RELAY_PORT'] ?? '');
    final autoStart = _readBool(source['CODEX_RELAY_AUTO_START']) ?? true;
    final startupTimeoutMs = int.tryParse(
      source['CODEX_RELAY_STARTUP_TIMEOUT_MS'] ?? '',
    );
    final pollIntervalMs = int.tryParse(
      source['CODEX_RELAY_READINESS_POLL_MS'] ?? '',
    );
    // These options are consumed by the vendored relay itself. Preserve them
    // when the Harness auto-starts that child; passing only the bind/upstream
    // values silently drops model aliases and response-shaping quirks.
    final relayEnvironment = <String, String>{...environmentOverrides};
    for (final key in const <String>[
      'CODEX_RELAY_MODEL_MAP',
      'CODEX_RELAY_TOOL_DENYLIST',
      'CODEX_RELAY_DISABLE_QUIRKS',
      'CODEX_RELAY_UPSTREAM_EXTRA_PARAMS',
      'CODEX_RELAY_DROP_PARAMS',
    ]) {
      final value = _nonEmpty(source[key]);
      if (value != null) relayEnvironment[key] = value;
    }
    return CodexRelayOptions(
      executable: executable,
      environment: relayEnvironment,
      bind: _nonEmpty(source['CODEX_RELAY_BIND']) ?? '127.0.0.1',
      port: configuredPort == null || configuredPort < 0 ? 0 : configuredPort,
      baseUrl:
          _nonEmpty(source['CODEX_RELAY_BASE_URL']) ??
          _nonEmpty(source['CODEX_RELAY_URL']),
      upstreamBaseUrl:
          _nonEmpty(source['CODEX_RELAY_UPSTREAM']) ??
          _nonEmpty(defaultUpstreamBaseUrl),
      apiKey:
          _nonEmpty(source['CODEX_RELAY_API_KEY']) ?? _nonEmpty(defaultApiKey),
      autoStart: autoStart,
      startupTimeout: startupTimeoutMs == null || startupTimeoutMs <= 0
          ? const Duration(seconds: 15)
          : Duration(milliseconds: startupTimeoutMs),
      readinessPollInterval: pollIntervalMs == null || pollIntervalMs <= 0
          ? const Duration(milliseconds: 50)
          : Duration(milliseconds: pollIntervalMs),
    );
  }

  String get commandDescription =>
      ([executable, ...arguments]).map(_quoteForDisplay).join(' ');
}

/// A relay URL remains routable for the lifetime of a model invocation.
final class CodexRelayLease {
  final String baseUrl;
  final Object? generation;
  void Function()? _release;

  CodexRelayLease._(this.baseUrl, [this.generation, this._release]);

  bool get isManaged => generation != null;

  void release() {
    _release?.call();
    _release = null;
  }
}

/// The stock relay authenticates with one upstream and credential per process.
final class CodexRelaySupervisor {
  final CodexRelayOptions options;
  final CodexProcessRetention retention;
  final _bindings = <String, _RelayBinding>{};
  final _retiring = <_RelayBinding>{};
  bool _closed = false;
  Future<void>? _closing;

  CodexRelaySupervisor({
    CodexRelayOptions? options,
    CodexProcessRetention? retention,
  }) : options = options ?? CodexRelayOptions.fromEnvironment(),
       retention = retention ?? CodexProcessRetention.fromEnvironment();

  /// Compatibility API for callers that keep the returned URL until close().
  /// Turn-scoped callers should use acquire() and release the lease.
  Future<String> resolveResponsesBaseUrl({
    String? upstreamBaseUrl,
    String? apiKey,
    String? explicitBaseUrl,
  }) async {
    final lease = await acquire(
      upstreamBaseUrl: upstreamBaseUrl,
      apiKey: apiKey,
      explicitBaseUrl: explicitBaseUrl,
      keepUntilClose: true,
    );
    lease.release();
    return lease.baseUrl;
  }

  Future<CodexRelayLease> acquire({
    String? upstreamBaseUrl,
    String? apiKey,
    String? explicitBaseUrl,
    bool keepUntilClose = false,
  }) async {
    _ensureOpen();
    final explicit = _nonEmpty(explicitBaseUrl) ?? _nonEmpty(options.baseUrl);
    if (explicit != null) {
      return CodexRelayLease._(_normalizeHttpBaseUrl(explicit));
    }
    final upstream =
        _nonEmpty(upstreamBaseUrl) ?? _nonEmpty(options.upstreamBaseUrl);
    if (upstream == null) return CodexRelayLease._('');
    if (!options.autoStart) {
      throw const CodexRelayException(
        'Codex relay auto-start is disabled and no CODEX_RELAY_BASE_URL was configured',
      );
    }
    final url = _normalizeHttpBaseUrl(upstream);
    final defaultUpstream = _nonEmpty(options.upstreamBaseUrl);
    final useDefaultKey =
        defaultUpstream == null ||
        url == _normalizeHttpBaseUrl(defaultUpstream);
    final key =
        _nonEmpty(apiKey) ??
        (useDefaultKey ? _nonEmpty(options.apiKey) : null) ??
        '';
    final id = _bindingKey(url, key);
    final binding = _bindings[id];
    if (binding?.child?.isRunning == false) {
      await _retire(id, binding!);
      return acquire(
        upstreamBaseUrl: url,
        apiKey: key,
        keepUntilClose: keepUntilClose,
      );
    }
    final entry =
        binding ??
        _bindings.putIfAbsent(id, () {
          final useConfiguredPort = _bindings.isEmpty && _retiring.isEmpty;
          return _RelayBinding(_start(url, key, useConfiguredPort));
        });
    retention.activate(entry);
    entry.users++;
    try {
      final child = await entry.start;
      _ensureOpen();
      if (keepUntilClose) entry.pinned = true;
      return CodexRelayLease._(child.responsesBaseUrl, entry.generation, () {
        entry.users--;
        if (!entry.pinned &&
            entry.users == 0 &&
            identical(_bindings[id], entry)) {
          retention.release(entry, () => _retire(id, entry));
        }
      });
    } catch (_) {
      entry.users--;
      if (identical(_bindings[id], entry)) _bindings.remove(id);
      rethrow;
    }
  }

  Future<void> _retire(String id, _RelayBinding entry) async {
    retention.activate(entry);
    if (identical(_bindings[id], entry)) _bindings.remove(id);
    _retiring.add(entry);
    try {
      _CodexRelayProcess child;
      try {
        child = await entry.start;
      } catch (_) {
        // Startup already cleans up its child and reports the failure to acquire().
        return;
      }
      await child.close();
    } finally {
      _retiring.remove(entry);
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    final entries = _bindings.entries.toList();
    await Future.wait(entries.map((e) => _retire(e.key, e.value)));
    await retention.waitForClosing();
  }

  // Keep ports reserved in this isolate until the child binds them. The OS
  // can otherwise hand a just-released ephemeral port to another starting relay.
  static final _startingPorts = <int>{};

  Future<_CodexRelayProcess> _start(
    String upstream,
    String apiKey,
    bool useConfiguredPort,
  ) async {
    final address = InternetAddress.tryParse(options.bind);
    if (address == null) {
      throw CodexRelayException(
        'CODEX_RELAY_BIND must be an IP address, got ${options.bind}',
      );
    }
    final port = await _allocatePort(
      address,
      useConfiguredPort ? options.port : 0,
    );
    try {
      return await _startOnPort(upstream, apiKey, port);
    } finally {
      _startingPorts.remove(port);
    }
  }

  Future<_CodexRelayProcess> _startOnPort(
    String upstream,
    String apiKey,
    int port,
  ) async {
    final processEnvironment = <String, String>{
      ...options.environment,
      'CODEX_RELAY_BIND': options.bind,
      'CODEX_RELAY_PORT': '$port',
      'CODEX_RELAY_UPSTREAM': upstream,
      'CODEX_RELAY_API_KEY': apiKey,
    };

    Process process;
    try {
      process = await Process.start(
        options.executable,
        options.arguments,
        environment: processEnvironment,
        includeParentEnvironment:
            processEnvironment['AGENTOS_HARNESS_CLOUD_NATIVE'] != '1',
      );
    } catch (error, stackTrace) {
      throw CodexRelayException(
        'Unable to start Codex relay (${options.commandDescription}): $error',
        cause: error,
        stackTrace: stackTrace,
      );
    }

    final relay = _CodexRelayProcess(
      process: process,
      responsesBaseUrl: _responsesBaseUrl(options.bind, port),
    );
    try {
      await relay.waitUntilReady(
        bind: options.bind,
        port: port,
        timeout: options.startupTimeout,
        pollInterval: options.readinessPollInterval,
      );
      return relay;
    } catch (error, stackTrace) {
      await relay.close();
      if (error is CodexRelayException) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      throw CodexRelayException(
        'Codex relay did not become ready: $error',
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<int> _allocatePort(InternetAddress address, int preferred) async {
    final collisions = <ServerSocket>[];
    try {
      while (true) {
        final socket = await ServerSocket.bind(address, preferred);
        final port = socket.port;
        if (_startingPorts.add(port)) {
          await socket.close();
          return port;
        }
        collisions.add(socket);
        if (preferred != 0) {
          throw const CodexRelayException(
            'Configured relay port is already in use',
          );
        }
      }
    } finally {
      await Future.wait(collisions.map((socket) => socket.close()));
    }
  }

  void _ensureOpen() {
    if (_closed) throw StateError('Codex relay supervisor is closed');
  }
}

final class CodexRelayException implements Exception {
  final String message;
  final Object? cause;
  final StackTrace? stackTrace;

  const CodexRelayException(this.message, {this.cause, this.stackTrace});

  @override
  String toString() => 'CodexRelayException: $message';
}

final class _RelayBinding {
  final Object generation = Object();
  late final Future<_CodexRelayProcess> start;
  _CodexRelayProcess? child;
  int users = 0;
  bool pinned = false;

  _RelayBinding(Future<_CodexRelayProcess> starting) {
    start = starting.then((process) => child = process);
  }
}

final class _CodexRelayProcess {
  final Process process;
  final String responsesBaseUrl;
  final List<String> _logs = <String>[];
  late final StreamSubscription<String> _stdoutSubscription;
  late final StreamSubscription<String> _stderrSubscription;
  bool _running = true;
  bool _closed = false;

  _CodexRelayProcess({required this.process, required this.responsesBaseUrl}) {
    _stdoutSubscription = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_recordLog);
    _stderrSubscription = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_recordLog);
    unawaited(
      process.exitCode.then<void>((_) {
        _running = false;
      }),
    );
  }

  bool get isRunning => _running && !_closed;

  Future<void> waitUntilReady({
    required String bind,
    required int port,
    required Duration timeout,
    required Duration pollInterval,
  }) async {
    final address = InternetAddress.tryParse(bind);
    if (address == null) {
      throw CodexRelayException('Invalid relay bind address: $bind');
    }
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (!_running) {
        throw CodexRelayException(
          'Codex relay exited before becoming ready${_logSuffix()}',
        );
      }
      Socket? socket;
      try {
        socket = await Socket.connect(
          address,
          port,
          timeout: _remaining(deadline),
        );
        return;
      } on Object {
        // The listener may need a few scheduling turns after the child starts.
      } finally {
        socket?.destroy();
      }
      await Future<void>.delayed(pollInterval);
    }
    throw CodexRelayException(
      'Timed out waiting for Codex relay at $responsesBaseUrl${_logSuffix()}',
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _stdoutSubscription.cancel();
    await _stderrSubscription.cancel();
    if (_running) {
      process.kill(ProcessSignal.sigterm);
      try {
        await process.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        try {
          await process.exitCode.timeout(const Duration(seconds: 1));
        } on TimeoutException {
          // The OS will reap the process eventually; do not block Harness
          // shutdown indefinitely on a broken child.
        }
      }
    }
    _running = false;
  }

  void _recordLog(String line) {
    if (line.trim().isEmpty) return;
    if (_logs.length == 20) _logs.removeAt(0);
    _logs.add(line);
  }

  String _logSuffix() =>
      _logs.isEmpty ? '' : '; last logs: ${_logs.join(' | ')}';
}

Duration _remaining(DateTime deadline) {
  final remaining = deadline.difference(DateTime.now());
  return remaining <= Duration.zero
      ? const Duration(milliseconds: 1)
      : remaining;
}

String _responsesBaseUrl(String bind, int port) {
  final clientHost = switch (bind) {
    '0.0.0.0' => '127.0.0.1',
    '::' => '::1',
    _ => bind,
  };
  return Uri(
    scheme: 'http',
    host: clientHost,
    port: port,
    path: '/v1',
  ).toString();
}

String _normalizeHttpBaseUrl(String raw) {
  final value = raw.trim();
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty) {
    throw CodexRelayException(
      'Relay/upstream URL must be an absolute URL: $raw',
    );
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    throw CodexRelayException(
      'Relay/upstream URL must use http or https: $raw',
    );
  }
  if (uri.query.isNotEmpty || uri.fragment.isNotEmpty) {
    throw CodexRelayException(
      'Relay/upstream URL must not contain a query or fragment: $raw',
    );
  }
  return uri
      .replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''))
      .toString();
}

String _bindingKey(String upstream, String? apiKey) {
  final material = '$upstream\u0000${apiKey ?? ''}';
  return sha256.convert(utf8.encode(material)).toString();
}

String? _nonEmpty(String? value) {
  final normalized = value?.trim();
  return normalized == null || normalized.isEmpty ? null : normalized;
}

bool? _readBool(String? value) {
  switch (value?.trim().toLowerCase()) {
    case '1':
    case 'true':
    case 'yes':
    case 'on':
      return true;
    case '0':
    case 'false':
    case 'no':
    case 'off':
      return false;
  }
  return null;
}

String? _findVendoredExecutable() {
  var directory = Directory.current.absolute;
  for (var depth = 0; depth < 6; depth++) {
    final root = directory.path;
    final candidates = <String>[
      path.join(
        root,
        'vendor',
        'codex-relay',
        'target',
        'debug',
        'codex-relay',
      ),
      path.join(
        root,
        'vendor',
        'codex-relay',
        'target',
        'release',
        'codex-relay',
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
