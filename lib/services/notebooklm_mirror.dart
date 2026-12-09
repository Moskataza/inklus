// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../models/note.dart';
import 'export_service.dart';
import 'image_service.dart' show ExportImageResolver;
import 'search_service.dart';
import 'storage_service.dart';

/// Enrutamiento de notas hacia destinos de NotebookLM usando etiquetas `nlm:`.
class NotebookLmRouting {
  const NotebookLmRouting._();

  static const tagPrefix = 'nlm:';

  /// Resuelve los destinos de NotebookLM para una nota:
  /// 1. Etiquetas `nlm:<destino>` en [noteTags] (prioridad sobre el cuaderno).
  /// 2. Si no hay ninguna, etiquetas `nlm:<destino>` en [notebookTags].
  /// 3. Si tampoco hay, `[fallbackNotebookTitle]` (o `['Inklus']` si está vacío).
  static List<String> resolveTargets({
    required List<String> noteTags,
    required List<String> notebookTags,
    required String fallbackNotebookTitle,
  }) {
    final fromNote = _extractTargets(noteTags);
    if (fromNote.isNotEmpty) return fromNote;
    final fromNotebook = _extractTargets(notebookTags);
    if (fromNotebook.isNotEmpty) return fromNotebook;
    final fallback = fallbackNotebookTitle.trim();
    return [fallback.isNotEmpty ? fallback : 'Inklus'];
  }

  /// Combina y deduplica las etiquetas de la nota y del cuaderno preservando orden.
  static List<String> mergedTags(
    List<String> noteTags,
    List<String> notebookTags,
  ) {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in [...noteTags, ...notebookTags]) {
      final tag = raw.trim();
      if (tag.isNotEmpty && seen.add(tag)) out.add(tag);
    }
    return out;
  }

  /// Unión de destinos afectados cuando cambian las etiquetas `nlm:` de una
  /// nota (incluye destinos anteriores para sacar la nota de los Docs viejos).
  static Set<String> affectedTargets({
    required List<String> previousNoteTags,
    required List<String> currentNoteTags,
    required List<String> notebookTags,
    required String fallbackNotebookTitle,
  }) =>
      {
        ...resolveTargets(
          noteTags: previousNoteTags,
          notebookTags: notebookTags,
          fallbackNotebookTitle: fallbackNotebookTitle,
        ),
        ...resolveTargets(
          noteTags: currentNoteTags,
          notebookTags: notebookTags,
          fallbackNotebookTitle: fallbackNotebookTitle,
        ),
      };

  static List<String> _extractTargets(List<String> tags) {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in tags) {
      final trimmed = raw.trim();
      if (trimmed.length <= tagPrefix.length) continue;
      if (!trimmed.toLowerCase().startsWith(tagPrefix)) continue;
      final value = trimmed.substring(tagPrefix.length).trim();
      if (value.isNotEmpty && seen.add(value)) out.add(value);
    }
    return out;
  }
}

/// Archivo legible listo para subir/actualizar en Google Drive.
class ReadableMirrorFile {
  const ReadableMirrorFile({
    required this.fileName,
    required this.bytes,
    required this.uploadMimeType,
    required this.targetDriveMimeType,
    required this.driveDescription,
    required this.appProperties,
  });

  final String fileName;
  final Uint8List bytes;
  final String uploadMimeType;
  final String targetDriveMimeType;
  final String driveDescription;
  final Map<String, String> appProperties;
}

/// Resumen textual de una nota para componer el Google Doc de un destino.
class TargetNoteSummary {
  const TargetNoteSummary({
    required this.noteId,
    required this.noteTitle,
    required this.notebookId,
    required this.notebookTitle,
    required this.kind,
    required this.updatedAt,
    required this.tags,
    required this.targets,
    required this.bodyText,
    this.pdfFileName,
  });

  final String noteId;
  final String noteTitle;
  final String notebookId;
  final String notebookTitle;
  final NoteKind kind;
  final DateTime updatedAt;
  final List<String> tags;
  final List<String> targets;
  final String bodyText;
  final String? pdfFileName;
}

