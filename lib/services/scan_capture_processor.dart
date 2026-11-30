import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:document_scan/document_scan.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:image/image.dart' as img;

import 'document_crop_service.dart';
import 'document_detection_tracker.dart';
import 'document_file_service.dart';
import 'ios_vision_scanner_service.dart';
import 'live_document_detector.dart';
import 'native_document_edge_service.dart';

/// Optional test/override signature for native still-image corner detection.
typedef NativeStillDetector = Future<List<Offset>?> Function(
  String capturePath,
  DetectionSensitivity sensitivity,
);

/// Finishes a manual shutter press:
/// 1. Re-detects document corners on the full-resolution EXIF-upright still
///    (eliminating preview-vs-still aspect drift and shutter-lag movement).
/// 2. Falls back to the active live preview outline only if still re-detection
///    yields no valid document quadrilateral.
/// 3. Applies full-color 4-corner perspective correction & cropping (capped to
///    [kAndroidMaxCaptureDimension] on Android, [kMaxCaptureDimension] on iOS),
///    or falls back cleanly to an EXIF-upright color JPEG when no document
///    boundary exists.
///
/// Filters remain strictly a user choice in the scanner UI.
class ScanCaptureProcessor {
  ScanCaptureProcessor._();

  /// Maximum longest-side resolution for captured/cropped scanner outputs.
  /// Matches [ImageEnhancer] (`2000 px`) so downstream PDF embedding and OCR
  /// never waste CPU decoding oversized 12 MP full-sensor camera captures.
  static const int kMaxCaptureDimension = 2000;

  /// Higher longest-side cap for Android captures so dense printed/handwritten
  /// text remains sharp after perspective warp without hitting sensor OOM.
  static const int kAndroidMaxCaptureDimension = 3072;

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static final DocumentDetector _detector = DocumentDetector();
  static const DocumentProcessor _processor = DocumentProcessor();

  /// Injectable hook for deterministic tests verifying still re-detection
  /// priority and fallback behaviour without requiring Android OpenCV runtime.
  @visibleForTesting
  static NativeStillDetector? nativeStillDetectorOverride;

  /// Returns a high-quality color JPEG path for the upright cropped page.
  static Future<String> process({
    required String capturePath,
    List<Offset>? liveOutline,
  }) async {
    final sw = Stopwatch()..start();
    final hadLiveOutline = liveOutline != null && liveOutline.length == 4;

    // iOS native path: run Apple's ML VNDetectDocumentSegmentationRequest +
    // GPU CIPerspectiveCorrection directly on the EXIF-upright full-res capture.
    // This eliminates preview-vs-still aspect drift (16:9 preview vs 4:3 still)
    // and avoids Dart-heap OOM on high-resolution iPhone photos.
    if (IosVisionScannerService.instance.isAvailable) {
      try {
        final nativeResult = await IosVisionScannerService.instance
            .processCapture(
              capturePath: capturePath,
              fallbackCorners: liveOutline,
              maxDimension: kMaxCaptureDimension,
            )
            .timeout(const Duration(seconds: 5), onTimeout: () => null);
        if (nativeResult != null && nativeResult.path.isNotEmpty) {
          sw.stop();
          developer.log(
            '[perf.capture] stage=process branch=ios_native cropped=${nativeResult.cropped} hadLiveOutline=$hadLiveOutline ms=${sw.elapsedMilliseconds}',
            name: 'perf.capture',
          );
          return nativeResult.path;
        }
      } catch (_) {}
    }

    final input = ScanInput.file(capturePath);

    // 1) Re-detect document corners on the full-resolution captured still first
    //    (native OpenCV balanced -> lenient -> multi-strategy Dart detector).
    final stillDetection = await detectStillCorners(capturePath);
    final stillCorners = _toDocumentCorners(stillDetection.corners);
    final liveCorners = _toDocumentCorners(liveOutline);

    final DocumentCorners? chosenCorners = stillCorners ?? liveCorners;
    final List<Offset>? chosenOffsets = stillCorners != null
        ? stillDetection.corners
        : (liveCorners != null ? liveOutline : null);
    final String branchPrefix = stillCorners != null
        ? 'still_${stillDetection.source}'
        : 'live_fallback';

    // 2) Apply full-color perspective correction & cropping.
    final int targetMaxDim =
        _isAndroid ? kAndroidMaxCaptureDimension : kMaxCaptureDimension;
    if (chosenCorners != null && chosenOffsets != null) {
      try {
        final cropped = await _processor
            .crop(
              input,
              chosenCorners,
              filter: ScanFilter.none,
              output: ScanOutputFormat.jpegAt(_isAndroid ? 95 : 92),
              maxDimension: targetMaxDim,
              background: true,
            )
            .timeout(const Duration(seconds: 4), onTimeout: () => null);
        if (cropped != null) {
          final out = await _writeScan(cropped, capturePath);
          sw.stop();
          developer.log(
            '[perf.capture] stage=process branch=${branchPrefix}_crop hadLiveOutline=$hadLiveOutline ms=${sw.elapsedMilliseconds}',
            name: 'perf.capture',
          );
          return out;
        }
      } catch (_) {}

      final rectified = await DocumentCropService.rectify(
        capturePath,
        chosenOffsets,
        maxDimension: targetMaxDim,
        sharpen: _isAndroid,
      );
      if (rectified != null) {
        sw.stop();
        developer.log(
          '[perf.capture] stage=process branch=${branchPrefix}_rectify hadLiveOutline=$hadLiveOutline ms=${sw.elapsedMilliseconds}',
          name: 'perf.capture',
        );
        return rectified;
      }
    }

    // 3) No valid document boundary — bake EXIF & cap resolution so preview,
    //    PDF and OCR never decode an uncapped full-sensor capture.
    final out = await uprightJpeg(
      capturePath,
      maxDimension: targetMaxDim,
      sharpen: _isAndroid,
    );
    sw.stop();
    developer.log(
      '[perf.capture] stage=process branch=upright_fallback hadLiveOutline=$hadLiveOutline ms=${sw.elapsedMilliseconds}',
      name: 'perf.capture',
    );
    return out;
  }

