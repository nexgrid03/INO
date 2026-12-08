import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Offset, Size;

import 'package:camera/camera.dart';
import 'package:document_scan/document_scan.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/services.dart' show DeviceOrientation;

import '../models/document_frame_reading.dart';
import 'document_detection_tracker.dart';
import 'ios_vision_scanner_service.dart';

/// Live document borders from native engines (`document_scan` plugin):
/// - Android: OpenCV contour pipeline
/// - iOS: Apple Vision rectangle detection (only if custom Vision channel unavailable)
///
/// Feeds frames from the `camera` stream into [DocumentDetector] and emits
/// cross-platform [DocumentFrameReading]s (plus legacy [NativeEdgeEvent]s) with
/// explicit `detected`, `empty`, `skippedBusy`, and `unavailable` outcomes.
///
/// Does NOT invent confidence values for Android OpenCV (which provides no
/// native probability). Temporal smoothing, confirmation, jump/source
/// revalidation, and stale-corner clearing live in [DocumentDetectionTracker].
class NativeDocumentEdgeService {
  NativeDocumentEdgeService({DocumentDetector? detector})
      : _detector = detector ?? DocumentDetector();

  final DocumentDetector _detector;
  final StreamController<ScanInput> _frames =
      StreamController<ScanInput>.broadcast();

  StreamSubscription<DetectionEvent>? _subscription;

  final StreamController<NativeEdgeEvent> _events =
      StreamController<NativeEdgeEvent>.broadcast();
  final StreamController<DocumentFrameReading> _readings =
      StreamController<DocumentFrameReading>.broadcast();

  bool _running = false;
  bool _nativeFailed = false;
  int _errorStreak = 0;
  Size? _lastUprightFrameSize;
  int _lastAppliedRotation = 0;

  static bool get _isIOS =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  DocumentDetectionSource get _nativeSource => _isIOS
      ? DocumentDetectionSource.iosVisionRectangle
      : DocumentDetectionSource.androidNativeOpenCv;

  /// Corners emitted by this service are always in upright display space (0..1).
  bool get cornersAreUpright => true;

  /// True after repeated native channel failures — caller should use local fallback.
  bool get shouldFallback => _nativeFailed || kIsWeb;

  /// Legacy stream kept for compatibility.
  Stream<NativeEdgeEvent> get events => _events.stream;

  /// Shared cross-platform frame-reading stream preserving busy/skip semantics.
  Stream<DocumentFrameReading> get readings => _readings.stream;

  Future<void> start({
    DetectionSensitivity? sensitivity,
  }) async {
    if (_running || shouldFallback) return;
    _running = true;
    _errorStreak = 0;

    final sense = sensitivity ??
        (_isIOS
            ? DetectionSensitivity.strict
            : DetectionSensitivity.balanced);

    _subscription = _detector
        .detectStream(
          _frames.stream,
          stabilize: null,
          minInterval: Duration(milliseconds: _isIOS ? 50 : 85),
          sensitivity: sense,
          minimumAspectRatio: _isIOS ? 0.30 : 0.12,
        )
        .listen(
          _onEvent,
          onError: (_) {
            _errorStreak++;
            if (_errorStreak >= 3) {
              _nativeFailed = true;
              _emitUnavailable();
            }
          },
        );
  }

  Future<void> stop() async {
    _running = false;
    await _subscription?.cancel();
    _subscription = null;
  }

  /// Kept for lifecycle symmetry; smoothing now lives in [DocumentDetectionTracker].
  void resetStabilizer() {}

  /// Push one camera frame into the native detector (non-blocking).
  void pushFrame(
    CameraImage image, {
    required int sensorOrientation,
    DeviceOrientation deviceOrientation = DeviceOrientation.portraitUp,
    bool isFrontCamera = false,
  }) {
    if (!_running || shouldFallback || _frames.isClosed) return;
    try {
      final rotation = frameRotation(
        image,
        sensorOrientation,
        deviceOrientation: deviceOrientation,
        isFrontCamera: isFrontCamera,
      );
      final swapped = rotation == 90 || rotation == 270;
      _lastAppliedRotation = rotation;
      _lastUprightFrameSize = Size(
        (swapped ? image.height : image.width).toDouble(),
        (swapped ? image.width : image.height).toDouble(),
      );

      final input = _toScanInput(
        image,
        rotation: rotation,
      );
      if (input == null) return;
      if (!_frames.isClosed) {
        _frames.add(input);
      }
    } catch (_) {}
  }

