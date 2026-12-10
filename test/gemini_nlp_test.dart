// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inklus/logic/gemini_nlp.dart';
import 'package:inklus/services/gemini_index_store.dart';

void main() {
  group('GeminiNlpEngine.cleanOcrText', () {
    test('removes gibberish lines and preserves clean Chinese + English text', () {
      const raw = '''
~~~@@@###%%%***
|a
...---===___
   Raft   共识算法与 Leader 选举   
^^^///!!!1
FlashAttention 通过 tiling 减少 HBM 读写
  KV_Cache   量化压缩 (INT8)  
???   ...
''';

      final cleaned = GeminiNlpEngine.cleanOcrText(raw);
      final lines = cleaned.split('\n');

      expect(lines, hasLength(3));
      expect(lines[0], 'Raft 共识算法与 Leader 选举');
      expect(lines[1], 'FlashAttention 通过 tiling 减少 HBM 读写');
      expect(lines[2], 'KV_Cache 量化压缩 (INT8)');
    });

    test('returns empty string for pure noise or whitespace', () {
      expect(GeminiNlpEngine.cleanOcrText('   \n@@@###\n!?\n'), isEmpty);
    });
  });

  group('GeminiNlpEngine.tokenize', () {
    test('preserves technical English terms and filters stopwords', () {
      final tokens = GeminiNlpEngine.tokenize(
        'Using Raft and KV_Cache with FlashAttention for GPT-4 inference',
      );
      expect(tokens, containsAll(['Raft', 'KV_Cache', 'FlashAttention', 'GPT-4', 'inference']));
      expect(tokens.map((t) => t.toLowerCase()), isNot(contains('using')));
      expect(tokens.map((t) => t.toLowerCase()), isNot(contains('and')));
      expect(tokens.map((t) => t.toLowerCase()), isNot(contains('with')));
      expect(tokens.map((t) => t.toLowerCase()), isNot(contains('for')));
    });

    test('extracts clean Chinese phrases and filters glue/stopwords', () {
      final tokens = GeminiNlpEngine.tokenize('这是关于分布式共识和内存管理的笔记');
      expect(tokens, contains('分布式共识'));
      expect(tokens, contains('内存管理'));
      expect(tokens, isNot(contains('关于')));
      expect(tokens, isNot(contains('笔记')));
    });
  });

  group('GeminiNlpEngine.analyzeCorpus', () {
    final now = DateTime(2026, 4, 1);

    test('weighted TF-IDF ranks title and highlighted terms above noisy body text', () {
      final note = NoteTextSignal(
        noteId: 'n1',
        noteTitle: 'FlashAttention 原理',
        notebookId: 'nb1',
        notebookTitle: 'LLM',
        updatedAt: now,
        headings: const ['SRAM 分块计算'],
        highlightedLines: const ['KV_Cache 显存瓶颈'],
        ocrText: '''
@@@###~~~
random noise filler filler filler filler filler
random noise filler filler filler filler filler
normal body mention of matrix
''',
      );

      final result = GeminiNlpEngine.analyzeCorpus([note]);
      final insights = result.insightsByNoteId['n1']!;

      expect(insights.keywords, isNotEmpty);
      expect(insights.keywords.take(3), contains('FlashAttention'));
      expect(insights.keywords, contains('KV_Cache'));
      expect(insights.keywords.first, isNot('filler'));
      expect(insights.summary.length, lessThanOrEqualTo(140));
      expect(insights.summary, contains('SRAM 分块计算'));
      expect(insights.summary, contains('KV_Cache 显存瓶颈'));
    });

    test('auto-clustering creates nlp topics only when >= 2 notes share a clean term', () {
      final notes = [
        NoteTextSignal(
          noteId: 'n1',
          noteTitle: '分布式共识入门',
          notebookId: 'nb1',
          notebookTitle: 'Sys',
          updatedAt: now,
          headings: const ['分布式共识与状态机复制'],
          typedText: '分布式共识保证副本一致性，本文介绍 Paxos 变体。',
          diagramPages: const [1, 3],
        ),
        NoteTextSignal(
          noteId: 'n2',
          noteTitle: '分布式共识实验',
          notebookId: 'nb1',
          notebookTitle: 'Sys',
          updatedAt: now,
          headings: const ['分布式共识日志复制'],
          typedText: '通过心跳机制验证分布式共识的容错能力。',
        ),
        NoteTextSignal(
          noteId: 'n3',
          noteTitle: '量子计算笔记',
          notebookId: 'nb2',
          notebookTitle: 'Physics',
          updatedAt: now,
          typedText: '量子纠缠与量子门电路基础。',
        ),
      ];

      final result = GeminiNlpEngine.analyzeCorpus(notes);

      // Shared term across n1 & n2 forms an nlp: cluster.
      final consensusTopics = result.topics
          .where((t) => !t.isManual && t.name == '分布式共识')
          .toList();
      expect(consensusTopics, hasLength(1));
      expect(consensusTopics.first.id, 'nlp:分布式共识');
      expect(consensusTopics.first.noteIds, unorderedEquals(['n1', 'n2']));

      // Substring deduplication: n1 keywords should not redundantly emit 分布式
      // alongside 分布式共识.
      final n1Keywords = result.insightsByNoteId['n1']!.keywords;
      expect(n1Keywords, contains('分布式共识'));
      expect(n1Keywords, isNot(contains('分布式')));
      expect(result.insightsByNoteId['n1']!.diagramPages, [1, 3]);

      // Single-occurrence note n3 terms remain keywords only, no nlp: cluster.
      expect(result.insightsByNoteId['n3']!.keywords, isNotEmpty);
      expect(result.insightsByNoteId['n3']!.autoTopics, isEmpty);
      expect(
        result.topics.any((t) => t.noteIds.contains('n3')),
        isFalse,
      );
    });

    test('plain user tags without topic:/nlm: prefix are also treated as manual topics', () {
      final note = NoteTextSignal(
        noteId: 'n_plain',
        noteTitle: '动态规划',
        notebookId: 'nb1',
        notebookTitle: '算法笔记',
        updatedAt: now,
        manualTags: const ['算法', '面试复习'],
      );
      final result = GeminiNlpEngine.analyzeCorpus([note]);
      expect(
        result.insightsByNoteId['n_plain']!.manualTopics,
        unorderedEquals(['算法', '面试复习']),
      );
      expect(
        result.topics.map((t) => t.id),
        containsAll(['manual:算法', 'manual:面试复习']),
      );
    });

    test('manual topic:/nlm: tags take priority and muting hides auto-topics while keeping them restorable', () {
      final notes = [
        NoteTextSignal(
          noteId: 'n1',
          noteTitle: 'Raft 论文精读',
          notebookId: 'nb1',
          notebookTitle: 'Distributed',
          updatedAt: now,
          manualTags: const ['topic:毕业设计', 'nlm:Raft'],
          highlightedLines: const ['KV_Cache 推理加速'],
          typedText: 'Raft 领导选举与 KV_Cache 调度',
        ),
        NoteTextSignal(
          noteId: 'n2',
          noteTitle: 'Raft 工程实现',
          notebookId: 'nb1',
          notebookTitle: 'Distributed',
          updatedAt: now,
          manualTags: const ['topic:毕业设计'],
          highlightedLines: const ['KV_Cache 内存复用'],
          typedText: 'Raft 快照压缩与 KV_Cache 管理',
        ),
      ];

      // Without muting: manual topics exist, Raft is not duplicated as nlp:Raft,
      // while KV_Cache forms nlp:KV_Cache.
      final unmuted = GeminiNlpEngine.analyzeCorpus(notes);
      expect(
        unmuted.topics.where((t) => t.id == 'manual:毕业设计'),
        hasLength(1),
      );
      expect(
        unmuted.topics.where((t) => t.id == 'manual:Raft'),
        hasLength(1),
      );
      expect(
        unmuted.topics.where((t) => t.id == 'nlp:Raft'),
        isEmpty,
      );
      expect(
        unmuted.topics.where((t) => t.id == 'nlp:KV_Cache'),
        hasLength(1),
      );
      expect(unmuted.insightsByNoteId['n1']!.autoTopics, contains('KV_Cache'));
      // Manual topics come before auto topics by default.
      final firstAutoIdx = unmuted.topics.indexWhere((t) => !t.isManual);
      final lastManualIdx = unmuted.topics.lastIndexWhere((t) => t.isManual);
      expect(lastManualIdx, lessThan(firstAutoIdx));

      // Mute nlp:KV_Cache: hidden from active note autoTopics, still present in
      // topics list with isMuted == true so it can be restored.
      final mutedConfig =
          const GeminiHierarchyConfig().setMuted('nlp:KV_Cache', true);
      final muted = GeminiNlpEngine.analyzeCorpus(notes, config: mutedConfig);
      expect(muted.insightsByNoteId['n1']!.autoTopics, isNot(contains('KV_Cache')));
      expect(muted.insightsByNoteId['n2']!.autoTopics, isNot(contains('KV_Cache')));
      final kvNode = muted.topics.firstWhere((t) => t.id == 'nlp:KV_Cache');
      expect(kvNode.isMuted, isTrue);

      // Restoring unmutes it again.
      final restored = GeminiNlpEngine.analyzeCorpus(
        notes,
        config: mutedConfig.setMuted('nlp:KV_Cache', false),
      );
      expect(restored.insightsByNoteId['n1']!.autoTopics, contains('KV_Cache'));
      expect(
        restored.topics.firstWhere((t) => t.id == 'nlp:KV_Cache').isMuted,
        isFalse,
      );
    });
  });

  group('GeminiHierarchyConfig', () {
    test('prevents self-nesting and cycles, supports promote/reorder/assign and JSON round-trip', () {
      var cfg = const GeminiHierarchyConfig();

      // Self-nesting rejected.
      cfg = cfg.nestTopic('manual:A', 'manual:A');
      expect(cfg.parentByTopicId, isEmpty);

      // Valid chain: C -> B -> A.
      cfg = cfg.nestTopic('manual:B', 'manual:A');
      cfg = cfg.nestTopic('manual:C', 'manual:B');
      expect(cfg.parentByTopicId['manual:B'], 'manual:A');
      expect(cfg.parentByTopicId['manual:C'], 'manual:B');

      // Direct cycle A -> B rejected.
      final afterDirectCycle = cfg.nestTopic('manual:A', 'manual:B');
      expect(afterDirectCycle.parentByTopicId.containsKey('manual:A'), isFalse);

      // Transitive cycle A -> C (A -> C -> B -> A) rejected.
      final afterTransitiveCycle = cfg.nestTopic('manual:A', 'manual:C');
      expect(afterTransitiveCycle.parentByTopicId.containsKey('manual:A'), isFalse);

      // Promote to root.
      cfg = cfg.promoteToRoot('manual:C');
      expect(cfg.parentByTopicId.containsKey('manual:C'), isFalse);

      // Reorder, mute, and note manual topic override.
      cfg = cfg
          .reorderTopics(['manual:C', 'manual:A', 'manual:C'])
          .setMuted('nlp:Noise', true)
          .assignNoteToTopic('n1', '毕业设计')
          .assignNoteToTopic('n1', '毕业设计');

      expect(cfg.topicOrder, ['manual:C', 'manual:A']);
      expect(cfg.mutedTopicIds, {'nlp:Noise'});
      expect(cfg.noteManualTopicOverrides['n1'], ['毕业设计']);

      // JSON round-trip.
      final decoded = GeminiHierarchyConfig.fromJson(cfg.toJson());
      expect(decoded.parentByTopicId, cfg.parentByTopicId);
      expect(decoded.topicOrder, cfg.topicOrder);
      expect(decoded.mutedTopicIds, cfg.mutedTopicIds);
      expect(decoded.noteManualTopicOverrides, cfg.noteManualTopicOverrides);
    });
  });

  group('GeminiIndexStore', () {
    late Directory tempDir;
    late GeminiIndexStore store;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('inklus_gemini_store_');
      store = GeminiIndexStore(overrideDir: tempDir);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('persists hierarchy config and page metadata round-trip', () async {
      // Empty initial state.
      final emptyCfg = await store.loadHierarchyConfig();
      expect(emptyCfg.parentByTopicId, isEmpty);
      expect(await store.loadAllPageMeta(), isEmpty);

      final cfg = const GeminiHierarchyConfig()
          .nestTopic('nlp:Raft', 'manual:毕业设计')
          .reorderTopics(['manual:毕业设计', 'nlp:Raft'])
          .setMuted('nlp:Temp', true)
          .assignNoteToTopic('note-1', '毕业设计');

      await store.saveHierarchyConfig(cfg);
      final loadedCfg = await store.loadHierarchyConfig();
      expect(loadedCfg.parentByTopicId, {'nlp:Raft': 'manual:毕业设计'});
      expect(loadedCfg.topicOrder, ['manual:毕业设计', 'nlp:Raft']);
      expect(loadedCfg.mutedTopicIds, {'nlp:Temp'});
      expect(loadedCfg.noteManualTopicOverrides, {'note-1': ['毕业设计']});

      const meta1 = GeminiPageMeta(
        noteId: 'note-1',
        pageId: 'page-1',
        headings: ['分布式共识'],
        highlightedLines: ['Leader 选举超时'],
        hasDiagram: true,
        inkHash: 'abc123',
      );
      const meta2 = GeminiPageMeta(
        noteId: 'note-1',
        pageId: 'page-2',
        headings: ['日志复制'],
        hasDiagram: false,
        inkHash: 'def456',
      );

      await store.savePageMeta(meta1);
      await store.savePageMeta(meta2);

      final loaded1 = await store.loadPageMeta('note-1', 'page-1');
      expect(loaded1, isNotNull);
      expect(loaded1!.headings, ['分布式共识']);
      expect(loaded1.highlightedLines, ['Leader 选举超时']);
      expect(loaded1.hasDiagram, isTrue);
      expect(loaded1.inkHash, 'abc123');

      final noteMetas = await store.loadNotePageMeta('note-1');
      expect(noteMetas, hasLength(2));

      await store.deleteNotePageMeta('note-1');
      expect(await store.loadNotePageMeta('note-1'), isEmpty);
    });

    test('caches page PNGs by inkHash and cleans up stale hashes', () async {
      final bytesV1 = Uint8List.fromList([137, 80, 78, 71, 1, 2, 3]);
      final bytesV2 = Uint8List.fromList([137, 80, 78, 71, 9, 8, 7]);

      // Cache miss initially.
      expect(await store.readCachedPagePng('note1', 'p1', 'hashV1'), isNull);

      // Write v1 -> cache hit.
      final fileV1 = await store.writeCachedPagePng('note1', 'p1', 'hashV1', bytesV1);
      expect(await fileV1.exists(), isTrue);
      expect(await store.readCachedPagePng('note1', 'p1', 'hashV1'), bytesV1);

      // Write v2 for same (note1, p1) -> v1 file deleted, v2 hits, v1 misses.
      final fileV2 = await store.writeCachedPagePng('note1', 'p1', 'hashV2', bytesV2);
      expect(await fileV2.exists(), isTrue);
      expect(await fileV1.exists(), isFalse);
      expect(await store.readCachedPagePng('note1', 'p1', 'hashV1'), isNull);
      expect(await store.readCachedPagePng('note1', 'p1', 'hashV2'), bytesV2);

      // Other page on same note is unaffected by p1 invalidation.
      await store.writeCachedPagePng('note1', 'p2', 'hashP2', bytesV1);
      expect(await store.readCachedPagePng('note1', 'p2', 'hashP2'), bytesV1);

      // Clearing note cache removes both pages.
      await store.clearNotePageCache('note1');
      expect(await store.readCachedPagePng('note1', 'p1', 'hashV2'), isNull);
      expect(await store.readCachedPagePng('note1', 'p2', 'hashP2'), isNull);
    });
  });
}
