// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:ui' show Locale, Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklus/logic/ink_segmentation.dart';
import 'package:inklus/models/image_item.dart';
import 'package:inklus/models/page.dart';
import 'package:inklus/models/stroke.dart';
import 'package:inklus/services/ocr_service.dart';

Stroke _boxStroke({
  required String id,
  required double left,
  required double top,
  required double width,
  required double height,
  ToolType tool = ToolType.pen,
  int colorValue = 0xFF000000,
  double size = 3.0,
  String? shapeType,
}) {
  return Stroke(
    id: id,
    tool: tool,
    colorValue: colorValue,
    size: size,
    shapeType: shapeType,
    points: [
      StrokePoint(left, top, 0.5),
      StrokePoint(left + width, top, 0.5),
      StrokePoint(left + width, top + height, 0.5),
      StrokePoint(left, top + height, 0.5),
    ],
  );
}

Stroke _lineStroke({
  required String id,
  required double x1,
  required double y1,
  required double x2,
  required double y2,
  ToolType tool = ToolType.pen,
  int colorValue = 0xFF000000,
  double size = 3.0,
  String? shapeType,
}) {
  return Stroke(
    id: id,
    tool: tool,
    colorValue: colorValue,
    size: size,
    shapeType: shapeType,
    points: [
      StrokePoint(x1, y1, 0.5),
      StrokePoint(x2, y2, 0.5),
    ],
  );
}

Page _makePage(List<Stroke> strokes, {List<ImageItem>? images}) {
  final page = Page.blank(name: 'Test');
  page.strokes.addAll(strokes);
  if (images != null) page.images.addAll(images);
  return page;
}

