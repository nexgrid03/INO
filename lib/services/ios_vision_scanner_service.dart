import 'dart:ui' show Offset, Size;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform, visibleForTesting;
import 'package:flutter/services.dart'
    show DeviceOrientation, MethodChannel, MissingPluginException;

import '../models/document_frame_reading.dart';

/// One frame detection reading from the native iOS Vision engine
/// (`VNDetectDocumentSegmentationRequest`).
class IosVisionFrameResult {
  const IosVisionFrameResult({
    required this.corners,
    required this.confidence,
    required this.sharpness,
    required this.brightness,
    required this.source,
  });

  /// Four corners ordered TL, TR, BR, BL in normalized upright preview space (0..1).
  final List<Offset> corners;

  /// Vision detection confidence (0..1).
  final double confidence;

  /// Laplacian variance sharpness score of the frame (higher = sharper).
  final double sharpness;

  /// Mean luminance (0..255) for exposure/lighting checks.
  final double brightness;

  /// Detection source: `'segmentation'` or `'rectangle'`.
  final String source;
}

/// Output of native iOS still-photo document segmentation + CoreImage
/// perspective correction (`CIPerspectiveCorrection`).
class IosProcessedCapture {
  const IosProcessedCapture({
    required this.path,
    required this.cropped,
    required this.width,
    required this.height,
  });

  final String path;
  final bool cropped;
  final int width;
  final int height;
}

