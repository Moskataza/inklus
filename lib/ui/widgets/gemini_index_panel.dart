// SPDX-License-Identifier: GPL-3.0-or-later
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../logic/gemini_nlp.dart';
import '../../models/note.dart';
import '../../models/notebook.dart';
import '../../services/gemini_index_store.dart';
import '../../services/search_service.dart';
import '../../services/storage_service.dart';
import '../theme/inklus_colors.dart';
import '../theme/tokens.dart';

/// Active tab inside the right-docked Gemini Index panel.
enum GeminiIndexTab { byNotebook, byTopic }

/// Typed drag payload for interactive hierarchy & classification editing.
sealed class _DragPayload {
  const _DragPayload();
}

final class _TopicDrag extends _DragPayload {
  const _TopicDrag(this.topicId);
  final String topicId;
}

final class _NoteDrag extends _DragPayload {
  const _NoteDrag({
    required this.notebookId,
    required this.noteId,
    required this.title,
  });

  final String notebookId;
  final String noteId;
  final String title;
}

/// Loaded notebook paired with its index metadata for display.
class GeminiLoadedNotebook {
  const GeminiLoadedNotebook({
    required this.meta,
    required this.notebook,
    required this.totalPages,
  });

  final NotebookMeta meta;
  final Notebook notebook;
  final int totalPages;

  String get volumeLabel {
    if (totalPages > 60) {
      final vols = (totalPages / 60).ceil();
      return '$totalPages页 · 分$vols卷 (超60页自动分卷)';
    }
    return '$totalPages页 · 1卷';
  }
}

/// Pre-loaded data snapshot for [GeminiIndexPanel].
class GeminiPanelSnapshot {
  const GeminiPanelSnapshot({
    required this.notebooks,
    required this.signals,
    required this.config,
    required this.classification,
  });

  final List<GeminiLoadedNotebook> notebooks;
  final List<NoteTextSignal> signals;
  final GeminiHierarchyConfig config;
  final CorpusClassification classification;
}

/// Right-docked (or bottom-sheet) Gemini Index & Classification panel.
///
/// Faithfully implements the calm native Light/Dark `ColorScheme` & `InklusColors`
/// design with `按笔记本` and `按专题` views and persisted drag-and-drop
/// hierarchy editing via [GeminiIndexStore].
class GeminiIndexPanel extends StatefulWidget {
  const GeminiIndexPanel({
    super.key,
    this.storage,
    this.search,
    this.store,
    this.onRebuildMirror,
    this.onClose,
    this.isSyncSignedIn = false,
    this.initialTab = GeminiIndexTab.byNotebook,
    this.initialSnapshot,
  });

  final StorageService? storage;
  final SearchService? search;
  final GeminiIndexStore? store;
  final Future<void> Function()? onRebuildMirror;
  final VoidCallback? onClose;
  final bool isSyncSignedIn;
  final GeminiIndexTab initialTab;

  /// Optional pre-loaded snapshot (used in widget tests to perform disk I/O
  /// cleanly inside `runAsync` before pumping widgets).
  @visibleForTesting
  final GeminiPanelSnapshot? initialSnapshot;

  /// Loads notebooks, cached OCR, page emphasis metadata, and hierarchy config
  /// from disk into a [GeminiPanelSnapshot].
  static Future<GeminiPanelSnapshot> loadSnapshot({
    required StorageService storage,
    required SearchService search,
    required GeminiIndexStore store,
  }) async {
    final metas = await storage.loadIndex();
    final config = await store.loadHierarchyConfig();
    final allPageMeta = await store.loadAllPageMeta();

    final loadedNotebooks = <GeminiLoadedNotebook>[];
    final signals = <NoteTextSignal>[];

    for (final meta in metas) {
      Notebook? nb;
      try {
        nb = await storage.loadNotebook(meta.id);
      } catch (e) {
        debugPrint('GeminiIndexPanel.loadSnapshot: skip ${meta.id}: $e');
        continue;
      }
      if (nb == null) continue;

      var notebookPages = 0;
      for (final note in nb.notes) {
        notebookPages += note.pages.length;

        Map<String, String> ocrByPage = const {};
        try {
          ocrByPage = await search.handwritingForNote(note.id);
        } catch (e) {
          debugPrint('GeminiIndexPanel.loadSnapshot: ocr ${note.id}: $e');
        }
        final ocrParts = <String>[];
        final seenPageIds = <String>{};
        for (final page in note.pages) {
          seenPageIds.add(page.id);
          final text = ocrByPage[page.id];
          if (text != null && text.trim().isNotEmpty) {
            ocrParts.add(text.trim());
          }
        }
        for (final entry in ocrByPage.entries) {
          if (!seenPageIds.contains(entry.key) &&
              entry.value.trim().isNotEmpty) {
            ocrParts.add(entry.value.trim());
          }
        }

        final typedText = !note.isInk
            ? note.bodyText
            : [
                for (final page in note.pages)
                  for (final item in page.textItems)
                    if (item.text.trim().isNotEmpty) item.text.trim(),
              ].join('\n');

        final headings = <String>[];
        final highlightedLines = <String>[];
        final diagramPages = <int>[];

        for (var i = 0; i < note.pages.length; i++) {
          final page = note.pages[i];
          final pageMeta = allPageMeta['${note.id}::${page.id}'];
          if (pageMeta != null) {
            headings.addAll(pageMeta.headings);
            highlightedLines.addAll(pageMeta.highlightedLines);
          }
          if ((pageMeta?.hasDiagram ?? false) || page.images.isNotEmpty) {
            diagramPages.add(i + 1);
          }
        }

        signals.add(
          NoteTextSignal(
            noteId: note.id,
            noteTitle: note.title,
            notebookId: nb.id,
            notebookTitle: nb.title,
            updatedAt: note.updatedAt,
            pageCount: note.pages.length,
            manualTags: [...nb.tags, ...note.tags],
            typedText: typedText,
            ocrText: ocrParts.join('\n'),
            headings: headings,
            highlightedLines: highlightedLines,
            diagramPages: diagramPages,
          ),
        );
      }

      loadedNotebooks.add(
        GeminiLoadedNotebook(
          meta: meta,
          notebook: nb,
          totalPages: notebookPages,
        ),
      );
    }

    final classification = GeminiNlpEngine.analyzeCorpus(
      signals,
      config: config,
    );

    return GeminiPanelSnapshot(
      notebooks: loadedNotebooks,
      signals: signals,
      config: config,
      classification: classification,
    );
  }

