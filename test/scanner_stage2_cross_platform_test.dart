import 'dart:async';
import 'dart:io';
import 'dart:math' show Point;

import 'package:camera/camera.dart';
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:document_scan/document_scan.dart'
    show
        CornerStabilizer,
        DetectionEmpty,
        DetectionError,
        DetectionEvent,
        DetectionSensitivity,
        DetectionSkipped,
        DetectionSuccess,
        DocumentCorners,
        DocumentDetector,
        ScanInput;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/models/document_frame_reading.dart';
import 'package:inoapp/models/scan_models.dart';
import 'package:inoapp/screens/scan/scanner_screen.dart';
import 'package:inoapp/services/document_detection_tracker.dart';
import 'package:inoapp/services/ios_vision_scanner_service.dart';
import 'package:inoapp/services/native_document_edge_service.dart';
import 'package:inoapp/services/scan_capture_processor.dart';
import 'package:inoapp/widgets/scan/document_highlight.dart';
import 'package:inoapp/widgets/scan/scan_controls.dart';
import 'package:inoapp/widgets/scan/scanner_overlay.dart' show ScanOverlayState;

const _quadA = <Offset>[
  Offset(0.15, 0.14),
  Offset(0.85, 0.14),
  Offset(0.85, 0.86),
  Offset(0.15, 0.86),
];

const _quadB = <Offset>[
  Offset(0.38, 0.36),
  Offset(0.95, 0.36),
  Offset(0.95, 0.94),
  Offset(0.38, 0.94),
];

CameraImage _bgraImage({int width = 720, int height = 1280}) {
  final bytes = Uint8List(width * height * 4);
  return CameraImage.fromPlatformInterface(
    CameraImageData(
      format: const CameraImageFormat(ImageFormatGroup.bgra8888, raw: 1111970369),
      width: width,
      height: height,
      planes: <CameraImagePlane>[
        CameraImagePlane(bytes: bytes, bytesPerRow: width * 4),
      ],
    ),
  );
}

class _StubDocumentDetector extends DocumentDetector {
  final StreamController<DetectionEvent> controller =
      StreamController<DetectionEvent>.broadcast();

  @override
  Stream<DetectionEvent> detectStream(
    Stream<ScanInput> inputs, {
    Duration? minInterval = const Duration(milliseconds: 100),
    DetectionSensitivity sensitivity = DetectionSensitivity.balanced,
    double? minimumAspectRatio = 0.2,
    CornerStabilizer? stabilize,
  }) {
    return controller.stream;
  }
}

class _FakeCameraPlatform extends CameraPlatform {
  int availableCamerasCalls = 0;
  int createCameraCalls = 0;
  int initializeCameraCalls = 0;
  int startStreamCalls = 0;
  int stopStreamCalls = 0;
  int takePictureCalls = 0;
  int setFlashCalls = 0;
  bool failFirstCreate = false;
  Duration configDelay = Duration.zero;
  String? nextCapturedPath;

  final List<StreamController<CameraImageData>> _streamControllers = [];
  final StreamController<CameraInitializedEvent> _initController =
      StreamController<CameraInitializedEvent>.broadcast();
  final StreamController<DeviceOrientationChangedEvent> _orientController =
      StreamController<DeviceOrientationChangedEvent>.broadcast();
  final StreamController<CameraErrorEvent> _errorController =
      StreamController<CameraErrorEvent>.broadcast();
  final StreamController<CameraResolutionChangedEvent> _resController =
      StreamController<CameraResolutionChangedEvent>.broadcast();
  final StreamController<CameraClosingEvent> _closingController =
      StreamController<CameraClosingEvent>.broadcast();
  int _nextId = 1;

  static const CameraDescription _backCamera = CameraDescription(
    name: 'back-0',
    lensDirection: CameraLensDirection.back,
    sensorOrientation: 90,
  );

  @override
  Future<List<CameraDescription>> availableCameras() async {
    availableCamerasCalls++;
    return const <CameraDescription>[_backCamera];
  }

