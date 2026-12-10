// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../logic/gemini_nlp.dart';
import 'file_utils.dart';
import 'storage_service.dart';

/// Per-page OCR emphasis metadata persisted in `gemini_page_meta.json`.
class GeminiPageMeta {
  final String noteId;
  final String pageId;
  final List<String> headings;
  final List<String> highlightedLines;
  final bool hasDiagram;
  final String inkHash;

  const GeminiPageMeta({
    required this.noteId,
    required this.pageId,
    this.headings = const [],
    this.highlightedLines = const [],
    this.hasDiagram = false,
    this.inkHash = '',
  });

  factory GeminiPageMeta.fromJson(Map<String, dynamic> json) => GeminiPageMeta(
        noteId: json['noteId'] as String? ?? '',
        pageId: json['pageId'] as String? ?? '',
        headings: (json['headings'] as List? ?? const [])
            .whereType<String>()
            .toList(growable: false),
        highlightedLines: (json['highlightedLines'] as List? ?? const [])
            .whereType<String>()
            .toList(growable: false),
        hasDiagram: json['hasDiagram'] as bool? ?? false,
        inkHash: json['inkHash'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
        'noteId': noteId,
        'pageId': pageId,
        'headings': headings,
        'highlightedLines': highlightedLines,
        'hasDiagram': hasDiagram,
        'inkHash': inkHash,
      };
}

/// Local persistence store for the Gemini/NotebookLM topic hierarchy, per-page
/// OCR emphasis metadata, and rendered page PNG cache keyed by `inkHash`.
class GeminiIndexStore {
  static const String _hierarchyFileName = 'gemini_hierarchy.json';
  static const String _pageMetaFileName = 'gemini_page_meta.json';
  static const String _pageCacheDirName = 'gemini_page_cache';

  static final GeminiIndexStore instance = GeminiIndexStore._();

  final Directory? overrideDir;
  final SerialQueue _hierarchyQueue = SerialQueue();
  final SerialQueue _pageMetaQueue = SerialQueue();
  final SerialQueue _cacheQueue = SerialQueue();

  GeminiIndexStore._() : overrideDir = null;

  /// Injectable constructor for unit tests.
  GeminiIndexStore({this.overrideDir});

  Future<Directory> _baseDir() async {
    if (overrideDir != null) return overrideDir!;
    return StorageService.instance.baseDirectory();
  }

  Future<File> _hierarchyFile() async {
    final base = await _baseDir();
    return File('${base.path}/$_hierarchyFileName');
  }

  Future<File> _pageMetaFile() async {
    final base = await _baseDir();
    return File('${base.path}/$_pageMetaFileName');
  }

  Future<Directory> _pageCacheDir() async {
    final base = await _baseDir();
    final dir = Directory('${base.path}/$_pageCacheDirName');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  // ---------------------------------------------------------------------------
  // Topic hierarchy config (`gemini_hierarchy.json`)
  // ---------------------------------------------------------------------------

  Future<GeminiHierarchyConfig> loadHierarchyConfig() =>
      _hierarchyQueue.run(() async {
        final file = await _hierarchyFile();
        if (!await file.exists()) return const GeminiHierarchyConfig();
        try {
          final raw = await file.readAsString();
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            return GeminiHierarchyConfig.fromJson(decoded);
          }
        } catch (_) {
          // Corrupted or unreadable file falls back to empty config.
        }
        return const GeminiHierarchyConfig();
      });

  Future<void> saveHierarchyConfig(GeminiHierarchyConfig config) =>
      _hierarchyQueue.run(() async {
        final file = await _hierarchyFile();
        await writeJsonAtomic(file, config.toJson());
      });

  // ---------------------------------------------------------------------------
  // Per-page OCR emphasis metadata (`gemini_page_meta.json`)
  // ---------------------------------------------------------------------------

  static String _metaKey(String noteId, String pageId) => '$noteId::$pageId';