  /// Detects validated upright 4-corner document bounds directly on the
  /// full-resolution captured still at [capturePath].
  ///
  /// Tries native OpenCV (`balanced`, then `lenient`) first, then falls back
  /// to [LiveDocumentDetector.detectInImageFile] which handles large notebook
  /// pages, curved bindings, white-on-light contrast, and shadows.
  @visibleForTesting
  static Future<({List<Offset>? corners, String source})> detectStillCorners(
    String capturePath,
  ) async {
    for (final sensitivity in const [
      DetectionSensitivity.balanced,
      DetectionSensitivity.lenient,
    ]) {
      try {
        final pts = await _detectStillNative(capturePath, sensitivity).timeout(
          const Duration(milliseconds: 1800),
          onTimeout: () => null,
        );
        if (pts != null &&
            pts.length == 4 &&
            DocumentDetectionTracker.isValidDocumentQuad(pts) &&
            (!_isAndroid || !NativeDocumentEdgeService.isBorderSurface(pts))) {
          return (
            corners: DocumentDetectionTracker.orderClockwise(pts),
            source: 'native_${sensitivity.name}',
          );
        }
      } catch (_) {}
    }

    try {
      final fallbackPts = await LiveDocumentDetector.detectInImageFile(
        capturePath,
      ).timeout(
        const Duration(milliseconds: 2500),
        onTimeout: () => null,
      );
      if (fallbackPts != null &&
          fallbackPts.length == 4 &&
          DocumentDetectionTracker.isValidDocumentQuad(fallbackPts)) {
        return (
          corners: DocumentDetectionTracker.orderClockwise(fallbackPts),
          source: 'local',
        );
      }
    } catch (_) {}

    return (corners: null, source: 'none');
  }

  static Future<List<Offset>?> _detectStillNative(
    String capturePath,
    DetectionSensitivity sensitivity,
  ) async {
    final override = nativeStillDetectorOverride;
    if (override != null) {
      return override(capturePath, sensitivity);
    }
    final detected = await _detector.detect(
      ScanInput.file(capturePath),
      sensitivity: sensitivity,
      minimumAspectRatio: 0.14,
    );
    if (detected == null) return null;
    return [
      Offset(detected.topLeft.x, detected.topLeft.y),
      Offset(detected.topRight.x, detected.topRight.y),
      Offset(detected.bottomRight.x, detected.bottomRight.y),
      Offset(detected.bottomLeft.x, detected.bottomLeft.y),
    ];
  }

