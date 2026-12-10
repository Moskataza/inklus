// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:math' as math;

/// Raw text and visual-emphasis signals extracted from a single note.
class NoteTextSignal {
  final String noteId;
  final String noteTitle;
  final String notebookId;
  final String notebookTitle;
  final DateTime updatedAt;
  final int pageCount;

  /// Combined note + notebook tags (e.g. `topic:毕业设计`, `nlm:Raft`).
  final List<String> manualTags;
  final String typedText;
  final String ocrText;

  /// Headings detected via visual emphasis or markdown/line heuristics.
  final List<String> headings;

  /// Highlighted, accent-colored, or boxed lines.
  final List<String> highlightedLines;

  /// 1-based page numbers containing hand-drawn diagrams or images.
  final List<int> diagramPages;

  const NoteTextSignal({
    required this.noteId,
    required this.noteTitle,
    required this.notebookId,
    required this.notebookTitle,
    required this.updatedAt,
    this.pageCount = 1,
    this.manualTags = const [],
    this.typedText = '',
    this.ocrText = '',
    this.headings = const [],
    this.highlightedLines = const [],
    this.diagramPages = const [],
  });
}

/// Per-note NLP analysis output.
class NoteInsights {
  final String noteId;

  /// Top 3-5 clean zh/en terms ranked by weighted TF-IDF.
  final List<String> keywords;

  /// 1-2 clean sentences (<= 140 chars) prioritizing headings + highlights.
  final String summary;

  /// Explicit topics from `topic:` / `nlm:` tags or user overrides.
  final List<String> manualTopics;

  /// Active auto-clustered topics (excluding muted topics).
  final List<String> autoTopics;

  /// 1-based page numbers containing diagrams/images.
  final List<int> diagramPages;

  const NoteInsights({
    required this.noteId,
    required this.keywords,
    required this.summary,
    required this.manualTopics,
    required this.autoTopics,
    required this.diagramPages,
  });
}

/// A topic node in the user's topic hierarchy.
class TopicNode {
  /// Stable topic identifier, e.g. `'manual:毕业设计'` or `'nlp:分布式共识'`.
  final String id;
  final String name;
  final bool isManual;

  /// Optional parent topic ID for Parent -> Child nesting.
  final String? parentId;
  final int order;
  final bool isMuted;
  final List<String> noteIds;

  const TopicNode({
    required this.id,
    required this.name,
    required this.isManual,
    this.parentId,
    required this.order,
    this.isMuted = false,
    required this.noteIds,
  });
}

/// Persisted user overrides for topic hierarchy, ordering, muting, and note
/// manual topic assignments.
class GeminiHierarchyConfig {
  /// `childTopicId -> parentTopicId`.
  final Map<String, String> parentByTopicId;

  /// Preferred order of topic IDs.
  final List<String> topicOrder;

  /// Topic IDs muted by the user (hidden from active views, still restorable).
  final Set<String> mutedTopicIds;

  /// `noteId -> list of manual topic names`.
  final Map<String, List<String>> noteManualTopicOverrides;

  const GeminiHierarchyConfig({
    this.parentByTopicId = const {},
    this.topicOrder = const [],
    this.mutedTopicIds = const {},
    this.noteManualTopicOverrides = const {},
  });

