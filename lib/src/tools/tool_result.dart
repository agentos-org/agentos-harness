import '../api/harness_result.dart';

/// A protocol-level failure, distinct from transport failure. Only explicit
/// protocol flags count: a business payload with an `error` field is valid.
final class ToolResultFailure implements Exception {
  final HarnessError error;
  const ToolResultFailure(this.error);

  static void check(Map<String, dynamic> result) {
    if (result['is_error'] != true && result['isError'] != true) return;
    final code = result['error_code'];
    final nestedError = result['error'];
    final nestedMessage = nestedError is Map ? nestedError['message'] : null;
    throw ToolResultFailure(
      HarnessError(
        code: code is String && code.isNotEmpty ? code : 'tool_reported_error',
        message:
            '${result['text'] ?? result['message'] ?? nestedMessage ?? 'Tool reported an execution error'}',
        source: 'tool_protocol',
        // An explicit error does not prove that no side effect happened.
        retryable: false,
        details: {'response': result},
      ),
    );
  }

  @override
  String toString() => error.message;
}