/// Entrada por nota en `Inklus/manifest.json`.
class DriveManifestEntry {
  const DriveManifestEntry({
    required this.noteId,
    required this.noteTitle,
    required this.noteKind,
    required this.notebookId,
    required this.notebookTitle,
    required this.tags,
    required this.notebookLmTargets,
    required this.updatedAt,
    this.pdfFileId,
    this.pdfFileName,
    this.docFileIds = const {},
  });

  final String noteId;
  final String noteTitle;
  final String noteKind;
  final String notebookId;
  final String notebookTitle;
  final List<String> tags;
  final List<String> notebookLmTargets;
  final DateTime updatedAt;
  final String? pdfFileId;
  final String? pdfFileName;
  final Map<String, String> docFileIds;

  factory DriveManifestEntry.fromJson(Map<String, dynamic> json) =>
      DriveManifestEntry(
        noteId: json['noteId'] as String? ?? '',
        noteTitle: json['noteTitle'] as String? ?? '',
        noteKind: json['noteKind'] as String? ?? NoteKind.ink.name,
        notebookId: json['notebookId'] as String? ?? '',
        notebookTitle: json['notebookTitle'] as String? ?? '',
        tags: [
          for (final t in json['tags'] as List? ?? const [])
            if (t is String) t,
        ],
        notebookLmTargets: [
          for (final t in json['notebookLmTargets'] as List? ?? const [])
            if (t is String) t,
        ],
        updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        pdfFileId: json['pdfFileId'] as String?,
        pdfFileName: json['pdfFileName'] as String?,
        docFileIds: {
          if (json['docFileIds'] is Map)
            for (final e in (json['docFileIds'] as Map).entries)
              if (e.key is String && e.value is String)
                e.key as String: e.value as String,
        },
      );

  Map<String, dynamic> toJson() => {
        'noteId': noteId,
        'noteTitle': noteTitle,
        'noteKind': noteKind,
        'notebookId': notebookId,
        'notebookTitle': notebookTitle,
        'tags': tags,
        'notebookLmTargets': notebookLmTargets,
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        if (pdfFileId != null) 'pdfFileId': pdfFileId,
        if (pdfFileName != null) 'pdfFileName': pdfFileName,
        'docFileIds': docFileIds,
      };
}

/// Manifiesto `Inklus/manifest.json` en Drive para mapear notas ↔ PDFs ↔ Docs.
class DriveManifest {
  const DriveManifest({
    this.version = currentVersion,
    required this.updatedAt,
    required this.notes,
  });

  static const currentVersion = 1;

  final int version;
  final DateTime updatedAt;
  final Map<String, DriveManifestEntry> notes;

  factory DriveManifest.empty({DateTime? now}) => DriveManifest(
        version: currentVersion,
        updatedAt: (now ?? DateTime.now()).toUtc(),
        notes: const {},
      );

