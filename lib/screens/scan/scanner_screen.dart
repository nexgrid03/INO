import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:document_scan/document_scan.dart' show DetectionSensitivity;
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart'
    show ScannerMode;

import '../../l10n/app_localizations.dart';
import '../../models/document_frame_reading.dart';
import '../../models/scan_models.dart';
import '../../services/camera_permission_service.dart';
import '../../services/document_detection_tracker.dart';
import '../../services/document_scanner_service.dart';
import '../../services/gallery_import_service.dart';
import '../../services/image_enhancer.dart';
import '../../services/ios_vision_scanner_service.dart';
import '../../services/live_document_detector.dart';
import '../../services/native_document_edge_service.dart';
import '../../services/scan_capture_processor.dart';
import '../../services/scan_pdf_service.dart';
import '../../widgets/common/ino_loader.dart';
import '../../widgets/scan/document_highlight.dart';
import '../../widgets/scan/scan_controls.dart';
import '../../widgets/scan/scanner_overlay.dart' show ScanOverlayState;
import 'document_crop_editor.dart';
import 'scan_pdf_preview_screen.dart';
import 'scan_theme.dart';

/// The production in-app document scanner matching the high-end reference experience.
///
/// Features:
/// - Real-time camera preview with automatic document edge & four-corner detection
/// - Animated blue boundary overlay with glowing edges and corner ticks (DocumentHighlight)
/// - Manual-only shutter capture (user always controls when the photo is taken)
/// - Automatic perspective-correct crop & alignment applied after manual capture
/// - Support for both portrait and landscape documents
/// - Flash and Filters (Original, Enhanced, B&W, Grayscale) controls
/// - Large circular capture button with state animation
/// - Seamless multi-page scanning session
/// - Captured page thumbnail with real-time page count badge
/// - Retake option and vibrant blue checkmark button to finish scanning
/// - Automatic assembly into a single high-quality PDF with integrated PDF preview
class ScannerScreen extends StatefulWidget {
  const ScannerScreen({
    super.key,
    required this.onClose,
    this.onCaptured,
    this.onCompleted,
  });

  final VoidCallback onClose;

  /// Emits the resulting file path (single image or assembled PDF).
  final ValueChanged<String>? onCaptured;

  /// Emits the assembled PDF file path and list of individual page paths.
  final void Function(String pdfPath, List<String> pages)? onCompleted;

  /// Clears the cached camera list (for tests or hardware recovery).
  @visibleForTesting
  static void clearCameraCache() {
    _ScannerScreenState._cachedCameras = null;
  }

  /// Pure metering eligibility gate used by [_ScannerScreenState] to prevent
  /// repeated CameraX AF/AE `lock3A` storms on Android while preserving the
  /// existing iOS metering cadence.
  @visibleForTesting
  static bool shouldTriggerDocumentMetering({
    required bool isIOS,
    required bool isStreaming,
    required bool isCaptureInFlight,
    required bool isTeardownStarted,
    required bool isMeteringInFlight,
    required Offset targetPoint,
    required DateTime now,
    DateTime? lastMeterAt,
    Offset? lastFocusPoint,
  }) {
    if (!isStreaming ||
        isCaptureInFlight ||
        isTeardownStarted ||
        isMeteringInFlight) {
      return false;
    }
    final Duration moveCooldown = isIOS
        ? const Duration(milliseconds: 650)
        : const Duration(milliseconds: 2500);
    final Duration steadyCooldown = isIOS
        ? const Duration(seconds: 3)
        : const Duration(milliseconds: 6000);
    final double minMoveDistance = isIOS ? 0.08 : 0.15;

    if (lastMeterAt != null && now.difference(lastMeterAt) < moveCooldown) {
      return false;
    }
    if (lastFocusPoint != null &&
        lastMeterAt != null &&
        (targetPoint - lastFocusPoint).distance < minMoveDistance &&
        now.difference(lastMeterAt) < steadyCooldown) {
      return false;
    }
    return true;
  }

  /// Decides whether Android CameraX needs an explicit `setExposurePoint`
  /// before `setFocusPoint`. In `camera_android_camerax`, `setFocusPoint`
  /// preserves any previously set `MeteringMode.ae` point in the combined
  /// `FocusMeteringAction`, whereas calling both back-to-back submits two
  /// sequential `startFocusAndMetering` requests (cancelling the first AF lock).
  @visibleForTesting
  static bool shouldUpdateAndroidExposurePoint({
    required Offset targetPoint,
    Offset? lastExposurePoint,
    double minExposureShift = 0.20,
  }) {
    if (lastExposurePoint == null) return true;
    return (targetPoint - lastExposurePoint).distance >= minExposureShift;
  }

  @override
  State<ScannerScreen> createState() => _ScannerScreenState();
}

enum _Phase { initializing, ready, denied, permanentlyDenied, error }

