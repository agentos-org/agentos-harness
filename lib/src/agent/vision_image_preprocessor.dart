import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as image;

import '../control/execution_control.dart';

/// Limits apply to the source as well as its decompressed pixel data. Large
/// images are processed in an isolated, cancellable worker without temp files.
const visionMaxSourceBytes = 128 * 1024 * 1024;
// Images are carried as base64 in a JSON request; leave room for its roughly
// one-third expansion and the surrounding prompt in upstream body limits.
const visionDirectImageBytes = 8 * 1024 * 1024;
const visionMaxPixels = 40 * 1000 * 1000;
const _unprocessedFormatLimit = 20 * 1024 * 1024;
const _maxInflatedBytes = 192 * 1024 * 1024;
const _maxOutputBytes = 4 * 1024 * 1024;
const _maxSide = 1600;
var _largeImageOperations = 0;

void _reserveLargeImage() {
  if (_largeImageOperations >= 1) {
    throw const FormatException('Image preprocessing is busy; retry later');
  }
  _largeImageOperations++;
}

final class PreparedVisionImage {
  final Uint8List bytes;
  final String mimeType;
  final Map<String, Object?> metadata;

  PreparedVisionImage(this.bytes, this.mimeType, this.metadata);
}

/// The caller must resolve and authorize [file] before invoking this function.
Future<PreparedVisionImage> prepareVisionFile(
  File file, {
  ExecutionControl? control,
  Duration timeout = const Duration(seconds: 90),
}) async {
  control?.throwIfInterrupted();
  if ((await file.stat()).type != FileSystemEntityType.file) {
    throw const FormatException('Image source must be a regular file');
  }
  final handle = await file.open();
  final buffer = BytesBuilder(copy: false);
  final stopwatch = Stopwatch()..start();
  var reserved = false;
  var closed = false;
  try {
    final length = await handle.length();
    if (length > visionMaxSourceBytes) {
      throw const FormatException('Image exceeds the 128 MiB source limit');
    }
    if (length > visionDirectImageBytes) {
      _reserveLargeImage();
      reserved = true;
    }
    while (true) {
      control?.throwIfInterrupted();
      if (stopwatch.elapsed >= timeout) {
        throw const FormatException('Image preprocessing timed out');
      }
      final remaining = visionMaxSourceBytes + 1 - buffer.length;
      final chunk = await handle.read(math.min(1024 * 1024, remaining));
      if (chunk.isEmpty) break;
      if (!reserved && buffer.length + chunk.length > visionDirectImageBytes) {
        _reserveLargeImage();
        reserved = true;
      }
      buffer.add(chunk);
      if (buffer.length > visionMaxSourceBytes) {
        throw const FormatException('Image exceeds the 128 MiB source limit');
      }
    }
    await handle.close();
    closed = true;
    control?.throwIfInterrupted();
    final remaining = timeout - stopwatch.elapsed;
    if (remaining <= Duration.zero) {
      throw const FormatException('Image preprocessing timed out');
    }
    return await _prepareVisionBytes(
      buffer.takeBytes(),
      control: control,
      timeout: remaining,
      alreadyReserved: reserved,
    );
  } finally {
    try {
      if (!closed) await handle.close();
    } finally {
      if (reserved) _largeImageOperations--;
    }
  }
}

Future<PreparedVisionImage> prepareVisionBytes(
  Uint8List bytes, {
  ExecutionControl? control,
  Duration timeout = const Duration(seconds: 90),
}) async {
  return _prepareVisionBytes(
    bytes,
    control: control,
    timeout: timeout,
    alreadyReserved: false,
  );
}

/// Acquires the large-image budget before materializing a stored base64 image.
Future<PreparedVisionImage> prepareVisionBase64(
  String encoded, {
  ExecutionControl? control,
  Duration timeout = const Duration(seconds: 90),
}) async {
  _reserveLargeImage();
  try {
    control?.throwIfInterrupted();
    final Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw const FormatException('Image data is not valid base64');
    }
    control?.throwIfInterrupted();
    return await _prepareVisionBytes(
      bytes,
      control: control,
      timeout: timeout,
      alreadyReserved: true,
    );
  } finally {
    _largeImageOperations--;
  }
}