  factory GeminiHierarchyConfig.fromJson(Map<String, dynamic> json) {
    final rawParents = json['parentByTopicId'];
    final parents = <String, String>{};
    if (rawParents is Map) {
      for (final entry in rawParents.entries) {
        if (entry.key is String && entry.value is String) {
          final child = (entry.key as String).trim();
          final parent = (entry.value as String).trim();
          if (child.isNotEmpty && parent.isNotEmpty && child != parent) {
            parents[child] = parent;
          }
        }
      }
    }

    final rawOrder = json['topicOrder'];
    final order = <String>[];
    if (rawOrder is List) {
      final seen = <String>{};
      for (final item in rawOrder) {
        if (item is String && item.trim().isNotEmpty && seen.add(item)) {
          order.add(item);
        }
      }
    }

    final rawMuted = json['mutedTopicIds'];
    final muted = <String>{};
    if (rawMuted is List) {
      for (final item in rawMuted) {
        if (item is String && item.trim().isNotEmpty) {
          muted.add(item);
        }
      }
    }

    final rawOverrides = json['noteManualTopicOverrides'];
    final overrides = <String, List<String>>{};
    if (rawOverrides is Map) {
      for (final entry in rawOverrides.entries) {
        if (entry.key is String && entry.value is List) {
          final topics = <String>[];
          final seen = <String>{};
          for (final item in entry.value as List) {
            if (item is String) {
              final trimmed = item.trim();
              if (trimmed.isNotEmpty && seen.add(trimmed.toLowerCase())) {
                topics.add(trimmed);
              }
            }
          }
          if (topics.isNotEmpty) {
            overrides[entry.key as String] = List.unmodifiable(topics);
          }
        }
      }
    }

    return GeminiHierarchyConfig(
      parentByTopicId: Map.unmodifiable(parents),
      topicOrder: List.unmodifiable(order),
      mutedTopicIds: Set.unmodifiable(muted),
      noteManualTopicOverrides: Map.unmodifiable(overrides),
    );
  }

  Map<String, dynamic> toJson() => {
        'parentByTopicId': parentByTopicId,
        'topicOrder': topicOrder,
        'mutedTopicIds': mutedTopicIds.toList()..sort(),
        'noteManualTopicOverrides': noteManualTopicOverrides,
      };

  /// Nests [childId] under [parentId]. Rejects self-nesting and cycles.
  GeminiHierarchyConfig nestTopic(String childId, String parentId) {
    final child = childId.trim();
    final parent = parentId.trim();
    if (child.isEmpty || parent.isEmpty || child == parent) return this;

    // Walk ancestors of [parent] to guarantee no cycle is introduced.
    String? cursor = parent;
    final visited = <String>{};
    while (cursor != null) {
      if (cursor == child) return this;
      if (!visited.add(cursor)) return this;
      cursor = parentByTopicId[cursor];
    }

    final nextParents = Map<String, String>.from(parentByTopicId);
    nextParents[child] = parent;
    return GeminiHierarchyConfig(
      parentByTopicId: Map.unmodifiable(nextParents),
      topicOrder: topicOrder,
      mutedTopicIds: mutedTopicIds,
      noteManualTopicOverrides: noteManualTopicOverrides,
    );
  }

  /// Removes any parent nesting for [topicId], promoting it to root level.
  GeminiHierarchyConfig promoteToRoot(String topicId) {
    if (!parentByTopicId.containsKey(topicId)) return this;
    final nextParents = Map<String, String>.from(parentByTopicId)
      ..remove(topicId);
    return GeminiHierarchyConfig(
      parentByTopicId: Map.unmodifiable(nextParents),
      topicOrder: topicOrder,
      mutedTopicIds: mutedTopicIds,
      noteManualTopicOverrides: noteManualTopicOverrides,
    );
  }

  /// Replaces the preferred topic order (deduplicating entries).
  GeminiHierarchyConfig reorderTopics(List<String> newOrder) {
    final deduped = <String>[];
    final seen = <String>{};
    for (final id in newOrder) {
      final trimmed = id.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        deduped.add(trimmed);
      }
    }
    return GeminiHierarchyConfig(
      parentByTopicId: parentByTopicId,
      topicOrder: List.unmodifiable(deduped),
      mutedTopicIds: mutedTopicIds,
      noteManualTopicOverrides: noteManualTopicOverrides,
    );
  }

  /// Mutes or unmutes [topicId].
  GeminiHierarchyConfig setMuted(String topicId, bool muted) {
    final id = topicId.trim();
    if (id.isEmpty) return this;
    final nextMuted = Set<String>.from(mutedTopicIds);
    if (muted) {
      nextMuted.add(id);
    } else {
      nextMuted.remove(id);
    }
    return GeminiHierarchyConfig(
      parentByTopicId: parentByTopicId,
      topicOrder: topicOrder,
      mutedTopicIds: Set.unmodifiable(nextMuted),
      noteManualTopicOverrides: noteManualTopicOverrides,
    );
  }

  /// Assigns [noteId] to manual topic [topicName].
  GeminiHierarchyConfig assignNoteToTopic(String noteId, String topicName) {
    final nId = noteId.trim();
    final tName = topicName.trim();
    if (nId.isEmpty || tName.isEmpty) return this;

    final existing = noteManualTopicOverrides[nId] ?? const <String>[];
    if (existing.any((t) => t.toLowerCase() == tName.toLowerCase())) {
      return this;
    }

    final nextOverrides =
        Map<String, List<String>>.from(noteManualTopicOverrides);
    nextOverrides[nId] = List.unmodifiable([...existing, tName]);
    return GeminiHierarchyConfig(
      parentByTopicId: parentByTopicId,
      topicOrder: topicOrder,
      mutedTopicIds: mutedTopicIds,
      noteManualTopicOverrides: Map.unmodifiable(nextOverrides),
    );
  }
}

