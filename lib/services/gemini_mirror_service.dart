// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../logic/gemini_nlp.dart';
import '../models/note.dart';
import '../models/notebook.dart';
import '../models/page.dart';
import '../ui/canvas/world_painter.dart' show contentBounds;
import 'drive_sync_service.dart';
import 'export_service.dart';
import 'gemini_index_store.dart';
import 'notebooklm_mirror.dart';
import 'search_service.dart';
import 'storage_service.dart';

/// Target Drive subfolder under `<Root>/Gemini/`.
enum GeminiDriveFolder {
  /// `<Root>/Gemini/`
  root,

  /// `<Root>/Gemini/Notebooks/`
  notebooks,

  /// `<Root>/Gemini/Topics/`
  topics,
}

/// A single mirror file ready for idempotent Drive upload inside `Gemini/`.
class GeminiMirrorArtifact {
  const GeminiMirrorArtifact({
    required this.folder,
    required this.file,
    required this.mirrorKind,
    required this.geminiKey,
  });

  final GeminiDriveFolder folder;
  final ReadableMirrorFile file;
  final String mirrorKind;
  final String geminiKey;
}

/// Analyzed snapshot of all non-encrypted notebooks and notes in the corpus.
class GeminiCorpusSnapshot {
  const GeminiCorpusSnapshot({
    required this.notebooks,
    required this.classification,
    required this.signalsByNoteId,
    required this.config,
  });

  final List<Notebook> notebooks;
  final CorpusClassification classification;
  final Map<String, NoteTextSignal> signalsByNoteId;
  final GeminiHierarchyConfig config;

  Map<String, Note> get notesById => {
        for (final nb in notebooks)
          for (final note in nb.notes) note.id: note,
      };
}

/// 3-layer Skill progressive-disclosure mirror builder for Gemini / NotebookLM:
/// - **L0**: `Gemini/00_INDEX` (Google Doc) — routing protocol, notebooks table,
///   and hierarchical topics tree.
/// - **L1**: `Gemini/Notebooks/<NB>_INDEX` + split `<NB>.pdf` and
///   `Gemini/Topics/<Topic>_INDEX` + split `<Topic>.pdf`.
/// - **L2**: Single-note PDFs in `<Root>/<Notebook>/<Note>.pdf`.
abstract final class GeminiMirrorService {
  static const int defaultMaxPagesPerVolume = 60;
  static const int defaultMaxBytesPerVolume = 15 * 1024 * 1024;

  static const String kindL0Index = 'gemini_l0_index';
  static const String kindL1NotebookIndex = 'gemini_l1_nb_index';
  static const String kindL1TopicIndex = 'gemini_l1_topic_index';
  static const String kindL1NotebookPdf = 'gemini_l1_nb_pdf';
  static const String kindL1TopicPdf = 'gemini_l1_topic_pdf';

  /// Loads ALL non-encrypted notebooks (regardless of `isSyncEnabled`),
  /// gathers cached OCR text and visual-emphasis metadata, and runs offline
  /// NLP classification.
  static Future<GeminiCorpusSnapshot> buildCorpusSnapshot({
    required StorageService storage,
    required SearchService search,
    required GeminiIndexStore store,
    Set<String> excludeNoteIds = const {},
  }) async {
    final config = await store.loadHierarchyConfig();
    final allPageMeta = await store.loadAllPageMeta();
    final pageMetaByNoteAndPage = <String, Map<String, GeminiPageMeta>>{};
    for (final meta in allPageMeta.values) {
      pageMetaByNoteAndPage
          .putIfAbsent(meta.noteId, () => <String, GeminiPageMeta>{})[
        meta.pageId
      ] = meta;
    }

    final metas = await storage.loadIndex();
    final notebooks = <Notebook>[];
    final signals = <NoteTextSignal>[];
    final signalsByNoteId = <String, NoteTextSignal>{};

    for (final meta in metas) {
      final nb = await storage.loadNotebook(meta.id);
      if (nb == null) continue;

      final visibleNotes = <Note>[];
      for (final note in nb.notes) {
        if (excludeNoteIds.contains(note.id) ||
            NotebookLmMirrorBuilder.isNoteEncrypted(note.id)) {
          continue;
        }
        visibleNotes.add(note);
      }

      // If every note in a non-empty notebook is encrypted, omit the notebook
      // completely so no encrypted notebook metadata leaks.
      if (nb.notes.isNotEmpty && visibleNotes.isEmpty) continue;

      final filteredNotebook = Notebook(
        id: nb.id,
        title: nb.title,
        colorValue: nb.colorValue,
        coverStyle: nb.coverStyle,
        coverImagePath: nb.coverImagePath,
        tags: List<String>.from(nb.tags),
        notes: visibleNotes,
      );
      notebooks.add(filteredNotebook);

      final nbTags = NotebookLmRouting.mergedTags(nb.tags, meta.tags);
      for (final note in visibleNotes) {
        final signal = await _buildNoteSignal(
          note: note,
          notebook: filteredNotebook,
          notebookTags: nbTags,
          search: search,
          pageMetaById: pageMetaByNoteAndPage[note.id] ?? const {},
        );
        signals.add(signal);
        signalsByNoteId[note.id] = signal;
      }
    }

    final classification = GeminiNlpEngine.analyzeCorpus(
      signals,
      config: config,
    );

    return GeminiCorpusSnapshot(
      notebooks: List.unmodifiable(notebooks),
      classification: classification,
      signalsByNoteId: Map.unmodifiable(signalsByNoteId),
      config: config,
    );
  }