Future<PreparedVisionImage> _prepareVisionBytes(
  Uint8List bytes, {
  required ExecutionControl? control,
  required Duration timeout,
  required bool alreadyReserved,
}) async {
  control?.throwIfInterrupted();
  if (bytes.length > visionMaxSourceBytes) {
    throw const FormatException('Image exceeds the 128 MiB source limit');
  }
  final mime = _mime(bytes);
  if (mime == null) throw const FormatException('Unsupported image format');
  final dimensions = _dimensions(bytes, mime);
  if (dimensions != null) _checkDimensions(dimensions.$1, dimensions.$2);
  final cannotResize =
      mime == 'image/gif' ||
      mime == 'image/webp' ||
      (mime == 'image/png' && _isAnimatedPng(bytes));
  if (bytes.length <= visionDirectImageBytes ||
      (cannotResize && bytes.length <= _unprocessedFormatLimit)) {
    return PreparedVisionImage(bytes, mime, {
      if (dimensions != null) 'width': dimensions.$1,
      if (dimensions != null) 'height': dimensions.$2,
      if (dimensions != null) 'coordinateSpace': 'original_image_pixels',
      'processed': false,
      'resized': false,
    });
  }
  if (mime != 'image/png' && mime != 'image/jpeg') {
    throw const FormatException(
      'Images over 20 MiB must be PNG or JPEG for safe preprocessing',
    );
  }
  if (dimensions == null) {
    throw const FormatException('Invalid image dimensions');
  }

  if (!alreadyReserved) _reserveLargeImage();

  final port = ReceivePort();
  Isolate? worker;
  StreamSubscription<ExecutionSignal>? subscription;
  final result = Completer<PreparedVisionImage>();
  // An interruption may arrive while the worker is being spawned.
  unawaited(
    result.future.then<void>((_) {}, onError: (Object _, StackTrace __) {}),
  );
  void interrupt(ExecutionSignal signal) {
    if (result.isCompleted) return;
    if (signal == ExecutionSignal.steer) {
      final instruction = control?.takeSteeringInstruction();
      // Another listener may already have consumed this instruction. In that
      // case the worker must not be killed without completing its result.
      if (instruction == null) return;
      worker?.kill(priority: Isolate.immediate);
      result.completeError(ExecutionSteered(instruction));
    } else if (signal == ExecutionSignal.cancel) {
      worker?.kill(priority: Isolate.immediate);
      result.completeError(const ExecutionCancelled());
    } else {
      worker?.kill(priority: Isolate.immediate);
      result.completeError(const ExecutionPaused());
    }
  }

  try {
    subscription = control?.signals.listen(interrupt);
    control?.throwIfInterrupted();
    final pending = control?.takeSteeringInstruction();
    if (pending != null) throw ExecutionSteered(pending);
    worker = await Isolate.spawn(_resizeWorker, (
      port.sendPort,
      TransferableTypedData.fromList([bytes]),
      mime,
      dimensions.$1,
      dimensions.$2,
    ));
    if (result.isCompleted) worker.kill(priority: Isolate.immediate);
    port.listen((message) {
      if (result.isCompleted) return;
      if (message is Map && message['error'] is String) {
        result.completeError(FormatException(message['error'] as String));
      } else if (message is Map && message['bytes'] is TransferableTypedData) {
        result.complete(
          PreparedVisionImage(
            (message['bytes'] as TransferableTypedData)
                .materialize()
                .asUint8List(),
            'image/png',
            Map<String, Object?>.from(message['metadata'] as Map),
          ),
        );
      } else {
        result.completeError(
          const FormatException('Image preprocessing failed'),
        );
      }
    });
    return await result.future.timeout(
      timeout,
      onTimeout: () {
        worker?.kill(priority: Isolate.immediate);
        throw const FormatException('Image preprocessing timed out');
      },
    );
  } finally {
    worker?.kill(priority: Isolate.immediate);
    await subscription?.cancel();
    port.close();
    if (!alreadyReserved) _largeImageOperations--;
  }
}

