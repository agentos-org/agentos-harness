import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:http/http.dart' as http;
import 'package:opentool_dart/opentool_client.dart';

import '../api/harness_result.dart';
import '../context/llm_config.dart';
import '../control/execution_control.dart';
import '../core/harness_id.dart';
import '../events/harness_event.dart';
import 'content_part.dart';
import 'model_attempt_timing.dart';
import 'model_capabilities.dart';
import 'model_executor.dart';
import 'model_rate.dart';

/// Resolves a key from a caller-owned secret store when [LLMConfig.apiKey]
/// deliberately remains unset. This keeps environment/secret-manager access
/// outside the Harness package and works in Dart VM, Flutter, and web apps.
typedef OpenAIApiKeyResolver = String? Function(LLMConfig config);

/// A provider-neutral delta emitted by an OpenAI-compatible streaming API.
final class DartOpenAIToolCallDelta {
  final int index;
  final String? id;
  final String? name;
  final String? arguments;

  const DartOpenAIToolCallDelta({
    required this.index,
    this.id,
    this.name,
    this.arguments,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'index': index,
    'id': id,
    'name': name,
    'arguments': arguments,
  };
}

/// The small streaming surface the Harness needs from an OpenAI-style client.
///
/// The default implementation is [DartOpenAISdkTransport]. The interface is
/// intentionally easy to fake so AgentLoop behavior can be tested without a
/// network request or a real API key.
abstract interface class DartOpenAIChatTransport {
  Future<ModelResponse> complete(ModelRequest request);

  Stream<DartOpenAIChatChunk> stream(ModelRequest request);
}

/// Optional transport capability for aborting an in-flight HTTP request.
///
/// OpenAI-compatible providers cannot undo a request that has already been
/// accepted by the remote service, but closing the client prevents the local
/// Harness from waiting for or consuming the rest of the response.
abstract interface class CancellableDartOpenAIChatTransport {
  Future<void> cancel(ModelRequest request);
}

/// A single chunk from an OpenAI-compatible chat stream.
final class DartOpenAIChatChunk {
  final String text;
  final String reasoning;
  final List<DartOpenAIToolCallDelta> toolCalls;
  final String? finishReason;
  final ModelUsage? usage;

  DartOpenAIChatChunk({
    this.text = '',
    this.reasoning = '',
    List<DartOpenAIToolCallDelta> toolCalls = const [],
    this.finishReason,
    this.usage,
  }) : toolCalls = List.unmodifiable(toolCalls);

  bool get hasData =>
      text.isNotEmpty ||
      reasoning.isNotEmpty ||
      toolCalls.isNotEmpty ||
      finishReason != null ||
      usage != null;
}

/// A real [ModelExecutor] backed by [dart_openai_sdk]'s OpenAI-compatible
/// chat API.
///
/// It uses the SDK's per-instance [OpenAIClient] rather than the package's
/// global singleton. A Harness run can therefore bind a different
/// baseUrl/key/model/config without racing another run in the same isolate.
final class DartOpenAIModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final DartOpenAIChatTransport transport;
  final bool streamResponses;
  final bool emitLifecycleEvents;
  var _eventCounter = 0;

  DartOpenAIModelExecutor({
    DartOpenAIChatTransport? transport,
    this.streamResponses = true,
    this.emitLifecycleEvents = true,
  }) : transport = transport ?? const DartOpenAISdkTransport();

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final providerOptions = request.llmConfig.providerOptions ?? const {};
    final requestedStream =
        _readBool(providerOptions, 'stream') ?? streamResponses;
    final shouldStream =
        requestedStream &&
        request.modelCapabilities?.supportsStreaming != false;

    if (emitLifecycleEvents) {
      await events(
        _modelEvent(
          request,
          lifecycle: EventLifecycle.started,
          payload: <String, Object?>{
            'provider': request.llmConfig.provider ?? 'openai-compatible',
            'model': request.llmConfig.model,
            'stream': shouldStream,
            if (request.timing != null) 'attemptId': request.timing!.id,
          },
        ),
      );
    }

