// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:inklus/logic/gemini_nlp.dart';
import 'package:inklus/models/note.dart';
import 'package:inklus/models/notebook.dart';
import 'package:inklus/models/page.dart';
import 'package:inklus/models/stroke.dart';
import 'package:inklus/models/text_item.dart';
import 'package:inklus/services/drive_sync_service.dart';
import 'package:inklus/services/gemini_index_store.dart';
import 'package:inklus/services/gemini_mirror_service.dart';
import 'package:inklus/services/notebooklm_mirror.dart';
import 'package:inklus/services/search_service.dart';
import 'package:inklus/services/storage_service.dart';

/// Minimal valid 1x1 opaque PNG for fast, deterministic PDF image embedding.
final Uint8List _valid1x1Png = Uint8List.fromList(
  base64.decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC',
  ),
);

Stroke _sampleStroke({String id = 's1', double x = 10, double y = 20}) => Stroke(
      id: id,
      points: [
        StrokePoint(x, y, 0.5),
        StrokePoint(x + 80, y + 40, 0.7),
      ],
      tool: ToolType.pen,
      colorValue: 0xFF111111,
      size: 4,
    );

Page _inkPage(String id, {String? strokeId, String? typedText}) {
  final p = Page.blank(id: id)..strokes.add(_sampleStroke(id: strokeId ?? 's_$id'));
  if (typedText != null) {
    p.textItems.add(
      TextItem(
        id: 't_$id',
        text: typedText,
        x: 10,
        y: 10,
        width: 240,
      ),
    );
  }
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;
  late StorageService storage;
  late SearchService search;
  late GeminiIndexStore store;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('inklus_gemini_mirror_');
    storage = StorageService(baseDir: tmpDir);
    search = SearchService(storage: storage);
    store = GeminiIndexStore(overrideDir: tmpDir);
  });

  tearDown(() {
    NotebookLmMirrorBuilder.markNoteEncrypted('note_secret', false);
    NotebookLmMirrorBuilder.markNoteEncrypted('note_only_secret', false);
    if (tmpDir.existsSync()) {
      tmpDir.deleteSync(recursive: true);
    }
  });

  group('GeminiMirrorService corpus & security', () {
    test(
      'auto-includes ALL non-encrypted notebooks even when isSyncEnabled == false',
      () async {
        final noteA = Note(
          id: 'note_a',
          title: 'Raft Consensus',
          createdAt: DateTime.utc(2026, 3, 1),
          updatedAt: DateTime.utc(2026, 3, 2),
          tags: ['topic:DistributedSystems'],
          pages: [_inkPage('p1', typedText: 'Raft leader election log replication')],
        );
        final noteB = Note(
          id: 'note_b',
          title: 'Paxos Notes',
          createdAt: DateTime.utc(2026, 3, 1),
          updatedAt: DateTime.utc(2026, 3, 3),
          tags: ['topic:DistributedSystems'],
          pages: [_inkPage('p2', typedText: 'Paxos quorum consensus protocol')],
        );

        final nbSynced = Notebook(id: 'nb_sync', title: 'Systems', notes: [noteA]);
        final nbUnsynced = Notebook(id: 'nb_unsync', title: 'Local Only', notes: [noteB]);

        await storage.saveNotebook(nbSynced);
        await storage.saveNotebook(nbUnsynced);
        await storage.setSyncEnabled(nbSynced.id, true);
        await storage.setSyncEnabled(nbUnsynced.id, false);

        final metas = await storage.loadIndex();
        expect(
          metas.firstWhere((m) => m.id == nbUnsynced.id).isSyncEnabled,
          isFalse,
        );

        final snapshot = await GeminiMirrorService.buildCorpusSnapshot(
          storage: storage,
          search: search,
          store: store,
        );

        expect(snapshot.notebooks.map((n) => n.id), containsAll(['nb_sync', 'nb_unsync']));
        expect(snapshot.notesById.keys, containsAll(['note_a', 'note_b']));

        final l0Html = GeminiMirrorService.buildL0IndexHtml(snapshot);
        expect(l0Html, contains('Systems'));
        expect(l0Html, contains('Local Only'));
      },
    );

    test(
      'strictly excludes encrypted notes from L0/L1 HTML and Aggregated PDFs',
      () async {
        final publicNote = Note(
          id: 'note_public',
          title: 'Public Algorithms',
          createdAt: DateTime.utc(2026, 3, 1),
          updatedAt: DateTime.utc(2026, 3, 2),
          tags: ['topic:Algorithms'],
          pages: [_inkPage('p_pub', typedText: 'Dijkstra shortest path graph')],
        );
        final secretNote = Note(
          id: 'note_secret',
          title: 'TOP_SECRET_SALARY',
          createdAt: DateTime.utc(2026, 3, 1),
          updatedAt: DateTime.utc(2026, 3, 3),
          tags: ['topic:Algorithms', 'topic:ConfidentialTopic'],
          pages: [_inkPage('p_sec', typedText: 'CONFIDENTIAL_TOKEN_9999')],
        );
        final allSecretNbNote = Note(
          id: 'note_only_secret',
          title: 'Private Diary',
          createdAt: DateTime.utc(2026, 3, 1),
          updatedAt: DateTime.utc(2026, 3, 4),
          pages: [_inkPage('p_priv', typedText: 'DO_NOT_LEAK_DIARY')],
        );

        NotebookLmMirrorBuilder.markNoteEncrypted('note_secret', true);
        NotebookLmMirrorBuilder.markNoteEncrypted('note_only_secret', true);

        final nbMixed = Notebook(
          id: 'nb_mixed',
          title: 'CS Notes',
          notes: [publicNote, secretNote],
        );
        final nbPrivate = Notebook(
          id: 'nb_private',
          title: 'VaultNotebook',
          notes: [allSecretNbNote],
        );

        await storage.saveNotebook(nbMixed);
        await storage.saveNotebook(nbPrivate);

        final renderedNoteIds = <String>[];
        final artifacts = await GeminiMirrorService.buildAllMirrorArtifacts(
          storage: storage,
          search: search,
          store: store,
          includePdfs: true,
          pageRenderer: (note, page) async {
            renderedNoteIds.add(note.id);
            return _valid1x1Png;
          },
        );

        expect(renderedNoteIds, isNot(contains('note_secret')));
        expect(renderedNoteIds, isNot(contains('note_only_secret')));
        expect(renderedNoteIds, contains('note_public'));

        for (final art in artifacts) {
          if (art.file.uploadMimeType == NotebookLmMirrorBuilder.htmlMimeType) {
            final html = utf8.decode(art.file.bytes);
            expect(html, isNot(contains('TOP_SECRET_SALARY')));
            expect(html, isNot(contains('CONFIDENTIAL_TOKEN_9999')));
            expect(html, isNot(contains('ConfidentialTopic')));
            expect(html, isNot(contains('VaultNotebook')));
            expect(html, isNot(contains('DO_NOT_LEAK_DIARY')));
          }
          expect(art.file.fileName, isNot(contains('VaultNotebook')));
        }
      },
    );
  });

  group('GeminiMirrorService HTML structure (L0 & L1)', () {
    test(
      'L0 00_INDEX contains Skill Routing Protocol, PDF ground-truth rule, '
      'hierarchical Parent -> Child topic nesting, and Notebook table; '
      'L1 includes emphasis metadata',
      () async {
        final n1 = Note(
          id: 'n1',
          title: 'FlashAttention 推导',
          createdAt: DateTime.utc(2026, 4, 1),
          updatedAt: DateTime.utc(2026, 4, 2),
          tags: ['topic:AI架构', 'topic:Transformer优化'],
          pages: [
            _inkPage('p1', typedText: 'FlashAttention SRAM tiling softmax'),
            _inkPage('p2', typedText: 'IO complexity analysis'),
          ],
        );
        final nb = Notebook(id: 'nb_ai', title: '深度学习笔记', notes: [n1]);
        await storage.saveNotebook(nb);
        await search.indexNote(nb.id, n1);
        await search.setHandwriting(n1.id, 'p1', 'FlashAttention 分块计算降低 HBM 访问');

        await store.savePageMeta(
          const GeminiPageMeta(
            noteId: 'n1',
            pageId: 'p1',
            headings: ['分块 Softmax 推导'],
            highlightedLines: ['核心结论：HBM 读写降为 O(N)'],
            hasDiagram: true,
            inkHash: 'abc',
          ),
        );

        // Nest child topic `manual:Transformer优化` under `manual:AI架构`.
        final hierarchy = const GeminiHierarchyConfig().nestTopic(
          'manual:Transformer优化',
          'manual:AI架构',
        );
        await store.saveHierarchyConfig(hierarchy);

        final snapshot = await GeminiMirrorService.buildCorpusSnapshot(
          storage: storage,
          search: search,
          store: store,
        );

        final l0Html = GeminiMirrorService.buildL0IndexHtml(
          snapshot,
          volumeCountsByKey: {'nb:nb_ai': 1, 'topic:manual:AI架构': 1},
        );

        // Skill Routing Protocol & Ground Truth PDF rule
        expect(l0Html, contains('Skill Routing Protocol'));
        expect(l0Html, contains('Ground Truth Rule'));
        expect(l0Html, contains('PDF'));
        expect(l0Html, contains('Gemini/Notebooks/'));
        expect(l0Html, contains('Gemini/Topics/'));

        // Notebooks table
        expect(l0Html, contains('<table>'));
        expect(l0Html, contains('深度学习笔记'));
        expect(l0Html, contains('深度学习笔记_INDEX'));

        // Hierarchical Parent -> Child topic nesting (child <ul> inside parent <li>)
        final parentIdx = l0Html.indexOf('<strong>AI架构</strong>');
        final childIdx = l0Html.indexOf('<strong>Transformer优化</strong>');
        expect(parentIdx, greaterThan(0));
        expect(childIdx, greaterThan(parentIdx));
        final between = l0Html.substring(parentIdx, childIdx);
        expect(between, contains('<ul>'));

        // L1 Notebook Index contains headings, highlights, diagram pages, keywords
        final l1Html = GeminiMirrorService.buildL1NotebookIndexHtml(
          snapshot.notebooks.first,
          snapshot,
          volumeCount: 1,
        );
        expect(l1Html, contains('【核心术语】'));
        expect(l1Html, contains('【页内标题】'));
        expect(l1Html, contains('分块 Softmax 推导'));
        expect(l1Html, contains('【重点标注】'));
        expect(l1Html, contains('核心结论：HBM 读写降为 O(N)'));
        expect(l1Html, contains('【含手绘图示页】'));
        expect(l1Html, contains('P1'));
      },
    );
  });

  group('GeminiMirrorService Aggregated PDF & PNG caching', () {
    test(
      'auto-splits into Part 1 and Part 2 when maxPagesPerVolume is exceeded, '
      'handles Chinese titles without PDF font errors, and reuses PNG cache',
      () async {
        final note1 = Note(
          id: 'cn_1',
          title: '量子力学第一章：波函数',
          createdAt: DateTime.utc(2026, 4, 1),
          updatedAt: DateTime.utc(2026, 4, 2),
          pages: [_inkPage('p1'), _inkPage('p2')],
        );
        final note2 = Note(
          id: 'cn_2',
          title: '量子力学第二章：薛定谔方程',
          createdAt: DateTime.utc(2026, 4, 1),
          updatedAt: DateTime.utc(2026, 4, 3),
          pages: [_inkPage('p3'), _inkPage('p4')],
        );

        var renderCalls = 0;
        Future<Uint8List> fakeRenderer(Note note, Page page) async {
          renderCalls++;
          return _valid1x1Png;
        }

        // First build: 4 total ink pages, maxPagesPerVolume = 3 -> 2 volumes.
        final volumes1 = await GeminiMirrorService.buildAggregatedPdfVolumes(
          title: '量子力学总集',
          notes: [note1, note2],
          store: store,
          maxPagesPerVolume: 3,
          pageRenderer: fakeRenderer,
        );

        expect(volumes1.length, 2);
        expect(renderCalls, 4);
        // Verify valid PDF headers (%PDF-)
        for (final pdf in volumes1) {
          expect(ascii.decode(pdf.sublist(0, 5)), '%PDF-');
        }

        // Second build with unchanged pages -> 100% cache hit, 0 renderer calls!
        renderCalls = 0;
        final volumes2 = await GeminiMirrorService.buildAggregatedPdfVolumes(
          title: '量子力学总集',
          notes: [note1, note2],
          store: store,
          maxPagesPerVolume: 3,
          pageRenderer: fakeRenderer,
        );

        expect(volumes2.length, 2);
        expect(renderCalls, 0);

        // Mutate 1 page -> only that 1 dirty page is re-rendered.
        note2.pages.first.strokes.add(_sampleStroke(id: 's_new', x: 150, y: 150));
        renderCalls = 0;
        final volumes3 = await GeminiMirrorService.buildAggregatedPdfVolumes(
          title: '量子力学总集',
          notes: [note1, note2],
          store: store,
          maxPagesPerVolume: 3,
          pageRenderer: fakeRenderer,
        );

        expect(volumes3.length, 2);
        expect(renderCalls, 1);
      },
    );
  });

  group('DriveSyncService.syncGeminiMirrorWithClient', () {
    test(
      'creates Gemini/, Notebooks/, Topics/ and upserts L0/L1 Docs + PDFs '
      'idempotently on second run with zero duplicates',
      () async {
        final note1 = Note(
          id: 'd1',
          title: '分布式系统概览',
          createdAt: DateTime.utc(2026, 4, 1),
          updatedAt: DateTime.utc(2026, 4, 2),
          tags: ['topic:系统架构'],
          pages: [_inkPage('dp1', typedText: 'Raft consensus replication')],
        );
        final nb = Notebook(id: 'nb_sys', title: '系统笔记', notes: [note1]);
        await storage.saveNotebook(nb);

        final artifacts = await GeminiMirrorService.buildAllMirrorArtifacts(
          storage: storage,
          search: search,
          store: store,
          includePdfs: true,
          pageRenderer: (_, _) async => _valid1x1Png,
        );

        // Expect: 00_INDEX + 1 nb_index + 1 nb_pdf + 1 topic_index + 1 topic_pdf = 5 artifacts.
        expect(artifacts.length, 5);

        final fakeDrive = _FakeDriveHttpClient();
        final driveSync = DriveSyncService.forTesting();

        // First sync: creates folders + 5 artifacts.
        final count1 = await driveSync.syncGeminiMirrorWithClient(
          fakeDrive,
          artifacts: artifacts,
        );
        expect(count1, 5);

        final folders = fakeDrive.filesByMime('application/vnd.google-apps.folder');
        expect(
          folders.map((f) => f.name),
          containsAll(['Gemini', 'Notebooks', 'Topics']),
        );

        final geminiFolder = folders.firstWhere((f) => f.name == 'Gemini');
        final notebooksFolder = folders.firstWhere((f) => f.name == 'Notebooks');
        final topicsFolder = folders.firstWhere((f) => f.name == 'Topics');

        expect(notebooksFolder.parents, contains(geminiFolder.id));
        expect(topicsFolder.parents, contains(geminiFolder.id));

        final l0Docs = fakeDrive.filesByName('00_INDEX');
        expect(l0Docs.length, 1);
        expect(l0Docs.first.parents, contains(geminiFolder.id));
        expect(l0Docs.first.mimeType, NotebookLmMirrorBuilder.googleDocMimeType);

        final nbIndexDocs = fakeDrive.filesByName('系统笔记_INDEX');
        expect(nbIndexDocs.length, 1);
        expect(nbIndexDocs.first.parents, contains(notebooksFolder.id));

        final nbPdfs = fakeDrive.filesByName('系统笔记.pdf');
        expect(nbPdfs.length, 1);
        expect(nbPdfs.first.parents, contains(notebooksFolder.id));
        expect(nbPdfs.first.mimeType, NotebookLmMirrorBuilder.pdfMimeType);

        final topicIndexDocs = fakeDrive.filesByName('系统架构_INDEX');
        expect(topicIndexDocs.length, 1);
        expect(topicIndexDocs.first.parents, contains(topicsFolder.id));

        final topicPdfs = fakeDrive.filesByName('系统架构.pdf');
        expect(topicPdfs.length, 1);
        expect(topicPdfs.first.parents, contains(topicsFolder.id));

        final totalFilesAfterFirst = fakeDrive.allFiles.length;
        final l0FileIdBefore = l0Docs.first.id;
        final nbPdfIdBefore = nbPdfs.first.id;

        // Second sync using a fresh DriveSyncService instance (no in-memory folder cache):
        // must reuse existing folders & files with zero duplicates.
        final driveSync2 = DriveSyncService.forTesting();
        final count2 = await driveSync2.syncGeminiMirrorWithClient(
          fakeDrive,
          artifacts: artifacts,
        );
        expect(count2, 5);
        expect(fakeDrive.allFiles.length, totalFilesAfterFirst);
        expect(fakeDrive.filesByName('00_INDEX').single.id, l0FileIdBefore);
        expect(fakeDrive.filesByName('系统笔记.pdf').single.id, nbPdfIdBefore);
        expect(
          fakeDrive.filesByName('00_INDEX').single.mimeType,
          NotebookLmMirrorBuilder.googleDocMimeType,
        );
      },
    );
  });
}