void _resizeWorker((SendPort, TransferableTypedData, String, int, int) args) {
  final (port, transferred, mime, originalWidth, originalHeight) = args;
  try {
    var bytes = transferred.materialize().asUint8List();
    if (mime == 'image/png') {
      bytes = _safePng(bytes, originalWidth, originalHeight);
    }
    final decoder = mime == 'image/png'
        ? image.PngDecoder()
        : image.JpegDecoder();
    final info = decoder.startDecode(bytes);
    if (info == null ||
        info.width != originalWidth ||
        info.height != originalHeight) {
      throw const FormatException('Image cannot be decoded safely');
    }
    var decoded = decoder.decodeFrame(0);
    if (decoded == null) {
      throw const FormatException('Image cannot be decoded safely');
    }
    final orientation = decoded.exif.imageIfd.orientation ?? 1;
    if (orientation != 1) decoded = image.bakeOrientation(decoded);
    var scale = math.min(
      1.0,
      _maxSide / math.max(decoded.width, decoded.height),
    );
    Uint8List output;
    late int width, height;
    do {
      width = math.max(1, (decoded.width * scale).round());
      height = math.max(1, (decoded.height * scale).round());
      final resized = image.copyResize(
        decoded,
        width: width,
        height: height,
        interpolation: image.Interpolation.average,
      );
      output = Uint8List.fromList(image.encodePng(resized, level: 3));
      scale *= 0.75;
    } while (output.length > _maxOutputBytes && math.max(width, height) > 256);
    if (output.length > _maxOutputBytes) {
      throw const FormatException(
        'Image could not be reduced to the safe output size',
      );
    }
    port.send({
      'bytes': TransferableTypedData.fromList([output]),
      'metadata': {
        'width': width,
        'height': height,
        'originalWidth': originalWidth,
        'originalHeight': originalHeight,
        'coordinateSpace': 'processed_image_pixels',
        'processed': true,
        'resized': width != originalWidth || height != originalHeight,
        'orientationApplied': orientation != 1,
      },
    });
  } on FormatException catch (error) {
    port.send({'error': error.message});
  } catch (_) {
    // Never return paths, image content, or arbitrary decoder exception text.
    port.send({'error': 'Image cannot be decoded safely'});
  }
}

String? _mime(Uint8List b) {
  if (b.length >= 24 &&
      b[0] == 137 &&
      b[1] == 80 &&
      b[2] == 78 &&
      b[3] == 71 &&
      b[4] == 13 &&
      b[5] == 10 &&
      b[6] == 26 &&
      b[7] == 10) {
    return 'image/png';
  }
  if (b.length >= 3 && b[0] == 255 && b[1] == 216 && b[2] == 255) {
    return 'image/jpeg';
  }
  if (b.length >= 10 &&
      (ascii.decode(b.sublist(0, 6), allowInvalid: true) == 'GIF87a' ||
          ascii.decode(b.sublist(0, 6), allowInvalid: true) == 'GIF89a')) {
    return 'image/gif';
  }
  if (b.length >= 12 &&
      ascii.decode(b.sublist(0, 4), allowInvalid: true) == 'RIFF' &&
      ascii.decode(b.sublist(8, 12), allowInvalid: true) == 'WEBP') {
    return 'image/webp';
  }
  return null;
}

// Keep animated PNGs within the previous direct-send limit. The resize path
// handles a single still image and must not silently discard animation frames.
bool _isAnimatedPng(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  var offset = 8;
  while (offset + 12 <= bytes.length) {
    final end = offset + 12 + data.getUint32(offset);
    if (end > bytes.length) return false;
    final name = ascii.decode(
      Uint8List.sublistView(bytes, offset + 4, offset + 8),
      allowInvalid: true,
    );
    if (name == 'acTL' || name == 'fcTL' || name == 'fdAT') return true;
    if (name == 'IDAT' || name == 'IEND') return false;
    offset = end;
  }
  return false;
}

(int, int)? _dimensions(Uint8List b, String mime) {
  if (mime == 'image/png') {
    if (b.length < 33 ||
        ascii.decode(b.sublist(12, 16), allowInvalid: true) != 'IHDR') {
      throw const FormatException('Invalid PNG header');
    }
    final d = ByteData.sublistView(b);
    return (d.getUint32(16), d.getUint32(20));
  }
  if (mime == 'image/gif') {
    final d = ByteData.sublistView(b);
    return (d.getUint16(6, Endian.little), d.getUint16(8, Endian.little));
  }
  if (mime != 'image/jpeg') return null;
  var i = 2;
  while (i + 3 < b.length) {
    if (b[i++] != 0xff) throw const FormatException('Invalid JPEG header');
    while (i < b.length && b[i] == 0xff) {
      i++;
    }
    if (i >= b.length) break;
    final marker = b[i++];
    if (marker == 0xda || marker == 0xd9) break;
    if (marker == 0x01 || (marker >= 0xd0 && marker <= 0xd8)) continue;
    if (i + 2 > b.length) break;
    final size = (b[i] << 8) | b[i + 1];
    if (size < 2 || i + size > b.length) break;
    if (const {
      0xc0,
      0xc1,
      0xc2,
      0xc3,
      0xc5,
      0xc6,
      0xc7,
      0xc9,
      0xca,
      0xcb,
      0xcd,
      0xce,
      0xcf,
    }.contains(marker)) {
      if (size < 8) break;
      return ((b[i + 5] << 8) | b[i + 6], (b[i + 3] << 8) | b[i + 4]);
    }
    i += size;
  }
  throw const FormatException('Invalid JPEG dimensions');
}