  /// Builds the L0 `00_INDEX` semantic HTML5 document (for Google Docs).
  static String buildL0IndexHtml(
    GeminiCorpusSnapshot snapshot, {
    Map<String, int> volumeCountsByKey = const {},
  }) {
    final buf = StringBuffer()
      ..writeln('<!DOCTYPE html>')
      ..writeln('<html>')
      ..writeln('<head>')
      ..writeln('<meta charset="utf-8">')
      ..writeln('<title>Inklus Gemini Knowledge Index (L0)</title>')
      ..writeln('</head>')
      ..writeln('<body>')
      ..writeln('<h1>Inklus Knowledge Index (L0)</h1>')
      ..writeln('<section>')
      ..writeln('<h2>Skill Routing Protocol</h2>')
      ..writeln('<ol>')
      ..writeln(
        '<li><strong>L0 Overview</strong>: Scan the Notebooks table and '
        'Hierarchical Topics tree below to pick the most relevant Notebook or Topic.</li>',
      )
      ..writeln(
        '<li><strong>L1 Index &amp; Aggregated PDF</strong>: Open the '
        'corresponding L1 <code>_INDEX</code> Doc and aggregated PDF inside '
        '<code>Gemini/Notebooks/</code> or <code>Gemini/Topics/</code>.</li>',
      )
      ..writeln(
        '<li><strong>L2 Single-Note PDF</strong>: Drill down to the original '
        'single-note PDF at <code>&lt;Root&gt;/&lt;Notebook&gt;/&lt;Note&gt;.pdf</code> '
        'when exact derivations, proofs, or full-page details are needed.</li>',
      )
      ..writeln(
        '<li><strong>Ground Truth Rule</strong>: Handwritten PDFs are the '
        'first-hand authoritative source. OCR excerpts and NLP keywords in this '
        'index are navigation hints only — always verify formulas, diagrams, '
        'and final conclusions against the PDF visuals.</li>',
      )
      ..writeln('</ol>')
      ..writeln('</section>');

    // Notebooks Table
    buf
      ..writeln('<section>')
      ..writeln('<h2>Notebooks</h2>')
      ..writeln('<table>')
      ..writeln('<thead><tr>')
      ..writeln('<th>Notebook</th>')
      ..writeln('<th>Notes</th>')
      ..writeln('<th>Pages</th>')
      ..writeln('<th>PDF Volumes</th>')
      ..writeln('<th>Top Keywords</th>')
      ..writeln('<th>L1 Paths</th>')
      ..writeln('</tr></thead>')
      ..writeln('<tbody>');

    for (final nb in snapshot.notebooks) {
      final cleanNb = NotebookLmMirrorBuilder.cleanFileName(
        nb.title,
        fallback: 'Notebook',
      );
      final pageCount = nb.notes.fold<int>(
        0,
        (sum, n) => sum + (n.isInk ? n.pages.length : 1),
      );
      final hasInk = nb.notes.any((n) => n.isInk && n.pages.isNotEmpty);
      final volCount = volumeCountsByKey['nb:${nb.id}'] ?? (hasInk ? 1 : 0);
      final topKeywords = _topKeywordsForNotes(
        nb.notes.map((n) => n.id),
        snapshot.classification,
      );
      final pdfPaths = _formatPdfPaths(
        prefix: 'Gemini/Notebooks',
        cleanBase: cleanNb,
        volumeCount: volCount,
      );
      final l1Paths = [
        'Gemini/Notebooks/${cleanNb}_INDEX',
        if (pdfPaths.isNotEmpty) pdfPaths,
      ].join(' ; ');

      buf
        ..writeln('<tr>')
        ..writeln('<td>${_escapeHtml(nb.title)}</td>')
        ..writeln('<td>${nb.notes.length}</td>')
        ..writeln('<td>$pageCount</td>')
        ..writeln('<td>$volCount</td>')
        ..writeln('<td>${_escapeHtml(topKeywords.join(', '))}</td>')
        ..writeln('<td>${_escapeHtml(l1Paths)}</td>')
        ..writeln('</tr>');
    }
    buf
      ..writeln('</tbody>')
      ..writeln('</table>')
      ..writeln('</section>');

    // Hierarchical Topics Tree
    final activeTopics = snapshot.classification.topics
        .where((t) => !t.isMuted)
        .toList(growable: false);
    final activeById = <String, TopicNode>{
      for (final t in activeTopics) t.id: t,
    };
    final childrenByParent = <String?, List<TopicNode>>{};
    for (final t in activeTopics) {
      final effectiveParent =
          (t.parentId != null && activeById.containsKey(t.parentId))
              ? t.parentId
              : null;
      childrenByParent.putIfAbsent(effectiveParent, () => []).add(t);
    }

    buf
      ..writeln('<section>')
      ..writeln('<h2>Hierarchical Topics</h2>');
    if (activeTopics.isEmpty) {
      buf.writeln('<p>No active topics yet.</p>');
    } else {
      _writeTopicTreeHtml(
        buf,
        parentId: null,
        childrenByParent: childrenByParent,
        volumeCountsByKey: volumeCountsByKey,
        visited: <String>{},
      );
    }
    buf
      ..writeln('</section>')
      ..writeln('</body>')
      ..writeln('</html>');
    return buf.toString();
  }