  /// Devuelve un nuevo [DriveManifest] con [entry] fusionado (idempotente).
  /// Si [preservePdfIfNull] o [preserveDocsIfEmpty] son verdaderos, conserva
  /// los `fileId` previos cuando una sincronización parcial omite esos espejos.
  DriveManifest mergeEntry(
    DriveManifestEntry entry, {
    DateTime? now,
    bool preservePdfIfNull = false,
    bool preserveDocsIfEmpty = false,
  }) {
    final prev = notes[entry.noteId];
    final effectivePdfId =
        entry.pdfFileId ?? (preservePdfIfNull ? prev?.pdfFileId : null);
    final effectivePdfName =
        entry.pdfFileName ?? (preservePdfIfNull ? prev?.pdfFileName : null);
    final Map<String, String> effectiveDocIds;
    if (entry.docFileIds.isEmpty && preserveDocsIfEmpty && prev != null) {
      effectiveDocIds = Map<String, String>.from(prev.docFileIds);
    } else if (prev != null && entry.docFileIds.isNotEmpty) {
      final targetSet = entry.notebookLmTargets.toSet();
      effectiveDocIds = {
        for (final e in prev.docFileIds.entries)
          if (targetSet.contains(e.key)) e.key: e.value,
        ...entry.docFileIds,
      };
    } else {
      effectiveDocIds = entry.docFileIds;
    }

    final mergedEntry = DriveManifestEntry(
      noteId: entry.noteId,
      noteTitle: entry.noteTitle,
      noteKind: entry.noteKind,
      notebookId: entry.notebookId,
      notebookTitle: entry.notebookTitle,
      tags: entry.tags,
      notebookLmTargets: entry.notebookLmTargets,
      updatedAt: entry.updatedAt,
      pdfFileId: effectivePdfId,
      pdfFileName: effectivePdfName,
      docFileIds: effectiveDocIds,
    );
    return DriveManifest(
      version: currentVersion,
      updatedAt: (now ?? DateTime.now()).toUtc(),
      notes: {
        ...notes,
        entry.noteId: mergedEntry,
      },
    );
  }

  /// Devuelve un nuevo [DriveManifest] sin [noteId] (p. ej. al pasar a cifrado).
  DriveManifest removeEntry(String noteId, {DateTime? now}) {
    final next = Map<String, DriveManifestEntry>.from(notes)..remove(noteId);
    return DriveManifest(
      version: currentVersion,
      updatedAt: (now ?? DateTime.now()).toUtc(),
      notes: next,
    );
  }

  /// Parsea `manifest.json`; ante JSON corrupto o truncado devuelve `null`.
  static DriveManifest? tryFromJsonBytes(Uint8List bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) return null;
      final rawNotes = decoded['notes'];
      final parsedNotes = <String, DriveManifestEntry>{};
      if (rawNotes is Map) {
        for (final e in rawNotes.entries) {
          if (e.key is String && e.value is Map<String, dynamic>) {
            final entry =
                DriveManifestEntry.fromJson(e.value as Map<String, dynamic>);
            parsedNotes[e.key as String] = entry;
          }
        }
      }
      return DriveManifest(
        version: (decoded['version'] as num?)?.toInt() ?? currentVersion,
        updatedAt: DateTime.tryParse(decoded['updatedAt'] as String? ?? '') ??
            DateTime.now().toUtc(),
        notes: parsedNotes,
      );
    } catch (_) {
      return null;
    }
  }

  /// Parsea `manifest.json`; ante JSON corrupto devuelve un manifiesto vacío.
  static DriveManifest fromJsonBytes(Uint8List bytes) =>
      tryFromJsonBytes(bytes) ?? DriveManifest.empty();

  Uint8List toJsonBytes() => Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'version': version,
            'updatedAt': updatedAt.toUtc().toIso8601String(),
            'notes': {
              for (final e in notes.entries) e.key: e.value.toJson(),
            },
          }),
        ),
      );
}

/// Constructor de espejos legibles para Google Drive / NotebookLM.
abstract final class NotebookLmMirrorBuilder {
  static const pdfMimeType = 'application/pdf';
  static const htmlMimeType = 'text/html';
  static const googleDocMimeType = 'application/vnd.google-apps.document';

  /// Notas respaldadas con cifrado: nunca deben incluirse en Google Docs
  /// legibles de NotebookLM (ni siquiera cuando una nota vecina sincroniza).
  static final Set<String> _encryptedNoteIds = {};

  static void markNoteEncrypted(String noteId, bool encrypted) {
    if (encrypted) {
      _encryptedNoteIds.add(noteId);
    } else {
      _encryptedNoteIds.remove(noteId);
    }
  }

  static bool isNoteEncrypted(String noteId) =>
      _encryptedNoteIds.contains(noteId);

  /// Limpia un nombre de archivo para Drive.
  static String cleanFileName(String raw, {required String fallback}) {
    final cleaned = raw
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return fallback;
    return cleaned.length > 80 ? cleaned.substring(0, 80).trim() : cleaned;
  }

