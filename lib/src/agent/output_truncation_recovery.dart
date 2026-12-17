import 'dart:convert';

import 'package:opentool_dart/opentool_client.dart';

import '../api/harness_result.dart';
import '../context/context_manager.dart';
import '../context/llm_config.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_receipts.dart';
import 'agent_loop.dart';
import 'content_part.dart';
import 'model_executor.dart';

/// The cursor lives in the same checkpoint as the last accepted tool exchange.
/// Retries of a logical turn have separate model receipts. Tool receipts keep
/// their original identity even when the model generates a new call ID.
final class OutputTruncationRecovery {
  static const marker = 'harnessOutputLimitRecovery';
  static const receiptKey = 'harnessConfirmedOperation';
  final String scope;
  final int workspaceVersion;
  final List<AgentMessage> history;
  final Set<String> nativeToolIds = {};
  String draft = '';
  String? interruptedTool;
  bool reduceThinking = false;
  int stage = 0;
  bool active = false;
  bool formatRetryUsed = false;

  OutputTruncationRecovery(AgentLoopRequest request, this.history)
    : scope =
          '${request.runId ?? request.turnId ?? request.threadId}:${request.stepId ?? "agent"}',
      workspaceVersion = request.workspaceBindingVersion {
    for (final m in history) {
      final legacyResume =
          m.metadata['scope'] == null &&
          !request.appendGoal &&
          request.initialTurnCount > 0;
      if (m.metadata[marker] == true &&
          (m.metadata['scope'] == scope || legacyResume)) {
        active = true;
        formatRetryUsed = m.metadata['formatRetryUsed'] == true;
        draft = m.metadata['draft'] as String? ?? '';
        interruptedTool = m.metadata['interruptedTool'] as String?;
        // Older stalled checkpoints saved neither the tool name nor reasoning use.
        reduceThinking =
            (m.metadata['reduceThinking'] as bool?) ??
            (m.metadata['stalled'] == true && draft.isEmpty);
        stage = m.metadata['stalled'] == true
            ? 0
            : (m.metadata['stage'] as int?) ?? 1;
        final ids = m.metadata['nativeToolIds'];
        if (ids is List) nativeToolIds.addAll(ids.whereType<String>());
      }
    }
    rememberNative(
      request.initialToolCalls.where(
        (r) => r.idempotencyKey?.startsWith('$scope:model:turn:') == true,
      ),
    );
    if (!active) history.removeWhere((m) => m.metadata[marker] == true);
  }

  bool rememberNative(Iterable<ToolCallRecord> records) {
    var advanced = false;
    for (final r in records) {
      if (r.sideEffectStatus != 'not_applicable' &&
          r.receiptStatus != 'not_attempted' &&
          r.sideEffectStatus != 'not_started') {
        if (nativeToolIds.add(r.toolId) &&
            r.status == 'completed' &&
            r.receiptStatus == 'completed') {
          advanced = true;
        }
      }
    }
    if (active) _save();
    return advanced;
  }

  void clear() {
    active = false;
    formatRetryUsed = false;
    interruptedTool = null;
    reduceThinking = false;
    stage = 0;
    nativeToolIds.clear();
    draft = '';
    history.removeWhere((m) => m.metadata[marker] == true);
  }

  void beginFormatRetry() {
    active = true;
    formatRetryUsed = true;
    _save();
  }

  void progress() {
    if (!active || (stage == 0 && interruptedTool == null && !reduceThinking)) {
      return;
    }
    interruptedTool = null;
    reduceThinking = false;
    stage = 0;
    _save();
  }

  void observeTruncation(ModelResponse response, List<ToolDefinition> exposed) {
    final metadata = response.message?.metadata;
    final name =
        metadata?['incompleteToolName'] ??
        (response.functionCalls.length == 1
            ? response.functionCalls.single.name
            : null);
    if (name is String && exposed.any((tool) => tool.functionName == name)) {
      interruptedTool = name;
    }
    final reasoning =
        metadata?['reasoningContent'] ?? metadata?['reasoningTokens'];
    if (reasoning is String &&
        reasoning.trim().isNotEmpty &&
        (metadata?['incompleteToolCall'] == true ||
            response.functionCalls.isNotEmpty ||
            response.message!.content.trim().isEmpty)) {
      reduceThinking = true;
    }
  }

  // Reuse the registered chat endpoint's existing UI thinking toggle only on
  // recovery requests. The bound config, output cap and explicit efforts survive.
  LLMConfig requestConfig(LLMConfig config) {
    final options = config.providerOptions;
    if (!active ||
        !reduceThinking ||
        config.provider != 'agentos' ||
        options == null ||
        options['modelKitEndpointProtocol'] != '/v1/chat/completions' ||
        (options['enableThinking'] ?? options['enableReasoning']) != true ||
        options['reasoningEffort'] != null ||
        options['reasoning_effort'] != null) {
      return config;
    }
    return config.copyWith(
      providerOptions: {
        ...options,
        'enableThinking': false,
        'enableReasoning': false,
      },
    );
  }

