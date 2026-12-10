# Inklus Repository Map

## Top-Level Map
- `lib/models/` — Core data models (`Notebook`, `Note`, `Page`, `Stroke`, `TextItem`, `ImageItem`, `DocBody`, `SheetBody`, `BookBody`).
- `lib/services/` — Persistence (`StorageService`), `.inklus` archive (`InklusFormat`), Google Drive sync (`DriveSyncService`), Gemini 3-layer mirror & local cache (`GeminiMirrorService`, `GeminiIndexStore`), PDF/PNG/SVG/PPTX export (`ExportService`), OCR (`OcrService`), local search (`SearchService`).
- `lib/services/study/` — Import/export helpers for non-ink study notes (`DocExport`, `DocImport`, `SheetIo`, `Epub`).
- `lib/logic/` — Pure canvas, stroke, geometry, math, formula, ink segmentation, and offline NLP engines (`CanvasController`, `StrokeEngine`, `DocOps`, `InkSegmenter`, `GeminiNlpEngine`).
- `lib/ui/` — Flutter screens and widgets (`HomeScreen` ink editor, `NotebookLibrary`, `SettingsScreen`, `study/` editors, `widgets/tag_editor_sheet.dart`, `widgets/gemini_index_panel.dart`).
- `test/` — Dart/Flutter unit and widget tests covering storage, `.inklus` format, export, search, and canvas logic.