    var receivedStreamData = false;
    String? wireFinishReason;
    ModelUsage? usage;
    try {
      request.control?.throwIfInterrupted();
      if (!shouldStream) {
        final response = await transport.complete(request);
        await _emitResponse(request, events, response);
        return response;
      }

      final content = StringBuffer();
      final reasoning = StringBuffer();
      final toolCallAccumulators = <int, _ToolCallAccumulator>{};

      await for (final chunk in transport.stream(request)) {
        receivedStreamData = receivedStreamData || chunk.hasData;
        request.control?.throwIfInterrupted();
        if (chunk.text.isNotEmpty) content.write(chunk.text);
        if (chunk.reasoning.isNotEmpty) reasoning.write(chunk.reasoning);
        if (chunk.finishReason != null) {
          wireFinishReason = chunk.finishReason;
        }
        if (chunk.usage != null) usage = chunk.usage;

        for (final delta in chunk.toolCalls) {
          final accumulator = toolCallAccumulators.putIfAbsent(
            delta.index,
            () => _ToolCallAccumulator(delta.index),
          );
          accumulator.add(delta);
        }

        if (emitLifecycleEvents && chunk.hasData) {
          await events(
            _modelEvent(
              request,
              lifecycle: EventLifecycle.delta,
              payload: _chunkPayload(chunk),
            ),
          );
        }
      }

      request.control?.throwIfInterrupted();
      final finish = _finishReason(wireFinishReason, hasToolCalls: false);
      final truncated = finish == ModelFinishReason.length;
      if (toolCallAccumulators.isNotEmpty &&
          !truncated &&
          (wireFinishReason == null ||
              (finish != ModelFinishReason.toolCall &&
                  finish != ModelFinishReason.stop))) {
        throw const FormatException(
          'Stream ended before the tool call finished',
        );
      }
      final functionCalls = truncated
          ? const <FunctionCall>[]
          : _functionCallsFromAccumulators(toolCallAccumulators);
      final response = ModelResponse(
        message: _assistantMessage(
          content.toString(),
          reasoning.toString(),
          functionCalls,
          incompleteToolCall: truncated && toolCallAccumulators.isNotEmpty,
          incompleteToolName: truncated && toolCallAccumulators.length == 1
              ? toolCallAccumulators.values.single.name
              : null,
        ),
        functionCalls: functionCalls,
        finishReason: _finishReason(
          wireFinishReason,
          hasToolCalls: functionCalls.isNotEmpty,
        ),
        usage: usage ?? const ModelUsage(),
      );

      await _emitResponse(request, events, response);
      return response;
    } on _UpstreamFormatFailure catch (failure) {
      // Format rejections may intentionally omit the final success frame.
      // Do not infer a provider stop from a missing finish reason.
      final wireFinish = failure.finishReason ?? wireFinishReason;
      final finish = wireFinish == null
          ? ModelFinishReason.unknown
          : _finishReason(wireFinish, hasToolCalls: false);
      final truncated = finish == ModelFinishReason.length;
      final response = ModelResponse(
        message: truncated
            ? _assistantMessage('', '', const [], incompleteToolCall: true)
            : null,
        finishReason: truncated ? finish : ModelFinishReason.error,
        usage: failure.usage ?? usage ?? const ModelUsage(),
        responseError: HarnessError(
          code: upstreamFormatErrorCode,
          source: 'model_executor',
          message: failure.reason == 'buffer_limit'
              ? 'The adapter reached its tool-call buffer limit.'
              : truncated
              ? 'The model reached its output limit before the response was complete.'
              : 'The upstream returned an invalid model response.',
          details: {
            'statusCode': failure.statusCode,
            'providerFinishReason': finish.name,
            if (failure.code != null) 'providerErrorCode': failure.code,
            if (failure.reason != null) 'providerErrorReason': failure.reason,
          },
        ),
      );
      await _emitResponse(request, events, response);
      return response;
    } catch (error, stackTrace) {
      if (emitLifecycleEvents &&
          request.control?.cancelRequested != true &&
          request.control?.pauseRequested != true &&
          error is! ExecutionPaused &&
          error is! ExecutionCancelled &&
          error is! ExecutionSteered) {
        await events(
          _modelEvent(
            request,
            lifecycle: EventLifecycle.failed,
            payload: <String, Object?>{
              'provider': request.llmConfig.provider ?? 'openai-compatible',
              'model': request.llmConfig.model,
              'error': request.routingBindingKey == 'vision'
                  ? 'Vision model request failed'
                  : error.toString(),
            },
          ),
        );
      }
      Error.throwWithStackTrace(
        _modelAccessFailure(error, allowPreConnectRetry: !receivedStreamData) ??
            error,
        stackTrace,
      );
    }
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    final cancellableTransport = transport;
    if (cancellableTransport is CancellableDartOpenAIChatTransport) {
      await (cancellableTransport as CancellableDartOpenAIChatTransport).cancel(
        request,
      );
    }
  }

  List<FunctionCall> _functionCallsFromAccumulators(
    Map<int, _ToolCallAccumulator> accumulators,
  ) {
    final ordered = accumulators.values.toList()
      ..sort((left, right) => left.index.compareTo(right.index));
    return ordered
        .map((accumulator) {
          final name = accumulator.name;
          if (name == null || name.trim().isEmpty) {
            throw FormatException(
              'The streamed tool call at index ${accumulator.index} has no name',
            );
          }
          return FunctionCall(
            id: accumulator.id ?? 'call-${accumulator.index}',
            name: name,
            arguments: _decodeFunctionArguments(
              accumulator.arguments.toString(),
            ),
          );
        })
        .toList(growable: false);
  }

  AgentMessage? _assistantMessage(
    String content,
    String reasoning,
    List<FunctionCall> functionCalls, {
    required bool incompleteToolCall,
    String? incompleteToolName,
  }) {
    if (content.isEmpty && reasoning.isEmpty && functionCalls.isNotEmpty) {
      return null;
    }
    return AgentMessage(
      role: AgentMessageRole.assistant,
      content: content,
      metadata: <String, Object?>{
        if (incompleteToolCall) 'incompleteToolCall': true,
        if (incompleteToolName != null)
          'incompleteToolName': incompleteToolName,
        if (reasoning.isNotEmpty) 'reasoningContent': reasoning,
      },
    );
  }

  Map<String, Object?> _chunkPayload(DartOpenAIChatChunk chunk) {
    return <String, Object?>{
      if (chunk.text.isNotEmpty) 'text': chunk.text,
      if (chunk.reasoning.isNotEmpty) 'reasoning': chunk.reasoning,
      if (chunk.toolCalls.isNotEmpty)
        'toolCallDeltas': chunk.toolCalls.map((call) => call.toJson()).toList(),
      if (chunk.finishReason != null) 'finishReason': chunk.finishReason,
      if (chunk.usage != null) 'usage': chunk.usage!.toJson(),
    };
  }

  Map<String, Object?> _responsePayload(ModelResponse response) {
    final metadata = response.message?.metadata ?? const <String, Object?>{};
    final reasoning =
        _metadataString(metadata, 'reasoningContent') ??
        _metadataString(metadata, 'reasoningTokens');
    return <String, Object?>{
      if (response.message != null) 'text': response.message!.content,
      if (reasoning != null) 'reasoning': reasoning,
      'finishReason': response.finishReason.name,
      'functionCallCount': response.functionCalls.length,
      'functionCalls': response.functionCalls
          .map((call) => call.toJson())
          .toList(),
      'usage': response.usage.toJson(),
      if (response.responseError != null)
        'error': response.responseError!.toJson(),
    };
  }

  Future<void> _emitResponse(
    ModelRequest request,
    AgentEventSink events,
    ModelResponse response,
  ) async {
    request.control?.throwIfInterrupted();
    if (!emitLifecycleEvents) return;
    await events(
      _modelEvent(
        request,
        lifecycle: response.responseError == null
            ? EventLifecycle.completed
            : EventLifecycle.failed,
        payload: request.routingBindingKey == 'vision'
            ? {
                'finishReason': response.finishReason.name,
                'contentChars': response.message?.content.trim().length ?? 0,
                'usage': response.usage.toJson(),
              }
            : _responsePayload(response),
      ),
    );
  }

  HarnessEvent _modelEvent(
    ModelRequest request, {
    required EventLifecycle lifecycle,
    required Map<String, Object?> payload,
  }) {
    _eventCounter++;
    final scope =
        request.runId ?? request.turnId ?? request.threadId ?? 'local';
    return HarnessEvent(
      eventId: '$scope:model:$_eventCounter',
      threadId: request.threadId ?? 'local-thread',
      turnId: request.turnId,
      runId: request.runId,
      stepId: request.stepId,
      sequence: 0,
      timestamp: DateTime.now().toUtc(),
      type: HarnessEventType.agentChunk,
      lifecycle: lifecycle,
      payload: payload,
    );
  }
}