  @override
  Future<int> createCameraWithSettings(
    CameraDescription cameraDescription,
    MediaSettings? mediaSettings,
  ) async {
    createCameraCalls++;
    if (failFirstCreate) {
      failFirstCreate = false;
      throw CameraException('stale', 'Simulated stale cached camera descriptor');
    }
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
  Stream<CameraErrorEvent> onCameraError(int cameraId) => _errorController.stream;

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      _orientController.stream;

  @override
  Future<void> setFlashMode(int cameraId, FlashMode mode) async {
    setFlashCalls++;
    if (configDelay > Duration.zero) {
      await Future<void>.delayed(configDelay);
    }
  }

  @override
  Future<void> setFocusMode(int cameraId, FocusMode mode) async {
    if (configDelay > Duration.zero) {
      await Future<void>.delayed(configDelay);
    }
  }

  @override
  Future<void> setExposureMode(int cameraId, ExposureMode mode) async {
    if (configDelay > Duration.zero) {
      await Future<void>.delayed(configDelay);
    }
  }

  @override
  Future<void> setFocusPoint(int cameraId, Point<double>? point) async {}

  @override
  Future<void> setExposurePoint(int cameraId, Point<double>? point) async {}

  @override
  bool supportsImageStreaming() => true;

  @override
  Stream<CameraImageData> onStreamedFrameAvailable(
    int cameraId, {
    CameraImageStreamOptions? options,
  }) {
    startStreamCalls++;
    final ctrl = StreamController<CameraImageData>.broadcast(
      onCancel: () {
        stopStreamCalls++;
      },
    );
    _streamControllers.add(ctrl);
    return ctrl.stream;
  }

  @override
  Future<XFile> takePicture(int cameraId) async {
    takePictureCalls++;
    return XFile(nextCapturedPath!);
  }

  @override
  Widget buildPreview(int cameraId) => const SizedBox(
        key: Key('fake-camera-preview'),
        width: 720,
        height: 1280,
      );

  @override
  Future<void> dispose(int cameraId) async {
    for (final c in _streamControllers) {
      if (!c.isClosed) {
        unawaited(c.close());
      }
    }
    _streamControllers.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Stage 2A: Shared DocumentFrameReading contract', () {
    test('preserves detected/empty/skippedBusy/unavailable states and nullable confidence', () {
      final detectedNoConf = DocumentFrameReading.detected(
        corners: _quadA,
        source: DocumentDetectionSource.androidNativeOpenCv,
        frameSize: const Size(720, 1280),
        appliedRotationDegrees: -90,
      );
      expect(detectedNoConf.isDetected, isTrue);
      expect(detectedNoConf.hasValidCornerCount, isTrue);
      expect(detectedNoConf.confidence, isNull,
          reason: 'Android OpenCV must never carry an invented confidence score');
      expect(detectedNoConf.appliedRotationDegrees, 270);
      expect(() => detectedNoConf.corners!.add(Offset.zero), throwsUnsupportedError);

      const empty = DocumentFrameReading.empty(
        source: DocumentDetectionSource.iosVisionSegmentation,
        sharpness: 88.0,
        brightness: 135.0,
      );
      expect(empty.isEmpty, isTrue);
      expect(empty.hasValidCornerCount, isFalse);
      expect(empty.corners, isNull);
      expect(empty.confidence, isNull);

      const busy = DocumentFrameReading.skippedBusy(
        source: DocumentDetectionSource.iosVisionSegmentation,
      );
      expect(busy.isSkippedBusy, isTrue);
      expect(busy.isEmpty, isFalse);

      const unavailable = DocumentFrameReading.unavailable(
        source: DocumentDetectionSource.androidNativeOpenCv,
      );
      expect(unavailable.isUnavailable, isTrue);
      expect(unavailable.isEmpty, isFalse);
    });
  });

  group('Stage 2B: Unified cross-platform DocumentDetectionTracker', () {
    test('rejects 1-frame spike, confirms 2 consistent frames, and ignores skippedBusy & unavailable', () {
      var now = DateTime(2026, 11, 28, 11, 0, 0);
      final tracker = DocumentDetectionTracker(
        steadyHoldDuration: const Duration(milliseconds: 300),
        clock: () => now,
      );

      // Single spike -> detecting, NO corners emitted.
      final spike = tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.iosVisionSegmentation,
          confidence: 0.88,
          sharpness: 120.0,
          brightness: 140.0,
        ),
      );
      expect(spike.state, ScannerState.detecting);
      expect(spike.corners, isNull);

      // Interleaved skippedBusy frames MUST NOT wipe pending confirmation.
      for (var i = 0; i < 6; i++) {
        now = now.add(const Duration(milliseconds: 30));
        final skipped = tracker.addReading(
          const DocumentFrameReading.skippedBusy(
            source: DocumentDetectionSource.iosVisionSegmentation,
          ),
        );
        expect(skipped.isSkippedBusy, isTrue);
        expect(skipped.state, ScannerState.detecting);
        expect(skipped.corners, isNull);
      }

      // Second consistent frame confirms lock.
      now = now.add(const Duration(milliseconds: 60));
      final locked = tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.iosVisionSegmentation,
          confidence: 0.90,
          sharpness: 120.0,
          brightness: 140.0,
        ),
      );
      expect(locked.state, ScannerState.documentDetected);
      expect(locked.isNewDetection, isTrue);
      expect(locked.corners, hasLength(4));