  @override
  State<GeminiIndexPanel> createState() => GeminiIndexPanelState();
}

class GeminiIndexPanelState extends State<GeminiIndexPanel> {
  static const String _indexPath = 'inklus_kataza/Gemini/00_INDEX';

  StorageService get _storage => widget.storage ?? StorageService.instance;
  SearchService get _search => widget.search ?? SearchService.instance;
  GeminiIndexStore get _store => widget.store ?? GeminiIndexStore.instance;

  late GeminiIndexTab _activeTab = widget.initialTab;
  bool _loading = true;
  bool _rebuilding = false;
  String _syncSubtitle = 'inklus_kataza/Gemini/ · 全量自动同步';

  List<GeminiLoadedNotebook> _notebooks = const [];
  List<NoteTextSignal> _signals = const [];
  Map<String, NoteTextSignal> _signalByNoteId = const {};
  GeminiHierarchyConfig _config = const GeminiHierarchyConfig();
  CorpusClassification _classification = const CorpusClassification(
    insightsByNoteId: {},
    topics: [],
  );

  final Set<String> _expandedNotebooks = {};

  void _applySnapshot(GeminiPanelSnapshot snapshot) {
    _notebooks = snapshot.notebooks;
    _signals = snapshot.signals;
    _signalByNoteId = {for (final s in snapshot.signals) s.noteId: s};
    _config = snapshot.config;
    _classification = snapshot.classification;
    _loading = false;
    if (_expandedNotebooks.isEmpty && snapshot.notebooks.isNotEmpty) {
      _expandedNotebooks.add(snapshot.notebooks.first.notebook.id);
    }
  }

  @override
  void initState() {
    super.initState();
    final preloaded = widget.initialSnapshot;
    if (preloaded != null) {
      _applySnapshot(preloaded);
    } else {
      _loadData();
    }
  }

  /// Reloads notebooks, cached OCR, page emphasis metadata, and hierarchy
  /// config from disk.
  Future<void> reload() => _loadData();