  /// Descripción legible en Drive con metadatos para búsqueda y NotebookLM.
  static String buildDriveDescription({
    required String notebookTitle,
    required List<String> targets,
    required List<String> tags,
    required String noteId,
    required DateTime updatedAt,
  }) {
    final lines = <String>[
      'Notebook: $notebookTitle',
      'NotebookLM: ${targets.join(', ')}',
      if (tags.isNotEmpty) 'Tags: ${tags.join(', ')}',
      'NoteID: $noteId',
      'Updated: ${updatedAt.toUtc().toIso8601String()}',
    ];
    return lines.join('\n');
  }

  /// Renderiza el PDF legible de una nota de tinta. Devuelve `null` para notas
  /// que no son de tinta.
  static Future<ReadableMirrorFile?> buildNotePdf(
    Note note, {
    required NotebookMeta notebook,
    required Map<String, ui.Image> imageCache,
    ExportImageResolver? imagesFor,
  }) async {
    if (!note.isInk) return null;
    final pdfBytes = await ExportService.renderNotebookPdf(
      note,
      imageCache: imageCache,
      imagesFor: imagesFor,
    );
    final targets = NotebookLmRouting.resolveTargets(
      noteTags: note.tags,
      notebookTags: notebook.tags,
      fallbackNotebookTitle: notebook.title,
    );
    final tags = NotebookLmRouting.mergedTags(note.tags, notebook.tags);
    final fileName = '${cleanFileName(note.title, fallback: 'Nota')}.pdf';
    return ReadableMirrorFile(
      fileName: fileName,
      bytes: pdfBytes,
      uploadMimeType: pdfMimeType,
      targetDriveMimeType: pdfMimeType,
      driveDescription: buildDriveDescription(
        notebookTitle: notebook.title,
        targets: targets,
        tags: tags,
        noteId: note.id,
        updatedAt: note.updatedAt,
      ),
      appProperties: {
        'mirrorKind': 'note_pdf',
        'noteId': note.id,
        'notebookId': notebook.id,
      },
    );
  }

  /// Genera el documento HTML5 para un destino de NotebookLM (ordenado por
  /// `updatedAt` descendente).
  static String buildTargetDocHtml({
    required String targetName,
    required List<TargetNoteSummary> notes,
  }) {
    final sorted = [...notes]
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final escapedTarget = _escapeHtml(targetName);
    final buf = StringBuffer()
      ..writeln('<!DOCTYPE html>')
      ..writeln('<html>')
      ..writeln('<head>')
      ..writeln('<meta charset="utf-8">')
      ..writeln('<title>$escapedTarget</title>')
      ..writeln('</head>')
      ..writeln('<body>')
      ..writeln('<h1>$escapedTarget</h1>');

    for (final note in sorted) {
      buf
        ..writeln('<section>')
        ..writeln('<h2>${_escapeHtml(note.noteTitle)}</h2>')
        ..writeln(
          '<p><strong>Notebook:</strong> ${_escapeHtml(note.notebookTitle)} '
          '| <strong>Updated:</strong> ${_escapeHtml(note.updatedAt.toUtc().toIso8601String())}</p>',
        );
      if (note.tags.isNotEmpty) {
        buf.writeln(
          '<p><strong>Tags:</strong> ${_escapeHtml(note.tags.join(', '))}</p>',
        );
      }
      if (note.pdfFileName != null && note.pdfFileName!.isNotEmpty) {
        buf.writeln(
          '<p><strong>PDF:</strong> ${_escapeHtml(note.pdfFileName!)}</p>',
        );
      }
      final body = note.bodyText.trim();
      if (body.isNotEmpty) {
        for (final paragraph in body.split(RegExp(r'\n\s*\n'))) {
          final text = paragraph.trim();
          if (text.isEmpty) continue;
          final htmlLines =
              text.split('\n').map(_escapeHtml).join('<br>');
          buf.writeln('<p>$htmlLines</p>');
        }
      }
      buf.writeln('</section>');
    }

    buf
      ..writeln('</body>')
      ..writeln('</html>');
    return buf.toString();
  }

