// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:google_mlkit_digital_ink_recognition/google_mlkit_digital_ink_recognition.dart'
    as ink;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path_provider/path_provider.dart';

import '../constants.dart';
import '../logic/ink_segmentation.dart';
import '../models/page.dart';
import '../models/stroke.dart';
import 'export_service.dart';
import 'image_service.dart';

/// Resultado del reconocimiento de texto de una página.
class OcrResult {
  /// Texto completo reconocido (todas las líneas concatenadas con saltos).
  final String text;

  /// Bloques de texto reconocidos, cada uno con su texto y bounding box
  /// en coordenadas de imagen (px, no mundo).
  final List<OcrBlock> blocks;

  /// `true` si la página contiene diagramas, formas geométricas o imágenes.
  final bool hasDiagram;

  const OcrResult({
    required this.text,
    required this.blocks,
    this.hasDiagram = false,
  });

  bool get isEmpty => text.isEmpty;

  /// Texto estructurado con marcas de énfasis visual por línea
  /// (encabezados, resaltado, acento de color, recuadro).
  String get formattedStructuredText {
    if (blocks.isEmpty) return text;
    final lines = <String>[];
    for (final b in blocks) {
      final t = b.text.trim();
      if (t.isEmpty) continue;
      final prefix = b.emphasis.contains(InkEmphasisKind.heading) ? '# ' : '';
      final tags = <String>[
        if (b.emphasis.contains(InkEmphasisKind.highlighted)) 'highlighted',
        if (b.emphasis.contains(InkEmphasisKind.accented)) 'accented',
        if (b.emphasis.contains(InkEmphasisKind.boxed)) 'boxed',
      ];
      final suffix = tags.isEmpty ? '' : ' [${tags.join(', ')}]';
      lines.add('$prefix$t$suffix');
    }
    return lines.join('\n');
  }
}

/// Un bloque de texto reconocido con su posición aproximada.
class OcrBlock {
  final String text;
  final double x; // izquierda (px)
  final double y; // arriba (px)
  final double width;
  final double height;
  final Set<InkEmphasisKind> emphasis;

  const OcrBlock({
    required this.text,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.emphasis = const {},
  });
}

/// Servicio de OCR on-device (solo Android/iOS).
///
/// **Estrategia principal**: usa `google_mlkit_digital_ink_recognition` que
/// trabaja directamente con los trazos vectoriales (coordenadas de mundo),
/// sin necesidad de renderizar a bitmap. Esto da mejor precisión y permite
/// reconocer texto por trazos individuales.
///
/// **Fallback**: si no hay trazos disponibles o el reconocimiento de tinta
/// falla, usa `google_mlkit_text_recognition` sobre un bitmap renderizado.
class OcrService {
  const OcrService._();

  /// Resuelve el código BCP-47 para el modelo de tinta digital de ML Kit.
  ///
  /// Usa [languageCode] explícito si no está vacío; si no, inspecciona [locale]
  /// o la lista completa de idiomas preferidos del dispositivo
  /// (`PlatformDispatcher.instance.locales`). Si el chino (`zh`) está entre los
  /// idiomas preferidos, devuelve `'zh-Hani'` (que reconoce escritura mixta
  /// chino + inglés + números); de lo contrario usa el idioma principal o `'en'`.
  static String resolveLanguageCode({
    String? languageCode,
    ui.Locale? locale,
    List<ui.Locale>? preferredLocales,
  }) {
    final explicit = languageCode?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    if (locale != null) {
      final lang = locale.languageCode.trim().toLowerCase();
      if (lang == 'zh') return 'zh-Hani';
      return lang.isNotEmpty ? lang : 'en';
    }
    final locales = preferredLocales ?? ui.PlatformDispatcher.instance.locales;
    for (final loc in locales) {
      if (loc.languageCode.trim().toLowerCase() == 'zh') {
        return 'zh-Hani';
      }
    }
    final primary = locales.isNotEmpty
        ? locales.first
        : ui.PlatformDispatcher.instance.locale;
    final lang = primary.languageCode.trim().toLowerCase();
    if (lang == 'zh') return 'zh-Hani';
    return lang.isNotEmpty ? lang : 'en';
  }

