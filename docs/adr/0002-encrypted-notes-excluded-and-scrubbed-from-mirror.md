# Exclude encrypted backups from NotebookLM Mirror and scrub prior plaintext

Users expect an encrypted backup to keep note content off Google Drive in plaintext. When a backup uses a password, `DriveSyncService` skips writing the note to the NotebookLM Mirror and marks the note as encrypted in `manifest.json`. It also deletes any previously uploaded mirror PDF for that note and removes the note from shared mirror Google Docs. If the remote `manifest.json` cannot be parsed, `DriveSyncService` aborts the manifest overwrite instead of writing partial state.

## Considered options

- **Skip mirror uploads without deleting prior copies.** Any note that synced unencrypted before the user enabled a password would leave stale plaintext PDFs and Doc sections on Drive.
- **Overwrite a corrupt `manifest.json` with a fresh manifest.** Blind replacement drops remote file IDs for existing mirrors and breaks later cleanup and deduplication.

## Consequences

- Enabling encryption on a previously mirrored note requires Drive delete and Doc update calls during the next sync.
- Recovering from a corrupted remote `manifest.json` requires manual inspection rather than silent overwrite.
