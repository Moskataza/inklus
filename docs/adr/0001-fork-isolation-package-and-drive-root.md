# Isolate fork identity, Drive root, and update channel from upstream

We need `Inklus-kataza` to run beside the official Inklus app on the same Android device and Google Drive account without conflicts. We changed the Android `applicationId` to `com.inklus.inklus.kataza`, changed the Drive root folder in `lib/services/drive_sync_service.dart` to `inklus_kataza`, and pointed `lib/services/update_service.dart` to `Moskataza/inklus` releases. We kept `namespace = "com.inklus.inklus"` in `android/app/build.gradle.kts` so existing Kotlin package declarations and generated `R` references stay intact.

## Considered options

- **Keep upstream `com.inklus.inklus` and the `Inklus` Drive folder.** Android rejects installation with a signature conflict when the official app is already installed. Sharing one Drive folder also mixes upstream backups with fork mirror files and lets upstream releases overwrite the fork through in-app updates.
- **Rename both `namespace` and `applicationId`.** Moving the Kotlin package adds churn across Android source files with no user benefit.

## Consequences

- Android OAuth clients in Google Cloud must register `com.inklus.inklus.kataza` with the fork signing certificate SHA-1.
- Changing `applicationId` or `inklus_kataza` again later breaks in-place Android upgrades or splits existing synced Drive libraries.