/// Default transport that maps Harness messages/tools to
/// [dart_openai_sdk]'s typed OpenAI chat models.
final class DartOpenAISdkTransport
    implements DartOpenAIChatTransport, CancellableDartOpenAIChatTransport {
  final String defaultBaseUrl;
  final Duration? _explicitTimeout;
  Duration get requestsTimeOut =>
      _explicitTimeout ?? const Duration(seconds: 120);
  final bool showLogs;
  final bool showResponsesLogs;
  final http.Client? httpClient;
  final OpenAIApiKeyResolver? apiKeyResolver;

  /// Set by the host, never by model configuration or provider options.
  /// Only this Chat Completions URI may receive a progress nonce. The
  /// Desktop SDK also spells the configured IPv4 loopback as localhost.
  final Uri? trustedModelKitEndpoint;

  const DartOpenAISdkTransport({
    this.defaultBaseUrl = 'https://api.openai.com/v1',
    Duration? requestsTimeOut,
    this.showLogs = false,
    this.showResponsesLogs = false,
    this.httpClient,
    this.apiKeyResolver,
    this.trustedModelKitEndpoint,
  }) : _explicitTimeout = requestsTimeOut;

  Duration _timeoutFor(ModelRequest request) {
    if (request.routingBindingKey != 'vision') return requestsTimeOut;
    // A non-streaming vision reply can take longer than the SDK's default.
    // The loop also enforces the remaining tool and Run deadlines.
    final limits = request.limits;
    final budget = limits.toolTimeout < limits.modelTimeout
        ? limits.toolTimeout
        : limits.modelTimeout;
    final cap = _explicitTimeout;
    return cap != null && cap < budget ? cap : budget;
  }

  // The coordinator can copy a request during recovery. Its call-scoped
  // timing object survives those copies and is never shared across steers.
  Object _clientKey(ModelRequest request) => request.timing ?? request;
  static final Expando<_ChatResponseHttpClient> _activeClients = Expando();

  @override
  Future<void> cancel(ModelRequest request) async {
    final client = _activeClients[_clientKey(request)];
    if (client != null && client.ownsClient) client.close();
  }

  @override
  Future<ModelResponse> complete(ModelRequest request) async {
    request.control?.throwIfInterrupted();
    ModelCapabilityGate.validateMessages(
      messages: request.messages,
      capabilities: request.modelCapabilities,
    );
    ModelCapabilityGate.validateReasoning(
      providerOptions: request.llmConfig.providerOptions ?? const {},
      capabilities: request.modelCapabilities,
    );
    final client = _clientFor(request);
    final options = _SdkRequestOptions.from(request, streaming: false);
    final requestClient = _requestHttpClient(request);
    _activeClients[_clientKey(request)] = requestClient;
    // The SDK defaults missing choices/usage to []/0 and does not consistently
    // reject HTTP or business errors in its non-streaming path. Inspect the
    // wire response before that information is lost for auxiliary vision.
    final inspectionClient = request.routingBindingKey == 'vision'
        ? _VisionResponseClient(requestClient)
        : null;
    try {
      // The SDK does not apply its configured timeout when a custom client is
      // supplied. This transport always supplies one for cancellation, so
      // bound the full response (including its body) here as well.
      final response = await client.chat
          .create(
            model: request.llmConfig.model,
            messages: _sdkMessages(request.messages),
            tools: _sdkTools(request),
            toolChoice: options.toolChoice,
            temperature: options.temperature,
            topP: options.topP,
            n: options.n,
            stop: options.stop,
            maxTokens: options.maxTokens,
            presencePenalty: options.presencePenalty,
            frequencyPenalty: options.frequencyPenalty,
            logitBias: options.logitBias,
            user: options.user,
            responseFormat: options.responseFormat,
            seed: options.seed,
            logprobs: options.logprobs,
            topLogprobs: options.topLogprobs,
            reasoningEffort: options.reasoningEffort,
            enableThinking: options.enableThinking,
            client: inspectionClient ?? requestClient,
          )
          .timeout(client.requestsTimeOut);
      request.control?.throwIfInterrupted();
      return _modelResponse(
        response,
        inspection: inspectionClient,
        cachedInputTokens: requestClient.cachedTokensFor(
          response.usage.promptTokens,
        ),
      );
    } on TimeoutException {
      if (inspectionClient == null) rethrow;
      throw const ExecutionTimedOut('model');
    } finally {
      _unregisterRequestClient(request, requestClient);
      requestClient.close();
    }
  }

  @override
  Stream<DartOpenAIChatChunk> stream(ModelRequest request) async* {
    request.control?.throwIfInterrupted();
    ModelCapabilityGate.validateMessages(
      messages: request.messages,
      capabilities: request.modelCapabilities,
    );
    ModelCapabilityGate.validateReasoning(
      providerOptions: request.llmConfig.providerOptions ?? const {},
      capabilities: request.modelCapabilities,
    );
    final client = _clientFor(request);
    final options = _SdkRequestOptions.from(request, streaming: true);
    final requestClient = _requestHttpClient(request, streaming: true);
    _activeClients[_clientKey(request)] = requestClient;
    try {
      final responseStream = client.chat.createStream(
        model: request.llmConfig.model,
        messages: _sdkMessages(request.messages),
        tools: _sdkTools(request),
        toolChoice: options.toolChoice,
        temperature: options.temperature,
        topP: options.topP,
        n: options.n,
        stop: options.stop,
        maxTokens: options.maxTokens,
        presencePenalty: options.presencePenalty,
        frequencyPenalty: options.frequencyPenalty,
        logitBias: options.logitBias,
        user: options.user,
        responseFormat: options.responseFormat,
        seed: options.seed,
        streamOptions: options.streamOptions,
        reasoningEffort: options.reasoningEffort,
        enableThinking: options.enableThinking,
        client: requestClient,
      );

      await for (final chunk in responseStream) {
        request.control?.throwIfInterrupted();
        final choice = chunk.choices.isEmpty ? null : chunk.choices.first;
        final delta = choice?.delta;
        final toolCalls = <DartOpenAIToolCallDelta>[];
        for (var index = 0; index < (delta?.toolCalls?.length ?? 0); index++) {
          final toolCall = delta!.toolCalls![index];
          final streamToolCall = toolCall is OpenAIStreamResponseToolCall;
          toolCalls.add(
            DartOpenAIToolCallDelta(
              index: streamToolCall ? toolCall.index : index,
              id: toolCall.id,
              name: toolCall.function.name,
              arguments: _argumentDelta(toolCall.function.arguments),
            ),
          );
        }

        yield DartOpenAIChatChunk(
          text: _contentText(delta?.content),
          reasoning: delta?.reasoningContent ?? delta?.reasoningTokens ?? '',
          toolCalls: toolCalls,
          finishReason: choice?.finishReason,
          usage: chunk.usage == null
              ? null
              : ModelUsage(
                  inputTokens: chunk.usage!.promptTokens,
                  outputTokens: chunk.usage!.completionTokens,
                  totalTokens: chunk.usage!.totalTokens,
                  cachedInputTokens: requestClient.cachedTokensFor(
                    chunk.usage!.promptTokens,
                  ),
                ),
        );
      }
    } finally {
      _unregisterRequestClient(request, requestClient);
      requestClient.close();
    }
  }

  _ChatResponseHttpClient _requestHttpClient(
    ModelRequest request, {
    bool streaming = false,
  }) {
    final options = request.llmConfig.providerOptions ?? const {};
    final client = httpClient ?? http.Client();
    final legacyMaxTokens = _readBool(options, 'useLegacyMaxTokens') == true;
    return _ChatResponseHttpClient(
      legacyMaxTokens
          ? _LegacyMaxTokensHttpClient(
              client,
              closeDelegate: httpClient == null,
            )
          : client,
      closeDelegate: legacyMaxTokens || httpClient == null,
      timing: request.timing,
      ownsClient: httpClient == null,
      trustedEndpoint: streaming && request.tools.isNotEmpty
          ? trustedModelKitEndpoint
          : null,
      onStagedProgress: request.onStagedProgress,
    );
  }

  void _unregisterRequestClient(ModelRequest request, http.Client client) {
    if (identical(_activeClients[_clientKey(request)], client)) {
      _activeClients[_clientKey(request)] = null;
    }
  }

  OpenAIClient _clientFor(ModelRequest request) {
    final llmConfig = request.llmConfig;
    final options = llmConfig.providerOptions ?? const {};
    final apiKey = llmConfig.apiKey ?? apiKeyResolver?.call(llmConfig);
    final baseUrl = llmConfig.baseUrl.trim().isEmpty
        ? defaultBaseUrl
        : llmConfig.baseUrl;
    final organization = _readString(options, 'organization');
    return OpenAIClient(
      apiKey: apiKey,
      baseUrl: baseUrl,
      organization: organization,
      requestsTimeOut: _timeoutFor(request),
      additionalHeaders: <String, dynamic>{...?llmConfig.headers},
      showLogs: request.routingBindingKey == 'vision' ? false : showLogs,
      showResponsesLogs: request.routingBindingKey == 'vision'
          ? false
          : showResponsesLogs,
    );
  }

  List<OpenAIToolModel>? _sdkTools(ModelRequest request) {
    final supportsToolCall =
        request.modelCapabilities?.supportsToolCall ??
        request.llmConfig.supportsToolCall;
    if (!supportsToolCall || request.tools.isEmpty) {
      return null;
    }
    // Tool selection uses relevance order; wire order stays stable when the
    // same definitions are selected for two different turns.
    final tools = [...request.tools]
      ..sort((left, right) {
        final byName = left.functionName.compareTo(right.functionName);
        return byName == 0 ? left.toolId.compareTo(right.toolId) : byName;
      });
    return tools
        .map(
          (tool) => OpenAIToolModel(
            type: 'function',
            function: OpenAIFunctionModel(
              name: tool.functionName,
              description: tool.description,
              parametersSchema: Map<String, dynamic>.from(
                tool.inputSchema.isEmpty
                    ? <String, Object?>{
                        'type': 'object',
                        'properties': <String, Object?>{},
                      }
                    : tool.inputSchema,
              ),
            ),
          ),
        )
        .toList(growable: false);
  }

  List<OpenAIChatCompletionChoiceMessageModel> _sdkMessages(
    List<AgentMessage> messages,
  ) {
    // Some chat templates accept only one system message at the start.
    // Merge adjacent system blocks without moving instructions across turns.
    final normalized = <AgentMessage>[];
    for (final message in messages) {
      if (message.isEmptyAssistant) continue;
      if (message.role == AgentMessageRole.system &&
          normalized.isNotEmpty &&
          normalized.last.role == AgentMessageRole.system) {
        final previous = normalized.removeLast();
        normalized.add(
          AgentMessage(
            role: AgentMessageRole.system,
            contentParts: [
              ...previous.contentParts,
              const TextContentPart('\n\n'),
              ...message.contentParts,
            ],
          ),
        );
      } else {
        normalized.add(message);
      }
    }
    return normalized
        .map((message) {
          final content = _sdkContent(message);
          final reasoningContent = _metadataString(
            message.metadata,
            'reasoningContent',
          );
          final reasoningTokens = _metadataString(
            message.metadata,
            'reasoningTokens',
          );

          if (message.role == AgentMessageRole.tool) {
            final toolCallId = message.toolCallId;
            if (toolCallId == null || toolCallId.trim().isEmpty) {
              throw ArgumentError(
                'A tool message must have a non-empty toolCallId',
              );
            }
            return RequestFunctionMessage(
              role: OpenAIChatMessageRole.tool,
              content: content,
              toolCallId: toolCallId,
              reasoningContent: reasoningContent,
              reasoningTokens: reasoningTokens,
            );
          }

          final role = switch (message.role) {
            AgentMessageRole.system => OpenAIChatMessageRole.system,
            AgentMessageRole.user => OpenAIChatMessageRole.user,
            AgentMessageRole.assistant => OpenAIChatMessageRole.assistant,
            AgentMessageRole.tool => OpenAIChatMessageRole.tool,
          };
          return OpenAIChatCompletionChoiceMessageModel(
            role: role,
            content: content,
            toolCalls: message.role == AgentMessageRole.assistant
                ? _assistantToolCalls(message)
                : null,
            reasoningContent: reasoningContent,
            reasoningTokens: reasoningTokens,
          );
        })
        .toList(growable: false);
  }

  List<OpenAIChatCompletionChoiceMessageContentItemModel>? _sdkContent(
    AgentMessage message,
  ) {
    if (message.contentParts.isEmpty) return null;
    return message.contentParts
        .map((part) {
          if (part is TextContentPart) {
            return OpenAIChatCompletionChoiceMessageContentItemModel.text(
              part.text,
            );
          }
          if (part is ImageContentPart) {
            final source = part.source;
            final detail = part.detail;
            final imageUrl = switch (source.kind) {
              MediaReferenceKind.url => source.value,
              MediaReferenceKind.base64 =>
                'data:${source.mimeType ?? 'image/jpeg'};base64,${source.value}',
              MediaReferenceKind.asset => throw ArgumentError(
                'Asset media references require a provider media resolver before '
                'using DartOpenAISdkTransport: ${source.value}',
              ),
            };
            return OpenAIChatCompletionChoiceMessageContentItemModel.fromMap(
              <String, dynamic>{
                'type': 'image_url',
                'image_url': <String, dynamic>{
                  'url': imageUrl,
                  if (detail != null) 'detail': detail,
                },
              },
            );
          }
          throw ArgumentError('Unsupported Harness content part: $part');
        })
        .toList(growable: false);
  }

  List<OpenAIResponseToolCall>? _assistantToolCalls(AgentMessage message) {
    final rawCalls =
        message.metadata['functionCalls'] ?? message.metadata['toolCalls'];
    if (rawCalls is! List || rawCalls.isEmpty) return null;

    return rawCalls
        .map((rawCall) {
          if (rawCall is! Map) {
            throw ArgumentError('assistant functionCalls must contain maps');
          }
          final call = FunctionCall.fromJson(
            rawCall.map((key, value) => MapEntry(key.toString(), value)),
          );
          return OpenAIResponseToolCall.fromMap(<String, dynamic>{
            'id': call.id,
            'type': 'function',
            'function': <String, dynamic>{
              'name': call.name,
              'arguments': jsonEncode(call.arguments),
            },
          });
        })
        .toList(growable: false);
  }

  ModelResponse _modelResponse(
    OpenAIChatCompletionModel response, {
    _VisionResponseClient? inspection,
    int? cachedInputTokens,
  }) {
    final choice = response.choices.isEmpty ? null : response.choices.first;
    final message = choice?.message;
    final truncated =
        _finishReason(choice?.finishReason, hasToolCalls: false) ==
        ModelFinishReason.length;
    final functionCalls = truncated || message?.toolCalls == null
        ? const <FunctionCall>[]
        : message!.toolCalls!
              .asMap()
              .entries
              .map((entry) {
                final toolCall = entry.value;
                final name = toolCall.function.name;
                if (name == null || name.trim().isEmpty) {
                  throw const FormatException(
                    'The model returned a tool call without a name',
                  );
                }
                return FunctionCall(
                  id: toolCall.id ?? 'call-${entry.key}',
                  name: name,
                  arguments: _decodeFunctionArguments(
                    toolCall.function.arguments,
                  ),
                );
              })
              .toList(growable: false);
    final content = _contentText(message?.content);
    final reasoning =
        message?.reasoningContent ?? message?.reasoningTokens ?? '';
    final agentMessage =
        message == null ||
            (content.isEmpty && reasoning.isEmpty && functionCalls.isNotEmpty)
        ? null
        : AgentMessage(
            role: AgentMessageRole.assistant,
            content: content,
            metadata: <String, Object?>{
              if (truncated && message.toolCalls?.isNotEmpty == true)
                'incompleteToolCall': true,
              if (truncated && message.toolCalls?.length == 1)
                'incompleteToolName': message.toolCalls!.single.function.name,
              if (inspection != null) ...{
                'reasoningChars': inspection.reasoningChars,
                if (inspection.unexpectedToolCall) 'unexpectedToolCall': true,
              } else if (reasoning.isNotEmpty)
                'reasoningContent': reasoning,
            },
          );

    return ModelResponse(
      message: agentMessage,
      functionCalls: functionCalls,
      finishReason: _finishReason(
        choice?.finishReason,
        hasToolCalls: functionCalls.isNotEmpty,
      ),
      usage:
          inspection?.usage ??
          ModelUsage(
            inputTokens: response.usage.promptTokens,
            outputTokens: response.usage.completionTokens,
            totalTokens: response.usage.totalTokens,
            cachedInputTokens: cachedInputTokens,
          ),
    );
  }
}

