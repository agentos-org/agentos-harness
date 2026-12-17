import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'harness_file_storage.dart';

// ignore: slash_for_doc_comments
/**
 * Stores Harness files in Alibaba Cloud OSS using the existing file layout.
 *
 * @author uncle
 * @since 2026/12/11 16:32
 */
final class OssHarnessFileStorage implements HarnessFileStorage {
  static const _local = LocalHarnessFileStorage();
  static const _algorithm = 'OSS4-HMAC-SHA256';
  static const _unsignedPayload = 'UNSIGNED-PAYLOAD';

  final String _root;
  final String _settingsPath;
  final Uri _endpoint;
  final String _bucket;
  final String _region;
  final String _prefix;
  final String _keyId;
  final String _keySecret;
  final String? _securityToken;
  final http.Client _client;

  OssHarnessFileStorage._(
    this._root,
    this._settingsPath,
    this._endpoint,
    this._bucket,
    this._region,
    this._prefix,
    this._keyId,
    this._keySecret,
    this._securityToken,
    this._client,
  );

  /// No settings means local storage. Partial settings fail at startup.
  static OssHarnessFileStorage? fromEnvironment({
    required Map<String, String> environment,
    required String directoryPath,
    required String toolSettingsPath,
    http.Client? client,
  }) {
    String? value(String suffix) {
      final entry = environment['HARNESS_OSS_$suffix']?.trim();
      return entry == null || entry.isEmpty ? null : entry;
    }

    const requiredNames = [
      'ENDPOINT',
      'REGION',
      'BUCKET',
      'ACCESS_KEY_ID',
      'ACCESS_KEY_SECRET',
    ];
    final values = {for (final name in requiredNames) name: value(name)};
    final prefix = value('PREFIX');
    final token = value('SECURITY_TOKEN');
    if (values.values.every((item) => item == null) &&
        prefix == null &&
        token == null) {
      return null;
    }
    final missing = requiredNames.where((name) => values[name] == null);
    if (missing.isNotEmpty) {
      throw StateError(
        'Missing Harness OSS settings: '
        '${missing.map((name) => 'HARNESS_OSS_$name').join(', ')}',
      );
    }
    final host = values['ENDPOINT']!;
    final endpoint = Uri.tryParse(
      host.contains('://') ? host : 'https://$host',
    );
    final bucket = values['BUCKET']!;
    final region = values['REGION']!;
    final keyId = values['ACCESS_KEY_ID']!;
    if (endpoint == null ||
        endpoint.scheme != 'https' ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment ||
        (endpoint.path.isNotEmpty && endpoint.path != '/') ||
        !RegExp(r'^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$').hasMatch(bucket) ||
        !RegExp(r'^[a-z0-9-]+$').hasMatch(region) ||
        !RegExp(r'^[A-Za-z0-9]+$').hasMatch(keyId) ||
        (prefix ?? 'harness')
            .split('/')
            .any(
              (segment) => segment.isEmpty || segment == '.' || segment == '..',
            )) {
      throw StateError('Invalid Harness OSS configuration');
    }

    return OssHarnessFileStorage._(
      p.normalize(p.absolute(directoryPath)),
      p.normalize(p.absolute(toolSettingsPath)),
      endpoint.replace(host: '$bucket.${endpoint.host}'),
      bucket,
      region,
      prefix ?? 'harness',
      keyId,
      values['ACCESS_KEY_SECRET']!,
      token,
      client ?? http.Client(),
    );
  }

  void close() => _client.close();

  String _key(String path) {
    final absolute = p.normalize(p.absolute(path));
    if (p.equals(_root, absolute)) return _prefix;
    if (p.isWithin(_root, absolute)) {
      return '$_prefix/${p.split(p.relative(absolute, from: _root)).join('/')}';
    }
    // An administrator may configure the settings JSON outside the data root.
    if (const [
      '',
      '.tmp',
      '.skills.json',
      '.skills.json.tmp',
    ].any((suffix) => absolute == '$_settingsPath$suffix')) {
      return '$_prefix/settings/harness-settings.json${absolute.substring(_settingsPath.length)}';
    }
    throw FileSystemException('Path is outside Harness storage', path);
  }

  @override
  HarnessStorageFile file(String path) => _OssStorageFile(this, path);

  @override
  Future<void> createDirectory(String path) => _local.createDirectory(path);

