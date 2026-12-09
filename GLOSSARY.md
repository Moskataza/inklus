# Inklus-kataza

Inklus-kataza is an offline-first note and study app that syncs user libraries to Google Drive and optionally mirrors unencrypted notes for NotebookLM.

## Language

**Notebook**:
A named collection of **Note** items that the user can enable or disable for **Cloud Backup** as a unit.
_Avoid_: Folder, binder, document

**Note**:
A single study item inside a **Notebook** that holds ink pages, a rich document, a spreadsheet, or a book. Each **Note** carries its own optional **Tag** list.
_Avoid_: Document, page, file

**Tag**:
A user-assigned label on a **Notebook** or a **Note** used for organization and **Mirror Target** routing. Routing tags on a **Note** override routing tags on its parent **Notebook**.
_Avoid_: Label, category, metadata

**Cloud Backup**:
Optional synchronization of the user's **Notebook** and **Note** library to a dedicated Google Drive root space that stays isolated from upstream Inklus installations.
_Avoid_: Drive sync, remote storage

**Encrypted Backup**:
A password-protected **Cloud Backup** whose contents never leave the device in plaintext. Enabling encryption excludes a **Note** from the **NotebookLM Mirror** and removes any prior plaintext mirror copy.
_Avoid_: Locked note, private sync

**NotebookLM Mirror**:
A derived plaintext view of unencrypted **Note** content, including rendered pages and recognized handwriting, maintained in **Cloud Backup** for NotebookLM.
_Avoid_: Export, backup copy, sync folder

**Mirror Target**:
A named destination inside the **NotebookLM Mirror** that aggregates one or more **Note** items. Each **Note** routes to a target by its **Tag**, or by its parent **Notebook** name when no routing **Tag** is present.
_Avoid_: Target doc, bucket, channel
