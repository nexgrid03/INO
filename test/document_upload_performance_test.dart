import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/models/scan_models.dart';
import 'package:inoapp/screens/documents/add_document_screen.dart';
import 'package:inoapp/screens/scan/scanner_screen.dart';
import 'package:inoapp/services/document_crop_service.dart';
import 'package:inoapp/services/document_file_service.dart';
import 'package:inoapp/services/ios_auto_capture_controller.dart';
import 'package:inoapp/services/ios_vision_scanner_service.dart';
import 'package:inoapp/widgets/scan/scan_controls.dart';

/// Creates a noisy JPEG of [width]x[height] so the encoded file size exceeds
/// 500 KB (realistic phone photo), optionally injecting an EXIF orientation tag.
File _writeNoisyJpeg(
  Directory dir,
  String name, {
  required int width,
  required int height,
  int quality = 85,
  int? exifOrientation,
}) {
  final im = img.Image(width: width, height: height);
  var seed = 0x12345678;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      seed = (seed * 1664525 + 1013904223) & 0xFFFFFFFF;
      im.setPixelRgb(
        x,
        y,
        (seed >> 16) & 0xFF,
        (seed >> 8) & 0xFF,
        seed & 0xFF,
      );
    }
  }
  if (exifOrientation != null) {
    im.exif.imageIfd.orientation = exifOrientation;
  }
  final bytes = img.encodeJpg(im, quality: quality);
  final file = File('${dir.path}/$name');
  file.writeAsBytesSync(bytes);
  return file;
}

