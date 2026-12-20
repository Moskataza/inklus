# Drive Sync

## Sub-features
- Background auto-sync waits for 30 seconds of writing idle and does not fire while actively drawing.
- Background auto-sync runs `.inklus` archive export (JSON + ZIP) in a background Isolate without blocking the UI thread.
- Background auto-sync completion does NOT show a SnackBar; only the top-bar cloud icon (`_buildCloudButton`) updates.
- Manual sync (`_backupNow`) shows a single SnackBar on completion (no duplicate) and shows an error SnackBar on failure.

## How to get to it (user POV)
Open a synced note while signed in to Google Drive. Write continuously, pause for 30s, observe the top-bar cloud icon update silently with no popup. Tap the cloud icon to trigger manual sync and observe one confirmation SnackBar.

## Driving it with flutter test
Run `flutter test test/inklus_format_test.dart test/writing_perf_regression_test.dart` and verify silent sync in `test/verify_video_capture_test.dart`.

## Gotchas
- `DriveSyncService.instance` is a singleton; reset `onSyncComplete` and mock status cleanly in test teardown.