  static DocumentCorners? _toDocumentCorners(List<Offset>? outline) {
    if (outline == null || outline.length != 4) return null;
    if (!DocumentDetectionTracker.isValidDocumentQuad(outline)) return null;
    final ordered = DocumentDetectionTracker.orderClockwise([
      for (final p in outline)
        Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0)),
    ]);
    final corners = DocumentCorners.fromUnordered([
      (x: ordered[0].dx, y: ordered[0].dy),
      (x: ordered[1].dx, y: ordered[1].dy),
      (x: ordered[2].dx, y: ordered[2].dy),
      (x: ordered[3].dx, y: ordered[3].dy),
    ]);
    if (!corners.isConvex || corners.area < 0.065) return null;
    return corners;
  }

  static Future<String> _writeScan(
    ScannedDocument scan,
    String capturePath,
  ) async {
    final dir = File(capturePath).parent.path;
    final outPath =
        '$dir/ino_scan_${DateTime.now().microsecondsSinceEpoch}.jpg';
    await File(outPath).writeAsBytes(scan.bytes);
    return outPath;
  }

  /// Ensures [path] is EXIF-upright and capped to [maxDimension]
  /// (color JPEG). Skips pure-Dart decode/re-encode when the JPEG header
  /// confirms the image is already upright (`orientation == 1`) and within
  /// [maxDimension].
  static Future<String> uprightJpeg(
    String path, {
    int maxDimension = kMaxCaptureDimension,
    bool sharpen = false,
  }) async {
    final sw = Stopwatch()..start();
    final ext = DocumentFileService.extensionOf(path);
    if (!sharpen && (ext == 'jpg' || ext == 'jpeg')) {
      final header = await DocumentFileService.inspectJpegHeader(File(path));
      if (header != null &&
          header.orientation == 1 &&
          header.width > 0 &&
          header.height > 0 &&
          math.max(header.width, header.height) <= maxDimension) {
        sw.stop();
        developer.log(
          '[perf.capture] stage=upright_jpeg skipped=true reason=already_upright_capped w=${header.width} h=${header.height} ms=${sw.elapsedMilliseconds}',
          name: 'perf.capture',
        );
        return path;
      }
    }

    final result = await Isolate.run(
      () => _uprightJpegSync(path, maxDimension, sharpen),
    );
    sw.stop();
    developer.log(
      '[perf.capture] stage=upright_jpeg skipped=false w=${result.width} h=${result.height} ms=${sw.elapsedMilliseconds}',
      name: 'perf.capture',
    );
    return result.path;
  }

  static Future<({String path, int width, int height})> _uprightJpegSync(
    String path,
    int maxDim,
    bool sharpen,
  ) async {
    try {
      final bytes = await File(path).readAsBytes();
      var decoded = img.decodeImage(bytes);
      if (decoded == null) return (path: path, width: 0, height: 0);
      decoded = img.bakeOrientation(decoded);
      final longest = math.max(decoded.width, decoded.height);
      if (longest > maxDim) {
        decoded = decoded.width >= decoded.height
            ? img.copyResize(
                decoded,
                width: maxDim,
                interpolation: img.Interpolation.cubic,
              )
            : img.copyResize(
                decoded,
                height: maxDim,
                interpolation: img.Interpolation.cubic,
              );
      }
      if (sharpen) {
        decoded = img.convolution(
          decoded,
          filter: const [0, -1, 0, -1, 12, -1, 0, -1, 0],
          div: 8,
        );
      }
      if (decoded.numChannels < 3) {
        decoded = decoded.convert(numChannels: 3);
      }
      final outPath =
          '${File(path).parent.path}/ino_upright_${DateTime.now().microsecondsSinceEpoch}.jpg';
      await File(outPath)
          .writeAsBytes(img.encodeJpg(decoded, quality: sharpen ? 95 : 92));
      return (path: outPath, width: decoded.width, height: decoded.height);
    } catch (_) {
      return (path: path, width: 0, height: 0);
    }
  }
}