  /// Construye el [ReadableMirrorFile] para subir/actualizar un Google Doc
  /// nativo en Drive a partir de HTML.
  static ReadableMirrorFile buildTargetGoogleDoc({
    required String targetName,
    required List<TargetNoteSummary> notes,
  }) {
    final html = buildTargetDocHtml(targetName: targetName, notes: notes);
    return ReadableMirrorFile(
      fileName: cleanFileName(targetName, fallback: 'Inklus'),
      bytes: Uint8List.fromList(utf8.encode(html)),
      uploadMimeType: htmlMimeType,
      targetDriveMimeType: googleDocMimeType,
      driveDescription:
          'NotebookLM: $targetName (${notes.length} ${notes.length == 1 ? 'note' : 'notes'})',
      appProperties: {
        'mirrorKind': 'nlm_doc',
        'nlmTarget': targetName,
      },
    );
  }

  /// Reconstruye los Google Docs espejo para todos los [targets] afectados
  /// leyendo las notas locales y el texto OCR en caché.
  static Future<List<ReadableMirrorFile>> buildTargetDocsForTargets({
    required Set<String> targets,
    required StorageService storage,
    required SearchService search,
    Set<String> includeNotebookIds = const {},
    Set<String> excludeNoteIds = const {},
  }) async {
    if (targets.isEmpty) return const [];

    final byTarget = <String, List<TargetNoteSummary>>{
      for (final t in targets) t: <TargetNoteSummary>[],
    };

    final metas = await storage.loadIndex();
    for (final meta in metas) {
      if (!meta.isSyncEnabled && !includeNotebookIds.contains(meta.id)) {
        continue;
      }
      final nb = await storage.loadNotebook(meta.id);
      if (nb == null) continue;
      for (final note in nb.notes) {
        if (excludeNoteIds.contains(note.id) || isNoteEncrypted(note.id)) {
          continue;
        }
        final noteTargets = NotebookLmRouting.resolveTargets(
          noteTags: note.tags,
          notebookTags: meta.tags,
          fallbackNotebookTitle: meta.title,
        );
        final matching = [
          for (final t in noteTargets)
            if (byTarget.containsKey(t)) t,
        ];
        if (matching.isEmpty) continue;

        final bodyText = await _extractBodyText(note, search);
        final summary = TargetNoteSummary(
          noteId: note.id,
          noteTitle: note.title,
          notebookId: meta.id,
          notebookTitle: meta.title,
          kind: note.kind,
          updatedAt: note.updatedAt,
          tags: NotebookLmRouting.mergedTags(note.tags, meta.tags),
          targets: noteTargets,
          bodyText: bodyText,
          pdfFileName: note.isInk
              ? '${cleanFileName(note.title, fallback: 'Nota')}.pdf'
              : null,
        );
        for (final t in matching) {
          byTarget[t]!.add(summary);
        }
      }
    }

    return [
      for (final t in targets)
        buildTargetGoogleDoc(
          targetName: t,
          notes: byTarget[t] ?? const [],
        ),
    ];
  }

  static Future<String> _extractBodyText(Note note, SearchService search) async {
    if (!note.isInk) return note.bodyText;
    final handwriting = await search.handwritingForNote(note.id);
    final chunks = <String>[];
    for (final page in note.pages) {
      final typed = page.textItems
          .map((t) => t.text.trim())
          .where((t) => t.isNotEmpty)
          .join('\n');
      final ocr = (handwriting[page.id] ?? '').trim();
      final pageParts = [
        if (typed.isNotEmpty) typed,
        if (ocr.isNotEmpty) ocr,
      ];
      if (pageParts.isNotEmpty) {
        chunks.add(pageParts.join('\n'));
      }
    }
    return chunks.join('\n\n');
  }

  static String _escapeHtml(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}
