import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:inoapp/services/document_file_service.dart';
import 'package:inoapp/services/scan_capture_processor.dart';
import 'package:inoapp/services/scan_pdf_service.dart';

File _writeJpeg(
  Directory dir,
  String name, {
  required int width,
  required int height,
  int quality = 85,
}) {
  final image = img.Image(width: width, height: height);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      image.setPixelRgb(x, y, (x * 7) & 0xFF, (y * 11) & 0xFF, 180);
    }
  }
  final file = File('${dir.path}/$name');
  file.writeAsBytesSync(img.encodeJpg(image, quality: quality));
  return file;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  group('ScanCaptureProcessor & ScanPdfService Android dimension contract', () {
    test('kAndroidMaxCaptureDimension matches canonical 2000px capture limit', () {
      expect(
        ScanCaptureProcessor.kAndroidMaxCaptureDimension,
        equals(ScanCaptureProcessor.kMaxCaptureDimension),
      );
      expect(ScanCaptureProcessor.kAndroidMaxCaptureDimension, equals(2000));
    });

    test('uprightJpeg respects kAndroidMaxCaptureDimension cap', () async {
      final dir = Directory.systemTemp.createTempSync('ino_cap_dim_');
      try {
        final oversized = _writeJpeg(
          dir,
          'oversized.jpg',
          width: 2400,
          height: 1600,
        );
        final outPath = await ScanCaptureProcessor.uprightJpeg(
          oversized.path,
          maxDimension: ScanCaptureProcessor.kAndroidMaxCaptureDimension,
        );
        final header = await DocumentFileService.inspectJpegHeader(File(outPath));
        expect(header, isNotNull);
        expect(
          math.max(header!.width, header.height),
          lessThanOrEqualTo(ScanCaptureProcessor.kAndroidMaxCaptureDimension),
        );
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('ScanPdfService builds valid PDF on Android using canonical Android dimension cap', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final dir = Directory.systemTemp.createTempSync('ino_pdf_android_');
      String? pdfPath;
      try {
        final pageWithinCap = _writeJpeg(
          dir,
          'android_within_cap.jpg',
          width: 1200,
          height: 1600,
        );
        final pageOverCap = _writeJpeg(
          dir,
          'android_over_cap.jpg',
          width: 2400,
          height: 1800,
        );

        pdfPath = await ScanPdfService.instance.buildPdf(
          [pageWithinCap.path, pageOverCap.path],
          fileName: 'android_cap_test_${DateTime.now().microsecondsSinceEpoch}.pdf',
        );

        final pdfFile = File(pdfPath);
        expect(pdfFile.existsSync(), isTrue);
        final bytes = pdfFile.readAsBytesSync();
        expect(bytes.length, greaterThan(100));
        // PDF header "%PDF-"
        expect(String.fromCharCodes(bytes.take(5)), equals('%PDF-'));
      } finally {
        if (pdfPath != null) {
          final f = File(pdfPath);
          if (f.existsSync()) f.deleteSync();
        }
        dir.deleteSync(recursive: true);
      }
    });

    test('ScanPdfService builds valid PDF on iOS without altering iOS path', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final dir = Directory.systemTemp.createTempSync('ino_pdf_ios_');
      String? pdfPath;
      try {
        final page = _writeJpeg(
          dir,
          'ios_page.jpg',
          width: 1000,
          height: 1400,
        );

        pdfPath = await ScanPdfService.instance.buildPdf(
          [page.path],
          fileName: 'ios_cap_test_${DateTime.now().microsecondsSinceEpoch}.pdf',
        );

        final pdfFile = File(pdfPath);
        expect(pdfFile.existsSync(), isTrue);
        final bytes = pdfFile.readAsBytesSync();
        expect(String.fromCharCodes(bytes.take(5)), equals('%PDF-'));
      } finally {
        if (pdfPath != null) {
          final f = File(pdfPath);
          if (f.existsSync()) f.deleteSync();
        }
        dir.deleteSync(recursive: true);
      }
    });
  });
}
