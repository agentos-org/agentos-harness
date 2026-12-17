import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/native_session_cleanup.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  final desktopRoot = path.normalize(
    path.join(Directory.current.path, '../../../..'),
  );
  final bundle = path.join(
    desktopRoot,
    'assets/bin/harness_server/darwin-arm64/bundle',
  );
  final node = path.join(bundle, 'node');
  final packageRoot = path.join(bundle, 'vendor/deepseek-harness');
  test('deletes a DeepSeek session and its native subagent logs', () async {
    final root = await Directory.systemTemp.createTemp('native-cleanup-');
    addTearDown(() => root.delete(recursive: true));
    final sessions = path.join(root.path, 'sessions');
    const parent = '11111111-1111-4111-8111-111111111111';
    const child = '22222222-2222-4222-8222-222222222222';
    const other = '33333333-3333-4333-8333-333333333333';
    final seed = await Process.run(node, [
      '--input-type=module',
      '-e',
      r'''
import { Context } from '@deepseek-ai/cordis';
import * as Jsonl from '@deepseek-ai/dsh-session-persistence-jsonl';
import { SESSION_FORMAT_VERSION } from '@deepseek-ai/dsh-session';
const ctx = new Context(); await ctx.plugin(Jsonl, {root: process.argv[1]});
for (const [id,parent] of [[process.argv[2],null],[process.argv[3],process.argv[2]],[process.argv[4],null]]) {
  const h = await ctx.sessionPersistence.create({id,version:SESSION_FORMAT_VERSION,createdAt:1,isSeeded:false,delegationDepth:parent ? 1 : 0,cwd:'/tmp',...(parent ? {parentSession:parent,origin:'subagent'} : {})});
  await h.flush(); await h.close();
}
await ctx.fiber.dispose();
''',
      sessions,
      parent,
      child,
      other,
    ], workingDirectory: packageRoot);
    expect(seed.exitCode, 0, reason: seed.stderr.toString());
    final bindings = JsonFileProviderSessionStore(
      path.join(root.path, 'bindings'),
    );
    await bindings.write(
      ProviderSessionBinding(
        provider: 'deepseek',
        threadId: 'thread',
        key: 'key',
        sessionId: parent,
        storageRoot: root.path,
      ),
    );
    await NativeSessionCleanup(bindings, {
      'NODE_BIN': node,
      'DSH_HOME': path.join(root.path, '.agentos-harness-dsh'),
    }, deepseekPackageRoot: packageRoot).deleteThread('thread');
    final names = await Directory(
      sessions,
    ).list(recursive: true).map((entry) => path.basename(entry.path)).toList();
    expect(names, isNot(contains(parent)));
    expect(names, isNot(contains(child)));
    expect(names, contains(other));
    expect(await bindings.listForThread('thread'), isEmpty);
  }, skip: !File(node).existsSync() || !Directory(packageRoot).existsSync());
}
