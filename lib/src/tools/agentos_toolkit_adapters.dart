import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:opentool_dart/opentool_client.dart';
import 'package:path/path.dart' as path;

import 'tool_catalog.dart';
import 'tool_function_naming.dart';
import 'tool_router.dart';
import 'tool_result.dart';
import 'tool_runtime.dart';
import 'opentool_schema_exporter.dart';
import '../workspace/workspace.dart';

/// A small AgentOS ToolKit adapter for the native Harness runtime.
///
/// The web app uses `agentos-sdk-ts` directly. The Dart process uses the same
/// AgentOS gateway contract over HTTP so the Harness never needs to start or
/// talk to the legacy OpenTool daemon. Registration is intentionally kept in
/// this adapter so a local gateway being unavailable does not prevent the
/// Harness HTTP service from starting.
final class AgentOSToolkitClient
    implements
        ToolCatalog,
        ToolRuntime,
        WorkspaceAwareToolRuntime,
        WorkspaceToolApprovalRuntime {
  static const _schemaExporter = OpenToolSchemaExporter();
  static const defaultBaseUrl = 'http://127.0.0.1:8888';
  static const defaultBundleId = 'com.litevar.agentosHarness';

  final Uri baseUri;
  final String bundleId;
  final Duration requestTimeout;

  /// Execution has its own budget; catalog requests should stay short.
  /// The Harness tool deadline can impose a shorter per-run limit.
  final Duration callTimeout;
  final http.Client _httpClient;
  final Map<String, OpenTool> _specificationsByToolId = {};

  String? _bearerToken;
  ToolCatalogSnapshot _snapshot = ToolCatalogSnapshot(
    tools: const [],
    createdAt: DateTime.utc(1970, 1, 1),
  );
  Future<void>? _refreshing;
  Object? _lastError;
  final Set<String> _workspaceFileToolIds = <String>{};
  final Map<String, _ThreadWorkspaceDirectory> _threadWorkspaceDirectories =
      <String, _ThreadWorkspaceDirectory>{};

  AgentOSToolkitClient({
    String? baseUrl,
    String? bundleId,
    String? bearerToken,
    this.requestTimeout = const Duration(seconds: 5),
    this.callTimeout = const Duration(minutes: 5),
    http.Client? httpClient,
  }) : baseUri = _normalizeBaseUri(baseUrl ?? defaultBaseUrl),
       bundleId = bundleId ?? defaultBundleId,
       _bearerToken = _nonBlank(bearerToken),
       _httpClient = httpClient ?? http.Client();

  String? get bearerToken => _bearerToken;

  Object? get lastError => _lastError;

  /// Registers this native client and refreshes the AgentOS ToolKit catalog.
  ///
  /// A failed registration/catalog refresh is recorded and swallowed. The
  /// server can therefore come up before AgentOS Desktop or another gateway
  /// is available; a later explicit refresh can try again.
  Future<void> initialize() async {
    try {
      await _ensureBearerToken();
      await refresh();
    } catch (error) {
      _lastError = error;
      _snapshot = ToolCatalogSnapshot(
        tools: const [],
        createdAt: DateTime.now().toUtc(),
      );
    }
  }

  @override
  Future<void> refresh() {
    final activeRefresh = _refreshing;
    if (activeRefresh != null) return activeRefresh;

    late Future<void> refreshOperation;
    refreshOperation = _refresh().whenComplete(() {
      if (identical(_refreshing, refreshOperation)) _refreshing = null;
    });
    _refreshing = refreshOperation;
    return refreshOperation;
  }

  @override
  Future<ToolCatalogSnapshot> snapshot() async => _snapshot;

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    _validateArguments(toolId, functionCall);
    await _ensureBearerToken();
    return _dispatchCall(toolId, functionCall);
  }

  Future<ToolReturn> _dispatchCall(
    String toolId,
    FunctionCall functionCall, {
    ToolExecutionContext? context,
  }) async {
    context?.cancellation?.throwIfCancelled();
    context?.validateAuthorization?.call();
    final specification = _specificationsByToolId[toolId];
    final streamingOnly =
        specification?.functions.any(
          (function) =>
              function.name == functionCall.name &&
              function.return_ == null &&
              function.stream?.isNotEmpty == true,
        ) ??
        false;
    if (streamingOnly) {
      final events = <Map<String, dynamic>>[];
      var storedLength = 0;
      var truncated = false;
      ToolReturn? lastResult;
      await _streamCall(toolId, functionCall, (event, returned) async {
        if (event == EventType.START || event == EventType.DATA) {
          await context?.reportProgress(
            ToolProgress(
              event: event,
              data: Map<String, Object?>.from(returned.result),
            ),
          );
          final entry = <String, dynamic>{
            'event': event,
            'result': returned.result,
          };
          final length = jsonEncode(entry).length;
          if (storedLength + length <= 256 * 1024 && events.length < 1024) {
            events.add(entry);
            storedLength += length;
            if (event == EventType.DATA) lastResult = returned;
          } else {
            truncated = true;
          }
        }
      }, context: context);
      return ToolReturn(
        id: functionCall.id,
        result: {
          ...?lastResult?.result,
          'streamEvents': events,
          if (truncated) 'streamEventsTruncated': true,
        },
      );
    }
    final response = _asMap(
      await _requestJson(
        '/toolkit/${Uri.encodeComponent(toolId)}/call',
        method: 'POST',
        body: functionCall.toJson(),
        authenticated: true,
        timeout: callTimeout,
        cancellation: context?.cancellation,
      ),
    );
    final returned = _toolReturn(response, fallbackId: functionCall.id);
    ToolResultFailure.check(returned.result);
    return returned;
  }

  @override
  Future<WorkspaceFileAccess?> workspaceApprovalFor(
    String toolId,
    FunctionCall call,
    ToolExecutionContext context,
  ) async {
    final workspace = context.workspaceContext;
    if (_isProjectWorkspace(workspace) && _isPtySpawn(toolId, call.name)) {
      return (
        call: await _resolvePtyCall(call, workspace!),
        requiresApproval: null,
      );
    }
    try {
      return await _externalFileCall(toolId, call, context);
    } on ArgumentError {
      // Ordinary tool validation reports invalid paths as tool errors.
      return null;
    } on FileSystemException {
      return null;
    }
  }

  Future<WorkspaceFileAccess?> _externalFileCall(
    String toolId,
    FunctionCall call,
    ToolExecutionContext context,
  ) async {
    final workspace = context.workspaceContext;
    if (workspace == null || !workspace.accessPolicy.allowExternalFileAccess) {
      return null;
    }
    final title = _specificationsByToolId[toolId]?.info.title;
    final isTextEditor = _isTextFileEditor(title);
    final isRead =
        isTextEditor && call.name == 'read' ||
        _workspaceFileToolIds.contains(toolId) &&
            const {'ls', 'tree', 'file_stat'}.contains(call.name);
    final isWrite = isTextEditor && const {'write', 'edit'}.contains(call.name);
    final requested = call.arguments['path'];
    if ((!isRead && !isWrite) ||
        requested is! String ||
        requested.trim().isEmpty) {
      return null;
    }

    final paths = path.context;
    final base = isTextEditor
        ? workspace.workingDirectory
        : _currentWorkspaceDirectory(context, workspace);
    final home =
        Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    final expanded = requested.startsWith('~/') && home != null
        ? paths.join(home, requested.substring(2))
        : requested;
    final candidate = paths.normalize(
      paths.isAbsolute(expanded) ? expanded : paths.join(base, expanded),
    );
    final resolved = await _resolveWorkspacePath(paths, candidate);
    if (_isWorkspacePathInRoots(paths, workspace.canonicalRoots, candidate) &&
        _isWorkspacePathInRoots(paths, workspace.canonicalRoots, resolved)) {
      return null;
    }

    final treeDepth = call.arguments['max_depth'];
    final recursive =
        call.name == 'tree' && treeDepth != null && treeDepth != 0;
    final arguments = {...call.arguments, 'path': resolved};
    if (call.name == 'tree' && treeDepth == null) arguments['max_depth'] = 0;

    return (
      call: FunctionCall(id: call.id, name: call.name, arguments: arguments),
      requiresApproval:
          isWrite ||
          recursive ||
          !_userRequestedExternalRead(
            context.userWorkspaceInput,
            call.name,
            candidate,
            resolved,
            home,
          ),
    );
  }

  bool _userRequestedExternalRead(
    String? input,
    String operation,
    String candidate,
    String resolved,
    String? home,
  ) {
    if (input == null ||
        candidate != resolved ||
        RegExp(
          r"\b(?:not|never|avoid|don.t)\b|不要|禁止|不能|别读",
          caseSensitive: false,
        ).hasMatch(input)) {
      return false;
    }
    final variants = [
      candidate,
      if (home != null && path.isWithin(home, candidate))
        '~/${path.relative(candidate, from: home)}',
    ];
    if (home != null &&
        const {'tree', 'ls'}.contains(operation) &&
        path.dirname(candidate) == path.join(home, 'Downloads')) {
      final folder = RegExp.escape(path.basename(candidate));
      final namedDownload = RegExp(
        r'(?:下载文件夹|Downloads)\s*(?:中|里|下)[，,、\s]*(?:有\s*)?(?:一个\s*)?' +
            r'''[`"“']?''' +
            folder +
            r'''[`"”']?\s*(?:子)?(?:文件夹|目录)''',
      );
      if (namedDownload.hasMatch(input) &&
          RegExp(r'图片|素材|文件|查看|列出').hasMatch(input)) {
        return true;
      }
    }
    final verb = operation == 'read'
        ? r'\b(?:read|open|use|load|import|copy)\b|读取|读一下|打开|使用|导入|复制'
        : r'\b(?:inspect|list|scan|stat)\b|查看|盘点|列出|扫描';
    return variants.any(
      (value) => RegExp(
        '(?:$verb)' +
            r'''[\s:`"“']*''' +
            '(${RegExp.escape(value)})' +
            r'''(?=$|[\s`"”'，。；！？])''',
        caseSensitive: false,
      ).allMatches(input).any((match) => match.group(1) == value),
    );
  }

  bool _isTextFileEditor(String? title) =>
      title == 'Text File Edit' || title == 'TextFileEdit';

  static bool _isPtySpawnFunction(String? title, String name) =>
      title == 'PTY Server' && const {'spawn', 'spawnAndAttach'}.contains(name);

  bool _isPtySpawn(String toolId, String name) {
    final specification = _specificationsByToolId[toolId];
    return _isPtySpawnFunction(specification?.info.title, name) &&
        specification!.functions.any(
          (function) =>
              function.name == name &&
              function.parameters.any((parameter) => parameter.name == 'cwd'),
        );
  }

  // Desktop and shared hosts can supply a fallback context for unbound chats.
  static bool _isProjectWorkspace(WorkspaceExecutionContext? workspace) =>
      workspace != null &&
      !const {
        'harness-local-filesystem',
        'harness-default',
        'harness-app-default',
      }.contains(workspace.workspaceId);

  Future<String> _resolvePtyDirectory(
    Map<String, Object?> arguments,
    WorkspaceExecutionContext workspace,
  ) async {
    final supplied = arguments.containsKey('cwd') ? arguments['cwd'] : '.';
    if (supplied is! String || supplied.contains('\u0000')) {
      throw ArgumentError('PTY cwd must be a directory path');
    }
    if (!path.isAbsolute(workspace.workingDirectory)) {
      throw ArgumentError('PTY workspace working directory must be absolute');
    }
    // A blank string is the same as omitting cwd. Use '.' so the default
    // directory goes through the same root and symlink checks.
    final cwd = await _resolveWorkspacePathArgument(
      supplied.trim().isEmpty ? '.' : supplied,
      workspace,
      baseDirectory: workspace.workingDirectory,
    );
    if (await FileSystemEntity.type(cwd) != FileSystemEntityType.directory) {
      throw ArgumentError('PTY cwd must be an existing directory');
    }
    return cwd;
  }

  Future<String?> _checkPtyDirectory(
    Map<String, Object?> arguments,
    WorkspaceExecutionContext workspace,
  ) async {
    if (!_isProjectWorkspace(workspace)) return null;
    try {
      await _resolvePtyDirectory(arguments, workspace);
      return null;
    } on ArgumentError catch (error) {
      return error.message?.toString() ?? 'Invalid PTY working directory';
    } on FileSystemException {
      return 'Could not resolve the PTY working directory';
    }
  }

  Future<FunctionCall> _resolvePtyCall(
    FunctionCall call,
    WorkspaceExecutionContext workspace,
  ) async => FunctionCall(
    id: call.id,
    name: call.name,
    arguments: {
      ...call.arguments,
      'cwd': await _resolvePtyDirectory(call.arguments, workspace),
    },
  );

  @override
  Future<ToolReturn> callWithExecutionContext(
    String toolId,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  }) async {
    final workspace = context.workspaceContext;
    final prepared = context.preparedWorkspaceCall;
    final projectPty =
        _isPtySpawn(toolId, functionCall.name) &&
        _isProjectWorkspace(workspace);
    if (prepared != null && !projectPty) {
      throw ArgumentError(
        'The prepared PTY workspace or tool changed before dispatch',
      );
    }
    _validateArguments(toolId, functionCall);
    if (projectPty) {
      await _ensureBearerToken();
      context.cancellation?.throwIfCancelled();
      context.validateAuthorization?.call();
      await _validateWorkspacePaths(
        Map.of(functionCall.arguments)..remove('cwd'),
        workspace!,
        baseDirectory: workspace.workingDirectory,
      );
      final resolved = await _resolvePtyCall(functionCall, workspace);
      final expected = prepared ?? context.approvedWorkspaceCall;
      if (expected != null &&
          (expected.id != resolved.id ||
              (expected.name != resolved.name &&
                  !_snapshot.tools.any(
                    (definition) =>
                        definition.toolId == toolId &&
                        definition.targetFunctionName == resolved.name &&
                        definition.functionName == expected.name,
                  )) ||
              jsonEncode(expected.arguments) !=
                  jsonEncode(resolved.arguments))) {
        throw ArgumentError('PTY working directory changed before dispatch');
      }
      if (!_isPtySpawn(toolId, functionCall.name)) {
        throw ArgumentError('The PTY tool changed before dispatch');
      }
      return _dispatchCall(toolId, resolved, context: context);
    }
    if (workspace == null) {
      await _ensureBearerToken();
      return _dispatchCall(toolId, functionCall, context: context);
    }
    final external = await _externalFileCall(toolId, functionCall, context);
    final approved = context.approvedWorkspaceCall;
    if (external != null || approved != null) {
      if (external == null ||
          (approved != null &&
              (approved.id != functionCall.id ||
                  (approved.name != functionCall.name &&
                      !_snapshot.tools.any(
                        (definition) =>
                            definition.toolId == toolId &&
                            definition.targetFunctionName ==
                                functionCall.name &&
                            definition.functionName == approved.name,
                      )) ||
                  jsonEncode(approved.arguments) !=
                      jsonEncode(external.call.arguments))) ||
          (external.requiresApproval == true && approved == null)) {
        throw ArgumentError(
          'Workspace file access requires approval for the current target',
        );
      }
      await _ensureBearerToken();
      final current = await _externalFileCall(toolId, functionCall, context);
      if (current == null ||
          jsonEncode(current.call.arguments) !=
              jsonEncode(external.call.arguments) ||
          (current.requiresApproval == true && approved == null)) {
        throw ArgumentError('Workspace file target changed before dispatch');
      }
      context.validateAuthorization?.call();
      return _dispatchCall(toolId, current.call, context: context);
    }

    final isWorkspaceFileTool = _workspaceFileToolIds.contains(toolId);
    final currentDirectory = _currentWorkspaceDirectory(context, workspace);
    final functionName = functionCall.name.trim().toLowerCase();
    if (isWorkspaceFileTool) {
      if (functionName == 'pwd') {
        return ToolReturn(
          id: functionCall.id,
          result: <String, dynamic>{'cwd': currentDirectory},
        );
      }
      if (functionName == 'search_scope') {
        return ToolReturn(
          id: functionCall.id,
          result: <String, dynamic>{
            'cwd': currentDirectory,
            'default_folder': currentDirectory,
            'recoll_confdir': null,
            'recoll_extra_dbs': const <String>[],
            'folder_arg_overrides_default': true,
          },
        );
      }
      if (functionName == 'cd') {
        final requestedPath = functionCall.arguments['path'];
        if (requestedPath is! String || requestedPath.trim().isEmpty) {
          throw ArgumentError('cd requires a non-empty path');
        }
        final nextDirectory = await _resolveWorkspacePathArgument(
          requestedPath,
          workspace,
          baseDirectory: currentDirectory,
        );
        if (await FileSystemEntity.type(nextDirectory) !=
            FileSystemEntityType.directory) {
          throw ArgumentError('cd target is not a directory in this workspace');
        }
        final threadId = context.threadId;
        if (threadId != null && threadId.isNotEmpty) {
          _threadWorkspaceDirectories[threadId] = _ThreadWorkspaceDirectory(
            workspaceId: workspace.workspaceId,
            workspaceRevision: workspace.workspaceRevision,
            workspaceBindingVersion: context.workspaceBindingVersion,
            canonicalRoot: workspace.canonicalRoot,
            directory: nextDirectory,
          );
        }
        return ToolReturn(
          id: functionCall.id,
          result: <String, dynamic>{'cwd': nextDirectory},
        );
      }
    }

    Map<String, dynamic> arguments = Map<String, dynamic>.from(
      functionCall.arguments,
    );
    if (isWorkspaceFileTool) {
      if (functionName == 'ls' || functionName == 'tree') {
        arguments.putIfAbsent('path', () => currentDirectory);
      } else if (functionName == 'file') {
        arguments.putIfAbsent('folder', () => currentDirectory);
      }
      arguments = await _resolveWorkspacePathValues(
        arguments,
        workspace,
        baseDirectory: currentDirectory,
      ) as Map<String, dynamic>;
    } else if (_isTextFileEditor(_specificationsByToolId[toolId]?.info.title)) {
      arguments = await _resolveWorkspacePathValues(
        arguments,
        workspace,
        baseDirectory: workspace.workingDirectory,
      ) as Map<String, dynamic>;
    } else {
      await _validateWorkspacePaths(
        arguments,
        workspace,
        baseDirectory: workspace.workingDirectory,
      );
    }

    await _ensureBearerToken();
    context.validateAuthorization?.call();
    return _dispatchCall(
      toolId,
      FunctionCall(
        id: functionCall.id,
        name: functionCall.name,
        arguments: arguments,
      ),
      context: context,
    );
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {
    _validateArguments(toolId, functionCall);
    await _ensureBearerToken();
    await _streamCall(toolId, functionCall, onEvent);
  }

  Future<void> _streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent, {
    ToolExecutionContext? context,
  }) async {
    context?.cancellation?.throwIfCancelled();
    final request = http.AbortableRequest(
      'POST',
      _uri('/toolkit/${Uri.encodeComponent(toolId)}/streamCall'),
      abortTrigger: context?.cancellation?.whenCancelled,
    );
    request.headers.addAll({
      'accept': 'text/event-stream',
      'content-type': 'application/json',
      'authorization': 'Bearer $_bearerToken',
    });
    request.body = jsonEncode(functionCall.toJson());
    final response = await _httpClient.send(request).timeout(requestTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AgentOSToolkitException(
        'AgentOS tool stream failed (${response.statusCode})',
      );
    }
    var event = '';
    final data = <String>[];
    var done = false;
    Future<void> flush() async {
      final eventType = event;
      event = '';
      if (data.isEmpty) return;
      final decoded = _asMap(jsonDecode(data.join('\n')));
      data.clear();
      if (eventType == EventType.ERROR || decoded['error'] != null) {
        throw AgentOSToolkitException(
          'AgentOS tool stream failed: ${decoded['error'] ?? decoded}',
        );
      }
      final returned = _toolReturn(decoded, fallbackId: functionCall.id);
      ToolResultFailure.check(returned.result);
      await onEvent(eventType, returned);
      if (eventType == EventType.DONE) done = true;
    }

    await for (final line
        in response.stream
            .timeout(callTimeout)
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (line.startsWith('event:')) {
        event = line.substring(6).trim().toLowerCase();
      } else if (line.startsWith('data:')) {
        data.add(line.substring(5).trimLeft());
      } else if (line.isEmpty) {
        await flush();
        if (done) break;
      }
    }
    await flush();
    if (!done) {
      throw AgentOSToolkitException('AgentOS tool stream ended before DONE');
    }
  }

  void close() {
    _httpClient.close();
  }

  Future<void> _refresh() async {
    await _ensureBearerToken();
    final rawTools = await _listTools();
    final candidates = <_ToolFunctionCandidate>[];
    final specificationsByToolId = <String, OpenTool>{};
    final seenFunctions = <String>{};
    final workspaceFileToolIds = <String>{};
    final loadFailures = <String>[];

    // Keep discovery resilient: a single stale ToolKit entry must not hide
    // every other tool exposed by AgentOS.
    for (final tool in rawTools) {
      OpenTool? specification;
      try {
        specification = await _loadTool(tool.id);
      } catch (error) {
        loadFailures.add('${tool.id} (${error.runtimeType})');
        continue;
      }
      if (specification == null) {
        loadFailures.add('${tool.id} (empty definition)');
        continue;
      }
      specificationsByToolId[tool.id] = specification;

      final functionNames = specification.functions
          .map((function) => function.name.trim().toLowerCase())
          .toSet();
      if (const <String>{
        'pwd',
        'ls',
        'search_scope',
      }.every(functionNames.contains)) {
        workspaceFileToolIds.add(tool.id);
      }

      for (final function in specification.functions) {
        final functionName = function.name.trim();
        if (functionName.isEmpty) continue;
        final identity = '${tool.id}\u0000$functionName';
        if (!seenFunctions.add(identity)) continue;
        candidates.add(
          _ToolFunctionCandidate(
            tool: tool,
            function: function,
            specification: specification,
            title: specification.info.title,
            originalName: function.name,
            normalizedName: functionName,
          ),
        );
      }
    }

    final nameRequests = <_ToolFunctionCandidate, ToolFunctionNameInput>{
      for (final candidate in candidates)
        candidate: ToolFunctionNameInput(
          toolId: candidate.tool.id,
          title: candidate.title,
          functionName: candidate.normalizedName,
          fallbackSourcePrefix: candidate.sourcePrefix,
        ),
    };
    final allocatedNames = allocateToolFunctionNames(nameRequests.values);
    final modelNames = <_ToolFunctionCandidate, String>{
      for (final entry in nameRequests.entries)
        entry.key: allocatedNames[entry.value]!,
    };

    final definitions = <ToolDefinition>[];
    for (final candidate in candidates) {
      final function = candidate.function;
      final editor = _isTextFileEditor(candidate.title);
      final schema = _schemaExporter.exportFunctionParameters(
        candidate.specification,
        function,
      );
      final properties = schema['properties'] as Map;
      final ptySpawn =
          _isPtySpawnFunction(candidate.title, candidate.originalName) &&
          properties.containsKey('cwd');
      final serverName = candidate.tool.serverName;
      final isDaemonTool = !candidate.tool.id.startsWith('app:');
      final knownPty =
          isDaemonTool &&
          candidate.title == 'PTY Server' &&
          (serverName == null || serverName == 'opentool-server-pty');
      final knownEditor =
          isDaemonTool &&
          editor &&
          (serverName == null || serverName == 'opentool-server-file-edit');
      final operationKind = switch (candidate.originalName) {
        'spawn' when knownPty && ptySpawn => ToolOperationKind.terminalSpawn,
        'spawnAndAttach' when knownPty && ptySpawn =>
          ToolOperationKind.terminalSpawnAndAttach,
        'read' when knownPty && properties.containsKey('sessionId') =>
          ToolOperationKind.terminalRead,
        'read' when knownEditor && properties.containsKey('path') =>
          ToolOperationKind.textFileRead,
        'write' when knownEditor && properties.containsKey('path') =>
          ToolOperationKind.textFileWrite,
        'edit'
            when knownEditor &&
                properties.containsKey('path') &&
                properties.containsKey('oldText') &&
                properties.containsKey('newText') =>
          ToolOperationKind.textFileEdit,
        _ => null,
      };
      final overwrite = properties['overwrite'];
      final guardedWrite =
          editor &&
          candidate.originalName == 'write' &&
          overwrite is Map &&
          overwrite['type'] == 'boolean';
      final versionHint = properties.containsKey('expectedHash')
          ? ' Copy the latest versionHash as expectedHash only from a read '
                'of this same file. Never guess a hash. On VERSION_CONFLICT '
                'read again and reassess.'
          : '';
      var description = function.description;
      if (operationKind == ToolOperationKind.terminalSpawnAndAttach) {
        description =
            'Run a shell command or script in a terminal and collect '
            'combined stdout and stderr plus exit status. Prefer this operation '
            'for short commands and workspace checks. $description';
      } else if (operationKind == ToolOperationKind.terminalRead) {
        description =
            'Read stdout and stderr from an existing terminal session '
            'using its sessionId. If hasMore is false and the session has exited, '
            'use the collected output and exit status. $description';
      } else if (operationKind == ToolOperationKind.terminalSpawn) {
        description =
            'Start a terminal session and return its sessionId. '
            'Use the read operation from this terminal tool to collect output '
            'and check the exit status. $description';
      } else if (guardedWrite) {
        description =
            'For an existing file, prefer edit for local changes. '
            'Only for an intentional whole-file replacement explicitly pass '
            'overwrite=true. Omitting it or passing false is create-only.'
            '$versionHint $description';
      } else if (editor &&
          candidate.originalName == 'read' &&
          properties.containsKey('includeHash')) {
        description =
            'Before modifying an existing file, read with includeHash=true and use versionHash as expectedHash when supported. $description';
      } else if (editor && candidate.originalName == 'edit') {
        description =
            'Prefer edit for a local change to a file you have read. To create a missing file use write instead.$versionHint $description';
      }
      definitions.add(
        ToolDefinition(
          toolId: candidate.tool.id,
          preferenceId: candidate.tool.preferenceId,
          functionName: modelNames[candidate]!,
          remoteFunctionName: candidate.originalName,
          operationKind: operationKind,
          sideEffect:
              operationKind == ToolOperationKind.textFileWrite ||
              operationKind == ToolOperationKind.textFileEdit,
          workspaceArgumentCheck: ptySpawn
              ? _checkPtyDirectory
              : guardedWrite &&
                    const {
                      'localhost',
                      '127.0.0.1',
                      '::1',
                    }.contains(baseUri.host)
              ? _checkCreateOnlyWrite
              : null,
          operationPreview:
              workspaceFileToolIds.contains(candidate.tool.id) || editor
              ? (arguments, workspace) => _fileOperationPreview(
                  candidate.originalName,
                  arguments,
                  workspace,
                  textEditor: editor,
                  guardedWrite: guardedWrite,
                )
              : null,
          hostExecutionFact:
              workspaceFileToolIds.contains(candidate.tool.id) &&
                  candidate.originalName == 'pwd'
              ? 'For workspace execution, Harness handles this call locally and returns the current workspace directory without invoking the provider.'
              : null,
          description: workspaceFileToolIds.contains(candidate.tool.id)
              ? '${function.description} Paths are resolved from the current Harness directory. With a selected workspace, ls, tree, and file_stat can access external paths under the workspace access policy. Other functions stay within the workspace. Without a selected workspace, local paths are subject to operating system permissions.'
              : description,
          inputSchema: schema,
          tags: candidate.tool.tags,
          available: candidate.tool.available,
        ),
      );
    }

    _snapshot = ToolCatalogSnapshot(
      tools: definitions,
      createdAt: DateTime.now().toUtc(),
    );
    _workspaceFileToolIds
      ..clear()
      ..addAll(workspaceFileToolIds);
    _specificationsByToolId
      ..clear()
      ..addAll(specificationsByToolId);
    _lastError = loadFailures.isEmpty
        ? null
        : AgentOSToolkitException(
            'Could not load ${loadFailures.length} of ${rawTools.length} '
            'AgentOS tools: ${loadFailures.take(5).join(', ')}',
          );
  }

  void _validateArguments(String toolId, FunctionCall functionCall) {
    final specification = _specificationsByToolId[toolId];
    if (specification == null) return;
    for (final function in specification.functions) {
      if (function.name == functionCall.name) {
        _schemaExporter.validateArguments(function, functionCall.arguments);
        return;
      }
    }
  }

  // A hint, never an authorization or a substitute for the service's
  // atomic FILE_EXISTS / VERSION_CONFLICT checks. Do not resolve external
  // paths or follow links just to decide whether to ask for approval.
  Future<String?> _checkCreateOnlyWrite(
    Map<String, Object?> arguments,
    WorkspaceExecutionContext workspace,
  ) async {
    if (arguments['overwrite'] == true) return null;
    final raw = arguments['path'];
    if (raw is! String || raw.trim().isEmpty || raw.trim().startsWith('~')) {
      return null;
    }
    final target = path.normalize(
      path.join(workspace.workingDirectory, raw.trim()),
    );
    if (!path.isAbsolute(target)) return null;
    for (final root in workspace.canonicalRoots) {
      if (!path.isAbsolute(root) || !path.isWithin(root, target)) continue;
      final parts = path.split(path.relative(target, from: root));
      var cursor = root;
      try {
        for (final part in parts) {
          if (await FileSystemEntity.type(cursor, followLinks: false) !=
              FileSystemEntityType.directory) {
            return null;
          }
          cursor = path.join(cursor, part);
        }
        if (await FileSystemEntity.type(cursor, followLinks: false) ==
            FileSystemEntityType.file) {
          return 'FILE_EXISTS: create-only write was not sent. Prefer edit '
              'for a local change. For intentional full replacement, submit '
              'a new write with explicit overwrite=true. If supported, use '
              'read(includeHash=true) first and copy this file’s versionHash '
              'as expectedHash. Never guess a hash or retry unchanged.';
        }
      } on FileSystemException {
        // Indeterminate. Preserve ordinary policy checks and service errors.
      }
      return null;
    }
    return null;
  }

  ToolOperationPreview? _fileOperationPreview(
    String function,
    Map<String, dynamic> arguments,
    WorkspaceExecutionContext? workspace, {
    required bool textEditor,
    required bool guardedWrite,
  }) {
    const reads = {
      'ls': 'List directory',
      'tree': 'Read directory tree',
      'file_stat': 'Read file metadata',
      'read': 'Read file',
    };
    final knownRead =
        reads.containsKey(function) && (function != 'read' || textEditor);
    final knownWrite = textEditor && const {'write', 'edit'}.contains(function);
    if (!knownRead && !knownWrite) return null;
    final rawPath = arguments['path'];
    if (rawPath is! String || rawPath.trim().isEmpty) return null;
    var target = rawPath;
    if (!path.isAbsolute(target)) {
      // The filesystem tool has a per-thread cwd. This callback deliberately
      // avoids guessing it; canonical external calls already contain paths.
      if (!textEditor || workspace == null || target.startsWith('~'))
        return null;
      target = path.normalize(path.join(workspace.workingDirectory, target));
    }
    if (guardedWrite) {
      final replace = arguments['overwrite'] == true;
      return ToolOperationPreview(
        summary: replace ? 'Create or replace entire file' : 'Create new file',
        affectedResources: [target],
        change: !replace
            ? 'Create only. An existing file will not be overwritten.'
            : arguments['expectedHash'] != null
            ? 'Replace the entire file only if its version matches expectedHash.'
            : 'Allow full replacement without checking the last read version.',
      );
    }
    return ToolOperationPreview(
      summary: knownRead
          ? reads[function]!
          : function == 'write'
          ? 'Write file'
          : 'Edit file',
      affectedResources: [target],
      change: knownRead
          ? 'Read the specified resource without modifying it.'
          : function == 'write'
          ? 'Write the supplied contents to the specified path.'
          : 'Apply the supplied edit to the specified path.',
      // Recoverability depends on the host and is not inferred from a name.
      diff: knownWrite && arguments['patch'] is String
          ? arguments['patch'] as String
          : null,
    );
  }

  Future<void> _ensureBearerToken() async {
    if (_bearerToken != null) return;
    final response = _asMap(
      await _requestJson(
        '/appkit/register',
        method: 'POST',
        body: <String, Object?>{'bundleId': bundleId},
      ),
    );
    final token = _stringValue(response['token']);
    if (token == null) {
      throw AgentOSToolkitException(
        'AgentOS register response did not contain a bearer token',
      );
    }
    _bearerToken = token;
  }

  Future<List<_AgentOSTool>> _listTools() async {
    final response = await _requestJson(
      '/toolkit/list?all=1',
      authenticated: true,
    );
    final value = response is Map
        ? response['tools'] ?? response['data'] ?? response
        : response;
    if (value is! List) {
      throw AgentOSToolkitException('AgentOS ToolKit list response is invalid');
    }
    return value.whereType<Map>().map(_AgentOSTool.fromJson).where((tool) {
      if (!tool.id.startsWith('app:') || bundleId == defaultBundleId) {
        return true;
      }
      return tool.id == 'app:$bundleId';
    }).toList();
  }

  Future<OpenTool?> _loadTool(String toolId) async {
    final rawResponse = await _requestJson(
      '/toolkit/${Uri.encodeComponent(toolId)}/load',
      authenticated: true,
      allowNull: true,
    );
    final response = rawResponse is Map
        ? rawResponse.map((key, value) => MapEntry(key.toString(), value))
        : <String, dynamic>{};
    if (response.isEmpty) return null;
    // The AgentOS ToolKit API and the TypeScript SDK accept OpenTool payloads
    // without the optional spec-version field. The Dart package marks it
    // required, so normalize the API response before parsing it.
    response.putIfAbsent('opentool', () => '1.0.0');
    return OpenTool.fromJson(response);
  }

  Future<Object?> _requestJson(
    String path, {
    String method = 'GET',
    Map<String, Object?>? body,
    bool authenticated = false,
    bool allowNull = false,
    Duration? timeout,
    Map<String, String>? extraHeaders,
    ToolCancellationToken? cancellation,
  }) async {
    cancellation?.throwIfCancelled();
    final request = http.AbortableRequest(
      method,
      _uri(path),
      abortTrigger: cancellation?.whenCancelled,
    );
    request.headers['accept'] = 'application/json';
    if (body != null) {
      request.headers['content-type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    if (authenticated) {
      final token = _bearerToken;
      if (token == null) {
        throw AgentOSToolkitException('AgentOS bearer token is not available');
      }
      request.headers['authorization'] = 'Bearer $token';
    }
    if (extraHeaders != null) request.headers.addAll(extraHeaders);

    final response = await _httpClient
        .send(request)
        .then(http.Response.fromStream)
        .timeout(timeout ?? requestTimeout);
    final text = response.body.trim();
    Object? decoded;
    if (text.isNotEmpty) {
      try {
        decoded = jsonDecode(text);
      } catch (error) {
        throw AgentOSToolkitException(
          'AgentOS returned invalid JSON for $path: $error',
        );
      }
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AgentOSToolkitException(
        'AgentOS $path failed (${response.statusCode})${text.isEmpty ? '' : ': $text'}',
      );
    }
    if (decoded == null && allowNull) return null;
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
    if (decoded is List) return decoded;
    throw AgentOSToolkitException('AgentOS $path returned an invalid response');
  }

  Future<void> _validateWorkspacePaths(
    Object? value,
    WorkspaceExecutionContext workspace, {
    required String baseDirectory,
  }) async {
    const pathKeys = <String>{
      'path',
      'filepath',
      'file_path',
      'targetpath',
      'target_path',
      'sourcepath',
      'source_path',
      'cwd',
      'workingdirectory',
      'working_directory',
      'directory',
      'dir',
    };

    Future<void> checkPath(String value) async {
      await _resolveWorkspacePathArgument(
        value,
        workspace,
        baseDirectory: baseDirectory,
      );
    }

    Future<void> visit(Object? node) async {
      if (node is Map) {
        for (final entry in node.entries) {
          final key = entry.key.toString().toLowerCase();
          final child = entry.value;
          if (pathKeys.contains(key) && child is String) {
            await checkPath(child);
          } else {
            await visit(child);
          }
        }
      } else if (node is List) {
        for (final child in node) {
          await visit(child);
        }
      }
    }

    await visit(value);
  }

  String _currentWorkspaceDirectory(
    ToolExecutionContext context,
    WorkspaceExecutionContext workspace,
  ) {
    final threadId = context.threadId;
    if (threadId == null || threadId.isEmpty) return workspace.workingDirectory;
    final current = _threadWorkspaceDirectories[threadId];
    if (current != null &&
        current.workspaceId == workspace.workspaceId &&
        current.workspaceRevision == workspace.workspaceRevision &&
        current.workspaceBindingVersion == context.workspaceBindingVersion &&
        current.canonicalRoot == workspace.canonicalRoot) {
      return current.directory;
    }
    _threadWorkspaceDirectories.remove(threadId);
    return workspace.workingDirectory;
  }

  Future<Object?> _resolveWorkspacePathValues(
    Object? value,
    WorkspaceExecutionContext workspace, {
    required String baseDirectory,
  }) async {
    const pathKeys = <String>{
      'path',
      'filepath',
      'file_path',
      'targetpath',
      'target_path',
      'sourcepath',
      'source_path',
      'cwd',
      'workingdirectory',
      'working_directory',
      'directory',
      'dir',
      'folder',
    };
    if (value is Map) {
      final resolved = <String, dynamic>{};
      for (final entry in value.entries) {
        final key = entry.key.toString();
        final child = entry.value;
        if (pathKeys.contains(key.toLowerCase()) && child is String) {
          resolved[key] = await _resolveWorkspacePathArgument(
            child,
            workspace,
            baseDirectory: baseDirectory,
          );
        } else {
          resolved[key] = await _resolveWorkspacePathValues(
            child,
            workspace,
            baseDirectory: baseDirectory,
          );
        }
      }
      return resolved;
    }
    if (value is List) {
      final resolved = <Object?>[];
      for (final child in value) {
        resolved.add(
          await _resolveWorkspacePathValues(
            child,
            workspace,
            baseDirectory: baseDirectory,
          ),
        );
      }
      return resolved;
    }
    return value;
  }

  Future<String> _resolveWorkspacePathArgument(
    String value,
    WorkspaceExecutionContext workspace, {
    required String baseDirectory,
  }) async {
    var requested = value.trim();
    final restricted = workspace.accessPolicy.restrictFilesystemToWorkspace;
    final context = path.Context(
      style: Platform.isWindows ? path.Style.windows : path.Style.posix,
    );
    if (requested.isEmpty) return context.normalize(baseDirectory);
    if (requested == '~' || requested.startsWith('~/')) {
      if (restricted) {
        throw ArgumentError('Home-directory paths are outside the workspace');
      }
      final home =
          Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
      if (home == null || home.trim().isEmpty) {
        throw StateError('User home directory is unavailable');
      }
      requested = requested == '~'
          ? home
          : context.join(home, requested.substring(2));
    }
    final candidate = context.normalize(
      context.isAbsolute(requested)
          ? requested
          : context.join(baseDirectory, requested),
    );
    if (restricted &&
        !_isWorkspacePathInRoots(
          context,
          workspace.canonicalRoots,
          candidate,
        )) {
      throw ArgumentError('Tool path escapes the selected workspace');
    }
    final resolved = await _resolveWorkspacePath(context, candidate);
    if (restricted &&
        !_isWorkspacePathInRoots(context, workspace.canonicalRoots, resolved)) {
      throw ArgumentError('Tool path resolves outside the selected workspace');
    }
    return resolved;
  }

  bool _isWorkspacePathInRoots(
    path.Context context,
    Iterable<String> roots,
    String candidate,
  ) => roots.any((root) {
    final relative = context.relative(candidate, from: root);
    return relative.isEmpty ||
        (!context.isAbsolute(relative) &&
            relative != '..' &&
            !relative.startsWith('..${context.separator}'));
  });

  Future<String> _resolveWorkspacePath(
    path.Context context,
    String candidate,
  ) async {
    final missing = <String>[];
    var probe = candidate;
    while (true) {
      final type = await FileSystemEntity.type(probe);
      if (type != FileSystemEntityType.notFound) {
        final resolved = type == FileSystemEntityType.directory
            ? await Directory(probe).resolveSymbolicLinks()
            : await File(probe).resolveSymbolicLinks();
        var result = context.normalize(resolved);
        for (final segment in missing.reversed) {
          result = context.join(result, segment);
        }
        return context.normalize(result);
      }
      final parent = context.dirname(probe);
      if (parent == probe) return candidate;
      missing.add(context.basename(probe));
      probe = parent;
    }
  }

  ToolReturn _toolReturn(
    Map<String, dynamic> response, {
    required String fallbackId,
  }) {
    final id = _stringValue(response['id']) ?? fallbackId;
    final rawResult = response['result'] ?? response['data'] ?? response;
    final result = rawResult is Map
        ? rawResult.map((key, value) => MapEntry(key.toString(), value))
        : <String, dynamic>{'value': rawResult};
    return ToolReturn(id: id, result: result);
  }

  Uri _uri(String path) {
    final normalized = path.startsWith('/') ? path.substring(1) : path;
    return baseUri.resolve(normalized);
  }
}