      // Reach readyToScan after steady hold.
      now = now.add(const Duration(milliseconds: 350));
      final ready = tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.iosVisionSegmentation,
          confidence: 0.92,
          sharpness: 125.0,
          brightness: 142.0,
        ),
      );
      expect(ready.state, ScannerState.readyToScan);

      // 10 skippedBusy frames while locked MUST NOT drop readyToScan or count as misses!
      for (var i = 0; i < 10; i++) {
        now = now.add(const Duration(milliseconds: 40));
        final skipped = tracker.addReading(
          const DocumentFrameReading.skippedBusy(
            source: DocumentDetectionSource.iosVisionSegmentation,
          ),
        );
        expect(skipped.isSkippedBusy, isTrue);
        expect(skipped.state, ScannerState.readyToScan);
        expect(skipped.corners, hasLength(4));
      }

      // Unavailable must NOT be treated as an empty frame miss either.
      final unavail = tracker.addReading(
        const DocumentFrameReading.unavailable(
          source: DocumentDetectionSource.iosVisionSegmentation,
        ),
      );
      expect(unavail.isUnavailable, isTrue);
      expect(unavail.state, ScannerState.readyToScan);
    });

    test('revalidates on sudden corner jump and on detection-source switch (no lock inheritance)', () {
      var now = DateTime(2026, 11, 28, 11, 0, 0);
      final tracker = DocumentDetectionTracker(clock: () => now);

      // Lock on _quadA via Android OpenCV (confidence intentionally null).
      tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.androidNativeOpenCv,
          confidence: null,
        ),
      );
      now = now.add(const Duration(milliseconds: 80));
      final locked = tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.androidNativeOpenCv,
          confidence: null,
        ),
      );
      expect(locked.state, ScannerState.documentDetected);
      expect(locked.hasActiveDocument, isTrue);

      // Sudden jump to unrelated object _quadB -> clears lock & revalidates!
      now = now.add(const Duration(milliseconds: 80));
      final jumped = tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadB,
          source: DocumentDetectionSource.androidNativeOpenCv,
          confidence: null,
        ),
      );
      expect(jumped.state, ScannerState.detecting);
      expect(jumped.corners, isNull);
      expect(jumped.revalidated, isTrue);

      // If _quadB was a 1-frame false jump and next frame is empty, it never locks!
      now = now.add(const Duration(milliseconds: 80));
      tracker.addReading(
        const DocumentFrameReading.empty(
          source: DocumentDetectionSource.androidNativeOpenCv,
        ),
      );
      now = now.add(const Duration(milliseconds: 80));
      final resetToIdle = tracker.addReading(
        const DocumentFrameReading.empty(
          source: DocumentDetectionSource.androidNativeOpenCv,
        ),
      );
      expect(resetToIdle.state, ScannerState.idle);
      expect(resetToIdle.corners, isNull);

      // Confirm _quadB legitimately (2 frames), then switch source to localFallback.
      now = now.add(const Duration(milliseconds: 80));
      tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadB,
          source: DocumentDetectionSource.androidNativeOpenCv,
        ),
      );
      now = now.add(const Duration(milliseconds: 80));
      final lockedB = tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadB,
          source: DocumentDetectionSource.androidNativeOpenCv,
        ),
      );
      expect(lockedB.state, ScannerState.documentDetected);

      // Android source switch onto the SAME page is an engine handover: the lock
      // is kept (no revalidation), only the active source changes.
      now = now.add(const Duration(milliseconds: 80));
      final switched = tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadB,
          source: DocumentDetectionSource.localFallback,
          confidence: 0.72,
        ),
      );
      expect(switched.state, ScannerState.documentDetected);
      expect(switched.corners, isNotNull);
      expect(switched.revalidated, isFalse);
      expect(switched.detectionSource, DocumentDetectionSource.localFallback);

      // Android source switch onto a DIFFERENT region (beyond engine agreement
      // but below sudden-jump threshold) still revalidates: no lock inheritance.
      now = now.add(const Duration(milliseconds: 80));
      final shifted = [for (final p in _quadB) p.translate(-0.08, -0.08)];
      final otherObject = tracker.addReading(
        DocumentFrameReading.detected(
          corners: shifted,
          source: DocumentDetectionSource.androidNativeOpenCv,
        ),
      );
      expect(otherObject.state, ScannerState.detecting);
      expect(otherObject.corners, isNull);
      expect(otherObject.revalidated, isTrue);

      now = now.add(const Duration(milliseconds: 80));
      final confirmedSwitch = tracker.addReading(
        DocumentFrameReading.detected(
          corners: shifted,
          source: DocumentDetectionSource.androidNativeOpenCv,
        ),
      );
      expect(confirmedSwitch.state, ScannerState.documentDetected);
      expect(
        confirmedSwitch.detectionSource,
        DocumentDetectionSource.androidNativeOpenCv,
      );

      // iOS source transition remains strictly unchanged (always revalidates).
      final iosTracker = DocumentDetectionTracker(clock: () => now);
      iosTracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.iosVisionSegmentation,
          confidence: 0.92,
        ),
      );
      now = now.add(const Duration(milliseconds: 80));
      expect(
        iosTracker
            .addReading(
              DocumentFrameReading.detected(
                corners: _quadA,
                source: DocumentDetectionSource.iosVisionSegmentation,
                confidence: 0.93,
              ),
            )
            .state,
        ScannerState.documentDetected,
      );
      now = now.add(const Duration(milliseconds: 80));
      final iosSwitch = iosTracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.localFallback,
          confidence: 0.85,
        ),
      );
      expect(iosSwitch.state, ScannerState.detecting);
      expect(iosSwitch.corners, isNull);
      expect(iosSwitch.revalidated, isTrue);
    });

    test('blur and poor exposure block new lock but recover immediately once sharp & well-lit', () {
      var now = DateTime(2026, 11, 28, 11, 0, 0);
      final tracker = DocumentDetectionTracker(clock: () => now);

      // 4 blurry frames -> never locks.
      for (var i = 0; i < 4; i++) {
        now = now.add(const Duration(milliseconds: 80));
        final d = tracker.addReading(
          DocumentFrameReading.detected(
            corners: _quadA,
            source: DocumentDetectionSource.iosVisionSegmentation,
            confidence: 0.90,
            sharpness: 12.0,
            brightness: 140.0,
          ),
        );
        expect(d.isBlurry, isTrue);
        expect(d.corners, isNull);
        expect(d.hasActiveDocument, isFalse);
      }

      // 3 too-dark / too-bright frames -> never locks.
      for (final b in [8.0, 252.0, 10.0]) {
        now = now.add(const Duration(milliseconds: 80));
        final d = tracker.addReading(
          DocumentFrameReading.detected(
            corners: _quadA,
            source: DocumentDetectionSource.iosVisionSegmentation,
            confidence: 0.90,
            sharpness: 120.0,
            brightness: b,
          ),
        );
        expect(d.isPoorLighting, isTrue);
        expect(d.corners, isNull);
      }

      // Frames clear up -> locks cleanly in 2 frames (never permanently hidden).
      now = now.add(const Duration(milliseconds: 80));
      tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.iosVisionSegmentation,
          confidence: 0.90,
          sharpness: 110.0,
          brightness: 138.0,
        ),
      );
      now = now.add(const Duration(milliseconds: 80));
      final recovered = tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.iosVisionSegmentation,
          confidence: 0.91,
          sharpness: 115.0,
          brightness: 140.0,
        ),
      );
      expect(recovered.state, ScannerState.documentDetected);
      expect(recovered.isBlurry, isFalse);
      expect(recovered.isPoorLighting, isFalse);
      expect(recovered.corners, hasLength(4));
    });

    test('promptly clears stale boundary on genuine loss and on orientation reset', () {
      var now = DateTime(2026, 11, 28, 11, 0, 0);
      final tracker = DocumentDetectionTracker(clock: () => now); // default maxMissedFrames = 4

      tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadA,
          source: DocumentDetectionSource.androidNativeOpenCv,
        ),
      );
      now = now.add(const Duration(milliseconds: 80));
      expect(
        tracker
            .addReading(
              DocumentFrameReading.detected(
                corners: _quadA,
                source: DocumentDetectionSource.androidNativeOpenCv,
              ),
            )
            .hasActiveDocument,
        isTrue,
      );

      // 3 misses hold steady; 4th miss clears completely.
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(milliseconds: 80));
        final hold = tracker.addReading(
          const DocumentFrameReading.empty(
            source: DocumentDetectionSource.androidNativeOpenCv,
          ),
        );
        expect(hold.hasActiveDocument, isTrue);
      }
      now = now.add(const Duration(milliseconds: 80));
      final lost = tracker.addReading(
        const DocumentFrameReading.empty(
          source: DocumentDetectionSource.androidNativeOpenCv,
        ),
      );
      expect(lost.state, ScannerState.idle);
      expect(lost.corners, isNull);
      expect(tracker.activeCorners, isNull);

      // Re-lock and simulate orientation reset -> immediate wipe.
      now = now.add(const Duration(milliseconds: 80));
      tracker.addReading(
        DocumentFrameReading.detected(
          corners: _quadB,
          source: DocumentDetectionSource.iosVisionSegmentation,
          confidence: 0.9,
        ),
      );
      now = now.add(const Duration(milliseconds: 80));
      expect(
        tracker
            .addReading(
              DocumentFrameReading.detected(
                corners: _quadB,
                source: DocumentDetectionSource.iosVisionSegmentation,
                confidence: 0.9,
              ),
            )
            .hasActiveDocument,
        isTrue,
      );
      tracker.reset();
      expect(tracker.state, ScannerState.idle);
      expect(tracker.activeCorners, isNull);
      expect(tracker.activeSource, DocumentDetectionSource.none);
    });
  });

  group('Stage 2C: iOS Vision service & Swift AppDelegate contract', () {
    test('parseFrameReading preserves skippedBusy, empty with metrics, and detected payload', () {
      final skipped = IosVisionScannerService.parseFrameReading(
        const {'status': 'skipped'},
      );
      expect(skipped.isSkippedBusy, isTrue);
      expect(skipped.corners, isNull);

      final empty = IosVisionScannerService.parseFrameReading(
        const {
          'status': 'empty',
          'sharpness': 44.5,
          'brightness': 118.0,
          'frameWidth': 360,
          'frameHeight': 640,
          'rotation': 0,
          'source': 'segmentation',
        },
      );
      expect(empty.isEmpty, isTrue);
      expect(empty.sharpness, closeTo(44.5, 1e-6));
      expect(empty.brightness, closeTo(118.0, 1e-6));
      expect(empty.frameSize, const Size(360, 640));

      final detected = IosVisionScannerService.parseFrameReading(
        const {
          'status': 'detected',
          'topLeftX': 0.12,
          'topLeftY': 0.16,
          'topRightX': 0.88,
          'topRightY': 0.16,
          'bottomRightX': 0.88,
          'bottomRightY': 0.84,
          'bottomLeftX': 0.12,
          'bottomLeftY': 0.84,
          'confidence': 0.93,
          'sharpness': 132.0,
          'brightness': 151.0,
          'frameWidth': 360,
          'frameHeight': 640,
          'rotation': 90,
          'source': 'segmentation',
        },
      );
      expect(detected.isDetected, isTrue);
      expect(detected.source, DocumentDetectionSource.iosVisionSegmentation);
      expect(detected.confidence, closeTo(0.93, 1e-6));
      expect(detected.frameSize, const Size(360, 640));
      expect(detected.appliedRotationDegrees, 90);
    });

    test('computeFrameRotation avoids double-rotation in both portrait and landscape', () {
      // Portrait UI + already-portrait iOS BGRA buffer -> 0
      expect(
        IosVisionScannerService.computeFrameRotation(
          width: 720,
          height: 1280,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.portraitUp,
        ),
        0,
      );
      // Landscape UI + already-landscape iOS BGRA buffer -> 0 (no double-rotate!)
      expect(
        IosVisionScannerService.computeFrameRotation(
          width: 1280,
          height: 720,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.landscapeLeft,
        ),
        0,
      );
      expect(
        IosVisionScannerService.computeFrameRotation(
          width: 1280,
          height: 720,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.landscapeRight,
        ),
        0,
      );
      // Portrait UI + raw landscape buffer -> rotate 90
      expect(
        IosVisionScannerService.computeFrameRotation(
          width: 1280,
          height: 720,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.portraitUp,
        ),
        90,
      );
    });

    test('detectFrameReading distinguishes skippedBusy (native & in-flight), empty, detected, unavailable', () async {
      const channel = MethodChannel('ino/vision_stage2_test');
      final service = IosVisionScannerService.forTesting(channel);
      final gate = Completer<Map<String, dynamic>>();
      var mode = 'pending';

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'detectFrame');
        switch (mode) {
          case 'pending':
            return gate.future;
          case 'skipped':
            return {'status': 'skipped'};
          case 'empty':
            return {'status': 'empty', 'sharpness': 75.0, 'brightness': 120.0};
          case 'missing':
            throw MissingPluginException();
          default:
            return {
              'status': 'detected',
              'topLeftX': 0.1,
              'topLeftY': 0.1,
              'topRightX': 0.9,
              'topRightY': 0.1,
              'bottomRightX': 0.9,
              'bottomRightY': 0.9,
              'bottomLeftX': 0.1,
              'bottomLeftY': 0.9,
              'confidence': 0.91,
              'sharpness': 110.0,
              'brightness': 140.0,
              'source': 'segmentation',
            };
        }
      });

      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final imgFrame = _bgraImage(width: 120, height: 160);

      // In-flight guard returns skippedBusy without dropping lock.
      final firstFuture = service.detectFrameReading(
        imgFrame,
        sensorOrientation: 90,
      );
      final concurrent = await service.detectFrameReading(
        imgFrame,
        sensorOrientation: 90,
      );
      expect(concurrent.isSkippedBusy, isTrue);

      gate.complete({
        'status': 'detected',
        'topLeftX': 0.15,
        'topLeftY': 0.15,
        'topRightX': 0.85,
        'topRightY': 0.15,
        'bottomRightX': 0.85,
        'bottomRightY': 0.85,
        'bottomLeftX': 0.15,
        'bottomLeftY': 0.85,
        'confidence': 0.94,
        'sharpness': 120.0,
        'brightness': 135.0,
        'source': 'segmentation',
      });
      final first = await firstFuture;
      expect(first.isDetected, isTrue);

      mode = 'skipped';
      final nativeSkipped = await service.detectFrameReading(
        imgFrame,
        sensorOrientation: 90,
      );
      expect(nativeSkipped.isSkippedBusy, isTrue);

      mode = 'empty';
      final nativeEmpty = await service.detectFrameReading(
        imgFrame,
        sensorOrientation: 90,
      );
      expect(nativeEmpty.isEmpty, isTrue);

      mode = 'missing';
      final unavail = await service.detectFrameReading(
        imgFrame,
        sensorOrientation: 90,
      );
      expect(unavail.isUnavailable, isTrue);
    });

    test('iOS AppDelegate.swift enforces strict live segmentation on iOS 15+ and explicit skipped status', () {
      final swift = File('ios/Runner/AppDelegate.swift').readAsStringSync();
      expect(swift.contains('VNDetectDocumentSegmentationRequest'), isTrue);
      expect(swift.contains('CIPerspectiveCorrection'), isTrue);
      expect(swift.contains('result(["status": "skipped"])'), isTrue);
      expect(swift.contains('"status": "empty"'), isTrue);
      expect(swift.contains('"status": "detected"'), isTrue);
      // Confirm iOS 15+ live path returns nil rather than falling through to VNDetectRectanglesRequest.
      final liveGuardIndex = swift.indexOf('if strictForLive {\n        return nil\n      }');
      final liveGuardCrLf = swift.indexOf('if strictForLive {\r\n        return nil\r\n      }');
      expect(liveGuardIndex >= 0 || liveGuardCrLf >= 0, isTrue,
          reason: 'iOS 15+ live detection must not fall back to generic VNDetectRectanglesRequest');
    });
  });

  group('Stage 2D: NativeDocumentEdgeService Android reading semantics', () {
    test('emits skippedBusy, null-confidence Android detected, empty, and unavailable without inventing confidence', () async {
      final stub = _StubDocumentDetector();
      final service = NativeDocumentEdgeService(detector: stub);
      final readings = <DocumentFrameReading>[];
      final sub = service.readings.listen(readings.add);
      addTearDown(() async {
        await sub.cancel();
        await service.dispose();
        await stub.controller.close();
      });

      await service.start();

      // 1) Busy skip -> skippedBusy
      stub.controller.add(const DetectionSkipped());
      // 2) Valid OpenCV quad -> detected with confidence == null
      stub.controller.add(
        const DetectionSuccess(
          DocumentCorners(
            topLeft: (x: 0.15, y: 0.14),
            topRight: (x: 0.85, y: 0.14),
            bottomRight: (x: 0.85, y: 0.86),
            bottomLeft: (x: 0.15, y: 0.86),
            confidence: 0.99,
          ),
        ),
      );
      // 3) Empty -> empty
      stub.controller.add(const DetectionEmpty());
      // 4) 5 consecutive errors -> unavailable & shouldFallback
      for (var i = 0; i < 5; i++) {
        stub.controller.add(const DetectionError('native error'));
      }

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(readings, hasLength(4));
      expect(readings[0].isSkippedBusy, isTrue);
      expect(readings[1].isDetected, isTrue);
      expect(readings[1].source, DocumentDetectionSource.androidNativeOpenCv);
      expect(readings[1].confidence, isNull,
          reason: 'Android OpenCV must never propagate synthetic confidence');
      expect(readings[2].isEmpty, isTrue);
      expect(readings[3].isUnavailable, isTrue);
      expect(service.shouldFallback, isTrue);
    });
  });

  group('Stage 2E: DocumentHighlight aspect alignment, portrait/landscape, & snap-no-glide', () {
    test('mapAnalysisToPreviewPoint aligns 4:3 analysis onto 16:9 preview in portrait and landscape', () {
      // Portrait: 3:4 analysis (960x1280) vs 9:16 preview (720x1280)
      final pCenter = mapAnalysisToPreviewPoint(
        point: const Offset(0.5, 0.5),
        previewSize: const Size(720, 1280),
        analysisSize: const Size(960, 1280),
      );
      expect(pCenter.dx, closeTo(0.5, 1e-9));
      expect(pCenter.dy, closeTo(0.5, 1e-9));

      // Portrait x scales outward by (0.75 / 0.5625) = 4/3 around 0.5
      final pRight = mapAnalysisToPreviewPoint(
        point: const Offset(0.8, 0.25),
        previewSize: const Size(720, 1280),
        analysisSize: const Size(960, 1280),
      );
      expect(pRight.dx, closeTo(0.5 + 0.3 * (4.0 / 3.0), 1e-6));
      expect(pRight.dy, closeTo(0.25, 1e-9));

      // Landscape: 4:3 analysis (1280x960) vs 16:9 preview (1280x720)
      // Landscape y scales outward by (16/9) / (4/3) = 4/3 around 0.5
      final lBottom = mapAnalysisToPreviewPoint(
        point: const Offset(0.25, 0.8),
        previewSize: const Size(1280, 720),
        analysisSize: const Size(1280, 960),
      );
      expect(lBottom.dx, closeTo(0.25, 1e-9));
      expect(lBottom.dy, closeTo(0.5 + 0.3 * (4.0 / 3.0), 1e-6));

      // Matching aspect ratios -> identity
      final same = mapAnalysisToPreviewPoint(
        point: const Offset(0.2, 0.7),
        previewSize: const Size(720, 1280),
        analysisSize: const Size(360, 640),
      );
      expect(same, const Offset(0.2, 0.7));
    });

    test('projectDocumentPoint handles BoxFit.cover in both portrait and landscape viewports', () {
      // Portrait 400x800 viewport covering 720x1280 preview with 960x1280 analysis
      final p = projectDocumentPoint(
        point: const Offset(0.5, 0.5),
        sourceSize: const Size(720, 1280),
        analysisSize: const Size(960, 1280),
        canvasSize: const Size(400, 800),
        quarterTurns: 0,
        mirror: false,
      );
      expect(p, isNotNull);
      expect(p!.dx, closeTo(200.0, 1e-6));
      expect(p.dy, closeTo(400.0, 1e-6));

      // Landscape 800x400 viewport covering 1280x720 preview with 1280x960 analysis
      final l = projectDocumentPoint(
        point: const Offset(0.5, 0.5),
        sourceSize: const Size(1280, 720),
        analysisSize: const Size(1280, 960),
        canvasSize: const Size(800, 400),
        quarterTurns: 0,
        mirror: false,
      );
      expect(l, isNotNull);
      expect(l!.dx, closeTo(400.0, 1e-6));
      expect(l.dy, closeTo(200.0, 1e-6));
    });

    testWidgets('large corner jump snaps cleanly without mid-frame diagonal gliding, and loss/reacquisition works cleanly', (tester) async {
      final corners = ValueNotifier<List<Offset>?>(_quadA);
      addTearDown(corners.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 800,
              child: DocumentHighlight(
                corners: corners,
                state: ScanOverlayState.detected,
                sourceSize: const Size(720, 1280),
                analysisSize: const Size(720, 1280),
                quarterTurns: 0,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Jump > 0.16 to _quadB: MUST snap immediately (no diagonal interpolation at +40ms).
      corners.value = _quadB;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      final paintWidget = tester.widget<CustomPaint>(
        find.descendant(
          of: find.byType(DocumentHighlight),
          matching: find.byType(CustomPaint),
        ),
      );
      // Verify the painter is already at _quadB on frame 1 (snapped, not mid-glide).
      final painter = paintWidget.painter as dynamic;
      expect((painter.corners[0] - _quadB[0]).distance, lessThan(1e-6),
          reason: 'Large jump must snap immediately instead of gliding diagonally');

      // Disappearance removes CustomPaint completely.
      corners.value = null;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 420));
      expect(
        find.descendant(
          of: find.byType(DocumentHighlight),
          matching: find.byType(CustomPaint),
        ),
        findsNothing,
      );

      // Reacquisition at _quadA renders cleanly with no stale jump from _quadB.
      corners.value = _quadA;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final reacquiredPaint = tester.widget<CustomPaint>(
        find.descendant(
          of: find.byType(DocumentHighlight),
          matching: find.byType(CustomPaint),
        ),
      );
      final reacquiredPainter = reacquiredPaint.painter as dynamic;
      expect((reacquiredPainter.corners[0] - _quadA[0]).distance, lessThan(1e-6));
    });
  });

  group('Stage 2F & 2G: ScannerScreen fast startup caching & PDF preview return recovery', () {
    late CameraPlatform originalCameraPlatform;
    late _FakeCameraPlatform fakeCamera;
    const permChannel = MethodChannel('flutter.baseflow.com/permissions/methods');
    const mlKitDocScannerChannel =
        MethodChannel('google_mlkit_document_scanner');

    setUp(() {
      originalCameraPlatform = CameraPlatform.instance;
      fakeCamera = _FakeCameraPlatform();
      CameraPlatform.instance = fakeCamera;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(permChannel, (call) async {
        if (call.method == 'checkPermissionStatus') {
          return 1; // PermissionStatus.granted
        }
        if (call.method == 'requestPermissions') {
          return <int, int>{1: 1}; // Permission.camera -> granted
        }
        return null;
      });
      // Exercise the in-app camera path deterministically inside FakeAsync
      // without waiting on an unmocked ML Kit platform channel.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mlKitDocScannerChannel, (call) async {
        throw MissingPluginException('No ML Kit plugin in widget test');
      });
      ScannerScreen.clearCameraCache();
    });

    tearDown(() {
      CameraPlatform.instance = originalCameraPlatform;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(permChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mlKitDocScannerChannel, null);
      ScanCaptureProcessor.nativeStillDetectorOverride = null;
      ScannerScreen.clearCameraCache();
    });

    testWidgets('reuses cached cameras across opens, recovers stale cache, and becomes ready before slow AF/AE config finishes', (tester) async {
      // Simulate slow hardware flash/AF configuration (400ms).
      fakeCamera.configDelay = const Duration(milliseconds: 400);

      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [AppLocalizations.delegate],
          home: ScannerScreen(onClose: () {}),
        ),
      );
      // Only advance 50ms (< 400ms configDelay): camera preview MUST already be visible!
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget,
          reason: 'Preview must become ready immediately after initialize() without waiting on slow AF/AE config');
      expect(fakeCamera.availableCamerasCalls, 1);

      // Finish pending config timers cleanly before unmounting.
      await tester.pump(const Duration(milliseconds: 1000));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      // Reopen scanner -> MUST reuse cached cameras (still 1 availableCameras call).
      fakeCamera.configDelay = Duration.zero;
      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [AppLocalizations.delegate],
          home: ScannerScreen(onClose: () {}),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
      expect(fakeCamera.availableCamerasCalls, 1,
          reason: 'Session camera cache must avoid re-enumerating cameras on reopen');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      // Stale cached descriptor fails first create -> automatically clears cache & re-enumerates once.
      fakeCamera.failFirstCreate = true;
      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [AppLocalizations.delegate],
          home: ScannerScreen(onClose: () {}),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      final visibleTexts = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data)
          .toList();
      expect(
        find.byKey(const Key('fake-camera-preview')),
        findsOneWidget,
        reason:
            'Expected preview after stale-cache recovery (avail=${fakeCamera.availableCamerasCalls}, create=${fakeCamera.createCameraCalls}, init=${fakeCamera.initializeCameraCalls}, texts=$visibleTexts)',
      );
      expect(fakeCamera.availableCamerasCalls, 2,
          reason: 'Stale cached camera failure must re-enumerate availableCameras() once and recover');
    });

    testWidgets('returning from ScanPdfPreviewScreen via AppBar Back and system Back restarts live detection cleanly without double camera init', (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('ino_stage2_preview_back_');
      addTearDown(() {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      });

      final sampleFile = File('${tempDir.path}/captured.jpg');
      final sampleImg = img.Image(width: 400, height: 600);
      img.fill(sampleImg, color: img.ColorRgb8(235, 235, 235));
      sampleFile.writeAsBytesSync(img.encodeJpg(sampleImg, quality: 90));
      fakeCamera.nextCapturedPath = sampleFile.path;
      ScanCaptureProcessor.nativeStillDetectorOverride = (_, _) async => null;

      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [AppLocalizations.delegate],
          home: ScannerScreen(onClose: () {}),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(fakeCamera.initializeCameraCalls, 1);
      expect(fakeCamera.startStreamCalls, 1);

      // 1) Capture 1 page manually via shutter button inside ScanControls.
      await tester.tap(
        find
            .descendant(
              of: find.byType(ScanControls),
              matching: find.byType(GestureDetector),
            )
            .at(1),
      );
      // Advance fake clock past the 120ms post-stream settle delay AND allow real
      // file I/O (_persistCapture + ScanCaptureProcessor.process) to finish until
      // `_scannedPages.add(processed)` renders page badge '1' in the page strip.
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pump();
        if (find.text('1').evaluate().isNotEmpty) break;
      }
      final captureTexts = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data)
          .toList();
      expect(
        find.text('1'),
        findsWidgets,
        reason:
            'Captured page must appear in the multi-page strip (takePic=${fakeCamera.takePictureCalls}, starts=${fakeCamera.startStreamCalls}, stops=${fakeCamera.stopStreamCalls}, texts=$captureTexts)',
      );
      // Advance fake clock past the 650ms "Page captured" toast so detection resumes.
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();

      expect(fakeCamera.takePictureCalls, 1);
      final streamsBeforePreview = fakeCamera.startStreamCalls;
      expect(streamsBeforePreview, greaterThanOrEqualTo(2));

      Future<void> openPreview() async {
        await tester.tap(find.byIcon(Icons.check_rounded));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          });
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('Add Page').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
      }

      // 2) Open ScanPdfPreviewScreen via the blue checkmark button.
      await openPreview();

      // Verify we are on ScanPdfPreviewScreen and stream was stopped once.
      expect(find.text('Add Page'), findsOneWidget);
      final stopsWhenEnteringPreview = fakeCamera.stopStreamCalls;
      expect(stopsWhenEnteringPreview, greaterThanOrEqualTo(streamsBeforePreview));

      // 3) Press AppBar Back button -> MUST pop preview and restart live detection once
      //    WITHOUT re-initializing the camera!
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
      expect(fakeCamera.initializeCameraCalls, 1,
          reason: 'Returning from PDF preview must reuse the active camera without double-init');
      expect(fakeCamera.startStreamCalls, streamsBeforePreview + 1,
          reason: 'Returning via AppBar Back must restart live detection cleanly once');

      // 4) Re-open PDF preview and return via system Back (Navigator.maybePop) ->
      //    live detection must restart cleanly once again, preserving the scanned page!
      await openPreview();
      expect(find.text('Add Page'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
      expect(fakeCamera.initializeCameraCalls, 1);
      expect(fakeCamera.startStreamCalls, streamsBeforePreview + 2,
          reason: 'Returning via Android/iOS system back must also restart live detection once');

      // 5) Re-open PDF preview and tap Add Page -> restarts live detection once (no duplicate start).
      await openPreview();
      await tester.tap(find.text('Add Page'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
      expect(fakeCamera.initializeCameraCalls, 1);
      expect(fakeCamera.startStreamCalls, streamsBeforePreview + 3,
          reason: 'Returning via Add Page must restart live detection cleanly once');
    });
  });
}
