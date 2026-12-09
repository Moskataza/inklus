# Use RFC 8252 loopback OAuth 2.0 with PKCE for desktop Drive sync

The `google_sign_in` v7 plugin has no Windows or Linux implementation, so desktop builds could not connect to Google Drive. We added `lib/services/desktop_oauth.dart` to run an RFC 8252 `127.0.0.1` loopback OAuth 2.0 flow with PKCE. The implementation reuses the existing `http`, `cryptography`, and `url_launcher` packages without adding new dependencies. `DriveSyncService` selects this flow on Windows and Linux while keeping `google_sign_in` on mobile platforms.

## Considered options

- **Disable Cloud Backup on Windows and Linux.** Disabling desktop backup matches upstream behavior on Linux, but it blocks desktop users from syncing notes with Android.
- **Add `googleapis_auth` or another desktop OAuth plugin.** Adding a new dependency expands the dependency graph for a flow that needs only one local HTTP listener and two token requests.

## Consequences

- Desktop builds require a Google Cloud **Desktop app** OAuth client ID and client secret, either configured in Settings or injected at build time through `--dart-define`.
- Desktop sessions persist access tokens, refresh tokens, and expiry timestamps in `SharedPreferences` and refresh expired tokens automatically.
