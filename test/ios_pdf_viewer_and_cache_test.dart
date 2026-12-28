import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/models/wallet_detail_models.dart';
import 'package:inoapp/screens/wallet/document_viewer_screen.dart';
import 'package:inoapp/services/document_file_service.dart';
import 'package:inoapp/services/ios_pdf_viewer_service.dart';
import 'package:inoapp/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _kSampleStoragePath =
    '972d8def-5fb8-4b0d-a13d-0721162720bb/1798015978140.pdf';

final _kMinimalValidPdfBytes = '%PDF-1.4\n1 0 obj<<>>endobj\n%%EOF\n'.codeUnits;

/// Keeps `google_fonts` runtime font fetches pending during headless tests so
/// `tester.runAsync()` never trips HTTP 400 or font checksum exceptions.
class _SilentFontHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _StubHttpClient();
}

class _StubHttpClient implements HttpClient {
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) =>
      Completer<HttpClientRequest>().future;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      Completer<HttpClientRequest>().future;

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late Directory cacheDir;
  HttpOverrides? previousHttpOverrides;

  setUp(() {
    previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = _SilentFontHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    tempRoot = Directory.systemTemp.createTempSync('ino_ios_pdf_test_');
    cacheDir = Directory('${tempRoot.path}/ino_documents')..createSync();
    DocumentFileService.instance.resetForTest();
    IosPdfViewerService.instance.resetForTest();
    DocumentFileService.instance.cacheDirOverride = () async => cacheDir;
  });

  tearDown(() {
    HttpOverrides.global = previousHttpOverrides;
    DocumentFileService.instance.resetForTest();
    IosPdfViewerService.instance.resetForTest();
    try {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  DocumentRecord makeRecord({
    required String filePath,
    String name = 'Property Sale Deed',
  }) {
    final now = DateTime(2026, 6, 15);
    return DocumentRecord(
      id: 'prop-pdf-test-1',
      name: name,
      category: 'Sale Deed',
      icon: Icons.picture_as_pdf_rounded,
      uploadedAt: now,
      updatedAt: now,
      status: DocumentStatus.active,
      filePath: filePath,
    );
  }

  Widget wrapViewer(DocumentRecord record) => MaterialApp(
        theme: AppTheme.light,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: DocumentViewerScreen(
          key: ValueKey(record.filePath),
          record: record,
          walletName: 'Property Wallet',
          accent: const [Color(0xFF098F90), Color(0xFF0E7490)],
        ),
      );

  group('DocumentFileService iOS PDF cache naming, validation & cleanup', () {
    test('iOS uses clean .pdf cache key without _pdf suffix; Android is unchanged',
        () {
      DocumentFileService.debugIsIosOverride = true;
      expect(
        DocumentFileService.instance.cacheFileNameFor(_kSampleStoragePath),
        equals('972d8def_5fb8_4b0d_a13d_0721162720bb_1798015978140.pdf'),
      );
      // Non-PDF files keep existing cache key even on iOS.
      expect(
        DocumentFileService.instance
            .cacheFileNameFor('972d8def-5fb8-4b0d-a13d-0721162720bb/photo.jpg'),
        equals('972d8def_5fb8_4b0d_a13d_0721162720bb_photo_jpg.jpg'),
      );

      // Android behaviour stays completely unchanged.
      DocumentFileService.debugIsIosOverride = false;
      expect(
        DocumentFileService.instance.cacheFileNameFor(_kSampleStoragePath),
        equals('972d8def_5fb8_4b0d_a13d_0721162720bb_1798015978140_pdf.pdf'),
      );
    });

    test(
        'iOS purges legacy *_pdf copies, rejects corrupt cached PDF, and reuses valid cached PDF',
        () async {
      DocumentFileService.debugIsIosOverride = true;

      // Seed bad legacy files and a corrupt non-PDF at the clean cache path.
      final legacyDouble = File(
        '${cacheDir.path}/972d8def_5fb8_4b0d_a13d_0721162720bb_1798015978140_pdf.pdf',
      )..writeAsStringSync('stale legacy copy');
      final legacyNoExt = File(
        '${cacheDir.path}/972d8def_5fb8_4b0d_a13d_0721162720bb_1798015978140_pdf',
      )..writeAsStringSync('stale no-ext copy');
      final corruptCurrent = File(
        '${cacheDir.path}/972d8def_5fb8_4b0d_a13d_0721162720bb_1798015978140.pdf',
      )..writeAsStringSync('<html>not a pdf</html>');

      var downloads = 0;
      DocumentFileService.instance.downloadToFileOverride =
          (objectPath, dest) async {
        downloads++;
        await dest.writeAsBytes(_kMinimalValidPdfBytes, flush: true);
      };

      final file = await DocumentFileService.instance
          .ensureLocal(_kSampleStoragePath);

      expect(downloads, equals(1));
      expect(file.path.endsWith('.pdf'), isTrue);
      expect(file.path.endsWith('_pdf.pdf'), isFalse);
      expect(await DocumentFileService.isValidPdfFile(file), isTrue);
      expect(legacyDouble.existsSync(), isFalse);
      expect(legacyNoExt.existsSync(), isFalse);
      expect(corruptCurrent.existsSync(), isTrue); // Replaced with valid PDF.

      // Subsequent call reuses the valid cached PDF without re-downloading.
      final cached = await DocumentFileService.instance
          .ensureLocal(_kSampleStoragePath);
      expect(downloads, equals(1));
      expect(cached.path, equals(file.path));
    });

    test(
        'iOS preview copy stays inside cache dir (not Documents), ends in .pdf, and clears on sign-out',
        () async {
      DocumentFileService.debugIsIosOverride = true;
      final src = File('${cacheDir.path}/raw_source.pdf')
        ..writeAsBytesSync(_kMinimalValidPdfBytes);

      final preview = await DocumentFileService.instance.ensureIosPdfPreviewFile(
        src,
        displayName: '972d8def_5fb8_4b0d_a13d_0721162720bb_1798015978140_pdf',
      );

      expect(preview.existsSync(), isTrue);
      expect(preview.parent.path, equals(cacheDir.path));
      expect(preview.path.endsWith('.pdf'), isTrue);
      expect(preview.path.endsWith('_pdf.pdf'), isFalse);

      // Sign-out calls DocumentFileService.instance.clearCache() and removes it.
      await DocumentFileService.instance.clearCache();
      expect(preview.existsSync(), isFalse);
      expect(cacheDir.existsSync(), isFalse);
    });
  });

  group('DocumentViewerScreen iOS PDFKit integration', () {
    void usePhoneViewport(WidgetTester tester) {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(420, 1200);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
    }

    Future<void> flushIo(
      WidgetTester tester, {
      bool Function()? until,
    }) async {
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
        if (until != null && until()) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets(
        'opens Property PDF natively on iOS with clean .pdf path in cache dir',
        (tester) async {
      usePhoneViewport(tester);
      DocumentFileService.debugIsIosOverride = true;
      IosPdfViewerService.debugIsIosOverride = true;

      DocumentFileService.instance.downloadToFileOverride =
          (objectPath, dest) async {
        await dest.writeAsBytes(_kMinimalValidPdfBytes, flush: true);
      };

      String? openedPath;
      String? openedTitle;
      IosPdfViewerService.instance.openPdfOverride = (path, title) async {
        openedPath = path;
        openedTitle = title;
        return IosPdfOpenResult.opened;
      };

      await tester.pumpWidget(
        wrapViewer(makeRecord(filePath: _kSampleStoragePath)),
      );
      await flushIo(tester);

      await tester.tap(find.text('Open PDF'));
      await flushIo(tester);

      expect(openedPath, isNotNull);
      expect(openedPath!.endsWith('.pdf'), isTrue);
      expect(openedPath!.endsWith('_pdf.pdf'), isFalse);
      expect(File(openedPath!).parent.path, equals(cacheDir.path));
      expect(openedTitle, equals('Property Sale Deed'));
    });

    testWidgets(
        're-downloads PDF once when native viewer reports invalidPdf, and opens on valid retry',
        (tester) async {
      usePhoneViewport(tester);
      DocumentFileService.debugIsIosOverride = true;
      IosPdfViewerService.debugIsIosOverride = true;

      var downloads = 0;
      DocumentFileService.instance.downloadToFileOverride =
          (objectPath, dest) async {
        downloads++;
        await dest.writeAsBytes(_kMinimalValidPdfBytes, flush: true);
      };

      var openAttempts = 0;
      IosPdfViewerService.instance.openPdfOverride = (path, title) async {
        openAttempts++;
        return openAttempts == 1
            ? IosPdfOpenResult.invalidPdf
            : IosPdfOpenResult.opened;
      };

      await tester.pumpWidget(
        wrapViewer(makeRecord(filePath: _kSampleStoragePath)),
      );
      await flushIo(tester);
      expect(downloads, equals(1)); // Initial _resolve download.

      await tester.tap(find.text('Open PDF'));
      await flushIo(tester, until: () => openAttempts >= 2);

      expect(downloads, equals(2)); // Exactly one forced re-download.
      expect(openAttempts, equals(2));
      expect(
        find.text('Unable to open PDF. The file is damaged or not a valid PDF.'),
        findsNothing,
      );
    });

    testWidgets(
        'shows clear error when PDF remains invalid after single re-download',
        (tester) async {
      usePhoneViewport(tester);
      DocumentFileService.debugIsIosOverride = true;
      IosPdfViewerService.debugIsIosOverride = true;

      var downloads = 0;
      DocumentFileService.instance.downloadToFileOverride =
          (objectPath, dest) async {
        downloads++;
        // Server returns non-PDF bytes both times.
        await dest.writeAsString('not-a-pdf-payload', flush: true);
      };

      var nativeOpenCalls = 0;
      IosPdfViewerService.instance.openPdfOverride = (path, title) async {
        nativeOpenCalls++;
        return IosPdfOpenResult.opened;
      };

      await tester.pumpWidget(
        wrapViewer(makeRecord(filePath: _kSampleStoragePath)),
      );
      await flushIo(tester);
      expect(downloads, equals(1));

      await tester.tap(find.text('Open PDF'));
      await flushIo(tester);

      expect(downloads, equals(2)); // Initial + single re-download.
      expect(nativeOpenCalls, equals(0));
      expect(
        find.text('Unable to open PDF. The file is damaged or not a valid PDF.'),
        findsOneWidget,
      );
    });

    testWidgets(
        'does NOT invoke native iOS PDF viewer for non-PDF files on iOS or PDFs on Android',
        (tester) async {
      usePhoneViewport(tester);
      var nativePdfCalls = 0;
      IosPdfViewerService.instance.openPdfOverride = (path, title) async {
        nativePdfCalls++;
        return IosPdfOpenResult.opened;
      };

      // 1. Non-PDF file on iOS -> never routes to iOS PDFKit viewer.
      DocumentFileService.debugIsIosOverride = true;
      IosPdfViewerService.debugIsIosOverride = true;
      final docxFile = File('${tempRoot.path}/agreement.docx')
        ..writeAsStringSync('docx bytes');

      await tester.pumpWidget(
        wrapViewer(makeRecord(filePath: docxFile.path, name: 'Agreement')),
      );
      await flushIo(tester);
      // Remove the temp file before tapping so the host OS desktop opener is
      // not spawned on Windows while still exercising _openExternally().
      docxFile.deleteSync();
      await tester.tap(find.text('Open file'));
      await flushIo(tester);

      expect(nativePdfCalls, equals(0));
      expect(find.text('Could not load this file.'), findsOneWidget);

      // 2. PDF file on Android -> never routes to iOS PDFKit viewer.
      DocumentFileService.debugIsIosOverride = false;
      IosPdfViewerService.debugIsIosOverride = false;
      expect(IosPdfViewerService.isSupportedPlatform, isFalse);

      final pdfFile = File('${tempRoot.path}/deed.pdf')
        ..writeAsBytesSync(_kMinimalValidPdfBytes);

      await tester.pumpWidget(
        wrapViewer(makeRecord(filePath: pdfFile.path, name: 'Deed')),
      );
      await flushIo(tester);
      pdfFile.deleteSync();
      await tester.tap(find.text('Open PDF'));
      await flushIo(tester);

      expect(nativePdfCalls, equals(0));
      expect(find.text('Could not load this file.'), findsOneWidget);
    });
  });

  group('iOS AppDelegate.swift PDFKit channel contract', () {
    test('registers ino/pdf_viewer with PDFKit, privacy cover, and intact scanner',
        () {
      final swift = File('ios/Runner/AppDelegate.swift').readAsStringSync();
      expect(swift, contains('import PDFKit'));
      expect(swift, contains('setUpPdfViewerChannel(engineBridge.pluginRegistry)'));
      expect(swift, contains('MethodChannel(name: "ino/pdf_viewer"'));
      expect(swift, contains('PDFDocument(url: fileURL)'));
      expect(swift, contains('willResignActiveNotification'));
      expect(swift, contains('didBecomeActiveNotification'));
      // Existing scanner registrations remain untouched.
      expect(swift, contains('setUpDocumentScannerChannel(engineBridge.pluginRegistry)'));
      expect(swift, contains('setUpVisionScannerChannel(engineBridge.pluginRegistry)'));
    });
  });
}
