import 'dart:async';
import 'dart:io';
import 'dart:math' show Point;

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart'
    show ScannerMode;
import 'package:image/image.dart' as img;

import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/screens/scan/ocr_processing_screen.dart';
import 'package:inoapp/screens/scan/scan_flow_screen.dart';
import 'package:inoapp/screens/scan/scan_review_screen.dart';
import 'package:inoapp/screens/scan/scan_wallet_screen.dart';
import 'package:inoapp/screens/scan/scanner_screen.dart';
import 'package:inoapp/services/document_scanner_service.dart';

class _TrackingFakeCameraPlatform extends CameraPlatform {
  int availableCamerasCalls = 0;
  int createCameraCalls = 0;
  int initializeCameraCalls = 0;
  int _nextId = 1;
  final StreamController<CameraInitializedEvent> _initController =
      StreamController<CameraInitializedEvent>.broadcast();
  final StreamController<DeviceOrientationChangedEvent> _orientController =
      StreamController<DeviceOrientationChangedEvent>.broadcast();
  final StreamController<CameraResolutionChangedEvent> _resController =
      StreamController<CameraResolutionChangedEvent>.broadcast();
  final StreamController<CameraClosingEvent> _closingController =
      StreamController<CameraClosingEvent>.broadcast();
  final StreamController<CameraErrorEvent> _errorController =
      StreamController<CameraErrorEvent>.broadcast();

  @override
  Future<List<CameraDescription>> availableCameras() async {
    availableCamerasCalls++;
    return const [
      CameraDescription(
        name: '0',
        lensDirection: CameraLensDirection.back,
        sensorOrientation: 90,
      ),
    ];
  }

  @override
  Future<int> createCameraWithSettings(
    CameraDescription cameraDescription,
    MediaSettings? mediaSettings,
  ) async {
    createCameraCalls++;
    return _nextId++;
  }

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {
    initializeCameraCalls++;
    scheduleMicrotask(() {
      if (!_initController.isClosed) {
        _initController.add(
          CameraInitializedEvent(
            cameraId,
            1280,
            720,
            ExposureMode.auto,
            true,
            FocusMode.auto,
            true,
          ),
        );
      }
      if (!_orientController.isClosed) {
        _orientController.add(
          const DeviceOrientationChangedEvent(DeviceOrientation.portraitUp),
        );
      }
    });
  }

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      _initController.stream.where((e) => e.cameraId == cameraId);

  @override
  Stream<CameraResolutionChangedEvent> onCameraResolutionChanged(int cameraId) =>
      _resController.stream;

  @override
  Stream<CameraClosingEvent> onCameraClosing(int cameraId) =>
      _closingController.stream;

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) =>
      _errorController.stream;

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      _orientController.stream;

  @override
  Future<void> setFlashMode(int cameraId, FlashMode mode) async {}

  @override
  Future<void> setFocusMode(int cameraId, FocusMode mode) async {}

  @override
  Future<void> setExposureMode(int cameraId, ExposureMode mode) async {}

  @override
  Future<void> setFocusPoint(int cameraId, Point<double>? point) async {}

  @override
  Future<void> setExposurePoint(int cameraId, Point<double>? point) async {}

  @override
  Stream<CameraImageData> onStreamedFrameAvailable(
    int cameraId, {
    CameraImageStreamOptions? options,
  }) =>
      const Stream.empty();

  @override
  Widget buildPreview(int cameraId) =>
      const SizedBox.expand(key: Key('fallback-camera-preview'));

  @override
  Future<void> dispose(int cameraId) async {}
}