  void _onEvent(DetectionEvent event) {
    switch (event) {
      case DetectionSuccess(:final corners):
        _errorStreak = 0;
        final pts = [
          Offset(corners.topLeft.x, corners.topLeft.y),
          Offset(corners.topRight.x, corners.topRight.y),
          Offset(corners.bottomRight.x, corners.bottomRight.y),
          Offset(corners.bottomLeft.x, corners.bottomLeft.y),
        ];

        final minArea = _isIOS ? 0.22 : 0.065;
        final valid = DocumentDetectionTracker.isValidDocumentQuad(
          pts,
          minArea: minArea,
          maxArea: 0.96,
          minAspectRatio: _isIOS ? 0.30 : 0.34,
          maxAspectRatio: _isIOS ? 3.0 : 2.90,
        );
        if (!valid) {
          _emitEmpty();
          return;
        }

        // On Android, reject uncontained background surfaces/desks/tables/walls
        // flush against camera viewport borders.
        if (!_isIOS && isBorderSurface(pts)) {
          _emitEmpty();
          return;
        }

        // Android OpenCV provides no native probability (DocumentDetector._decode
        // synthesizes a geometric heuristic). Do not pass an invented confidence.
        final double? genuineConfidence = _isIOS ? corners.confidence : null;

        if (!_readings.isClosed) {
          try {
            _readings.add(
              DocumentFrameReading.detected(
                corners: pts,
                source: _nativeSource,
                frameSize: _lastUprightFrameSize,
                appliedRotationDegrees: _lastAppliedRotation,
                confidence: genuineConfidence,
              ),
            );
          } catch (_) {}
        }
        if (!_events.isClosed) {
          try {
            _events.add(NativeEdgeEvent(
              corners: pts,
              confidence: genuineConfidence ?? 0.0,
              present: true,
            ));
          } catch (_) {}
        }
      case DetectionEmpty():
        _errorStreak = 0;
        _emitEmpty();
      case DetectionSkipped():
        // Explicit backpressure skip — MUST NOT be treated as an empty frame.
        if (!_readings.isClosed) {
          try {
            _readings.add(
              DocumentFrameReading.skippedBusy(source: _nativeSource),
            );
          } catch (_) {}
        }
      case DetectionError():
        _errorStreak++;
        if (_errorStreak >= 5) {
          _nativeFailed = true;
          _emitUnavailable();
        }
    }
  }

  void _emitEmpty() {
    if (!_readings.isClosed) {
      try {
        _readings.add(
          DocumentFrameReading.empty(
            source: _nativeSource,
            frameSize: _lastUprightFrameSize,
            appliedRotationDegrees: _lastAppliedRotation,
          ),
        );
      } catch (_) {}
    }
    if (!_events.isClosed) {
      try {
        _events.add(const NativeEdgeEvent(
          corners: null,
          confidence: 0,
          present: false,
        ));
      } catch (_) {}
    }
  }

  void _emitUnavailable() {
    if (!_readings.isClosed) {
      try {
        _readings.add(
          DocumentFrameReading.unavailable(source: _nativeSource),
        );
      } catch (_) {}
    }
    if (!_events.isClosed) {
      try {
        _events.add(const NativeEdgeEvent(
          corners: null,
          confidence: 0,
          present: false,
          failed: true,
        ));
      } catch (_) {}
    }
  }

  /// Returns true if [corners] corresponds to an uncontained background surface
  /// (e.g. a desk, table, or wall) flush against camera viewport borders.
  static bool isBorderSurface(List<Offset> corners, {double margin = 0.025}) {
    if (corners.length != 4) return false;
    int borderSides = 0;
    double minX = 1.0, maxX = 0.0;
    for (final p in corners) {
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
    }
    for (int i = 0; i < 4; i++) {
      final a = corners[i];
      final b = corners[(i + 1) % 4];
      if ((a.dx <= margin && b.dx <= margin) ||
          (a.dx >= 1.0 - margin && b.dx >= 1.0 - margin) ||
          (a.dy <= margin && b.dy <= margin) ||
          (a.dy >= 1.0 - margin && b.dy >= 1.0 - margin)) {
        borderSides++;
      }
    }
    if (borderSides >= 3) return true;
    final area = DocumentDetectionTracker.polygonArea(corners);
    if (borderSides >= 2 && area > 0.86) return true;
    // Full-width horizontal surface spanning left->right camera edges (e.g. a
    // tabletop or wall above a document) without filling vertically.
    if (minX <= 0.015 && maxX >= 0.985 && area < 0.88) return true;
    return false;
  }

  /// Display rotation in degrees (Android `Surface.ROTATION_*` convention)
  /// corresponding to [deviceOrientation].
  static int displayRotationDegrees(DeviceOrientation orientation) {
    switch (orientation) {
      case DeviceOrientation.portraitUp:
        return 0;
      case DeviceOrientation.landscapeLeft:
        return 90;
      case DeviceOrientation.portraitDown:
        return 180;
      case DeviceOrientation.landscapeRight:
        return 270;
    }
  }