final class _SdkRequestOptions {
  final double? temperature;
  final double? topP;
  final int? n;
  final Object? stop;
  final int? maxTokens;
  final double? presencePenalty;
  final double? frequencyPenalty;
  final Map<String, dynamic>? logitBias;
  final String? user;
  final Object? responseFormat;
  final int? seed;
  final bool? logprobs;
  final int? topLogprobs;
  final Object? toolChoice;
  final Map<String, dynamic>? streamOptions;
  final String? reasoningEffort;
  final bool? enableThinking;

  const _SdkRequestOptions({
    this.temperature,
    this.topP,
    this.n,
    this.stop,
    this.maxTokens,
    this.presencePenalty,
    this.frequencyPenalty,
    this.logitBias,
    this.user,
    this.responseFormat,
    this.seed,
    this.logprobs,
    this.topLogprobs,
    this.toolChoice,
    this.streamOptions,
    this.reasoningEffort,
    this.enableThinking,
  });

  factory _SdkRequestOptions.from(
    ModelRequest request, {
    required bool streaming,
  }) {
    final config = request.llmConfig;
    final options = config.providerOptions ?? const {};
    final configuredMaxTokens = _readInt(options, 'maxTokens');
    var maxTokens = configuredMaxTokens ?? config.maxTokens;
    if (request.limits.maxOutputTokens > 0) {
      maxTokens = maxTokens < request.limits.maxOutputTokens
          ? maxTokens
          : request.limits.maxOutputTokens;
    }

    var streamOptions = _readMap(
      options,
      'streamOptions',
      fallbackKey: 'stream_options',
    );
    if (streaming &&
        (_readBool(options, 'includeUsage') ??
            _readBool(options, 'include_usage') ??
            true) &&
        !(streamOptions?.containsKey('include_usage') ?? false)) {
      streamOptions ??= <String, dynamic>{};
      streamOptions['include_usage'] = true;
    }

    final responseFormat = _readMap(
      options,
      'responseFormat',
      fallbackKey: 'response_format',
    );
    final logitBias = _readMap(options, 'logitBias', fallbackKey: 'logit_bias');

    final explicitReasoningEffort =
        _readString(options, 'reasoningEffort') ??
        _readString(options, 'reasoning_effort');
    final enableThinking =
        _readBool(options, 'enableThinking') ??
        _readBool(options, 'enable_thinking') ??
        _readBool(options, 'enableReasoning') ??
        _readBool(options, 'enable_reasoning');

    return _SdkRequestOptions(
      temperature: _readBool(options, 'omitTemperature') == true
          ? null
          : _readDouble(options, 'temperature') ?? config.temperature,
      topP: _readDouble(options, 'topP') ?? config.topP,
      n: _readInt(options, 'n'),
      stop: _readOption(options, 'stop'),
      maxTokens: maxTokens,
      presencePenalty: _readDouble(options, 'presencePenalty'),
      frequencyPenalty: _readDouble(options, 'frequencyPenalty'),
      logitBias: logitBias,
      user: _readString(options, 'user'),
      responseFormat: responseFormat,
      seed: _readInt(options, 'seed'),
      logprobs: _readBool(options, 'logprobs'),
      topLogprobs: _readInt(options, 'topLogprobs'),
      toolChoice:
          _readOption(options, 'toolChoice') ??
          _readOption(options, 'tool_choice'),
      streamOptions: streamOptions,
      // A number of OpenAI-compatible reasoning gateways ignore the boolean
      // `enable_thinking: false` flag but honor the canonical
      // `reasoning_effort: none` value. Preserve an explicit effort, and make
      // the existing Harness/UI false setting mean what it says otherwise.
      reasoningEffort:
          explicitReasoningEffort ?? (enableThinking == false ? 'none' : null),
      enableThinking: enableThinking,
    );
  }
}