/// Injects a custom APP1 segment right after the JPEG SOI (`FF D8`) marker.
File _injectApp1Segment(Directory dir, String name, File baseJpeg, List<int> app1Payload) {
  final src = baseJpeg.readAsBytesSync();
  final segLen = app1Payload.length + 2;
  final out = BytesBuilder()
    ..add(src.sublist(0, 2)) // FF D8
    ..add([0xFF, 0xE1, (segLen >> 8) & 0xFF, segLen & 0xFF])
    ..add(app1Payload)
    ..add(src.sublist(2));
  final file = File('${dir.path}/$name');
  file.writeAsBytesSync(out.toBytes());
  return file;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Fix 1: Single-page JPEG contract & multi-page PDF reuse', () {
    test('single-page scan always uploads JPEG even when a prebuilt PDF exists', () async {
      final dir = Directory.systemTemp.createTempSync('ino_single_page_');
      try {
        final jpg = File('${dir.path}/page1.jpg')
          ..writeAsBytesSync(img.encodeJpg(img.Image(width: 200, height: 300)));
        final prebuiltPdf = File('${dir.path}/prebuilt.pdf')
          ..writeAsBytesSync(Uint8List.fromList([0x25, 0x50, 0x44, 0x46, 0x2D]));

        var pdfBuilt = false;
        final resolved = await AddDocumentScreen.resolveUploadPathForPages(
          pages: [jpg.path],
          localFilePath: jpg.path,
          prebuiltPdfPath: prebuiltPdf.path,
          buildPdf: (_) async {
            pdfBuilt = true;
            return '${dir.path}/rebuilt.pdf';
          },
        );

        expect(resolved, equals(jpg.path));
        expect(pdfBuilt, isFalse);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('multi-page scan reuses valid prebuilt PDF and rebuilds when invalidated', () async {
      final dir = Directory.systemTemp.createTempSync('ino_multi_page_');
      try {
        final p1 = File('${dir.path}/p1.jpg')
          ..writeAsBytesSync(img.encodeJpg(img.Image(width: 200, height: 300)));
        final p2 = File('${dir.path}/p2.jpg')
          ..writeAsBytesSync(img.encodeJpg(img.Image(width: 200, height: 300)));
        final prebuiltPdf = File('${dir.path}/prebuilt.pdf')
          ..writeAsBytesSync(Uint8List.fromList([0x25, 0x50, 0x44, 0x46, 0x2D]));

        var buildCount = 0;
        final reused = await AddDocumentScreen.resolveUploadPathForPages(
          pages: [p1.path, p2.path],
          localFilePath: p1.path,
          prebuiltPdfPath: prebuiltPdf.path,
          buildPdf: (_) async {
            buildCount++;
            return '${dir.path}/rebuilt.pdf';
          },
        );
        expect(reused, equals(prebuiltPdf.path));
        expect(buildCount, 0);

        // After page add/remove, prebuiltPdfPath is invalidated (null) -> must rebuild.
        final rebuilt = await AddDocumentScreen.resolveUploadPathForPages(
          pages: [p1.path, p2.path],
          localFilePath: p1.path,
          prebuiltPdfPath: null,
          buildPdf: (_) async {
            buildCount++;
            return '${dir.path}/rebuilt.pdf';
          },
        );
        expect(rebuilt, equals('${dir.path}/rebuilt.pdf'));
        expect(buildCount, 1);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('Fix 2: DocumentFileService EXIF/TIFF validation & smart skip', () {
    test('skips redundant re-encoding for already-upright <=2400px JPEG >=500KB', () async {
      final dir = Directory.systemTemp.createTempSync('ino_perf_skip_');
      try {
        final file = _writeNoisyJpeg(
          dir,
          'already_optimized.jpg',
          width: 750,
          height: 900,
          quality: 85,
        );
        final size = file.lengthSync();
        expect(size, greaterThan(500 * 1024));
        expect(size, lessThan(1800 * 1024));

        final header = await DocumentFileService.inspectJpegHeader(file);
        expect(header, isNotNull);
        expect(header!.width, 750);
        expect(header.height, 900);
        expect(header.orientation, 1);

        final sw = Stopwatch()..start();
        final out = await DocumentFileService.instance.optimizeForUpload(file.path);
        sw.stop();

        expect(out, equals(file.path));
        expect(sw.elapsedMilliseconds, lessThan(250));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('still optimizes JPEGs with non-upright EXIF orientation (6 = 90 CW)', () async {
      final dir = Directory.systemTemp.createTempSync('ino_perf_exif_');
      try {
        final file = _writeNoisyJpeg(
          dir,
          'rotated_camera.jpg',
          width: 750,
          height: 900,
          quality: 85,
          exifOrientation: 6,
        );
        expect(file.lengthSync(), greaterThan(500 * 1024));

        final header = await DocumentFileService.inspectJpegHeader(file);
        expect(header, isNotNull);
        expect(header!.orientation, 6);

        final out = await DocumentFileService.instance.optimizeForUpload(file.path);
        expect(out, isNot(equals(file.path)));
        expect(File(out).existsSync(), isTrue);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('malformed or uncertain EXIF returns null header and triggers safe fallback', () async {
      final dir = Directory.systemTemp.createTempSync('ino_perf_bad_exif_');
      try {
        final base = _writeNoisyJpeg(
          dir,
          'base.jpg',
          width: 750,
          height: 900,
          quality: 85,
        );

        // 1) Truncated Exif APP1
        final truncated = _injectApp1Segment(
          dir,
          'truncated_exif.jpg',
          base,
          [0x45, 0x78, 0x69, 0x66, 0x00, 0x00, 0x49, 0x49], // missing magic/IFD
        );
        expect(await DocumentFileService.inspectJpegHeader(truncated), isNull);

        // 2) Bad TIFF magic (99 instead of 42)
        final badMagic = _injectApp1Segment(
          dir,
          'bad_magic.jpg',
          base,
          [
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // Exif\0\0
            0x49, 0x49, // II little-endian
            0x63, 0x00, // magic 99 != 42
            0x08, 0x00, 0x00, 0x00, // IFD offset 8
            0x00, 0x00, // 0 entries
          ],
        );
        expect(await DocumentFileService.inspectJpegHeader(badMagic), isNull);

        // 3) Invalid IFD offset 0
        final zeroIfd = _injectApp1Segment(
          dir,
          'zero_ifd.jpg',
          base,
          [
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
            0x49, 0x49,
            0x2A, 0x00,
            0x00, 0x00, 0x00, 0x00, // IFD offset 0 < 8
            0x00, 0x00,
          ],
        );
        expect(await DocumentFileService.inspectJpegHeader(zeroIfd), isNull);

        // 4) Out-of-range orientation value (9)
        final badOrient = _injectApp1Segment(
          dir,
          'bad_orient.jpg',
          base,
          [
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
            0x49, 0x49,
            0x2A, 0x00,
            0x08, 0x00, 0x00, 0x00, // IFD offset 8
            0x01, 0x00, // 1 entry
            0x12, 0x01, // tag 0x0112 (Orientation)
            0x03, 0x00, // type SHORT (3)
            0x01, 0x00, 0x00, 0x00, // count 1
            0x09, 0x00, 0x00, 0x00, // value 9 (out of 1..8)
          ],
        );
        expect(await DocumentFileService.inspectJpegHeader(badOrient), isNull);

        // 5) Wrong tag type (LONG=4 instead of SHORT=3)
        final wrongType = _injectApp1Segment(
          dir,
          'wrong_type.jpg',
          base,
          [
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
            0x49, 0x49,
            0x2A, 0x00,
            0x08, 0x00, 0x00, 0x00,
            0x01, 0x00,
            0x12, 0x01,
            0x04, 0x00, // type LONG (4) != 3
            0x01, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x00,
          ],
        );
        expect(await DocumentFileService.inspectJpegHeader(wrongType), isNull);

        // Confirm optimizeForUpload falls back to re-encoding instead of skipping.
        final out = await DocumentFileService.instance.optimizeForUpload(badOrient.path);
        expect(out, isNot(equals(badOrient.path)));
        expect(File(out).existsSync(), isTrue);

        // 6) Non-EXIF APP1 (XMP) must be ignored cleanly, still reading SOF.
        final xmpApp1 = _injectApp1Segment(
          dir,
          'xmp_only.jpg',
          base,
          'http://ns.adobe.com/xap/1.0/\x00<x/>'.codeUnits,
        );
        final xmpHeader = await DocumentFileService.inspectJpegHeader(xmpApp1);
        expect(xmpHeader, isNotNull);
        expect(xmpHeader!.orientation, 1);
        expect(xmpHeader.width, 750);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('oversized upright JPEG (>2400px) and PDF pass-through behave correctly', () async {
      final dir = Directory.systemTemp.createTempSync('ino_perf_oversized_');
      try {
        // Oversized JPEG > 2400px must NOT skip compression
        final huge = _writeNoisyJpeg(
          dir,
          'huge.jpg',
          width: 2500,
          height: 600,
          quality: 85,
        );
        expect(huge.lengthSync(), greaterThan(500 * 1024));
        final outImg = await DocumentFileService.instance.optimizeForUpload(huge.path);
        expect(outImg, isNot(equals(huge.path)));

        // PDF always passes through untouched
        final pdf = File('${dir.path}/existing.pdf');
        pdf.writeAsBytesSync(Uint8List.fromList(List.filled(600 * 1024, 0x25)));
        expect(await DocumentFileService.instance.optimizeForUpload(pdf.path), equals(pdf.path));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('Fix 3: Manual-only scanner capture (Android & iOS)', () {
    test('holding a detected document steady for 10 seconds never triggers auto-capture', () {
      var now = DateTime(2026, 11, 28, 1, 0, 0);
      final ctrl = IosAutoCaptureController(clock: () => now);
      const frame = IosVisionFrameResult(
        corners: [
          Offset(0.15, 0.15),
          Offset(0.85, 0.15),
          Offset(0.85, 0.85),
          Offset(0.15, 0.85),
        ],
        confidence: 0.95,
        sharpness: 150.0,
        brightness: 140.0,
        source: 'segmentation',
      );

      // Simulate 10 full seconds (~150 frames @ 70ms) with manual-only mode.
      var autoCaptures = 0;
      for (int i = 0; i < 150; i++) {
        final d = ctrl.addFrame(frame, autoCaptureEnabled: false);
        expect(d.corners, hasLength(4),
            reason: 'Live 4-corner detection must remain active');
        if (d.shouldAutoCapture) autoCaptures++;
        now = now.add(const Duration(milliseconds: 70));
      }
      expect(autoCaptures, 0,
          reason: 'Zero automatic photographs may fire over 10s steady hold');
    });

    testWidgets('ScannerScreen renders cleanly with Auto/Manual toggle support and shutter fires once per tap',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [AppLocalizations.delegate],
          home: ScannerScreen(
            onClose: () {},
            onCaptured: (_) {},
          ),
        ),
      );
      await tester.pump();

      final scannerSrc =
          File('lib/screens/scan/scanner_screen.dart').readAsStringSync();
      expect(scannerSrc.contains('Auto capture'), isTrue);
      expect(scannerSrc.contains('Manual'), isTrue);

      // Verify ScanControls shutter fires exactly once per tap.
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ScanControls(
              onGallery: () {},
              onCapture: () => taps++,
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
      expect(taps, 1);
    });

    test('perspective cropping still executes cleanly after manual capture', () async {
      final dir = Directory.systemTemp.createTempSync('ino_manual_crop_');
      try {
        final raw = File('${dir.path}/captured.jpg')
          ..writeAsBytesSync(img.encodeJpg(img.Image(width: 400, height: 600)));
        final cropped = await DocumentCropService.rectify(
          raw.path,
          const [
            Offset(0.1, 0.1),
            Offset(0.9, 0.1),
            Offset(0.9, 0.9),
            Offset(0.1, 0.9),
          ],
        );
        expect(cropped, isNotNull);
        expect(File(cropped!).existsSync(), isTrue);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('Phase 1: AddDocumentScreen Save-flow double-tap safety', () {
    testWidgets('rapid double-tap on Save Document opens only one consent sheet',
        (tester) async {
      tester.view.physicalSize = const Size(1500, 6000);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final dir = Directory.systemTemp.createTempSync('ino_perf_save_');
      try {
        final pdf = File('${dir.path}/prebuilt.pdf')
          ..writeAsBytesSync(Uint8List.fromList([0x25, 0x50, 0x44, 0x46, 0x2D]));
        final p1 = File('${dir.path}/p1.jpg')
          ..writeAsBytesSync(img.encodeJpg(img.Image(width: 100, height: 100)));
        final p2 = File('${dir.path}/p2.jpg')
          ..writeAsBytesSync(img.encodeJpg(img.Image(width: 100, height: 100)));

        const prefill = OcrResult(
          documentName: 'Test Doc',
          detectedType: 'PAN Card',
          suggestedWallet: 'Identity Wallet',
          category: 'Identity',
          confidence: DetectionConfidence.high,
        );

        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: const [AppLocalizations.delegate],
            home: AddDocumentScreen(
              initialWallet: 'Identity Wallet',
              initialFilePath: pdf.path,
              initialPages: [p1.path, p2.path],
              prefill: prefill,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        final saveBtn = find.text('Save Document');
        expect(saveBtn, findsOneWidget);

        await tester.tap(saveBtn);
        await tester.tap(saveBtn, warnIfMissed: false);
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.byIcon(Icons.verified_user_rounded), findsOneWidget);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });
}