  /// Plataformas soportadas (Android/iOS).
  static bool get isSupported =>
      !kLiteBuild &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  // -------------------------------------------------------------------------
  // Modelo de tinta (descarga y cache)
  // -------------------------------------------------------------------------

  static final Set<String> _downloadedModels = {};

  /// Verifica y descarga el modelo de reconocimiento de tinta si es necesario.
  ///
  /// Llamar antes de `recognizeStrokes()` para garantizar que el modelo
  /// esté disponible. Es silencioso: si la descarga falla, se devuelve false
  /// para que el caller pueda usar el fallback de bitmap.
  static Future<bool> ensureInkModel({String? languageCode}) async {
    if (!isSupported) return false;
    final model = resolveLanguageCode(languageCode: languageCode);
    if (_downloadedModels.contains(model)) return true;
    try {
      final manager = ink.DigitalInkRecognizerModelManager();
      final downloaded = await manager.isModelDownloaded(model);
      if (!downloaded) {
        final ok = await manager.downloadModel(model);
        if (ok) _downloadedModels.add(model);
        return ok;
      }
      _downloadedModels.add(model);
      return true;
    } catch (e) {
      debugPrint('OcrService.ensureInkModel: $e');
      return false;
    }
  }

  // -------------------------------------------------------------------------
  // Método principal: reconocimiento de tinta vectorial (preferred)
  // -------------------------------------------------------------------------

  /// Reconoce texto a partir de trazos vectoriales directamente.
  ///
  /// [strokes] son los trazos de la página en coordenadas de mundo.
  /// Convierte cada trazo al formato `Ink` de ML Kit, que espera
  /// `StrokePoint(x, y, t)` — los timestamps se sintetizan a partir
  /// del orden de los puntos.
  ///
  /// Devuelve el texto reconocido con sus bloques posicionados.
  static Future<OcrResult> recognizeStrokes(
    List<Stroke> strokes, {
    required ui.Size sheetSize,
    String? languageCode,
  }) async {
    if (!isSupported) {
      throw UnsupportedError('OCR is only available on Android and iOS.');
    }
    if (strokes.isEmpty) return const OcrResult(text: '', blocks: []);

    final lang = resolveLanguageCode(languageCode: languageCode);

    // Asegurar que el modelo de tinta esté descargado.
    final modelReady = await ensureInkModel(languageCode: lang);
    if (!modelReady) {
      // Fallback: renderizar a bitmap y usar text recognition.
      return _recognizeFallback(strokes, sheetSize: sheetSize);
    }

    final bounds = _estimateTextBounds(strokes);
    final norm = normalizeStrokesForWritingArea(
      strokes,
      bounds: bounds,
    );
    if (norm.inkStrokes.isEmpty) {
      return const OcrResult(text: '', blocks: []);
    }

    final inkData = ink.Ink()..strokes = norm.inkStrokes;
    final context = ink.DigitalInkRecognitionContext(
      writingArea: ink.WritingArea(
        width: norm.writingArea.width,
        height: norm.writingArea.height,
      ),
    );

    final recognizer = ink.DigitalInkRecognizer(
      languageCode: lang,
    );

    try {
      final candidates = await recognizer.recognize(
        inkData,
        context: context,
      );

      if (candidates.isEmpty) {
        return const OcrResult(text: '', blocks: []);
      }

      // El mejor candidato (mayor score).
      final text = postProcessOcrLine(candidates.first.text);

      if (text.isEmpty) {
        return const OcrResult(text: '', blocks: []);
      }

      final blocks = [
        OcrBlock(
          text: text,
          x: bounds.left,
          y: bounds.top,
          width: bounds.width,
          height: bounds.height,
        ),
      ];

      return OcrResult(text: text, blocks: blocks);
    } finally {
      unawaited(recognizer.close());
    }
  }