  Future<void> _loadData() async {
    try {
      final snapshot = await GeminiIndexPanel.loadSnapshot(
        storage: _storage,
        search: _search,
        store: _store,
      );
      if (!mounted) return;
      setState(() => _applySnapshot(snapshot));
    } catch (e, st) {
      debugPrint('GeminiIndexPanel._loadData: $e\n$st');
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _applyConfig(
    GeminiHierarchyConfig next, {
    required String subtitle,
    String? feedback,
  }) async {
    final recomputed = GeminiNlpEngine.analyzeCorpus(_signals, config: next);
    setState(() {
      _config = next;
      _classification = recomputed;
      _syncSubtitle = subtitle;
    });
    await _store.saveHierarchyConfig(next);
    if (mounted && feedback != null) {
      _showFeedback(feedback);
    }
  }

  String _topicDisplayName(TopicNode topic) =>
      topic.isManual ? 'topic:${topic.name}' : 'NLP:${topic.name}';

  bool _isSelfOrDescendant(String ancestorId, String candidateId) {
    if (ancestorId == candidateId) return true;
    final topics = _classification.topics;
    String? cur = topics
        .where((t) => t.id == candidateId)
        .map((t) => t.parentId)
        .firstOrNull;
    final visited = <String>{candidateId};
    while (cur != null) {
      if (cur == ancestorId) return true;
      if (!visited.add(cur)) break;
      cur = topics
          .where((t) => t.id == cur)
          .map((t) => t.parentId)
          .firstOrNull;
    }
    return false;
  }

  bool _canNestTopic(String draggedId, String targetParentId) =>
      !_isSelfOrDescendant(draggedId, targetParentId);

  Future<void> _nestTopic(String draggedId, String targetParentId) async {
    if (!_canNestTopic(draggedId, targetParentId)) return;
    final dragged = _classification.topics
        .where((t) => t.id == draggedId)
        .firstOrNull;
    final parent = _classification.topics
        .where((t) => t.id == targetParentId)
        .firstOrNull;
    if (dragged == null || parent == null) return;

    final next = _config.nestTopic(draggedId, targetParentId);
    final parentLabel = _topicDisplayName(parent);
    final draggedLabel = _topicDisplayName(dragged);
    await _applyConfig(
      next,
      subtitle: '已归入「$parentLabel」 · 00_INDEX 已更新',
      feedback: '已将「$draggedLabel」设为「$parentLabel」的子专题',
    );
  }

  Future<void> _promoteTopicToRoot(String draggedId) async {
    final dragged = _classification.topics
        .where((t) => t.id == draggedId)
        .firstOrNull;
    if (dragged == null || dragged.parentId == null) return;

    final next = _config.promoteToRoot(draggedId);
    final draggedLabel = _topicDisplayName(dragged);
    await _applyConfig(
      next,
      subtitle: '已升为一级专题 · 00_INDEX 已更新',
      feedback: '已将「$draggedLabel」升为一级专题',
    );
  }

  Future<void> _reorderTopicBefore(
    String draggedId,
    String targetSiblingId,
  ) async {
    if (draggedId == targetSiblingId) return;
    final target = _classification.topics
        .where((t) => t.id == targetSiblingId)
        .firstOrNull;
    if (target == null) return;
    if (target.parentId != null &&
        _isSelfOrDescendant(draggedId, target.parentId!)) {
      return;
    }

    var next = target.parentId == null
        ? _config.promoteToRoot(draggedId)
        : _config.nestTopic(draggedId, target.parentId!);

    final orderedIds = [
      for (final t in _classification.topics)
        if (t.id != draggedId) t.id,
    ];
    final insertIdx = orderedIds.indexOf(targetSiblingId);
    orderedIds.insert(insertIdx < 0 ? orderedIds.length : insertIdx, draggedId);
    next = next.reorderTopics(orderedIds);

    await _applyConfig(
      next,
      subtitle: '已调整专题排序 · 00_INDEX 已更新',
    );
  }

  Future<void> _assignNoteToTopic(_NoteDrag noteDrag, TopicNode topic) async {
    final next = _config.assignNoteToTopic(noteDrag.noteId, topic.name);
    final manualLabel = 'topic:${topic.name}';
    await _applyConfig(
      next,
      subtitle: '已手动归类至「$manualLabel」 · 00_INDEX 已更新',
      feedback: '已将「${noteDrag.title}」手动归入「$manualLabel」',
    );
  }

  Future<void> _setTopicMuted(String topicId, bool muted) async {
    final next = _config.setMuted(topicId, muted);
    await _applyConfig(
      next,
      subtitle: muted
          ? '已屏蔽自动专题 · 00_INDEX 已更新'
          : '已恢复自动专题 · 00_INDEX 已更新',
    );
  }

  Future<void> _copyIndexPath() async {
    await Clipboard.setData(const ClipboardData(text: _indexPath));
    if (!mounted) return;
    _showFeedback('已复制路径：$_indexPath');
  }

  Future<void> _triggerRebuild() async {
    if (_rebuilding) return;
    setState(() {
      _rebuilding = true;
      _syncSubtitle = 'inklus_kataza/Gemini/ · 正在扫描 OCR 并重建索引...';
    });
    String? rebuildError;
    try {
      await widget.onRebuildMirror?.call();
    } catch (e, st) {
      debugPrint('GeminiIndexPanel._triggerRebuild: $e\n$st');
      rebuildError = '$e';
    }
    try {
      await _loadData();
      if (!mounted) return;
      if (rebuildError != null) {
        setState(() {
          _syncSubtitle = '本地索引已刷新 · 云端同步异常';
        });
        _showFeedback('本地索引已更新，云端同步失败：$rebuildError');
      } else {
        setState(() {
          _syncSubtitle = 'inklus_kataza/Gemini/ · 刚刚已同步';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _rebuilding = false);
      }
    }
  }

  void _showFeedback(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  Color _cardSurface(BuildContext context) => context.isDark
      ? context.colors.surfaceContainer
      : context.colors.surfaceContainerLowest;

  String _formatDateLabel(DateTime time) {
    final diff = DateTime.now().difference(time);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24) return '${diff.inHours} 小时前';
    if (diff.inDays == 1) return '昨天';
    if (diff.inDays < 7) return '${diff.inDays} 天前';
    final local = time.toLocal();
    return '${local.month.toString().padLeft(2, '0')}/${local.day.toString().padLeft(2, '0')}';
  }

  String _topicVolumeInfo(TopicNode topic) {
    var totalPages = 0;
    for (final noteId in topic.noteIds) {
      totalPages += _signalByNoteId[noteId]?.pageCount ?? 1;
    }
    if (totalPages > 60) {
      final vols = (totalPages / 60).ceil();
      return '分$vols卷 · $totalPages页';
    }
    return '1卷 · $totalPages页';
  }

  List<String> _topicSources(TopicNode topic) {
    final counts = <String, int>{};
    for (final noteId in topic.noteIds) {
      final title = _signalByNoteId[noteId]?.notebookTitle;
      if (title != null) {
        counts[title] = (counts[title] ?? 0) + 1;
      }
    }
    return [for (final e in counts.entries) '${e.key} (${e.value})'];
  }

  List<String> _topicSampleNotes(TopicNode topic) {
    final titles = <String>[];
    for (final noteId in topic.noteIds.take(3)) {
      final title = _signalByNoteId[noteId]?.noteTitle;
      if (title != null) titles.add(title);
    }
    return titles;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Material(
      color: colors.surfaceContainerLow,
      child: Column(
        children: [
          _buildHeader(context),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              0,
              Spacing.lg,
              Spacing.md,
            ),
            child: SizedBox(
              width: double.infinity,
              child: SegmentedButton<GeminiIndexTab>(
                key: const Key('gemini_tab_toggle'),
                showSelectedIcon: false,
                style: SegmentedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  selectedBackgroundColor: colors.secondaryContainer,
                  selectedForegroundColor: colors.onSecondaryContainer,
                  side: BorderSide(color: colors.outlineVariant),
                ),
                segments: const [
                  ButtonSegment(
                    value: GeminiIndexTab.byNotebook,
                    icon: Icon(Icons.menu_book_outlined, size: 17),
                    label: Text('按笔记本'),
                  ),
                  ButtonSegment(
                    value: GeminiIndexTab.byTopic,
                    icon: Icon(Icons.account_tree_outlined, size: 17),
                    label: Text('按专题'),
                  ),
                ],
                selected: {_activeTab},
                onSelectionChanged: (s) => setState(() => _activeTab = s.first),
              ),
            ),
          ),
          Divider(height: 1, color: colors.outlineVariant),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _activeTab == GeminiIndexTab.byNotebook
                    ? _buildByNotebookView(context)
                    : _buildByTopicView(context),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final colors = context.colors;
    final dotColor = _rebuilding
        ? context.inklus.warning
        : (widget.isSyncSignedIn ? context.inklus.success : colors.outline);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.lg,
        Spacing.sm,
        Spacing.md,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text('Gemini 索引', style: context.text.titleLarge),
                    const SizedBox(width: 8),
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  _syncSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          _compactIconBtn(
            context,
            key: const Key('btn_copy_index_path'),
            icon: Icons.content_copy_outlined,
            tooltip: '复制 00_INDEX 路径',
            onPressed: _copyIndexPath,
          ),
          _compactIconBtn(
            context,
            key: const Key('btn_rebuild_index'),
            icon: Icons.refresh_rounded,
            tooltip: '立即重建',
            onPressed: _triggerRebuild,
            loading: _rebuilding,
          ),
          if (widget.onClose != null)
            _compactIconBtn(
              context,
              key: const Key('btn_close_gemini_panel'),
              icon: Icons.close,
              tooltip: '关闭',
              onPressed: widget.onClose!,
            ),
        ],
      ),
    );
  }

