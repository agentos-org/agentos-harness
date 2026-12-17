import 'dart:async';
import 'dart:io';

Future<void> main() async {
  final bind = Platform.environment['CODEX_RELAY_BIND'] ?? '127.0.0.1';
  final port = int.parse(Platform.environment['CODEX_RELAY_PORT'] ?? '0');
  final capturePath = Platform.environment['CODEX_RELAY_TEST_CAPTURE'];
  if (capturePath != null) {
    await File(
      capturePath,
    ).writeAsString(Platform.environment['CODEX_RELAY_API_KEY'] ?? '');
  }
  final server = await HttpServer.bind(bind, port);
  await for (final request in server) {
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.json;
    await request.response.close();
  }
}
