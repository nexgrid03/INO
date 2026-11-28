import 'dart:ui' show Offset, Size;

import 'package:flutter/foundation.dart' show immutable;

/// Outcome status of a single live camera frame evaluated by a platform
/// document detector (iOS Vision or Android OpenCV / local fallback).
enum DocumentFrameStatus {
  /// A candidate four-corner document quadrilateral was found in this frame.
  detected,

  /// The frame was genuinely analyzed and contained no document.
  empty,

  /// The frame was skipped because the native engine was still processing a
  /// previous frame. MUST NOT be treated as an empty/missed detection.
  skippedBusy,

  /// The detection engine is unavailable or failed on this platform/session.
  /// MUST NOT be interpreted as proof that no document exists.
  unavailable,
}

/// Identifies the concrete detection engine that produced a [DocumentFrameReading].
enum DocumentDetectionSource {
  /// Native iOS 15+ Apple Vision `VNDetectDocumentSegmentationRequest`.
  iosVisionSegmentation,

  /// Native iOS pre-15 compatibility `VNDetectRectanglesRequest`.
  iosVisionRectangle,

  /// Native Android OpenCV contour detector (`document_scan` plugin).
  androidNativeOpenCv,

  /// Pure-Dart local multi-strategy fallback (`LiveDocumentDetector`).
  localFallback,

  /// No active source (e.g. reset / idle).
  none,
}

/// Immutable cross-platform frame-reading contract shared by Android and iOS
/// live document detectors.
///
/// All [corners] are normalized `0..1` in upright display coordinates
/// `(TL, TR, BR, BL)` corresponding to the analyzed frame of size [frameSize]
/// after applying [appliedRotationDegrees].
///
/// [confidence], [sharpness], and [brightness] are nullable so engines only
/// populate metrics they genuinely measure — never invented placeholders.
@immutable
class DocumentFrameReading {
  const DocumentFrameReading({
    required this.status,
    required this.source,
    this.corners,
    this.frameSize,
    this.appliedRotationDegrees = 0,
    this.sharpness,
    this.brightness,
    this.confidence,
  });

  /// Constructs a detected-document frame reading.
  factory DocumentFrameReading.detected({
    required List<Offset> corners,
    required DocumentDetectionSource source,
    Size? frameSize,
    int appliedRotationDegrees = 0,
    double? sharpness,
    double? brightness,
    double? confidence,
  }) {
    return DocumentFrameReading(
      status: DocumentFrameStatus.detected,
      source: source,
      corners: List<Offset>.unmodifiable(corners),
      frameSize: frameSize,
      appliedRotationDegrees: ((appliedRotationDegrees % 360) + 360) % 360,
      sharpness: sharpness,
      brightness: brightness,
      confidence: confidence?.clamp(0.0, 1.0),
    );
  }

  /// Constructs a genuine empty-frame reading (frame analyzed, no document found).
  const DocumentFrameReading.empty({
    required this.source,
    this.frameSize,
    this.appliedRotationDegrees = 0,
    this.sharpness,
    this.brightness,
  })  : status = DocumentFrameStatus.empty,
        corners = null,
        confidence = null;

  /// Constructs a backpressure skip reading (engine busy on previous frame).
  const DocumentFrameReading.skippedBusy({
    required this.source,
  })  : status = DocumentFrameStatus.skippedBusy,
        corners = null,
        frameSize = null,
        appliedRotationDegrees = 0,
        sharpness = null,
        brightness = null,
        confidence = null;

  /// Constructs an engine-unavailable / failed reading.
  const DocumentFrameReading.unavailable({
    required this.source,
  })  : status = DocumentFrameStatus.unavailable,
        corners = null,
        frameSize = null,
        appliedRotationDegrees = 0,
        sharpness = null,
        brightness = null,
        confidence = null;

  final DocumentFrameStatus status;
  final DocumentDetectionSource source;

  /// Four normalized `(0..1)` upright corners, or `null` when not detected.
  final List<Offset>? corners;

  /// Upright pixel dimensions of the analyzed frame when known.
  final Size? frameSize;

  /// Clockwise rotation degrees (`0`, `90`, `180`, `270`) applied to bring raw
  /// camera pixels into upright display space.
  final int appliedRotationDegrees;

  /// Native Laplacian variance sharpness metric when measured (higher = sharper).
  final double? sharpness;

  /// Native mean luminance metric (`0..255`) when measured.
  final double? brightness;

  /// Engine confidence (`0..1`) ONLY when the source genuinely provides one.
  /// `null` for engines without a calibrated probability (e.g. Android OpenCV).
  final double? confidence;

  bool get isDetected => status == DocumentFrameStatus.detected;
  bool get isEmpty => status == DocumentFrameStatus.empty;
  bool get isSkippedBusy => status == DocumentFrameStatus.skippedBusy;
  bool get isUnavailable => status == DocumentFrameStatus.unavailable;

  bool get hasValidCornerCount =>
      isDetected && corners != null && corners!.length == 4;
}