  Future<Map<String, GeminiPageMeta>> _readAllPageMetaUnlocked() async {
    final file = await _pageMetaFile();
    if (!await file.exists()) return {};
    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return {};
      final result = <String, GeminiPageMeta>{};
      for (final entry in decoded.entries) {
        if (entry.value is Map<String, dynamic>) {
          result[entry.key] =
              GeminiPageMeta.fromJson(entry.value as Map<String, dynamic>);
        }
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  Future<Map<String, GeminiPageMeta>> loadAllPageMeta() =>
      _pageMetaQueue.run(_readAllPageMetaUnlocked);

  Future<GeminiPageMeta?> loadPageMeta(String noteId, String pageId) =>
      _pageMetaQueue.run(() async {
        final all = await _readAllPageMetaUnlocked();
        return all[_metaKey(noteId, pageId)];
      });

  Future<List<GeminiPageMeta>> loadNotePageMeta(String noteId) =>
      _pageMetaQueue.run(() async {
        final all = await _readAllPageMetaUnlocked();
        return all.values
            .where((m) => m.noteId == noteId)
            .toList(growable: false);
      });

  Future<void> savePageMeta(GeminiPageMeta meta) =>
      _pageMetaQueue.run(() async {
        final all = await _readAllPageMetaUnlocked();
        all[_metaKey(meta.noteId, meta.pageId)] = meta;
        final file = await _pageMetaFile();
        final encoded = <String, dynamic>{
          for (final entry in all.entries) entry.key: entry.value.toJson(),
        };
        await writeJsonAtomic(file, encoded);
      });

  Future<void> deleteNotePageMeta(String noteId) =>
      _pageMetaQueue.run(() async {
        final all = await _readAllPageMetaUnlocked();
        final before = all.length;
        all.removeWhere((_, meta) => meta.noteId == noteId);
        if (all.length == before) return;
        final file = await _pageMetaFile();
        final encoded = <String, dynamic>{
          for (final entry in all.entries) entry.key: entry.value.toJson(),
        };
        await writeJsonAtomic(file, encoded);
      });

  // ---------------------------------------------------------------------------
  // Per-page rendered PNG cache (`gemini_page_cache/<note>_<page>_<hash>.png`)
  // ---------------------------------------------------------------------------

  static final RegExp _unsafeFilePartRe = RegExp(r'[^A-Za-z0-9-]');

  static String _sanitizePart(String raw) {
    final cleaned = raw.replaceAll(_unsafeFilePartRe, '-');
    return cleaned.isEmpty ? 'empty' : cleaned;
  }

  static String _pageCachePrefix(String noteId, String pageId) =>
      '${_sanitizePart(noteId)}_${_sanitizePart(pageId)}_';

  static String _pageCacheFileName(
    String noteId,
    String pageId,
    String inkHash,
  ) =>
      '${_pageCachePrefix(noteId, pageId)}${_sanitizePart(inkHash)}.png';

  /// Reads the cached PNG bytes for `(noteId, pageId, inkHash)`, or returns
  /// `null` on a cache miss.
  Future<Uint8List?> readCachedPagePng(
    String noteId,
    String pageId,
    String inkHash,
  ) =>
      _cacheQueue.run(() async {
        final dir = await _pageCacheDir();
        final file = File(
          '${dir.path}/${_pageCacheFileName(noteId, pageId, inkHash)}',
        );
        if (!await file.exists()) return null;
        try {
          return await file.readAsBytes();
        } catch (_) {
          return null;
        }
      });

  /// Writes PNG bytes atomically for `(noteId, pageId, inkHash)` and deletes
  /// any stale cached PNGs for the same `(noteId, pageId)` with older hashes.
  Future<File> writeCachedPagePng(
    String noteId,
    String pageId,
    String inkHash,
    List<int> pngBytes,
  ) =>
      _cacheQueue.run(() async {
        final dir = await _pageCacheDir();
        final prefix = _pageCachePrefix(noteId, pageId);
        final targetName = _pageCacheFileName(noteId, pageId, inkHash);
        final targetFile = File('${dir.path}/$targetName');

        await writeAtomic(targetFile, pngBytes);

        // Clean up stale hashes for the same (noteId, pageId).
        await for (final entity in dir.list()) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.last;
          if (name.startsWith(prefix) &&
              name.endsWith('.png') &&
              name != targetName) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }

        return targetFile;
      });

  /// Deletes all cached page PNGs belonging to [noteId].
  Future<void> clearNotePageCache(String noteId) => _cacheQueue.run(() async {
        final dir = await _pageCacheDir();
        final notePrefix = '${_sanitizePart(noteId)}_';
        await for (final entity in dir.list()) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.last;
          if (name.startsWith(notePrefix) && name.endsWith('.png')) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      });

  /// Deletes the entire rendered page PNG cache directory contents.
  Future<void> clearAllPageCache() => _cacheQueue.run(() async {
        final dir = await _pageCacheDir();
        await for (final entity in dir.list()) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      });
}
