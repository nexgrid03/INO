import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:inoapp/data/scan_repository.dart';
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/models/ocr_stage.dart';
import 'package:inoapp/models/scan_models.dart';
import 'package:inoapp/screens/scan/ocr_processing_screen.dart';
import 'package:inoapp/screens/scan/scanner_screen.dart';
import 'package:inoapp/services/document_crop_service.dart';
import 'package:inoapp/services/document_file_service.dart';
import 'package:inoapp/services/ios_auto_capture_controller.dart';
import 'package:inoapp/services/ios_vision_scanner_service.dart';
import 'package:inoapp/services/ocr_service.dart';
import 'package:inoapp/services/scan_capture_processor.dart';
import 'package:inoapp/services/scan_pdf_service.dart';
import 'package:inoapp/theme/app_theme.dart';
import 'package:inoapp/widgets/scan/document_highlight.dart';
import 'package:inoapp/widgets/scan/scan_controls.dart';

/// Builds a synthetic image with a dark border surround and a bright inner
/// document region at normalized [docRect], so post-crop tests can verify the
/// surround was removed cleanly.
File _writeFramedDocumentJpeg(
  Directory dir,
  String name, {
  required int width,
  required int height,
  required Rect docRect,
  int quality = 92,
  int? exifOrientation,
}) {
  final im = img.Image(width: width, height: height);
  final x0 = (docRect.left * width).round();
  final y0 = (docRect.top * height).round();
  final x1 = (docRect.right * width).round();
  final y1 = (docRect.bottom * height).round();

  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final inside = x >= x0 && x < x1 && y >= y0 && y < y1;
      if (inside) {
        im.setPixelRgb(x, y, 240, 240, 240);
      } else {
        im.setPixelRgb(x, y, 20, 20, 20);
      }
    }
  }
  if (exifOrientation != null) {
    im.exif.imageIfd.orientation = exifOrientation;
  }
  final file = File('${dir.path}/$name');
  file.writeAsBytesSync(img.encodeJpg(im, quality: quality));
  return file;
}

class _ControllableScanRepository implements ScanRepository {
  Completer<OcrResult>? nextCompleter;
  OnOcrStage? lastOnStage;
  int calls = 0;
  bool hangForever = false;
  Object? errorToThrow;

  @override
  Future<OcrResult> extract({
    String? imagePath,
    bool assumeClean = false,
    OnOcrStage? onStage,
  }) async {
    calls++;
    lastOnStage = onStage;
    if (hangForever) {
      onStage?.call(OcrStage.uploading);
      onStage?.call(OcrStage.refining);
      return Completer<OcrResult>().future;
    }
    if (errorToThrow != null) {
      final err = errorToThrow!;
      errorToThrow = null;
      throw err;
    }
    final completer = nextCompleter;
    if (completer != null) {
      return completer.future;
    }
    onStage?.call(OcrStage.finishing);
    return const OcrResult(
      documentName: 'PAN Card',
      documentNumber: 'ABCDE1234F',
      detectedType: 'PAN Card',
      suggestedWallet: 'Identity Wallet',
      category: 'Identity',
      confidence: DetectionConfidence.high,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    ScanRepository.instance = SampleScanRepository();
  });

  group('1. Status message transitions without overlapping or ghosted text', () {
    testWidgets(
      'ScannerStatusPill renders strictly one Text widget at every animation frame',
      (tester) async {
        final message = ValueNotifier<String>('Position document in frame');

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: ValueListenableBuilder<String>(
                  valueListenable: message,
                  builder: (_, text, _) => ScannerStatusPill(message: text),
                ),
              ),
            ),
          ),
        );

        expect(find.byType(Text), findsOneWidget);
        expect(find.text('Position document in frame'), findsOneWidget);

        // Rapidly transition through detection states as occurs during live scanning.
        const sequence = [
          'Document detected • Tap shutter to capture',
          'Document aligned • Tap shutter to capture',
          'Position document in frame',
          'Document detected • Tap shutter to capture',
          'Capturing…',
          'Page captured',
        ];

