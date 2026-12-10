// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:async';
import 'dart:io';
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

    // Convertir nuestros Stroke al formato Ink de ML Kit.
    final inkStrokes = _convertToInkStrokes(strokes);
    final inkData = ink.Ink()..strokes = inkStrokes;

    // Contexto de reconocimiento: usa el tamaño de la hoja como área
    // de escritura para mejorar la precisión.
    final context = ink.DigitalInkRecognitionContext(
      writingArea: ink.WritingArea(
        width: sheetSize.width,
        height: sheetSize.height,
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
      final best = candidates.first;
      final text = best.text;

      if (text.isEmpty) {
        return const OcrResult(text: '', blocks: []);
      }

      // Para la tinta vectorial, no tenemos bounding boxes precisos
      // por bloque de texto (ML Kit solo devuelve el texto completo).
      // Estimamos la posición basándonos en los puntos de los trazos.
      final bounds = _estimateTextBounds(strokes);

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

    final context = ink.DigitalInkRecognitionContext(
      writingArea: ink.WritingArea(
        width: sheetSize.width,
        height: sheetSize.height,
      ),
    );
    final recognizer = ink.DigitalInkRecognizer(languageCode: lang);

    try {
      final recognizedLines = <String>[];
      final blocks = <OcrBlock>[];

      for (final line in analysis.lines) {
        final inkStrokes = _convertToInkStrokes(line.strokes);
        if (inkStrokes.isEmpty) continue;

        final inkData = ink.Ink()..strokes = inkStrokes;
        final candidates = await recognizer.recognize(
          inkData,
          context: context,
        );
        if (candidates.isEmpty) continue;

        final lineText = candidates.first.text.trim();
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
    // Si hay trazos vectoriales, intentar reconocimiento de tinta por líneas.
    if (page.strokes.isNotEmpty) {
      try {
        final inkResult = await recognizePageInk(
          page,
          sheetSize: sheetSize,
          languageCode: languageCode,
        );
        // Si la tinta devolvió texto, usarlo.
        if (!inkResult.isEmpty) return inkResult;
      } catch (e) {
        debugPrint('OcrService.recognizeSmart (ink): $e');
        // Continuar con fallback.
      }
    }

    // Fallback: bitmap (captura también texto impreso e imágenes).
    return recognizeText(
      page,
      sheetSize: sheetSize,
      imageCache: imageCache,
      imageService: imageService,
    );
  }

  // -------------------------------------------------------------------------
  // Helpers de conversión
  // -------------------------------------------------------------------------

  /// Convierte nuestros [Stroke] al formato `ink.Stroke` de ML Kit.
  ///
  /// Sintetiza timestamps crecientes (1ms por punto) ya que nuestro modelo
  /// no almacena tiempo. El orden de los puntos preserva la secuencia
  /// temporal del trazo original.
  static List<ink.Stroke> _convertToInkStrokes(List<Stroke> strokes) {
    final result = <ink.Stroke>[];
    var baseTime = 0; // timestamp base creciente entre trazos.

    for (final stroke in strokes) {
      final inkPoints = <ink.StrokePoint>[];
      for (var i = 0; i < stroke.points.length; i++) {
        final p = stroke.points[i];
        // Timestamp sintético: 1ms por punto, con 50ms entre trazos.
        final t = baseTime + i;
        inkPoints.add(ink.StrokePoint(
          x: p.x,
          y: p.y,
          t: t,
        ));
      }
      if (inkPoints.isNotEmpty) {
        final inkStroke = ink.Stroke()..points = inkPoints;
        result.add(inkStroke);
      }
      // Siguiente trazo empieza con un gap de 50ms.
      baseTime += stroke.points.length + 50;
    }

    return result;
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