void _checkDimensions(int width, int height) {
  if (width < 1 ||
      height < 1 ||
      width > 20000 ||
      height > 20000 ||
      width * height > visionMaxPixels) {
    throw const FormatException('Image dimensions exceed the safe pixel limit');
  }
}

/// Strip arbitrary metadata and bound the zlib output before handing data to
/// the image decoder, which otherwise inflates PNG IDAT without a size limit.
Uint8List _safePng(Uint8List bytes, int width, int height) {
  final d = ByteData.sublistView(bytes);
  final bitDepth = bytes[24], color = bytes[25], interlace = bytes[28];
  final channels = switch (color) {
    0 || 3 => 1,
    2 => 3,
    4 => 2,
    6 => 4,
    _ => 0,
  };
  final allowedDepths = switch (color) {
    0 => const {1, 2, 4, 8, 16},
    3 => const {1, 2, 4, 8},
    2 || 4 || 6 => const {8, 16},
    _ => const <int>{},
  };
  if (channels == 0 ||
      !allowedDepths.contains(bitDepth) ||
      interlace > 1 ||
      bytes[26] != 0 ||
      bytes[27] != 0) {
    throw const FormatException('Unsupported PNG encoding');
  }
  int passSize(int x, int y, int dx, int dy) {
    final w = width <= x ? 0 : (width - x + dx - 1) ~/ dx;
    final h = height <= y ? 0 : (height - y + dy - 1) ~/ dy;
    return w == 0 || h == 0 ? 0 : h * (1 + (w * channels * bitDepth + 7) ~/ 8);
  }

  final expected = interlace == 0
      ? passSize(0, 0, 1, 1)
      : passSize(0, 0, 8, 8) +
            passSize(4, 0, 8, 8) +
            passSize(0, 4, 4, 8) +
            passSize(2, 0, 4, 4) +
            passSize(0, 2, 2, 4) +
            passSize(1, 0, 2, 2) +
            passSize(0, 1, 1, 2);
  if (expected > _maxInflatedBytes) {
    throw const FormatException('Image decoded data exceeds the safe limit');
  }
  final out = BytesBuilder(copy: false)
    ..add(Uint8List.sublistView(bytes, 0, 8));
  final count = _BoundedSink(expected);
  final inflater = ZLibDecoder().startChunkedConversion(count);
  var offset = 8, sawHeader = false, sawData = false, sawEnd = false;
  while (offset + 12 <= bytes.length) {
    final size = d.getUint32(offset), end = offset + 12 + size;
    if (end > bytes.length) throw const FormatException('Invalid PNG chunk');
    final name = ascii.decode(
      Uint8List.sublistView(bytes, offset + 4, offset + 8),
      allowInvalid: true,
    );
    if (name == 'acTL' || name == 'fcTL' || name == 'fdAT') {
      throw const FormatException(
        'Large animated PNG images are not supported',
      );
    }
    if (!sawHeader && name != 'IHDR') {
      throw const FormatException('Invalid PNG header');
    }
    if (name == 'IHDR') {
      if (sawHeader || size != 13) {
        throw const FormatException('Invalid PNG header');
      }
      sawHeader = true;
    }
    if ((name == 'PLTE' && (size == 0 || size > 768 || size % 3 != 0)) ||
        (name == 'tRNS' && size > 256) ||
        (name == 'IEND' && size != 0)) {
      throw const FormatException('Invalid PNG chunk');
    }
    if (name == 'IDAT') {
      sawData = true;
      inflater.add(Uint8List.sublistView(bytes, offset + 8, offset + 8 + size));
    }
    if (const {'IHDR', 'PLTE', 'tRNS', 'IDAT', 'IEND'}.contains(name)) {
      out.add(Uint8List.sublistView(bytes, offset, end));
    } else if (name.codeUnitAt(0) >= 65 && name.codeUnitAt(0) <= 90) {
      throw const FormatException('Unsupported PNG critical chunk');
    }
    offset = end;
    if (name == 'IEND') {
      sawEnd = true;
      break;
    }
  }
  if (!sawData || !sawEnd) throw const FormatException('Incomplete PNG image');
  inflater.close();
  if (count.length != expected) {
    throw const FormatException('Invalid PNG pixel data');
  }
  return out.takeBytes();
}

final class _BoundedSink extends ByteConversionSink {
  final int maximum;
  int length = 0;
  _BoundedSink(this.maximum);
  @override
  void add(List<int> chunk) {
    length += chunk.length;
    if (length > maximum) {
      throw const FormatException('Image decoded data exceeds the safe limit');
    }
  }

  @override
  void close() {}
}
