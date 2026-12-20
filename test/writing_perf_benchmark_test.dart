import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:inklus/logic/canvas_controller.dart';
import 'package:inklus/models/note.dart';
import 'package:inklus/models/page.dart';
import 'package:inklus/models/stroke.dart';
import 'package:inklus/services/inklus_format.dart';
import 'package:inklus/services/storage_service.dart';
import 'package:inklus/services/version_history_service.dart';

Note _buildRealisticNote({int strokeCount = 150, int pointsPerStroke = 80}) {
  final strokes = <Stroke>[];
  for (var i = 0; i < strokeCount; i++) {
    final pts = <StrokePoint>[];
    final yBase = 40.0 + (i % 30) * 28.0;
    for (var j = 0; j < pointsPerStroke; j++) {
      pts.add(StrokePoint(
        30.0 + j * 4.5,
        yBase + sin(j * 0.25) * 6.0,
        0.5 + (j % 5) * 0.08,
      ));
    }
    strokes.add(Stroke(
      id: 's_$i',
      tool: ToolType.pen,
      colorValue: 0xFF1A1A1A,
      size: 2.5,
      points: pts,
    ));
  }
  final now = DateTime.now();
  return Note(
    id: 'bench_note_1',
    title: 'Benchmark Note',
    createdAt: now,
    updatedAt: now,
    pages: [
      Page.blank(id: 'p1', name: 'Página 1')..strokes.addAll(strokes),
    ],
  );
}

/// Measures the maximum single synchronous block (ms) on the current isolate's
/// event loop while [action] executes.
Future<({int maxStallMs, int totalMs})> _measureMainIsolateStall(
  Future<void> Function() action,
) async {
  var maxStallUs = 0;
  var lastTick = DateTime.now().microsecondsSinceEpoch;
  final timer = Timer.periodic(const Duration(milliseconds: 4), (_) {
    final now = DateTime.now().microsecondsSinceEpoch;
    final gap = now - lastTick;
    if (gap > maxStallUs) maxStallUs = gap;
    lastTick = now;
  });
  final sw = Stopwatch()..start();
  await action();
  sw.stop();
  final endNow = DateTime.now().microsecondsSinceEpoch;
  final finalGap = endNow - lastTick;
  if (finalGap > maxStallUs) maxStallUs = finalGap;
  timer.cancel();
  return (maxStallMs: (maxStallUs / 1000).round(), totalMs: sw.elapsedMilliseconds);
}

int _median(List<int> xs) {
  final s = [...xs]..sort();
  return s[s.length ~/ 2];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Writing hot-path & background I/O benchmark (5 runs)', () async {
    final tmp = await Directory.systemTemp.createTemp('inklus_bench_');
    addTearDown(() => tmp.delete(recursive: true));

    final storage = StorageService(baseDir: tmp);
    final versions = VersionHistoryService(storage: storage);
    final note = _buildRealisticNote(strokeCount: 150, pointsPerStroke: 80); // 12,000 points
    await storage.saveNote('nb_bench', note);

    final saveStalls = <int>[];
    final zipStalls = <int>[];
    final snapStalls = <int>[];

    for (var i = 0; i < 5; i++) {
      final r1 = await _measureMainIsolateStall(() async {
        await storage.saveNote('nb_bench', note, updateIndex: false);
      });
      saveStalls.add(r1.maxStallMs);

      late int zipBytes;
      final r2 = await _measureMainIsolateStall(() async {
        final bytes = await InklusFormat.exportNoteBytes(note);
        zipBytes = bytes.length;
      });
      expect(zipBytes, greaterThan(1000));
      zipStalls.add(r2.maxStallMs);

      final r3 = await _measureMainIsolateStall(() async {
        await versions.snapshot(note, force: true);
      });
      snapStalls.add(r3.maxStallMs);
    }

    // Measure global CanvasController notifications during 100 pointer moves.
    final ctrl = CanvasController(storage, initial: note, notebookId: 'nb_bench');
    var globalNotifyCount = 0;
    ctrl.addListener(() => globalNotifyCount++);

    ctrl.beginStroke(const Offset(50, 50), 0.5, tool: ToolType.pen);
    globalNotifyCount = 0; // count only moves
    for (var i = 1; i <= 100; i++) {
      ctrl.addStrokePoint(Offset(50 + i * 2.0, 50 + sin(i * 0.2) * 5.0), 0.5);
    }
    final moveGlobalNotifies = globalNotifyCount;
    ctrl.endStroke();
    ctrl.dispose();

    // ignore: avoid_print
    print('BENCH_RESULTS:');
    // ignore: avoid_print
    print('  saveNote maxStallMs: median=${_median(saveStalls)}ms range=${saveStalls.reduce(min)}..${saveStalls.reduce(max)}ms runs=$saveStalls');
    // ignore: avoid_print
    print('  exportNoteBytes(ZIP) maxStallMs: median=${_median(zipStalls)}ms range=${zipStalls.reduce(min)}..${zipStalls.reduce(max)}ms runs=$zipStalls');
    // ignore: avoid_print
    print('  versionSnapshot(gzip) maxStallMs: median=${_median(snapStalls)}ms range=${snapStalls.reduce(min)}..${snapStalls.reduce(max)}ms runs=$snapStalls');
    // ignore: avoid_print
    print('  addStrokePoint(100 moves) globalNotifyListeners: $moveGlobalNotifies');
  });
}
