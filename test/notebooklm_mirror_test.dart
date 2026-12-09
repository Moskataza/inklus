// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:inklus/models/note.dart';
import 'package:inklus/models/notebook.dart';
import 'package:inklus/models/page.dart';
import 'package:inklus/models/stroke.dart';
import 'package:inklus/models/template.dart';
import 'package:inklus/models/text_item.dart';
import 'package:inklus/services/drive_sync_service.dart';
import 'package:inklus/services/import_service.dart';
import 'package:inklus/services/inklus_format.dart';
import 'package:inklus/services/notebooklm_mirror.dart';
import 'package:inklus/services/ocr_service.dart';
import 'package:inklus/services/search_service.dart';
import 'package:inklus/services/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Stroke sampleStroke({String id = 's1', double x = 10, double y = 20}) =>
      Stroke(
        id: id,
        points: [
          StrokePoint(x, y, 0.5),
          StrokePoint(x + 80, y + 40, 0.7),
        ],
        tool: ToolType.pen,
        colorValue: 0xFF111111,
        size: 4,
      );

  group('NotebookLmRouting', () {
    test('note nlm: tags override notebook nlm: tags, case-insensitive, deduped',
        () {
      final targets = NotebookLmRouting.resolveTargets(
        noteTags: ['work', 'NLM:Research', 'nlm:Research', 'nlm: Papers '],
        notebookTags: ['nlm:NotebookDefault'],
        fallbackNotebookTitle: 'Fallback',
      );
      expect(targets, ['Research', 'Papers']);
    });

    test('falls back to notebook nlm: tags when note has none', () {
      final targets = NotebookLmRouting.resolveTargets(
        noteTags: ['draft'],
        notebookTags: ['nlm:Physics', 'NLM:Lab', 'nlm:Physics'],
        fallbackNotebookTitle: 'Fallback',
      );
      expect(targets, ['Physics', 'Lab']);
    });

    test('falls back to notebook title and then Inklus when blank', () {
      expect(
        NotebookLmRouting.resolveTargets(
          noteTags: const [],
          notebookTags: const ['general'],
          fallbackNotebookTitle: '  Biología  ',
        ),
        ['Biología'],
      );
      expect(
        NotebookLmRouting.resolveTargets(
          noteTags: const [],
          notebookTags: const [],
          fallbackNotebookTitle: '   ',
        ),
        ['Inklus'],
      );
    });

    test('mergedTags deduplicates while preserving order', () {
      expect(
        NotebookLmRouting.mergedTags(
          ['nlm:Research', 'draft'],
          ['draft', 'science', ''],
        ),
        ['nlm:Research', 'draft', 'science'],
      );
    });
  });

  group('OcrService.resolveLanguageCode', () {
    test('handles explicit override, Chinese, English, and Spanish', () {
      expect(
        OcrService.resolveLanguageCode(
          languageCode: ' fr ',
          locale: const ui.Locale('es'),
        ),
        'fr',
      );
      expect(
        OcrService.resolveLanguageCode(locale: const ui.Locale('zh', 'CN')),
        'zh-Hani',
      );
      expect(
        OcrService.resolveLanguageCode(locale: const ui.Locale('en', 'US')),
        'en',
      );
      expect(
        OcrService.resolveLanguageCode(locale: const ui.Locale('es', 'ES')),
        'es',
      );
    });
  });

  group('SearchService dirty-page OCR tracking', () {
    late Directory tmp;
    late SearchService search;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('inklus_ocr_cache_');
      search = SearchService(storage: StorageService(baseDir: tmp));
    });

    tearDown(() => tmp.deleteSync(recursive: true));

    test('detects dirty pages, skips unchanged after setHandwriting, returns cached handwriting',
        () async {
      final p1 = Page.blank(id: 'p1')..strokes.add(sampleStroke(id: 's1'));
      final p2 = Page.blank(id: 'p2'); // no strokes -> never needs OCR
      final note = Note(
        id: 'n1',
        title: 'Lecture',
        createdAt: DateTime.utc(2026, 1, 1),
        updatedAt: DateTime.utc(2026, 1, 2),
        pages: [p1, p2],
      );

      await search.indexNote('nb1', note);
      expect((await search.pagesNeedingOcr(note)).map((p) => p.id), ['p1']);

      final fp1 = SearchService.inkFingerprint(p1);
      expect(fp1, isNot(0));
      await search.setHandwriting(note.id, p1.id, 'Quantum notes', inkHash: fp1);

      expect(await search.pagesNeedingOcr(note), isEmpty);
      expect(await search.handwritingForNote(note.id), {'p1': 'Quantum notes'});

      // Re-indexing preserves cached inkHash and handwriting.
      await search.indexNote('nb1', note);
      expect(await search.pagesNeedingOcr(note), isEmpty);

      // Adding a new stroke changes fingerprint and marks page dirty again.
      p1.strokes.add(sampleStroke(id: 's2', x: 200, y: 120));
      expect(SearchService.inkFingerprint(p1), isNot(fp1));
      expect((await search.pagesNeedingOcr(note)).map((p) => p.id), ['p1']);
    });
  });

  group('Note.tags persistence & InklusFormat round-trip', () {
    test('serializes tags in Note JSON only when non-empty and round-trips via .inklus',
        () async {
      final emptyNote = Note.newBlank(id: 'n_empty', title: 'Plain');
      expect(emptyNote.toJson().containsKey('tags'), isFalse);

      final tagged = Note.newBlank(
        id: 'n_tagged',
        title: 'Tagged',
        tags: ['nlm:Research', 'priority'],
      );
      final jsonRoundTrip = Note.fromJson(tagged.toJson());
      expect(jsonRoundTrip.tags, ['nlm:Research', 'priority']);

      final tmp = Directory.systemTemp.createTempSync('inklus_tags_rt_');
      try {
        final bytes = await InklusFormat.exportNoteBytes(tagged);
        final restored = await InklusFormat.importNoteBytes(bytes, extractTo: tmp);
        expect(restored.tags, ['nlm:Research', 'priority']);

        final nb = Notebook(id: 'nb1', title: 'NB', notes: [tagged]);
        final nbBytes = await InklusFormat.exportNotebookBytes(nb);
        final restoredNb =
            await InklusFormat.importNotebookBytes(nbBytes, extractTo: tmp);
        expect(restoredNb.notes.single.tags, ['nlm:Research', 'priority']);
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });

  group('NotebookLmMirrorBuilder', () {
    testWidgets('buildNotePdf renders real %PDF- bytes and public NotebookLM description',
        (tester) async {
      final page = Page.blank(
        id: 'p1',
        template: const PageTemplate(type: TemplateType.sheet),
      )..strokes.add(sampleStroke());
      final note = Note(
        id: 'n_pdf',
        title: 'Field Notes',
        createdAt: DateTime.utc(2026, 2, 1),
        updatedAt: DateTime.utc(2026, 2, 2),
        pages: [page],
        tags: ['nlm:Research', 'field'],
      );
      final nbMeta = NotebookMeta(
        id: 'nb1',
        title: 'Lab',
        updatedAt: DateTime.utc(2026, 2, 2),
      );

      final mirror = await tester.runAsync(
        () => NotebookLmMirrorBuilder.buildNotePdf(
          note,
          notebook: nbMeta,
          imageCache: const {},
        ),
      );
      expect(mirror, isNotNull);
      expect(utf8.decode(mirror!.bytes.sublist(0, 5)), '%PDF-');
      expect(mirror.uploadMimeType, 'application/pdf');
      expect(mirror.targetDriveMimeType, 'application/pdf');
      expect(mirror.driveDescription, contains('Notebook: Lab'));
      expect(mirror.driveDescription, contains('NotebookLM: Research'));
      expect(mirror.driveDescription, contains('NoteID: n_pdf'));
      expect(mirror.appProperties, {
        'mirrorKind': 'note_pdf',
        'noteId': 'n_pdf',
        'notebookId': 'nb1',
      });
    });

    test('buildTargetDocHtml escapes HTML, orders by updatedAt desc, includes typed + OCR + PDF filename',
        () {
      final older = TargetNoteSummary(
        noteId: 'n1',
        noteTitle: 'Older <Note>',
        notebookId: 'nb1',
        notebookTitle: 'Physics & Math',
        kind: NoteKind.ink,
        updatedAt: DateTime.utc(2026, 1, 1),
        tags: ['nlm:Research', 'a&b'],
        targets: ['Research'],
        bodyText: 'Typed <tag>\nHandwritten OCR line',
        pdfFileName: 'Older Note.pdf',
      );
      final newer = TargetNoteSummary(
        noteId: 'n2',
        noteTitle: 'Newer Note',
        notebookId: 'nb1',
        notebookTitle: 'Physics & Math',
        kind: NoteKind.document,
        updatedAt: DateTime.utc(2026, 3, 1),
        tags: ['nlm:Research'],
        targets: ['Research'],
        bodyText: 'Latest findings',
      );

      final html = NotebookLmMirrorBuilder.buildTargetDocHtml(
        targetName: 'Research <2026>',
        notes: [older, newer],
      );

      expect(html, contains('Research &lt;2026&gt;'));
      expect(html, contains('Older &lt;Note&gt;'));
      expect(html, contains('Physics &amp; Math'));
      expect(html, contains('Typed &lt;tag&gt;<br>Handwritten OCR line'));
      expect(html, contains('Older Note.pdf'));
      expect(
        html.indexOf('Newer Note'),
        lessThan(html.indexOf('Older &lt;Note&gt;')),
      );
    });

    test('buildTargetDocsForTargets aggregates typed text and cached OCR handwriting',
        () async {
      final tmp = Directory.systemTemp.createTempSync('inklus_target_docs_');
      try {
        final storage = StorageService(baseDir: tmp);
        final search = SearchService(storage: storage);
        final page = Page.blank(id: 'p1')
          ..strokes.add(sampleStroke())
          ..textItems.add(TextItem(
            id: 't1',
            x: 0,
            y: 0,
            width: 100,
            text: 'Typed summary',
          ));
        final note = Note(
          id: 'n1',
          title: 'Experiment',
          createdAt: DateTime.utc(2026, 4, 1),
          updatedAt: DateTime.utc(2026, 4, 2),
          pages: [page],
          tags: ['nlm:Research'],
        );
        final nb = Notebook(id: 'nb1', title: 'Lab', notes: [note]);
        await storage.saveNotebook(nb);
        await search.indexNote(nb.id, note);
        await search.setHandwriting(
          note.id,
          page.id,
          'Recognized ink text',
          inkHash: SearchService.inkFingerprint(page),
        );

        final docs = await NotebookLmMirrorBuilder.buildTargetDocsForTargets(
          targets: {'Research'},
          storage: storage,
          search: search,
        );
        expect(docs.length, 1);
        final doc = docs.single;
        expect(doc.uploadMimeType, 'text/html');
        expect(doc.targetDriveMimeType, 'application/vnd.google-apps.document');
        final html = utf8.decode(doc.bytes);
        expect(html, contains('Typed summary'));
        expect(html, contains('Recognized ink text'));
        expect(html, contains('Experiment.pdf'));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });

  group('DriveManifest', () {
    test('JSON round-trip, idempotent mergeEntry, and corrupt JSON recovery', () {
      final entry = DriveManifestEntry(
        noteId: 'n1',
        noteTitle: 'Note 1',
        noteKind: 'ink',
        notebookId: 'nb1',
        notebookTitle: 'Notebook 1',
        tags: ['nlm:Research'],
        notebookLmTargets: ['Research'],
        updatedAt: DateTime.utc(2026, 5, 1),
        pdfFileId: 'pdf_1',
        pdfFileName: 'Note 1.pdf',
        docFileIds: {'Research': 'doc_1'},
      );

      final m1 = DriveManifest.empty(now: DateTime.utc(2026, 5, 1))
          .mergeEntry(entry, now: DateTime.utc(2026, 5, 1));
      final m2 = m1.mergeEntry(entry, now: DateTime.utc(2026, 5, 2));
      expect(m2.notes.length, 1);

      final parsed = DriveManifest.fromJsonBytes(m2.toJsonBytes());
      expect(parsed.version, 1);
      expect(parsed.notes['n1']?.pdfFileId, 'pdf_1');
      expect(parsed.notes['n1']?.docFileIds['Research'], 'doc_1');

      final recovered =
          DriveManifest.fromJsonBytes(Uint8List.fromList(utf8.encode('{bad')));
      expect(recovered.version, 1);
      expect(recovered.notes, isEmpty);
    });
  });

  group('DriveSyncService.backupNoteWithClient (fake http.Client)', () {
    testWidgets(
        'first sync creates .inklus + PDF + Google Doc + manifest; second sync updates in place with zero duplicates',
        (tester) async {
      final fakeDrive = _FakeDriveHttpClient();
      final sync = DriveSyncService.forTesting();

      final page = Page.blank(
        id: 'p1',
        template: const PageTemplate(type: TemplateType.sheet),
      )..strokes.add(sampleStroke());
      final note = Note(
        id: 'note_sync_1',
        title: 'Research Note',
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 2),
        pages: [page],
        tags: ['nlm:Research'],
      );
      final nbMeta = NotebookMeta(
        id: 'nb_sync_1',
        title: 'Lab Notes',
        updatedAt: DateTime.utc(2026, 6, 2),
      );

      final pdfMirror = await tester.runAsync(
        () => NotebookLmMirrorBuilder.buildNotePdf(
          note,
          notebook: nbMeta,
          imageCache: const {},
        ),
      );
      final docMirror = NotebookLmMirrorBuilder.buildTargetGoogleDoc(
        targetName: 'Research',
        notes: [
          TargetNoteSummary(
            noteId: note.id,
            noteTitle: note.title,
            notebookId: nbMeta.id,
            notebookTitle: nbMeta.title,
            kind: note.kind,
            updatedAt: note.updatedAt,
            tags: note.tags,
            targets: const ['Research'],
            bodyText: 'OCR handwriting content',
            pdfFileName: pdfMirror!.fileName,
          ),
        ],
      );

      // --- 1st sync: creates all artifacts ---
      await tester.runAsync(
        () => sync.backupNoteWithClient(
          fakeDrive,
          note,
          notebookId: nbMeta.id,
          notebookTitle: nbMeta.title,
          notebookMeta: nbMeta,
          notePdfMirror: pdfMirror,
          targetDocMirrors: [docMirror],
          syncReadableMirrors: true,
        ),
      );

      final inklusFiles = fakeDrive.filesByMime('application/x-inklus');
      final pdfFiles = fakeDrive.filesByMime('application/pdf');
      final docFiles =
          fakeDrive.filesByMime('application/vnd.google-apps.document');
      final manifestFiles = fakeDrive.filesByName('manifest.json');

      expect(inklusFiles.length, 1);
      expect(pdfFiles.length, 1);
      expect(docFiles.length, 1);
      expect(manifestFiles.length, 1);

      final pdf = pdfFiles.single;
      expect(utf8.decode(pdf.bytes.sublist(0, 5)), '%PDF-');
      expect(pdf.description, contains('NotebookLM: Research'));

      final gdoc = docFiles.single;
      expect(gdoc.uploadContentType, contains('text/html'));
      expect(utf8.decode(gdoc.bytes), contains('OCR handwriting content'));

      final manifest1 = DriveManifest.fromJsonBytes(manifestFiles.single.bytes);
      final entry1 = manifest1.notes[note.id]!;
      expect(entry1.pdfFileId, pdf.id);
      expect(entry1.docFileIds['Research'], gdoc.id);

      // --- 2nd sync (idempotency): PATCHes existing files, zero duplicates ---
      final createsBefore = fakeDrive.recordedRequests
          .where((r) => r.method == 'POST')
          .length;
      final patchesBefore = fakeDrive.recordedRequests
          .where((r) => r.method == 'PATCH')
          .length;

      await tester.runAsync(
        () => sync.backupNoteWithClient(
          fakeDrive,
          note,
          notebookId: nbMeta.id,
          notebookTitle: nbMeta.title,
          notebookMeta: nbMeta,
          notePdfMirror: pdfMirror,
          targetDocMirrors: [docMirror],
          syncReadableMirrors: true,
        ),
      );

      final createsAfter = fakeDrive.recordedRequests
          .where((r) => r.method == 'POST')
          .length;
      final patchesAfter = fakeDrive.recordedRequests
          .where((r) => r.method == 'PATCH')
          .length;

      expect(createsAfter, createsBefore);
      expect(patchesAfter - patchesBefore, 4); // .inklus, PDF, Doc, manifest

      expect(fakeDrive.filesByMime('application/x-inklus').length, 1);
      expect(fakeDrive.filesByMime('application/pdf').length, 1);
      expect(
        fakeDrive.filesByMime('application/vnd.google-apps.document').length,
        1,
      );
      expect(fakeDrive.filesByName('manifest.json').length, 1);

      final manifest2 = DriveManifest.fromJsonBytes(
        fakeDrive.filesByName('manifest.json').single.bytes,
      );
      expect(manifest2.notes[note.id]!.pdfFileId, pdf.id);
      expect(manifest2.notes[note.id]!.docFileIds['Research'], gdoc.id);
    });

    testWidgets(
        'encrypted sync uploads ONLY encrypted .inklus and emits ZERO PDF/Doc/manifest requests',
        (tester) async {
      final fakeDrive = _FakeDriveHttpClient();
      final sync = DriveSyncService.forTesting();

      final note = Note.newBlank(
        id: 'note_secret',
        title: 'Secret Note',
        tags: ['nlm:Private'],
      );
      final nbMeta = NotebookMeta(
        id: 'nb_secret',
        title: 'Vault',
        updatedAt: DateTime.utc(2026, 6, 3),
      );
      final pdfMirror = ReadableMirrorFile(
        fileName: 'Secret Note.pdf',
        bytes: Uint8List.fromList(utf8.encode('%PDF-1.4 dummy')),
        uploadMimeType: 'application/pdf',
        targetDriveMimeType: 'application/pdf',
        driveDescription: 'NotebookLM: Private',
        appProperties: const {
          'mirrorKind': 'note_pdf',
          'noteId': 'note_secret',
        },
      );
      final docMirror = NotebookLmMirrorBuilder.buildTargetGoogleDoc(
        targetName: 'Private',
        notes: const [],
      );

      await tester.runAsync(
        () => sync.backupNoteWithClient(
          fakeDrive,
          note,
          notebookId: nbMeta.id,
          notebookTitle: nbMeta.title,
          password: 'secret',
          notebookMeta: nbMeta,
          notePdfMirror: pdfMirror,
          targetDocMirrors: [docMirror],
          syncReadableMirrors: true,
        ),
      );

      expect(fakeDrive.filesByMime('application/x-inklus').length, 1);
      expect(fakeDrive.filesByMime('application/pdf'), isEmpty);
      expect(
        fakeDrive.filesByMime('application/vnd.google-apps.document'),
        isEmpty,
      );
      expect(fakeDrive.filesByName('manifest.json'), isEmpty);
      expect(
        fakeDrive.recordedRequests.where(
          (r) =>
              r.uri.toString().contains('note_pdf') ||
              r.uri.toString().contains('nlm_doc') ||
              r.uri.toString().contains('notebooklm') ||
              r.uri.toString().contains('manifest.json'),
        ),
        isEmpty,
      );
    });
  });

  group('Interrogate regressions & security invariants', () {
    test('Finding 1a: encrypted note plaintext does not leak into shared target Google Doc',
        () async {
      final dir = await Directory.systemTemp.createTemp('inklus_f1a_');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(baseDir: dir);
      final search = SearchService(storage: storage);
      final fakeDrive = _FakeDriveHttpClient();
      final sync = DriveSyncService.forTesting();

      final secretNote = Note(
        id: 'note_secret_shared',
        title: 'Secret Diary',
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 2),
        tags: ['nlm:SharedTarget'],
        pages: [
          Page(
            id: 'p1',
            name: '1',
            template: const PageTemplate(type: TemplateType.sheet),
            strokes: [sampleStroke()],
            images: [],
            textItems: [
              TextItem(id: 't1', x: 10, y: 10, width: 200, text: 'TOP SECRET CODE 9942'),
            ],
          ),
        ],
      );
      final publicNote = Note(
        id: 'note_public_shared',
        title: 'Public Meeting',
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 3),
        tags: ['nlm:SharedTarget'],
        pages: [
          Page(
            id: 'p1',
            name: '1',
            template: const PageTemplate(type: TemplateType.sheet),
            strokes: [],
            images: [],
            textItems: [
              TextItem(id: 't1', x: 10, y: 10, width: 200, text: 'Public agenda items'),
            ],
          ),
        ],
      );
      final nb = Notebook(
        id: 'nb_shared',
        title: 'Work',
        notes: [secretNote, publicNote],
      );
      await storage.saveNotebook(nb);
      await search.indexNote(nb.id, secretNote);
      await search.setHandwriting(
        secretNote.id,
        'p1',
        'Secret handwritten PIN 1234',
        inkHash: SearchService.inkFingerprint(secretNote.pages.first),
      );
      await search.indexNote(nb.id, publicNote);

      final meta = (await storage.loadIndex()).single;
      await sync.backupNoteWithClient(
        fakeDrive,
        secretNote,
        notebookId: meta.id,
        notebookTitle: meta.title,
        password: 'vault-password',
        notebookMeta: meta,
        syncReadableMirrors: true,
      );

      final docs = await NotebookLmMirrorBuilder.buildTargetDocsForTargets(
        targets: {'SharedTarget'},
        storage: storage,
        search: search,
      );
      final html = utf8.decode(docs.single.bytes);
      expect(html, contains('Public agenda items'));
      expect(html, isNot(contains('TOP SECRET CODE 9942')));
      expect(html, isNot(contains('Secret handwritten PIN 1234')));
      expect(html, isNot(contains('Secret Diary')));
    });

    test('Finding 1b: re-syncing previously unencrypted note with password scrubs Drive PDF and manifest entry',
        () async {
      final fakeDrive = _FakeDriveHttpClient();
      final sync = DriveSyncService.forTesting();
      final note = Note.newBlank(
        id: 'note_upgrade_enc',
        title: 'Sensitive Note',
        tags: ['nlm:Vault'],
      );
      final nbMeta = NotebookMeta(
        id: 'nb_vault',
        title: 'Vault',
        updatedAt: DateTime.utc(2026, 6, 3),
      );
      final pdfMirror = ReadableMirrorFile(
        fileName: 'Sensitive Note.pdf',
        bytes: Uint8List.fromList(utf8.encode('%PDF-1.4 plaintext')),
        uploadMimeType: 'application/pdf',
        targetDriveMimeType: 'application/pdf',
        driveDescription: 'NotebookLM: Vault',
        appProperties: const {
          'mirrorKind': 'note_pdf',
          'noteId': 'note_upgrade_enc',
        },
      );

      await sync.backupNoteWithClient(
        fakeDrive,
        note,
        notebookId: nbMeta.id,
        notebookTitle: nbMeta.title,
        notebookMeta: nbMeta,
        notePdfMirror: pdfMirror,
        syncReadableMirrors: true,
      );
      expect(fakeDrive.filesByMime('application/pdf'), hasLength(1));

      await sync.backupNoteWithClient(
        fakeDrive,
        note,
        notebookId: nbMeta.id,
        notebookTitle: nbMeta.title,
        password: 'new-password',
        notebookMeta: nbMeta,
        notePdfMirror: pdfMirror,
        syncReadableMirrors: true,
      );

      expect(fakeDrive.filesByMime('application/pdf'), isEmpty);
      final manifest = DriveManifest.fromJsonBytes(
        fakeDrive.filesByName('manifest.json').single.bytes,
      );
      expect(manifest.notes.containsKey(note.id), isFalse);
    });

    test('Finding 2: _updateManifest does not clobber a notebook folder titled manifest.json',
        () async {
      final fakeDrive = _FakeDriveHttpClient();
      final sync = DriveSyncService.forTesting();
      final note = Note.newBlank(id: 'note_mf_col', title: 'Entry');
      final nbMeta = NotebookMeta(
        id: 'nb_mf_col',
        title: 'manifest.json',
        updatedAt: DateTime.utc(2026, 6, 3),
      );

      await sync.backupNoteWithClient(
        fakeDrive,
        note,
        notebookId: nbMeta.id,
        notebookTitle: nbMeta.title,
        notebookMeta: nbMeta,
        syncReadableMirrors: true,
      );

      final folders = fakeDrive
          .filesByMime('application/vnd.google-apps.folder')
          .where((f) => f.appProperties['notebookId'] == nbMeta.id)
          .toList();
      expect(folders, hasLength(1));
      final manifests = fakeDrive
          .filesByMime('application/json')
          .where((f) => f.appProperties['mirrorKind'] == 'manifest')
          .toList();
      expect(manifests, hasLength(1));
      expect(manifests.single.id, isNot(folders.single.id));
    });

    test('Finding 3: concurrent backupNoteWithClient calls do not duplicate Docs/manifests or drop manifest entries',
        () async {
      final fakeDrive = _FakeDriveHttpClient(
        artificialDelay: const Duration(milliseconds: 5),
      );
      final sync = DriveSyncService.forTesting();
      final nbMeta = NotebookMeta(
        id: 'nb_conc',
        title: 'Concurrent',
        updatedAt: DateTime.utc(2026, 6, 3),
      );
      final n1 = Note.newBlank(id: 'n_conc_1', title: 'One', tags: ['nlm:Shared']);
      final n2 = Note.newBlank(id: 'n_conc_2', title: 'Two', tags: ['nlm:Shared']);
      final doc = NotebookLmMirrorBuilder.buildTargetGoogleDoc(
        targetName: 'Shared',
        notes: const [],
      );

      await Future.wait([
        sync.backupNoteWithClient(
          fakeDrive,
          n1,
          notebookId: nbMeta.id,
          notebookTitle: nbMeta.title,
          notebookMeta: nbMeta,
          targetDocMirrors: [doc],
          syncReadableMirrors: true,
        ),
        sync.backupNoteWithClient(
          fakeDrive,
          n2,
          notebookId: nbMeta.id,
          notebookTitle: nbMeta.title,
          notebookMeta: nbMeta,
          targetDocMirrors: [doc],
          syncReadableMirrors: true,
        ),
      ]);

      expect(
        fakeDrive.filesByMime('application/vnd.google-apps.document'),
        hasLength(1),
      );
      expect(fakeDrive.filesByName('manifest.json'), hasLength(1));
      final manifest = DriveManifest.fromJsonBytes(
        fakeDrive.filesByName('manifest.json').single.bytes,
      );
      expect(manifest.notes.keys, containsAll(['n_conc_1', 'n_conc_2']));
    });

    test('Finding 4: corrupt manifest.json on Drive is not overwritten with partial data',
        () async {
      final fakeDrive = _FakeDriveHttpClient();
      final sync = DriveSyncService.forTesting();
      final nbMeta = NotebookMeta(
        id: 'nb_corrupt',
        title: 'Corrupt',
        updatedAt: DateTime.utc(2026, 6, 3),
      );
      final n1 = Note.newBlank(id: 'n_corrupt_1', title: 'First');
      final n2 = Note.newBlank(id: 'n_corrupt_2', title: 'Second');

      await sync.backupNoteWithClient(
        fakeDrive,
        n1,
        notebookId: nbMeta.id,
        notebookTitle: nbMeta.title,
        notebookMeta: nbMeta,
        syncReadableMirrors: true,
      );
      final mf = fakeDrive.filesByName('manifest.json').single;
      final truncated = Uint8List.fromList(utf8.encode('{"version":1,"notes":{"n_corrupt_1":'));
      mf.bytes = truncated;

      await sync.backupNoteWithClient(
        fakeDrive,
        n2,
        notebookId: nbMeta.id,
        notebookTitle: nbMeta.title,
        notebookMeta: nbMeta,
        syncReadableMirrors: true,
      );

      expect(mf.bytes, truncated);
    });

    test('Finding 5: partial mirror sync preserves existing pdfFileId and docFileIds in manifest.json',
        () async {
      final fakeDrive = _FakeDriveHttpClient();
      final sync = DriveSyncService.forTesting();
      final nbMeta = NotebookMeta(
        id: 'nb_partial',
        title: 'Partial',
        updatedAt: DateTime.utc(2026, 6, 3),
      );
      final note = Note.newBlank(
        id: 'n_partial',
        title: 'Doc',
        tags: ['nlm:Alpha'],
      );
      final pdf = ReadableMirrorFile(
        fileName: 'Doc.pdf',
        bytes: Uint8List.fromList(utf8.encode('%PDF-1.4 ok')),
        uploadMimeType: 'application/pdf',
        targetDriveMimeType: 'application/pdf',
        driveDescription: 'NotebookLM: Alpha',
        appProperties: const {'mirrorKind': 'note_pdf', 'noteId': 'n_partial'},
      );
      final doc = NotebookLmMirrorBuilder.buildTargetGoogleDoc(
        targetName: 'Alpha',
        notes: const [],
      );

      await sync.backupNoteWithClient(
        fakeDrive,
        note,
        notebookId: nbMeta.id,
        notebookTitle: nbMeta.title,
        notebookMeta: nbMeta,
        notePdfMirror: pdf,
        targetDocMirrors: [doc],
        syncReadableMirrors: true,
      );
      final before = DriveManifest.fromJsonBytes(
        fakeDrive.filesByName('manifest.json').single.bytes,
      ).notes[note.id]!;
      expect(before.pdfFileId, isNotNull);
      expect(before.docFileIds['Alpha'], isNotNull);

      await sync.backupNoteWithClient(
        fakeDrive,
        note,
        notebookId: nbMeta.id,
        notebookTitle: nbMeta.title,
        notebookMeta: nbMeta,
        notePdfMirror: null,
        targetDocMirrors: const [],
        syncReadableMirrors: true,
      );
      final after = DriveManifest.fromJsonBytes(
        fakeDrive.filesByName('manifest.json').single.bytes,
      ).notes[note.id]!;
      expect(after.pdfFileId, before.pdfFileId);
      expect(after.pdfFileName, before.pdfFileName);
      expect(after.docFileIds['Alpha'], before.docFileIds['Alpha']);
    });

    test('Finding 9: ImportService.importBytes, duplicateNote, and duplicateNotebook preserve Note.tags',
        () async {
      final dir = await Directory.systemTemp.createTemp('inklus_f9_');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(baseDir: dir);

      final note = Note.newBlank(
        id: 'n_tags_orig',
        title: 'Tagged',
        tags: ['nlm:Research', 'urgent'],
      );
      final nb = Notebook(id: 'nb_tags_orig', title: 'Orig', notes: [note]);
      await storage.saveNotebook(nb);

      final dupNote = await storage.duplicateNote(nb.id, note.id);
      expect(dupNote.tags, ['nlm:Research', 'urgent']);

      final dupNb = await storage.duplicateNotebook(nb.id);
      expect(dupNb.notes.first.tags, ['nlm:Research', 'urgent']);

      final exported = await InklusFormat.exportNoteBytes(note);
      final res = await ImportService.importBytes(
        exported,
        storage: storage,
        extractTo: dir,
      );
      final importedNb = await storage.loadNotebook(res.notebookId!);
      expect(importedNb!.notes.single.tags, ['nlm:Research', 'urgent']);
    });

    test('Finding 10: erasing all ink strokes clears cached OCR handwriting from SearchService and Google Docs',
        () async {
      final dir = await Directory.systemTemp.createTemp('inklus_f10_');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(baseDir: dir);
      final search = SearchService(storage: storage);

      final note = Note(
        id: 'n_erase',
        title: 'Erasable',
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 1),
        tags: ['nlm:Clean'],
        pages: [
          Page(
            id: 'p1',
            name: '1',
            template: const PageTemplate(type: TemplateType.sheet),
            strokes: [sampleStroke()],
            images: [],
          ),
        ],
      );
      await storage.saveNotebook(Notebook(id: 'nb_erase', title: 'NB', notes: [note]));
      await search.indexNote('nb_erase', note);
      await search.setHandwriting(
        note.id,
        'p1',
        'CONFIDENTIAL ERASED TEXT',
        inkHash: SearchService.inkFingerprint(note.pages.first),
      );
      expect(await search.handwritingForNote(note.id), {'p1': 'CONFIDENTIAL ERASED TEXT'});

      note.pages.first.strokes.clear();
      await storage.saveNote('nb_erase', note);
      await search.indexNote('nb_erase', note);

      expect(await search.handwritingForNote(note.id), isEmpty);
      expect(search.search('CONFIDENTIAL'), isEmpty);
      final docs = await NotebookLmMirrorBuilder.buildTargetDocsForTargets(
        targets: {'Clean'},
        storage: storage,
        search: search,
      );
      expect(utf8.decode(docs.single.bytes), isNot(contains('CONFIDENTIAL ERASED TEXT')));
    });

    test('Finding 12: concurrent SearchService calls before load() completes do not wipe search_index.json',
        () async {
      final dir = await Directory.systemTemp.createTemp('inklus_f12_');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(baseDir: dir);

      final firstSearch = SearchService(storage: storage);
      final existing = Note(
        id: 'n_existing',
        title: 'Existing',
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 1),
        pages: [
          Page(
            id: 'p1',
            name: '1',
            template: const PageTemplate(type: TemplateType.sheet),
            strokes: [],
            images: [],
            textItems: [TextItem(id: 't1', x: 0, y: 0, width: 200, text: 'PERSISTED_TOKEN')],
          ),
        ],
      );
      await firstSearch.indexNote('nb1', existing);

      final freshSearch = SearchService(storage: storage);
      final second = Note.newBlank(id: 'n_second', title: 'Second');
      await Future.wait([
        freshSearch.load(),
        freshSearch.indexNote('nb1', second),
      ]);

      final reloadedSearch = SearchService(storage: storage);
      await reloadedSearch.load();
      expect(reloadedSearch.search('PERSISTED_TOKEN'), isNotEmpty);
    });

    test('Finding 13: inkFingerprint distinguishes interior stroke geometry and tool changes',
        () {
      final p1 = Page(
        id: 'p1',
        name: '1',
        template: const PageTemplate(type: TemplateType.sheet),
        images: [],
        strokes: [
          Stroke(
            id: 's1',
            points: [
              const StrokePoint(0, 0, 0.5),
              const StrokePoint(50, 10, 0.5),
              const StrokePoint(100, 0, 0.5),
            ],
            tool: ToolType.pen,
            colorValue: 0xFF000000,
            size: 4,
          ),
        ],
      );
      final p2 = Page(
        id: 'p1',
        name: '1',
        template: const PageTemplate(type: TemplateType.sheet),
        images: [],
        strokes: [
          Stroke(
            id: 's1',
            points: [
              const StrokePoint(0, 0, 0.5),
              const StrokePoint(50, 90, 0.5),
              const StrokePoint(100, 0, 0.5),
            ],
            tool: ToolType.pen,
            colorValue: 0xFF000000,
            size: 4,
          ),
        ],
      );
      final p3 = Page(
        id: 'p1',
        name: '1',
        template: const PageTemplate(type: TemplateType.sheet),
        images: [],
        strokes: [
          Stroke(
            id: 's1',
            points: [
              const StrokePoint(0, 0, 0.5),
              const StrokePoint(50, 10, 0.5),
              const StrokePoint(100, 0, 0.5),
            ],
            tool: ToolType.highlighter,
            colorValue: 0xFF000000,
            size: 4,
          ),
        ],
      );

      expect(SearchService.inkFingerprint(p1), isNot(SearchService.inkFingerprint(p2)));
      expect(SearchService.inkFingerprint(p1), isNot(SearchService.inkFingerprint(p3)));
    });

    test('Finding 6: buildTargetDocsForTargets includes sync-disabled notebook when explicitly requested (manual backup)',
        () async {
      final dir = await Directory.systemTemp.createTemp('inklus_f6_');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(baseDir: dir);
      final search = SearchService(storage: storage);

      final note = Note(
        id: 'n_manual',
        title: 'Manual Draft',
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 1),
        tags: ['nlm:Research'],
        pages: [
          Page(
            id: 'p1',
            name: '1',
            template: const PageTemplate(type: TemplateType.sheet),
            strokes: [],
            images: [],
            textItems: [
              TextItem(id: 't1', x: 0, y: 0, width: 200, text: 'Manual backup content'),
            ],
          ),
        ],
      );
      final nb = Notebook(id: 'nb_disabled', title: 'Offline', notes: [note]);
      await storage.saveNotebook(nb);
      await storage.setSyncEnabled(nb.id, false);
      await search.indexNote(nb.id, note);

      final defaultDocs = await NotebookLmMirrorBuilder.buildTargetDocsForTargets(
        targets: {'Research'},
        storage: storage,
        search: search,
      );
      expect(utf8.decode(defaultDocs.single.bytes), isNot(contains('Manual backup content')));

      final manualDocs = await NotebookLmMirrorBuilder.buildTargetDocsForTargets(
        targets: {'Research'},
        storage: storage,
        search: search,
        includeNotebookIds: {nb.id},
      );
      expect(utf8.decode(manualDocs.single.bytes), contains('Manual backup content'));
    });

    test('Finding 7: retagging nlm:<target> includes previous target in affectedTargets and removes note from old Doc',
        () async {
      final dir = await Directory.systemTemp.createTemp('inklus_f7_');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(baseDir: dir);
      final search = SearchService(storage: storage);

      final note = Note(
        id: 'n_retag',
        title: 'Moved Note',
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 2),
        tags: ['nlm:Chem'],
        pages: [
          Page(
            id: 'p1',
            name: '1',
            template: const PageTemplate(type: TemplateType.sheet),
            strokes: [],
            images: [],
            textItems: [
              TextItem(id: 't1', x: 0, y: 0, width: 200, text: 'Moved note content'),
            ],
          ),
        ],
      );
      final nb = Notebook(id: 'nb_sci', title: 'Science', notes: [note]);
      await storage.saveNotebook(nb);
      await search.indexNote(nb.id, note);

      final targets = NotebookLmRouting.affectedTargets(
        previousNoteTags: const ['nlm:Bio'],
        currentNoteTags: note.tags,
        notebookTags: const [],
        fallbackNotebookTitle: nb.title,
      );
      expect(targets, {'Bio', 'Chem'});

      final docs = await NotebookLmMirrorBuilder.buildTargetDocsForTargets(
        targets: targets,
        storage: storage,
        search: search,
      );
      final byTarget = {
        for (final d in docs) d.appProperties['nlmTarget']!: utf8.decode(d.bytes),
      };
      expect(byTarget['Bio'], isNot(contains('Moved note content')));
      expect(byTarget['Chem'], contains('Moved note content'));
    });

    test('Finding 11: setHandwriting with inkFingerprint marks page clean for pagesNeedingOcr',
        () async {
      final dir = await Directory.systemTemp.createTemp('inklus_f11_');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(baseDir: dir);
      final search = SearchService(storage: storage);

      final note = Note(
        id: 'n_ocr_hash',
        title: 'Ink',
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 1),
        pages: [
          Page(
            id: 'p1',
            name: '1',
            template: const PageTemplate(type: TemplateType.sheet),
            strokes: [sampleStroke()],
            images: [],
          ),
        ],
      );
      await search.indexNote('nb1', note);
      expect(await search.pagesNeedingOcr(note), hasLength(1));

      await search.setHandwriting(
        note.id,
        'p1',
        'Recognized text',
        inkHash: SearchService.inkFingerprint(note.pages.first),
      );
      expect(await search.pagesNeedingOcr(note), isEmpty);
    });

    test('DriveSyncService persists custom OAuth Web Client ID and resets to default',
        () async {
      SharedPreferences.setMockInitialValues({});
      final sync = DriveSyncService.forTesting();
      expect(await sync.loadCustomServerClientId(), isNull);
      expect(
        sync.effectiveServerClientId,
        DriveSyncService.defaultServerClientId,
      );

      const customId = '123456789-custom.apps.googleusercontent.com';
      await sync.setCustomServerClientId('  $customId  ');
      expect(sync.customServerClientId, customId);
      expect(sync.effectiveServerClientId, customId);

      final reloaded = DriveSyncService.forTesting();
      expect(await reloaded.loadCustomServerClientId(), customId);
      expect(reloaded.effectiveServerClientId, customId);

      await reloaded.setCustomServerClientId('   ');
      expect(reloaded.customServerClientId, isNull);
      expect(
        reloaded.effectiveServerClientId,
        DriveSyncService.defaultServerClientId,
      );
    });
  });
}

