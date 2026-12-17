import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import '../workspace/workspace.dart';

import '../context/llm_config.dart';
import '../control/execution_control.dart';
import '../core/limits.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_policy.dart';
import 'agent_message.dart';
import 'content_part.dart';
import 'model_capabilities.dart';
import 'vision_image_preprocessor.dart';

const visionToolId = '__harness_inspect_image';
const visionFunctionName = 'harness_inspect_image';
const imageResourcesKey = 'harnessImageResources';

/// Images stay in checkpoint metadata, outside text/token truncation. Resource
/// lookup is limited to the current thread's messages, including after resume.
final class VisionAssistance {
  final LLMConfig config;
  final Map<String, Object?> options;
  final bool mainSupportsVision;
  final Map<String, Map<String, Object?>> _images = {};

  VisionAssistance(
    this.config,
    List<AgentMessage> messages,
    ModelCapabilities? capabilities,
  ) : options = config.providerOptions?['visionAssistance'] is Map
          ? Map<String, Object?>.from(
              config.providerOptions!['visionAssistance'] as Map,
            )
          : const {},
      mainSupportsVision =
          capabilities?.supportsVision ??
          (config.providerOptions?['modelKitCapabilities'] is Map &&
              ((config.providerOptions!['modelKitCapabilities']
                          as Map)['vision'] ==
                      true ||
                  ((config.providerOptions!['modelKitCapabilities']
                              as Map)['input']
                          is List &&
                      ((config.providerOptions!['modelKitCapabilities']
                                  as Map)['input']
                              as List)
                          .contains('image')))) {
    for (final message in messages) {
      final resources = message.metadata[imageResourcesKey];
      if (resources is List) {
        for (final resource in resources.whereType<Map>()) {
          if (resource['imageId'] is String) {
            _images[resource['imageId'] as String] = Map<String, Object?>.from(
              resource,
            );
          }
        }
      }
    }
  }

  bool get enabled =>
      options['mode'] != 'off' &&
      const {'agentos', 'agentos-current-account'}.contains(config.provider);

  List<Map<String, Object?>> get candidates => options['models'] is List
      ? (options['models'] as List)
            .whereType<Map>()
            .map((value) => Map<String, Object?>.from(value))
            .toList()
      : const [];

  Map<String, Object?>? get selectedModel {
    if (!enabled) return null;
    final id = options['modelId'];
    for (final model in candidates) {
      if (model['id'] is String &&
          (options['mode'] != 'model' || model['id'] == id)) {
        return model;
      }
    }
    return null;
  }

  bool get directImages =>
      mainSupportsVision && (!enabled || options['mode'] != 'model');

  bool get allowLocalPaths => options['allowLocalPaths'] != false;

  String get instructions {
    if (!allowLocalPaths) {
      if (directImages) {
        return 'Tool images are delivered as image messages. Use the supplied images.';
      }
      if (!enabled) return 'Auxiliary vision is disabled.';
      if (selectedModel == null) {
        return 'No auxiliary vision model is available. Do not guess image contents.';
      }
      return 'Use $visionFunctionName with imageId and question to inspect an image from a tool result.';
    }
    return directImages
        ? 'Tool screenshots are delivered as image messages. Use the actual image; do not infer screenshot permissions from accessibility-tree contents. When auxiliary vision is enabled, use harness_inspect_image(path, question) to inspect a local image file without opening an app.'
        : 'Use the configured image analysis tool for visual inspection. Tool images are stored as imageId resources, not base64 text. '
              '${enabled ? 'Use $visionFunctionName with imageId for a tool image or path for a local image file, plus question. Read local image files directly instead of opening them in an app. ' : 'Auxiliary vision is disabled. '}'
              '${selectedModel == null ? 'No auxiliary vision model is available; report this limitation clearly. ' : 'The selected auxiliary vision model is ${selectedModel!['id']}. '}'
              'Never claim to have viewed or decoded an image unless an image inspection succeeded. '
              'An unavailable vision model is not evidence of a screen-recording permission failure.';
  }