  @override
  Stream<HarnessStorageFile> listFiles(
    String path, {
    bool followLinks = false,
  }) async* {
    final prefix = '${_key(path)}/';
    await for (final key in _list(prefix)) {
      final name = key.substring(prefix.length);
      if (name.isNotEmpty &&
          !name.contains('/') &&
          name != '.' &&
          name != '..' &&
          p.basename(name) == name) {
        yield file(p.join(path, name));
      }
    }
  }

  // All workers using this storage share the local data directory and SQLite.
  @override
  Future<T> withLock<T>(String path, Future<T> Function() action) =>
      _local.withLock(path, action);

  Stream<String> _list(String prefix) async* {
    String? token;
    do {
      final response = await _request(
        'GET',
        '',
        query: {
          'list-type': '2',
          'delimiter': '/',
          'prefix': prefix,
          if (token != null) 'continuation-token': token,
        },
      );
      final result = _parseXml(response);
      if (result.name.local != 'ListBucketResult') {
        throw FileSystemException('Invalid OSS object listing', prefix);
      }
      for (final object in result.findElements('Contents')) {
        final key = object.getElement('Key')?.innerText;
        if (key != null && key.startsWith(prefix)) yield key;
      }
      if (result.getElement('IsTruncated')?.innerText != 'true') return;
      final next = result.getElement('NextContinuationToken')?.innerText;
      if (next == null || next.isEmpty || next == token) {
        throw FileSystemException('Invalid OSS continuation token', prefix);
      }
      token = next;
    } while (true);
  }

  Future<({int size, DateTime modified, DateTime revision, bool appendable})?>
  _head(String key) async {
    final response = await _request('HEAD', key, allowMissing: true);
    if (response.statusCode == HttpStatus.notFound) return null;
    final headers = response.headers;
    final size = int.tryParse(headers['content-length'] ?? '');
    final modified = headers['last-modified'];
    final etag = headers['etag'];
    if (size == null || size < 0 || modified == null || etag == null) {
      throw FileSystemException('Incomplete OSS object metadata', key);
    }
    // A replacement can keep both the size and the second-resolution timestamp.
    final fingerprint = sha256
        .convert(utf8.encode(etag))
        .bytes
        .take(6)
        .fold(0, (value, byte) => (value << 8) | byte);
    return (
      size: size,
      modified: HttpDate.parse(modified),
      revision: DateTime.fromMicrosecondsSinceEpoch(fingerprint, isUtc: true),
      appendable: headers['x-oss-object-type'] == 'Appendable',
    );
  }

  Future<Uint8List> _get(String key) async =>
      (await _request('GET', key)).bodyBytes;

  Future<void> _put(String key, List<int> bytes) async {
    await _request('PUT', key, body: bytes);
  }

  Future<void> _append(String key, List<int> bytes, int position) async {
    await _request(
      'POST',
      key,
      body: bytes,
      query: {'append': '', 'position': '$position'},
    );
  }

  Future<void> _delete(String key) async {
    await _request('DELETE', key);
  }

  Future<void> _rename(String source, String destination) async {
    if (source == destination) return;
    final response = await _request(
      'PUT',
      destination,
      headers: {'x-oss-copy-source': '/$_bucket/${_encodeKey(source)}'},
    );
    if (_parseXml(response).name.local != 'CopyObjectResult') {
      throw FileSystemException(
        'OSS copy did not publish the object',
        destination,
      );
    }
    try {
      await _delete(source);
    } on FileSystemException {
      // The destination was published. Readers ignore leftover temporary files.
    }
  }

  XmlElement _parseXml(http.Response response) {
    try {
      return XmlDocument.parse(utf8.decode(response.bodyBytes)).rootElement;
    } on FormatException {
      throw FileSystemException('Invalid OSS XML response');
    }
  }