// ---------------------------------------------------------------------------
// Minimal Fake Google Drive v3 HTTP client for idempotent upsert verification
// ---------------------------------------------------------------------------

class _StoredDriveFile {
  _StoredDriveFile({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.parents,
    required this.appProperties,
    this.description,
    Uint8List? bytes,
    this.uploadContentType,
  }) : bytes = bytes ?? Uint8List(0);

  final String id;
  String name;
  String mimeType;
  List<String> parents;
  Map<String, String> appProperties;
  String? description;
  Uint8List bytes;
  String? uploadContentType;

  Map<String, dynamic> toApiJson() => {
        'id': id,
        'name': name,
        'mimeType': mimeType,
        'parents': parents,
        'appProperties': appProperties,
        if (description != null) 'description': description,
      };
}

class _FakeDriveHttpClient extends http.BaseClient {
  final Map<String, _StoredDriveFile> _files = {};
  int _nextId = 1;

  List<_StoredDriveFile> get allFiles => _files.values.toList();

  List<_StoredDriveFile> filesByMime(String mimeType) =>
      _files.values.where((f) => f.mimeType == mimeType).toList();

  List<_StoredDriveFile> filesByName(String name) =>
      _files.values.where((f) => f.name == name).toList();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bodyBytes = await request.finalize().toBytes();
    final path = request.url.path;

