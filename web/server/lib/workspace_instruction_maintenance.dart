import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

import 'harness_workspace_service.dart';

/// Records verified paths and commands without accepting generated instructions.
final class WorkspaceInstructionMaintenance {
  static const _start = '<!-- harness:workspace-facts:start -->';
  static const _end = '<!-- harness:workspace-facts:end -->';
  static final _block = RegExp(
    '${RegExp.escape(_start)}.*?${RegExp.escape(_end)}',
    dotAll: true,
  );
  static const _files = [
    'README.md',
    'ARCHITECTURE.md',
    'CONTRIBUTING.md',
    'package.json',
    'pubspec.yaml',
    'Cargo.toml',
    'pyproject.toml',
    'go.mod',
  ];
  static const _directories = ['docs', 'src', 'lib', 'test', 'tests'];
  final HarnessWorkspaceService workspaces;
  final Directory stateDirectory;
  final _pending = <String, Future<void>>{};

  WorkspaceInstructionMaintenance(this.workspaces, this.stateDirectory);

  Future<void> maintain(
    WorkspaceExecutionContext context, {
    List<HarnessEvent> events = const [],
    String? appId,
  }) async {
    final commands = _verifiedCommands(context, events);
    await Future.wait(
      context.canonicalRoots.map((root) async {
        final update = (_pending[root] ?? Future<void>.value()).then((_) async {
          try {
            final registered = await workspaces.read(
              context.workspaceId,
              appId: appId,
            );
            if (registered == null ||
                registered.isArchived ||
                registered.revision != context.workspaceRevision ||
                !registered.folderPaths.contains(root) ||
                await Directory(root).resolveSymbolicLinks() != root) {
              return;
            }
            final verified = commands[root] ?? const <String>{};
            try {
              await _maintainRoot(root, verified);
            } on _WorkspaceInstructionChanged {
              await _maintainRoot(root, verified);
            }
          } catch (error) {
            stderr.writeln(
              'Harness workspace instruction maintenance skipped: ${error.runtimeType}',
            );
          }
        });
        _pending[root] = update;
        await update;
        if (identical(_pending[root], update)) _pending.remove(root);
      }),
    );
  }

  static const _commandPattern =
      r'- Verified command: `(dart test|flutter test|(?:npm|pnpm|yarn|bun) run (?:build|test|lint)|cargo (?:build|test|check)|go test \./\.\.\.|pytest)`';
  static final _commandEntry = RegExp('^$_commandPattern\$');

  Map<String, Set<String>> _verifiedCommands(
    WorkspaceExecutionContext context,
    List<HarnessEvent> events,
  ) {
    final started = <(String?, Object?, Object?), Map>{};
    final verified = <String, Set<String>>{};
    for (final event in events) {
      final data = event.payload;
      if (data['functionName'] != 'PTYServer_spawnAndAttach' ||
          event.callId == null ||
          data['idempotencyKey'] is! String)
        continue;
      final key = (event.callId, data['toolId'], data['idempotencyKey']);
      if (event.type == HarnessEventType.toolStarted &&
          data['arguments'] is Map) {
        started[key] = data['arguments'] as Map;
      }
      if (event.type != HarnessEventType.toolCompleted) continue;
      final args = started.remove(key);
      if (args == null) continue;
      final cwd = args['cwd'];
      final executable = args['file'];
      final arguments = args['args'];
      if (cwd is! String ||
          !context.canonicalRoots.contains(cwd) ||
          executable is! String ||
          executable.contains(RegExp(r'\s')) ||
          arguments is! List ||
          !arguments.every(
            (value) => value is String && !value.contains(RegExp(r'\s')),
          ) ||
          args.keys.any(
            (key) => !const {'cwd', 'file', 'args', 'waitMs'}.contains(key),
          ))
        continue;
      final entry =
          '- Verified command: `${[executable, ...arguments].join(' ')}`';
      if (!_commandEntry.hasMatch(entry) ||
          !_exitedSuccessfully(data['result']))
        continue;
      verified.putIfAbsent(cwd, () => <String>{}).add(entry);
    }
    return verified;
  }

  bool _exitedSuccessfully(Object? result) {
    if (result is String) {
      try {
        result = jsonDecode(result);
      } on FormatException {
        return false;
      }
    }
    if (result is! Map ||
        result['streamEvents'] is! List ||
        result['streamEventsTruncated'] == true)
      return false;
    final events = result['streamEvents'] as List;
    return events.any((event) {
      if (event is! Map || event['event'] != 'data') return false;
      final payload = event['result'];
      return payload is Map &&
          payload['type'] == 'exit' &&
          payload['exitCode'] == 0;
    });
  }

