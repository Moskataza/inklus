// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:math' as math;
import 'dart:ui';

import '../models/page.dart';
import '../models/stroke.dart';

/// Visual emphasis cues detected geometrically from vector ink strokes.
enum InkEmphasisKind { heading, highlighted, accented, boxed }

/// A single horizontal line of handwriting strokes with its bounds and emphasis.
class InkLineCluster {
  final List<Stroke> strokes;
  final Rect bounds;
  final Set<InkEmphasisKind> emphasis;
  final double averageHeight;

  const InkLineCluster({
    required this.strokes,
    required this.bounds,
    required this.emphasis,
    required this.averageHeight,
  });
}

/// Result of geometric ink segmentation and emphasis analysis for a [Page].
class PageInkAnalysis {
  final List<InkLineCluster> lines;
  final bool hasDiagram;
  final int diagramStrokeCount;
  final int textStrokeCount;

  const PageInkAnalysis({
    required this.lines,
    required this.hasDiagram,
    required this.diagramStrokeCount,
    required this.textStrokeCount,
  });
}

/// Returns true if [argb] is a warm, high-saturation accent ink color
/// (red, crimson, orange, magenta) rather than neutral black, gray, or blue ink.
bool isAccentInkColor(int argb) {
  final r = ((argb >> 16) & 0xFF) / 255.0;
  final g = ((argb >> 8) & 0xFF) / 255.0;
  final b = (argb & 0xFF) / 255.0;

  final cMax = math.max(r, math.max(g, b));
  final cMin = math.min(r, math.min(g, b));
  final delta = cMax - cMin;

  final value = cMax;
  final saturation = cMax == 0.0 ? 0.0 : delta / cMax;

  if (saturation < 0.45 || value < 0.35 || delta == 0.0) {
    return false;
  }

  double hue;
  if (cMax == r) {
    hue = 60.0 * (((g - b) / delta) % 6.0);
  } else if (cMax == g) {
    hue = 60.0 * (((b - r) / delta) + 2.0);
  } else {
    hue = 60.0 * (((r - g) / delta) + 4.0);
  }
  if (hue < 0.0) hue += 360.0;

  return hue <= 40.0 || hue >= 300.0;
}

/// Pure-Dart vector ink geometric segmenter and visual emphasis analyzer.
class InkSegmenter {
  const InkSegmenter._();

  static const Set<ToolType> _nonDrawingTools = {
    ToolType.eraser,
    ToolType.select,
    ToolType.lasso,
    ToolType.bucket,
    ToolType.text,
    ToolType.tape,
  };

  /// Convenience alias for [isAccentInkColor].
  static bool isAccentColor(int argb) => isAccentInkColor(argb);