  Widget _compactIconBtn(
    BuildContext context, {
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    Key? key,
    bool loading = false,
  }) {
    final colors = context.colors;
    return Tooltip(
      message: tooltip,
      child: SizedBox(
        width: 36,
        height: 36,
        child: IconButton(
          key: key,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 36, height: 36),
          iconSize: 19,
          color: colors.onSurfaceVariant,
          onPressed: onPressed,
          icon: loading
              ? SizedBox(
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: colors.onSurfaceVariant,
                  ),
                )
              : Icon(icon),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 1: 按笔记本 (Expandable notebooks -> draggable note rows + topic drop strip)
  // ---------------------------------------------------------------------------

  Widget _buildByNotebookView(BuildContext context) {
    final colors = context.colors;
    final activeTopics = _classification.topics
        .where((t) => !t.isMuted)
        .toList();

    return Column(
      children: [
        if (activeTopics.isNotEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(
              Spacing.md,
              Spacing.sm,
              Spacing.md,
              Spacing.sm,
            ),
            decoration: BoxDecoration(
              color: colors.surfaceContainerLow,
              border: Border(bottom: BorderSide(color: colors.outlineVariant)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.drag_indicator,
                      size: 13,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        '拖动笔记左侧手柄到下方专题可手动重新归类',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.bodySmall?.copyWith(
                          fontSize: 11.5,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < activeTopics.length; i++) ...[
                        if (i > 0) const SizedBox(width: 6),
                        _NoteTargetTopicChip(
                          topic: activeTopics[i],
                          displayName: _topicDisplayName(activeTopics[i]),
                          onAssignNote: (drag) =>
                              _assignNoteToTopic(drag, activeTopics[i]),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: _notebooks.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(Spacing.xl),
                    child: Text(
                      '暂无笔记本，创建或导入笔记后将自动生成 Gemini 索引',
                      textAlign: TextAlign.center,
                      style: context.text.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(Spacing.md),
                  itemCount: _notebooks.length,
                  separatorBuilder: (_, _) => const SizedBox(height: Spacing.sm),
                  itemBuilder: (context, index) {
                    final item = _notebooks[index];
                    final nb = item.notebook;
                    final expanded = _expandedNotebooks.contains(nb.id);
                    final dotColor = item.meta.colorValue != null
                        ? Color(item.meta.colorValue!).withValues(alpha: 0.85)
                        : colors.primary.withValues(alpha: 0.75);

                    return DecoratedBox(
                      decoration: BoxDecoration(
                        color: _cardSurface(context),
                        borderRadius: Radii.mdAll,
                        border: Border.all(
                          color: expanded
                              ? colors.outline.withValues(alpha: 0.45)
                              : colors.outlineVariant,
                        ),
                      ),
                      child: Column(
                        children: [
                          InkWell(
                            key: Key('notebook_group_${nb.id}'),
                            borderRadius: Radii.mdAll,
                            onTap: () => setState(() {
                              if (!_expandedNotebooks.remove(nb.id)) {
                                _expandedNotebooks.add(nb.id);
                              }
                            }),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: Spacing.md,
                                vertical: 11,
                              ),
                              child: Row(
                                children: [
                                  Container(
                                    width: 9,
                                    height: 9,
                                    decoration: BoxDecoration(
                                      color: dotColor,
                                      borderRadius: BorderRadius.circular(3),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          nb.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: context.text.titleSmall,
                                        ),
                                        const SizedBox(height: 1),
                                        Text(
                                          '${nb.notes.length}篇 · ${item.volumeLabel}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: context.text.bodySmall
                                              ?.copyWith(
                                                color: colors.onSurfaceVariant,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Icon(
                                    expanded
                                        ? Icons.expand_less
                                        : Icons.expand_more,
                                    size: 20,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (expanded) ...[
                            Divider(height: 1, color: colors.outlineVariant),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(
                                Spacing.sm,
                                Spacing.sm,
                                Spacing.md,
                                Spacing.md,
                              ),
                              child: Column(
                                children: [
                                  for (var i = 0; i < nb.notes.length; i++) ...[
                                    if (i > 0)
                                      Divider(
                                        height: 16,
                                        color: colors.outlineVariant.withValues(
                                          alpha: 0.7,
                                        ),
                                      ),
                                    _NoteIndexRow(
                                      notebookId: nb.id,
                                      note: nb.notes[i],
                                      dateLabel: _formatDateLabel(
                                        nb.notes[i].updatedAt,
                                      ),
                                      insights: _classification
                                          .insightsByNoteId[nb.notes[i].id],
                                      isSyncSignedIn: widget.isSyncSignedIn,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 2: 按专题 (Hierarchical Parent -> Child Topic Tree + Interactive DnD)
  // ---------------------------------------------------------------------------

  Widget _buildByTopicView(BuildContext context) {
    final colors = context.colors;
    final allTopics = _classification.topics;
    final activeTopics = allTopics.where((t) => !t.isMuted).toList();
    final activeIds = activeTopics.map((t) => t.id).toSet();

    final rootTopics = activeTopics
        .where((t) => t.parentId == null || !activeIds.contains(t.parentId))
        .toList();

    List<TopicNode> childrenOf(String parentId) =>
        activeTopics.where((t) => t.parentId == parentId).toList();

    final mutedTopics = allTopics.where((t) => t.isMuted).toList();
    final childCount = activeTopics.length - rootTopics.length;

    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(
            Spacing.md,
            Spacing.sm,
            Spacing.md,
            Spacing.sm,
          ),
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow,
            border: Border(bottom: BorderSide(color: colors.outlineVariant)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${rootTopics.length} 个一级专题 · $childCount 个嵌套子专题 · 同步至 00_INDEX',
                style: context.text.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 3),
              Row(
                children: [
                  Icon(
                    Icons.drag_indicator,
                    size: 13,
                    color: colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      '长按或拖动左侧手柄可调整层级与归属',
                      style: context.text.bodySmall?.copyWith(
                        fontSize: 11.5,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              _RootPromoteDropZone(
                topics: activeTopics,
                onPromote: _promoteTopicToRoot,
              ),
            ],
          ),
        ),
        Expanded(
          child: rootTopics.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(Spacing.xl),
                    child: Text(
                      '暂无专题，为笔记添加 topic: 标签或积累多篇同主题笔记后将自动聚类',
                      textAlign: TextAlign.center,
                      style: context.text.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.md,
                    Spacing.xs,
                    Spacing.md,
                    Spacing.md,
                  ),
                  children: [
                    for (final root in rootTopics) ...[
                      _SiblingReorderSlot(
                        targetTopic: root,
                        canAccept: (draggedId) =>
                            draggedId != root.id &&
                            (root.parentId == null ||
                                _canNestTopic(draggedId, root.parentId!)),
                        onReorder: (draggedId) =>
                            _reorderTopicBefore(draggedId, root.id),
                      ),
                      _buildTopicBranch(
                        context,
                        topic: root,
                        childrenOf: childrenOf,
                        depth: 0,
                      ),
                      const SizedBox(height: Spacing.sm),
                    ],
                  ],
                ),
        ),
        if (mutedTopics.isNotEmpty) ...[
          Divider(height: 1, color: colors.outlineVariant),
          _MutedTopicsFooter(
            mutedTopics: mutedTopics,
            displayName: _topicDisplayName,
            onRestore: (id) => _setTopicMuted(id, false),
          ),
        ],
      ],
    );
  }

  Widget _buildTopicBranch(
    BuildContext context, {
    required TopicNode topic,
    required List<TopicNode> Function(String parentId) childrenOf,
    required int depth,
  }) {
    final colors = context.colors;
    final children = childrenOf(topic.id);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _TopicCard(
          topic: topic,
          displayName: _topicDisplayName(topic),
          volumeInfo: _topicVolumeInfo(topic),
          sources: _topicSources(topic),
          sampleNotes: _topicSampleNotes(topic),
          depth: depth,
          childCount: children.length,
          cardColor: depth == 0 ? _cardSurface(context) : colors.surface,
          onMute: topic.isManual ? null : () => _setTopicMuted(topic.id, true),
          canAcceptTopic: (draggedId) => _canNestTopic(draggedId, topic.id),
          onAcceptTopic: (draggedId) => _nestTopic(draggedId, topic.id),
          onAcceptNote: (noteDrag) => _assignNoteToTopic(noteDrag, topic),
        ),
        if (children.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 14, top: 6),
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: colors.outlineVariant, width: 1.5),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.only(left: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < children.length; i++) ...[
                      if (i > 0) const SizedBox(height: 6),
                      _SiblingReorderSlot(
                        targetTopic: children[i],
                        canAccept: (draggedId) =>
                            draggedId != children[i].id &&
                            _canNestTopic(draggedId, topic.id),
                        onReorder: (draggedId) =>
                            _reorderTopicBefore(draggedId, children[i].id),
                      ),
                      _buildTopicBranch(
                        context,
                        topic: children[i],
                        childrenOf: childrenOf,
                        depth: depth + 1,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Top-level drop bar for promoting any nested sub-topic back to L1 root.
class _RootPromoteDropZone extends StatelessWidget {
  const _RootPromoteDropZone({required this.topics, required this.onPromote});

  final List<TopicNode> topics;
  final ValueChanged<String> onPromote;

  bool _isNested(String topicId) =>
      topics.any((t) => t.id == topicId && t.parentId != null);

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return DragTarget<_DragPayload>(
      key: const Key('root_drop_zone'),
      onWillAcceptWithDetails: (details) {
        final data = details.data;
        return data is _TopicDrag && _isNested(data.topicId);
      },
      onAcceptWithDetails: (details) {
        final data = details.data;
        if (data is _TopicDrag) onPromote(data.topicId);
      },
      builder: (context, candidateData, rejectedData) {
        final active = candidateData.isNotEmpty;
        return AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.md,
            vertical: 7,
          ),
          decoration: BoxDecoration(
            color: active
                ? colors.secondaryContainer
                : colors.surfaceContainerHigh.withValues(alpha: 0.55),
            borderRadius: Radii.smAll,
            border: Border.all(
              color: active
                  ? colors.onSecondaryContainer.withValues(alpha: 0.4)
                  : colors.outlineVariant,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.vertical_align_top_rounded,
                size: 14,
                color: active
                    ? colors.onSecondaryContainer
                    : colors.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                active ? '松开以升为一级专题' : '拖到此处升为一级专题',
                style: context.text.labelSmall?.copyWith(
                  fontSize: 11.5,
                  color: active
                      ? colors.onSecondaryContainer
                      : colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Thin drop slot between sibling topics to support priority reordering.
class _SiblingReorderSlot extends StatelessWidget {
  const _SiblingReorderSlot({
    required this.targetTopic,
    required this.canAccept,
    required this.onReorder,
  });

  final TopicNode targetTopic;
  final bool Function(String draggedId) canAccept;
  final ValueChanged<String> onReorder;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return DragTarget<_DragPayload>(
      key: Key('reorder_before_${targetTopic.id}'),
      onWillAcceptWithDetails: (details) {
        final data = details.data;
        return data is _TopicDrag && canAccept(data.topicId);
      },
      onAcceptWithDetails: (details) {
        final data = details.data;
        if (data is _TopicDrag) onReorder(data.topicId);
      },
      builder: (context, candidateData, rejectedData) {
        final active = candidateData.isNotEmpty;
        return AnimatedContainer(
          duration: Motion.fast,
          height: active ? 8 : 3,
          margin: const EdgeInsets.symmetric(vertical: 1),
          decoration: BoxDecoration(
            color: active
                ? colors.onSecondaryContainer.withValues(alpha: 0.65)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(Radii.pill),
          ),
        );
      },
    );
  }
}

/// Drop-target chip in `按笔记本` so users can drag any note onto a topic directly.
class _NoteTargetTopicChip extends StatelessWidget {
  const _NoteTargetTopicChip({
    required this.topic,
    required this.displayName,
    required this.onAssignNote,
  });

  final TopicNode topic;
  final String displayName;
  final ValueChanged<_NoteDrag> onAssignNote;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return DragTarget<_DragPayload>(
      key: Key('note_drop_topic_${topic.id}'),
      onWillAcceptWithDetails: (details) => details.data is _NoteDrag,
      onAcceptWithDetails: (details) {
        final data = details.data;
        if (data is _NoteDrag) onAssignNote(data);
      },
      builder: (context, candidateData, rejectedData) {
        final active = candidateData.isNotEmpty;
        return AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: active
                ? colors.secondaryContainer
                : (topic.isManual
                      ? colors.secondaryContainer.withValues(alpha: 0.65)
                      : colors.surfaceContainerHigh),
            borderRadius: BorderRadius.circular(Radii.pill),
            border: Border.all(
              color: active
                  ? colors.onSecondaryContainer.withValues(alpha: 0.5)
                  : colors.outlineVariant,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (topic.parentId != null)
                Padding(
                  padding: const EdgeInsets.only(right: 3),
                  child: Icon(
                    Icons.subdirectory_arrow_right_rounded,
                    size: 11,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              Text(
                displayName,
                style: context.text.labelSmall?.copyWith(
                  fontSize: 11,
                  color: active || topic.isManual
                      ? colors.onSecondaryContainer
                      : colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Draggable per-note row inside an expanded Notebook in Tab 1 (`按笔记本`).
class _NoteIndexRow extends StatelessWidget {
  const _NoteIndexRow({
    required this.notebookId,
    required this.note,
    required this.dateLabel,
    required this.insights,
    required this.isSyncSignedIn,
  });

  final String notebookId;
  final Note note;
  final String dateLabel;
  final NoteInsights? insights;
  final bool isSyncSignedIn;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final manualTopics = insights?.manualTopics ?? const <String>[];
    final autoTopics = insights?.autoTopics ?? const <String>[];
    final shownLower = {
      for (final t in manualTopics) t.toLowerCase(),
      for (final t in autoTopics) t.toLowerCase(),
    };
    final extraKeywords = [
      for (final kw in insights?.keywords ?? const <String>[])
        if (!shownLower.contains(kw.toLowerCase())) kw,
    ].take(3).toList();
    final summary = insights?.summary ?? '';

    final content = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2, right: 6),
          child: Icon(
            Icons.drag_indicator,
            size: 16,
            color: colors.onSurfaceVariant.withValues(alpha: 0.55),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      note.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.titleSmall?.copyWith(fontSize: 13.5),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    dateLabel,
                    style: context.text.labelSmall?.copyWith(fontSize: 11),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: colors.outlineVariant),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 5,
                          height: 5,
                          decoration: BoxDecoration(
                            color: isSyncSignedIn
                                ? context.inklus.success
                                : colors.outline,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'L2 PDF',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (manualTopics.isNotEmpty ||
                  autoTopics.isNotEmpty ||
                  extraKeywords.isNotEmpty) ...[
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final tag in manualTopics)
                      _ClassificationChip(label: 'topic:$tag', isManual: true),
                    for (final tag in autoTopics)
                      _ClassificationChip(label: 'NLP:$tag', isManual: false),
                    for (final kw in extraKeywords)
                      _ClassificationChip(label: '#$kw', isManual: false),
                  ],
                ),
              ],
              if (summary.isNotEmpty) ...[
                const SizedBox(height: 5),
                Text(
                  summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodySmall?.copyWith(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );

    return Draggable<_DragPayload>(
      key: Key('drag_note_${note.id}'),
      data: _NoteDrag(
        notebookId: notebookId,
        noteId: note.id,
        title: note.title,
      ),
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Material(
        elevation: Elevations.bar,
        borderRadius: Radii.smAll,
        color: colors.surfaceContainerHigh,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.description_outlined,
                size: 15,
                color: colors.onSurface,
              ),
              const SizedBox(width: 6),
              Text(
                note.title,
                style: context.text.titleSmall?.copyWith(fontSize: 13),
              ),
            ],
          ),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.4, child: content),
      child: ColoredBox(color: Colors.transparent, child: content),
    );
  }
}

/// Calm, native M3 classification chip using only Theme colorScheme tokens.
class _ClassificationChip extends StatelessWidget {
  const _ClassificationChip({required this.label, required this.isManual});

  final String label;
  final bool isManual;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: isManual
            ? colors.secondaryContainer
            : colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(Radii.pill),
        border: Border.all(
          color: isManual
              ? colors.onSecondaryContainer.withValues(alpha: 0.14)
              : colors.outlineVariant,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isManual ? Icons.bookmark_outline : Icons.auto_awesome_outlined,
            size: 11,
            color: isManual
                ? colors.onSecondaryContainer
                : colors.onSurfaceVariant,
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: isManual ? FontWeight.w600 : FontWeight.w500,
              color: isManual
                  ? colors.onSecondaryContainer
                  : colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// Draggable & drop-target Topic / Sub-topic card in Tab 2 (`按专题`).
class _TopicCard extends StatelessWidget {
  const _TopicCard({
    required this.topic,
    required this.displayName,
    required this.volumeInfo,
    required this.sources,
    required this.sampleNotes,
    required this.depth,
    required this.childCount,
    required this.cardColor,
    required this.onMute,
    required this.canAcceptTopic,
    required this.onAcceptTopic,
    required this.onAcceptNote,
  });

  final TopicNode topic;
  final String displayName;
  final String volumeInfo;
  final List<String> sources;
  final List<String> sampleNotes;
  final int depth;
  final int childCount;
  final Color cardColor;
  final VoidCallback? onMute;
  final bool Function(String draggedId) canAcceptTopic;
  final ValueChanged<String> onAcceptTopic;
  final ValueChanged<_NoteDrag> onAcceptNote;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final isSubtopic = depth > 0;

    return DragTarget<_DragPayload>(
      key: Key('topic_card_${topic.id}'),
      onWillAcceptWithDetails: (details) {
        final data = details.data;
        if (data is _TopicDrag) return canAcceptTopic(data.topicId);
        if (data is _NoteDrag) return true;
        return false;
      },
      onAcceptWithDetails: (details) {
        final data = details.data;
        if (data is _TopicDrag) {
          onAcceptTopic(data.topicId);
        } else if (data is _NoteDrag) {
          onAcceptNote(data);
        }
      },
      builder: (context, candidateData, rejectedData) {
        final isDropHover = candidateData.isNotEmpty;

        final cardBody = AnimatedContainer(
          duration: Motion.fast,
          decoration: BoxDecoration(
            color: isDropHover
                ? colors.secondaryContainer.withValues(alpha: 0.45)
                : cardColor,
            borderRadius: Radii.mdAll,
            border: Border.all(
              color: isDropHover
                  ? colors.onSecondaryContainer.withValues(alpha: 0.55)
                  : colors.outlineVariant,
              width: isDropHover ? 1.5 : 1,
            ),
          ),
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              Spacing.sm,
              isSubtopic ? 8 : 10,
              Spacing.sm,
              isSubtopic ? 8 : 10,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 3, right: 6),
                  child: Icon(
                    Icons.drag_indicator,
                    size: 16,
                    color: colors.onSurfaceVariant.withValues(alpha: 0.55),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          _ClassificationChip(
                            label: displayName,
                            isManual: topic.isManual,
                          ),
                          if (childCount > 0) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: colors.surfaceContainerHigh,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(
                                  color: colors.outlineVariant,
                                ),
                              ),
                              child: Text(
                                '$childCount 子专题',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              volumeInfo,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.text.labelSmall?.copyWith(
                                fontSize: 11,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                          if (onMute != null)
                            Tooltip(
                              message: '屏蔽此自动专题',
                              child: SizedBox(
                                width: 28,
                                height: 28,
                                child: IconButton(
                                  key: Key('mute_${topic.id}'),
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints.tightFor(
                                    width: 28,
                                    height: 28,
                                  ),
                                  iconSize: 15,
                                  color: colors.onSurfaceVariant,
                                  icon: const Icon(
                                    Icons.visibility_off_outlined,
                                  ),
                                  onPressed: onMute,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        sources.isEmpty
                            ? '${topic.noteIds.length}篇'
                            : '${topic.noteIds.length}篇 · ${sources.join(' · ')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.bodySmall?.copyWith(
                          fontSize: 12,
                          color: colors.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        isDropHover
                            ? '松开即可归入「$displayName」'
                            : sampleNotes.join(' / '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.bodySmall?.copyWith(
                          fontSize: 11.5,
                          color: isDropHover
                              ? colors.onSecondaryContainer
                              : colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );

        return Draggable<_DragPayload>(
          key: Key('drag_topic_${topic.id}'),
          data: _TopicDrag(topic.id),
          dragAnchorStrategy: pointerDragAnchorStrategy,
          feedback: Material(
            elevation: Elevations.bar,
            borderRadius: Radii.mdAll,
            color: colors.surfaceContainerHigh,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.drag_indicator,
                    size: 16,
                    color: colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  _ClassificationChip(
                    label: displayName,
                    isManual: topic.isManual,
                  ),
                ],
              ),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.35, child: cardBody),
          child: cardBody,
        );
      },
    );
  }
}

/// Compact bottom row showing muted NLP auto-topics with 1-tap restore.
class _MutedTopicsFooter extends StatelessWidget {
  const _MutedTopicsFooter({
    required this.mutedTopics,
    required this.displayName,
    required this.onRestore,
  });

  final List<TopicNode> mutedTopics;
  final String Function(TopicNode topic) displayName;
  final ValueChanged<String> onRestore;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Container(
      color: colors.surfaceContainer,
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm,
      ),
      child: Row(
        children: [
          Icon(
            Icons.visibility_off_outlined,
            size: 15,
            color: colors.onSurfaceVariant,
          ),
          const SizedBox(width: 6),
          Text(
            '已屏蔽 (${mutedTopics.length})',
            style: context.text.labelMedium?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              mutedTopics.map(displayName).join('、'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
          TextButton(
            key: const Key('btn_restore_muted'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              foregroundColor: colors.onSurface,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 32),
            ),
            onPressed: () => onRestore(mutedTopics.first.id),
            child: const Text('恢复'),
          ),
        ],
      ),
    );
  }
}