  SelectedToolSet focusTools(SelectedToolSet selected, Set<String> required) {
    final name = interruptedTool;
    // Reopen alternatives on the last adjustment if the focused action still
    // could not fit. Only ever narrow the selector's authorized result.
    if (!active ||
        stage >= 2 ||
        name == null ||
        !selected.tools.any((tool) => tool.functionName == name)) {
      return selected;
    }
    final tools = selected.tools
        .where((t) => t.functionName == name || required.contains(t.toolId))
        .toList();
    final names = tools.map((t) => t.functionName).toSet();
    return SelectedToolSet(
      tools: tools,
      routesByFunctionName: Map.fromEntries(
        selected.routesByFunctionName.entries.where(
          (e) => names.contains(e.key),
        ),
      ),
      estimatedSchemaTokens: tools.fold(
        0,
        (total, t) => total + t.estimatedSchemaTokens,
      ),
      hasMoreCandidates:
          selected.hasMoreCandidates || tools.length < selected.tools.length,
      missingRequiredToolIds: selected.missingRequiredToolIds,
      selectionMetadata: {
        ...selected.selectionMetadata,
        'outputRecoveryTool': name,
      },
    );
  }

  bool adjust() {
    active = true;
    if (stage >= 2) {
      _save(stalled: true);
      return false;
    }
    stage++;
    _save();
    return true;
  }

  String get instruction {
    final formatInstruction = formatRetryUsed
        ? 'A prior upstream response was invalid. Its calls were not executed. '
              'Use the API tool-call fields for a complete call, or answer with text. '
        : '';
    final action = stage == 2
        ? 'Reduce the next step further. Choose one item or one small range. '
              'Use only its required arguments. If no tool is needed, give the shortest complete answer.'
        : 'Split large writes or other work into independently verifiable steps. '
              'Make one small complete tool call, wait for its result, then take the next step. '
              'For a text answer, give a concise complete response.';
    if (draft.isNotEmpty) {
      return '${formatInstruction}Continue the saved answer immediately after its last complete line or sentence. '
          'Only write the remaining text. '
          '${stage >= 2 ? "Finish the remainder in one brief paragraph." : "Keep the remaining answer concise."}';
    }
    if (interruptedTool != null) {
      return '${formatInstruction}The last tool arguments were cut off before execution. '
          'Skip the preamble. Produce one complete, schema-valid call for the smallest useful unit. '
          'Keep required identifiers and omit optional detail. Use a minimal first write and a subsequent '
          'update only if the available tools support updates. '
          '${stage >= 2 ? "If that call still cannot fit, choose a different supported approach." : ""}';
    }
    return '${formatInstruction}Continue from confirmed results. Discard unfinished tool arguments. '
        'Reuse returned IDs and completed work. Keep reasoning brief. $action'
        '${nativeToolIds.isEmpty ? "" : " Provider operations already recorded for ${nativeToolIds.join(", ")} are withheld to avoid repeating them."}';
  }

  ContextContribution get contribution => ContextContribution(
    contributionId: 'harness-output-recovery',
    role: AgentMessageRole.system,
    required: true,
    content: instruction,
  );

  void _save({bool stalled = false}) {
    history.removeWhere((m) => m.metadata[marker] == true);
    history.add(
      AgentMessage(
        role: AgentMessageRole.system,
        content: instruction,
        metadata: {
          marker: true,
          'scope': scope,
          'stage': stage,
          if (formatRetryUsed) 'formatRetryUsed': true,
          'reduceThinking': reduceThinking,
          if (interruptedTool != null) 'interruptedTool': interruptedTool,
          if (stalled) 'stalled': true,
          if (draft.isNotEmpty) 'draft': draft,
          if (nativeToolIds.isNotEmpty) 'nativeToolIds': nativeToolIds.toList(),
        },
      ),
    );
  }

  /// Only complete lines/sentences of visible prose are accepted. Never join
  /// truncated tool JSON, protocol markup or private reasoning to a final answer.
  bool saveText(ModelResponse response) {
    final message = response.message;
    if (message == null ||
        response.functionCalls.isNotEmpty ||
        response.toolCalls.isNotEmpty ||
        message.metadata['incompleteToolCall'] == true ||
        message.metadata['functionCalls'] != null) {
      return false;
    }
    final text = message.content;
    final end = RegExp(r'(?:[。！？]|[.!?](?=\s|$)|\n)\s*')
        .allMatches(text)
        .lastOrNull
        ?.end;
    if (end == null) return false;
    final piece = text.substring(0, end);
    if (piece.trim().isEmpty || draft.contains(piece.trim())) return false;
    draft = _join(piece);
    active = true;
    stage = 0;
    _save();
    return true;
  }

