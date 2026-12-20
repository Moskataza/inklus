# Writing performance, silent Drive sync, and pen cursor fixes

This document explains why writing in Inklus stalled, why Google Drive sync popped up during editing, and why a dot appeared under the stylus tip. It also records the changes in v3.1.2 and the measurements that verify them.

## Why writing stalled and first strokes warped

Four mechanisms ran work on the main UI isolate during or right before a stroke.

1. Opening a note ran `VersionHistoryService.snapshot` and `SearchService.indexNote` in `HomeScreen.initState`. `VersionHistoryService.snapshot` executed `jsonEncode(note.toJson())` and `gzip.encode` on the UI isolate, which blocked the first stroke after opening a note.
2. Pausing for 600 ms between strokes triggered `CanvasController._scheduleSave`. `StorageService.saveNote` built `note.toJson()` on the UI isolate, encoded JSON on the UI isolate for notes under 20,000 points, flushed to disk, and rewrote the full notebook index on every save.
3. Every 20 seconds during editing, `HomeScreen._runRemoteSync` called `DriveSyncService.backupNote` and `InklusFormat.exportNoteBytes`. `InklusFormat.exportBytes` ran `toJson`, `jsonEncode`, and pure-Dart `ZipEncoder().encodeBytes` on the UI isolate.
4. Every stylus move in `CanvasController.addStrokePoint` called global `notifyListeners`. That call rebuilt `PagesPanel`, `LayersSidebar`, `TextEditOverlay`, and the `CanvasPainter` wrapper at 60 to 240 Hz. Lifting the pen then repainted every stroke and laid out every `TextPainter` on the page from scratch.

## How v3.1.2 isolates background work from writing

The changes move all serialization, compression, and disk writes off the UI isolate and defer them until writing pauses.

- **Local autosave.** `kSaveDebounce` in `lib/constants.dart` increased from 600 ms to 3 seconds. `CanvasController.beginStroke` cancels any pending autosave timer as soon as the stylus touches the screen. `StorageService._saveNoteRaw` runs `note.toJson()`, `jsonEncode`, and `writeAtomic` inside `Isolate.run` regardless of point count. Autosaves pass `updateIndex: false` to `StorageService.saveNote`, and `CanvasController.flush` updates the notebook index via `StorageService.touchNotebookIndex` on exit, tab switch, or app backgrounding.
- **Initial snapshot and search index.** `HomeScreen` defers `VersionHistoryService.snapshot` and `SearchService.indexNote` until 2 seconds of idle time with no active stroke. `VersionHistoryService.snapshot` runs `note.toJson()`, `jsonEncode`, `gzip.encode`, and `writeAtomic` inside `Isolate.run`.
- **Google Drive auto-sync.** `HomeScreen._remoteSyncDelay` increased from 20 seconds to 30 seconds of writing idle. `CanvasController.onWritingActivity` resets the idle timer when a stroke begins, and `_runRemoteSync` reschedules if `isDrawing` is true. `HomeScreen.didChangeAppLifecycleState` flushes pending local saves and triggers pending remote sync when the app leaves the foreground. `InklusFormat.exportBytes` runs `toJson`, `jsonEncode`, archive assembly, and `ZipEncoder().encodeBytes` inside `Isolate.run`.

## How v3.1.2 removes hot-path rebuilds and full-page repaints

`CanvasController` now exposes `activeStrokeListenable` backed by a dedicated `ValueNotifier<int>`. `addStrokePoint`, `_onHold`, and the laser trail update `activeStrokeListenable` instead of calling global `notifyListeners`.

- `DrawingCanvas` wires `ActiveLayerPainter` directly through `CustomPainter.repaint` and removes its `ListenableBuilder` wrapper. Pointer moves trigger zero widget rebuilds.
- `CanvasController._trackHold` replaces per-move `Timer` cancellation and allocation with a single 150 ms periodic tick counter while a stroke is active.
- `CommittedPagePictureCache` in `lib/ui/canvas/drawing_canvas.dart` caches finite single-layer pages as a `ui.Picture` in world coordinates. Appending one stroke composes onto the cached picture in O(1) and flattens every 32 strokes.
- `_paintTextItem` in `lib/ui/canvas/world_painter.dart` caches laid-out `TextPainter` instances in a 64-entry LRU map and disposes evicted entries.

## Silent Google Drive notifications

`HomeScreen` no longer registers `DriveSyncService.instance.onSyncComplete` to show a bottom `SnackBar`. Background sync updates only the top-bar cloud icon in `HomeScreen._buildCloudButton`. Manual sync in `HomeScreen._backupNow` still displays one confirmation `SnackBar` on success and an error `SnackBar` on failure, without the previous duplicate notification.

## Pen hover and active tip dots

`HoverCursorPainter` and `_onPointerHover` in `lib/ui/canvas/drawing_canvas.dart` now render a hover ring only for the eraser tool, inverted stylus, or stylus eraser button. All writing tools show no hover dot. `ActiveLayerPainter.paint` no longer draws the translucent circle at the tip of an active stroke, while keeping the eraser range circle during erasing.

## Verification and benchmark numbers

Run the benchmark and visual verification tests with these commands:

	flutter analyze
	flutter test
	flutter test test/writing_perf_benchmark_test.dart
	VERIFY_VIDEO=1 flutter test test/verify_video_capture_test.dart

Measured on a 12,000-point ink note over 5 runs using a 4 ms main-isolate event-loop probe:

- `CanvasController.addStrokePoint` global `notifyListeners` count for 100 pointer moves dropped from 100 to 0.
- `StorageService.saveNote` median main-isolate stall dropped from 17 ms (range 13 to 23 ms) to 5 ms (range 4 to 8 ms).
- `InklusFormat.exportNoteBytes` median main-isolate stall dropped from 19 ms (range 18 to 69 ms) to 5 ms (range 5 to 13 ms).
- `VersionHistoryService.snapshot` median main-isolate stall dropped from 20 ms (range 18 to 23 ms) to 5 ms (range 5 to 8 ms).
