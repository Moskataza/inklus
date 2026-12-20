// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:io';

import 'package:material_ui/material_ui.dart' hide Page;
import 'package:flutter_test/flutter_test.dart';
import 'package:inklus/logic/gemini_nlp.dart';
import 'package:inklus/models/note.dart';
import 'package:inklus/models/notebook.dart';
import 'package:inklus/models/page.dart';
import 'package:inklus/services/gemini_index_store.dart';
import 'package:inklus/services/search_service.dart';
import 'package:inklus/services/storage_service.dart';
import 'package:inklus/ui/theme/app_theme.dart';
import 'package:inklus/ui/widgets/gemini_index_panel.dart';

Future<void> _seedCorpus(
  StorageService storage,
  SearchService search,
  GeminiIndexStore store,
) async {
  final now = DateTime.now();

  final n1 = Note(
    id: 'n-raft',
    title: 'Raft 协议选举与日志复制',
    createdAt: now.subtract(const Duration(hours: 3)),
    updatedAt: now.subtract(const Duration(minutes: 10)),
    pages: [Page.blank(id: 'p-raft-1')],
    tags: ['topic:毕业设计'],
  );
  final n2 = Note(
    id: 'n-paxos',
    title: 'Paxos 与 Raft 分布式共识对比',
    createdAt: now.subtract(const Duration(hours: 2)),
    updatedAt: now.subtract(const Duration(hours: 1)),
    pages: [Page.blank(id: 'p-paxos-1')],
    tags: [],
  );
  final n3 = Note(
    id: 'n-lsm',
    title: 'LSM-Tree 写放大与 Compaction',
    createdAt: now.subtract(const Duration(days: 1)),
    updatedAt: now.subtract(const Duration(hours: 4)),
    pages: [Page.blank(id: 'p-lsm-1')],
    tags: ['topic:系统复习'],
  );

  final nb1 = Notebook(
    id: 'nb-arch',
    title: '系统架构笔记',
    colorValue: 0xFF3B6FF6,
    notes: [n1, n2, n3],
  );

  await storage.saveNotebook(nb1);

  await search.indexNote(nb1.id, n1);
  await search.setHandwriting(
    n1.id,
    'p-raft-1',
    'Raft Leader 选举超时与心跳机制，防止脑裂与日志不一致。',
  );

  await search.indexNote(nb1.id, n2);
  await search.setHandwriting(
    n2.id,
    'p-paxos-1',
    'Raft 与 Paxos 在分布式共识中的提交延迟与成员变更流程。',
  );

  await search.indexNote(nb1.id, n3);
  await search.setHandwriting(
    n3.id,
    'p-lsm-1',
    'MemTable 落盘与 SSTable 分层合并，Leveled Compaction 权衡。',
  );

  await store.savePageMeta(
    const GeminiPageMeta(
      noteId: 'n-raft',
      pageId: 'p-raft-1',
      headings: ['Raft 选举机制'],
      highlightedLines: ['Leader 心跳防止脑裂'],
      hasDiagram: true,
    ),
  );
}

Widget _wrapPanel({
  Key? key,
  required ThemeData theme,
  required StorageService storage,
  required SearchService search,
  required GeminiIndexStore store,
  GeminiIndexTab initialTab = GeminiIndexTab.byNotebook,
  Future<void> Function()? onRebuildMirror,
  VoidCallback? onClose,
  bool isSyncSignedIn = true,
  GeminiPanelSnapshot? initialSnapshot,
}) {
  return MaterialApp(
    theme: theme,
    home: Scaffold(
      body: SizedBox(
        width: 430,
        height: 800,
        child: GeminiIndexPanel(
          key: key,
          storage: storage,
          search: search,
          store: store,
          initialTab: initialTab,
          onRebuildMirror: onRebuildMirror,
          onClose: onClose,
          isSyncSignedIn: isSyncSignedIn,
          initialSnapshot: initialSnapshot,
        ),
      ),
    ),
  );
}