File _createTempJpeg(
  Directory dir,
  String name, {
  int r = 235,
  int g = 235,
  int b = 235,
}) {
  final file = File('${dir.path}/$name');
  final image = img.Image(width: 240, height: 320);
  img.fill(image, color: img.ColorRgb8(r, g, b));
  file.writeAsBytesSync(img.encodeJpg(image, quality: 90));
  return file;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const permChannel = MethodChannel('flutter.baseflow.com/permissions/methods');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late CameraPlatform originalCameraPlatform;
  late _TrackingFakeCameraPlatform fakeCamera;
  late Directory tempDir;

  setUp(() {
    originalCameraPlatform = CameraPlatform.instance;
    fakeCamera = _TrackingFakeCameraPlatform();
    CameraPlatform.instance = fakeCamera;
    tempDir = Directory.systemTemp.createTempSync('ino_mlkit_scanner_test_');
    ScannerScreen.clearCameraCache();
    DocumentScannerService.instance.androidScanOverride = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permChannel, (call) async {
      if (call.method == 'checkPermissionStatus') return 1;
      if (call.method == 'requestPermissions') return <int, int>{1: 1};
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDir.path;
    });
  });

  tearDown(() {
    DocumentScannerService.instance.androidScanOverride = null;
    CameraPlatform.instance = originalCameraPlatform;
    ScannerScreen.clearCameraCache();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Widget wrap(Widget child) => MaterialApp(
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [AppLocalizations.delegate],
        home: child,
      );

  group('Android ML Kit Document Scanner integration', () {
    testWidgets(
      '1-page Android ML Kit scan commits exact (pdfPath, [page1]) contract without starting CameraX',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        final page1 = _createTempJpeg(tempDir, 'mlkit_p1.jpg');

        int mlKitCalls = 0;
        ScannerMode? receivedMode;
        bool? receivedGallery;
        int? receivedLimit;

        DocumentScannerService.instance.androidScanOverride = ({
          required int pageLimit,
          required bool allowGalleryImport,
          required ScannerMode mode,
        }) async {
          mlKitCalls++;
          receivedLimit = pageLimit;
          receivedGallery = allowGalleryImport;
          receivedMode = mode;
          return [page1.path];
        };

        String? committedPdf;
        List<String>? committedPages;
        var closeCalled = false;

        await tester.pumpWidget(
          wrap(
            ScannerScreen(
              onClose: () => closeCalled = true,
              onCompleted: (pdfPath, pages) {
                committedPdf = pdfPath;
                committedPages = pages;
              },
            ),
          ),
        );

        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (committedPdf != null) break;
        }

        expect(mlKitCalls, 1);
        expect(receivedMode, ScannerMode.full);
        expect(receivedGallery, isTrue);
        expect(receivedLimit, greaterThanOrEqualTo(10));
        expect(closeCalled, isFalse);
        expect(committedPdf, isNotNull);
        expect(
          committedPdf!.toLowerCase().endsWith('.pdf'),
          isTrue,
          reason: '1-page scan must preserve exact onCompleted PDF contract',
        );
        expect(File(committedPdf!).existsSync(), isTrue);
        expect(File(committedPdf!).lengthSync(), greaterThan(0));
        expect(committedPages, hasLength(1));
        expect(File(committedPages!.first).existsSync(), isTrue);
        expect(
          fakeCamera.availableCamerasCalls,
          0,
          reason: 'CameraX must never start when ML Kit succeeds',
        );
        expect(fakeCamera.initializeCameraCalls, 0);
      },
    );

    testWidgets(
      'Multi-page Android ML Kit scan commits exact ordered pages & PDF and supports onCaptured-only callers',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        final p1 = _createTempJpeg(tempDir, 'multi_1.jpg', r: 240);
        final p2 = _createTempJpeg(tempDir, 'multi_2.jpg', g: 240);
        final p3 = _createTempJpeg(tempDir, 'multi_3.jpg', b: 240);

        DocumentScannerService.instance.androidScanOverride = ({
          required int pageLimit,
          required bool allowGalleryImport,
          required ScannerMode mode,
        }) async {
          return [p1.path, p2.path, p3.path];
        };

        String? committedPdf;
        List<String>? committedPages;

        await tester.pumpWidget(
          wrap(
            ScannerScreen(
              onClose: () {},
              onCompleted: (pdfPath, pages) {
                committedPdf = pdfPath;
                committedPages = pages;
              },
            ),
          ),
        );

        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (committedPdf != null) break;
        }

        expect(committedPdf, isNotNull);
        expect(committedPdf!.toLowerCase().endsWith('.pdf'), isTrue);
        expect(committedPages, hasLength(3));
        for (final p in committedPages!) {
          expect(File(p).existsSync(), isTrue);
          expect(p.toLowerCase().endsWith('.jpg'), isTrue);
        }
        expect(fakeCamera.availableCamerasCalls, 0);
        expect(fakeCamera.initializeCameraCalls, 0);

        // Also verify onCaptured-only caller receives the assembled PDF path.
        String? capturedPath;
        await tester.pumpWidget(
          wrap(
            ScannerScreen(
              key: const ValueKey('captured-only'),
              onClose: () {},
              onCaptured: (path) => capturedPath = path,
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (capturedPath != null) break;
        }
        expect(capturedPath, isNotNull);
        expect(capturedPath!.toLowerCase().endsWith('.pdf'), isTrue);
      },
    );

    testWidgets(
      'User cancelling Android ML Kit closes scanner cleanly, never opens fallback camera, and never relaunches on resume',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        int mlKitCalls = 0;

        DocumentScannerService.instance.androidScanOverride = ({
          required int pageLimit,
          required bool allowGalleryImport,
          required ScannerMode mode,
        }) async {
          mlKitCalls++;
          throw PlatformException(
            code: 'DocumentScanner',
            message: 'Operation cancelled',
          );
        };

        var closeCount = 0;
        var completedCalled = false;

        await tester.pumpWidget(
          wrap(
            ScannerScreen(
              onClose: () => closeCount++,
              onCompleted: (_, _) => completedCalled = true,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(mlKitCalls, 1);
        expect(closeCount, 1);
        expect(completedCalled, isFalse);
        expect(
          fakeCamera.availableCamerasCalls,
          0,
          reason: 'User cancel must never start the fallback camera',
        );
        expect(fakeCamera.initializeCameraCalls, 0);

        // Simulate app lifecycle resume after Activity finishes: must NOT relaunch ML Kit or start camera.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(
          mlKitCalls,
          1,
          reason: 'ML Kit must launch strictly once per scan',
        );
        expect(fakeCamera.availableCamerasCalls, 0);
        expect(fakeCamera.initializeCameraCalls, 0);
      },
    );

    testWidgets(
      'Unsupported/offline/downloading Android ML Kit falls back to existing in-app camera and launches ML Kit strictly once',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        int mlKitCalls = 0;

        DocumentScannerService.instance.androidScanOverride = ({
          required int pageLimit,
          required bool allowGalleryImport,
          required ScannerMode mode,
        }) async {
          mlKitCalls++;
          throw PlatformException(
            code: 'DocumentScanner',
            message: 'Failed to start document scanner',
          );
        };

        await tester.pumpWidget(
          wrap(
            ScannerScreen(
              onClose: () {},
              onCompleted: (_, _) {},
            ),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }

        expect(mlKitCalls, 1);
        expect(
          fakeCamera.initializeCameraCalls,
          1,
          reason: 'Unsupported/unavailable ML Kit must fall back to existing camera',
        );
        expect(find.byKey(const Key('fallback-camera-preview')), findsOneWidget);

        // App lifecycle pause + resume must resume fallback camera, NEVER relaunch ML Kit.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(mlKitCalls, 1, reason: 'ML Kit must not relaunch on app resume');
      },
    );

    testWidgets(
      'iOS does NOT launch Android ML Kit Document Scanner and keeps existing iOS camera flow intact',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        int mlKitCalls = 0;

        DocumentScannerService.instance.androidScanOverride = ({
          required int pageLimit,
          required bool allowGalleryImport,
          required ScannerMode mode,
        }) async {
          mlKitCalls++;
          return null;
        };

        await tester.pumpWidget(
          wrap(
            ScannerScreen(
              onClose: () {},
              onCompleted: (_, _) {},
            ),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }

        expect(
          mlKitCalls,
          0,
          reason: 'iOS must never invoke Android ML Kit scanner',
        );
        expect(
          fakeCamera.initializeCameraCalls,
          1,
          reason: 'iOS must continue using its existing camera & Vision path',
        );
        expect(find.byKey(const Key('fallback-camera-preview')), findsOneWidget);
      },
    );

    testWidgets(
      'ScanFlowScreen onAddPage on Android keeps existing pages AND all newly scanned pages in order',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        final initialPage = _createTempJpeg(tempDir, 'existing_p1.jpg', r: 230, g: 10, b: 10);
        final addedPage1 = _createTempJpeg(tempDir, 'added_p2.jpg', r: 10, g: 230, b: 10);
        final addedPage2 = _createTempJpeg(tempDir, 'added_p3.jpg', r: 10, g: 10, b: 230);

        final p1Bytes = initialPage.readAsBytesSync();
        final p2Bytes = addedPage1.readAsBytesSync();
        final p3Bytes = addedPage2.readAsBytesSync();

        var scanAttempt = 0;
        DocumentScannerService.instance.androidScanOverride = ({
          required int pageLimit,
          required bool allowGalleryImport,
          required ScannerMode mode,
        }) async {
          scanAttempt++;
          if (scanAttempt == 1) {
            return [initialPage.path];
          }
          // Second scan ("Add Page") returns TWO new pages in one ML Kit session.
          return [addedPage1.path, addedPage2.path];
        };

        await tester.pumpWidget(wrap(const ScanFlowScreen()));

        // Wait for initial ML Kit scan -> PDF build -> OcrProcessingScreen.
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.byType(OcrProcessingScreen).evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byType(OcrProcessingScreen), findsOneWidget);

        // Advance past OCR into ScanWalletScreen, then back to ScanReviewScreen.
        tester
            .widget<OcrProcessingScreen>(find.byType(OcrProcessingScreen))
            .onFailed();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(ScanWalletScreen), findsOneWidget);

        tester
            .widget<ScanWalletScreen>(find.byType(ScanWalletScreen))
            .onBack();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(ScanReviewScreen), findsOneWidget);

        final reviewBefore =
            tester.widget<ScanReviewScreen>(find.byType(ScanReviewScreen));
        expect(reviewBefore.pages, hasLength(1));

        // Trigger onAddPage -> launches second Android ML Kit scan returning 2 pages.
        reviewBefore.onAddPage?.call();
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          final current =
              tester.widgetList<ScanReviewScreen>(find.byType(ScanReviewScreen));
          if (current.isNotEmpty && (current.first.pages?.length ?? 0) >= 3) {
            break;
          }
        }

        final reviewAfter =
            tester.widget<ScanReviewScreen>(find.byType(ScanReviewScreen));
        expect(
          reviewAfter.pages,
          hasLength(3),
          reason:
              'Android onAddPage must preserve existing page 1 AND append all newly scanned pages in order',
        );
        expect(File(reviewAfter.pages![0]).readAsBytesSync(), p1Bytes);
        expect(File(reviewAfter.pages![1]).readAsBytesSync(), p2Bytes);
        expect(File(reviewAfter.pages![2]).readAsBytesSync(), p3Bytes);
        expect(scanAttempt, 2);
      },
    );

    test(
      'DocumentScannerService classifies cancel vs downloading/offline/unsupported errors',
      () {
        expect(
          DocumentScannerService.isUserCancelled(
            PlatformException(
              code: 'DocumentScanner',
              message: 'Operation cancelled',
            ),
          ),
          isTrue,
        );
        expect(
          DocumentScannerService.isUserCancelled(
            PlatformException(
              code: 'DocumentScanner',
              message: 'Failed to start document scanner',
            ),
          ),
          isFalse,
        );
        expect(
          DocumentScannerService.fallbackMessageForError(
            'module downloading pending',
          ),
          contains('downloading'),
        );
        expect(
          DocumentScannerService.fallbackMessageForError(
            'no internet network offline',
          ),
          contains('internet'),
        );
        expect(
          DocumentScannerService.fallbackMessageForError(
            PlatformException(
              code: 'DocumentScanner',
              message: 'Failed to start document scanner',
            ),
          ),
          contains('built-in camera'),
        );
      },
    );
  });
}
