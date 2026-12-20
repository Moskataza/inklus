// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../models/note.dart';
import '../models/page.dart';
import '../models/stroke.dart';
import 'file_utils.dart';
import 'storage_service.dart';

/// De dónde viene el texto que coincidió.
enum SearchSource { title, typed, handwriting }

/// Una coincidencia dentro de una nota.
class SearchMatch {
  const SearchMatch({
    required this.pageIndex,
    required this.pageId,
    required this.snippet,
    required this.source,
  });

  /// Página (0-based) o -1 si coincidió el título.
  final int pageIndex;
  final String? pageId;
  final String snippet;
  final SearchSource source;
}

/// Resultado: una nota con sus coincidencias.
class SearchResult {
  const SearchResult({
    required this.noteId,
    required this.notebookId,
    required this.noteTitle,
    required this.matches,
  });

  final String noteId;
  final String notebookId;
  final String noteTitle;
  final List<SearchMatch> matches;
}

/// Índice de búsqueda de contenido (offline, local).
///
/// Por cada nota guarda su título y, por página, el **texto tecleado**
/// (cajas de texto, se recalcula al indexar) y la **escritura reconocida**
/// (OCR/ML Kit, se conserva hasta que se vuelva a reconocer esa página).
///
/// La búsqueda ignora mayúsculas y acentos ("matematicas" encuentra
/// "Matemáticas"). Archivo: `<appSupport>/inklus/search_index.json`.
class SearchService {
  SearchService({StorageService? storage}) : _storage = storage ?? StorageService.instance;

  /// Instancia compartida (biblioteca y editor ven el mismo índice).
  static final SearchService instance = SearchService();

  static const _fileName = 'search_index.json';
  static const _version = 2;

  final StorageService _storage;
  final Map<String, _NoteIndex> _index = {};
  Future<void>? _loadFuture;

  Future<File> _file() async {
    final base = await _storage.baseDirectory();
    return File('${base.path}/$_fileName');
  }

  /// Carga el índice (una vez). Índices de versiones antiguas se descartan
  /// y se reconstruyen al abrir las notas.
  Future<void> load() => _loadFuture ??= _loadImpl();

  Future<void> _loadImpl() async {
    try {
      final f = await _file();
      if (!await f.exists()) return;
      final json = jsonDecode(await f.readAsString());
      if (json is! Map<String, dynamic> || json['v'] != _version) return;
      for (final e in (json['notes'] as Map<String, dynamic>).entries) {
        _index[e.key] = _NoteIndex.fromJson(e.value as Map<String, dynamic>);
      }
    } catch (e) {
      debugPrint('SearchService.load: $e');
    }
  }

  Future<void> _save() async {
    try {
      final path = (await _file()).path;
      final payload = {
        'v': _version,
        'notes': {for (final e in _index.entries) e.key: e.value.toJson()},
      };
      await Isolate.run(() => writeAtomic(File(path), jsonEncode(payload)));
    } catch (e) {
      debugPrint('SearchService._save: $e');
    }
  }

  /// (Re)indexa una nota. El texto tecleado se toma de la nota; la escritura
  /// reconocida previamente se conserva por página.
  Future<void> indexNote(String notebookId, Note note) async {
    await load();
    final previous = _index[note.id];
    _index[note.id] = _NoteIndex(
      noteId: note.id,
      notebookId: notebookId,
      title: note.title,
      pages: [
        // Documento, hoja o libro: un único "página" con todo su texto.
        if (!note.isInk)
          _PageIndex(pageId: 'body', typed: note.bodyText, handwriting: '')
        else
          for (final page in note.pages)
            () {
              final prev = previous?.pages
                  .where((p) => p.pageId == page.id)
                  .firstOrNull;
              final inkErased =
                  prev != null && prev.inkHash != 0 && inkFingerprint(page) == 0;
              return _PageIndex(
                pageId: page.id,
                typed: page.textItems
                    .map((t) => t.text)
                    .where((t) => t.isNotEmpty)
                    .join('\n'),
                handwriting: inkErased ? '' : (prev?.handwriting ?? ''),
                inkHash: inkErased ? 0 : (prev?.inkHash ?? 0),
              );
            }(),
      ],
    );
    await _save();
  }

  /// Guarda el texto reconocido de la escritura de una página.
  Future<void> setHandwriting(
    String noteId,
    String pageId,
    String text, {
    int? inkHash,
  }) async {
    await load();
    final note = _index[noteId];
    if (note == null) return;
    final i = note.pages.indexWhere((p) => p.pageId == pageId);
    if (i < 0) return;
    note.pages[i] = note.pages[i].copyWith(
      handwriting: text,
      inkHash: inkHash,
    );
    await _save();
  }

  /// Huella determinista de los trazos de tinta visibles de [page].
  /// Devuelve `0` si la página no tiene trazos de tinta visibles.
  static int inkFingerprint(Page page) {
    final visible = [
      for (final s in page.strokes)
        if (s.points.isNotEmpty &&
            s.tool != ToolType.eraser &&
            s.tool != ToolType.select &&
            s.tool != ToolType.lasso &&
            s.tool != ToolType.bucket &&
            s.tool != ToolType.text)
          s,
    ];
    if (visible.isEmpty) return 0;

    var hash = 0x811c9dc5;
    void mix(int value) {
      hash = ((hash ^ value) * 0x01000193) & 0x7fffffff;
    }

    mix(visible.length);
    for (final s in visible) {
      mix(s.tool.index);
      mix(s.points.length);
      for (final p in s.points) {
        mix((p.x * 10).round());
        mix((p.y * 10).round());
      }
    }
    return hash == 0 ? 1 : hash;
  }