  /// Reconoce texto de TODA la página usando tinta vectorial línea por línea.
  ///
  /// Usa [InkSegmenter] para excluir resaltadores, cinta, formas y diagramas,
  /// segmentar la escritura en líneas ordenadas y preservar pistas de énfasis
  /// visual por cada bloque reconocido.
  static Future<OcrResult> recognizePageInk(
    Page page, {
    required ui.Size sheetSize,
    String? languageCode,
  }) async {
    if (!isSupported) {
      throw UnsupportedError('OCR is only available on Android and iOS.');
    }

    final analysis = InkSegmenter.analyzePage(page, sheetSize: sheetSize);
    if (analysis.lines.isEmpty) {
      return OcrResult(
        text: '',
        blocks: const [],
        hasDiagram: analysis.hasDiagram,
      );
    }

    final lang = resolveLanguageCode(languageCode: languageCode);
    final modelReady = await ensureInkModel(languageCode: lang);
    if (!modelReady) {
      final textStrokes = [
        for (final line in analysis.lines) ...line.strokes,
      ];
      final fallback = await _recognizeFallback(
        textStrokes,
        sheetSize: sheetSize,
      );
      return OcrResult(
        text: fallback.text,
        blocks: fallback.blocks,
        hasDiagram: analysis.hasDiagram,
      );
    }

    final recognizer = ink.DigitalInkRecognizer(languageCode: lang);

    // Estimate median line height for paragraph-continuity preContext chaining.
    final sortedHeights = [
      for (final l in analysis.lines) math.max(l.bounds.height, l.averageHeight),
    ]..sort();
    final medianLineHeight = sortedHeights.isEmpty
        ? 28.0
        : sortedHeights[sortedHeights.length ~/ 2];

    try {
      final recognizedLines = <String>[];
      final blocks = <OcrBlock>[];
      InkLineCluster? prevLine;

      for (final line in analysis.lines) {
        final norm = normalizeStrokesForWritingArea(
          line.strokes,
          bounds: line.bounds,
          charScale: math.max(18.0, line.averageHeight),
        );
        if (norm.inkStrokes.isEmpty) continue;

        // Chain up to 20 trailing chars from the previous line when vertically
        // continuous in the same column (activates ML Kit's internal LM).
        var preContext = '';
        if (prevLine != null &&
            recognizedLines.isNotEmpty &&
            !line.emphasis.contains(InkEmphasisKind.heading)) {
          final verticalGap = line.bounds.top - prevLine.bounds.bottom;
          final sameColumn = line.bounds.left <= prevLine.bounds.right + 40.0 &&
              line.bounds.right >= prevLine.bounds.left - 40.0;
          if (sameColumn &&
              verticalGap >= -medianLineHeight * 0.5 &&
              verticalGap <= medianLineHeight * 1.8) {
            final prevText = recognizedLines.last;
            preContext = prevText.length > 20
                ? prevText.substring(prevText.length - 20)
                : prevText;
          }
        }

        final context = ink.DigitalInkRecognitionContext(
          preContext: preContext,
          writingArea: ink.WritingArea(
            width: norm.writingArea.width,
            height: norm.writingArea.height,
          ),
        );

        final inkData = ink.Ink()..strokes = norm.inkStrokes;
        final candidates = await recognizer.recognize(
          inkData,
          context: context,
        );

        var lineText = candidates.isEmpty
            ? ''
            : postProcessOcrLine(candidates.first.text);

        // Bitmap second opinion when a substantial ink line yields empty or
        // low-signal garbage output.
        if (_looksLikeLowSignalLine(lineText, line.strokes.length)) {
          try {
            final bmp = await _recognizeFallback(
              line.strokes,
              sheetSize: sheetSize,
            );
            final bmpText = postProcessOcrLine(bmp.text.replaceAll('\n', ' '));
            if (bmpText.isNotEmpty &&
                !_looksLikeLowSignalLine(bmpText, line.strokes.length)) {
              lineText = bmpText;
            }
          } catch (_) {}
        }

        if (lineText.isEmpty) continue;

        recognizedLines.add(lineText);
        blocks.add(OcrBlock(
          text: lineText,
          x: line.bounds.left,
          y: line.bounds.top,
          width: line.bounds.width,
          height: line.bounds.height,
          emphasis: line.emphasis,
        ));
        prevLine = line;
      }

      return OcrResult(
        text: recognizedLines.join('\n'),
        blocks: blocks,
        hasDiagram: analysis.hasDiagram,
      );
    } finally {
      unawaited(recognizer.close());
    }
  }