  /// Analyzes [page] into ordered handwriting [InkLineCluster]s, visual
  /// emphasis cues, and diagram presence.
  static PageInkAnalysis analyzePage(Page page, {Size? sheetSize}) {
    final effectiveSize = sheetSize ?? page.template.sheetSize;
    final sheetW = effectiveSize.width;
    final sheetH = effectiveSize.height;

    final highlightRects = <Rect>[];
    final boxShapeRects = <Rect>[];
    final textStrokes = <_IndexedStroke>[];
    var diagramStrokeCount = 0;

    for (var idx = 0; idx < page.strokes.length; idx++) {
      final stroke = page.strokes[idx];
      if (stroke.points.isEmpty) continue;
      if (_nonDrawingTools.contains(stroke.tool)) continue;

      if (stroke.tool == ToolType.highlighter) {
        highlightRects.add(stroke.paintBounds);
        continue;
      }

      if (stroke.shapeType != null) {
        diagramStrokeCount++;
        if (stroke.shapeType == 'rectangle' || stroke.shapeType == 'circle') {
          boxShapeRects.add(stroke.paintBounds);
        }
        continue;
      }

      final pb = stroke.pointBounds;
      final isLargeDrawing =
          pb.width > sheetW * 0.45 && pb.height > sheetH * 0.25;
      final isHorizontalDivider = pb.width > sheetW * 0.50 && pb.height < 12.0;
      final isVerticalDivider = pb.height > sheetH * 0.50 && pb.width < 12.0;

      if (isLargeDrawing || isHorizontalDivider || isVerticalDivider) {
        diagramStrokeCount++;
        continue;
      }

      textStrokes.add(_IndexedStroke(stroke, idx, pb));
    }

    final hasDiagram = diagramStrokeCount >= 2 || page.images.isNotEmpty;

    if (textStrokes.isEmpty) {
      return PageInkAnalysis(
        lines: const [],
        hasDiagram: hasDiagram,
        diagramStrokeCount: diagramStrokeCount,
        textStrokeCount: 0,
      );
    }

    // Use 75th-percentile stroke height with a floor of 18.0 so thin
    // horizontal strokes (e.g. Chinese '一' / dots '丶') do not collapse
    // vertical tolerance and split multi-part characters into separate lines,
    // while wide cursive strokes do not inflate vertical gap across lines.
    final strokeHeights = [
      for (final item in textStrokes)
        math.max(item.bounds.height, item.stroke.size),
    ]..sort();
    final charScale = math.max(18.0, _percentile(strokeHeights, 0.75));
    final maxVerticalGap = 0.50 * charScale;

    // Sort strokes by vertical center, then original writing order.
    final sortedByY = List<_IndexedStroke>.of(textStrokes)
      ..sort((a, b) {
        final aCy = (a.bounds.top + a.bounds.bottom) * 0.5;
        final bCy = (b.bounds.top + b.bounds.bottom) * 0.5;
        final cmp = aCy.compareTo(bCy);
        if (cmp != 0) return cmp;
        return a.originalIndex.compareTo(b.originalIndex);
      });

    // Group strokes into horizontal rows.
    final rawRows = <_RawRow>[];
    for (final item in sortedByY) {
      final pb = item.bounds;
      if (rawRows.isEmpty) {
        rawRows.add(_RawRow(item, pb));
        continue;
      }

      final current = rawRows.last;
      final overlapsVertically =
          pb.top <= current.bottom && pb.bottom >= current.top;
      final verticalGap = pb.top - current.bottom;
      final overlapsHorizontally =
          pb.left <= current.right && pb.right >= current.left;
      final allowedGap =
          overlapsHorizontally ? math.max(maxVerticalGap, 12.0) : maxVerticalGap;

      if (overlapsVertically || verticalGap <= allowedGap) {
        current.add(item, pb);
      } else {
        rawRows.add(_RawRow(item, pb));
      }
    }

    // Within each row, group horizontally overlapping/adjacent strokes into
    // character/word clusters so ML Kit Digital Ink receives authentic
    // chronological stroke order inside every character, while separate
    // clusters on the same line still read left-to-right.
    final clusterGap = 0.35 * charScale;
    final preliminary = <_PrelimLine>[];
    for (final row in rawRows) {
      final byLeft = List<_IndexedStroke>.of(row.items)
        ..sort((a, b) {
          final cmp = a.bounds.left.compareTo(b.bounds.left);
          if (cmp != 0) return cmp;
          return a.originalIndex.compareTo(b.originalIndex);
        });

      final clusters = <List<_IndexedStroke>>[];
      var currentCluster = <_IndexedStroke>[];
      var clusterRight = double.negativeInfinity;

      for (final item in byLeft) {
        if (currentCluster.isEmpty) {
          currentCluster.add(item);
          clusterRight = item.bounds.right;
        } else if (item.bounds.left <= clusterRight + clusterGap) {
          currentCluster.add(item);
          if (item.bounds.right > clusterRight) {
            clusterRight = item.bounds.right;
          }
        } else {
          clusters.add(currentCluster);
          currentCluster = [item];
          clusterRight = item.bounds.right;
        }
      }
      if (currentCluster.isNotEmpty) {
        clusters.add(currentCluster);
      }

      final orderedStrokes = <Stroke>[];
      for (final cluster in clusters) {
        cluster.sort((a, b) => a.originalIndex.compareTo(b.originalIndex));
        for (final item in cluster) {
          orderedStrokes.add(item.stroke);
        }
      }

      var heightSum = 0.0;
      for (final s in orderedStrokes) {
        heightSum += math.max(s.pointBounds.height, s.size);
      }
      final avgHeight = heightSum / orderedStrokes.length;
      final bounds = Rect.fromLTRB(row.left, row.top, row.right, row.bottom);
      final effectiveHeight = math.max(bounds.height, avgHeight);

      preliminary.add(_PrelimLine(
        strokes: List<Stroke>.unmodifiable(orderedStrokes),
        bounds: bounds,
        averageHeight: avgHeight,
        effectiveHeight: effectiveHeight,
      ));
    }

    // Ensure lines are ordered top-to-bottom, left-to-right.
    preliminary.sort((a, b) {
      final cmp = a.bounds.top.compareTo(b.bounds.top);
      if (cmp != 0) return cmp;
      return a.bounds.left.compareTo(b.bounds.left);
    });

    final lineHeights = [for (final l in preliminary) l.effectiveHeight]..sort();
    final medianLineHeight = _median(lineHeights);

    final lines = <InkLineCluster>[];
    for (var i = 0; i < preliminary.length; i++) {
      final line = preliminary[i];
      final emphasis = <InkEmphasisKind>{};

      // Highlighted: >= 25% of line area overlaps with any highlight rect.
      if (_matchesAnyOverlap(line.bounds, highlightRects, 0.25)) {
        emphasis.add(InkEmphasisKind.highlighted);
      }

      // Boxed: enclosed by or >= 60% overlap with any rectangle/circle shape.
      if (_isBoxed(line.bounds, boxShapeRects)) {
        emphasis.add(InkEmphasisKind.boxed);
      }

      // Accented: >= 50% of strokes use a warm/high-saturation accent color.
      var accentCount = 0;
      for (final s in line.strokes) {
        if (isAccentInkColor(s.colorValue)) accentCount++;
      }
      if (accentCount * 2 >= line.strokes.length) {
        emphasis.add(InkEmphasisKind.accented);
      }

      // Heading: tall relative to median line height.
      if (medianLineHeight > 0.0 && preliminary.length >= 2) {
        final isTallAmongMany = preliminary.length >= 3 &&
            line.effectiveHeight >= 1.4 * medianLineHeight;
        final isTopTitle =
            i == 0 && line.effectiveHeight >= 1.25 * medianLineHeight;
        if (isTallAmongMany || isTopTitle) {
          emphasis.add(InkEmphasisKind.heading);
        }
      }

      lines.add(InkLineCluster(
        strokes: line.strokes,
        bounds: line.bounds,
        emphasis: Set<InkEmphasisKind>.unmodifiable(emphasis),
        averageHeight: line.averageHeight,
      ));
    }

    return PageInkAnalysis(
      lines: List<InkLineCluster>.unmodifiable(lines),
      hasDiagram: hasDiagram,
      diagramStrokeCount: diagramStrokeCount,
      textStrokeCount: textStrokes.length,
    );
  }