/// Complete corpus analysis result.
class CorpusClassification {
  final Map<String, NoteInsights> insightsByNoteId;

  /// Ordered topic nodes respecting [GeminiHierarchyConfig.topicOrder] and
  /// manual-first default ordering.
  final List<TopicNode> topics;

  const CorpusClassification({
    required this.insightsByNoteId,
    required this.topics,
  });
}

/// Pure-algorithm offline NLP engine for Chinese + English handwritten notes.
abstract final class GeminiNlpEngine {
  static const double _minValidRatio = 0.45;
  static const int _maxKeywordsPerNote = 5;
  static const int _maxSummaryChars = 140;

  static const double _weightTitle = 4.0;
  static const double _weightHeading = 3.0;
  static const double _weightHighlight = 3.0;
  static const double _weightTyped = 2.5;
  static const double _weightOcr = 1.0;

  static final RegExp _latinTermRe =
      RegExp(r'[A-Za-z][A-Za-z0-9]*(?:[_-][A-Za-z0-9]+)*');
  static final RegExp _cjkRunRe = RegExp(r'[\u4E00-\u9FFF]+');
  static final RegExp _wsRe = RegExp(r'[ \t\f\v]+');
  static final RegExp _sentenceSplitRe = RegExp(r'[\r\n。！？!?]+');

  static const Set<String> _enStopwords = {
    'a', 'an', 'the', 'and', 'or', 'but', 'for', 'nor', 'so', 'yet',
    'in', 'on', 'at', 'to', 'of', 'by', 'as', 'up', 'if', 'is', 'am',
    'are', 'was', 'were', 'be', 'been', 'being', 'do', 'does', 'did',
    'have', 'has', 'had', 'not', 'no', 'can', 'will', 'may', 'might',
    'must', 'shall', 'should', 'would', 'could', 'with', 'from', 'into',
    'onto', 'over', 'under', 'about', 'after', 'before', 'between',
    'through', 'during', 'above', 'below', 'this', 'that', 'these',
    'those', 'they', 'them', 'their', 'there', 'here', 'where', 'when',
    'what', 'which', 'who', 'whom', 'whose', 'why', 'how', 'you', 'your',
    'we', 'our', 'he', 'him', 'his', 'she', 'her', 'it', 'its', 'my',
    'me', 'us', 'all', 'any', 'both', 'each', 'few', 'more', 'most',
    'other', 'some', 'such', 'only', 'own', 'same', 'than', 'too',
    'very', 'just', 'also', 'then', 'now', 'well', 'use', 'used',
    'using', 'note', 'notes', 'page', 'todo', 'http', 'https', 'www',
    'com', 'org', 'net', 'etc',
  };

  /// Single-character Chinese grammatical particles used to split CJK runs
  /// without tearing apart common technical compounds.
  static const Set<String> _zhGlueChars = {
    '的', '了', '是', '在', '和', '与', '或', '也', '都', '就', '而', '及',
    '着', '被', '把', '让', '给', '但', '却', '又', '很', '这', '那', '个',
    '吗', '呢', '吧', '啊', '呀', '哦', '并', '且', '则', '若', '因', '故',
    '既', '所', '于', '之', '其', '从', '向', '到', '等', '将', '会',
    '能', '要', '可', '已', '还', '只', '再', '更', '最', '每', '各', '某',
  };