/// Native iOS Vision document detection & GPU perspective-crop bridge.
///
/// Channel: `ino/vision_document_scanner` (implemented in `ios/Runner/AppDelegate.swift`).
///
/// Uses Apple's iOS 15+ ML document segmentation (`VNDetectDocumentSegmentationRequest`)
/// for live frame detection (plus Laplacian blur + exposure metrics) and full-res
/// still perspective correction (`CIPerspectiveCorrection`).
class IosVisionScannerService {
  IosVisionScannerService._({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(_channelName);

  @visibleForTesting
  factory IosVisionScannerService.forTesting(MethodChannel channel) =>
      IosVisionScannerService._(channel: channel);

  static const String _channelName = 'ino/vision_document_scanner';
  static final IosVisionScannerService instance = IosVisionScannerService._();

  final MethodChannel _channel;
  bool _inFlight = false;
  bool _channelUnavailable = false;

  static bool get isIosPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  bool get isAvailable => isIosPlatform && !_channelUnavailable;

  static int _displayRotationDegrees(DeviceOrientation orientation) {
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

  /// Computes the clockwise rotation (0, 90, 180, 270) required to bring an iOS
  /// [CameraImage] buffer into the active upright display orientation.
  ///
  /// On iOS `camera_avfoundation`, `AVCaptureConnection.videoOrientation`
  /// usually delivers BGRA buffers already matching the UI orientation (portrait
  /// `height > width` in portrait; landscape `width > height` in landscape).
  /// Never double-rotate an already-aligned buffer; only apply relative sensor
  /// rotation when the raw buffer orientation disagrees with [deviceOrientation].
  static int computeFrameRotation({
    required int width,
    required int height,
    required int sensorOrientation,
    DeviceOrientation deviceOrientation = DeviceOrientation.portraitUp,
    bool isFrontCamera = false,
  }) {
    final bool isPortraitDisplay =
        deviceOrientation == DeviceOrientation.portraitUp ||
        deviceOrientation == DeviceOrientation.portraitDown;
    final bool isPortraitBuffer = height > width;
    final bool isLandscapeBuffer = width > height;

    // Buffer already matches display orientation -> no extra rotation.
    if (isPortraitDisplay && isPortraitBuffer) return 0;
    if (!isPortraitDisplay && isLandscapeBuffer) return 0;

    final normalizedSensor = ((sensorOrientation % 360) + 360) % 360;
    final displayDeg = _displayRotationDegrees(deviceOrientation);
    final relative = isFrontCamera
        ? (normalizedSensor + displayDeg) % 360
        : ((normalizedSensor - displayDeg) % 360 + 360) % 360;
    if (relative == 90 || relative == 270) {
      return relative;
    }
    return 0;
  }

  /// Runs native `VNDetectDocumentSegmentationRequest` on a live BGRA camera
  /// frame and returns a cross-platform [DocumentFrameReading] preserving
  /// explicit `skippedBusy`, `empty`, `detected`, and `unavailable` states.
  Future<DocumentFrameReading> detectFrameReading(
    CameraImage image, {
    required int sensorOrientation,
    DeviceOrientation deviceOrientation = DeviceOrientation.portraitUp,
    bool isFrontCamera = false,
  }) async {
    if (_channelUnavailable) {
      return const DocumentFrameReading.unavailable(
        source: DocumentDetectionSource.iosVisionSegmentation,
      );
    }
    if (_inFlight) {
      return const DocumentFrameReading.skippedBusy(
        source: DocumentDetectionSource.iosVisionSegmentation,
      );
    }
    if (image.planes.isEmpty ||
        image.format.group != ImageFormatGroup.bgra8888) {
      return const DocumentFrameReading.empty(
        source: DocumentDetectionSource.iosVisionSegmentation,
      );
    }

    final plane = image.planes.first;
    final rotation = computeFrameRotation(
      width: image.width,
      height: image.height,
      sensorOrientation: sensorOrientation,
      deviceOrientation: deviceOrientation,
      isFrontCamera: isFrontCamera,
    );
    final swapped = rotation == 90 || rotation == 270;
    final fallbackFrameSize = Size(
      (swapped ? image.height : image.width).toDouble(),
      (swapped ? image.width : image.height).toDouble(),
    );

    _inFlight = true;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'detectFrame',
        <String, dynamic>{
          'bytes': plane.bytes,
          'width': image.width,
          'height': image.height,
          'bytesPerRow': plane.bytesPerRow,
          'rotation': rotation,
        },
      );
      return parseFrameReading(
        raw,
        fallbackFrameSize: fallbackFrameSize,
        appliedRotationDegrees: rotation,
      );
    } on MissingPluginException {
      _channelUnavailable = true;
      return const DocumentFrameReading.unavailable(
        source: DocumentDetectionSource.iosVisionSegmentation,
      );
    } catch (_) {
      return DocumentFrameReading.empty(
        source: DocumentDetectionSource.iosVisionSegmentation,
        frameSize: fallbackFrameSize,
        appliedRotationDegrees: rotation,
      );
    } finally {
      _inFlight = false;
    }
  }

  /// Legacy convenience wrapper returning [IosVisionFrameResult] or `null`.
  Future<IosVisionFrameResult?> detectFrame(
    CameraImage image, {
    required int sensorOrientation,
    DeviceOrientation deviceOrientation = DeviceOrientation.portraitUp,
    bool isFrontCamera = false,
  }) async {
    final reading = await detectFrameReading(
      image,
      sensorOrientation: sensorOrientation,
      deviceOrientation: deviceOrientation,
      isFrontCamera: isFrontCamera,
    );
    if (!reading.hasValidCornerCount) return null;
    return IosVisionFrameResult(
      corners: reading.corners!,
      confidence: reading.confidence ?? 0.0,
      sharpness: reading.sharpness ?? 100.0,
      brightness: reading.brightness ?? 128.0,
      source: reading.source == DocumentDetectionSource.iosVisionRectangle
          ? 'rectangle'
          : 'segmentation',
    );
  }

  /// Runs native `VNDetectDocumentSegmentationRequest` + GPU `CIPerspectiveCorrection`
  /// directly on the captured full-resolution still JPEG at [capturePath].
  Future<IosProcessedCapture?> processCapture({
    required String capturePath,
    List<Offset>? fallbackCorners,
    int maxDimension = 2400,
  }) async {
    if (_channelUnavailable) return null;
    try {
      final args = <String, dynamic>{
        'path': capturePath,
        'maxDimension': maxDimension,
      };
      if (fallbackCorners != null && fallbackCorners.length == 4) {
        args['fallbackCorners'] = <double>[
          for (final c in fallbackCorners) ...[c.dx, c.dy],
        ];
      }
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'processCapture',
        args,
      );
      if (raw == null) return null;
      final outPath = raw['path'] as String?;
      if (outPath == null || outPath.isEmpty) return null;
      return IosProcessedCapture(
        path: outPath,
        cropped: raw['cropped'] == true,
        width: (raw['width'] as num?)?.toInt() ?? 0,
        height: (raw['height'] as num?)?.toInt() ?? 0,
      );
    } on MissingPluginException {
      _channelUnavailable = true;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Parses the native `detectFrame` channel map into [DocumentFrameReading].
  @visibleForTesting
  static DocumentFrameReading parseFrameReading(
    Map<String, dynamic>? raw, {
    Size? fallbackFrameSize,
    int appliedRotationDegrees = 0,
  }) {
    if (raw == null) {
      return DocumentFrameReading.empty(
        source: DocumentDetectionSource.iosVisionSegmentation,
        frameSize: fallbackFrameSize,
        appliedRotationDegrees: appliedRotationDegrees,
      );
    }

    double? numVal(String k) {
      final v = raw[k];
      return v is num ? v.toDouble() : null;
    }

    final statusStr = raw['status'] as String?;
    final rawSource = (raw['source'] as String?) ?? 'segmentation';
    final source = rawSource == 'rectangle'
        ? DocumentDetectionSource.iosVisionRectangle
        : DocumentDetectionSource.iosVisionSegmentation;

    if (statusStr == 'skipped') {
      return DocumentFrameReading.skippedBusy(source: source);
    }

    final fw = numVal('frameWidth');
    final fh = numVal('frameHeight');
    final frameSize = (fw != null && fh != null && fw > 0 && fh > 0)
        ? Size(fw, fh)
        : fallbackFrameSize;
    final rot = (raw['rotation'] as num?)?.toInt() ?? appliedRotationDegrees;
    final sharpness = numVal('sharpness');
    final brightness = numVal('brightness');

    if (statusStr == 'empty') {
      return DocumentFrameReading.empty(
        source: source,
        frameSize: frameSize,
        appliedRotationDegrees: rot,
        sharpness: sharpness,
        brightness: brightness,
      );
    }

    final parsed = parseFrameResult(raw);
    if (parsed == null) {
      return DocumentFrameReading.empty(
        source: source,
        frameSize: frameSize,
        appliedRotationDegrees: rot,
        sharpness: sharpness,
        brightness: brightness,
      );
    }

    return DocumentFrameReading.detected(
      corners: parsed.corners,
      source: source,
      frameSize: frameSize,
      appliedRotationDegrees: rot,
      sharpness: sharpness,
      brightness: brightness,
      confidence: numVal('confidence'),
    );
  }

  @visibleForTesting
  static IosVisionFrameResult? parseFrameResult(Map<String, dynamic>? raw) {
    if (raw == null) return null;
    double? numVal(String k) {
      final v = raw[k];
      return v is num ? v.toDouble() : null;
    }

    final tlx = numVal('topLeftX');
    final tly = numVal('topLeftY');
    final trx = numVal('topRightX');
    final tryy = numVal('topRightY');
    final brx = numVal('bottomRightX');
    final bry = numVal('bottomRightY');
    final blx = numVal('bottomLeftX');
    final bly = numVal('bottomLeftY');

    if (tlx == null ||
        tly == null ||
        trx == null ||
        tryy == null ||
        brx == null ||
        bry == null ||
        blx == null ||
        bly == null) {
      return null;
    }

    return IosVisionFrameResult(
      corners: [
        Offset(tlx.clamp(0.0, 1.0), tly.clamp(0.0, 1.0)),
        Offset(trx.clamp(0.0, 1.0), tryy.clamp(0.0, 1.0)),
        Offset(brx.clamp(0.0, 1.0), bry.clamp(0.0, 1.0)),
        Offset(blx.clamp(0.0, 1.0), bly.clamp(0.0, 1.0)),
      ],
      confidence: (numVal('confidence') ?? 0.0).clamp(0.0, 1.0),
      sharpness: numVal('sharpness') ?? 100.0,
      brightness: numVal('brightness') ?? 128.0,
      source: (raw['source'] as String?) ?? 'segmentation',
    );
  }
}