  static double _median(List<double> sorted) {
    if (sorted.isEmpty) return 0.0;
    final mid = sorted.length ~/ 2;
    if (sorted.length.isOdd) return sorted[mid];
    return (sorted[mid - 1] + sorted[mid]) * 0.5;
  }

  static double _percentile(List<double> sorted, double p) {
    if (sorted.isEmpty) return 0.0;
    final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  /// Ensures a non-zero area rect for overlap math on flat/dot lines.
  static Rect _nonZeroRect(Rect r) {
    final w = r.width < 1.0 ? 1.0 : r.width;
    final h = r.height < 1.0 ? 1.0 : r.height;
    return Rect.fromLTWH(r.left, r.top, w, h);
  }

  static double _overlapRatio(Rect target, Rect other) {
    final normTarget = _nonZeroRect(target);
    final intersection = normTarget.intersect(other);
    if (intersection.width <= 0.0 || intersection.height <= 0.0) return 0.0;
    final targetArea = normTarget.width * normTarget.height;
    if (targetArea <= 0.0) return 0.0;
    return (intersection.width * intersection.height) / targetArea;
  }

  static bool _matchesAnyOverlap(Rect target, List<Rect> rects, double threshold) {
    for (final r in rects) {
      if (_overlapRatio(target, r) >= threshold) return true;
    }
    return false;
  }

  static bool _isBoxed(Rect target, List<Rect> boxRects) {
    for (final box in boxRects) {
      final enclosed = box.left <= target.left &&
          box.top <= target.top &&
          box.right >= target.right &&
          box.bottom >= target.bottom;
      if (enclosed || _overlapRatio(target, box) >= 0.60) {
        return true;
      }
    }
    return false;
  }
}

class _IndexedStroke {
  final Stroke stroke;
  final int originalIndex;
  final Rect bounds;

  const _IndexedStroke(this.stroke, this.originalIndex, this.bounds);
}

class _RawRow {
  final List<_IndexedStroke> items;
  double left;
  double top;
  double right;
  double bottom;

  _RawRow(_IndexedStroke first, Rect bounds)
      : items = [first],
        left = bounds.left,
        top = bounds.top,
        right = bounds.right,
        bottom = bounds.bottom;

  void add(_IndexedStroke item, Rect bounds) {
    items.add(item);
    if (bounds.left < left) left = bounds.left;
    if (bounds.top < top) top = bounds.top;
    if (bounds.right > right) right = bounds.right;
    if (bounds.bottom > bottom) bottom = bounds.bottom;
  }
}

class _PrelimLine {
  final List<Stroke> strokes;
  final Rect bounds;
  final double averageHeight;
  final double effectiveHeight;

  const _PrelimLine({
    required this.strokes,
    required this.bounds,
    required this.averageHeight,
    required this.effectiveHeight,
  });
}
