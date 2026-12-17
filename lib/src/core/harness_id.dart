import 'dart:convert';
import 'dart:math';

final _random = Random.secure();

/// Receipts and checkpoints outlive the engine and can belong to unloaded chats.
String newHarnessId(String prefix) {
  final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
  return '$prefix-${base64Url.encode(bytes).replaceAll('=', '')}';
}