  // -------------------------------------------------------------------------
  // Método legacy: reconocimiento por bitmap (fallback)
  // -------------------------------------------------------------------------

  /// Reconoce el texto de una página renderizada como imagen (fallback).
  ///
  /// Se usa cuando:
  /// 1. El modelo de tinta no está disponible.
  /// 2. Se necesita reconocimiento de texto impreso (no escrito a mano).
  /// 3. Hay imágenes en la página que contienen texto.
  static Future<OcrResult> recognizeText(
    Page page, {
    required ui.Size sheetSize,
    required Map<String, ui.Image> imageCache,
    ImageService? imageService,
  }) async {
    if (!isSupported) {
      throw UnsupportedError('OCR is only available on Android and iOS.');
    }

    // 1) Renderizar la página a PNG temporal.
    final pngBytes = await ExportService.renderPagePng(
      page,
      sheetSize: sheetSize,
      imageCache: imageCache,
      options: const ExportOptions(maxDimension: kOcrResolution),
    );

    // 2) Guardar en archivo temporal.
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/inklus_ocr_temp.png');
    await file.writeAsBytes(pngBytes);

    // 3) Ejecutar ML Kit text recognition (bitmap).
    final inputImage = InputImage.fromFilePath(file.path);
    final textRecognizer = TextRecognizer(
      script: TextRecognitionScript.chinese,
    );

    try {
      final recognized = await textRecognizer.processImage(inputImage);

      // 4) Convertir bloques a nuestro modelo.
      final blocks = <OcrBlock>[];
      for (final block in recognized.blocks) {
        blocks.add(OcrBlock(
          text: block.text,
          x: block.boundingBox.left.toDouble(),
          y: block.boundingBox.top.toDouble(),
          width: block.boundingBox.width.toDouble(),
          height: block.boundingBox.height.toDouble(),
        ));
      }

      return OcrResult(
        text: recognized.text,
        blocks: blocks,
      );
    } finally {
      await textRecognizer.close();
      // Limpiar archivo temporal.
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  // -------------------------------------------------------------------------
  // Método unificado: inteligentemente elige la mejor estrategia
  // -------------------------------------------------------------------------

  /// Reconoce el texto de una página usando la mejor estrategia disponible.
  ///
  /// Intenta primero el reconocimiento de tinta vectorial (más preciso
  /// para escritura a mano). Si no hay trazos o falla, cae al bitmap.
  static Future<OcrResult> recognizeSmart(
    Page page, {
    required ui.Size sheetSize,
    required Map<String, ui.Image> imageCache,
    ImageService? imageService,
    String? languageCode,
  }) async {
    OcrResult? inkResult;
    // Si hay trazos vectoriales, intentar reconocimiento de tinta por líneas.
    if (page.strokes.isNotEmpty) {
      try {
        final res = await recognizePageInk(
          page,
          sheetSize: sheetSize,
          languageCode: languageCode,
        );
        if (!res.isEmpty) inkResult = res;
      } catch (e) {
        debugPrint('OcrService.recognizeSmart (ink): $e');
      }
    }

    // Si solo hay tinta (sin imágenes incrustadas) y obtuvo resultado, devolverlo.
    if (inkResult != null && page.images.isEmpty) {
      return inkResult;
    }

    // Fallback o fusión híbrida para páginas con imágenes/capturas + anotaciones.
    final bitmapResult = await recognizeText(
      page,
      sheetSize: sheetSize,
      imageCache: imageCache,
      imageService: imageService,
    );

    if (inkResult == null) return bitmapResult;
    if (bitmapResult.isEmpty) return inkResult;

    // Fusionar bloques impresos que no estén duplicados en la tinta reconocida.
    final seenLower = {
      for (final b in inkResult.blocks) b.text.trim().toLowerCase(),
    };
    final mergedBlocks = <OcrBlock>[...inkResult.blocks];
    for (final b in bitmapResult.blocks) {
      final cleaned = postProcessOcrLine(b.text);
      if (cleaned.isEmpty) continue;
      final lower = cleaned.toLowerCase();
      if (seenLower.any((s) => s.contains(lower) || lower.contains(s))) {
        continue;
      }
      seenLower.add(lower);
      mergedBlocks.add(OcrBlock(
        text: cleaned,
        x: b.x,
        y: b.y,
        width: b.width,
        height: b.height,
        emphasis: b.emphasis,
      ));
    }
    mergedBlocks.sort((a, b) {
      final cmp = a.y.compareTo(b.y);
      return cmp != 0 ? cmp : a.x.compareTo(b.x);
    });
    return OcrResult(
      text: mergedBlocks.map((b) => b.text).join('\n'),
      blocks: mergedBlocks,
      hasDiagram: inkResult.hasDiagram || page.images.isNotEmpty,
    );
  }

  // -------------------------------------------------------------------------
  // Helpers de conversión, normalización y post-procesamiento
  // -------------------------------------------------------------------------

  /// Normalizes strokes into a tight `(0, 0)`-origin single-line `WritingArea`
  /// with arc-length-proportional synthetic timestamps (matching ML Kit's
  /// training distribution: ~60–240 Hz stylus timing and tight line height).
  @visibleForTesting
  static ({List<ink.Stroke> inkStrokes, ui.Size writingArea})
      normalizeStrokesForWritingArea(
    List<Stroke> strokes, {
    required ui.Rect bounds,
    double charScale = 24.0,
  }) {
    final effectiveScale = math.max(16.0, charScale);
    final lineHeight = math.max(bounds.height, effectiveScale * 1.2);
    final pad = math.max(8.0, lineHeight * 0.25);
    final originX = bounds.left - pad;
    final originY = bounds.top - pad;
    final areaW = math.max(bounds.width + 2 * pad, effectiveScale * 2.0);
    final areaH = math.max(lineHeight + 2 * pad, effectiveScale * 1.6);

    final result = <ink.Stroke>[];
    var currentTimeMs = 0;
    double? lastEndX;
    double? lastEndY;

    for (final stroke in strokes) {
      if (stroke.points.isEmpty) continue;

      // Inter-stroke pen-up gap scaled by travel distance (60ms within a
      // character, up to 180ms between words).
      if (lastEndX != null && lastEndY != null) {
        final first = stroke.points.first;
        final dx = first.x - lastEndX;
        final dy = first.y - lastEndY;
        final jump = math.sqrt(dx * dx + dy * dy);
        final gapMs = (60 + (jump / effectiveScale) * 45).round().clamp(60, 180);
        currentTimeMs += gapMs;
      }

      final inkPoints = <ink.StrokePoint>[];
      double? prevX;
      double? prevY;

      for (final p in stroke.points) {
        final nx = p.x - originX;
        final ny = p.y - originY;
        if (prevX != null && prevY != null) {
          final dx = nx - prevX;
          final dy = ny - prevY;
          final dist = math.sqrt(dx * dx + dy * dy);
          // Skip exact duplicate consecutive samples.
          if (dist < 0.05) continue;
          final dt = ((dist / (0.15 * effectiveScale)) * 10.0)
              .round()
              .clamp(4, 25);
          currentTimeMs += dt;
        }
        inkPoints.add(ink.StrokePoint(x: nx, y: ny, t: currentTimeMs));
        prevX = nx;
        prevY = ny;
      }

      // Preserve single-point dots ('.', 'i' dot, Chinese '丶') as a tiny
      // 2-point micro-stroke so recognizers never discard 0-duration taps.
      if (inkPoints.length == 1) {
        final only = inkPoints.first;
        currentTimeMs += 10;
        inkPoints.add(ink.StrokePoint(
          x: only.x + 0.1,
          y: only.y + 0.1,
          t: currentTimeMs,
        ));
      }

      if (inkPoints.isNotEmpty) {
        result.add(ink.Stroke()..points = inkPoints);
        lastEndX = stroke.points.last.x;
        lastEndY = stroke.points.last.y;
      }
    }

    return (
      inkStrokes: result,
      writingArea: ui.Size(areaW, areaH),
    );
  }

  /// Cleans mixed Chinese + English OCR output by collapsing spurious spaces
  /// inserted between adjacent CJK characters while keeping Latin word spacing.
  @visibleForTesting
  static String postProcessOcrLine(String raw) {
    var text = raw.trim().replaceAll(RegExp(r'[ \t]+'), ' ');
    if (text.isEmpty) return '';
    // Collapse spaces between CJK characters (including CJK punctuation).
    final cjkSpaceRe = RegExp(
      r'([\u4E00-\u9FFF\u3400-\u4DBF\u3000-\u303F\uFF00-\uFFEF])\s+(?=[\u4E00-\u9FFF\u3400-\u4DBF\u3000-\u303F\uFF00-\uFFEF])',
    );
    text = text.replaceAllMapped(cjkSpaceRe, (m) => m.group(1)!);
    return text.trim();
  }

  static bool _looksLikeLowSignalLine(String text, int strokeCount) {
    if (strokeCount < 6) return false;
    final trimmed = text.trim();
    if (trimmed.isEmpty) return true;
    var nonWs = 0;
    var valid = 0;
    for (final rune in trimmed.runes) {
      if (rune == 0x20 || rune == 0x09 || rune == 0x0A || rune == 0x0D) {
        continue;
      }
      nonWs++;
      final isCjk = (rune >= 0x4E00 && rune <= 0x9FFF) ||
          (rune >= 0x3400 && rune <= 0x4DBF);
      final isLatinOrDigit = (rune >= 0x41 && rune <= 0x5A) ||
          (rune >= 0x61 && rune <= 0x7A) ||
          (rune >= 0x30 && rune <= 0x39);
      if (isCjk || isLatinOrDigit) valid++;
    }
    if (nonWs == 0 || valid == 0) return true;
    if (valid / nonWs < 0.40) return true;
    if (strokeCount >= 20 && valid <= 1) return true;
    return false;
  }

  /// Estima los límites del texto basándose en los puntos de los trazos.
  ///
  /// Devuelve un [Rect] que contiene todos los puntos de los trazos,
  /// con un margen para el grosor del trazo.
  static ui.Rect _estimateTextBounds(List<Stroke> strokes) {
    if (strokes.isEmpty) return ui.Rect.zero;

    var left = double.infinity;
    var top = double.infinity;
    var right = double.negativeInfinity;
    var bottom = double.negativeInfinity;

    var maxSize = 0.0;

    for (final stroke in strokes) {
      for (final p in stroke.points) {
        if (p.x < left) left = p.x;
        if (p.y < top) top = p.y;
        if (p.x > right) right = p.x;
        if (p.y > bottom) bottom = p.y;
      }
      if (stroke.size > maxSize) maxSize = stroke.size;
    }

    // Incluir el grosor del trazo más ancho.
    final margin = maxSize;
    return ui.Rect.fromLTRB(
      left - margin,
      top - margin,
      right + margin,
      bottom + margin,
    );
  }

  /// Fallback: renderiza solo los trazos dados a un PNG temporal y ejecuta
  /// text recognition por bitmap.
  static Future<OcrResult> _recognizeFallback(
    List<Stroke> strokes, {
    required ui.Size sheetSize,
  }) async {
    if (strokes.isEmpty) return const OcrResult(text: '', blocks: []);

    // Crear una página temporal solo con estos trazos.
    final tempPage = Page.blank(name: 'ocr_temp');
    tempPage.strokes.addAll(strokes);

    return recognizeText(
      tempPage,
      sheetSize: sheetSize,
      imageCache: {},
    );
  }
}