void main() {
  group('InkSegmenter tool & shape exclusion', () {
    test('excludes highlighter, tape, eraser, non-drawing tools, and shapes', () {
      final page = _makePage([
        _boxStroke(id: 't1', left: 50, top: 100, width: 20, height: 24),
        _lineStroke(
          id: 'hl',
          x1: 40,
          y1: 112,
          x2: 120,
          y2: 112,
          tool: ToolType.highlighter,
          colorValue: 0x80FFEE58,
          size: 24,
        ),
        _lineStroke(
          id: 'tape',
          x1: 40,
          y1: 200,
          x2: 200,
          y2: 200,
          tool: ToolType.tape,
          size: 20,
        ),
        _lineStroke(
          id: 'eraser',
          x1: 10,
          y1: 10,
          x2: 50,
          y2: 50,
          tool: ToolType.eraser,
        ),
        _lineStroke(
          id: 'select',
          x1: 10,
          y1: 10,
          x2: 50,
          y2: 50,
          tool: ToolType.select,
        ),
        _boxStroke(
          id: 'shape_rect',
          left: 300,
          top: 300,
          width: 120,
          height: 80,
          shapeType: 'rectangle',
        ),
        _lineStroke(
          id: 'shape_arrow',
          x1: 420,
          y1: 340,
          x2: 520,
          y2: 340,
          shapeType: 'arrow',
        ),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.textStrokeCount, 1);
      expect(analysis.lines, hasLength(1));
      expect(analysis.lines.first.strokes.map((s) => s.id), ['t1']);
      expect(analysis.diagramStrokeCount, 2);
      expect(analysis.hasDiagram, isTrue);
    });
  });

  group('InkSegmenter line clustering & ordering', () {
    test('segments multi-line handwriting top-to-bottom and left-to-right', () {
      // Drawn intentionally out of order.
      final page = _makePage([
        // Line 3 (y: 260..284)
        _boxStroke(id: 'l3_b', left: 140, top: 260, width: 20, height: 24),
        _boxStroke(id: 'l3_a', left: 60, top: 262, width: 18, height: 22),
        // Line 1 (y: 100..124)
        _boxStroke(id: 'l1_b', left: 130, top: 102, width: 22, height: 22),
        _boxStroke(id: 'l1_a', left: 50, top: 100, width: 20, height: 24),
        // Line 2 (y: 180..204)
        _boxStroke(id: 'l2_a', left: 55, top: 180, width: 20, height: 24),
        _boxStroke(id: 'l2_c', left: 210, top: 182, width: 18, height: 22),
        _boxStroke(id: 'l2_b', left: 110, top: 180, width: 20, height: 24),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(3));
      expect(analysis.lines[0].strokes.map((s) => s.id), ['l1_a', 'l1_b']);
      expect(analysis.lines[1].strokes.map((s) => s.id), ['l2_a', 'l2_b', 'l2_c']);
      expect(analysis.lines[2].strokes.map((s) => s.id), ['l3_a', 'l3_b']);
      expect(analysis.lines[0].bounds.top, lessThan(analysis.lines[1].bounds.top));
      expect(analysis.lines[1].bounds.top, lessThan(analysis.lines[2].bounds.top));
      expect(analysis.hasDiagram, isFalse);
    });

    test('groups diacritic dots within small vertical gap into the same line', () {
      final page = _makePage([
        _boxStroke(id: 'stem', left: 50, top: 108, width: 6, height: 22),
        _boxStroke(id: 'dot', left: 52, top: 100, width: 3, height: 3),
        _boxStroke(id: 'next', left: 70, top: 106, width: 18, height: 24),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(1));
      expect(analysis.lines.first.strokes, hasLength(3));
    });

    test('preserves chronological stroke order inside a multi-stroke Chinese character and keeps horizontal strokes on one line', () {
      // Simulate Chinese '三' + '中' with thin horizontal strokes (height 2px)
      // whose inner strokes start at different X positions.
      final page = _makePage([
        // '三': three horizontal strokes stacked vertically (y = 100, 112, 124)
        _lineStroke(id: 's1_top', x1: 54, y1: 100, x2: 74, y2: 101),
        _lineStroke(id: 's2_mid', x1: 56, y1: 112, x2: 72, y2: 113),
        _lineStroke(id: 's3_bot', x1: 50, y1: 124, x2: 78, y2: 125),
        // '中': stroke 1 left vertical (x=100), stroke 2 top-right (x=100..124),
        // stroke 3 bottom (x=102..122), stroke 4 center vertical (x=112)
        _lineStroke(id: 'z1_left', x1: 100, y1: 104, x2: 100, y2: 120),
        _lineStroke(id: 'z2_topRight', x1: 100, y1: 104, x2: 124, y2: 120),
        _lineStroke(id: 'z3_bot', x1: 102, y1: 120, x2: 122, y2: 120),
        _lineStroke(id: 'z4_mid', x1: 112, y1: 96, x2: 112, y2: 132),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(1));
      // Original stroke order within '三' and within '中' must be preserved!
      expect(
        analysis.lines.first.strokes.map((s) => s.id).toList(),
        ['s1_top', 's2_mid', 's3_bot', 'z1_left', 'z2_topRight', 'z3_bot', 'z4_mid'],
      );
    });
  });

  group('OcrService.resolveLanguageCode', () {
    test('picks zh-Hani when Chinese is in preferred OS locales even if primary is en', () {
      expect(
        OcrService.resolveLanguageCode(
          preferredLocales: const [Locale('en', 'US'), Locale('zh', 'CN')],
        ),
        'zh-Hani',
      );
      expect(
        OcrService.resolveLanguageCode(
          preferredLocales: const [Locale('en', 'US'), Locale('es', 'ES')],
        ),
        'en',
      );
    });
  });

  group('Tier 1 HWR upgrades (columns, underlines, WritingArea normalization, post-processing)', () {
    test('excludes freehand underline beneath text and marks the line as highlighted', () {
      final page = _makePage([
        _boxStroke(id: 'w1', left: 50, top: 100, width: 22, height: 24),
        _boxStroke(id: 'w2', left: 82, top: 100, width: 22, height: 24),
        _boxStroke(id: 'w3', left: 114, top: 100, width: 22, height: 24),
        // Long flat underline directly underneath y=128
        _lineStroke(id: 'ul', x1: 48, y1: 129, x2: 140, y2: 130),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(1));
      expect(analysis.lines.first.strokes.map((s) => s.id), ['w1', 'w2', 'w3']);
      expect(analysis.lines.first.emphasis, contains(InkEmphasisKind.highlighted));
    });

    test('splits multi-line 2-column layout left-column-first without fusing columns', () {
      final page = _makePage([
        // Left column (x: 50..120, 2 lines at y=100 and y=180)
        _boxStroke(id: 'L1', left: 50, top: 100, width: 60, height: 24),
        _boxStroke(id: 'L2', left: 50, top: 180, width: 60, height: 24),
        // Right column (x: 500..570, 2 lines at y=100 and y=180)
        _boxStroke(id: 'R1', left: 500, top: 100, width: 60, height: 24),
        _boxStroke(id: 'R2', left: 500, top: 180, width: 60, height: 24),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(4));
      expect(
        analysis.lines.map((l) => l.strokes.first.id).toList(),
        ['L1', 'L2', 'R1', 'R2'],
      );
    });

    test('normalizes strokes to tight WritingArea origin with realistic timestamps and dot preservation', () {
      final s1 = Stroke(
        id: 's1',
        tool: ToolType.pen,
        colorValue: 0xFF000000,
        size: 3.0,
        points: const [
          StrokePoint(500, 800, 0.5),
          StrokePoint(500, 800, 0.5), // duplicate point
          StrokePoint(530, 820, 0.5),
        ],
      );
      final dot = Stroke(
        id: 'dot',
        tool: ToolType.pen,
        colorValue: 0xFF000000,
        size: 3.0,
        points: const [StrokePoint(545, 805, 0.5)],
      );

      final norm = OcrService.normalizeStrokesForWritingArea(
        [s1, dot],
        bounds: const Rect.fromLTRB(500, 800, 545, 820),
        charScale: 24.0,
      );

      expect(norm.inkStrokes, hasLength(2));
      // Translated near (0,0) + padding, not raw (500, 800)
      expect(norm.inkStrokes.first.points.first.x, lessThan(40));
      expect(norm.inkStrokes.first.points.first.y, lessThan(40));
      // Tight single-line WritingArea (not 1191x1684 sheet)
      expect(norm.writingArea.height, lessThan(80));
      // Duplicate removed, realistic dt >= 4ms
      expect(norm.inkStrokes.first.points, hasLength(2));
      expect(
        norm.inkStrokes.first.points[1].t - norm.inkStrokes.first.points[0].t,
        greaterThanOrEqualTo(4),
      );
      // Single-point dot preserved as 2-point micro-stroke with >= 60ms pen-up gap
      expect(norm.inkStrokes[1].points, hasLength(2));
      expect(
        norm.inkStrokes[1].points.first.t - norm.inkStrokes.first.points.last.t,
        greaterThanOrEqualTo(60),
      );
    });

    test('postProcessOcrLine collapses spurious CJK spaces while preserving English spaces', () {
      expect(
        OcrService.postProcessOcrLine('  分 布 式   共 识  与 Flash Attention 原理  '),
        '分布式共识与 Flash Attention 原理',
      );
    });
  });

  group('InkSegmenter emphasis detection', () {
    test('detects highlighted when highlighter overlaps >= 25% of line area', () {
      final page = _makePage([
        // Line 1: x 50..250, y 100..124
        _boxStroke(id: 'l1_a', left: 50, top: 100, width: 80, height: 24),
        _boxStroke(id: 'l1_b', left: 150, top: 100, width: 100, height: 24),
        // Highlighter covering left half of Line 1 (~50% overlap)
        _lineStroke(
          id: 'hl1',
          x1: 50,
          y1: 112,
          x2: 150,
          y2: 112,
          tool: ToolType.highlighter,
          colorValue: 0x80FFEE58,
          size: 20,
        ),
        // Line 2: unhighlighted
        _boxStroke(id: 'l2_a', left: 50, top: 180, width: 180, height: 24),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(2));
      expect(analysis.lines[0].emphasis, contains(InkEmphasisKind.highlighted));
      expect(analysis.lines[1].emphasis, isNot(contains(InkEmphasisKind.highlighted)));
    });

    test('detects boxed when a rectangle shape encloses a text line', () {
      final page = _makePage([
        // Text inside box: x 100..240, y 120..144
        _boxStroke(id: 't1', left: 100, top: 120, width: 60, height: 24),
        _boxStroke(id: 't2', left: 180, top: 120, width: 60, height: 24),
        // Enclosing rectangle shape: x 85..255, y 105..160
        _boxStroke(
          id: 'box',
          left: 85,
          top: 105,
          width: 170,
          height: 55,
          shapeType: 'rectangle',
        ),
        // Unboxed second line
        _boxStroke(id: 't3', left: 100, top: 220, width: 100, height: 24),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(2));
      expect(analysis.lines[0].emphasis, contains(InkEmphasisKind.boxed));
      expect(analysis.lines[1].emphasis, isNot(contains(InkEmphasisKind.boxed)));
    });

    test('detects accented for red/warm ink vs neutral black/blue ink', () {
      expect(isAccentInkColor(0xFFFF0000), isTrue); // red
      expect(isAccentInkColor(0xFFD32F2F), isTrue); // crimson/material red
      expect(isAccentInkColor(0xFFFF6D00), isTrue); // orange
      expect(isAccentInkColor(0xFFD81B60), isTrue); // magenta
      expect(isAccentInkColor(0xFF000000), isFalse); // black
      expect(isAccentInkColor(0xFF424242), isFalse); // dark gray
      expect(isAccentInkColor(0xFF1565C0), isFalse); // blue pen
      expect(isAccentInkColor(0xFF1A237E), isFalse); // navy

      final page = _makePage([
        // Line 1: red strokes
        _boxStroke(
          id: 'r1',
          left: 50,
          top: 100,
          width: 40,
          height: 24,
          colorValue: 0xFFD32F2F,
        ),
        _boxStroke(
          id: 'r2',
          left: 110,
          top: 100,
          width: 40,
          height: 24,
          colorValue: 0xFFD32F2F,
        ),
        // Line 2: black strokes
        _boxStroke(
          id: 'b1',
          left: 50,
          top: 180,
          width: 40,
          height: 24,
          colorValue: 0xFF111111,
        ),
        _boxStroke(
          id: 'b2',
          left: 110,
          top: 180,
          width: 40,
          height: 24,
          colorValue: 0xFF1565C0,
        ),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(2));
      expect(analysis.lines[0].emphasis, contains(InkEmphasisKind.accented));
      expect(analysis.lines[1].emphasis, isNot(contains(InkEmphasisKind.accented)));
    });

    test('detects heading for tall title line vs normal body lines', () {
      final page = _makePage([
        // Title line: height 48
        _boxStroke(id: 'title', left: 50, top: 60, width: 160, height: 48),
        // Body lines: height 24 each
        _boxStroke(id: 'b1', left: 50, top: 140, width: 160, height: 24),
        _boxStroke(id: 'b2', left: 50, top: 190, width: 160, height: 24),
        _boxStroke(id: 'b3', left: 50, top: 240, width: 160, height: 24),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.lines, hasLength(4));
      expect(analysis.lines[0].emphasis, contains(InkEmphasisKind.heading));
      expect(analysis.lines[1].emphasis, isNot(contains(InkEmphasisKind.heading)));
      expect(analysis.lines[2].emphasis, isNot(contains(InkEmphasisKind.heading)));
      expect(analysis.lines[3].emphasis, isNot(contains(InkEmphasisKind.heading)));
    });
  });

  group('InkSegmenter diagram detection', () {
    test('sets hasDiagram = true for large drawing strokes and dividers', () {
      // Default sheet size is 1191 x 1684.
      final page = _makePage([
        _boxStroke(id: 'text', left: 50, top: 60, width: 60, height: 24),
        // Large freehand diagram (> 45% width and > 25% height)
        _boxStroke(id: 'big_diag', left: 100, top: 200, width: 700, height: 500),
        // Long horizontal divider (> 50% width, height < 12)
        _lineStroke(id: 'divider', x1: 50, y1: 120, x2: 800, y2: 122),
      ]);

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.textStrokeCount, 1);
      expect(analysis.diagramStrokeCount, 2);
      expect(analysis.hasDiagram, isTrue);
    });

    test('sets hasDiagram = true when page has embedded images', () {
      final page = _makePage(
        [_boxStroke(id: 't1', left: 50, top: 60, width: 40, height: 24)],
        images: [
          ImageItem(
            id: 'img1',
            localPath: 'img.png',
            x: 400,
            y: 400,
            width: 300,
            height: 200,
          ),
        ],
      );

      final analysis = InkSegmenter.analyzePage(page);
      expect(analysis.hasDiagram, isTrue);
    });
  });

  group('OcrResult & OcrBlock structured metadata', () {
    test('preserves backwards-compatible defaults and formats structured text', () {
      const plain = OcrResult(
        text: 'Hello',
        blocks: [
          OcrBlock(text: 'Hello', x: 0, y: 0, width: 50, height: 20),
        ],
      );
      expect(plain.hasDiagram, isFalse);
      expect(plain.blocks.first.emphasis, isEmpty);
      expect(plain.formattedStructuredText, 'Hello');

      const structured = OcrResult(
        text: 'Chapter 1\nKey formula\nNote',
        hasDiagram: true,
        blocks: [
          OcrBlock(
            text: 'Chapter 1',
            x: 10,
            y: 10,
            width: 200,
            height: 44,
            emphasis: {InkEmphasisKind.heading},
          ),
          OcrBlock(
            text: 'Key formula',
            x: 10,
            y: 80,
            width: 180,
            height: 22,
            emphasis: {InkEmphasisKind.highlighted, InkEmphasisKind.boxed},
          ),
          OcrBlock(
            text: 'Note',
            x: 10,
            y: 130,
            width: 80,
            height: 22,
            emphasis: {InkEmphasisKind.accented},
          ),
        ],
      );
      expect(structured.hasDiagram, isTrue);
      expect(
        structured.formattedStructuredText,
        '# Chapter 1\nKey formula [highlighted, boxed]\nNote [accented]',
      );
    });
  });
}