final class _ThreadWorkspaceDirectory {
  final String workspaceId;
  final int workspaceRevision;
  final String canonicalRoot;
  final String directory;
  final int workspaceBindingVersion;

  const _ThreadWorkspaceDirectory({
    required this.workspaceId,
    required this.workspaceRevision,
    required this.workspaceBindingVersion,
    required this.canonicalRoot,
    required this.directory,
  });
}

final class _ToolFunctionCandidate {
  final _AgentOSTool tool;
  final FunctionModel function;
  final OpenTool specification;
  final String title;
  final String originalName;
  final String normalizedName;

  const _ToolFunctionCandidate({
    required this.tool,
    required this.function,
    required this.specification,
    required this.title,
    required this.originalName,
    required this.normalizedName,
  });

  String get sourcePrefix => tool.id.startsWith('app:') ? 'a' : 's';
}

final class _AgentOSTool {
  final String id;
  final String? alias;
  final String? status;
  final String? serverName;

  const _AgentOSTool({
    required this.id,
    this.alias,
    this.status,
    this.serverName,
  });

  factory _AgentOSTool.fromJson(Map raw) {
    final server = raw['server'];
    return _AgentOSTool(
      id: _stringValue(raw['id']) ?? '',
      alias: _stringValue(raw['alias']),
      status: _stringValue(raw['status']),
      serverName: server is Map ? _stringValue(server['name']) : null,
    );
  }