  static const Set<String> _zhStopwords = {
    '可以', '需要', '使用', '进行', '通过', '实现', '主要', '包括', '以及',
    '因为', '所以', '如果', '但是', '然后', '或者', '一个', '一些', '什么',
    '怎么', '这样', '那样', '自己', '我们', '他们', '这里', '那里', '时候',
    '问题', '方法', '结果', '注意', '总结', '笔记', '内容', '部分', '情况',
    '过程', '方式', '方面', '不同', '同时', '一般', '比较', '非常', '应该',
    '必须', '已经', '目前', '现在', '之前', '之后', '其中', '相关', '关于',
    '对于', '由于', '因此', '而且', '不过', '虽然', '还是', '就是', '不是',
    '没有', '不会', '不能', '如何', '为什么', '以下', '以上', '如下',
  };

  /// Cleans OCR output by removing garbled lines (valid CJK/Latin/digit ratio
  /// < 0.45 or lone junk punctuation) and normalizing whitespace.
  static String cleanOcrText(String raw) {
    if (raw.isEmpty) return '';
    final out = <String>[];
    for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim().replaceAll(_wsRe, ' ');
      if (line.isEmpty) continue;

      var nonWs = 0;
      var valid = 0;
      var hasCjk = false;
      for (final rune in line.runes) {
        if (_isWhitespaceRune(rune)) continue;
        nonWs++;
        if (_isCjkRune(rune)) {
          valid++;
          hasCjk = true;
        } else if (_isLatinOrDigitRune(rune)) {
          valid++;
        }
      }

      if (nonWs == 0 || valid == 0) continue;
      // Drop lone ASCII char/digit or 2-char symbol+char junk like "|a" or "~1".
      if (!hasCjk && valid < 2 && nonWs <= 2) continue;
      if (valid / nonWs < _minValidRatio) continue;

      out.add(line);
    }
    return out.join('\n');
  }

  /// Extracts clean English/alphanumeric technical terms and Chinese 2-5 char
  /// phrases while filtering common zh/en stopwords.
  static List<String> tokenize(String text) {
    if (text.trim().isEmpty) return const [];
    final tokens = <String>[];

    // 1. English / alphanumeric technical terms (e.g. Raft, KV_Cache, GPT-4).
    for (final match in _latinTermRe.allMatches(text)) {
      final term = match.group(0)!;
      if (term.length < 2) continue;
      final lower = term.toLowerCase();
      if (_enStopwords.contains(lower)) continue;
      tokens.add(term);
    }

    // 2. Chinese phrase extraction from contiguous CJK runs.
    for (final match in _cjkRunRe.allMatches(text)) {
      final run = match.group(0)!;
      for (final seg in _splitCjkByGlue(run)) {
        if (seg.length < 2) continue;
        if (seg.length <= 4) {
          if (!_zhStopwords.contains(seg)) {
            tokens.add(seg);
          }
          // For 4-char compounds, also emit 2-char halves if clean.
          if (seg.length == 4) {
            final left = seg.substring(0, 2);
            final right = seg.substring(2, 4);
            if (!_zhStopwords.contains(left)) tokens.add(left);
            if (!_zhStopwords.contains(right)) tokens.add(right);
          }
        } else {
          // For 5+ char segments, emit 2-4 char n-grams (plus 5-char phrase
          // for compounds like 分布式共识).
          final maxN = math.min(5, seg.length);
          for (var n = 2; n <= maxN; n++) {
            for (var i = 0; i <= seg.length - n; i++) {
              final gram = seg.substring(i, i + n);
              if (_zhStopwords.contains(gram)) continue;
              tokens.add(gram);
            }
          }
        }
      }
    }

    return tokens;
  }

  /// Analyzes a corpus of notes to produce per-note insights (keywords,
  /// summary, manual/auto topics) and an ordered topic hierarchy.
  static CorpusClassification analyzeCorpus(
    List<NoteTextSignal> notes, {
    GeminiHierarchyConfig config = const GeminiHierarchyConfig(),
    int minAutoClusterNotes = 2,
  }) {
    if (notes.isEmpty) {
      return const CorpusClassification(insightsByNoteId: {}, topics: []);
    }

    final effectiveMinCluster = math.max(1, minAutoClusterNotes);
    final displayFormByKey = <String, String>{};
    final displayScoreByKey = <String, int>{};

    // Track per-note weighted term frequencies and corpus document frequency.
    final noteWeightedTf = <String, Map<String, double>>{};
    final noteCleanedOcr = <String, String>{};
    final docFreq = <String, int>{};

    for (final note in notes) {
      final cleanedOcr = cleanOcrText(note.ocrText);
      noteCleanedOcr[note.noteId] = cleanedOcr;

      final titleCounts = _countTokens(note.noteTitle, displayFormByKey, displayScoreByKey);
      final headingCounts = _countTokens(
        note.headings.join('\n'),
        displayFormByKey,
        displayScoreByKey,
      );
      final highlightCounts = _countTokens(
        note.highlightedLines.join('\n'),
        displayFormByKey,
        displayScoreByKey,
      );
      final typedCounts = _countTokens(note.typedText, displayFormByKey, displayScoreByKey);
      final ocrCounts = _countTokens(cleanedOcr, displayFormByKey, displayScoreByKey);

      final allKeys = <String>{
        ...titleCounts.keys,
        ...headingCounts.keys,
        ...highlightCounts.keys,
        ...typedCounts.keys,
        ...ocrCounts.keys,
      };

      final tfMap = <String, double>{};
      for (final key in allKeys) {
        final score = _zoneTf(titleCounts[key], _weightTitle) +
            _zoneTf(headingCounts[key], _weightHeading) +
            _zoneTf(highlightCounts[key], _weightHighlight) +
            _zoneTf(typedCounts[key], _weightTyped) +
            _zoneTf(ocrCounts[key], _weightOcr);
        if (score > 0) {
          tfMap[key] = score;
          docFreq[key] = (docFreq[key] ?? 0) + 1;
        }
      }
      noteWeightedTf[note.noteId] = tfMap;
    }

    final nDocs = notes.length;
    final idfByKey = <String, double>{};
    for (final entry in docFreq.entries) {
      idfByKey[entry.key] = math.log((nDocs + 1) / (entry.value + 1)) + 1.0;
    }

    // Score terms per note and pick top keywords (deduplicating substrings).
    final noteTfIdf = <String, Map<String, double>>{};
    final noteKeywordKeys = <String, List<String>>{};
    final noteManualTopics = <String, List<String>>{};

    // Manual topic aggregation: lowerName -> canonical display name + noteIds.
    final manualNameByLower = <String, String>{};
    final manualNotesByLower = <String, List<String>>{};

    for (final note in notes) {
      final tfMap = noteWeightedTf[note.noteId] ?? const <String, double>{};
      final scores = <String, double>{};
      for (final entry in tfMap.entries) {
        final key = entry.key;
        final idf = idfByKey[key] ?? 1.0;
        var s = entry.value * idf;
        // Slight preference for longer CJK compounds (e.g. 分布式共识 > 分布式)
        // when TF-IDF is otherwise tied.
        if (_isPureCjk(key) && key.length > 2) {
          s *= 1.0 + 0.04 * (math.min(key.length, 5) - 2);
        }
        scores[key] = s;
      }
      noteTfIdf[note.noteId] = scores;

      final rankedKeys = scores.keys.toList()
        ..sort((a, b) {
          final cmp = scores[b]!.compareTo(scores[a]!);
          if (cmp != 0) return cmp;
          final lenCmp = b.length.compareTo(a.length);
          if (lenCmp != 0) return lenCmp;
          return a.compareTo(b);
        });

      final selectedKeys = _selectDistinctKeywords(
        rankedKeys,
        _maxKeywordsPerNote,
      );
      noteKeywordKeys[note.noteId] = selectedKeys;

      // Extract manual topics from `topic:` / `nlm:` tags + config overrides.
      final manuals = <String>[];
      final seenManual = <String>{};
      void addManual(String rawName) {
        final name = rawName.trim();
        if (name.isEmpty) return;
        final lower = name.toLowerCase();
        if (!seenManual.add(lower)) return;
        final canonical = manualNameByLower.putIfAbsent(lower, () => name);
        manuals.add(canonical);
        manualNotesByLower.putIfAbsent(lower, () => []).add(note.noteId);
      }

      for (final tag in note.manualTags) {
        final parsed = _extractManualTopicFromTag(tag);
        if (parsed != null) addManual(parsed);
      }
      for (final override in config.noteManualTopicOverrides[note.noteId] ?? const <String>[]) {
        addManual(override);
      }
      noteManualTopics[note.noteId] = manuals;
    }

    // Cluster auto-topics: keywords appearing in >= minAutoClusterNotes notes
    // and not already identical to a manual topic.
    final notesByKeywordKey = <String, List<String>>{};
    for (final note in notes) {
      for (final key in noteKeywordKeys[note.noteId] ?? const <String>[]) {
        notesByKeywordKey.putIfAbsent(key, () => []).add(note.noteId);
      }
    }

    final autoClusterCandidates = <String>[];
    for (final entry in notesByKeywordKey.entries) {
      final key = entry.key;
      if (entry.value.length < effectiveMinCluster) continue;
      if (manualNameByLower.containsKey(key)) continue;
      autoClusterCandidates.add(key);
    }

    // Sort candidates by note count desc, then length desc, then name asc;
    // drop redundant substring clusters covering the exact same notes.
    autoClusterCandidates.sort((a, b) {
      final countCmp =
          notesByKeywordKey[b]!.length.compareTo(notesByKeywordKey[a]!.length);
      if (countCmp != 0) return countCmp;
      final lenCmp = b.length.compareTo(a.length);
      if (lenCmp != 0) return lenCmp;
      return a.compareTo(b);
    });

    final keptAutoKeys = <String>[];
    for (final candidate in autoClusterCandidates) {
      final candSet = notesByKeywordKey[candidate]!.toSet();
      final isRedundant = keptAutoKeys.any((existing) {
        final existSet = notesByKeywordKey[existing]!.toSet();
        if (candSet.length != existSet.length || !existSet.containsAll(candSet)) {
          return false;
        }
        return existing.contains(candidate);
      });
      if (!isRedundant) {
        keptAutoKeys.add(candidate);
      }
    }

    // Build raw topic map (manual + auto).
    final rawTopicsById = <String, _RawTopic>{};
    for (final entry in manualNameByLower.entries) {
      final name = entry.value;
      final id = 'manual:$name';
      rawTopicsById[id] = _RawTopic(
        id: id,
        name: name,
        isManual: true,
        isMuted: config.mutedTopicIds.contains(id),
        noteIds: List.unmodifiable(manualNotesByLower[entry.key]!),
      );
    }

    final activeAutoTopicsByNoteId = <String, List<String>>{};
    for (final key in keptAutoKeys) {
      final displayName = displayFormByKey[key] ?? key;
      final id = 'nlp:$displayName';
      final isMuted = config.mutedTopicIds.contains(id);
      final noteIds = List<String>.unmodifiable(notesByKeywordKey[key]!);
      rawTopicsById[id] = _RawTopic(
        id: id,
        name: displayName,
        isManual: false,
        isMuted: isMuted,
        noteIds: noteIds,
      );
      if (!isMuted) {
        for (final noteId in noteIds) {
          activeAutoTopicsByNoteId.putIfAbsent(noteId, () => []).add(displayName);
        }
      }
    }

    // Order topics respecting config.topicOrder, then manual-first default.
    final orderIndex = <String, int>{};
    for (var i = 0; i < config.topicOrder.length; i++) {
      orderIndex[config.topicOrder[i]] = i;
    }

    final sortedRawTopics = rawTopicsById.values.toList()
      ..sort((a, b) {
        final idxA = orderIndex[a.id];
        final idxB = orderIndex[b.id];
        if (idxA != null && idxB != null) return idxA.compareTo(idxB);
        if (idxA != null) return -1;
        if (idxB != null) return 1;
        if (a.isManual != b.isManual) return a.isManual ? -1 : 1;
        final countCmp = b.noteIds.length.compareTo(a.noteIds.length);
        if (countCmp != 0) return countCmp;
        return a.name.compareTo(b.name);
      });

    // Resolve cycle-safe, valid parent IDs.
    final validTopicIds = rawTopicsById.keys.toSet();
    final safeParents = _resolveSafeParents(
      validTopicIds,
      config.parentByTopicId,
    );

    final topicNodes = <TopicNode>[];
    for (var i = 0; i < sortedRawTopics.length; i++) {
      final raw = sortedRawTopics[i];
      topicNodes.add(TopicNode(
        id: raw.id,
        name: raw.name,
        isManual: raw.isManual,
        parentId: safeParents[raw.id],
        order: i,
        isMuted: raw.isMuted,
        noteIds: raw.noteIds,
      ));
    }

    // Build per-note insights.
    final insightsByNoteId = <String, NoteInsights>{};
    for (final note in notes) {
      final keywords = (noteKeywordKeys[note.noteId] ?? const <String>[])
          .map((k) => displayFormByKey[k] ?? k)
          .toList(growable: false);
      final summary = _buildSummary(
        note: note,
        cleanedOcr: noteCleanedOcr[note.noteId] ?? '',
        termScores: noteTfIdf[note.noteId] ?? const {},
      );
      insightsByNoteId[note.noteId] = NoteInsights(
        noteId: note.noteId,
        keywords: keywords,
        summary: summary,
        manualTopics: List.unmodifiable(noteManualTopics[note.noteId] ?? const []),
        autoTopics: List.unmodifiable(activeAutoTopicsByNoteId[note.noteId] ?? const []),
        diagramPages: List.unmodifiable(note.diagramPages),
      );
    }

    return CorpusClassification(
      insightsByNoteId: Map.unmodifiable(insightsByNoteId),
      topics: List.unmodifiable(topicNodes),
    );
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  static double _zoneTf(int? count, double weight) {
    if (count == null || count <= 0) return 0.0;
    return weight * (1.0 + 0.5 * math.log(count));
  }

  static Map<String, int> _countTokens(
    String text,
    Map<String, String> displayFormByKey,
    Map<String, int> displayScoreByKey,
  ) {
    final counts = <String, int>{};
    for (final token in tokenize(text)) {
      final key = token.toLowerCase();
      counts[key] = (counts[key] ?? 0) + 1;

      final casingScore = _displayCasingScore(token);
      final prevScore = displayScoreByKey[key] ?? -1;
      if (casingScore > prevScore) {
        displayFormByKey[key] = token;
        displayScoreByKey[key] = casingScore;
      }
    }
    return counts;
  }

  /// Prefers mixed-case / CamelCase / technical uppercase over all-lowercase
  /// (e.g. `FlashAttention` > `flashattention`, `Raft` > `raft`, `GPT-4` > `gpt-4`).
  static int _displayCasingScore(String token) {
    var hasUpper = false;
    var hasLower = false;
    for (final rune in token.runes) {
      if (rune >= 0x41 && rune <= 0x5A) hasUpper = true;
      if (rune >= 0x61 && rune <= 0x7A) hasLower = true;
    }
    if (hasUpper && hasLower) return 3;
    if (hasUpper) return 2;
    return 1;
  }

  static List<String> _selectDistinctKeywords(
    List<String> rankedKeys,
    int limit,
  ) {
    final selected = <String>[];
    for (final candidate in rankedKeys) {
      if (selected.length >= limit) break;
      final isSubstringOfSelected = selected.any(
        (chosen) => chosen.contains(candidate) || candidate.contains(chosen),
      );
      if (isSubstringOfSelected) continue;
      selected.add(candidate);
    }
    return selected;
  }

  static String? _extractManualTopicFromTag(String rawTag) {
    final trimmed = rawTag.trim();
    if (trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('topic:')) {
      final name = trimmed.substring(6).trim();
      return name.isEmpty ? null : name;
    }
    if (lower.startsWith('nlm:')) {
      final name = trimmed.substring(4).trim();
      return name.isEmpty ? null : name;
    }
    // Accept plain user tags (e.g. '算法', '数学', 'Work') as manual topics too.
    if (trimmed.startsWith('_') || lower.startsWith('sys:')) return null;
    return trimmed;
  }

  static Map<String, String> _resolveSafeParents(
    Set<String> validTopicIds,
    Map<String, String> rawParents,
  ) {
    final resolved = <String, String>{};
    for (final id in validTopicIds) {
      final parent = rawParents[id];
      if (parent == null || parent == id || !validTopicIds.contains(parent)) {
        continue;
      }
      // Verify no cycle exists along the ancestor chain.
      var cursor = parent;
      final visited = <String>{id};
      var hasCycle = false;
      while (true) {
        if (!visited.add(cursor)) {
          hasCycle = true;
          break;
        }
        final next = rawParents[cursor];
        if (next == null || !validTopicIds.contains(next)) break;
        cursor = next;
      }
      if (!hasCycle) {
        resolved[id] = parent;
      }
    }
    return resolved;
  }

  static String _buildSummary({
    required NoteTextSignal note,
    required String cleanedOcr,
    required Map<String, double> termScores,
  }) {
    final segments = <String>[];
    final seenLower = <String>{};

    void addSegment(String raw) {
      final cleaned = raw.trim().replaceAll(_wsRe, ' ');
      if (cleaned.isEmpty) return;
      final lower = cleaned.toLowerCase();
      if (seenLower.any((s) => s.contains(lower) || lower.contains(s))) return;
      seenLower.add(lower);
      segments.add(cleaned);
    }

    for (final h in note.headings) {
      if (segments.length >= 2) break;
      addSegment(h);
    }
    for (final hl in note.highlightedLines) {
      if (segments.length >= 2) break;
      addSegment(hl);
    }

    if (segments.length < 2) {
      final bestLine = _bestTfIdfSentence(
        '${note.typedText}\n$cleanedOcr',
        termScores,
        seenLower,
      );
      if (bestLine != null) {
        addSegment(bestLine);
      }
    }

    if (segments.isEmpty) {
      return _truncate(note.noteTitle.trim(), _maxSummaryChars);
    }
    return _truncate(segments.join(' · '), _maxSummaryChars);
  }

  static String? _bestTfIdfSentence(
    String text,
    Map<String, double> termScores,
    Set<String> alreadyCovered,
  ) {
    String? bestLine;
    var bestScore = -1.0;

    for (final raw in text.split(_sentenceSplitRe)) {
      final line = raw.trim().replaceAll(_wsRe, ' ');
      if (line.length < 4) continue;
      final lower = line.toLowerCase();
      if (alreadyCovered.any((s) => s.contains(lower) || lower.contains(s))) {
        continue;
      }
      final tokens = tokenize(line);
      if (tokens.isEmpty) continue;
      final seenTerms = <String>{};
      var score = 0.0;
      for (final t in tokens) {
        final key = t.toLowerCase();
        if (seenTerms.add(key)) {
          score += termScores[key] ?? 0.0;
        }
      }
      // Normalize slightly so ultra-long noisy lines don't automatically win.
      final normalized = score / math.sqrt(tokens.length);
      if (normalized > bestScore) {
        bestScore = normalized;
        bestLine = line;
      }
    }
    return bestLine;
  }

  static String _truncate(String text, int maxChars) {
    if (text.length <= maxChars) return text;
    return '${text.substring(0, maxChars - 1).trimRight()}…';
  }

  static List<String> _splitCjkByGlue(String run) {
    final segments = <String>[];
    final buf = StringBuffer();
    for (var i = 0; i < run.length; i++) {
      final ch = run[i];
      if (_zhGlueChars.contains(ch)) {
        if (buf.isNotEmpty) {
          segments.add(buf.toString());
          buf.clear();
        }
      } else {
        buf.write(ch);
      }
    }
    if (buf.isNotEmpty) {
      segments.add(buf.toString());
    }
    return segments;
  }

  static bool _isPureCjk(String s) {
    if (s.isEmpty) return false;
    for (final rune in s.runes) {
      if (!_isCjkRune(rune)) return false;
    }
    return true;
  }

  static bool _isCjkRune(int rune) =>
      (rune >= 0x4E00 && rune <= 0x9FFF) ||
      (rune >= 0x3400 && rune <= 0x4DBF);

  static bool _isLatinOrDigitRune(int rune) =>
      (rune >= 0x41 && rune <= 0x5A) ||
      (rune >= 0x61 && rune <= 0x7A) ||
      (rune >= 0x30 && rune <= 0x39);

  static bool _isWhitespaceRune(int rune) =>
      rune == 0x20 || rune == 0x09 || rune == 0x0A || rune == 0x0D;
}

class _RawTopic {
  final String id;
  final String name;
  final bool isManual;
  final bool isMuted;
  final List<String> noteIds;

  const _RawTopic({
    required this.id,
    required this.name,
    required this.isManual,
    required this.isMuted,
    required this.noteIds,
  });
}