Future<GeminiHierarchyConfig> _readPersistedConfig(
  WidgetTester tester,
  Directory dir, {
  bool Function(GeminiHierarchyConfig)? until,
}) async {
  final reader = GeminiIndexStore(overrideDir: dir);
  var config = const GeminiHierarchyConfig();
  for (var i = 0; i < 80; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump();
    config = (await tester.runAsync(reader.loadHierarchyConfig))!;
    if (until == null || until(config)) return config;
  }
  return config;
}

Future<void> _mountAndWait(
  WidgetTester tester, {
  Key? key,
  required ThemeData theme,
  required StorageService storage,
  required SearchService search,
  required GeminiIndexStore store,
  GeminiIndexTab initialTab = GeminiIndexTab.byNotebook,
}) async {
  final snapshot = await tester.runAsync(
    () => GeminiIndexPanel.loadSnapshot(
      storage: storage,
      search: search,
      store: store,
    ),
  );
  await tester.pumpWidget(
    _wrapPanel(
      key: key,
      theme: theme,
      storage: storage,
      search: search,
      store: store,
      initialTab: initialTab,
      initialSnapshot: snapshot,
    ),
  );
  await tester.pump();
  expect(
    find.byType(CircularProgressIndicator),
    findsNothing,
    reason: 'GeminiIndexPanel stayed in loading state',
  );
}

