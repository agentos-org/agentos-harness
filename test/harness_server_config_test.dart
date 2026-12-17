import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:test/test.dart';

void main() {
  test('uses existing defaults when no environment is configured', () {
    final config = HarnessServerConfig.fromEnvironment(
      environment: <String, String>{},
    );

    expect(config.host, HarnessServerConfig.defaultHost);
    expect(config.port, HarnessServerConfig.defaultPort);
    expect(config.staticRoot, isNull);
    expect(config.staticPrefix, '/');
  });

  test('PORT overrides the default port and HARNESS_PORT wins over PORT', () {
    expect(
      HarnessServerConfig.fromEnvironment(
        environment: <String, String>{'PORT': '9000'},
      ).port,
      9000,
    );
    expect(
      HarnessServerConfig.fromEnvironment(
        environment: <String, String>{'PORT': '9000', 'HARNESS_PORT': '9100'},
      ).port,
      9100,
    );
  });

  test('HARNESS_HOST wins over HOST', () {
    expect(
      HarnessServerConfig.fromEnvironment(
        environment: <String, String>{'HOST': '0.0.0.0'},
      ).host,
      '0.0.0.0',
    );
    expect(
      HarnessServerConfig.fromEnvironment(
        environment: <String, String>{
          'HOST': '0.0.0.0',
          'HARNESS_HOST': '127.0.0.1',
        },
      ).host,
      '127.0.0.1',
    );
  });

  test('port zero and static deployment settings are retained', () {
    final config = HarnessServerConfig.fromEnvironment(
      environment: <String, String>{
        'PORT': '8080',
        'HARNESS_STATIC_ROOT': 'web/dist',
        'HARNESS_STATIC_PREFIX': '/apps/harness',
      },
      port: 0,
    );

    expect(config.port, 0);
    expect(config.staticRoot, 'web/dist');
    expect(config.staticPrefix, '/apps/harness/');
  });

  test('explicit values and CLI values take precedence over environment', () {
    final cli = HarnessServerConfig.fromEnvironment(
      environment: <String, String>{
        'HOST': 'env-host',
        'PORT': '9000',
        'HARNESS_STATIC_ROOT': 'env-root',
        'HARNESS_STATIC_PREFIX': '/env/',
      },
      arguments: const <String>[
        '--host',
        'cli-host',
        '--port=7000',
        '--static-root',
        'cli-root',
        '--static-prefix=/cli/',
      ],
    );
    expect(cli.host, 'cli-host');
    expect(cli.port, 7000);
    expect(cli.staticRoot, 'cli-root');
    expect(cli.staticPrefix, '/cli/');

    final explicit = HarnessServerConfig.fromEnvironment(
      environment: <String, String>{'HOST': 'env-host', 'PORT': '9000'},
      host: 'explicit-host',
      port: 0,
    );
    expect(explicit.host, 'explicit-host');
    expect(explicit.port, 0);
  });
}