  Future<void> _maintainRoot(String root, Set<String> verifiedCommands) async {
    final entries = <String>[
      for (final name in _files)
        if (await FileSystemEntity.type(
              path.join(root, name),
              followLinks: false,
            ) ==
            FileSystemEntityType.file)
          '- `$name`',
      for (final name in _directories)
        if (await FileSystemEntity.type(
              path.join(root, name),
              followLinks: false,
            ) ==
            FileSystemEntityType.directory)
          '- `$name/`',
    ];
    final directory = await stateDirectory.create(recursive: true);
    final key = _digest(root);
    final lock = await File(
      path.join(directory.path, '$key.lock'),
    ).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
      final state = File(path.join(directory.path, key));
      final previous = await state.exists()
          ? jsonDecode(await state.readAsString()) as Map
          : null;
      final oldManaged = (previous?['managed'] as List? ?? const [])
          .cast<String>()
          .toSet();
      final suppressed = (previous?['suppressed'] as List? ?? const [])
          .cast<String>()
          .toSet();
      final file = File(path.join(root, 'AGENTS.md'));
      final original = await _read(file);
      final content = original ?? '';
      final matches = _block.allMatches(content).toList();
      if (matches.length > 1) return;
      final match = matches.singleOrNull;
      if (match == null) {
        if (previous != null ||
            content.contains(_start) ||
            content.contains(_end) ||
            (entries.isEmpty && verifiedCommands.isEmpty))
          return;
      } else if (previous == null ||
          content.indexOf(_start) != content.lastIndexOf(_start) ||
          content.indexOf(_end) != content.lastIndexOf(_end)) {
        return;
      }
      final currentLines =
          match?.group(0)!.split('\n') ??
          [_start, '## Workspace facts verified by Harness', '', _end];
      currentLines.removeLast();
      final present = currentLines.toSet();
      suppressed.addAll(oldManaged.difference(present));

      // Preserve edited lines and remember removed entries across restarts.
      final desired = <String>{
        ...entries,
        ...oldManaged.where(_commandEntry.hasMatch),
        ...verifiedCommands,
      }..removeAll(suppressed);
      currentLines.removeWhere(
        (line) => oldManaged.contains(line) && !desired.contains(line),
      );
      currentLines.addAll(desired.difference(present));
      final nextManaged = desired.where(
        (line) => oldManaged.contains(line) || !present.contains(line),
      );
      final managed = [...currentLines, _end].join('\n');
      final nextState = jsonEncode({
        'managed': nextManaged.toList(),
        'suppressed': suppressed.toList(),
      });
      final updated = match == null
          ? '${content.isEmpty ? '' : '$content${content.endsWith('\n') ? '\n' : '\n\n'}'}$managed\n'
          : content.replaceRange(match.start, match.end, managed);
      if (updated == content) {
        if (previous != null && jsonEncode(previous) != nextState) {
          await state.writeAsString(nextState, flush: true);
        }
        return;
      }
      if (utf8.encode(updated).length >
          HarnessWorkspaceService.maxInstructionBytes)
        return;

      final temporary = await Directory(
        root,
      ).createTemp('.harness-instructions-');
      try {
        final staged = await File(
          path.join(temporary.path, 'AGENTS.md'),
        ).writeAsString(updated, flush: true);
        if (original != null && !Platform.isWindows) {
          final mode = (await file.stat()).mode & 0x1ff;
          final chmod = await Process.run('chmod', [
            mode.toRadixString(8),
            staged.path,
          ]);
          if (chmod.exitCode != 0) return;
        }
        if (await Directory(root).resolveSymbolicLinks() != root) return;
        if (await _read(file) != original) {
          throw const _WorkspaceInstructionChanged();
        }
        await staged.rename(file.path);
        await state.writeAsString(nextState, flush: true);
      } finally {
        await temporary.delete(recursive: true);
      }
    } finally {
      await lock.close();
    }
  }

  Future<String?> _read(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file ||
        await file.length() > HarnessWorkspaceService.maxInstructionBytes) {
      throw StateError('Workspace instructions cannot be maintained safely');
    }
    return utf8.decode(await file.readAsBytes());
  }

  static String _digest(String value) =>
      sha256.convert(utf8.encode(value)).toString();
}

final class _WorkspaceInstructionChanged implements Exception {
  const _WorkspaceInstructionChanged();
}
