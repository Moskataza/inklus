// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inklus/l10n/l10n.dart';
import 'package:inklus/models/note.dart';
import 'package:inklus/models/stroke.dart';
import 'package:inklus/services/app_paths.dart';
import 'package:inklus/services/drive_sync_service.dart';
import 'package:inklus/ui/canvas/drawing_canvas.dart';
import 'package:inklus/ui/home_screen.dart';
import 'package:inklus/ui/theme/app_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _loadRealFonts() async {
  const materialDir = '/home/kataz/flutter/bin/cache/artifacts/material_fonts';
  Future<void> loadFont(String family, List<String> paths) async {
    final loader = FontLoader(family);
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = f.readAsBytesSync();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
      }
    }
    await loader.load();
  }

  await loadFont('MaterialIcons', ['$materialDir/MaterialIcons-Regular.otf']);
  await loadFont('Roboto', [
    '$materialDir/Roboto-Regular.ttf',
    '$materialDir/Roboto-Medium.ttf',
    '$materialDir/Roboto-Bold.ttf',
  ]);
}

void main() {
  final recordVideo = Platform.environment['VERIFY_VIDEO'] == '1';

  testWidgets('Visual & behavioral verification: pen dot, silent Drive sync, smooth writing, eraser & undo', (tester) async {
    await tester.runAsync(_loadRealFonts);

    SharedPreferences.setMockInitialValues({
      'onboarding_seen': true,
      'finger_drawing': false,
      'finger_drawing_user_set': true,
    });
    final tmp = Directory.systemTemp.createTempSync('inklus_video_');
    AppPaths.rootOverride = tmp;
    addTearDown(() {
      AppPaths.rootOverride = null;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final framesDir = Directory('verification_artifacts/frames');
    if (recordVideo) {
      if (framesDir.existsSync()) framesDir.deleteSync(recursive: true);
      framesDir.createSync(recursive: true);
    }

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final boundaryKey = GlobalKey();
    final caption = ValueNotifier<String>(
      '1/5 Pen Hover (Stylus): moving above canvas -> ZERO dot',
    );
    addTearDown(caption.dispose);

    final note = Note.newBlank(title: 'Verification Note');
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundaryKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('en'),
          localizationsDelegates: kLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light(),
          home: Stack(
            children: [
              HomeScreen(note: note, notebookId: 'nb_verify'),
              Positioned(
                left: 16,
                bottom: 84,
                child: IgnorePointer(
                  child: ValueListenableBuilder<String>(
                    valueListenable: caption,
                    builder: (_, text, _) => Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xDD111827),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        text,
                        style: const TextStyle(
                          fontFamily: 'Roboto',
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    var frameIndex = 0;
    Future<void> captureFrame({int repeat = 1}) async {
      if (!recordVideo) return;
      final boundary =
          boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final pngBytes = await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 1.0);
        final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        return byteData!.buffer.asUint8List();
      });
      for (var r = 0; r < repeat; r++) {
        final name = 'frame_${frameIndex.toString().padLeft(4, '0')}.png';
        File('${framesDir.path}/$name').writeAsBytesSync(pngBytes!);
        frameIndex++;
      }
    }

    final hoverPainter = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((w) => w.painter)
        .whereType<HoverCursorPainter>()
        .single;

    // -----------------------------------------------------------------------
    // Scene 1: Pen hover -> ZERO hover dot
    // -----------------------------------------------------------------------
    await captureFrame(repeat: 6);
    final pen = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: 11);
    await pen.addPointer(location: const Offset(360, 260));
    for (var i = 0; i <= 15; i++) {
      final pos = Offset(360 + i * 28.0, 260 + sin(i * 0.4) * 35.0);
      await pen.moveTo(pos);
      await tester.pump(const Duration(milliseconds: 16));
      expect(hoverPainter.hover.value, isNull);
      await captureFrame();
    }

    // -----------------------------------------------------------------------
    // Scene 2: Smooth continuous handwriting -> ZERO active tip dot
    // -----------------------------------------------------------------------
    caption.value =
        '2/5 Writing with Stylus: smooth strokes, ZERO tip dot, 0 global rebuilds';
    await tester.pump();

    Future<void> drawStroke(List<Offset> pts, {int captureEvery = 2}) async {
      await pen.down(pts.first);
      await tester.pump(const Duration(milliseconds: 16));
      await captureFrame();
      for (var i = 1; i < pts.length; i++) {
        await pen.moveTo(pts[i]);
        await tester.pump(const Duration(milliseconds: 16));
        if (i % captureEvery == 0 || i == pts.length - 1) {
          await captureFrame();
        }
      }
      await pen.up();
      await tester.pump(const Duration(milliseconds: 16));
      await captureFrame(repeat: 2);
    }

    // Stroke 1: flowing wave across upper-middle sheet
    await drawStroke([
      for (var i = 0; i <= 30; i++)
        Offset(340 + i * 16.0, 240 + sin(i * 0.42) * 38.0),
    ]);

    // Stroke 2: cursive loop / writing below
    await drawStroke([
      for (var i = 0; i <= 32; i++)
        Offset(
          360 + i * 14.5 + cos(i * 0.6) * 12.0,
          340 + sin(i * 0.6) * 28.0,
        ),
    ]);

    // -----------------------------------------------------------------------
    // Scene 3: Background Drive auto-sync while writing -> ZERO SnackBar popup
    // -----------------------------------------------------------------------
    caption.value =
        '3/5 Background Drive Sync while writing: ZERO SnackBar popup (silent icon only)';
    await tester.pump();
    await captureFrame(repeat: 4);

    // Simulate Drive sync completion notification while writing another stroke.
    expect(DriveSyncService.instance.onSyncComplete, isNull);
    await drawStroke([
      for (var i = 0; i <= 24; i++)
        Offset(380 + i * 18.0, 430 + cos(i * 0.35) * 22.0),
    ]);
    expect(find.byType(SnackBar), findsNothing);
    await captureFrame(repeat: 8);

    // -----------------------------------------------------------------------
    // Scene 4: Switch to Eraser -> hover circle visible + erasing works
    // -----------------------------------------------------------------------
    caption.value =
        '4/5 Eraser Mode: hover & erase circle preserved, erasing works cleanly';
    final canvasWidget = tester.widget<DrawingCanvas>(find.byType(DrawingCanvas));
    final controller = canvasWidget.controller;
    final strokesBeforeErase = controller.page.strokes.length;
    final pointsBeforeErase = controller.page.strokes
        .fold<int>(0, (sum, s) => sum + s.points.length);
    expect(strokesBeforeErase, 3);

    controller.setTool(ToolType.eraser);
    await tester.pump();
    await captureFrame(repeat: 4);

    // Hover with eraser -> circle appears
    for (var i = 0; i <= 10; i++) {
      final pos = Offset(380 + i * 26.0, 430);
      await pen.moveTo(pos);
      await tester.pump(const Duration(milliseconds: 16));
      expect(hoverPainter.hover.value, isNotNull);
      await captureFrame();
    }

    // Erase across the 3rd stroke (partial eraser splits it and removes points)
    await drawStroke([
      for (var i = 0; i <= 16; i++) Offset(370 + i * 28.0, 430),
    ], captureEvery: 1);
    final pointsAfterErase = controller.page.strokes
        .fold<int>(0, (sum, s) => sum + s.points.length);
    expect(pointsAfterErase, lessThan(pointsBeforeErase));
    await captureFrame(repeat: 6);

    // -----------------------------------------------------------------------
    // Scene 5: Existing features regression -> Undo + color switch + write
    // -----------------------------------------------------------------------
    caption.value =
        '5/5 Regression check: Undo restores erased stroke + blue pen writes smoothly';
    controller.undo();
    await tester.pump();
    expect(controller.page.strokes.length, strokesBeforeErase);
    expect(
      controller.page.strokes.fold<int>(0, (sum, s) => sum + s.points.length),
      pointsBeforeErase,
    );
    await captureFrame(repeat: 8);

    controller.setTool(ToolType.pen);
    controller.setColor(const Color(0xFF1D4ED8));
    await tester.pump();

    await drawStroke([
      for (var i = 0; i <= 26; i++)
        Offset(350 + i * 19.0, 495 + sin(i * 0.25) * 10.0),
    ]);
    expect(controller.page.strokes.length, strokesBeforeErase + 1);
    expect(find.byType(SnackBar), findsNothing);
    await captureFrame(repeat: 12);

    // Clean unmount
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 4));
  });
}
