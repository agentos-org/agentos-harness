import '../context/llm_config.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_policy.dart';
import 'model_capabilities.dart';

const subagentToolId = '__harness_subagent';
const subagentFunctionName = 'harness_delegate_task';

/// An enabled model from the host's current settings. The public metadata is
/// kept apart from credentials, which are bound by profile ID in LLMConfig.
final class SubagentModel {
  final String id;
  final String name;
  final String source;
  final String model;
  final String baseUrl;
  final int contextWindowSize;
  final int maxTokens;
  final bool supportsToolCall;
  final bool supportsReasoning;
  final bool supportsStreaming;
  final bool enableReasoning;
  final bool stream;
  final double temperature;
  final double topP;

  const SubagentModel({
    required this.id,
    required this.name,
    required this.source,
    required this.model,
    required this.baseUrl,
    required this.contextWindowSize,
    required this.maxTokens,
    required this.supportsToolCall,
    required this.supportsReasoning,
    required this.supportsStreaming,
    required this.enableReasoning,
    required this.stream,
    required this.temperature,
    required this.topP,
  });

  static List<SubagentModel> fromConfig(LLMConfig config) {
    final raw = config.providerOptions?['subagentModels'];
    if (raw is! List) return const [];
    final result = <SubagentModel>[];
    final seen = <String>{};
    for (final entry in raw.whereType<Map>()) {
      final id = entry['id'];
      final model = entry['model'];
      final source = entry['source'];
      final baseUrl = entry['baseUrl'];
      final window = entry['contextWindowSize'];
      if (id is! String ||
          id.trim().isEmpty ||
          !seen.add(id) ||
          model is! String ||
          model.trim().isEmpty ||
          (source != 'agentos' &&
              source != 'manual' &&
              source != 'current-account') ||
          baseUrl is! String ||
          window is! num ||
          window <= 0 ||
          entry['supportsToolCall'] is! bool) {
        continue;
      }
      if (source != 'current-account') {
        final uri = Uri.tryParse(baseUrl);
        if (uri == null ||
            !const {'http', 'https'}.contains(uri.scheme) ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          continue;
        }
      }
      // The current-account provider is only valid for remotely bound runs;
      // it must never fall through to a local provider or vice versa.
      if ((source == 'current-account') !=
          (config.provider == 'agentos-current-account')) {
        continue;
      }
      // Never send one provider's credentials to a different endpoint.
      if (source == 'agentos' &&
          config.auxiliaryCredentials?[id] == null &&
          !(config.provider == 'agentos' &&
              config.baseUrl == baseUrl &&
              config.apiKey != null)) {
        continue;
      }
      final tokens = entry['maxTokens'];
      final temperature = entry['temperature'];
      final topP = entry['topP'];
      result.add(
        SubagentModel(
          id: id,
          name:
              entry['name'] is String &&
                  (entry['name'] as String).trim().isNotEmpty
              ? entry['name'] as String
              : model,
          source: source as String,
          model: model,
          baseUrl: baseUrl,
          contextWindowSize: window.toInt(),
          maxTokens: tokens is num && tokens > 0 ? tokens.toInt() : 4096,
          supportsToolCall: entry['supportsToolCall'] == true,
          supportsReasoning: entry['supportsReasoning'] == true,
          supportsStreaming: entry['supportsStreaming'] == true,
          enableReasoning:
              entry['supportsReasoning'] == true &&
              entry['enableReasoning'] == true,
          stream:
              entry['supportsStreaming'] == true && entry['stream'] != false,
          temperature: temperature is num && temperature >= 0
              ? temperature.toDouble()
              : 0.7,
          topP: topP is num && topP > 0 && topP <= 1 ? topP.toDouble() : 1,
        ),
      );
    }
    return result;
  }

  ModelCapabilities get capabilities => ModelCapabilities(
    supportsReasoning: supportsReasoning,
    supportsToolCall: supportsToolCall,
    supportsStreaming: supportsStreaming,
    contextWindowSize: contextWindowSize,
  );

  LLMConfig configFor(LLMConfig parent) => LLMConfig(
    provider: source == 'current-account'
        ? 'agentos-current-account'
        : source == 'agentos'
        ? 'agentos'
        : 'openai-compatible',
    baseUrl: baseUrl,
    apiKey: source == 'agentos'
        ? (parent.auxiliaryCredentials?[id] ??
              (parent.provider == 'agentos' && parent.baseUrl == baseUrl
                  ? parent.apiKey
                  : null))
        : ((source == 'manual' &&
                  parent.provider == 'openai-compatible' &&
                  parent.baseUrl == baseUrl)
              ? parent.apiKey
              : null),
    model: model,
    maxTokens: maxTokens,
    contextWindowSize: contextWindowSize,
    temperature: temperature,
    topP: topP,
    supportsToolCall: supportsToolCall,
    supportsReasoning: supportsReasoning,
    providerOptions: {
      if (source == 'agentos' || source == 'current-account')
        'modelKitCapabilities': capabilities.toJson()
          ..['maxOutputTokens'] = maxTokens,
      'stream': stream,
      'enableReasoning': enableReasoning,
      'enableThinking': enableReasoning,
      'visionAssistance': {'mode': 'off', 'models': <Object?>[]},
    },
  );
}

ToolDefinition subagentDefinition(
  List<SubagentModel> models, {
  required String mainModel,
}) => ToolDefinition(
  toolId: subagentToolId,
  functionName: subagentFunctionName,
  riskLevel: ToolRiskLevel.safe,
  description:
      'Delegate a bounded, independent subtask to a separate agent. '
      'Use this when a distinct investigation, review, or implementation can '
      'help the user request; do not delegate trivial work. The subagent works '
      'under the same permissions and returns its findings. Include all context '
      'it needs. Choose an enabled model based only on the listed capabilities '
      'and explain your choice; the main conversation keeps its own model ($mainModel). '
      'Prefer a different model when its listed capabilities suit the task; '
      'do not invent claims about quality, speed or cost. A model without tool '
      'support can only work from the context supplied, and must not be chosen '
      'for a task requiring tools. '
      'Enabled models: ${models.map((m) => '${m.id}: ${m.name} (${m.model}, context ${m.contextWindowSize}, tools ${m.supportsToolCall}, reasoning ${m.supportsReasoning})').join('; ')}',
  inputSchema: {
    'type': 'object',
    'properties': {
      'task': {
        'type': 'string',
        'description': 'Self-contained delegated task and necessary context.',
      },
      'modelId': {'type': 'string', 'enum': models.map((m) => m.id).toList()},
      'reason': {
        'type': 'string',
        'description': 'Why this model is suitable for this task, based on available information.',
      },
    },
    'required': ['task', 'modelId', 'reason'],
    'additionalProperties': false,
  },
);
