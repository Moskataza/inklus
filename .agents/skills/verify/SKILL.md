---
name: verify
description: "Verify Inklus (Flutter desktop/tablet handwriting note app) end-to-end: run regression tests, measure writing hot-path and main-isolate blocking performance, and record a visual verification MP4 video from real rendered Flutter frames."
---

# Inklus Verification Skill

## Surface
- **Primary**: Flutter desktop/tablet handwriting app (`lib/ui/home_screen.dart`, `lib/ui/canvas/drawing_canvas.dart`, `lib/logic/canvas_controller.dart`).
- **Targets**: Linux desktop (`flutter devices` → `linux`) and headless Flutter widget/golden/integration tests (`flutter test`).

## Launch
- Ensure Flutter is on `PATH`:
  ```bash
  export PATH="$PATH:/home/kataz/flutter/bin"
  ```
- **Regression test suite** (isolated temp dirs per test, safe to run alongside any instance):
  ```bash
  flutter test
  ```
- **Live desktop launch** (isolated `HOME` or `XDG_DATA_HOME` so user notes are untouched):
  ```bash
  XDG_DATA_HOME=/tmp/inklus-verify-data flutter run -d linux
  ```
  Ready when the Linux window opens and displays the Notebook Library or Note Editor.

## Doctor
Run before trusting any measurement or video capture:
```bash
export PATH="$PATH:/home/kataz/flutter/bin"
flutter --version | head -n 1
flutter devices
which ffmpeg.exe || which ffmpeg
```
Expected: Flutter SDK present, `linux` device listed, and `ffmpeg` / `ffmpeg.exe` available for MP4 encoding.

## Drive
1. **Core regression suite** (covers canvas, input, palm rejection, save safety, storage, `.inklus` archive, version history, search, export, study editors):
   ```bash
   export PATH="$PATH:/home/kataz/flutter/bin"
   flutter test
   ```
2. **Writing performance & behavior regression** (`test/writing_perf_regression_test.dart`):
   - Measures main-isolate synchronous blocking time of `StorageService.saveNote`, `InklusFormat.exportNoteBytes`, and `VersionHistoryService.snapshot` by running a periodic 4 ms event-loop lag probe concurrently on the main isolate.
   - Measures widget rebuild counts during 100 pointer moves (`PagesPanel`, `LayersSidebar`, `TextEditOverlay`, `CanvasPainter`).
   - Verifies zero SnackBar on background auto-sync, SnackBar on manual sync, zero hover/active dot for ink tools, and visible circle for eraser.
   ```bash
   export PATH="$PATH:/home/kataz/flutter/bin"
   flutter test test/writing_perf_regression_test.dart
   ```
3. **Visual video verification** (`test/verify_video_capture_test.dart` + `ffmpeg.exe`):
   - Drives a real `HomeScreen` (with real `DrawingCanvas`, `EditorToolbar`, `HoverCursorPainter`, `ActiveLayerPainter`, `CanvasPainter`, and `DriveSyncService`) wrapped in a `RepaintBoundary`.
   - Captures real rendered PNG frames at 15–30 fps while:
     1. Hovering stylus over canvas in Pen mode (proves zero hover dot).
     2. Drawing multi-stroke handwriting continuously (proves zero active-stroke tip dot and smooth stroke rendering).
     3. Triggering background Drive auto-sync while writing (proves zero SnackBar popup and silent top-bar cloud icon update).
     4. Switching to Eraser and hovering/erasing (proves eraser range circle is preserved and erasing works).
     5. Using Undo/Redo and switching pen color/size (proves existing editor features remain intact).
   - Encodes frames to MP4:
     ```bash
     ffmpeg.exe -y -framerate 15 -i verification_artifacts/frames/frame_%04d.png \
       -c:v libx264 -pix_fmt yuv420p -vf "pad=ceil(iw/2)*2:ceil(ih/2)*2" \
       verification_artifacts/inklus_verification.mp4
     ```

## Evidence
- Test logs and benchmark output: `verification_artifacts/benchmark.txt`
- Captured frames and final MP4 video: `verification_artifacts/inklus_verification.mp4`
- Proof standards:
  - Exercise real widgets (`HomeScreen`, `DrawingCanvas`) and real services (`StorageService`, `InklusFormat`, `VersionHistoryService`), never mock-only assertions.
  - Check exit code `0` for `flutter test` and non-zero file size + ffprobe/frame inspection for the MP4.

## Cleanup
- Remove temporary frame PNGs after encoding if desired, **never** remove `verification_artifacts/inklus_verification.mp4` or `verification_artifacts/benchmark.txt`.
- Remove `/tmp/inklus-verify-data` if a live Linux desktop run was started.