  bool get available {
    final normalized = status?.trim().toLowerCase();
    return normalized == null || normalized.isEmpty || normalized == 'running';
  }

  Set<String> get tags => <String>{
    if (alias?.trim().isNotEmpty == true) alias!.trim(),
    if (serverName?.trim().isNotEmpty == true) serverName!.trim(),
    if (status?.trim().isNotEmpty == true) status!.trim(),
  };

  String get preferenceId {
    final server = serverName?.trim();
    final tool = alias?.trim();
    if (server == null || server.isEmpty || tool == null || tool.isEmpty) {
      return id;
    }
    return 'agentos:${jsonEncode(<String>[server, tool])}';
  }
}

final class AgentOSToolkitException implements Exception {
  final String message;

  const AgentOSToolkitException(this.message);

  @override
  String toString() => message;
}

Uri _normalizeBaseUri(String value) {
  final parsed = Uri.parse(value.trim());
  final text = parsed.toString();
  return Uri.parse(text.endsWith('/') ? text : '$text/');
}

String? _nonBlank(String? value) {
  final normalized = value?.trim();
  return normalized == null || normalized.isEmpty ? null : normalized;
}

String? _stringValue(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

Map<String, dynamic> _asMap(Object? value) {
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  throw const AgentOSToolkitException('AgentOS returned an object response');
}