  /// Builds the L1 Notebook Index HTML5 document (`Gemini/Notebooks/<NB>_INDEX`).
  static String buildL1NotebookIndexHtml(
    Notebook nb,
    GeminiCorpusSnapshot snapshot, {
    int volumeCount = 1,
  }) {
    final cleanNb = NotebookLmMirrorBuilder.cleanFileName(
      nb.title,
      fallback: 'Notebook',
    );
    final sortedNotes = [...nb.notes]
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final pageCount = sortedNotes.fold<int>(
      0,
      (sum, n) => sum + (n.isInk ? n.pages.length : 1),
    );
    final pdfPaths = _formatPdfPaths(
      prefix: 'Gemini/Notebooks',
      cleanBase: cleanNb,
      volumeCount: volumeCount,
    );

    final buf = StringBuffer()
      ..writeln('<!DOCTYPE html>')
      ..writeln('<html>')
      ..writeln('<head>')
      ..writeln('<meta charset="utf-8">')
      ..writeln('<title>${_escapeHtml(nb.title)} — Notebook Index (L1)</title>')
      ..writeln('</head>')
      ..writeln('<body>')
      ..writeln('<h1>${_escapeHtml(nb.title)} (L1 Notebook Index)</h1>')
      ..writeln(
        '<p><strong>Notes:</strong> ${sortedNotes.length} | '
        '<strong>Pages:</strong> $pageCount | '
        '<strong>PDF Volumes:</strong> $volumeCount</p>',
      );
    if (pdfPaths.isNotEmpty) {
      buf.writeln(
        '<p><strong>Aggregated PDF:</strong> ${_escapeHtml(pdfPaths)}</p>',
      );
    }
    buf.writeln(
      '<p><em>Ground Truth Rule: Always verify formulas, diagrams, and '
      'conclusions against the handwritten PDF pages.</em></p>',
    );

    for (final note in sortedNotes) {
      _writeNoteSectionHtml(
        buf,
        note: note,
        notebookTitle: nb.title,
        signal: snapshot.signalsByNoteId[note.id],
        insights: snapshot.classification.insightsByNoteId[note.id],
      );
    }

    buf
      ..writeln('</body>')
      ..writeln('</html>');
    return buf.toString();
  }

  /// Builds the L1 Topic Index HTML5 document (`Gemini/Topics/<Topic>_INDEX`).
  static String buildL1TopicIndexHtml(
    TopicNode topic,
    GeminiCorpusSnapshot snapshot, {
    int volumeCount = 1,
  }) {
    final cleanTopic = NotebookLmMirrorBuilder.cleanFileName(
      topic.name,
      fallback: 'Topic',
    );
    final noteLookup = <String, ({Note note, String notebookTitle})>{};
    for (final nb in snapshot.notebooks) {
      for (final note in nb.notes) {
        noteLookup[note.id] = (note: note, notebookTitle: nb.title);
      }
    }

    final matched = <({Note note, String notebookTitle})>[];
    for (final noteId in topic.noteIds) {
      final entry = noteLookup[noteId];
      if (entry != null) matched.add(entry);
    }
    matched.sort((a, b) => b.note.updatedAt.compareTo(a.note.updatedAt));

    final pdfPaths = _formatPdfPaths(
      prefix: 'Gemini/Topics',
      cleanBase: cleanTopic,
      volumeCount: volumeCount,
    );
    final sourceLabel = topic.isManual ? 'Manual' : 'NLP Auto';

    final buf = StringBuffer()
      ..writeln('<!DOCTYPE html>')
      ..writeln('<html>')
      ..writeln('<head>')
      ..writeln('<meta charset="utf-8">')
      ..writeln('<title>${_escapeHtml(topic.name)} — Topic Index (L1)</title>')
      ..writeln('</head>')
      ..writeln('<body>')
      ..writeln('<h1>${_escapeHtml(topic.name)} (L1 Topic Index)</h1>')
      ..writeln(
        '<p><strong>Source:</strong> $sourceLabel | '
        '<strong>Notes:</strong> ${matched.length} | '
        '<strong>PDF Volumes:</strong> $volumeCount</p>',
      );
    if (pdfPaths.isNotEmpty) {
      buf.writeln(
        '<p><strong>Aggregated PDF:</strong> ${_escapeHtml(pdfPaths)}</p>',
      );
    }
    buf.writeln(
      '<p><em>Ground Truth Rule: Always verify formulas, diagrams, and '
      'conclusions against the handwritten PDF pages.</em></p>',
    );

    for (final entry in matched) {
      _writeNoteSectionHtml(
        buf,
        note: entry.note,
        notebookTitle: entry.notebookTitle,
        signal: snapshot.signalsByNoteId[entry.note.id],
        insights: snapshot.classification.insightsByNoteId[entry.note.id],
      );
    }

    buf
      ..writeln('</body>')
      ..writeln('</html>');
    return buf.toString();
  }