    if (request.method == 'GET' && path.endsWith('/drive/v3/files')) {
      final q = request.url.queryParameters['q'] ?? '';
      final matched = _files.values.where((f) => _matchesQuery(f, q)).toList();
      return _jsonResponse({'files': matched.map((f) => f.toApiJson()).toList()});
    }

    if (request.method == 'POST' && path.endsWith('/drive/v3/files')) {
      final parsed = _parseUpload(request.headers['content-type'] ?? '', bodyBytes);
      final meta = parsed.meta;
      final id = 'file_${_nextId++}';
      final created = _StoredDriveFile(
        id: id,
        name: meta['name'] as String? ?? '',
        mimeType: meta['mimeType'] as String? ?? 'application/octet-stream',
        parents: [
          for (final p in meta['parents'] as List? ?? const []) p.toString(),
        ],
        appProperties: {
          if (meta['appProperties'] is Map)
            for (final e in (meta['appProperties'] as Map).entries)
              e.key.toString(): e.value.toString(),
        },
        description: meta['description'] as String?,
        bytes: parsed.mediaBytes,
        uploadContentType: parsed.mediaContentType,
      );
      _files[id] = created;
      return _jsonResponse(created.toApiJson());
    }

    if (request.method == 'PATCH' && path.contains('/drive/v3/files/')) {
      final id = path.split('/').last;
      final existing = _files[id];
      if (existing == null) {
        return _bytesResponse(404, Uint8List(0), 'text/plain');
      }
      final parsed = _parseUpload(request.headers['content-type'] ?? '', bodyBytes);
      final meta = parsed.meta;
      if (meta['name'] is String) existing.name = meta['name'] as String;
      if (meta['mimeType'] is String) {
        existing.mimeType = meta['mimeType'] as String;
      }
      if (meta['description'] is String) {
        existing.description = meta['description'] as String;
      }
      if (meta['appProperties'] is Map) {
        existing.appProperties = {
          for (final e in (meta['appProperties'] as Map).entries)
            e.key.toString(): e.value.toString(),
        };
      }
      if (parsed.hasMedia) {
        existing.bytes = parsed.mediaBytes;
        existing.uploadContentType = parsed.mediaContentType;
      }
      return _jsonResponse(existing.toApiJson());
    }