void main() {
  late Directory tempDir;
  late StorageService storage;
  late SearchService search;
  late GeminiIndexStore store;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('inklus_gemini_panel_test_');
    storage = StorageService(baseDir: tempDir);
    search = SearchService(storage: storage);
    store = GeminiIndexStore(overrideDir: tempDir);
    await _seedCorpus(storage, search, store);
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  testWidgets('renders 按笔记本 and 按专题 in Light and Dark themes without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(430, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final theme in [AppTheme.light(), AppTheme.dark()]) {
      await _mountAndWait(
        tester,
        key: ValueKey('panel_${theme.brightness.name}'),
        theme: theme,
        storage: storage,
        search: search,
        store: store,
      );

      expect(tester.takeException(), isNull);
      expect(find.text('Gemini 索引'), findsOneWidget);
      expect(find.text('系统架构笔记'), findsOneWidget);
      expect(find.text('Raft 协议选举与日志复制'), findsOneWidget);
      expect(find.text('topic:毕业设计'), findsWidgets);
      expect(find.text('NLP:Raft'), findsWidgets);

      // Switch to 按专题 tab.
      await tester.tap(find.text('按专题'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('拖到此处升为一级专题'), findsOneWidget);
      expect(find.byKey(const Key('topic_card_manual:毕业设计')), findsOneWidget);
      expect(find.byKey(const Key('topic_card_nlp:Raft')), findsOneWidget);
    }
  });

  testWidgets(
      'drag-and-drop topic nesting and root promotion persist to GeminiIndexStore',
      (tester) async {
    tester.view.physicalSize = const Size(430, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _mountAndWait(
      tester,
      theme: AppTheme.light(),
      storage: storage,
      search: search,
      store: store,
      initialTab: GeminiIndexTab.byTopic,
    );

    final draggedFinder = find.byKey(const Key('drag_topic_nlp:Raft'));
    final parentFinder = find.byKey(const Key('topic_card_manual:毕业设计'));
    expect(draggedFinder, findsOneWidget);
    expect(parentFinder, findsOneWidget);

    // Drag NLP:Raft onto manual:毕业设计 to nest it.
    final start = tester.getCenter(draggedFinder);
    final end = tester.getCenter(parentFinder);
    final gesture = await tester.startGesture(start);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveTo(end);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.up();
    // Verify persisted in GeminiIndexStore.
    final nestedConfig = await _readPersistedConfig(
      tester,
      tempDir,
      until: (c) => c.parentByTopicId['nlp:Raft'] == 'manual:毕业设计',
    );
    expect(nestedConfig.parentByTopicId['nlp:Raft'], 'manual:毕业设计');
    expect(find.text('1 子专题'), findsOneWidget);

    // Unmount cleanly and re-mount from scratch with a fresh store instance
    // (simulating app restart) to prove persistence survives reload.
    await tester.pumpWidget(const SizedBox.shrink());
    final reloadedStore = GeminiIndexStore(overrideDir: tempDir);
    await _mountAndWait(
      tester,
      key: const ValueKey('reloaded_after_nest'),
      theme: AppTheme.dark(),
      storage: storage,
      search: search,
      store: reloadedStore,
      initialTab: GeminiIndexTab.byTopic,
    );
    expect(find.text('1 子专题'), findsOneWidget);

    // Now drag nested NLP:Raft onto root_drop_zone to promote back to root.
    final nestedDragged = find.byKey(const Key('drag_topic_nlp:Raft'));
    final rootZone = find.byKey(const Key('root_drop_zone'));
    final promoGesture = await tester.startGesture(
      tester.getCenter(nestedDragged),
    );
    await tester.pump(const Duration(milliseconds: 50));
    await promoGesture.moveTo(tester.getCenter(rootZone));
    await tester.pump(const Duration(milliseconds: 50));
    await promoGesture.up();
    final promotedConfig = await _readPersistedConfig(
      tester,
      tempDir,
      until: (c) => !c.parentByTopicId.containsKey('nlp:Raft'),
    );
    expect(promotedConfig.parentByTopicId.containsKey('nlp:Raft'), isFalse);
    expect(find.text('1 子专题'), findsNothing);
  });

  testWidgets('muting and restoring an NLP auto-topic persists to store',
      (tester) async {
    tester.view.physicalSize = const Size(430, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _mountAndWait(
      tester,
      theme: AppTheme.light(),
      storage: storage,
      search: search,
      store: store,
      initialTab: GeminiIndexTab.byTopic,
    );

    final muteBtn = find.byKey(const Key('mute_nlp:Raft'));
    expect(muteBtn, findsOneWidget);

    await tester.tap(muteBtn);
    final mutedConfig = await _readPersistedConfig(
      tester,
      tempDir,
      until: (c) => c.mutedTopicIds.contains('nlp:Raft'),
    );
    expect(mutedConfig.mutedTopicIds, contains('nlp:Raft'));
    expect(find.text('已屏蔽 (1)'), findsOneWidget);
    expect(find.byKey(const Key('topic_card_nlp:Raft')), findsNothing);

    // Restore muted topic.
    await tester.tap(find.byKey(const Key('btn_restore_muted')));

    final restoredConfig = await _readPersistedConfig(
      tester,
      tempDir,
      until: (c) => !c.mutedTopicIds.contains('nlp:Raft'),
    );
    expect(restoredConfig.mutedTopicIds, isNot(contains('nlp:Raft')));
    expect(find.byKey(const Key('topic_card_nlp:Raft')), findsOneWidget);
  });

  testWidgets('dragging a note onto a topic chip assigns manual topic',
      (tester) async {
    tester.view.physicalSize = const Size(430, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _mountAndWait(
      tester,
      theme: AppTheme.light(),
      storage: storage,
      search: search,
      store: store,
      initialTab: GeminiIndexTab.byNotebook,
    );

    final noteDrag = find.byKey(const Key('drag_note_n-paxos'));
    final topicChip = find.byKey(const Key('note_drop_topic_manual:毕业设计'));
    expect(noteDrag, findsOneWidget);
    expect(topicChip, findsOneWidget);

    final gesture = await tester.startGesture(tester.getCenter(noteDrag));
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveTo(tester.getCenter(topicChip));
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.up();
    final config = await _readPersistedConfig(
      tester,
      tempDir,
      until: (c) =>
          c.noteManualTopicOverrides['n-paxos']?.contains('毕业设计') ?? false,
    );
    expect(config.noteManualTopicOverrides['n-paxos'], contains('毕业设计'));
  });
}