  ToolDefinition get definition => ToolDefinition(
    toolId: visionToolId,
    functionName: visionFunctionName,
    description: allowLocalPaths
        ? 'Inspect a local image file (path) or stored tool image (imageId) using the configured vision model. Supply exactly one source. Ask a specific question about text, layout or element coordinates. Returns observations only; cannot operate apps. Coordinates must specify their image coordinate space.'
        : 'Inspect a stored tool image by imageId using the configured vision model. Ask a specific question about its visible contents.',
    riskLevel: ToolRiskLevel.safe,
    inputSchema: {
      'type': 'object',
      'properties': {
        'imageId': {'type': 'string'},
        if (allowLocalPaths) 'path': {'type': 'string'},
        'question': {'type': 'string'},
      },
      'required': ['question', if (!allowLocalPaths) 'imageId'],
      'additionalProperties': false,
    },
  );

  /// Handles both OpenTool CUA images and MCP image blocks. Repeated copies
  /// within structured content share one resource; the original result is not
  /// mutated (durable tool receipts retain the provider response).
  CapturedToolImages capture(Map<String, dynamic> result, String callId) {
    final resources = <Map<String, Object?>>[];
    final byData = <String, Map<String, Object?>>{};
    Object? visit(Object? value) {
      if (value is List) return value.map(visit).toList();
      if (value is! Map) return value;
      final data =
          value['data_base64'] ??
          (value['type'] == 'image' ? value['data'] : null);
      final mime = value['mime_type'] ?? value['mimeType'];
      if (data is String && mime is String && mime.startsWith('image/')) {
        final resource = byData.putIfAbsent(data, () {
          final image = <String, Object?>{
            'imageId': 'image:$callId:${resources.length}',
            'mimeType': mime,
            'dataBase64': data,
            ..._pngDimensions(data, mime),
          };
          _images[image['imageId'] as String] = image;
          resources.add(image);
          return image;
        });
        return _imageDescriptor(resource);
      }
      return value.map((key, item) => MapEntry(key.toString(), visit(item)));
    }

    final sanitized = Map<String, dynamic>.from(visit(result) as Map);
    if (resources.isNotEmpty) {
      sanitized['imageResources'] = resources.map(_imageDescriptor).toList();
      sanitized['vision'] = directImages
          ? 'direct'
          : !enabled
          ? 'disabled'
          : selectedModel == null
          ? 'model_unavailable'
          : 'use $visionFunctionName';
    }
    return CapturedToolImages(sanitized, resources);
  }