    return _bytesResponse(400, Uint8List(0), 'text/plain');
  }

  ({
    Map<String, dynamic> meta,
    Uint8List mediaBytes,
    String? mediaContentType,
    bool hasMedia,
  }) _parseUpload(String contentType, Uint8List body) {
    if (contentType.contains('multipart/related')) {
      final match = RegExp(r'boundary=([^;\s]+)').firstMatch(contentType);
      final boundary = match!.group(1)!.replaceAll('"', '');
      final raw = latin1.decode(body);
      final parts = raw.split('--$boundary');
      Map<String, dynamic> meta = {};
      Uint8List mediaBytes = Uint8List(0);
      String? mediaType;
      var partIdx = 0;
      for (final part in parts) {
        if (part.isEmpty || part == '--' || part == '--\r\n') continue;
        final sep = part.indexOf('\r\n\r\n');
        if (sep < 0) continue;
        final headers = part.substring(0, sep);
        var content = part.substring(sep + 4);
        if (content.endsWith('\r\n')) {
          content = content.substring(0, content.length - 2);
        }
        if (partIdx == 0) {
          meta = jsonDecode(utf8.decode(latin1.encode(content)))
              as Map<String, dynamic>;
        } else if (partIdx == 1) {
          final ctMatch =
              RegExp(r'content-type:\s*([^\r\n]+)', caseSensitive: false)
                  .firstMatch(headers);
          mediaType = ctMatch?.group(1)?.trim();
          final isBase64 = RegExp(
            r'content-transfer-encoding:\s*base64',
            caseSensitive: false,
          ).hasMatch(headers);
          if (isBase64) {
            mediaBytes = Uint8List.fromList(
              base64.decode(content.replaceAll(RegExp(r'\s+'), '')),
            );
          } else {
            mediaBytes = Uint8List.fromList(latin1.encode(content));
          }
        }
        partIdx++;
      }
      return (
        meta: meta,
        mediaBytes: mediaBytes,
        mediaContentType: mediaType,
        hasMedia: partIdx > 1,
      );
    }
    final meta = body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    return (
      meta: meta,
      mediaBytes: Uint8List(0),
      mediaContentType: null,
      hasMedia: false,
    );
  }

  bool _matchesQuery(_StoredDriveFile file, String q) {
    final parentMatches = RegExp(r"'([^']+)' in parents").allMatches(q);
    for (final m in parentMatches) {
      if (!file.parents.contains(m.group(1))) return false;
    }
    final nameMatch = RegExp(r"name = '([^']*)'").firstMatch(q);
    if (nameMatch != null && file.name != nameMatch.group(1)) return false;

    final mimeMatch = RegExp(r"mimeType = '([^']*)'").firstMatch(q);
    if (mimeMatch != null && file.mimeType != mimeMatch.group(1)) return false;

    final propMatches = RegExp(
      r"appProperties has \{\s*key='([^']+)' and value='([^']*)'\s*\}",
    ).allMatches(q);
    for (final m in propMatches) {
      if (file.appProperties[m.group(1)] != m.group(2)) return false;
    }
    return true;
  }

  http.StreamedResponse _jsonResponse(Map<String, dynamic> data) {
    final bytes = utf8.encode(jsonEncode(data));
    return http.StreamedResponse(
      Stream<List<int>>.value(bytes),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  http.StreamedResponse _bytesResponse(
    int statusCode,
    Uint8List bytes,
    String contentType,
  ) =>
      http.StreamedResponse(
        Stream<List<int>>.value(bytes),
        statusCode,
        headers: {'content-type': contentType},
      );
}