final class _ToolCallAccumulator {
  final int index;
  String? id;
  String? name;
  final StringBuffer arguments = StringBuffer();

  _ToolCallAccumulator(this.index);

  void add(DartOpenAIToolCallDelta delta) {
    id ??= delta.id;
    if (delta.name != null && delta.name!.isNotEmpty) name = delta.name;
    if (delta.arguments != null) arguments.write(delta.arguments);
  }
}

String _contentText(
  Iterable<OpenAIChatCompletionChoiceMessageContentItemModel?>? content,
) {
  if (content == null) return '';
  final output = StringBuffer();
  for (final item in content) {
    final text = item?.text;
    if (text != null) output.write(text);
  }
  return output.toString();
}

String? _argumentDelta(Object? value) {
  if (value == null) return null;
  if (value is String) return value;
  return jsonEncode(value);
}

Map<String, dynamic> _decodeFunctionArguments(Object? raw) {
  if (raw == null) return <String, dynamic>{};
  if (raw is Map) {
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }
  if (raw is String) {
    if (raw.trim().isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(raw);
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
  }
  throw FormatException('Tool call arguments are not a JSON object: $raw');
}

ModelFinishReason _finishReason(
  String? wireReason, {
  required bool hasToolCalls,
}) {
  return switch (wireReason?.toLowerCase()) {
    'stop' => ModelFinishReason.stop,
    'tool_calls' || 'function_call' => ModelFinishReason.toolCall,
    'length' || 'max_tokens' => ModelFinishReason.length,
    'content_filter' => ModelFinishReason.contentFilter,
    'error' => ModelFinishReason.error,
    null => hasToolCalls ? ModelFinishReason.toolCall : ModelFinishReason.stop,
    _ => ModelFinishReason.unknown,
  };
}

Object? _readOption(Map<String, Object?> options, String key) => options[key];

bool? _readBool(Map<String, Object?> options, String key) {
  final value = options[key];
  return value is bool ? value : null;
}

int? _readInt(Map<String, Object?> options, String key) {
  final value = options[key];
  if (value is num) return value.toInt();
  return value is String ? int.tryParse(value) : null;
}

double? _readDouble(Map<String, Object?> options, String key) {
  final value = options[key];
  if (value is num) return value.toDouble();
  return value is String ? double.tryParse(value) : null;
}

String? _readString(Map<String, Object?> options, String key) {
  final value = options[key];
  return value is String ? value : null;
}

Map<String, dynamic>? _readMap(
  Map<String, Object?> options,
  String key, {
  String? fallbackKey,
}) {
  final value =
      options[key] ?? (fallbackKey == null ? null : options[fallbackKey]);
  if (value is! Map) return null;
  return value.map((key, value) => MapEntry(key.toString(), value));
}

String? _metadataString(Map<String, Object?> metadata, String key) {
  final value = metadata[key];
  return value is String && value.isNotEmpty ? value : null;
}

/// Detects error events even when a provider returns HTTP 200 for its SSE stream.
/// Keeps response-shape and usage information that the SDK otherwise replaces
/// with empty choices and zero tokens. Never logs the body or request data.
final class _VisionResponseClient extends http.BaseClient {
  final http.Client delegate;
  ModelUsage? usage;
  bool unexpectedToolCall = false;
  int reasoningChars = 0;
  _VisionResponseClient(this.delegate);

  // Only visible text belongs in an observation or a replayable receipt.
  // The SDK otherwise concatenates every content part with a text field.
  void _readMessage(Map message) {
    final reasoning =
        message.remove('reasoning_content') ?? message['reasoning'];
    message.remove('reasoning');
    message.remove('reasoning_tokens');
    if (reasoning is String) reasoningChars = reasoning.length;
    final content = message['content'];
    if (content is List) {
      final visible = StringBuffer();
      for (final part in content.whereType<Map>()) {
        final text = part['text'];
        if (text is! String) continue;
        if (part['type'] == 'text' || part['type'] == 'output_text') {
          visible.write(text);
        } else if (part['type'] == 'reasoning' || part['type'] == 'thinking') {
          reasoningChars += text.length;
        }
      }
      message['content'] = visible.toString();
    }
    // Some compatible servers return a leading reasoning block inline. A
    // length stop can leave that block open, with no visible answer at all.
    final text = message['content'];
    if (text is String && text.trimLeft().startsWith('<think>')) {
      final start = text.indexOf('<think>') + '<think>'.length;
      final end = text.indexOf('</think>', start);
      reasoningChars += (end < 0 ? text.length : end) - start;
      message['content'] = end < 0
          ? ''
          : text.substring(end + '</think>'.length);
    }
    // Never parse partial or malformed tool arguments. An SDK parse error
    // could otherwise echo their contents and lose the completion usage.
    final calls = message.remove('tool_calls');
    final legacy = message.remove('function_call');
    unexpectedToolCall =
        legacy != null ||
        (calls != null && (calls is! List || calls.isNotEmpty));
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await delegate.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.stream.listen(null).cancel();
      throw RequestFailedException(
        'Vision model request failed (HTTP ${response.statusCode})',
        response.statusCode,
      );
    }
    final contentType = (response.headers['content-type'] ?? '').toLowerCase();
    if (contentType.contains('text/event-stream')) {
      await response.stream.listen(null).cancel();
      throw const FormatException(
        'vision_response_invalid: unexpected streaming response',
      );
    }
    final bytes = <int>[];
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > 4 * 1024 * 1024) {
        throw const FormatException(
          'vision_response_invalid: model response is too large',
        );
      }
      bytes.addAll(chunk);
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      throw const FormatException(
        'vision_response_invalid: model response is not valid JSON',
      );
    }
    if (decoded is! Map) {
      throw const FormatException(
        'vision_response_invalid: model response is not an object',
      );
    }
    var body = Map<String, dynamic>.from(decoded);
    final code = body['code'];
    if (body['error'] != null ||
        (code != null &&
            code != 0 &&
            code != 200 &&
            code != '0' &&
            code != '200')) {
      throw RequestFailedException(
        'Vision model gateway rejected the request',
        response.statusCode,
      );
    }
    // Some gateways wrap an otherwise OpenAI-compatible completion in data.
    // Accept only a successful envelope with a real choices array inside it.
    if (body['choices'] == null &&
        body['data'] is Map &&
        (body['data'] as Map)['choices'] is List) {
      final outerUsage = body['usage'];
      body = Map<String, dynamic>.from(body['data'] as Map);
      if (body['usage'] == null && outerUsage is Map) {
        body['usage'] = outerUsage;
      }
    }
    final choices = body['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const FormatException(
        'vision_response_invalid: model response has no completion choices',
      );
    }
    final message = (choices.first as Map)['message'];
    if (message is Map) _readMessage(message);
    final wireUsage = body['usage'];
    int? count(String key) {
      if (wireUsage is! Map || wireUsage[key] == null) return null;
      final value = wireUsage[key];
      if (value is! int || value < 0) {
        throw const FormatException(
          'vision_response_invalid: invalid model usage',
        );
      }
      return value;
    }

    usage = ModelUsage(
      inputTokens: count('prompt_tokens'),
      outputTokens: count('completion_tokens'),
      totalTokens: count('total_tokens'),
      cachedInputTokens: _readCachedInputTokens(wireUsage),
    );
    final normalized = utf8.encode(jsonEncode(body));
    return http.StreamedResponse(
      Stream.value(normalized),
      response.statusCode,
      headers: {...response.headers}..remove('content-length'),
      request: response.request,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }
}