  Future<String> resolveSource(
    Map<String, dynamic> arguments,
    WorkspaceExecutionContext? workspace,
    String callId, {
    ExecutionControl? control,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final imageId = arguments['imageId'] as String?;
    final requestedPath = arguments['path'] as String?;
    if ((imageId == null) == (requestedPath == null)) {
      throw const FormatException('Supply exactly one of imageId or path');
    }
    if (imageId != null) {
      final original = _images[imageId];
      if (original == null) {
        throw const FormatException(
          'image_not_found: imageId is not in this thread context',
        );
      }
      final encoded = original['dataBase64'] as String;
      final padding = encoded.endsWith('==')
          ? 2
          : encoded.endsWith('=')
          ? 1
          : 0;
      final byteLength = (encoded.length ~/ 4) * 3 - padding;
      if (byteLength > visionMaxSourceBytes) {
        throw const FormatException('Image exceeds the 128 MiB source limit');
      }
      if (byteLength <= visionDirectImageBytes) {
        imagePart(imageId);
        return imageId;
      }
      final prepared = await prepareVisionBase64(
        encoded,
        control: control,
        timeout: timeout,
      );
      if (prepared.metadata['processed'] == false) return imageId;
      final id = 'image:$callId:processed';
      _images[id] = {
        'imageId': id,
        'originalImageId': imageId,
        'mimeType': prepared.mimeType,
        'dataBase64': base64Encode(prepared.bytes),
        ...prepared.metadata,
      };
      return id;
    }
    if (!allowLocalPaths) {
      throw const FormatException('Local image reads are disabled');
    }
    if (workspace == null) {
      throw const FormatException(
        'Local image reads require a host workspace context',
      );
    }
    final candidate = path.normalize(
      path.isAbsolute(requestedPath!)
          ? requestedPath
          : path.join(workspace.workingDirectory, requestedPath),
    );
    final String canonical;
    try {
      canonical = await File(candidate).resolveSymbolicLinks();
    } on FileSystemException {
      throw const FormatException('Image file cannot be read');
    }
    if (workspace.accessPolicy.restrictFilesystemToWorkspace &&
        !workspace.canonicalRoots.any(
          (root) =>
              path.equals(root, canonical) || path.isWithin(root, canonical),
        )) {
      throw const FormatException(
        'Image path is outside the selected workspace',
      );
    }
    final PreparedVisionImage prepared;
    try {
      prepared = await prepareVisionFile(
        File(canonical),
        control: control,
        timeout: timeout,
      );
    } on FileSystemException {
      throw const FormatException('Image file cannot be read');
    }
    final id = 'image:$callId:0';
    _images[id] = {
      'imageId': id,
      'mimeType': prepared.mimeType,
      'dataBase64': base64Encode(prepared.bytes),
      ...prepared.metadata,
    };
    return id;
  }

  Map<String, Object?> imageResource(String id) => {
    'mime_type': _images[id]!['mimeType'],
    'data_base64': _images[id]!['dataBase64'],
  };

  Map<String, Object?> imageInfo(String id) =>
      _imageDescriptor(_images[id] ?? const {});

  ImageContentPart imagePart(String id) {
    final image = _images[id];
    if (image == null) {
      throw const FormatException(
        'image_not_found: imageId is not in this thread context',
      );
    }
    // Detect invalid data explicitly instead of asking a model to guess why a
    // screenshot is unreadable. The original bytes are never text-truncated.
    _decodeImageData(image['dataBase64'] as String);
    return ImageContentPart(
      source: MediaReference.base64(
        image['dataBase64'] as String,
        mimeType: image['mimeType'] as String,
      ),
      detail: 'auto',
    );
  }

  LLMConfig inspectionConfig() {
    final main = config.providerOptions?['modelKitCapabilities'];
    final model = enabled && options['mode'] != 'model' && mainSupportsVision
        ? <String, Object?>{
            'id': config.model,
            'contextWindowSize': config.contextWindowSize ?? 8192,
            'maxOutputTokens': main is Map ? main['maxOutputTokens'] : null,
          }
        : selectedModel;
    if (model == null) {
      throw const FormatException(
        'vision_model_unavailable: configure an enabled image-input model in Vision Model settings',
      );
    }
    final window = (model['contextWindowSize'] as num?)?.toInt() ?? 8192;
    // Legacy candidates may only have a context window. Never borrow the
    // main model's output ceiling for a different model.
    final cap = model['maxOutputTokens'];
    final output = cap is int && cap > 0
        ? cap
        : const RunLimits().maxOutputTokens;
    return config.copyWith(
      model: model['id'] as String,
      contextWindowSize: window,
      maxTokens: math.min(window, output),
      temperature: 0.2,
      supportsToolCall: false,
      supportsReasoning: false,
      // Do not inherit the main model's capability snapshot or reasoning knobs.
      providerOptions: {
        'stream': false,
        'enableReasoning': false,
        'enableThinking': false,
        'modelKitCapabilities': {
          'vision': true,
          'input': ['text', 'image'],
          'output': ['text'],
          'contextWindowSize': window,
          if (cap is int && cap > 0) 'maxOutputTokens': cap,
          'toolCall': false,
          'stream': false,
          'reasoning': false,
        },
      },
    );
  }
}

Map<String, Object?> _imageDescriptor(Map<String, Object?> image) => {
  for (final entry in image.entries)
    if (entry.key != 'dataBase64') entry.key: entry.value,
};

Map<String, int> _pngDimensions(String data, String mime) {
  if (mime != 'image/png') return const {};
  if (data.length < 32) return const {};
  final bytes = _decodeImageData(data.substring(0, 32));
  if (bytes.length < 24 ||
      bytes[0] != 137 ||
      bytes[1] != 80 ||
      bytes[2] != 78 ||
      bytes[3] != 71) {
    return const {};
  }
  final header = bytes.buffer.asByteData(bytes.offsetInBytes + 16, 8);
  return {'width': header.getUint32(0), 'height': header.getUint32(4)};
}

Uint8List _decodeImageData(String data) {
  try {
    return base64Decode(data);
  } on FormatException {
    throw const FormatException('Image data is not valid base64');
  }
}

final class CapturedToolImages {
  final Map<String, dynamic> result;
  final List<Map<String, Object?>> resources;
  CapturedToolImages(this.result, this.resources);
}