  /// Renders and splits aggregated handwritten PDF volumes for [notes],
  /// caching per-page PNGs in [store] keyed by `inkHash`.
  static Future<List<Uint8List>> buildAggregatedPdfVolumes({
    required String title,
    required List<Note> notes,
    required GeminiIndexStore store,
    int maxPagesPerVolume = defaultMaxPagesPerVolume,
    int maxBytesPerVolume = defaultMaxBytesPerVolume,
    Future<Uint8List> Function(Note note, Page page)? pageRenderer,
  }) async {
    final inkNotes = notes
        .where((n) => n.isInk && n.pages.isNotEmpty)
        .toList(growable: false);
    if (inkNotes.isEmpty) return const [];

    final effectiveMaxPages = math.max(1, maxPagesPerVolume);
    final effectiveMaxBytes = math.max(1024, maxBytesPerVolume);

    final renderedNotes = <_RenderedNotePages>[];
    for (final note in inkNotes) {
      final renderedPages = <_RenderedPage>[];
      var noteBytes = 0;
      for (final page in note.pages) {
        final inkHash = SearchService.inkFingerprint(page).toRadixString(16);
        var png = await store.readCachedPagePng(note.id, page.id, inkHash);
        if (png == null) {
          png = pageRenderer != null
              ? await pageRenderer(note, page)
              : await ExportService.renderPagePng(
                  page,
                  sheetSize: page.template.sheetSize,
                  imageCache: const {},
                  options: const ExportOptions(maxDimension: 1600),
                );
          await store.writeCachedPagePng(note.id, page.id, inkHash, png);
        }

        final sheetSize = page.template.sheetSize;
        final finite = page.template.isFinite;
        final aspect = finite
            ? sheetSize.width / sheetSize.height
            : (contentBounds(page).width / contentBounds(page).height)
                .clamp(0.5, 2.0);
        renderedPages.add(_RenderedPage(png: png, aspect: aspect));
        noteBytes += png.length;
      }
      renderedNotes.add(
        _RenderedNotePages(
          note: note,
          pages: renderedPages,
          estimatedBytes: noteBytes,
        ),
      );
    }

    // Partition rendered notes into volumes respecting page and byte caps,
    // always placing at least 1 note per volume so partitioning terminates.
    final volumes = <List<_RenderedNotePages>>[];
    var currentVolume = <_RenderedNotePages>[];
    var currentPages = 0;
    var currentBytes = 0;

    for (final item in renderedNotes) {
      final wouldExceedPages =
          currentPages + item.pages.length > effectiveMaxPages;
      final wouldExceedBytes =
          currentBytes + item.estimatedBytes > effectiveMaxBytes;
      if (currentVolume.isNotEmpty && (wouldExceedPages || wouldExceedBytes)) {
        volumes.add(currentVolume);
        currentVolume = <_RenderedNotePages>[];
        currentPages = 0;
        currentBytes = 0;
      }
      currentVolume.add(item);
      currentPages += item.pages.length;
      currentBytes += item.estimatedBytes;
    }
    if (currentVolume.isNotEmpty) {
      volumes.add(currentVolume);
    }

    final totalVolumes = volumes.length;
    final safeTitle = _pdfSafeAscii(title, fallback: 'Inklus Collection');
    final pdfBytesList = <Uint8List>[];

    for (var i = 0; i < totalVolumes; i++) {
      final volNotes = volumes[i];
      final volNum = i + 1;
      final totalVolInkPages =
          volNotes.fold<int>(0, (sum, n) => sum + n.pages.length);

      final doc = pw.Document();

      // Cover / TOC page using strictly Latin-1/ASCII-safe strings so built-in
      // Helvetica never throws on CJK/Unicode titles.
      final tocEntries = <String>[];
      var runningPage = 2; // Page 1 is the cover/TOC page.
      for (var idx = 0; idx < volNotes.length; idx++) {
        final rn = volNotes[idx];
        final safeNoteTitle = _pdfSafeAscii(
          rn.note.title,
          fallback: 'Note ${idx + 1} (${_pdfSafeAscii(rn.note.id, fallback: 'id')})',
        );
        final startPage = runningPage;
        final endPage = runningPage + rn.pages.length - 1;
        final range = startPage == endPage ? 'p.$startPage' : 'p.$startPage-$endPage';
        tocEntries.add(
          '${idx + 1}. $safeNoteTitle (${rn.pages.length}p, $range)',
        );
        runningPage += rn.pages.length;
      }

      doc.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.a4,
          build: (ctx) => pw.Padding(
            padding: const pw.EdgeInsets.all(24),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text(
                  safeTitle,
                  style: const pw.TextStyle(
                    fontSize: 22,
                    fontWeight: pw.FontWeight.bold,
                  ),
                ),
                pw.SizedBox(height: 8),
                pw.Text(
                  'Part $volNum/$totalVolumes  |  '
                  '${volNotes.length} notes  |  $totalVolInkPages ink pages',
                  style: const pw.TextStyle(fontSize: 12),
                ),
                pw.SizedBox(height: 16),
                pw.Text(
                  'Contents',
                  style: const pw.TextStyle(
                    fontSize: 14,
                    fontWeight: pw.FontWeight.bold,
                  ),
                ),
                pw.SizedBox(height: 8),
                for (final line in tocEntries.take(40))
                  pw.Padding(
                    padding: const pw.EdgeInsets.only(bottom: 4),
                    child: pw.Text(line, style: const pw.TextStyle(fontSize: 10)),
                  ),
                if (tocEntries.length > 40)
                  pw.Text(
                    '... and ${tocEntries.length - 40} more notes',
                    style: const pw.TextStyle(fontSize: 10),
                  ),
              ],
            ),
          ),
        ),
      );

      // Rendered ink pages.
      for (final rn in volNotes) {
        for (final rp in rn.pages) {
          final format = PdfPageFormat(
            PdfPageFormat.a4.width,
            PdfPageFormat.a4.width / rp.aspect,
          );
          doc.addPage(
            pw.Page(
              pageFormat: format,
              build: (ctx) => pw.Center(
                child: pw.Image(
                  pw.MemoryImage(rp.png),
                  fit: pw.BoxFit.contain,
                ),
              ),
            ),
          );
        }
      }

      pdfBytesList.add(await doc.save());
    }

    return pdfBytesList;
  }

  /// Builds the complete set of L0 and L1 mirror artifacts (Google Docs +
  /// optional split aggregated PDFs) for Drive upload.
  static Future<List<GeminiMirrorArtifact>> buildAllMirrorArtifacts({
    required StorageService storage,
    required SearchService search,
    required GeminiIndexStore store,
    bool includePdfs = true,
    int maxPagesPerVolume = defaultMaxPagesPerVolume,
    int maxBytesPerVolume = defaultMaxBytesPerVolume,
    Future<Uint8List> Function(Note note, Page page)? pageRenderer,
    Set<String> excludeNoteIds = const {},
  }) async {
    final snapshot = await buildCorpusSnapshot(
      storage: storage,
      search: search,
      store: store,
      excludeNoteIds: excludeNoteIds,
    );

    final artifacts = <GeminiMirrorArtifact>[];
    final volumeCountsByKey = <String, int>{};
    final notesById = snapshot.notesById;

    // 1. L1 Notebooks: Aggregated PDFs + _INDEX Google Doc.
    for (final nb in snapshot.notebooks) {
      final cleanNb = NotebookLmMirrorBuilder.cleanFileName(
        nb.title,
        fallback: 'Notebook',
      );
      var volumeCount = 0;
      if (includePdfs) {
        final pdfs = await buildAggregatedPdfVolumes(
          title: nb.title,
          notes: nb.notes,
          store: store,
          maxPagesPerVolume: maxPagesPerVolume,
          maxBytesPerVolume: maxBytesPerVolume,
          pageRenderer: pageRenderer,
        );
        volumeCount = pdfs.length;
        for (var i = 0; i < pdfs.length; i++) {
          final partNum = i + 1;
          final key = 'nb:pdf:${nb.id}:p$partNum';
          final fileName = pdfs.length == 1
              ? '$cleanNb.pdf'
              : '$cleanNb (Part $partNum).pdf';
          artifacts.add(
            GeminiMirrorArtifact(
              folder: GeminiDriveFolder.notebooks,
              mirrorKind: kindL1NotebookPdf,
              geminiKey: key,
              file: ReadableMirrorFile(
                fileName: fileName,
                bytes: pdfs[i],
                uploadMimeType: NotebookLmMirrorBuilder.pdfMimeType,
                targetDriveMimeType: NotebookLmMirrorBuilder.pdfMimeType,
                driveDescription:
                    'Gemini L1 Notebook PDF: ${nb.title} (Part $partNum/${pdfs.length})',
                appProperties: {
                  'mirrorKind': kindL1NotebookPdf,
                  'geminiKey': key,
                  'notebookId': nb.id,
                },
              ),
            ),
          );
        }
      } else {
        volumeCount = nb.notes.any((n) => n.isInk && n.pages.isNotEmpty) ? 1 : 0;
      }
      volumeCountsByKey['nb:${nb.id}'] = volumeCount;

      final nbHtml = buildL1NotebookIndexHtml(
        nb,
        snapshot,
        volumeCount: volumeCount,
      );
      final idxKey = 'nb:idx:${nb.id}';
      artifacts.add(
        GeminiMirrorArtifact(
          folder: GeminiDriveFolder.notebooks,
          mirrorKind: kindL1NotebookIndex,
          geminiKey: idxKey,
          file: ReadableMirrorFile(
            fileName: '${cleanNb}_INDEX',
            bytes: Uint8List.fromList(utf8.encode(nbHtml)),
            uploadMimeType: NotebookLmMirrorBuilder.htmlMimeType,
            targetDriveMimeType: NotebookLmMirrorBuilder.googleDocMimeType,
            driveDescription:
                'Gemini L1 Notebook Index: ${nb.title} (${nb.notes.length} notes)',
            appProperties: {
              'mirrorKind': kindL1NotebookIndex,
              'geminiKey': idxKey,
              'notebookId': nb.id,
            },
          ),
        ),
      );
    }

    // 2. L1 Active (non-muted) Topics: Aggregated PDFs + _INDEX Google Doc.
    for (final topic in snapshot.classification.topics) {
      if (topic.isMuted) continue;
      final cleanTopic = NotebookLmMirrorBuilder.cleanFileName(
        topic.name,
        fallback: 'Topic',
      );
      final topicNotes = [
        for (final id in topic.noteIds)
          if (notesById[id] != null) notesById[id]!,
      ];

      var volumeCount = 0;
      if (includePdfs) {
        final pdfs = await buildAggregatedPdfVolumes(
          title: topic.name,
          notes: topicNotes,
          store: store,
          maxPagesPerVolume: maxPagesPerVolume,
          maxBytesPerVolume: maxBytesPerVolume,
          pageRenderer: pageRenderer,
        );
        volumeCount = pdfs.length;
        for (var i = 0; i < pdfs.length; i++) {
          final partNum = i + 1;
          final key = 'topic:pdf:${topic.id}:p$partNum';
          final fileName = pdfs.length == 1
              ? '$cleanTopic.pdf'
              : '$cleanTopic (Part $partNum).pdf';
          artifacts.add(
            GeminiMirrorArtifact(
              folder: GeminiDriveFolder.topics,
              mirrorKind: kindL1TopicPdf,
              geminiKey: key,
              file: ReadableMirrorFile(
                fileName: fileName,
                bytes: pdfs[i],
                uploadMimeType: NotebookLmMirrorBuilder.pdfMimeType,
                targetDriveMimeType: NotebookLmMirrorBuilder.pdfMimeType,
                driveDescription:
                    'Gemini L1 Topic PDF: ${topic.name} (Part $partNum/${pdfs.length})',
                appProperties: {
                  'mirrorKind': kindL1TopicPdf,
                  'geminiKey': key,
                  'topicId': topic.id,
                },
              ),
            ),
          );
        }
      } else {
        volumeCount =
            topicNotes.any((n) => n.isInk && n.pages.isNotEmpty) ? 1 : 0;
      }
      volumeCountsByKey['topic:${topic.id}'] = volumeCount;

      final topicHtml = buildL1TopicIndexHtml(
        topic,
        snapshot,
        volumeCount: volumeCount,
      );
      final idxKey = 'topic:idx:${topic.id}';
      artifacts.add(
        GeminiMirrorArtifact(
          folder: GeminiDriveFolder.topics,
          mirrorKind: kindL1TopicIndex,
          geminiKey: idxKey,
          file: ReadableMirrorFile(
            fileName: '${cleanTopic}_INDEX',
            bytes: Uint8List.fromList(utf8.encode(topicHtml)),
            uploadMimeType: NotebookLmMirrorBuilder.htmlMimeType,
            targetDriveMimeType: NotebookLmMirrorBuilder.googleDocMimeType,
            driveDescription:
                'Gemini L1 Topic Index: ${topic.name} (${topicNotes.length} notes)',
            appProperties: {
              'mirrorKind': kindL1TopicIndex,
              'geminiKey': idxKey,
              'topicId': topic.id,
            },
          ),
        ),
      );
    }

    // 3. L0 Root Index (`Gemini/00_INDEX`).
    final l0Html = buildL0IndexHtml(
      snapshot,
      volumeCountsByKey: volumeCountsByKey,
    );
    const l0Key = 'l0:index';
    artifacts.insert(
      0,
      GeminiMirrorArtifact(
        folder: GeminiDriveFolder.root,
        mirrorKind: kindL0Index,
        geminiKey: l0Key,
        file: ReadableMirrorFile(
          fileName: '00_INDEX',
          bytes: Uint8List.fromList(utf8.encode(l0Html)),
          uploadMimeType: NotebookLmMirrorBuilder.htmlMimeType,
          targetDriveMimeType: NotebookLmMirrorBuilder.googleDocMimeType,
          driveDescription:
              'Inklus Gemini L0 Knowledge Index (${snapshot.notebooks.length} notebooks)',
          appProperties: const {
            'mirrorKind': kindL0Index,
            'geminiKey': l0Key,
          },
        ),
      ),
    );

    return artifacts;
  }

  /// Convenience entry point for lightweight background index syncing from the
  /// editor without blocking UI interaction.
  static Future<int> syncLightIndexToDrive({
    required StorageService storage,
    required SearchService search,
    required GeminiIndexStore store,
    required DriveSyncService driveSync,
    bool includePdfs = false,
    Set<String> excludeNoteIds = const {},
  }) async {
    if (!driveSync.isSignedIn) return 0;
    final artifacts = await buildAllMirrorArtifacts(
      storage: storage,
      search: search,
      store: store,
      includePdfs: includePdfs,
      excludeNoteIds: excludeNoteIds,
    );
    return driveSync.syncGeminiMirror(artifacts: artifacts);
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  static Future<NoteTextSignal> _buildNoteSignal({
    required Note note,
    required Notebook notebook,
    required List<String> notebookTags,
    required SearchService search,
    required Map<String, GeminiPageMeta> pageMetaById,
  }) async {
    final handwriting =
        note.isInk ? await search.handwritingForNote(note.id) : const <String, String>{};
    final typedChunks = <String>[];
    final ocrChunks = <String>[];
    final headings = <String>[];
    final highlightedLines = <String>[];
    final diagramPages = <int>[];

    if (!note.isInk) {
      final body = note.bodyText.trim();
      if (body.isNotEmpty) typedChunks.add(body);
    } else {
      for (var i = 0; i < note.pages.length; i++) {
        final page = note.pages[i];
        final pageNum = i + 1;

        final typed = page.textItems
            .map((t) => t.text.trim())
            .where((t) => t.isNotEmpty)
            .join('\n');
        if (typed.isNotEmpty) typedChunks.add(typed);

        final ocr = (handwriting[page.id] ?? '').trim();
        if (ocr.isNotEmpty) ocrChunks.add(ocr);

        final meta = pageMetaById[page.id];
        if (meta != null) {
          headings.addAll(meta.headings.where((h) => h.trim().isNotEmpty));
          highlightedLines
              .addAll(meta.highlightedLines.where((h) => h.trim().isNotEmpty));
        }
        if ((meta?.hasDiagram ?? false) || page.images.isNotEmpty) {
          diagramPages.add(pageNum);
        }
      }
    }

    return NoteTextSignal(
      noteId: note.id,
      noteTitle: note.title,
      notebookId: notebook.id,
      notebookTitle: notebook.title,
      updatedAt: note.updatedAt,
      pageCount: note.isInk ? math.max(1, note.pages.length) : 1,
      manualTags: NotebookLmRouting.mergedTags(note.tags, notebookTags),
      typedText: typedChunks.join('\n\n'),
      ocrText: ocrChunks.join('\n\n'),
      headings: headings,
      highlightedLines: highlightedLines,
      diagramPages: diagramPages,
    );
  }

  static List<String> _topKeywordsForNotes(
    Iterable<String> noteIds,
    CorpusClassification classification, {
    int limit = 5,
  }) {
    final freq = <String, int>{};
    final display = <String, String>{};
    for (final noteId in noteIds) {
      final insights = classification.insightsByNoteId[noteId];
      if (insights == null) continue;
      for (final kw in insights.keywords) {
        final key = kw.toLowerCase();
        freq[key] = (freq[key] ?? 0) + 1;
        display.putIfAbsent(key, () => kw);
      }
    }
    final ranked = freq.keys.toList()
      ..sort((a, b) {
        final cmp = freq[b]!.compareTo(freq[a]!);
        if (cmp != 0) return cmp;
        return a.compareTo(b);
      });
    return ranked.take(limit).map((k) => display[k]!).toList(growable: false);
  }

  static void _writeTopicTreeHtml(
    StringBuffer buf, {
    required String? parentId,
    required Map<String?, List<TopicNode>> childrenByParent,
    required Map<String, int> volumeCountsByKey,
    required Set<String> visited,
  }) {
    final nodes = childrenByParent[parentId];
    if (nodes == null || nodes.isEmpty) return;
    buf.writeln('<ul>');
    for (final topic in nodes) {
      if (!visited.add(topic.id)) continue;
      final cleanTopic = NotebookLmMirrorBuilder.cleanFileName(
        topic.name,
        fallback: 'Topic',
      );
      final source = topic.isManual ? 'Manual' : 'NLP';
      final volCount = volumeCountsByKey['topic:${topic.id}'] ?? 1;
      final pdfPaths = _formatPdfPaths(
        prefix: 'Gemini/Topics',
        cleanBase: cleanTopic,
        volumeCount: volCount,
      );
      final l1Paths = [
        'Gemini/Topics/${cleanTopic}_INDEX',
        if (pdfPaths.isNotEmpty) pdfPaths,
      ].join(' ; ');

      buf.writeln(
        '<li><strong>${_escapeHtml(topic.name)}</strong> '
        '[$source] (${topic.noteIds.length} notes) — '
        '<code>${_escapeHtml(l1Paths)}</code>',
      );
      _writeTopicTreeHtml(
        buf,
        parentId: topic.id,
        childrenByParent: childrenByParent,
        volumeCountsByKey: volumeCountsByKey,
        visited: visited,
      );
      buf.writeln('</li>');
    }
    buf.writeln('</ul>');
  }

  static void _writeNoteSectionHtml(
    StringBuffer buf, {
    required Note note,
    required String notebookTitle,
    required NoteTextSignal? signal,
    required NoteInsights? insights,
  }) {
    final l2PdfName = note.isInk
        ? '${NotebookLmMirrorBuilder.cleanFileName(note.title, fallback: 'Nota')}.pdf'
        : null;
    final manualTopics = insights?.manualTopics ?? const <String>[];
    final autoTopics = insights?.autoTopics ?? const <String>[];
    final keywords = insights?.keywords ?? const <String>[];
    final headings = signal?.headings ?? const <String>[];
    final highlights = signal?.highlightedLines ?? const <String>[];
    final diagramPages = insights?.diagramPages ?? signal?.diagramPages ?? const <int>[];
    final summary = insights?.summary ?? '';

    buf
      ..writeln('<section>')
      ..writeln('<h2>${_escapeHtml(note.title)}</h2>')
      ..writeln(
        '<p><strong>Notebook:</strong> ${_escapeHtml(notebookTitle)} | '
        '<strong>Updated:</strong> ${_escapeHtml(note.updatedAt.toUtc().toIso8601String())}'
        '${l2PdfName != null ? ' | <strong>L2 PDF:</strong> ${_escapeHtml(l2PdfName)}' : ''}</p>',
      );

    if (manualTopics.isNotEmpty || autoTopics.isNotEmpty) {
      final parts = <String>[
        if (manualTopics.isNotEmpty) 'Manual: ${manualTopics.join(', ')}',
        if (autoTopics.isNotEmpty) 'Auto: ${autoTopics.join(', ')}',
      ];
      buf.writeln(
        '<p><strong>Topics:</strong> ${_escapeHtml(parts.join(' | '))}</p>',
      );
    }
    if (keywords.isNotEmpty) {
      buf.writeln(
        '<p><strong>【核心术语】</strong> ${_escapeHtml(keywords.join('、'))}</p>',
      );
    }
    if (headings.isNotEmpty) {
      buf.writeln(
        '<p><strong>【页内标题】</strong> ${_escapeHtml(headings.join(' / '))}</p>',
      );
    }
    if (highlights.isNotEmpty) {
      buf.writeln(
        '<p><strong>【重点标注】</strong> ${_escapeHtml(highlights.join('；'))}</p>',
      );
    }
    if (diagramPages.isNotEmpty) {
      final pagesLabel = diagramPages.map((p) => 'P$p').join(', ');
      buf.writeln(
        '<p><strong>【含手绘图示页】</strong> ${_escapeHtml(pagesLabel)}</p>',
      );
    }
    if (summary.isNotEmpty) {
      buf.writeln('<p>${_escapeHtml(summary)}</p>');
    }
    buf.writeln('</section>');
  }

  static String _formatPdfPaths({
    required String prefix,
    required String cleanBase,
    required int volumeCount,
  }) {
    if (volumeCount <= 0) return '';
    if (volumeCount == 1) return '$prefix/$cleanBase.pdf';
    return '$prefix/$cleanBase (Part 1..$volumeCount).pdf';
  }

  /// Strips non-ASCII characters so `package:pdf`'s default Helvetica font
  /// never throws on Chinese/Unicode strings in cover pages.
  static String _pdfSafeAscii(String raw, {required String fallback}) {
    final buf = StringBuffer();
    for (final rune in raw.runes) {
      if (rune >= 0x20 && rune <= 0x7E) {
        buf.writeCharCode(rune);
      } else if (rune == 0x09 || rune == 0x0A || rune == 0x0D) {
        buf.write(' ');
      }
    }
    final cleaned = buf.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    return cleaned.isEmpty ? fallback : cleaned;
  }

  static String _escapeHtml(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

class _RenderedPage {
  const _RenderedPage({required this.png, required this.aspect});

  final Uint8List png;
  final double aspect;
}

class _RenderedNotePages {
  const _RenderedNotePages({
    required this.note,
    required this.pages,
    required this.estimatedBytes,
  });

  final Note note;
  final List<_RenderedPage> pages;
  final int estimatedBytes;
}