// The chat SDK retains aggregate usage, but discards provider cache details.
final class _ChatResponseHttpClient extends http.BaseClient {
  final http.Client delegate;
  final bool closeDelegate;
  int? _cachedInputTokens;

  final ModelAttemptTiming? timing;
  final bool ownsClient;
  final Uri? trustedEndpoint;
  final void Function(int, int, int)? onStagedProgress;
  bool _closed = false;

  _ChatResponseHttpClient(
    this.delegate, {
    required this.closeDelegate,
    required this.timing,
    required this.ownsClient,
    required this.trustedEndpoint,
    required this.onStagedProgress,
  });

  int? cachedTokensFor(int inputTokens) {
    final count = _cachedInputTokens;
    return count != null && count <= inputTokens ? count : null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    const header = 'x-agentos-staged-progress';
    request.headers.remove(header);
    String? nonce;
    final target =
        trustedEndpoint?.host == '127.0.0.1' && request.url.host == 'localhost'
        ? request.url.replace(host: '127.0.0.1')
        : request.url;
    if (target == trustedEndpoint &&
        request.method == 'POST' &&
        timing != null &&
        onStagedProgress != null) {
      nonce = newHarnessId('stream');
      request.followRedirects = false;
      request.headers[header] = '${timing!.id} $nonce';
    }
    timing?.sent();
    final response = await delegate.send(request);
    timing?.headers(response.statusCode);
    final streaming = (response.headers['content-type'] ?? '')
        .toLowerCase()
        .contains('text/event-stream');
    // Timestamp body bytes before UTF-8, SSE framing and SDK filtering.
    final body = response.stream.map((chunk) {
      if (chunk.isNotEmpty) timing?.firstByte();
      return chunk;
    });
    return http.StreamedResponse(
      streaming
          ? _checkedStream(body, response.statusCode, nonce)
          : _observeJsonUsage(body, response.statusCode),
      response.statusCode,
      headers: response.headers,
      request: response.request,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  Stream<List<int>> _observeJsonUsage(
    Stream<List<int>> stream,
    int statusCode,
  ) async* {
    BytesBuilder? bytes = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      if (bytes != null && bytes.length + chunk.length <= 4 * 1024 * 1024) {
        bytes.add(chunk);
      } else {
        bytes = null;
      }
      yield chunk;
    }
    if (bytes == null) return;
    try {
      final body = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (body is Map) {
        final failure = _UpstreamFormatFailure.fromEnvelope(body, statusCode);
        if (failure != null) throw failure;
        _cachedInputTokens = _readCachedInputTokens(body['usage']);
      }
    } on FormatException {
      // The SDK owns response validation.
    }
  }

  Stream<List<int>> _checkedStream(
    Stream<List<int>> stream,
    int statusCode,
    String? nonce,
  ) async* {
    // A comment has no SDK/model representation. Consume even malformed
    // variants locally, and accept only this request's increasing counter.
    const prefix = ': lite-oneapi-staged-v1 ';
    final progress = nonce != null && statusCode == 200
        ? RegExp(
            '^${RegExp.escape(prefix + nonce)} '
            r'([1-9][0-9]{0,6}) ([0-9]{1,10}) ([0-9]{1,10})$',
          )
        : null;
    var units = 0;
    var stagedMs = 0;
    await for (final line
        in stream.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.startsWith(prefix)) {
        final match = progress?.firstMatch(line);
        if (match != null && !_closed) {
          final next = int.parse(match[1]!);
          final received = int.parse(match[2]!);
          final staged = int.parse(match[3]!);
          if (next > units &&
              next <= 1024 * 1024 &&
              received >= stagedMs &&
              staged >= received) {
            units = next;
            stagedMs = staged;
            onStagedProgress!(units, received, staged);
          }
        }
        continue;
      }
      if (line.startsWith('data:')) {
        final data = line.substring(5).trim();
        Object? decoded;
        try {
          decoded = jsonDecode(data);
        } on FormatException {
          // Leave non-JSON data and the completion sentinel to the SDK.
        }
        if (decoded is Map &&
            (decoded['error'] != null || decoded['type'] == 'error')) {
          final failure = _UpstreamFormatFailure.fromEnvelope(
            decoded,
            statusCode,
          );
          if (failure != null) throw failure;
          final error = decoded['error'];
          final details = error is Map ? error : decoded;
          final message =
              details['message']?.toString() ??
              error?.toString() ??
              'Model provider stream error';
          throw RequestFailedException(message, 200);
        }
        if (decoded is Map) {
          _cachedInputTokens =
              _readCachedInputTokens(decoded['usage']) ?? _cachedInputTokens;
        }
      }
      yield utf8.encode('$line\n');
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    if (closeDelegate) delegate.close();
    if (ownsClient) timing?.closeClient();
  }
}

final class _UpstreamFormatFailure implements Exception {
  final int statusCode;
  final String? code;
  final String? reason;
  final String? finishReason;
  final ModelUsage? usage;