// ---------------------------------------------------------------------------
// Fake Google Drive v3 HTTP server for behavioral integration tests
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

class _RecordedRequest {
  const _RecordedRequest(this.method, this.uri);
  final String method;
  final Uri uri;
}

class _FakeDriveHttpClient extends http.BaseClient {
  _FakeDriveHttpClient({this.artificialDelay = Duration.zero});

  final Duration artificialDelay;
  final Map<String, _StoredDriveFile> _files = {};
  final List<_RecordedRequest> recordedRequests = [];
  int _nextId = 1;

  List<_StoredDriveFile> filesByMime(String mimeType) =>
      _files.values.where((f) => f.mimeType == mimeType).toList();

  List<_StoredDriveFile> filesByName(String name) =>
      _files.values.where((f) => f.name == name).toList();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    recordedRequests.add(_RecordedRequest(request.method, request.url));
    if (artificialDelay > Duration.zero) {
      await Future<void>.delayed(artificialDelay);
    }
    final bodyBytes = await request.finalize().toBytes();
    final path = request.url.path;

    // 0) Delete file: DELETE /drive/v3/files/<id>
    if (request.method == 'DELETE' && path.contains('/drive/v3/files/')) {
      final id = path.split('/').last;
      _files.remove(id);
      return _bytesResponse(204, Uint8List(0), 'text/plain');
    }

