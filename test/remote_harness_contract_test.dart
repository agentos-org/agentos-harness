import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:json_schema/json_schema.dart';
import 'package:test/test.dart';

/// Pins copied from agentos-remote-control/byte-tunnel/README.md.
const remoteControlSchemaPin =
    '9ab8755b6d41e0992dc1d1f48e59ebdda215549148dc594e58196fc5b6c1f614';
const remoteControlDeploymentPin =
    '434666f50597b6615e5c42beff0e65e404a68d027ffe81462593829a1db935f2';

void main() {
  test(
    'v3 positive and negative wire examples match the published schema',
    () async {
      final schemaDocument = jsonDecode(
        await File('contracts/remote-harness-v3.schema.json').readAsString(),
      );
      final examples =
          jsonDecode(
                await File(
                  'contracts/remote-harness-v3.examples.json',
                ).readAsString(),
              )
              as Map<String, dynamic>;
      final schema = JsonSchema.create(schemaDocument);
      expect(examples['version'], 3);
      for (final example in examples['valid'] as List) {
        expect(
          schema.validate(example).isValid,
          isTrue,
          reason: jsonEncode(example),
        );
      }
      for (final example in examples['invalid'] as List) {
        expect(
          schema.validate(example).isValid,
          isFalse,
          reason: jsonEncode(example),
        );
      }
    },
  );

  test(
    'deployment example uses one explicit socket and private key file',
    () async {
      final deployment =
          jsonDecode(
                await File(
                  'contracts/remote-harness-v3.deployment.example.json',
                ).readAsString(),
              )
              as Map<String, dynamic>;
      final harness = deployment['harnessEnvironment'] as Map<String, dynamic>;
      final provider =
          deployment['providerEnvironment'] as Map<String, dynamic>;
      expect(deployment['version'], 3);
      expect(
        harness['HARNESS_REMOTE_SOCKET'],
        provider['HARNESS_REMOTE_SOCKET'],
      );
      expect(
        harness['HARNESS_REMOTE_IPC_KEY_FILE'],
        provider['HARNESS_REMOTE_IPC_KEY_FILE'],
      );
      expect(deployment['directoryMode'], '0700');
      expect(deployment['socketMode'], '0600');
      expect(deployment['ipcKeyFileMode'], '0600');
      expect(deployment['localBearerTokenFileMode'], '0600');
      expect(harness['HARNESS_HOST'], '127.0.0.1');
      expect(harness['HARNESS_STATIC_PREFIX'], '/apps/harness/');
      expect(harness['HARNESS_BEARER_TOKEN_FILE'], isNotEmpty);
      expect(harness['HARNESS_PORT'], isNot(harness['HARNESS_REMOTE_PORT']));
      expect(harness.containsKey('HARNESS_REMOTE_STATIC_ROOT'), isFalse);
      expect(harness.containsKey('HARNESS_REMOTE_STATIC_PREFIX'), isFalse);
      expect(
        deployment['providerHarnessUpstream'],
        'http://127.0.0.1:${harness['HARNESS_REMOTE_PORT']}',
      );
      final layout = deployment['bundleUiLayout'] as Map<String, dynamic>;
      expect(layout, {'web': 'ui/index.html'});
    },
  );

  test('schema and deployment example match the remote-control pins', () {
    final schema = sha256
        .convert(
          File('contracts/remote-harness-v3.schema.json').readAsBytesSync(),
        )
        .toString();
    final deployment = sha256
        .convert(
          File(
            'contracts/remote-harness-v3.deployment.example.json',
          ).readAsBytesSync(),
        )
        .toString();
    expect(schema, remoteControlSchemaPin);
    expect(deployment, remoteControlDeploymentPin);
  });

  test(
    'bundle checksum selftest covers server, ui, revision and contract',
    () async {
      final result = await Process.run('bash', [
        'tool/build_agentos_bundle.sh',
        '--checksum-selftest',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('checksum selftest ok'));
    },
  );
}
