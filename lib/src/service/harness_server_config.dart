import 'dart:io';

/// Deployment-facing configuration for the standalone Harness HTTP service.
///
/// The service edge accepts this configuration, while the composition root is
/// responsible for deciding how the engine, storage, and model adapters are
/// constructed. Environment lookup is kept here so callers and tests do not
/// need to read [Platform.environment] throughout their business code.
final class HarnessServerConfig {
  static const defaultHost = '127.0.0.1';
  static const defaultPort = 8080;
  static const defaultStaticPrefix = '/';

  final String host;
  final int port;
  final String? staticRoot;
  final String staticPrefix;

  static String normalizeStaticPrefix(String value) =>
      _normalizeStaticPrefix(value);

  HarnessServerConfig({
    String host = defaultHost,
    int port = defaultPort,
    String? staticRoot,
    String staticPrefix = defaultStaticPrefix,
  }) : host = _nonEmpty(host) ?? defaultHost,
       port = _validatedPort(port),
       staticRoot = _optional(staticRoot),
       staticPrefix = _normalizeStaticPrefix(staticPrefix);

  /// Resolves deployment settings from explicit values, CLI arguments, and
  /// environment variables in that order.
  ///
  /// The [environment] parameter is injectable for tests. If omitted, the
  /// process environment is used. Supported CLI forms are both
  /// `--port 8080` and `--port=8080` (and the corresponding host/static
  /// options).
  factory HarnessServerConfig.fromEnvironment({
    Map<String, String>? environment,
    List<String> arguments = const <String>[],
    String? host,
    int? port,
    String? staticRoot,
    String? staticPrefix,
  }) {
    final source = environment ?? Platform.environment;
    final cli = _ServerCliOptions.parse(arguments);
    final resolvedHost =
        _nonEmpty(host) ??
        _nonEmpty(cli.host) ??
        _nonEmpty(source['HARNESS_HOST']) ??
        _nonEmpty(source['HOST']) ??
        defaultHost;
    final resolvedPort =
        port ??
        _parsePort(cli.port) ??
        _parsePort(source['HARNESS_PORT']) ??
        _parsePort(source['PORT']) ??
        defaultPort;
    final resolvedStaticRoot =
        staticRoot ??
        cli.staticRoot ??
        _optional(source['HARNESS_STATIC_ROOT']);
    final resolvedStaticPrefix =
        staticPrefix ??
        cli.staticPrefix ??
        _optional(source['HARNESS_STATIC_PREFIX']) ??
        defaultStaticPrefix;
    return HarnessServerConfig(
      host: resolvedHost,
      port: resolvedPort,
      staticRoot: resolvedStaticRoot,
      staticPrefix: resolvedStaticPrefix,
    );
  }

  @override
  String toString() =>
      'HarnessServerConfig(host: $host, port: $port, '
      'staticRoot: $staticRoot, staticPrefix: $staticPrefix)';
}

final class _ServerCliOptions {
  final String? host;
  final String? port;
  final String? staticRoot;
  final String? staticPrefix;

  const _ServerCliOptions({
    this.host,
    this.port,
    this.staticRoot,
    this.staticPrefix,
  });

  static _ServerCliOptions parse(List<String> arguments) {
    String? host;
    String? port;
    String? staticRoot;
    String? staticPrefix;

    String valueFor(String option, int index, String argument) {
      final equals = argument.indexOf('=');
      if (equals >= 0) return argument.substring(equals + 1);
      if (index + 1 >= arguments.length) {
        throw FormatException('$option requires a value');
      }
      return arguments[index + 1];
    }

    for (var index = 0; index < arguments.length; index++) {
      final argument = arguments[index];
      final option = argument.contains('=')
          ? argument.substring(0, argument.indexOf('='))
          : argument;
      switch (option) {
        case '--host':
          host = valueFor('--host', index, argument);
          if (!argument.contains('=')) index++;
        case '--port':
        case '-p':
          port = valueFor(option, index, argument);
          if (!argument.contains('=')) index++;
        case '--static-root':
          staticRoot = valueFor('--static-root', index, argument);
          if (!argument.contains('=')) index++;
        case '--static-prefix':
          staticPrefix = valueFor('--static-prefix', index, argument);
          if (!argument.contains('=')) index++;
        default:
          throw FormatException('Unknown Harness server option "$argument"');
      }
    }

    return _ServerCliOptions(
      host: host,
      port: port,
      staticRoot: staticRoot,
      staticPrefix: staticPrefix,
    );
  }
}

int? _parsePort(String? value) {
  final normalized = _optional(value);
  if (normalized == null) return null;
  final parsed = int.tryParse(normalized);
  if (parsed == null) {
    throw FormatException('port must be an integer, got "$value"');
  }
  return parsed;
}

int _validatedPort(int value) {
  if (value < 0 || value > 65535) {
    throw ArgumentError.value(value, 'port', 'must be in the range 0..65535');
  }
  return value;
}

String? _nonEmpty(String? value) {
  final normalized = value?.trim();
  return normalized == null || normalized.isEmpty ? null : normalized;
}

String? _optional(String? value) => _nonEmpty(value);

String _normalizeStaticPrefix(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return HarnessServerConfig.defaultStaticPrefix;
  if (!trimmed.startsWith('/')) {
    throw ArgumentError.value(value, 'staticPrefix', 'must start with "/"');
  }
  if (trimmed.contains('?') || trimmed.contains('#')) {
    throw ArgumentError.value(
      value,
      'staticPrefix',
      'must contain only a URL path',
    );
  }
  final decoded = _decodeRepeatedly(trimmed);
  if (decoded.contains('\\') ||
      decoded.split('/').any((segment) => segment == '..')) {
    throw ArgumentError.value(
      value,
      'staticPrefix',
      'must not contain path traversal segments',
    );
  }
  if (trimmed == '/') return '/';
  return trimmed.endsWith('/') ? trimmed : '$trimmed/';
}

String _decodeRepeatedly(String value) {
  var decoded = value;
  for (var attempt = 0; attempt < 5; attempt++) {
    final next = Uri.decodeComponent(decoded);
    if (next == decoded) return decoded;
    decoded = next;
  }
  return decoded;
}
