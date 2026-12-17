import 'package:http/http.dart' as http;
import 'package:system_one/system_one.dart' as system_one;

/// Placeholder used only when a caller omits a model from a direct client call.
const defaultDecisionModelId = 'selected-decision-model';

/// Explicit business-facing name for the System One retry policy, which is
/// distinct from Harness planning's `RetryPolicy`.
typedef SystemOneRetryPolicy = system_one.SystemOneRetryPolicy;

/// A typed DecisionModel boundary separate from the chat [ModelExecutor].
///
/// The wire contract is the System One `POST /v1/systemone` API.
/// Implementations return typed answers rather than chat messages or tool
/// calls.
abstract interface class DecisionModel {
  /// Answers [questions] about [state] using a System One-compatible server.
  Future<system_one.SystemOneResult> systemOne({
    required Object? state,
    required Map<String, system_one.SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  });

  /// Releases any owned HTTP resources.
  void close();
}

/// Dart HTTP client for a host-provided System One-compatible decision
/// endpoint, such as the AgentOS ModelKit decision route.
///
/// This class intentionally does not implement [ModelExecutor]. Decision
/// answers have a different request/response contract from chat completions.
final class SystemOneDecisionModelClient implements DecisionModel {
  SystemOneDecisionModelClient({
    required String baseUrl,
    String? apiKey,
    String defaultModel = defaultDecisionModelId,
    SystemOneRetryPolicy? retry,
    Duration? timeout,
    Map<String, String>? defaultHeaders,
    http.Client? httpClient,
    bool closeClient = false,
  }) : _client = system_one.SystemOneClient(
         apiKey: apiKey,
         baseUrl: baseUrl,
         defaultModel: defaultModel,
         retry: retry,
         timeout: timeout ?? const Duration(seconds: 10),
         defaultHeaders: defaultHeaders,
         httpClient: httpClient,
         closeClient: closeClient,
       );

  final system_one.SystemOneClient _client;

  /// The normalized base URL used by the underlying client.
  String get baseUrl =>
      _client.baseUri.toString().replaceFirst(RegExp(r'/+$'), '');

  /// The model used when [systemOne] does not receive an explicit model.
  String get defaultModel => _client.defaultModel;

  @override
  Future<system_one.SystemOneResult> systemOne({
    required Object? state,
    required Map<String, system_one.SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) {
    return _client.systemOne(
      state: state,
      questions: questions,
      model: model,
      timeout: timeout,
      retry: retry,
      cancellation: cancellation,
    );
  }

  @override
  void close() => _client.close();
}
