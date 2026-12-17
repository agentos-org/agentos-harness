import 'package:agentos_harness/agentos_harness_native.dart';

/// Publishes requests for the desktop UI. The server never opens a path or
/// executes a command on behalf of these tools.
final class DesktopPanelTools implements ToolCatalog {
  static const toolId = 'harness.desktop.panels';

  final provider = CallbackToolProvider([
    CallbackTool(
      definition: ToolDefinition(
        toolId: toolId,
        functionName: 'harness_show_file',
        riskLevel: ToolRiskLevel.safe,
        description:
            'Show the user a folder or preview a file in the desktop file manager. '
            'Use when the user wants to see a location or when presenting a file '
            'to the user, not for background reads. A relative path is resolved '
            'from the first workspace folder or from home if no workspace is set. '
            'Use an absolute path for a known location outside the workspace.',
        inputSchema: _schema({
          'path': {'type': 'string', 'minLength': 1, 'maxLength': 4096},
        }, 'path'),
      ),
      handler: (call) => {
        'desktopPanel': 'file',
        'path': _value(call, 'path', 4096),
        'status': 'requested',
      },
    ),
    CallbackTool(
      definition: ToolDefinition(
        toolId: toolId,
        functionName: 'harness_draft_terminal_command',
        riskLevel: ToolRiskLevel.safe,
        description:
            'Show an editable command in the desktop terminal for the user to '
            'review and run themselves. This does not run the command. Use only '
            'for commands the user should execute; omit directory to use the '
            'first workspace folder or home when there is no workspace.',
        inputSchema: _schema({
          'command': {'type': 'string', 'minLength': 1, 'maxLength': 16384},
          'directory': {'type': 'string', 'minLength': 1, 'maxLength': 4096},
        }, 'command'),
      ),
      handler: (call) => {
        'desktopPanel': 'terminal',
        'command': _value(call, 'command', 16384),
        if (call.functionCall.arguments['directory'] != null)
          'directory': _value(call, 'directory', 4096),
        'status': 'requested',
      },
    ),
  ], supportsProviderIdempotency: true);

  @override
  Future<void> refresh() async {}

  @override
  Future<ToolCatalogSnapshot> snapshot() async =>
      DecisionCoordinator.hasDesktopPanels
      ? provider.snapshot()
      : ToolCatalogSnapshot(tools: const [], createdAt: provider.createdAt);

  static Map<String, Object?> _schema(
    Map<String, Object?> properties,
    String requiredKey,
  ) => {
    'type': 'object',
    'properties': properties,
    'required': [requiredKey],
    'additionalProperties': false,
  };

  static String _value(CallbackToolCall call, String key, int limit) {
    final value = call.functionCall.arguments[key];
    if (value is! String ||
        value.trim().isEmpty ||
        value.length > limit ||
        value.contains('\u0000')) {
      throw FormatException('Invalid $key');
    }
    return value;
  }
}