    // 1) List files: GET /drive/v3/files
    if (request.method == 'GET' && path.endsWith('/drive/v3/files')) {
      final q = request.url.queryParameters['q'] ?? '';
      final matched = _files.values.where((f) => _matchesQuery(f, q)).toList();
      return _jsonResponse({'files': matched.map((f) => f.toApiJson()).toList()});
    }

    // 2) Download media: GET /drive/v3/files/<id>?alt=media
    if (request.method == 'GET' && path.contains('/drive/v3/files/')) {
      final id = path.split('/').last;
      final file = _files[id];
      if (file == null) return _bytesResponse(404, Uint8List(0), 'text/plain');
      return _bytesResponse(
        200,
        file.bytes,
        file.uploadContentType ?? file.mimeType,
      );
    }

    // 3) Create file/folder: POST .../drive/v3/files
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

    // 4) Update file: PATCH .../drive/v3/files/<id>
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
      final addParents = request.url.queryParameters['addParents'];
      final removeParents = request.url.queryParameters['removeParents'];
      if (removeParents != null) {
        final toRemove = removeParents.split(',').toSet();
        existing.parents =
            existing.parents.where((p) => !toRemove.contains(p)).toList();
      }
      if (addParents != null) {
        for (final p in addParents.split(',')) {
          if (p.isNotEmpty && !existing.parents.contains(p)) {
            existing.parents.add(p);
          }
        }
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

    final mimeNotMatch = RegExp(r"mimeType != '([^']*)'").firstMatch(q);
    if (mimeNotMatch != null && file.mimeType == mimeNotMatch.group(1)) {
      return false;
    }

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
