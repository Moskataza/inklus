# Inklus Repository Map

## Top-Level Map
- `lib/models/` — Core data models (`Notebook`, `Note`, `Page`, `Stroke`, `TextItem`, `ImageItem`, `DocBody`, `SheetBody`, `BookBody`).
- `lib/services/` — Persistence (`StorageService`), `.inklus` archive (`InklusFormat`), Google Drive sync (`DriveSyncService`), PDF/PNG/SVG/PPTX export (`ExportService`), OCR (`OcrService`), local search (`SearchService`).
- `lib/services/study/` — Import/export helpers for non-ink study notes (`DocExport`, `DocImport`, `SheetIo`, `Epub`).
- `lib/logic/` — Pure canvas, stroke, geometry, math, and formula engines (`CanvasController`, `StrokeEngine`, `DocOps`).
- `lib/ui/` — Flutter screens and widgets (`HomeScreen` ink editor, `NotebookLibrary`, `SettingsScreen`, `study/` editors, `widgets/tag_editor_sheet.dart`).
- `test/` — Dart/Flutter unit and widget tests covering storage, `.inklus` format, export, search, and canvas logic.