  _UpstreamFormatFailure(
    this.statusCode,
    this.code,
    this.reason,
    this.finishReason,
    this.usage,
  );

  static _UpstreamFormatFailure? fromEnvelope(Map body, int statusCode) {
    final error = body['error'];
    final details = error is Map ? error : body;
    if (details['type'] != upstreamFormatErrorCode) return null;
    final code = details['code'];
    // Some adapters encode the category only in "code: reason". Keep a
    // closed set of diagnostics, never the provider's free-form message.
    final reason = switch (details['message']) {
      'deepseek_dsml_format_error: truncated' => 'truncated',
      'deepseek_dsml_format_error: buffer_limit' => 'buffer_limit',
      _ => null,
    };
    final choices = body['choices'];
    final choice = choices is List ? choices.firstOrNull : null;
    final finish = choice is Map ? choice['finish_reason'] : null;
    final wireUsage = body['usage'];
    int? count(String key) {
      final value = wireUsage is Map ? wireUsage[key] : null;
      return value is int ? value : null;
    }

    return _UpstreamFormatFailure(
      statusCode,
      code is String && RegExp(r'^[a-zA-Z0-9_.-]{1,96}$').hasMatch(code)
          ? code
          : null,
      code == 'deepseek_dsml_format_error' ? reason : null,
      finish is String ? finish : null,
      wireUsage is Map
          ? ModelUsage(
              inputTokens: count('prompt_tokens'),
              outputTokens: count('completion_tokens'),
              totalTokens: count('total_tokens'),
              cachedInputTokens: _readCachedInputTokens(wireUsage),
            )
          : null,
    );
  }
}

int? _readCachedInputTokens(Object? usage) {
  if (usage is! Map) return null;
  final details = usage['prompt_tokens_details'];
  final inputTokens = usage['prompt_tokens'];
  for (final count in [
    if (details is Map) details['cached_tokens'],
    usage['prompt_cache_hit_tokens'],
  ]) {
    if (count is int &&
        count >= 0 &&
        (inputTokens is! int || count <= inputTokens)) {
      return count;
    }
  }
  return null;
}

/// Adapts SDK requests for OpenAI-compatible servers that still expect the
/// legacy `max_tokens` field instead of `max_completion_tokens`.
final class _LegacyMaxTokensHttpClient extends http.BaseClient {
  final http.Client delegate;
  final bool closeDelegate;