  /// Clockwise rotation (0, 90, 180, 270) bringing an Android camera sensor
  /// buffer into the user's current upright display orientation.
  static int computeAndroidFrameRotation({
    required int width,
    required int height,
    required int sensorOrientation,
    DeviceOrientation deviceOrientation = DeviceOrientation.portraitUp,
    bool isFrontCamera = false,
  }) {
    final sensor = ((sensorOrientation % 360) + 360) % 360;
    final display = displayRotationDegrees(deviceOrientation);
    final raw = isFrontCamera
        ? (sensor + display) % 360
        : ((sensor - display) % 360 + 360) % 360;

    final isPortraitDisplay = deviceOrientation == DeviceOrientation.portraitUp ||
        deviceOrientation == DeviceOrientation.portraitDown;
    final isPortraitBuffer = height > width;
    if (isPortraitDisplay && isPortraitBuffer && (raw == 90 || raw == 270)) {
      return 0;
    }
    return raw;
  }

  /// Rotation that brings the camera buffer into upright (preview) space.
  static int frameRotation(
    CameraImage image,
    int sensorOrientation, {
    DeviceOrientation deviceOrientation = DeviceOrientation.portraitUp,
    bool isFrontCamera = false,
  }) {
    if (kIsWeb) return 0;
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return IosVisionScannerService.computeFrameRotation(
        width: image.width,
        height: image.height,
        sensorOrientation: sensorOrientation,
        deviceOrientation: deviceOrientation,
        isFrontCamera: isFrontCamera,
      );
    }
    return computeAndroidFrameRotation(
      width: image.width,
      height: image.height,
      sensorOrientation: sensorOrientation,
      deviceOrientation: deviceOrientation,
      isFrontCamera: isFrontCamera,
    );
  }

  ScanInput? _toScanInput(
    CameraImage image, {
    required int rotation,
  }) {
    if (image.planes.isEmpty) return null;

    if (image.format.group == ImageFormatGroup.bgra8888) {
      final plane = image.planes.first;
      return ScanInput.bgraFrame(
        width: image.width,
        height: image.height,
        rotation: rotation,
        bytes: plane.bytes,
        bytesPerRow: plane.bytesPerRow,
      );
    }

    // YUV420 — detector uses luma only; chroma can be empty placeholders.
    // On high-res Android streams (e.g. ResolutionPreset.veryHigh -> 1080p+),
    // stride-downsample luma so normalized edge detection stays fast & low-RAM
    // while camera.takePicture() captures sharp stills.
    final y = image.planes[0];
    if (!_isIOS && math.max(image.width, image.height) > 1280) {
      final step =
          math.max(2, (math.max(image.width, image.height) / 960).ceil());
      final dw = image.width ~/ step;
      final dh = image.height ~/ step;
      if (dw >= 64 && dh >= 64) {
        final yBytes = y.bytes;
        final rowStride = y.bytesPerRow;
        final pixStride = y.bytesPerPixel ?? 1;
        final down = Uint8List(dw * dh);
        for (int dy = 0; dy < dh; dy++) {
          final srcRow = dy * step * rowStride;
          final dstRow = dy * dw;
          for (int dx = 0; dx < dw; dx++) {
            final idx = srcRow + dx * step * pixStride;
            down[dstRow + dx] = idx < yBytes.length ? yBytes[idx] : 0;
          }
        }
        return ScanInput.yuvFrame(
          width: dw,
          height: dh,
          rotation: rotation,
          yBytes: down,
          uBytes: Uint8List(0),
          vBytes: Uint8List(0),
          yRowStride: dw,
          uvRowStride: 0,
          uvPixelStride: 1,
        );
      }
    }

    final Uint8List uBytes;
    final Uint8List vBytes;
    int uvRowStride = 0;
    int uvPixelStride = 1;
    if (image.planes.length >= 3) {
      uBytes = image.planes[1].bytes;
      vBytes = image.planes[2].bytes;
      uvRowStride = image.planes[1].bytesPerRow;
      uvPixelStride = image.planes[1].bytesPerPixel ?? 1;
    } else if (image.planes.length == 2) {
      uBytes = image.planes[1].bytes;
      vBytes = image.planes[1].bytes;
      uvRowStride = image.planes[1].bytesPerRow;
      uvPixelStride = image.planes[1].bytesPerPixel ?? 2;
    } else {
      uBytes = Uint8List(0);
      vBytes = Uint8List(0);
    }

    return ScanInput.yuvFrame(
      width: image.width,
      height: image.height,
      rotation: rotation,
      yBytes: y.bytes,
      uBytes: uBytes,
      vBytes: vBytes,
      yRowStride: y.bytesPerRow,
      uvRowStride: uvRowStride,
      uvPixelStride: uvPixelStride,
    );
  }

  Future<void> dispose() async {
    await stop();
    await _frames.close();
    await _events.close();
    await _readings.close();
  }
}

class NativeEdgeEvent {
  const NativeEdgeEvent({
    required this.corners,
    required this.confidence,
    required this.present,
    this.failed = false,
  });

  final List<Offset>? corners;
  final double confidence;
  final bool present;
  final bool failed;
}
