import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/src/agent/vision_assistance.dart';
import 'package:agentos_harness/src/agent/vision_image_preprocessor.dart';
import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as image;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late WorkspaceExecutionContext workspace;
  setUp(() {
    root = Directory.systemTemp.createTempSync('harness-vision-test-');
    workspace = WorkspaceExecutionContext(
      workspaceId: 'test',
      workspaceRevision: 1,
      canonicalRoot: root.resolveSymbolicLinksSync(),
      workingDirectory: root.path,
    );
  });
  tearDown(() => root.deleteSync(recursive: true));

  test(
    'ordinary PNG and JPEG preserve bytes and report original coordinates',
    () async {
      final synthetic = image.Image(width: 32, height: 16, numChannels: 3);
      for (final fixture in [
        (name: 'normal.png', bytes: image.encodePng(synthetic)),
        (name: 'normal.jpg', bytes: image.encodeJpg(synthetic)),
      ]) {
        final file = File('${root.path}/${fixture.name}')
          ..writeAsBytesSync(fixture.bytes);
        final result = await prepareVisionFile(file);
        expect(result.bytes, fixture.bytes);
        expect(result.metadata['width'], 32);
        expect(result.metadata['height'], 16);
        expect(result.metadata['coordinateSpace'], 'original_image_pixels');
        expect(result.metadata['resized'], false);
      }
    },
  );

  test('large PNG is resized without changing the source or its coordinate metadata', () async {
    final original = _largePng();
    expect(original.length, greaterThan(visionDirectImageBytes));
    final file = File('${root.path}/large.png')..writeAsBytesSync(original);
    final hash = sha256.convert(original).toString();
    final vision = VisionAssistance(LLMConfig(model: 'test'), [], null);
    final id = await vision.resolveSource(
      {'path': 'large.png'},
      workspace,
      'test',
    );
    final info = vision.imageInfo(id);
    final prepared = base64Decode(vision.imagePart(id).source.value);
    final decoded = image.decodePng(prepared)!;
    expect(decoded.width, 1600);
    expect(decoded.height, 1333);
    expect(info['width'], decoded.width);
    expect(info['height'], decoded.height);
    expect(info['originalWidth'], 3000);
    expect(info['originalHeight'], 2500);
    expect(info['coordinateSpace'], 'processed_image_pixels');
    expect(info['resized'], true);
    expect(prepared.length, lessThanOrEqualTo(8 * 1024 * 1024));
    expect(sha256.convert(file.readAsBytesSync()).toString(), hash);
    expect(root.listSync().map((entry) => entry.path), [file.path]);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a 9 MiB image is reduced before base64 expands the request', () async {
    final original = Uint8List.fromList(
      image.encodePng(image.Image(width: 32, height: 16, numChannels: 3)),
    );
    final block = _pngChunk(
      'tEXt',
      Uint8List(1024 * 1024)..setRange(0, 8, ascii.encode('testkey\u0000')),
    );
    final file = File('${root.path}/moderate.png');
    final writer = await file.open(mode: FileMode.write);
    await writer.writeFrom(original.sublist(0, original.length - 12));
    for (var i = 0; i < 9; i++) {
      await writer.writeFrom(block);
    }
    await writer.writeFrom(original.sublist(original.length - 12));
    await writer.close();
    final originalSize = await file.length();
    expect(originalSize, greaterThan(visionDirectImageBytes));
    expect(originalSize, lessThan(20 * 1024 * 1024));

    final vision = VisionAssistance(LLMConfig(model: 'test'), [], null);
    final id = await vision.resolveSource({'path': 'moderate.png'}, workspace, 'inspect');
    final info = vision.imageInfo(id);
    final part = vision.imagePart(id);
    expect(info['processed'], true);
    expect(info['originalWidth'], 32);
    expect(info['originalHeight'], 16);
    expect(info['coordinateSpace'], 'processed_image_pixels');
    expect(base64Decode(part.source.value).length, lessThanOrEqualTo(4 * 1024 * 1024));
    expect(part.source.value.length, lessThanOrEqualTo(4 * ((4 * 1024 * 1024 + 2) ~/ 3)));
    expect(await file.length(), originalSize);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('large GIF and animated PNG retain the previous direct-send behavior', () async {
    final gif = Uint8List(visionDirectImageBytes + 1);
    gif.setRange(0, 6, ascii.encode('GIF89a'));
    gif.setRange(6, 10, [1, 0, 1, 0]);
    final png = Uint8List.fromList(image.encodePng(image.Image(width: 1, height: 1)));
    final padding = _pngChunk('tEXt', Uint8List(visionDirectImageBytes));
    final animated = (BytesBuilder(copy: false)
          ..add(png.sublist(0, 33))
          ..add(_pngChunk('acTL', Uint8List(8)))
          ..add(padding)
          ..add(png.sublist(33)))
        .takeBytes();
    for (final bytes in [gif, animated]) {
      final prepared = await prepareVisionBytes(bytes);
      expect(prepared.bytes, same(bytes));
      expect(prepared.metadata['processed'], false);
      expect(prepared.metadata['coordinateSpace'], 'original_image_pixels');
    }

    final vision = VisionAssistance(LLMConfig(model: 'test'), [], null);
    vision.capture({'images': [
      {'mime_type': 'image/gif', 'data_base64': base64Encode(gif)},
    ]}, 'capture');
    final id = await vision.resolveSource({'imageId': 'image:capture:0'}, null, 'inspect');
    expect(id, 'image:capture:0');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a 99 MiB PNG is inspected using a bounded in-memory copy', () async {
    final original = Uint8List.fromList(
      image.encodePng(image.Image(width: 1, height: 1)),
    );
    final text = Uint8List(1024 * 1024)
      ..setRange(0, 8, ascii.encode('testkey\u0000'));
    final block = _pngChunk('tEXt', text);
    final file = File('${root.path}/ninety-nine.png');
    final writer = await file.open(mode: FileMode.write);
    await writer.writeFrom(original.sublist(0, original.length - 12));
    for (var i = 0; i < 99; i++) {
      await writer.writeFrom(block);
    }
    await writer.writeFrom(original.sublist(original.length - 12));
    await writer.close();
    final length = await file.length();
    expect(length, greaterThanOrEqualTo(99 * 1024 * 1024));
    final result = await prepareVisionFile(file);
    expect(result.metadata['originalWidth'], 1);
    expect(result.metadata['coordinateSpace'], 'processed_image_pixels');
    expect(image.decodePng(result.bytes), isNotNull);
    expect(await file.length(), length);
    expect(root.listSync().map((entry) => entry.path), [file.path]);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'large JPEG is converted to bounded PNG while preserving the source',
    () async {
      final jpeg = image.encodeJpg(
        image.Image(width: 32, height: 16, numChannels: 3),
      );
      final file = File('${root.path}/large.jpg');
      final writer = await file.open(mode: FileMode.write);
      await writer.writeFrom(jpeg.sublist(0, 2));
      final appMarker = Uint8List(65537)..setRange(0, 4, [255, 239, 255, 255]);
      for (var i = 0; i < 321; i++) {
        await writer.writeFrom(appMarker);
      }
      await writer.writeFrom(jpeg.sublist(2));
      await writer.close();
      final length = await file.length();
      expect(length, greaterThan(visionDirectImageBytes));
      final result = await prepareVisionFile(file);
      expect(result.mimeType, 'image/png');
      expect(result.metadata['originalWidth'], 32);
      expect(result.metadata['originalHeight'], 16);
      expect(result.metadata['coordinateSpace'], 'processed_image_pixels');
      expect(await file.length(), length);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'oversized corrupt PNG is rejected without leaving temporary files',
    () async {
      final b = Uint8List(visionDirectImageBytes + 1);
      b.setRange(0, 8, [137, 80, 78, 71, 13, 10, 26, 10]);
      b.setRange(12, 16, ascii.encode('IHDR'));
      final header = ByteData.sublistView(b);
      header.setUint32(16, 1);
      header.setUint32(20, 1);
      b[24] = 8;
      b[25] = 2;
      header.setUint32(8, b.length);
      final file = File('${root.path}/invalid.png')..writeAsBytesSync(b);
      await expectLater(
        prepareVisionFile(file),
        throwsA(isA<FormatException>()),
      );
      expect(root.listSync().map((entry) => entry.path), [file.path]);
    },
  );

  test(
    'rejects oversized sources and excessive pixel dimensions before decoding',
    () async {
      final file = File('${root.path}/too-large.png');
      final handle = await file.open(mode: FileMode.write);
      await handle.truncate(visionMaxSourceBytes + 1);
      await handle.close();
      await expectLater(
        prepareVisionFile(file),
        throwsA(isA<FormatException>()),
      );
      final invalid = Uint8List.fromList(
        image.encodePng(image.Image(width: 1, height: 1)),
      );
      ByteData.sublistView(invalid).setUint32(16, 50000);
      await expectLater(
        prepareVisionBytes(invalid),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test(
    'rejects a PNG whose compressed data expands beyond its declared pixels',
    () async {
      final original = Uint8List.fromList(
        image.encodePng(image.Image(width: 1, height: 1)),
      );
      final block = _pngChunk(
        'tEXt',
        Uint8List(1024 * 1024)..setRange(0, 2, [97, 0]),
      );
      final bomb = _pngChunk(
        'IDAT',
        Uint8List.fromList(ZLibEncoder().convert(Uint8List(1024 * 1024))),
      );
      final file = File('${root.path}/bomb.png');
      final writer = await file.open(mode: FileMode.write);
      await writer.writeFrom(original.sublist(0, 33));
      for (var i = 0; i < 21; i++) {
        await writer.writeFrom(block);
      }
      await writer.writeFrom(bomb);
      await writer.writeFrom(original.sublist(original.length - 12));
      await writer.close();
      await expectLater(
        prepareVisionFile(file),
        throwsA(isA<FormatException>()),
      );
      expect(root.listSync().map((entry) => entry.path), [file.path]);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'cancelling while resizing stops the worker and leaves the source intact',
    () async {
      final original = _largePng();
      final file = File('${root.path}/cancel.png')..writeAsBytesSync(original);
      final control = ExecutionControl();
      final pending = prepareVisionBytes(original, control: control);
      Timer.run(control.requestCancel);
      await expectLater(pending, throwsA(isA<ExecutionCancelled>()));
      expect(file.lengthSync(), original.length);
      expect(root.listSync().map((entry) => entry.path), [file.path]);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a large captured image produces a separate processed resource',
    () async {
      final original = _largePng();
      final data = base64Encode(original);
      final vision = VisionAssistance(LLMConfig(model: 'test'), [], null);
      vision.capture({
        'images': [
          {'mime_type': 'image/png', 'data_base64': data},
        ],
      }, 'capture');
      final processedId = await vision.resolveSource(
        {'imageId': 'image:capture:0'},
        null,
        'inspect',
      );
      expect(processedId, 'image:inspect:processed');
      expect(
        vision.imageInfo(processedId)['originalImageId'],
        'image:capture:0',
      );
      expect(
        vision.imageInfo(processedId)['coordinateSpace'],
        'processed_image_pixels',
      );
      expect(vision.imageResource('image:capture:0')['data_base64'], data);
      expect(
        image.decodePng(
          base64Decode(vision.imagePart(processedId).source.value),
        ),
        isNotNull,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'large processing is bounded and releases its slot on cancellation',
    () async {
      final bytes = _largePng();
      final control = ExecutionControl();
      final first = prepareVisionBytes(bytes, control: control);
      await expectLater(
        prepareVisionBytes(bytes),
        throwsA(
          predicate<Object>(
            (error) =>
                error is FormatException && error.message.contains('busy'),
          ),
        ),
      );
      control.requestCancel();
      await expectLater(first, throwsA(isA<ExecutionCancelled>()));
      expect((await prepareVisionBytes(bytes)).metadata['resized'], true);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a steer consumed by another listener does not strand the image worker',
    () async {
      final bytes = _largePng();
      final control = ExecutionControl();
      final earlierListener = control.signals.listen((signal) {
        if (signal == ExecutionSignal.steer) {
          control.takeSteeringInstruction();
        }
      });
      addTearDown(earlierListener.cancel);
      final pending = prepareVisionBytes(bytes, control: control);
      Timer.run(
        () => control.requestSteer(
          AgentMessage(role: AgentMessageRole.user, content: 'redirect'),
        ),
      );
      final result = await pending.timeout(const Duration(seconds: 30));
      expect(result.metadata['width'], 1600);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'outside-workspace symlinks remain forbidden for large images',
    () async {
      final outside = Directory.systemTemp.createTempSync(
        'harness-vision-outside-',
      );
      addTearDown(() => outside.deleteSync(recursive: true));
      final file = File('${outside.path}/secret.png')..writeAsBytesSync([1]);
      Link('${root.path}/link.png').createSync(file.path);
      final vision = VisionAssistance(LLMConfig(model: 'test'), [], null);
      await expectLater(
        vision.resolveSource({'path': 'link.png'}, workspace, 'test'),
        throwsA(isA<FormatException>()),
      );
    },
  );
}

Uint8List _largePng() => Uint8List.fromList(
  image.encodePng(
    image.Image(width: 3000, height: 2500, numChannels: 3),
    level: 0,
  ),
);

Uint8List _pngChunk(String kind, Uint8List data) {
  final result = Uint8List(data.length + 12);
  final view = ByteData.sublistView(result);
  view.setUint32(0, data.length);
  result.setRange(4, 8, ascii.encode(kind));
  result.setRange(8, 8 + data.length, data);
  var crc = 0xffffffff;
  for (var i = 4; i < data.length + 8; i++) {
    crc ^= result[i];
    for (var b = 0; b < 8; b++) {
      crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  view.setUint32(data.length + 8, (crc ^ 0xffffffff) & 0xffffffff);
  return result;
}