        String prev = 'Position document in frame';
        for (final next in sequence) {
          message.value = next;
          // Check frame 0 and intermediate animation frames (before 140ms completes).
          for (final ms in [0, 30, 70, 110, 160]) {
            await tester.pump(Duration(milliseconds: ms));
            expect(
              find.byType(Text),
              findsOneWidget,
              reason:
                  'At +${ms}ms transitioning "$prev" -> "$next", only one Text may exist',
            );
            expect(
              find.text(prev),
              findsNothing,
              reason: 'Previous status "$prev" must never overlap "$next"',
            );
            expect(find.text(next), findsOneWidget);
          }
          prev = next;
        }
      },
    );
  });

  group('2 & 3. Manual-only capture + active live 4-corner detection', () {
    test('live detection stays active in manual mode with zero auto-captures', () {
      var now = DateTime(2026, 11, 28, 2, 0, 0);
      final ctrl = IosAutoCaptureController(clock: () => now);
      const quad = [
        Offset(0.12, 0.14),
        Offset(0.88, 0.14),
        Offset(0.88, 0.86),
        Offset(0.12, 0.86),
      ];

      for (var i = 0; i < 60; i++) {
        final d = ctrl.addFrame(
          const IosVisionFrameResult(
            corners: quad,
            confidence: 0.94,
            sharpness: 140.0,
            brightness: 145.0,
            source: 'segmentation',
          ),
          autoCaptureEnabled: false,
        );
        expect(d.corners, hasLength(4));
        expect(d.shouldAutoCapture, isFalse);
        now = now.add(const Duration(milliseconds: 70));
      }
    });

    testWidgets('shutter tap produces strictly one capture callback', (tester) async {
      var captures = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ScanControls(
              onGallery: () {},
              onCapture: () => captures++,
              onToggleFlash: () {},
              flashIcon: Icons.flash_off_rounded,
              flashLabel: 'Off',
              captureState: CaptureButtonState.detected,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byType(GestureDetector).at(1));
      await tester.pump();
      expect(captures, 1);
    });

    test('preview-to-image coordinate mapping matches sensor turns on Android and iOS', () {
      // Android 90° back sensor (non-upright local fallback): 1 clockwise turn.
      expect(
        outlineQuarterTurns(streamMatchesPreview: false, sensorOrientation: 90),
        1,
      );
      // iOS preview-matched stream: 0 extra turns.
      expect(
        outlineQuarterTurns(streamMatchesPreview: true, sensorOrientation: 90),
        0,
      );

      // 90° CW rotation maps sensor (0, 0) -> display (1, 0) and (0, 1) -> (0, 0).
      final rotatedTL = rotateSensorPoint(
        const Offset(0.1, 0.2),
        quarterTurns: 1,
        mirror: false,
      );
      expect(rotatedTL.dx, closeTo(0.8, 1e-6));
      expect(rotatedTL.dy, closeTo(0.1, 1e-6));

      // Portrait BoxFit.cover projection maps upright (0.5, 0.5) to exact canvas centre.
      final center = projectDocumentPoint(
        point: const Offset(0.5, 0.5),
        sourceSize: const Size(720, 1280),
        canvasSize: const Size(390, 844),
        quarterTurns: 0,
        mirror: false,
      );
      expect(center, isNotNull);
      expect(center!.dx, closeTo(195.0, 1e-6));
      expect(center.dy, closeTo(422.0, 1e-6));
    });
  });

  group('4. Post-capture cropping & resolution capping (portrait & landscape)', () {
    test('portrait perspective crop removes outer dark surroundings and keeps portrait aspect', () async {
      final dir = Directory.systemTemp.createTempSync('ino_crop_portrait_');
      try {
        final raw = _writeFramedDocumentJpeg(
          dir,
          'portrait.jpg',
          width: 800,
          height: 1200,
          docRect: const Rect.fromLTRB(0.15, 0.15, 0.85, 0.85),
        );

        final croppedPath = await DocumentCropService.rectify(
          raw.path,
          const [
            Offset(0.15, 0.15),
            Offset(0.85, 0.15),
            Offset(0.85, 0.85),
            Offset(0.15, 0.85),
          ],
        );
        expect(croppedPath, isNotNull);

        final decoded = img.decodeImage(File(croppedPath!).readAsBytesSync())!;
        expect(decoded.height, greaterThan(decoded.width),
            reason: 'Portrait document must stay portrait after crop');
        expect(decoded.width, closeTo(560, 4));
        expect(decoded.height, closeTo(840, 4));

        // Sample interior pixels near all 4 edges: surroundings (rgb 20) must be gone.
        for (final pt in [
          (20, 20),
          (decoded.width - 20, 20),
          (decoded.width - 20, decoded.height - 20),
          (20, decoded.height - 20),
          (decoded.width ~/ 2, decoded.height ~/ 2),
        ]) {
          final p = decoded.getPixel(pt.$1, pt.$2);
          expect(p.r, greaterThan(200),
              reason: 'Cropped output must contain document pixels, not dark surround');
        }
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('landscape perspective crop removes outer surroundings and keeps landscape aspect', () async {
      final dir = Directory.systemTemp.createTempSync('ino_crop_landscape_');
      try {
        final raw = _writeFramedDocumentJpeg(
          dir,
          'landscape.jpg',
          width: 1200,
          height: 800,
          docRect: const Rect.fromLTRB(0.12, 0.18, 0.88, 0.82),
        );

        final croppedPath = await DocumentCropService.rectify(
          raw.path,
          const [
            Offset(0.12, 0.18),
            Offset(0.88, 0.18),
            Offset(0.88, 0.82),
            Offset(0.12, 0.82),
          ],
        );
        expect(croppedPath, isNotNull);

        final decoded = img.decodeImage(File(croppedPath!).readAsBytesSync())!;
        expect(decoded.width, greaterThan(decoded.height),
            reason: 'Landscape document must stay landscape after crop');
        expect(decoded.width, closeTo(912, 4));
        expect(decoded.height, closeTo(512, 4));

        final center = decoded.getPixel(decoded.width ~/ 2, decoded.height ~/ 2);
        expect(center.r, greaterThan(200));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('ScanCaptureProcessor.uprightJpeg skips already-upright <=2000px JPEG and caps oversized EXIF-rotated capture', () async {
      final dir = Directory.systemTemp.createTempSync('ino_upright_cap_');
      try {
        // 1) Already upright & <= 2000px -> passthrough (0 re-encode)
        final clean = _writeFramedDocumentJpeg(
          dir,
          'already_clean.jpg',
          width: 1200,
          height: 1600,
          docRect: const Rect.fromLTRB(0.1, 0.1, 0.9, 0.9),
        );
        final swSkip = Stopwatch()..start();
        final passthrough = await ScanCaptureProcessor.uprightJpeg(clean.path);
        swSkip.stop();
        expect(passthrough, equals(clean.path));
        expect(swSkip.elapsedMilliseconds, lessThan(200));

        // 2) Oversized 3000x2000 capture with EXIF orientation 6 (90° CW) -> baked & capped <= 2000px
        final hugeRotated = _writeFramedDocumentJpeg(
          dir,
          'huge_rotated.jpg',
          width: 3000,
          height: 2000,
          docRect: const Rect.fromLTRB(0.1, 0.1, 0.9, 0.9),
          exifOrientation: 6,
        );
        final fixedPath = await ScanCaptureProcessor.uprightJpeg(hugeRotated.path);
        expect(fixedPath, isNot(equals(hugeRotated.path)));

        final header = await DocumentFileService.inspectJpegHeader(File(fixedPath));
        expect(header, isNotNull);
        expect(header!.orientation, 1);
        expect(math.max(header.width, header.height), lessThanOrEqualTo(ScanCaptureProcessor.kMaxCaptureDimension));
        // After 90° CW bake of 3000x2000 -> portrait 1333x2000.
        expect(header.height, greaterThan(header.width));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('5 & 6. Multi-page PDF generation preserves order, orientation, and skips bad pages', () {
    test('ScanPdfService.buildPdf embeds portrait + landscape pages in order (direct + isolate paths)', () async {
      final dir = Directory.systemTemp.createTempSync('ino_multipage_pdf_');
      String? pdfPath;
      try {
        final p1Portrait = _writeFramedDocumentJpeg(
          dir,
          'p1_portrait.jpg',
          width: 800,
          height: 1200,
          docRect: const Rect.fromLTRB(0.05, 0.05, 0.95, 0.95),
        );
        final p2Landscape = _writeFramedDocumentJpeg(
          dir,
          'p2_landscape.jpg',
          width: 1200,
          height: 800,
          docRect: const Rect.fromLTRB(0.05, 0.05, 0.95, 0.95),
        );
        final p3Rotated = _writeFramedDocumentJpeg(
          dir,
          'p3_rotated.jpg',
          width: 1000,
          height: 700,
          docRect: const Rect.fromLTRB(0.05, 0.05, 0.95, 0.95),
          exifOrientation: 6, // triggers isolate bake -> portrait 700x1000
        );

        pdfPath = await ScanPdfService.instance.buildPdf(
          [
            p1Portrait.path,
            '${dir.path}/missing_page.jpg', // gracefully skipped
            p2Landscape.path,
            p3Rotated.path,
          ],
          fileName: 'ino_test_multipage_${DateTime.now().microsecondsSinceEpoch}.pdf',
        );

        final pdfFile = File(pdfPath);
        expect(pdfFile.existsSync(), isTrue);
        final bytes = pdfFile.readAsBytesSync();
        final text = String.fromCharCodes(bytes);
        expect(text.startsWith('%PDF-'), isTrue);
        // 3 valid pages embedded; missing page skipped cleanly.
        expect(RegExp(r'/Type\s*/Page\b').allMatches(text).length, 3);
      } finally {
        if (pdfPath != null) {
          try {
            File(pdfPath).deleteSync();
          } catch (_) {}
        }
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('7. OCR progress accuracy, slow-stage feedback, and error/timeout recovery', () {
    test('OcrStage.startedProgress accurately reflects completed work (refining starts at 52%, not 88%)', () {
      expect(OcrStage.uploading.startedProgress, closeTo(0.00, 1e-6));
      expect(OcrStage.preparing.startedProgress, closeTo(0.04, 1e-6));
      expect(OcrStage.extractingText.startedProgress, closeTo(0.20, 1e-6));
      expect(OcrStage.identifyingType.startedProgress, closeTo(0.42, 1e-6));
      expect(OcrStage.readingFields.startedProgress, closeTo(0.46, 1e-6));
      expect(OcrStage.refining.startedProgress, closeTo(0.52, 1e-6));
      expect(OcrStage.saving.startedProgress, closeTo(0.88, 1e-6));
      expect(OcrStage.finishing.startedProgress, closeTo(1.00, 1e-6));

      // Monotonically non-decreasing across all stages.
      for (var i = 1; i < OcrStage.values.length; i++) {
        expect(
          OcrStage.values[i].startedProgress,
          greaterThan(OcrStage.values[i - 1].startedProgress),
        );
      }
    });

    testWidgets(
      'OcrProcessingScreen shows 52% while refining, displays slow notice without faking progress, then completes at 100%',
      (tester) async {
        final repo = _ControllableScanRepository();
        final completer = Completer<OcrResult>();
        repo.nextCompleter = completer;
        ScanRepository.instance = repo;

        OcrResult? delivered;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light,
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: const [AppLocalizations.delegate],
            home: OcrProcessingScreen(
              imagePath: '/tmp/dummy.jpg',
              slowAfter: const Duration(milliseconds: 500),
              extractTimeout: const Duration(seconds: 10),
              onResult: (r) => delivered = r,
              onFailed: () {},
            ),
          ),
        );
        await tester.pump();

        // Pipeline enters refining: ring must show 52% (completed work), NOT 88%.
        repo.lastOnStage?.call(OcrStage.refining);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('52%'), findsOneWidget);
        expect(find.text('88%'), findsNothing);

        // Slow timer elapsed while refining still runs: reassuring copy appears,
        // percentage stays strictly honest at 52% (no fake progress).
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          find.text('Still working — your document is being processed.'),
          findsOneWidget,
        );
        expect(find.text('52%'), findsOneWidget);

        // Refining completes -> saving starts -> progress moves to 88%.
        repo.lastOnStage?.call(OcrStage.saving);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('88%'), findsOneWidget);

        // Finishing -> 100% -> delivers OcrResult cleanly.
        repo.lastOnStage?.call(OcrStage.finishing);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('100%'), findsOneWidget);

        completer.complete(
          const OcrResult(
            documentName: 'PAN Card',
            documentNumber: 'ABCDE1234F',
            detectedType: 'PAN Card',
            suggestedWallet: 'Identity Wallet',
            category: 'Identity',
            confidence: DetectionConfidence.high,
          ),
        );
        await tester.pump();
        expect(delivered, isNotNull);
        expect(delivered!.documentName, 'PAN Card');
      },
    );

    testWidgets(
      'OcrProcessingScreen never hangs on timeout and recovers via Retry / Manual Entry',
      (tester) async {
        final repo = _ControllableScanRepository()..hangForever = true;
        ScanRepository.instance = repo;

        OcrResult? delivered;
        var manualChosen = false;

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light,
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: const [AppLocalizations.delegate],
            home: OcrProcessingScreen(
              imagePath: '/tmp/hung.jpg',
              slowAfter: const Duration(milliseconds: 200),
              extractTimeout: const Duration(milliseconds: 800),
              onResult: (r) => delivered = r,
              onFailed: () => manualChosen = true,
            ),
          ),
        );
        await tester.pump();

        // Advance past extractTimeout: screen must transition to failure UI, never stick.
        await tester.pump(const Duration(milliseconds: 900));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Try Again'), findsOneWidget);
        expect(find.text('Manual Entry'), findsOneWidget);
        expect(delivered, isNull);
        expect(manualChosen, isFalse);

        // Retry with healthy repo -> succeeds cleanly.
        repo.hangForever = false;
        await tester.tap(find.text('Try Again'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(delivered, isNotNull);
        expect(delivered!.documentName, 'PAN Card');
      },
    );
  });
}
