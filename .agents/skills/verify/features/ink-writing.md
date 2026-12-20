# Ink Writing & Cursor

## Sub-features
- Stylus hover over canvas in writing tools (Pen, Pencil, Highlighter, Calligraphy, Brush, Marker, Spray) shows NO dot or ring.
- Stylus active drawing in writing tools shows NO translucent circle at the stroke tip.
- Eraser tool (or inverted stylus / stylus button eraser) shows the eraser range circle on hover and while erasing.
- Continuous handwriting strokes render smoothly without rebuilding unrelated editor panels (`PagesPanel`, `LayersSidebar`, `TextEditOverlay`) on every pointer move.
- Undo, Redo, tool/color switching, and page navigation continue working.

## How to get to it (user POV)
Open any ink note in `HomeScreen`. Hover with a stylus, draw strokes, switch to eraser, erase, and undo/redo via the top toolbar.

## Driving it with flutter test
Run `flutter test test/canvas_controller_test.dart test/canvas_input_test.dart test/writing_perf_regression_test.dart` and `test/verify_video_capture_test.dart`.

## Gotchas
- `flutter_test` uses `PointerDeviceKind.stylus` for hover/draw events; verify both `onPointerHover` and `onPointerMove`.
- `CanvasGolden` tests (`test/canvas_golden_test.dart`) must still pass after cursor or caching changes.