  /// Texto de escritura reconocida en caché para cada página de [noteId].
  Future<Map<String, String>> handwritingForNote(String noteId) async {
    await load();
    final note = _index[noteId];
    if (note == null) return const {};
    return {
      for (final p in note.pages)
        if (p.handwriting.trim().isNotEmpty) p.pageId: p.handwriting,
    };
  }

  /// Páginas de tinta de [note] con trazos visibles cuya huella difiere de la
  /// guardada en caché (o que aún no tienen OCR).
  Future<List<Page>> pagesNeedingOcr(Note note) async {
    await load();
    if (!note.isInk) return const [];
    final cached = {
      for (final p in _index[note.id]?.pages ?? const <_PageIndex>[])
        p.pageId: p.inkHash,
    };
    return [
      for (final page in note.pages)
        if (inkFingerprint(page) case final fp when fp != 0 && cached[page.id] != fp)
          page,
    ];
  }

  Future<void> removeNote(String noteId) async {
    await load();
    if (_index.remove(noteId) != null) await _save();
  }

  /// Busca en todas las notas indexadas (o solo en [onlyNoteId]).
  List<SearchResult> search(String query, {String? onlyNoteId}) {
    final q = normalize(query.trim());
    if (q.isEmpty) return [];
    final results = <SearchResult>[];
    for (final note in _index.values) {
      if (onlyNoteId != null && note.noteId != onlyNoteId) continue;
      final matches = <SearchMatch>[];
      if (normalize(note.title).contains(q)) {
        matches.add(SearchMatch(
          pageIndex: -1,
          pageId: null,
          snippet: note.title,
          source: SearchSource.title,
        ));
      }
      for (var i = 0; i < note.pages.length; i++) {
        final page = note.pages[i];
        for (final (text, source) in [
          (page.typed, SearchSource.typed),
          (page.handwriting, SearchSource.handwriting),
        ]) {
          final snippet = _snippet(text, q);
          if (snippet != null) {
            matches.add(SearchMatch(
              pageIndex: i,
              pageId: page.pageId,
              snippet: snippet,
              source: source,
            ));
          }
        }
      }
      if (matches.isNotEmpty) {
        results.add(SearchResult(
          noteId: note.noteId,
          notebookId: note.notebookId,
          noteTitle: note.title,
          matches: matches,
        ));
      }
    }
    return results;
  }

  /// Minúsculas y sin acentos, para comparar.
  static String normalize(String s) {
    const from = 'áàäâãéèëêíìïîóòöôõúùüûñç';
    const to = 'aaaaaeeeeiiiiooooouuuunc';
    final lower = s.toLowerCase();
    final buf = StringBuffer();
    for (final ch in lower.split('')) {
      final i = from.indexOf(ch);
      buf.write(i >= 0 ? to[i] : ch);
    }
    return buf.toString();
  }

  /// Fragmento de ~70 caracteres alrededor de la coincidencia, o null.
  /// (La normalización no cambia la longitud, así que los índices valen.)
  static String? _snippet(String text, String normalizedQuery) {
    if (text.isEmpty) return null;
    final idx = normalize(text).indexOf(normalizedQuery);
    if (idx < 0) return null;
    final start = (idx - 30).clamp(0, text.length);
    final end = (idx + normalizedQuery.length + 30).clamp(0, text.length);
    return '${start > 0 ? '…' : ''}${text.substring(start, end).replaceAll('\n', ' ')}'
        '${end < text.length ? '…' : ''}';
  }

  int get indexedNotes => _index.length;
}

class _NoteIndex {
  _NoteIndex({
    required this.noteId,
    required this.notebookId,
    required this.title,
    required this.pages,
  });

  final String noteId;
  final String notebookId;
  final String title;
  final List<_PageIndex> pages;

  factory _NoteIndex.fromJson(Map<String, dynamic> j) => _NoteIndex(
        noteId: j['id'] as String,
        notebookId: j['nb'] as String? ?? '',
        title: j['title'] as String? ?? '',
        pages: (j['pages'] as List? ?? [])
            .map((p) => _PageIndex.fromJson(p as Map<String, dynamic>))
            .toList(),
      );

  Map<String, dynamic> toJson() => {
        'id': noteId,
        'nb': notebookId,
        'title': title,
        'pages': [for (final p in pages) p.toJson()],
      };
}

class _PageIndex {
  const _PageIndex({
    required this.pageId,
    required this.typed,
    required this.handwriting,
    this.inkHash = 0,
  });

  final String pageId;
  final String typed;
  final String handwriting;
  final int inkHash;

  _PageIndex copyWith({String? handwriting, int? inkHash}) => _PageIndex(
        pageId: pageId,
        typed: typed,
        handwriting: handwriting ?? this.handwriting,
        inkHash: inkHash ?? this.inkHash,
      );

  factory _PageIndex.fromJson(Map<String, dynamic> j) => _PageIndex(
        pageId: j['id'] as String? ?? '',
        typed: j['typed'] as String? ?? '',
        handwriting: j['ink'] as String? ?? '',
        inkHash: (j['inkHash'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'id': pageId,
        if (typed.isNotEmpty) 'typed': typed,
        if (handwriting.isNotEmpty) 'ink': handwriting,
        if (inkHash != 0) 'inkHash': inkHash,
      };
}
