# Autosave & Version History

## Sub-features
- Opening a note defers `VersionHistoryService.snapshot` and `SearchService.indexNote` so the first stroke is never blocked; snapshot compression runs in a background Isolate.
- Local autosave uses a 3-second debounce that resets/cancels immediately on `startStroke`, encodes JSON and writes atomically in a background Isolate regardless of point count, and skips full index rewrites until exit/tab-switch/app-pause.
- Exiting the note or switching tabs forces immediate local save and index update.

## How to get to it (user POV)
Open a large ink note and immediately write the first stroke with no distortion or freeze. Pause 3 seconds to trigger autosave, then close and reopen the note to confirm all strokes persist.

## Driving it with flutter test
Run `flutter test test/save_safety_test.dart test/storage_service_test.dart test/version_history_test.dart test/writing_perf_regression_test.dart`.

## Gotchas
- Tests in `test/save_safety_test.dart` or `test/canvas_controller_test.dart` may reference `kSaveDebounce`; keep them aligned with the 3-second debounce.
