import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

const _query = 'list files and read files in workspace filesystem';

void main() {
  ToolDefinition tool(
    String id,
    String name,
    String description, {
    ToolOperationKind? kind,
    bool available = true,
  }) => ToolDefinition(
    toolId: id,
    functionName: name,
    description: description,
    operationKind: kind,
    available: available,
  );
  final reader = tool('editor', 'TextFileEdit_read', 'Read a UTF-8 file.');
  final write = tool(
    'editor',
    'TextFileEdit_write',
    'Before replacing files in the workspace read files and check the filesystem.',
  );
  final edit = tool(
    'editor',
    'TextFileEdit_edit',
    'Read first and replace text in the filesystem.',
  );
  final terminal = tool(
    'shell',
    'Terminal_read',
    'Read session output.',
    kind: ToolOperationKind.terminalRead,
  );
  final mixed = [
    write,
    edit,
    tool(
      'shell',
      'Terminal_spawn',
      'Launch and read output in a workspace.',
      kind: ToolOperationKind.terminalSpawn,
    ),
    tool(
      'shell',
      'Terminal_spawnAndAttach',
      'Run in terminal and collect output.',
      kind: ToolOperationKind.terminalSpawnAndAttach,
    ),
    tool('sheets', 'Sheets_create', 'Create files in the workspace.'),
    tool('sheets', 'Sheets_read', 'Read and format a range in a workbook.'),
    reader,
    terminal,
  ];
  List<ToolDefinition> search(
    String query,
    List<ToolDefinition> tools, {
    ToolPolicy? policy,
    int limit = 8,
  }) => ToolDiscovery.search(
    catalog: ToolCatalogSnapshot(tools: tools, createdAt: DateTime.utc(2026)),
    query: query,
    policy: policy ?? ToolPolicy(),
    maxResults: limit,
  ).matches;

  for (final query in [
    _query,
    '列出工作区文件并读取文件内容',
    'read workspace file',
    'TextFileEdit_read',
  ]) {
    test('file read stays first regardless of catalog order for $query', () {
      final ranked = search(query, mixed);
      expect(ranked.first, same(reader));
      expect(search(query, mixed.reversed.toList()), orderedEquals(ranked));
      expect(search(query, mixed, limit: 1), [reader]);
    });
  }

  test(
    'duplicate plurals and filler cannot vote for unrelated descriptions',
    () {
      expect(
        search(_query, mixed),
        orderedEquals(search('read file list workspace', mixed)),
      );
      expect(search('and in the', mixed), isEmpty);
      expect(search('TextFileEdit_edit', mixed).first, same(edit));
      expect(
        search('use textfileedit_read before writing', mixed).first,
        same(reader),
      );
      expect(search('读文件', mixed).first, same(reader));
      expect(search('write files', mixed).first, same(write));
      expect(search('read terminal output', mixed).first, same(terminal));
      expect(search('读取终端输出', mixed).first, same(terminal));
    },
  );

  test(
    'list and read target the right operations, and prose remains searchable',
    () {
      final list = tool('dir', 'Workspace_ls', 'Directory entries and files');
      final items = [...mixed, list];
      for (final query in ['list directory', 'list files', '列出目录', '列出文件夹']) {
        expect(search(query, items).first, same(list), reason: query);
      }
      expect(search('workbook range', items).first.functionName, 'Sheets_read');
      expect(search('fetch entries', items).first, same(list));
      expect(search(_query, items).take(4), containsAll([reader, list]));
    },
  );

  test('a supported operation works even with opaque names and denied exact hits stay hidden', () {
    final known = tool(
      'safe',
      'opaque',
      'No lexical hint',
      kind: ToolOperationKind.textFileRead,
    );
    final off = tool('offline', 'file_read', 'Read files', available: false);
    final items = [off, ...mixed, known];
    expect(search('read files', items).first, same(known));
    expect(
      search(
        'TextFileEdit_read',
        items,
        policy: ToolPolicy(deniedToolIds: {'editor'}),
      ),
      isNot(contains(reader)),
    );
    expect(search('file_read', items), isNot(contains(off)));
  });

  test('selector and search agree when only one schema fits', () async {
    for (final selector in [
      const BudgetedToolSelector(),
      const IndexedToolSelector(),
    ]) {
      final selection = await selector.select(
        ToolSelectionRequest(
          goal: _query,
          catalog: ToolCatalogSnapshot(
            tools: mixed,
            createdAt: DateTime.utc(2026),
          ),
          policy: ToolPolicy(),
          limits: RunLimits(maxExposedTools: 1),
        ),
      );
      expect(selection.tools, [reader]);
    }
  });
}