  _LegacyMaxTokensHttpClient(this.delegate, {required this.closeDelegate});

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    _rewriteMaxTokens(request);
    return delegate.send(request);
  }

  @override
  void close() {
    if (closeDelegate) delegate.close();
  }

  void _rewriteMaxTokens(http.BaseRequest request) {
    if (request is! http.Request) return;
    final contentType = request.headers['content-type'] ?? '';
    if (!contentType.toLowerCase().contains('application/json')) return;

    try {
      final decoded = jsonDecode(request.body);
      if (decoded is! Map || !decoded.containsKey('max_completion_tokens')) {
        return;
      }
      decoded['max_tokens'] = decoded.remove('max_completion_tokens');
      request.body = jsonEncode(decoded);
    } on FormatException {
      // The SDK only sends JSON for this adapter. Leave an unexpected body
      // untouched so the upstream client can report its normal error.
    }
  }
}

ModelProviderFailure? _modelAccessFailure(
  Object error, {
  required bool allowPreConnectRetry,
}) {
  if (error is ModelProviderFailure) return error;
  final status = error is RequestFailedException ? error.statusCode : null;
  final text =
      (error is RequestFailedException ? error.message : error.toString())
          .toLowerCase();
  // A DNS/pre-connect rejection proves no upstream model request was sent.
  // Generic 5xx, timeouts and interrupted streams remain outcome-unknown.
  final preConnect =
      text.contains('failed host lookup') ||
      text.contains('name or service not known') ||
      text.contains('nodename nor servname provided') ||
      text.contains('connection refused');
  if (preConnect) {
    return ModelProviderFailure(
      kind: ModelProviderFailureKind.transient,
      message: error.toString(),
      safeToFailover: allowPreConnectRetry,
      details: {
        'failureStage': 'before_provider_connect',
        if (status != null) 'statusCode': status,
      },
    );
  }
  final kind = switch (status) {
    401 || 403 => ModelProviderFailureKind.authenticationFailed,
    402 => ModelProviderFailureKind.billingRequired,
    404 => ModelProviderFailureKind.modelUnavailable,
    429 => ModelProviderFailureKind.rateLimited,
    408 || 500 || 502 || 503 || 504 => ModelProviderFailureKind.transient,
    _ => null,
  };
  if (kind == null) return null;
  return ModelProviderFailure(
    kind: kind,
    message: error.toString(),
    safeToFailover: const [401, 402, 403, 404, 429].contains(status),
    details: {'statusCode': status},
  );
}