  String _join(String text) {
    if (text.startsWith(draft)) return text;
    // The model may echo the tail supplied with its continuation request.
    final tail = draftTail;
    for (
      var n = tail.length < text.length ? tail.length : text.length;
      n >= 8;
      n--
    ) {
      if (tail.endsWith(text.substring(0, n))) return draft + text.substring(n);
    }
    if (RegExp(r'[.!?]$').hasMatch(draft) &&
        RegExp(r'^[A-Za-z0-9]').hasMatch(text)) {
      return '$draft $text';
    }
    return draft + text;
  }

  String get draftTail {
    final offset = draft.length - 768;
    if (offset <= 0) return draft;
    final code = draft.codeUnitAt(offset);
    return draft.substring(
      code >= 0xdc00 && code <= 0xdfff ? offset - 1 : offset,
    );
  }

  AgentMessage finishText(AgentMessage message) => draft.isEmpty
      ? message
      : AgentMessage(
          role: message.role,
          content: _join(message.content),
          contentParts: message.contentParts
              .where((part) => part is! TextContentPart)
              .toList(),
          metadata: message.metadata,
        );

  void discardDraft() {
    if (draft.isEmpty) return;
    draft = '';
    _save();
  }

  Map<String, Object?> receipt(
    String key,
    FunctionCall call, {
    bool mayChangeState = false,
  }) => {
    receiptKey: key,
    if (mayChangeState) 'mayChangeState': true,
    'argumentsHash': toolCallArgumentsFingerprint(call),
    'workspaceVersion': workspaceVersion,
  };

  /// Resolve a past operation against the run's tool ledger. A tool
  /// message or a model-supplied call ID on its own is insufficient.
  AgentMessage? previousResult(
    FunctionCall call,
    String toolId,
    List<ToolCallRecord> ledger, {
    required bool reusable,
  }) {
    if (!active) return null;
    final hash = toolCallArgumentsFingerprint(call);
    final records = {
      for (final record in ledger)
        if (record.idempotencyKey?.startsWith('$scope:turn:') == true)
          record.idempotencyKey: record,
    };
    final legacyById = {
      for (final record in records.values) record.callId: record,
    };
    var readsAreCurrent = true;
    for (var i = history.length - 1; i >= 0; i--) {
      final m = history[i];
      if (m.role != AgentMessageRole.tool ||
          m.metadata['replayedFrom'] != null) {
        continue;
      }
      final key = m.metadata[receiptKey];
      final record = key == null
          ? legacyById.remove(m.toolCallId)
          : records[key];
      if (record == null || record.callId != m.toolCallId) continue;
      if (m.metadata['toolId'] != null &&
          record.toolId != m.metadata['toolId']) {
        continue;
      }
      final uncertain =
          record.sideEffectStatus == 'unknown' ||
          record.receiptStatus == 'unknown' ||
          record.receiptStatus == 'pending';
      if (!uncertain &&
          (record.status != 'completed' ||
              record.receiptStatus != 'completed')) {
        continue;
      }
      final mutates =
          uncertain ||
          record.sideEffectStatus == 'completed' ||
          m.metadata['mayChangeState'] == true;
      if (record.toolId == toolId &&
          record.functionName == call.name &&
          (key == null || m.metadata['workspaceVersion'] == workspaceVersion) &&
          (m.metadata['argumentsHash'] ?? _legacyHash(i, record)) == hash) {
        if (uncertain) {
          return AgentMessage(
            role: AgentMessageRole.tool,
            toolCallId: record.callId,
            content: 'The previous call has an unconfirmed outcome. Check its status before any further write.',
            metadata: {
              'unconfirmed': true,
              'sourceReceipt': record.idempotencyKey,
            },
          );
        }
        if (reusable || mutates) return m;
        if (!readsAreCurrent) return null;
        // Polling an active job is a fresh observation, even with identical arguments.
        try {
          if (isActiveToolPoll(call.name, jsonDecode(m.content))) return null;
        } on FormatException {
          // Some tool output is plain text.
        }
        return m;
      }
      if (mutates) readsAreCurrent = false;
    }
    return null;
  }

  String? _legacyHash(int resultIndex, ToolCallRecord record) {
    for (var i = resultIndex - 1; i >= 0; i--) {
      final message = history[i];
      if (message.role != AgentMessageRole.assistant) continue;
      final calls = message.metadata['functionCalls'];
      if (calls is! List) return null;
      for (final raw in calls.whereType<Map>()) {
        if (raw['id'] == record.callId &&
            raw['name'] == record.functionName &&
            raw['arguments'] is Map) {
          return toolCallArgumentsFingerprint(
            FunctionCall(
              id: record.callId,
              name: record.functionName,
              arguments: Map<String, dynamic>.from(raw['arguments'] as Map),
            ),
          );
        }
      }
      return null;
    }
    return null;
  }
}