  Future<http.Response> _request(
    String method,
    String key, {
    Map<String, String> query = const {},
    Map<String, String> headers = const {},
    List<int>? body,
    bool allowMissing = false,
  }) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final timestamp =
        '${now.substring(0, 19).replaceAll(RegExp(r'[-:]'), '')}Z';
    final date = timestamp.substring(0, 8);
    final fields = query.entries.map((entry) {
      final name = _encode(entry.key);
      return entry.value.isEmpty ? name : '$name=${_encode(entry.value)}';
    }).toList()..sort();
    final canonicalQuery = fields.join('&');
    final objectPath = '/${_encodeKey(key)}';
    final uri = Uri.parse(
      '${_endpoint.origin}$objectPath'
      '${canonicalQuery.isEmpty ? '' : '?$canonicalQuery'}',
    );
    final signed = <String, String>{
      ...headers,
      if (body != null) 'content-type': 'application/octet-stream',
      'x-oss-content-sha256': _unsignedPayload,
      'x-oss-date': timestamp,
      if (_securityToken != null) 'x-oss-security-token': _securityToken,
    };
    final names = signed.keys.toList()..sort();
    final canonical = [
      method,
      '/$_bucket$objectPath',
      canonicalQuery,
      names.map((name) => '$name:${signed[name]!.trim()}\n').join(),
      '',
      _unsignedPayload,
    ].join('\n');
    const service = 'oss';
    const terminator = 'aliyun_v4_request';
    final scope = '$date/$_region/$service/$terminator';
    List<int> signingKey = utf8.encode('aliyun_v4$_keySecret');
    for (final part in [date, _region, service, terminator]) {
      signingKey = Hmac(sha256, signingKey).convert(utf8.encode(part)).bytes;
    }
    final canonicalHash = sha256.convert(utf8.encode(canonical));
    final signature = Hmac(
      sha256,
      signingKey,
    ).convert(utf8.encode('$_algorithm\n$timestamp\n$scope\n$canonicalHash'));
    final cancellation = Completer<void>();
    final request = http.AbortableRequest(
      method,
      uri,
      abortTrigger: cancellation.future,
    )..followRedirects = false;
    if (body != null) request.bodyBytes = body;
    request.headers.addAll({
      ...signed,
      'authorization':
          '$_algorithm Credential=$_keyId/$scope,Signature=$signature',
    });

    http.Response response;
    try {
      response = await _client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(
            const Duration(seconds: 30),
            onTimeout: () {
              cancellation.complete();
              throw TimeoutException('OSS request timed out');
            },
          );
    } on http.ClientException {
      throw FileSystemException('OSS $method request failed', key);
    } on TimeoutException {
      throw FileSystemException('OSS $method request timed out', key);
    }
    if ((response.statusCode >= 200 && response.statusCode < 300) ||
        (allowMissing && response.statusCode == HttpStatus.notFound)) {
      return response;
    }
    throw FileSystemException(
      'OSS $method returned HTTP ${response.statusCode}',
      key,
    );
  }

  static String _encode(String value) =>
      Uri.encodeComponent(value).replaceAllMapped(
        RegExp(r"[!'()*]"),
        (match) =>
            '%${match[0]!.codeUnitAt(0).toRadixString(16).toUpperCase()}',
      );

  static String _encodeKey(String key) => key.split('/').map(_encode).join('/');
}

final class _OssStorageFile implements HarnessStorageFile {
  final OssHarnessFileStorage _storage;

  @override
  final String path;

  const _OssStorageFile(this._storage, this.path);

  String get _key => _storage._key(path);

  @override
  Future<bool> exists() async => await _storage._head(_key) != null;

  @override
  Future<HarnessFileMetadata> stat() async {
    final info = await _storage._head(_key);
    final epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    return (
      isFile: info != null,
      size: info?.size ?? 0,
      modified: info?.modified ?? epoch,
      changed: info?.revision ?? epoch,
    );
  }

  @override
  Future<int> length() async {
    final info = await _storage._head(_key);
    if (info == null) {
      throw FileSystemException('OSS file does not exist', path);
    }
    return info.size;
  }

  @override
  Future<Uint8List> readAsBytes() => _storage._get(_key);

  @override
  Future<String> readAsString() async => utf8.decode(await readAsBytes());

  @override
  Future<List<String>> readAsLines() async =>
      const LineSplitter().convert(await readAsString());

  @override
  Future<void> writeAsString(
    String contents, {
    bool append = false,
    bool flush = false,
  }) async {
    final bytes = utf8.encode(contents);
    if (!append) {
      await _storage._put(_key, bytes);
      return;
    }
    final current = await _storage._head(_key);
    if (current == null || current.appendable) {
      await _storage._append(_key, bytes, current?.size ?? 0);
    } else {
      // Normal objects can result from a manual import, copy or truncation.
      final previous = await readAsBytes();
      await _storage._put(_key, [...previous, ...bytes]);
    }
  }

  @override
  Future<void> truncate(int length) async {
    final bytes = await readAsBytes();
    final resized = Uint8List(length)
      ..setRange(0, length < bytes.length ? length : bytes.length, bytes);
    await _storage._put(_key, resized);
  }

  @override
  Future<void> rename(String destination) =>
      _storage._rename(_key, _storage._key(destination));

  @override
  Future<void> delete() => _storage._delete(_key);
}