class _ScannerScreenState extends State<ScannerScreen>
    with WidgetsBindingObserver {
  /// Session-scoped camera cache so reopening the scanner does not re-enumerate
  /// every lens via Pigeon/CameraX on every open. Cleared automatically on init
  /// failure so hardware changes still recover safely.
  static List<CameraDescription>? _cachedCameras;

  CameraController? _controller;
  _Phase _phase = _Phase.initializing;

  ScannerState _state = ScannerState.idle;
  bool _isAutoMode = true;
  bool _autoCaptureLatched = false;
  DateTime? _lastAutoCaptureAt;
  List<Offset>? _lastAutoCapturedCorners;
  int _absentFramesSinceAuto = 0;
  bool _captureInFlight = false; // ensures one shutter tap = strictly one capture
  bool _cropping = false;
  bool _buildingPdf = false;
  bool _captureFlash = false;
  bool _showPageSavedToast = false;
  int _flash = 0; // 0 = off, 1 = auto, 2 = on(torch)
  bool _blockBootstrap = false;
  bool _isBootstrapping = false;
  bool _isRequestingPermission = false;
  bool _androidMlKitAttempted = false;
  bool _androidMlKitActive = false;
  /// Prevents Continue / dispose from double-disposing the camera (iOS crash).
  bool _cameraTeardownStarted = false;
  bool _committing = false;
  Future<void>? _cameraConfigFuture;

  // Multi-page session state
  final List<String> _scannedPages = [];
  /// Default is always full-color original. B&W / grayscale only if user picks them.
  ScanColorMode _activeFilter = ScanColorMode.original;

  // Unified cross-platform live document detection:
  // - iOS: Apple Vision VNDetectDocumentSegmentationRequest (IosVisionScannerService)
  // - Android: OpenCV via NativeDocumentEdgeService + LiveDocumentDetector fallback
  // Both feed DocumentFrameReading into the single shared DocumentDetectionTracker.
  final LiveDocumentDetector _localDetector = LiveDocumentDetector();
  final NativeDocumentEdgeService _nativeEdges = NativeDocumentEdgeService();
  late final DocumentDetectionTracker _tracker = DocumentDetectionTracker(
    maxMissedFrames:
        (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) ? 5 : 4,
  );
  bool _iosVisionActive = false;
  bool _lastBlurry = false;
  bool _lastPoorLighting = false;
  StreamSubscription<DocumentFrameReading>? _nativeSub;
  final Stopwatch _throttle = Stopwatch();
  bool _streaming = false;
  bool _useNativeEdges = true;
  int _nativeEmptyStreak = 0;
  int _nativeDisagreeStreak = 0;
  DateTime? _detectionStartedAt;
  DateTime? _lastNativeEventAt;
  DateTime? _lastNativeProbeAt;
  DeviceOrientation? _lastDeviceOrientation;

  final ValueNotifier<List<Offset>?> _docCorners =
      ValueNotifier<List<Offset>?>(null);
  final ValueNotifier<Size?> _analysisSize = ValueNotifier<Size?>(null);
  Size? _viewportSize;

  List<Offset>? _lastStableCorners;
  DateTime? _lastFocusMeterAt;
  Offset? _lastFocusPoint;
  Offset? _lastExposurePoint;
  bool _meteringInFlight = false;
  Future<void>? _meteringFuture;

  static const int _kSampleIntervalMs = 70;
  static const int _kNativeEmptyBeforeRecovery = 3;
  static const Duration _kNativeSilenceRecovery = Duration(milliseconds: 500);
  static const Duration _kNativeRecoveryProbeInterval =
      Duration(milliseconds: 300);

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_isAndroid) {
      _blockBootstrap = true;
      _androidMlKitActive = true;
      unawaited(_launchAndroidMlKitScanner());
    } else {
      _bootstrap();
    }
  }

  /// Android-only Google ML Kit Document Scanner entry point (full mode,
  /// multi-page, gallery import, JPEG output). Launches strictly once per scan
  /// session without starting CameraX. User cancellation closes the scanner
  /// cleanly; unsupported/offline/downloading errors fall back automatically
  /// to the existing in-app Android camera scanner.
  Future<void> _launchAndroidMlKitScanner() async {
    if (_androidMlKitAttempted || !mounted || _cameraTeardownStarted) return;
    _androidMlKitAttempted = true;
    _androidMlKitActive = true;
    _blockBootstrap = true;

    List<String>? pages;
    try {
      pages = await DocumentScannerService.instance.scanPages(
        pageLimit: 20,
        allowGalleryImport: true,
        mode: ScannerMode.full,
      );
    } catch (e) {
      if (!mounted || _cameraTeardownStarted) return;
      developer.log(
        'Android ML Kit Document Scanner unavailable, falling back to in-app camera: $e',
        name: 'scan',
      );
      _androidMlKitActive = false;
      _blockBootstrap = false;
      if (!DocumentScannerService.isMissingPluginError(e)) {
        _snack(DocumentScannerService.fallbackMessageForError(e));
      }
      await _bootstrap();
      return;
    }

    if (!mounted || _cameraTeardownStarted) return;
    _androidMlKitActive = false;

    if (pages == null || pages.isEmpty) {
      // User cancelled ML Kit: close scanner and NEVER open the fallback camera.
      _blockBootstrap = true;
      widget.onClose();
      return;
    }

    // Commit straight into the existing app flow (no second review screen),
    // matching the exact onCompleted(pdfPath, pages) / onCaptured(pdfPath)
    // contract (including a 1-page PDF for single-page scans).
    setState(() {
      _scannedPages
        ..clear()
        ..addAll(pages!);
      _buildingPdf = true;
    });
    try {
      final pdfPath = await ScanPdfService.instance.buildPdf(pages);
      if (!mounted || _cameraTeardownStarted) return;
      setState(() => _buildingPdf = false);
      await _safeCommitResult(pdfPath);
    } catch (e) {
      if (!mounted || _cameraTeardownStarted) return;
      developer.log(
        'PDF assembly after ML Kit scan failed, falling back to first page: $e',
        name: 'scan',
      );
      setState(() => _buildingPdf = false);
      await _safeCommitResult(pages.first);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _streaming = false;
    _nativeSub?.cancel();
    _nativeSub = null;
    // If Continue already detached the camera, do not dispose it again —
    // double CameraController.dispose() jetsams the iOS app.
    if (!_cameraTeardownStarted) {
      _cameraTeardownStarted = true;
      final controller = _controller;
      _controller = null;
      unawaited(_teardownCamera(controller));
      unawaited(_nativeEdges.dispose());
    }
    _docCorners.dispose();
    _analysisSize.dispose();
    super.dispose();
  }

  Future<void> _teardownCamera(CameraController? controller) async {
    if (controller == null) return;
    _lastExposurePoint = null;
    final pendingMeter = _meteringFuture;
    if (pendingMeter != null) {
      try {
        await pendingMeter.timeout(const Duration(milliseconds: 250));
      } catch (_) {}
    }
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
    } catch (_) {}
    try {
      await controller.dispose();
    } catch (_) {}
  }

  /// True while shutter / crop / PDF work is in flight. iOS briefly reports
  /// [AppLifecycleState.inactive] during `takePicture` — tearing the camera
  /// down then kills the capture and looks like the scanner "went back".
  bool get _captureSessionBusy =>
      _blockBootstrap ||
      _cropping ||
      _buildingPdf ||
      _state == ScannerState.capturing ||
      _state == ScannerState.success;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_androidMlKitActive || _isRequestingPermission || _captureSessionBusy) {
      return;
    }

    final isIOS = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    final controller = _controller;

    // iOS: ignore brief `inactive` (Control Center, shutter, banners).
    // Only release the camera when the app is actually backgrounded.
    if (state == AppLifecycleState.inactive && isIOS) {
      return;
    }

    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _controller = null;
      _streaming = false;
      _resetDetectionState();
      _teardownCamera(controller);
      if (mounted) setState(() => _state = ScannerState.idle);
    } else if (state == AppLifecycleState.resumed) {
      if (mounted && !_blockBootstrap && !_captureSessionBusy) {
        _bootstrap();
      }
    }
  }

  Future<void> _bootstrap() async {
    if (_isBootstrapping || _cameraTeardownStarted) return;
    _isBootstrapping = true;
    final totalSw = Stopwatch()..start();
    final stageSw = Stopwatch()..start();
    if (mounted) setState(() => _phase = _Phase.initializing);
    try {
      var access = await CameraPermissionService.instance.cameraStatus();
      if (access == CameraAccess.denied) {
        _isRequestingPermission = true;
        try {
          access = await CameraPermissionService.instance.requestCamera();
        } finally {
          _isRequestingPermission = false;
        }
      }
      final permMs = stageSw.elapsedMilliseconds;
      stageSw.reset();
      if (!mounted || _cameraTeardownStarted) return;
      if (access == CameraAccess.permanentlyDenied) {
        setState(() => _phase = _Phase.permanentlyDenied);
        return;
      }
      if (access != CameraAccess.granted) {
        setState(() => _phase = _Phase.denied);
        return;
      }

      var usedCachedCameras = _cachedCameras != null && _cachedCameras!.isNotEmpty;
      var cameras = usedCachedCameras
          ? _cachedCameras!
          : await availableCameras();
      if (cameras.isNotEmpty) {
        _cachedCameras = List<CameraDescription>.unmodifiable(cameras);
      }
      final camerasMs = stageSw.elapsedMilliseconds;
      stageSw.reset();
      if (!mounted || _cameraTeardownStarted) return;
      if (cameras.isEmpty) {
        setState(() => _phase = _Phase.error);
        return;
      }

      CameraController? controller;
      try {
        controller = await _createAndInitController(cameras);
      } catch (_) {
        if (usedCachedCameras && mounted && !_cameraTeardownStarted) {
          // Cached descriptor may be stale; re-enumerate once cleanly.
          _cachedCameras = null;
          usedCachedCameras = false;
          cameras = await availableCameras();
          if (cameras.isNotEmpty) {
            _cachedCameras = List<CameraDescription>.unmodifiable(cameras);
            controller = await _createAndInitController(cameras);
          }
        } else {
          rethrow;
        }
      }
      final initMs = stageSw.elapsedMilliseconds;
      if (controller == null) {
        if (mounted) setState(() => _phase = _Phase.error);
        return;
      }
      if (!mounted || _cameraTeardownStarted) {
        await controller.dispose();
        return;
      }

      // Show live camera preview immediately once initialize() finishes; do not
      // block readiness on sequential AF/AE hardware convergence cycles.
      _controller = controller;
      _tracker.reset();
      setState(() => _phase = _Phase.ready);
      totalSw.stop();
      developer.log(
        '[perf.scanner] stage=startup cachedCameras=$usedCachedCameras permMs=$permMs camerasMs=$camerasMs initMs=$initMs totalToReadyMs=${totalSw.elapsedMilliseconds}',
        name: 'perf.scanner',
      );

      _cameraConfigFuture = _configureCameraDefaults(controller);
      unawaited(_startDetection());
    } catch (_) {
      if (mounted) setState(() => _phase = _Phase.error);
    } finally {
      _isBootstrapping = false;
    }
  }

  Future<CameraController> _createAndInitController(
    List<CameraDescription> cameras,
  ) async {
    final back = cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );
    final isIOS = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    // 1080p (veryHigh) on iOS (unchanged) and Android (sharp stills while
    // NativeDocumentEdgeService stride-downsamples live YUV >1280px).
    final controller = CameraController(
      back,
      ResolutionPreset.veryHigh,
      enableAudio: false,
      imageFormatGroup:
          isIOS ? ImageFormatGroup.bgra8888 : ImageFormatGroup.yuv420,
    );
    try {
      await controller.initialize();
      return controller;
    } catch (_) {
      try {
        await controller.dispose();
      } catch (_) {}
      rethrow;
    }
  }

  /// Safely configures flash off and continuous autofocus against [controller]
  /// after the preview is visible, guarding every step against disposal or
  /// controller replacement.
  Future<void> _configureCameraDefaults(CameraController controller) async {
    bool isStillActive() =>
        mounted &&
        !_cameraTeardownStarted &&
        identical(_controller, controller) &&
        controller.value.isInitialized;

    if (!isStillActive()) return;
    try {
      await controller.setFlashMode(FlashMode.off);
    } catch (_) {}
    if (!isStillActive()) return;
    try {
      await controller.setFocusMode(FocusMode.auto);
    } catch (_) {}
  }

  // ---- Real-time Document Detection ---------------------------------------

  DeviceOrientation _effectiveDeviceOrientation(CameraController controller) {
    return controller.value.lockedCaptureOrientation ??
        controller.value.deviceOrientation;
  }

  Future<void> _startDetection({bool preserveCaptureLatch = false}) async {
    final controller = _controller;
    if (controller == null ||
        !controller.value.isInitialized ||
        _streaming ||
        _cameraTeardownStarted) {
      return;
    }
    _resetDetectionState(preserveCaptureLatch: preserveCaptureLatch);
    _detectionStartedAt = DateTime.now();
    _lastNativeEventAt = null;
    _lastNativeProbeAt = null;
    _nativeEmptyStreak = 0;
    _lastDeviceOrientation = _effectiveDeviceOrientation(controller);
    _throttle
      ..reset()
      ..start();

    _iosVisionActive = IosVisionScannerService.instance.isAvailable;
    _useNativeEdges = _iosVisionActive || !_nativeEdges.shouldFallback;
    await _nativeSub?.cancel();
    _nativeSub = null;

    if (!_iosVisionActive && _useNativeEdges) {
      try {
        await _nativeEdges.start(
          sensitivity: DetectionSensitivity.balanced,
        );
        _nativeSub = _nativeEdges.readings.listen(_onNativeReading);
      } catch (_) {
        _useNativeEdges = false;
      }
    }

    if (!mounted || !identical(_controller, controller) || _cameraTeardownStarted) {
      return;
    }
    try {
      await controller.startImageStream(_onFrame);
      _streaming = true;
    } catch (_) {
      _streaming = false;
    }
  }

  Future<void> _stopDetection() async {
    final controller = _controller;
    _streaming = false;
    await _nativeSub?.cancel();
    _nativeSub = null;
    await _nativeEdges.stop();
    final pendingMeter = _meteringFuture;
    if (pendingMeter != null) {
      try {
        await pendingMeter.timeout(const Duration(milliseconds: 250));
      } catch (_) {}
    }
    if (controller != null && controller.value.isStreamingImages) {
      try {
        await controller.stopImageStream();
      } catch (_) {}
    }
  }

  void _resetDetectionState({bool preserveCaptureLatch = false}) {
    _docCorners.value = null;
    _lastStableCorners = null;
    _lastFocusPoint = null;
    _nativeEmptyStreak = 0;
    _nativeDisagreeStreak = 0;
    _lastBlurry = false;
    _lastPoorLighting = false;
    if (!preserveCaptureLatch) {
      _autoCaptureLatched = false;
      _lastAutoCapturedCorners = null;
      _absentFramesSinceAuto = 0;
    }
    _tracker.reset();
    _localDetector.reset();
    _nativeEdges.resetStabilizer();
  }

  void _updateAnalysisSize(Size? size) {
    if (size == null || size.isEmpty) return;
    final current = _analysisSize.value;
    if (current != null &&
        (current.width - size.width).abs() < 1.0 &&
        (current.height - size.height).abs() < 1.0) {
      return;
    }
    _analysisSize.value = size;
  }

  void _onNativeReading(DocumentFrameReading reading) {
    if (!mounted || _phase != _Phase.ready) return;
    if (_state == ScannerState.capturing || _state == ScannerState.success) {
      return;
    }
    if (reading.isUnavailable) {
      _useNativeEdges = false;
      return;
    }
    if (reading.isSkippedBusy) {
      // Explicit backpressure skip — never increment `_nativeEmptyStreak` or
      // penalize missed-frame counters.
      _applyTrackingDecision(_tracker.addReading(reading));
      return;
    }

    _lastNativeEventAt = DateTime.now();
    _updateAnalysisSize(reading.frameSize);

    if (reading.isDetected) {
      // On Android, reject native OpenCV detections whose corners project
      // outside the visible BoxFit.cover viewport (e.g. merged two-page spans
      // or background edges clipped off the sides of tall screens).
      if (!_iosVisionActive && reading.corners != null) {
        final visRect = _androidVisibleAnalysisRect(
          uprightSize: reading.frameSize ?? _analysisSize.value,
        );
        if (visRect != null && !isQuadVisibleInRect(reading.corners!, visRect)) {
          _nativeEmptyStreak++;
          _nativeDisagreeStreak = 0;
          if (_tracker.activeCorners != null &&
              _tracker.activeSource == DocumentDetectionSource.localFallback) {
            return;
          }
          if (_nativeEmptyStreak < _kNativeEmptyBeforeRecovery) {
            _applyTrackingDecision(
              _tracker.addReading(
                DocumentFrameReading.empty(
                  source: reading.source,
                  frameSize: reading.frameSize,
                  appliedRotationDegrees: reading.appliedRotationDegrees,
                ),
              ),
            );
          }
          return;
        }
      }

      // While the local detector holds a lock (typical for white/light
      // backgrounds, where OpenCV only hits intermittently), a single native
      // probe hit must not tear that lock down or steal the blue outline.
      if (!DocumentDetectionTracker.shouldNativeTakeOver(
        activeSource: _tracker.activeSource,
        activeCorners: _tracker.activeCorners,
        nativeCorners: reading.corners,
        disagreeStreak: _nativeDisagreeStreak,
      )) {
        final active = _tracker.activeCorners;
        final agrees = active != null &&
            reading.corners != null &&
            DocumentDetectionTracker.nativeAgreesWithLock(
              active,
              reading.corners!,
            );
        _nativeDisagreeStreak = agrees ? 0 : _nativeDisagreeStreak + 1;
        return;
      }
      _nativeDisagreeStreak = 0;
      _nativeEmptyStreak = 0;
      _localDetector.reset();
      _applyTrackingDecision(_tracker.addReading(reading));
      return;
    }

    _nativeEmptyStreak++;
    _nativeDisagreeStreak = 0;
    // While actively locked on localFallback, don't let native empty ticks
    // disrupt local tracking; let `_onFrame` manage missed frames.
    if (_tracker.activeCorners != null &&
        _tracker.activeSource == DocumentDetectionSource.localFallback) {
      return;
    }
    // Once native OpenCV reports consecutive empty frames, `_onFrame` owns
    // feeding `_tracker` via the local fallback (both hits AND misses) so the
    // two engines never race on missed-frame counts.
    if (_nativeEmptyStreak < _kNativeEmptyBeforeRecovery) {
      _applyTrackingDecision(_tracker.addReading(reading));
    }
  }

  void _applyTrackingDecision(DocumentTrackingDecision decision) {
    if (decision.isSkippedBusy || decision.isUnavailable) return;

    final qualityChanged = _lastBlurry != decision.isBlurry ||
        _lastPoorLighting != decision.isPoorLighting;
    _lastBlurry = decision.isBlurry;
    _lastPoorLighting = decision.isPoorLighting;

    if (decision.hasActiveDocument) {
      _docCorners.value = decision.corners;
      _lastStableCorners = decision.corners;
      _meterOnDocumentThrottled();
      if (_autoCaptureLatched) {
        _absentFramesSinceAuto = 0;
        if (_lastAutoCapturedCorners != null && decision.corners != null) {
          final aligned = DocumentDetectionTracker.alignCorners(
            _lastAutoCapturedCorners!,
            decision.corners!,
          );
          if (DocumentDetectionTracker.meanDistance(
                _lastAutoCapturedCorners!,
                aligned,
              ) >=
              0.11) {
            _autoCaptureLatched = false;
            _lastAutoCapturedCorners = null;
          }
        }
      }
    } else {
      _docCorners.value = null;
      _lastStableCorners = null;
      if (_autoCaptureLatched) {
        _absentFramesSinceAuto++;
        if (_absentFramesSinceAuto >= 4) {
          _autoCaptureLatched = false;
          _lastAutoCapturedCorners = null;
          _absentFramesSinceAuto = 0;
        }
      }
    }

    if (_state != decision.state) {
      _enter(decision.state);
    } else if (qualityChanged && mounted) {
      setState(() {});
    }
  }

  /// Native iOS Vision path: runs `VNDetectDocumentSegmentationRequest` +
  /// Laplacian blur & exposure quality checks, returning a shared
  /// [DocumentFrameReading] into the unified [_tracker].
  Future<void> _processIosVisionFrame(
    CameraImage image, {
    required int sensorOrientation,
    required DeviceOrientation deviceOrientation,
    required bool isFrontCamera,
  }) async {
    final reading = await IosVisionScannerService.instance.detectFrameReading(
      image,
      sensorOrientation: sensorOrientation,
      deviceOrientation: deviceOrientation,
      isFrontCamera: isFrontCamera,
    );
    if (!mounted || !_streaming || _phase != _Phase.ready) return;
    if (_state == ScannerState.capturing || _state == ScannerState.success) {
      return;
    }

    if (reading.isUnavailable || !IosVisionScannerService.instance.isAvailable) {
      _iosVisionActive = false;
      _useNativeEdges = false;
      return;
    }
    if (reading.isSkippedBusy) {
      // Busy native Vision slot — preserve current boundary & stability.
      return;
    }

    _updateAnalysisSize(reading.frameSize);
    _applyTrackingDecision(_tracker.addReading(reading));
  }

  bool _isCameraReadyForMetering(
    CameraController? controller, {
    bool allowDuringCapture = false,
  }) {
    if (!mounted || _cameraTeardownStarted || _committing) return false;
    if (_phase != _Phase.ready) return false;
    if (controller == null ||
        !identical(_controller, controller) ||
        !controller.value.isInitialized) {
      return false;
    }
    if (!allowDuringCapture) {
      if (_captureInFlight ||
          _captureSessionBusy ||
          !_streaming ||
          !controller.value.isStreamingImages) {
        return false;
      }
    }
    return true;
  }

  void _meterOnDocumentThrottled() {
    final controller = _controller;
    if (!_isCameraReadyForMetering(controller)) return;
    final now = DateTime.now();
    final point = _currentDocumentCenter();
    final isIOS = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    if (!ScannerScreen.shouldTriggerDocumentMetering(
      isIOS: isIOS,
      isStreaming: _streaming && controller!.value.isStreamingImages,
      isCaptureInFlight: _captureInFlight || _captureSessionBusy,
      isTeardownStarted: _cameraTeardownStarted || _committing,
      isMeteringInFlight: _meteringInFlight,
      targetPoint: point,
      now: now,
      lastMeterAt: _lastFocusMeterAt,
      lastFocusPoint: _lastFocusPoint,
    )) {
      return;
    }
    _lastFocusMeterAt = now;
    _lastFocusPoint = point;
    unawaited(_meterOnDocument(point: point));
  }

  Offset _currentDocumentCenter() {
    final corners = _docCorners.value ?? _lastStableCorners;
    if (corners != null && corners.length == 4) {
      final cx =
          corners.map((c) => c.dx).reduce((a, b) => a + b) / corners.length;
      final cy =
          corners.map((c) => c.dy).reduce((a, b) => a + b) / corners.length;
      return Offset(cx.clamp(0.05, 0.95), cy.clamp(0.05, 0.95));
    }
    return const Offset(0.5, 0.5);
  }

  void _onFrame(CameraImage image) {
    if (!mounted || _phase != _Phase.ready) return;
    if (_state == ScannerState.capturing || _state == ScannerState.success) {
      return;
    }

    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;

    // Reset tracking cleanly across portrait <-> landscape transitions on BOTH
    // iOS and Android before processing the frame.
    final devOrientation = _effectiveDeviceOrientation(controller);
    if (_lastDeviceOrientation != null &&
        _lastDeviceOrientation != devOrientation) {
      _lastDeviceOrientation = devOrientation;
      _resetDetectionState();
      _enter(ScannerState.idle);
    } else {
      _lastDeviceOrientation ??= devOrientation;
    }

    final sensorOrientation = controller.description.sensorOrientation;
    final isFrontCamera =
        controller.description.lensDirection == CameraLensDirection.front;

    // iOS native Vision path (VNDetectDocumentSegmentationRequest).
    if (_iosVisionActive) {
      if (_throttle.elapsedMilliseconds < 65) return;
      _throttle.reset();
      unawaited(
        _processIosVisionFrame(
          image,
          sensorOrientation: sensorOrientation,
          deviceOrientation: devOrientation,
          isFrontCamera: isFrontCamera,
        ),
      );
      return;
    }

    if (_throttle.elapsedMilliseconds < _kSampleIntervalMs) return;
    _throttle.reset();

    final rotDeg = NativeDocumentEdgeService.computeAndroidFrameRotation(
      width: image.width,
      height: image.height,
      sensorOrientation: sensorOrientation,
      deviceOrientation: devOrientation,
      isFrontCamera: isFrontCamera,
    );
    final quarterTurns = (rotDeg ~/ 90) % 4;
    final swapped = quarterTurns % 2 == 1;
    final uprightSize = Size(
      (swapped ? image.height : image.width).toDouble(),
      (swapped ? image.width : image.height).toDouble(),
    );
    _updateAnalysisSize(uprightSize);

    if (_useNativeEdges && !_nativeEdges.shouldFallback) {
      final now = DateTime.now();
      final lastActivity = _lastNativeEventAt ?? _detectionStartedAt ?? now;
      final nativeSilent =
          now.difference(lastActivity) >= _kNativeSilenceRecovery;
      final inRecovery =
          _nativeEmptyStreak >= _kNativeEmptyBeforeRecovery || nativeSilent;

      if (!inRecovery) {
        // Primary native OpenCV path — keeps native edge detection first-class
        // across complex/textured backgrounds without local-detector lock-out.
        _nativeEdges.pushFrame(
          image,
          sensorOrientation: sensorOrientation,
          deviceOrientation: devOrientation,
          isFrontCamera: isFrontCamera,
        );
        return;
      }

      // While local recovery is active, probe native OpenCV at a low cadence so
      // it can cleanly reclaim (with full tracker revalidation) when ready.
      if (_lastNativeProbeAt == null ||
          now.difference(_lastNativeProbeAt!) >= _kNativeRecoveryProbeInterval) {
        _lastNativeProbeAt = now;
        _nativeEdges.pushFrame(
          image,
          sensorOrientation: sensorOrientation,
          deviceOrientation: devOrientation,
          isFrontCamera: isFrontCamera,
        );
      }
    }

    // Local fallback detector (when native OpenCV is unavailable or empty).
    // Focus the 80×80 grid on the visible BoxFit.cover viewport (with a tiny
    // outer margin) so off-screen adjacent pages or desks cannot contaminate
    // the single document framed on screen.
    final visibleUpright = _androidVisibleAnalysisRect(uprightSize: uprightSize);
    final Rect? sensorRoi = visibleUpright == null
        ? null
        : _sensorRoiFromUpright(visibleUpright, quarterTurns);
    final signal = _localDetector.analyze(image, roi: sensorRoi);
    final rawCorners = signal.corners;
    final DocumentFrameReading reading;
    if (rawCorners != null && rawCorners.length == 4) {
      final uprightCorners = [
        for (final c in rawCorners)
          rotateSensorPoint(
            c,
            quarterTurns: quarterTurns,
            mirror: false,
          ),
      ];
      if (visibleUpright != null &&
          !isQuadVisibleInRect(uprightCorners, visibleUpright)) {
        reading = DocumentFrameReading.empty(
          source: DocumentDetectionSource.localFallback,
          frameSize: uprightSize,
          appliedRotationDegrees: rotDeg,
        );
      } else {
        reading = DocumentFrameReading.detected(
          corners: uprightCorners,
          source: DocumentDetectionSource.localFallback,
          frameSize: uprightSize,
          appliedRotationDegrees: rotDeg,
          confidence: signal.confidence,
        );
      }
    } else {
      reading = DocumentFrameReading.empty(
        source: DocumentDetectionSource.localFallback,
        frameSize: uprightSize,
        appliedRotationDegrees: rotDeg,
      );
    }
    _applyTrackingDecision(_tracker.addReading(reading));
  }

  Rect? _androidVisibleAnalysisRect({required Size? uprightSize}) {
    final controller = _controller;
    final viewport = _viewportSize;
    if (controller == null ||
        !controller.value.isInitialized ||
        viewport == null ||
        viewport.isEmpty ||
        uprightSize == null ||
        uprightSize.isEmpty) {
      return null;
    }
    final orientation = _effectiveDeviceOrientation(controller);
    final sourceSize = previewDisplaySizeForOrientation(
      previewSize: controller.value.previewSize,
      deviceOrientation: orientation,
    );
    return visibleAnalysisRect(
      sourceSize: sourceSize,
      analysisSize: uprightSize,
      canvasSize: viewport,
    );
  }

  /// Maps an upright visible viewport [Rect] back into raw sensor coordinates
  /// (inverse of [rotateSensorPoint]) with a small 2% margin so edges near the
  /// screen boundary still have clean outside-edge contrast.
  Rect _sensorRoiFromUpright(Rect uprightRoi, int quarterTurns) {
    final inverseTurns = (4 - (quarterTurns % 4)) % 4;
    final corners = [
      uprightRoi.topLeft,
      uprightRoi.topRight,
      uprightRoi.bottomRight,
      uprightRoi.bottomLeft,
    ].map((p) => rotateSensorPoint(p, quarterTurns: inverseTurns, mirror: false));
    double minX = 1.0, maxX = 0.0, minY = 1.0, maxY = 0.0;
    for (final p in corners) {
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
      if (p.dy < minY) minY = p.dy;
      if (p.dy > maxY) maxY = p.dy;
    }
    const double pad = 0.02;
    return Rect.fromLTRB(
      (minX - pad).clamp(0.01, 0.99),
      (minY - pad).clamp(0.01, 0.99),
      (maxX + pad).clamp(0.01, 0.99),
      (maxY + pad).clamp(0.01, 0.99),
    );
  }

  void _enter(ScannerState next) {
    if (_state == next || !mounted) return;
    final prev = _state;
    final bool newDetection = next == ScannerState.documentDetected &&
        (prev == ScannerState.idle || prev == ScannerState.detecting);

    setState(() {
      _state = next;
    });

    // Keep continuous autofocus active on both Android & iOS (locking AF early
    // on Android blurred pages as users adjusted framing and broke detection).
    final isIOS = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    if (newDetection) {
      HapticFeedback.selectionClick();
      if (isIOS) {
        unawaited(_meterOnDocument());
      } else {
        _meterOnDocumentThrottled();
      }
    } else if (next == ScannerState.readyToScan) {
      HapticFeedback.lightImpact();
      if (isIOS) {
        unawaited(_meterOnDocument());
      }
    }
  }

  /// Point focus/exposure at the document centre (preview-normalised 0..1).
  Future<void> _meterOnDocument({
    Offset? point,
    bool allowDuringCapture = false,
  }) async {
    final controller = _controller;
    if (_meteringInFlight) {
      if (allowDuringCapture && _meteringFuture != null) {
        try {
          await _meteringFuture!.timeout(const Duration(milliseconds: 250));
        } catch (_) {}
      }
      return;
    }
    if (!_isCameraReadyForMetering(
      controller,
      allowDuringCapture: allowDuringCapture,
    )) {
      return;
    }

    final target = point ?? _currentDocumentCenter();
    final isIOS = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    _meteringInFlight = true;
    _lastFocusMeterAt = DateTime.now();
    _lastFocusPoint = target;

    Future<void> run() async {
      try {
        if (isIOS) {
          if (!_isCameraReadyForMetering(
            controller,
            allowDuringCapture: allowDuringCapture,
          )) {
            return;
          }
          await controller!.setFocusPoint(target);
          if (!_isCameraReadyForMetering(
            controller,
            allowDuringCapture: allowDuringCapture,
          )) {
            return;
          }
          await controller.setExposurePoint(target);
        } else {
          final updateExposure =
              ScannerScreen.shouldUpdateAndroidExposurePoint(
            targetPoint: target,
            lastExposurePoint: _lastExposurePoint,
          );
          if (updateExposure) {
            if (!_isCameraReadyForMetering(
              controller,
              allowDuringCapture: allowDuringCapture,
            )) {
              return;
            }
            await controller!.setExposurePoint(target);
            if (_isCameraReadyForMetering(
              controller,
              allowDuringCapture: allowDuringCapture,
            )) {
              _lastExposurePoint = target;
            }
          }
          if (!_isCameraReadyForMetering(
            controller,
            allowDuringCapture: allowDuringCapture,
          )) {
            return;
          }
          await controller!.setFocusPoint(target);
        }
      } catch (_) {
      } finally {
        _meteringInFlight = false;
      }
    }

    final future = run();
    _meteringFuture = future;
    try {
      await future;
    } finally {
      if (identical(_meteringFuture, future)) {
        _meteringFuture = null;
      }
    }
  }

  // ---- Controls & Actions -------------------------------------------------

  Future<void> _cycleFlash() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final next = (_flash + 1) % 3;
    const modes = [FlashMode.off, FlashMode.auto, FlashMode.torch];
    final flashError = AppLocalizations.of(context).t('flashNotAvailable');
    try {
      await controller.setFlashMode(modes[next]);
      if (mounted) setState(() => _flash = next);
    } catch (_) {
      _snack(flashError);
    }
  }

  IconData get _flashIcon => switch (_flash) {
        1 => Icons.flash_auto_rounded,
        2 => Icons.flash_on_rounded,
        _ => Icons.flash_off_rounded,
      };

  String get _flashLabel => switch (_flash) {
        1 => AppLocalizations.of(context).t('flashAuto'),
        2 => AppLocalizations.of(context).t('on'),
        _ => AppLocalizations.of(context).t('off'),
      };

  Future<void> _capturePressed({bool isAutoTrigger = false}) async {
    final controller = _controller;
    if (_captureInFlight ||
        _phase != _Phase.ready ||
        controller == null ||
        !controller.value.isInitialized ||
        _state == ScannerState.capturing ||
        _captureSessionBusy) {
      return;
    }

    final isIOS = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

    // Freeze the currently detected border (only while detection is actively
    // visible/locked) for post-capture crop — never reuse a stale outline.
    final hasActiveDetection = _docCorners.value != null ||
        _state == ScannerState.documentDetected ||
        _state == ScannerState.readyToScan;
    final outline = hasActiveDetection
        ? List<Offset>.from(
            _docCorners.value ?? _lastStableCorners ?? const <Offset>[],
          )
        : const <Offset>[];
    final captureOutline = outline.length == 4 ? outline : null;
    if (isIOS && isAutoTrigger && captureOutline == null) {
      return;
    }

    _captureInFlight = true;
    _autoCaptureLatched = true;
    _lastAutoCaptureAt = DateTime.now();
    _lastAutoCapturedCorners = captureOutline != null
        ? List<Offset>.unmodifiable(captureOutline)
        : null;
    _absentFramesSinceAuto = 0;

    final totalSw = Stopwatch()..start();
    final stageSw = Stopwatch()..start();
    HapticFeedback.mediumImpact();
    if (captureOutline != null) {
      _docCorners.value = captureOutline;
      _lastStableCorners = captureOutline;
    }

    // Keep lifecycle from disposing the camera mid-shutter (critical on iOS).
    _blockBootstrap = true;

    try {
      // Ensure any initial flash/AF configuration finishes before capture.
      try {
        await _cameraConfigFuture;
      } catch (_) {}
      // Only trigger a fresh AF sweep if focus hasn't already metered recently;
      // re-triggering right before takePicture() forces the lens to hunt mid-shot.
      // Keep continuous autofocus active (avoiding premature FocusMode.locked
      // hangs/blur on CameraX devices).
      final needsFreshFocus = _lastFocusMeterAt == null ||
          DateTime.now().difference(_lastFocusMeterAt!) >
              const Duration(seconds: 2);
      if (needsFreshFocus) {
        await _meterOnDocument(allowDuringCapture: true);
      }

      await _stopDetection();
      if (!mounted) {
        _blockBootstrap = false;
        return;
      }
      setState(() => _state = ScannerState.capturing);

      // Give AF time to converge before taking the still frame.
      // iOS timing stays unchanged; on Android CameraX, ensure a recently
      // triggered meter pulse has ~380–420 ms converge time so text isn't soft.
      final int settleMs;
      if (isIOS) {
        settleMs = needsFreshFocus ? 280 : 100;
      } else if (needsFreshFocus) {
        settleMs = 420;
      } else {
        final elapsedSinceMeter = _lastFocusMeterAt == null
            ? 400
            : DateTime.now().difference(_lastFocusMeterAt!).inMilliseconds;
        settleMs = math.max(180, 380 - elapsedSinceMeter).clamp(180, 380);
      }
      await Future<void>.delayed(Duration(milliseconds: settleMs));
      if (!mounted) return;
      if (!controller.value.isInitialized) {
        throw StateError('camera not ready');
      }
      final afStopMs = stageSw.elapsedMilliseconds;
      stageSw.reset();

      // Keep the live camera preview visible while waiting for takePicture() —
      // never cover the preview in solid white during CameraX capture latency.
      final file = await controller.takePicture();
      final takePicMs = stageSw.elapsedMilliseconds;
      stageSw.reset();
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      setState(() {
        _captureFlash = true;
        _state = ScannerState.success;
      });
      // Brief non-blocking translucent shutter blink (80 ms) right as capture
      // completes instead of a multi-hundred-ms solid white screen.
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 80), () {
          if (mounted && _captureFlash) {
            setState(() => _captureFlash = false);
          }
        }),
      );

      // Copy off the volatile camera temp path before heavy processing.
      final stablePath = await _persistCapture(file.path);
      final persistMs = stageSw.elapsedMilliseconds;
      stageSw.reset();

      setState(() => _cropping = true);
      String processed;
      try {
        final uprightLive = captureOutline == null
            ? null
            : [
                for (final c in captureOutline)
                  rotateSensorPoint(
                    c,
                    quarterTurns: _cropQuarterTurns,
                    mirror: controller.description.lensDirection ==
                        CameraLensDirection.front,
                  ),
              ];
        processed = await ScanCaptureProcessor.process(
          capturePath: stablePath,
          liveOutline: uprightLive,
        );
      } finally {
        if (mounted) setState(() => _cropping = false);
      }
      final processMs = stageSw.elapsedMilliseconds;
      stageSw.reset();

      // Color by default. Only B&W / grayscale / enhanced when user picked them.
      if (_activeFilter != ScanColorMode.original) {
        processed =
            await ImageEnhancer.applyColorMode(processed, _activeFilter);
      }
      final filterMs = stageSw.elapsedMilliseconds;
      totalSw.stop();
      developer.log(
        '[perf.capture] stage=capture hadLiveOutline=${captureOutline != null} filter=${_activeFilter.name} afStopMs=$afStopMs takePicMs=$takePicMs persistMs=$persistMs processMs=$processMs filterMs=$filterMs totalMs=${totalSw.elapsedMilliseconds}',
        name: 'perf.capture',
      );

      if (!mounted) return;

      setState(() {
        _scannedPages.add(processed);
        _showPageSavedToast = true;
      });

      // Hold the shutter checkmark + "saved" toast, stay on scanner.
      await Future<void>.delayed(const Duration(milliseconds: 650));
      if (!mounted) return;
      setState(() {
        _showPageSavedToast = false;
        _state = ScannerState.idle;
      });
      _blockBootstrap = false;
      if (_controller == null || !_controller!.value.isInitialized) {
        await _bootstrap();
      } else {
        _startDetection(preserveCaptureLatch: true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _captureFlash = false;
        _showPageSavedToast = false;
        _state = ScannerState.idle;
      });
      _docCorners.value = null;
      _blockBootstrap = false;
      _snack(AppLocalizations.of(context).t('captureFailed'));
      if (_controller == null || !_controller!.value.isInitialized) {
        await _bootstrap();
      } else {
        _startDetection(preserveCaptureLatch: false);
      }
    } finally {
      _captureInFlight = false;
    }
  }

  /// Camera temp files can disappear on iOS once the session churns — copy first.
  Future<String> _persistCapture(String path) async {
    try {
      final src = File(path);
      if (!await src.exists()) return path;
      final dir = src.parent.path;
      final dest =
          '$dir/ino_capture_${DateTime.now().microsecondsSinceEpoch}.jpg';
      await src.copy(dest);
      return dest;
    } catch (_) {
      return path;
    }
  }

  /// All active detectors (iOS Vision, Android OpenCV, and Android local
  /// recovery) normalize corners into upright display space before publishing
  /// to `_docCorners`, so neither the overlay nor still crop applies an extra
  /// sensor turn.
  int get _overlayQuarterTurns => 0;

  int get _cropQuarterTurns => 0;

  Future<void> _galleryPressed() async {
    setState(() => _blockBootstrap = true);
    try {
      final path = await GalleryImportService.instance.pickImage();
      if (!mounted) return;
      if (path == null) {
        setState(() => _blockBootstrap = false);
        return;
      }
      var processed = path;
      if (_activeFilter != ScanColorMode.original) {
        processed = await ImageEnhancer.applyColorMode(path, _activeFilter);
      }
      setState(() {
        _scannedPages.add(processed);
        _blockBootstrap = false;
      });
      _snack('Page ${_scannedPages.length} imported');
    } catch (_) {
      setState(() => _blockBootstrap = false);
    }
  }

  void _retakeLastPage() {
    if (_scannedPages.isEmpty) return;
    setState(() {
      final removed = _scannedPages.removeLast();
      try {
        File(removed).deleteSync();
      } catch (_) {}
    });
    _tracker.reset();
    HapticFeedback.selectionClick();
    _snack('Last page discarded. Ready to retake.');
    _startDetection();
  }

  void _discardAllScans() {
    if (_scannedPages.isEmpty) return;
    final toDelete = List<String>.from(_scannedPages);
    setState(() {
      _scannedPages.clear();
    });
    for (final path in toDelete) {
      try {
        File(path).deleteSync();
      } catch (_) {}
    }
    _tracker.reset();
    HapticFeedback.mediumImpact();
    _snack('Scans discarded');
    _startDetection();
  }

  void _showPagesManager() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1B232D),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final height = MediaQuery.sizeOf(ctx).height * 0.72;
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return SafeArea(
              child: SizedBox(
                height: height,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Center(
                        child: Container(
                          width: 40,
                          height: 4,
                          margin: const EdgeInsets.only(bottom: 12),
                          decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Scanned Pages (${_scannedPages.length})',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 17,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: _scannedPages.isEmpty
                                ? null
                                : () {
                                    Navigator.of(ctx).pop();
                                    _retakeLastPage();
                                  },
                            icon: const Icon(Icons.refresh_rounded,
                                size: 18, color: Colors.amber),
                            label: const Text(
                              'Retake Last',
                              style: TextStyle(
                                  color: Colors.amber,
                                  fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Expanded(
                        child: _scannedPages.isEmpty
                            ? const Center(
                                child: Text(
                                  'No pages yet',
                                  style: TextStyle(color: Colors.white54),
                                ),
                              )
                            : GridView.builder(
                                physics: const BouncingScrollPhysics(
                                  parent: AlwaysScrollableScrollPhysics(),
                                ),
                                gridDelegate:
                                    const SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: 3,
                                  mainAxisSpacing: 10,
                                  crossAxisSpacing: 10,
                                  childAspectRatio: 0.72,
                                ),
                                itemCount: _scannedPages.length,
                                itemBuilder: (context, index) {
                                  final page = _scannedPages[index];
                                  return Stack(
                                    children: [
                                      Positioned.fill(
                                        child: GestureDetector(
                                          onTap: () async {
                                            Navigator.of(ctx).pop();
                                            final edited =
                                                await DocumentCropEditor
                                                    .openOrKeep(context, page);
                                            if (!mounted) return;
                                            if (edited != page &&
                                                index < _scannedPages.length) {
                                              setState(() {
                                                _scannedPages[index] = edited;
                                              });
                                            }
                                          },
                                          child: Container(
                                            decoration: BoxDecoration(
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                              border: Border.all(
                                                  color: ScanColors.accent),
                                            ),
                                            clipBehavior: Clip.antiAlias,
                                            child: Image.file(
                                              File(page),
                                              fit: BoxFit.cover,
                                              cacheWidth: 240,
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        top: 6,
                                        left: 6,
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: Colors.black87,
                                            borderRadius:
                                                BorderRadius.circular(6),
                                          ),
                                          child: Text(
                                            'P${index + 1}',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        top: 4,
                                        right: 4,
                                        child: GestureDetector(
                                          onTap: () {
                                            setState(() {
                                              final removed =
                                                  _scannedPages.removeAt(index);
                                              try {
                                                File(removed).deleteSync();
                                              } catch (_) {}
                                            });
                                            setSheetState(() {});
                                            if (_scannedPages.isEmpty) {
                                              Navigator.of(ctx).pop();
                                            }
                                          },
                                          child: Container(
                                            padding: const EdgeInsets.all(4),
                                            decoration: const BoxDecoration(
                                              color: Colors.redAccent,
                                              shape: BoxShape.circle,
                                            ),
                                            child: const Icon(
                                              Icons.close_rounded,
                                              size: 14,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          if (_scannedPages.isNotEmpty) ...[
                            Expanded(
                              child: OutlinedButton(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.redAccent,
                                  side: const BorderSide(
                                      color: Colors.redAccent),
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 13),
                                  shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12)),
                                ),
                                onPressed: () {
                                  Navigator.of(ctx).pop();
                                  _discardAllScans();
                                },
                                child: const Text(
                                  'Discard scans',
                                  style: TextStyle(fontWeight: FontWeight.bold),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                          ],
                          Expanded(
                            child: ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: ScanColors.accent,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 13),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12)),
                              ),
                              onPressed: () => Navigator.of(ctx).pop(),
                              child: const Text(
                                'Back to Camera',
                                style: TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _showFilterSelector() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1B232D),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Document Filters',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'Default is Color (Original). B&W only if you pick it.',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _filterChip(ScanColorMode.original, 'Color', Icons.image_rounded),
                  _filterChip(ScanColorMode.enhanced, 'Enhanced', Icons.auto_fix_high_rounded),
                  _filterChip(ScanColorMode.blackWhite, 'B & W', Icons.contrast_rounded),
                  _filterChip(ScanColorMode.grayscale, 'Grayscale', Icons.filter_b_and_w_rounded),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _filterChip(ScanColorMode mode, String label, IconData icon) {
    final active = _activeFilter == mode;
    return GestureDetector(
      onTap: () {
        setState(() => _activeFilter = mode);
        Navigator.of(context).pop();
        _snack('Filter: $label');
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: active ? ScanColors.accent : Colors.white.withValues(alpha: 0.1),
              shape: BoxShape.circle,
              border: Border.all(
                color: active ? Colors.white : Colors.transparent,
                width: 2,
              ),
            ),
            child: Icon(icon, color: Colors.white, size: 22),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            style: TextStyle(
              color: active ? ScanColors.accentDeep : Colors.white70,
              fontSize: 12,
              fontWeight: active ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ],
      ),
    );
  }

  /// Triggered by the blue checkmark button:
  /// Combines all scanned pages into a single PDF and opens PDF Preview
  Future<void> _finishScanning() async {
    if (_scannedPages.isEmpty || _committing) return;
    HapticFeedback.mediumImpact();

    final isIOS = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    _blockBootstrap = true;
    setState(() => _buildingPdf = true);

    try {
      // Stop live stream once before heavy PDF work — prevents iOS jetsam/exit
      // and avoids redundant double stop calls.
      await _stopDetection();
      final pdfPath = await ScanPdfService.instance.buildPdf(_scannedPages);
      if (!mounted) return;
      setState(() => _buildingPdf = false);

      // Preview pops with the PDF path on Continue; null = Back / Add Page / Discard.
      final committed = await Navigator.of(context).push<String>(
        MaterialPageRoute(
          builder: (ctx) => ScanPdfPreviewScreen(
            pdfPath: pdfPath,
            pages: List<String>.from(_scannedPages),
            initialFilter: _activeFilter,
            onContinue: (committedPdf) {
              if (ctx.mounted) Navigator.of(ctx).pop(committedPdf);
            },
            onPagesChanged: (updatedPages) {
              if (mounted) {
                setState(() {
                  _scannedPages
                    ..clear()
                    ..addAll(updatedPages);
                });
              }
            },
            onDiscardScans: () {
              if (ctx.mounted) Navigator.of(ctx).pop();
              _discardAllScans();
            },
            // Add Page pops the preview route; `_resumeAfterPreview` below
            // uniformly restarts live detection once for all return paths.
            onAddMorePages: () {},
          ),
        ),
      );

      if (committed != null && mounted) {
        if (isIOS) {
          // Allow ScanPdfPreviewScreen route pop transition to finish cleanly before committing
          await Future<void>.delayed(const Duration(milliseconds: 80));
          if (!mounted) return;
        }
        await _safeCommitResult(committed);
        return;
      }
      // Returned from preview (AppBar Back, Android system Back, iOS swipe-back,
      // Add Page, or Discard) — unlock lifecycle and resume detection cleanly once.
      if (mounted) {
        _blockBootstrap = false;
        await _resumeAfterPreview();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _buildingPdf = false);
      _blockBootstrap = false;
      _snack('Failed to generate PDF: $e');
      await _resumeAfterPreview();
    }
  }

  /// Safely restores the camera preview and live detection once after returning
  /// from [ScanPdfPreviewScreen] without double-initializing the camera.
  Future<void> _resumeAfterPreview() async {
    if (!mounted || _cameraTeardownStarted || _committing) return;
    final cam = _controller;
    if (cam == null || !cam.value.isInitialized) {
      await _bootstrap();
    } else if (!_streaming) {
      await _startDetection();
    }
  }

  /// Leave the scanner without awaiting camera dispose on the UI path —
  /// awaiting dispose then popping raced and killed the iOS process.
  Future<void> _safeCommitResult(String pdfPath) async {
    if (!mounted || _committing) return;
    _committing = true;
    _blockBootstrap = true;

    final pages = List<String>.from(_scannedPages);
    final onCompleted = widget.onCompleted;
    final onCaptured = widget.onCaptured;

    final cam = _controller;
    _controller = null;
    _streaming = false;
    if (!_cameraTeardownStarted) {
      _cameraTeardownStarted = true;
      unawaited(_nativeSub?.cancel());
      _nativeSub = null;
      // Hardware teardown AFTER we navigate away (next event-loop turn).
      scheduleMicrotask(() async {
        try {
          await _nativeEdges.stop();
        } catch (_) {}
        try {
          await _teardownCamera(cam);
        } catch (_) {}
        try {
          await _nativeEdges.dispose();
        } catch (_) {}
      });
    }

    if (!mounted) return;
    try {
      if (onCompleted != null) {
        onCompleted(pdfPath, pages);
      } else if (onCaptured != null) {
        onCaptured(pdfPath);
      } else if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(pdfPath);
      }
    } catch (_) {
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop(pdfPath);
      }
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        backgroundColor: const Color(0xFF1E293B),
      ),
    );
  }

  String _statusBubbleText(AppLocalizations l10n) {
    if (_state == ScannerState.capturing) {
      return 'Scanning... hold steady';
    }
    if (_state == ScannerState.success) {
      return 'Page captured';
    }
    if (_state == ScannerState.readyToScan) {
      return _isAutoMode
          ? 'Scanning... hold steady'
          : 'Hold steady to capture';
    }
    if (_state == ScannerState.documentDetected) {
      if (_lastPoorLighting) {
        return 'Adjust lighting and hold steady';
      }
      if (_lastBlurry) {
        return 'Focusing... hold steady';
      }
      return _isAutoMode
          ? 'Scanning... hold steady'
          : 'Document detected • Tap shutter to capture';
    }
    if (_scannedPages.isNotEmpty) {
      return '${_scannedPages.length} ${_scannedPages.length == 1 ? 'page' : 'pages'} scanned • Position next page or tap Done';
    }
    return 'Position document in frame';
  }

  // ---- Build --------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final ready = _phase == _Phase.ready;
    final l10n = AppLocalizations.of(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    _viewportSize = MediaQuery.sizeOf(context);

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          _viewport(),
          if (!ready && _buildingPdf) const _BuildingPdfScrim(),
          if (ready) ...[
            _documentHighlight(),
            // Subtle brief shutter blink (never opaque white over Capturing…)
            IgnorePointer(
              child: AnimatedOpacity(
                opacity: _captureFlash ? 0.35 : 0,
                duration: const Duration(milliseconds: 60),
                child: const ColoredBox(color: Colors.white),
              ),
            ),
            if (_cropping) const _CroppingScrim(),
            if (_buildingPdf) const _BuildingPdfScrim(),
            // "Page saved" confirmation toast
            if (_showPageSavedToast)
              SafeArea(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 72),
                    child: _PageSavedToast(pageNumber: _scannedPages.length),
                  ),
                ),
              ),
            // Top Controls Bar
            SafeArea(
              bottom: false,
              child: Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          _CleanIconButton(
                            icon: Icons.close_rounded,
                            onTap: widget.onClose,
                            tooltip: l10n.t('close'),
                          ),
                          Row(
                            children: [
                              _CleanIconButton(
                                icon: Icons.tune_rounded,
                                onTap: _showFilterSelector,
                                tooltip: 'Filters',
                              ),
                              const SizedBox(width: 8),
                              _CleanIconButton(
                                icon: _flashIcon,
                                onTap: _cycleFlash,
                                tooltip: '${l10n.t('flash')}: $_flashLabel',
                              ),
                            ],
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Visibility(
                        visible: !_showPageSavedToast,
                        maintainSize: true,
                        maintainAnimation: true,
                        maintainState: true,
                        child: ScannerStatusPill(
                          message: _statusBubbleText(l10n),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // Bottom Controls Bar
            Align(
              alignment: Alignment.bottomCenter,
              child: Container(
                width: double.infinity,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.95),
                      Colors.black.withValues(alpha: 0.7),
                      Colors.transparent,
                    ],
                  ),
                ),
                padding: EdgeInsets.fromLTRB(24, 20, 24, bottomInset > 0 ? bottomInset + 10 : 26),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ScanControls(
                      onGallery: _galleryPressed,
                      onCapture: _capturePressed,
                      onToggleFlash: _cycleFlash,
                      flashIcon: _flashIcon,
                      flashLabel: _flashLabel,
                      flashActive: _flash != 0,
                      captureState: _captureButtonState,
                      scannedPages: _scannedPages,
                      onTapThumbnail: _showPagesManager,
                      onRetake: _retakeLastPage,
                      onFinishScanning: _finishScanning,
                      onToggleFilter: _showFilterSelector,
                      activeFilter: _activeFilter,
                    ),
                    const SizedBox(height: 16),
                    _AutoManualToggle(
                      isAuto: _isAutoMode,
                      onChanged: (isAuto) => setState(() {
                        _isAutoMode = isAuto;
                        if (!isAuto) {
                          _autoCaptureLatched = false;
                          _lastAutoCapturedCorners = null;
                          _absentFramesSinceAuto = 0;
                        }
                      }),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _viewport() {
    final l10n = AppLocalizations.of(context);
    switch (_phase) {
      case _Phase.ready:
        return _cameraViewport();
      case _Phase.initializing:
        return _CenterStatus(
          icon: Icons.photo_camera_rounded,
          title: l10n.t('startingCamera'),
          spinner: true,
        );
      case _Phase.denied:
        return _StatusView(
          icon: Icons.no_photography_rounded,
          title: l10n.t('cameraAccessNeeded'),
          message: l10n.t('cameraAccessMessage'),
          primaryLabel: l10n.t('grantCameraAccess'),
          onPrimary: _bootstrap,
        );
      case _Phase.permanentlyDenied:
        return _StatusView(
          icon: Icons.settings_rounded,
          title: l10n.t('cameraPermissionRequired'),
          message: l10n.t('cameraAccessSettings'),
          primaryLabel: l10n.t('openSettings'),
          onPrimary: () async {
            setState(() => _blockBootstrap = true);
            await CameraPermissionService.instance.openSettings();
            setState(() => _blockBootstrap = false);
          },
        );
      case _Phase.error:
        return _StatusView(
          icon: Icons.error_outline_rounded,
          title: l10n.t('couldNotStartCamera'),
          message: l10n.t('cameraInitErrorMessage'),
          primaryLabel: l10n.t('tryAgain'),
          onPrimary: _bootstrap,
        );
    }
  }

  Widget _cameraViewport() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return const SizedBox.shrink();
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) {
        final box = context.findRenderObject() as RenderBox?;
        if (box == null || !box.hasSize) return;
        final local = details.localPosition;
        final nx = (local.dx / box.size.width).clamp(0.05, 0.95);
        final ny = (local.dy / box.size.height).clamp(0.05, 0.95);
        unawaited(_focusAt(Offset(nx, ny)));
      },
      child: _CoverCameraPreview(controller: controller),
    );
  }

  Future<void> _focusAt(Offset normalized) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    _lastFocusMeterAt = DateTime.now();
    _lastFocusPoint = normalized;
    try {
      await controller.setFocusMode(FocusMode.auto);
      await controller.setFocusPoint(normalized);
      await controller.setExposurePoint(normalized);
    } catch (_) {}
  }

  Widget _documentHighlight() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return const SizedBox.shrink();
    }
    return ValueListenableBuilder<CameraValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final orientation =
            value.lockedCaptureOrientation ?? value.deviceOrientation;
        final previewDisplaySize = previewDisplaySizeForOrientation(
          previewSize: value.previewSize,
          deviceOrientation: orientation,
        );
        return ValueListenableBuilder<Size?>(
          valueListenable: _analysisSize,
          builder: (context, analysisSize, _) {
            return DocumentHighlight(
              corners: _docCorners,
              state: _overlayState,
              sourceSize: previewDisplaySize,
              analysisSize: analysisSize,
              quarterTurns: _overlayQuarterTurns,
              mirror: controller.description.lensDirection ==
                  CameraLensDirection.front,
            );
          },
        );
      },
    );
  }

  ScanOverlayState get _overlayState => switch (_state) {
        ScannerState.documentDetected => ScanOverlayState.detected,
        ScannerState.readyToScan => ScanOverlayState.ready,
        _ => ScanOverlayState.idle,
      };

  CaptureButtonState get _captureButtonState => switch (_state) {
        ScannerState.idle ||
        ScannerState.detecting =>
          CaptureButtonState.idle,
        ScannerState.documentDetected ||
        ScannerState.readyToScan =>
          CaptureButtonState.detected,
        ScannerState.capturing => CaptureButtonState.capturing,
        ScannerState.success => CaptureButtonState.success,
      };
}

class _CoverCameraPreview extends StatelessWidget {
  const _CoverCameraPreview({required this.controller});

  final CameraController controller;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<CameraValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final orientation =
            value.lockedCaptureOrientation ?? value.deviceOrientation;
        final displaySize = previewDisplaySizeForOrientation(
          previewSize: value.previewSize,
          deviceOrientation: orientation,
        );
        return ClipRect(
          child: SizedBox.expand(
            child: FittedBox(
              fit: BoxFit.cover,
              child: SizedBox(
                width: displaySize.width,
                height: displaySize.height,
                child: CameraPreview(controller),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CleanIconButton extends StatelessWidget {
  const _CleanIconButton({
    required this.icon,
    required this.onTap,
    this.tooltip,
  });

  final IconData icon;
  final VoidCallback onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final button = Material(
      color: Colors.black.withValues(alpha: 0.45),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Icon(
            icon,
            color: Colors.white,
            size: 22,
          ),
        ),
      ),
    );

    if (tooltip == null) return button;
    return Tooltip(message: tooltip!, child: button);
  }
}

class _PageSavedToast extends StatelessWidget {
  const _PageSavedToast({required this.pageNumber});

  final int pageNumber;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
        decoration: BoxDecoration(
          color: ScanColors.green,
          borderRadius: BorderRadius.circular(999),
          boxShadow: [
            BoxShadow(
              color: ScanColors.green.withValues(alpha: 0.40),
              blurRadius: 20,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.check_circle_rounded, size: 18, color: Colors.white),
            const SizedBox(width: 8),
            Text(
              'Page $pageNumber saved',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AutoManualToggle extends StatelessWidget {
  const _AutoManualToggle({
    required this.isAuto,
    required this.onChanged,
  });

  final bool isAuto;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 38,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: const Color(0xFF242B35),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildSegment(
            label: 'Manual',
            active: !isAuto,
            onTap: () => onChanged(false),
          ),
          _buildSegment(
            label: 'Auto capture',
            active: isAuto,
            onTap: () => onChanged(true),
          ),
        ],
      ),
    );
  }

  Widget _buildSegment({
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        decoration: BoxDecoration(
          color: active ? ScanColors.accent : Colors.transparent,
          borderRadius: BorderRadius.circular(17),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: Colors.white,
            fontSize: 12,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

class _CroppingScrim extends StatelessWidget {
  const _CroppingScrim();

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: IgnorePointer(
        child: ColoredBox(
          color: Colors.black.withValues(alpha: 0.55),
          child: const Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                InoLoader(size: 36, color: ScanColors.accent),
                SizedBox(height: 14),
                Text(
                  'Saving color scan…',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BuildingPdfScrim extends StatelessWidget {
  const _BuildingPdfScrim();

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: IgnorePointer(
        child: ColoredBox(
          color: Colors.black.withValues(alpha: 0.75),
          child: const Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                InoLoader(size: 40, color: ScanColors.accent),
                SizedBox(height: 16),
                Text(
                  'Assembling High-Quality PDF…',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

@visibleForTesting
class ScannerStatusPill extends StatelessWidget {
  const ScannerStatusPill({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: ScanColors.accent.withValues(alpha: 0.4),
          width: 1,
        ),
      ),
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 140),
        switchInCurve: Curves.easeOut,
        // Render strictly the current child — never stack outgoing and incoming
        // labels simultaneously, eliminating ghosted/overlapping status text.
        layoutBuilder: (currentChild, previousChildren) =>
            currentChild ?? const SizedBox.shrink(),
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: child,
        ),
        child: Text(
          message,
          key: ValueKey(message),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.w500,
            letterSpacing: 0.2,
          ),
        ),
      ),
    );
  }
}

class _CenterStatus extends StatelessWidget {
  const _CenterStatus({
    required this.icon,
    required this.title,
    this.spinner = false,
  });

  final IconData icon;
  final String title;
  final bool spinner;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (spinner)
            const InoLoader(size: 36, color: ScanColors.accent)
          else
            Icon(icon, size: 48, color: Colors.white54),
          const SizedBox(height: 16),
          Text(
            title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusView extends StatelessWidget {
  const _StatusView({
    required this.icon,
    required this.title,
    required this.message,
    required this.primaryLabel,
    required this.onPrimary,
  });

  final IconData icon;
  final String title;
  final String message;
  final String primaryLabel;
  final VoidCallback onPrimary;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: Colors.white70),
            const SizedBox(height: 20),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 14,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 24),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: ScanColors.accent,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: onPrimary,
              child: Text(primaryLabel, style: const TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }
}
