import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:path/path.dart' as path;

/// Deletes engine-owned sessions associated with a deleted Harness thread.
final class NativeSessionCleanup {
  final ProviderSessionStore bindings;
  final Map<String, String> environment;
  final String? deepseekPackageRoot;

  NativeSessionCleanup(
    this.bindings,
    this.environment, {
    this.deepseekPackageRoot,
  });

  Future<void> deleteThread(
    String threadId, {
    ModelExecutor? activeExecutor,
  }) async {
    final sessions = await bindings.listForThread(threadId);
    final temporaryCodex = <String, CodexAppServerClient>{};
    try {
      for (final binding in sessions) {
        for (final sessionId in {
          ...binding.previousSessionIds,
          binding.sessionId,
        }) {
          if (binding.provider == 'codex') {
            final activeClient = activeExecutor is CodexModelExecutor
                ? activeExecutor.client
                : null;
            final root = binding.storageRoot;
            final client =
                activeClient != null &&
                    (root == null || activeClient.codexHome == root)
                ? activeClient
                : temporaryCodex.putIfAbsent(
                    root ?? '',
                    () => CodexAppServerClient(
                      options: CodexAppServerOptions.fromEnvironment(
                        environment: environment,
                        environmentOverrides: {
                          if (root != null) 'CODEX_HOME': root,
                        },
                      ),
                    ),
                  );
            try {
              await client.request('thread/delete', {'threadId': sessionId});
            } on CodexProtocolException catch (error) {
              final message = error.message.toLowerCase();
              if (!message.contains('not found') &&
                  !message.contains('no rollout found'))
                rethrow;
            }
          } else if (binding.provider == 'deepseek') {
            await _deleteDeepSeek(binding, sessionId);
          } else {
            throw StateError(
              'Unknown native session provider: ${binding.provider}',
            );
          }
        }
        await bindings.remove(binding);
      }
    } finally {
      for (final client in temporaryCodex.values) {
        await client.close();
      }
    }
  }

  Future<void> _deleteDeepSeek(
    ProviderSessionBinding binding,
    String sessionId,
  ) async {
    if (!RegExp(
      r'^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$',
    ).hasMatch(sessionId)) {
      throw StateError('Cannot safely locate the DeepSeek session');
    }
    final configured =
        binding.storageRoot ??
        environment['DSH_HOME'] ??
        environment['DEEPSEEK_HARNESS_HOME'];
    final home =
        configured ??
        (environment['HOME'] == null
            ? null
            : path.join(environment['HOME']!, '.dsh'));
    if (home == null || home.trim().isEmpty) {
      throw StateError('Cannot locate the DeepSeek session directory');
    }
    final root = Directory(path.join(home, 'sessions'));
    if (!await root.exists()) return;
    final packageRoot =
        deepseekPackageRoot ??
        DeepSeekAcpOptions.fromEnvironment(
          environment: environment,
        ).workingDirectory;
    if (packageRoot == null) {
      throw StateError('Cannot locate the DeepSeek persistence runtime');
    }
    final node = environment['NODE_BIN']?.trim();
    final result =
        await Process.run(node == null || node.isEmpty ? 'node' : node, [
          '--input-type=module',
          '-e',
          _deepSeekDeleteScript,
          root.absolute.path,
          sessionId,
        ], workingDirectory: packageRoot);
    if (result.exitCode != 0) {
      throw StateError('DeepSeek session cleanup failed: ${result.stderr}');
    }
  }
}

// Use the installed engine's own storage reader so version migrations and
// compressed headers follow the same rules as its session list. Keep native
// write ownership until the root and any subagent sessions have been removed.
const _deepSeekDeleteScript = r'''
import { Context } from '@deepseek-ai/cordis';
import * as Jsonl from '@deepseek-ai/dsh-session-persistence-jsonl';
import { lstat, readdir, rm } from 'node:fs/promises';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
const root = resolve(process.argv[1]);
const target = process.argv[2];
const ctx = new Context();
const handles = [];
try {
  await ctx.plugin(Jsonl, { root });
  const all = await ctx.sessionPersistence.list();
  const owned = new Set([target]);
  let changed = true;
  while (changed) {
    changed = false;
    for (const item of all) {
      const h = item.header;
      if (h.origin === 'subagent' && owned.has(h.parentSession) && !owned.has(h.id)) {
        owned.add(h.id); changed = true;
      }
    }
  }
  const selected = all.filter(item => owned.has(item.header.id));
  for (const item of selected) handles.push(await ctx.sessionPersistence.open(item.header.id, 'write'));
  for (const item of selected) {
    const id = item.header.id;
    if (typeof id !== 'string' || !/^[A-Za-z0-9_.-]+$/.test(id) || id === '.' || id === '..') throw Error('unsupported session identity');
    const dirs = [];
    if (item.location?.kind === 'jsonl' && typeof item.location.path === 'string') {
      dirs.push(resolve(dirname(item.location.path)));
    } else {
      for (const project of await readdir(root, {withFileTypes:true})) {
        if (!project.isDirectory()) continue;
        const dir = join(root, project.name, id);
        try { if ((await lstat(dir)).isDirectory()) dirs.push(dir); }
        catch (error) { if (error.code !== 'ENOENT') throw error; }
      }
    }
    if (dirs.length !== 1) throw Error('session location unavailable or ambiguous');
    const rel = relative(root, dirs[0]);
    if (isAbsolute(rel) || rel.startsWith('..' + sep) || rel.split(sep).length !== 2) throw Error('unsafe session location');
    await rm(dirs[0], { recursive: true, force: true });
  }
} finally {
  for (const handle of handles.reverse()) await handle.close();
  await ctx.fiber.dispose();
}
''';
