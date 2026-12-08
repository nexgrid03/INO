import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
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

  /// Canonical Android longest-side capture & PDF direct-embed limit (`2000 px`),
  /// aligned with [_processAndroid] and [kMaxCaptureDimension].
  static const int kAndroidMaxCaptureDimension = kMaxCaptureDimension;

  static const int _kJpegQuality = 92;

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

    // Android fast path: ONE engine-native, EXIF-upright, downscaled decode
    // (capped to kMaxCaptureDimension = 2000px) shared by still re-detection
    // and projective homography warp (JPEG quality 92). Preserves PDF
    // direct-embed and upload fast-skip optimisations while avoiding repeated
    // pure-Dart decodes on white/light backgrounds.
    if (_isAndroid) {
      try {
        final fast = await _processAndroid(
          capturePath: capturePath,
          liveOutline: liveOutline,
        );
        if (fast != null) {
          sw.stop();
          developer.log(
            '[perf.capture] stage=process branch=android_${fast.branch} hadLiveOutline=$hadLiveOutline ms=${sw.elapsedMilliseconds}',
            name: 'perf.capture',
          );
          return fast.path;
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
    String capturePath, {
    Future<List<Offset>?> Function()? localDetect,
    NativeStillDetector? nativeDetect,
    Duration nativeTimeout = const Duration(milliseconds: 1800),
  }) async {
    for (final sensitivity in const [
      DetectionSensitivity.balanced,
      DetectionSensitivity.lenient,
    ]) {
      try {
        final Future<List<Offset>?> future = () async {
          return nativeStillDetectorOverride != null
              ? await nativeStillDetectorOverride!(capturePath, sensitivity)
              : (nativeDetect != null
                  ? await nativeDetect(capturePath, sensitivity)
                  : await _detectStillNative(capturePath, sensitivity));
        }();
        final pts = await future.timeout(
          nativeTimeout,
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
      final Future<List<Offset>?> fallbackFuture = () async {
        return localDetect != null
            ? await localDetect()
            : await LiveDocumentDetector.detectInImageFile(capturePath);
      }();
      final fallbackPts = await fallbackFuture.timeout(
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

  /// Android single-decode capture pipeline (2000px max / JPEG quality 92).
  /// Returns null only if the engine codec could not decode the capture, so
  /// the caller can fall back safely to the generic path.
  static Future<({String path, String branch})?> _processAndroid({
    required String capturePath,
    List<Offset>? liveOutline,
  }) async {
    final decoded = await decodeUprightRgba(
      capturePath,
      maxDimension: kMaxCaptureDimension,
    );
    if (decoded == null) return null;

    // Extract a <= 720px upright luma frame from the ALREADY-decoded RGBA so
    // native OpenCV runs directly in memory (~20ms) instead of re-decoding the
    // full-res JPEG file from disk twice in Kotlin (~700–1500ms). Skip native
    // luma detection safely when downscaled dimensions fall below 16px so
    // extreme-aspect or tiny images proceed cleanly to Dart fallback detection.
    final lumaFrame = extractDownscaledLuma(
      decoded.rgba,
      decoded.width,
      decoded.height,
      maxLongSide: 720,
    );
    final still = await detectStillCorners(
      capturePath,
      nativeTimeout: const Duration(milliseconds: 600),
      nativeDetect: lumaFrame == null
          ? (_, _) async => null
          : (_, sensitivity) => _detectStillLumaNative(
              lumaFrame.y,
              lumaFrame.width,
              lumaFrame.height,
              sensitivity,
            ),
      localDetect: () async => LiveDocumentDetector.detectInRgba(
        decoded.rgba,
        decoded.width,
        decoded.height,
      ),
    );
    final List<Offset>? corners;
    final String branch;
    if (_toDocumentCorners(still.corners) != null) {
      corners = DocumentDetectionTracker.orderClockwise(still.corners!);
      branch = 'still_${still.source}_crop';
    } else if (_toDocumentCorners(liveOutline) != null) {
      corners = DocumentDetectionTracker.orderClockwise([
        for (final p in liveOutline!)
          Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0)),
      ]);
      branch = 'live_fallback_crop';
    } else {
      corners = null;
      branch = 'upright_fallback';
    }

    // If no valid boundary exists and the capture is already an upright JPEG
    // within kMaxCaptureDimension, reuse it directly without re-encoding.
    if (corners == null) {
      final ext = DocumentFileService.extensionOf(capturePath);
      if (ext == 'jpg' || ext == 'jpeg') {
        final header =
            await DocumentFileService.inspectJpegHeader(File(capturePath));
        if (header != null &&
            header.orientation == 1 &&
            header.width > 0 &&
            header.height > 0 &&
            math.max(header.width, header.height) <= kMaxCaptureDimension) {
          return (path: capturePath, branch: branch);
        }
      }
    }

    final outPath =
        '${File(capturePath).parent.path}/ino_scan_${DateTime.now().microsecondsSinceEpoch}.jpg';
    final flat = corners == null
        ? null
        : <double>[for (final c in corners) ...[c.dx, c.dy]];
    final pixels = TransferableTypedData.fromList([decoded.rgba]);
    final width = decoded.width;
    final height = decoded.height;
    final ok = await Isolate.run(
      () => _warpAndEncodeSync(
        pixels,
        width,
        height,
        flat,
        outPath,
        kMaxCaptureDimension,
      ),
    );
    if (!ok) return null;
    return (path: outPath, branch: branch);
  }

  /// Minimum downscaled dimension required by the native OpenCV still detector.
  static const int _kMinNativeLumaDimension = 16;

  /// Downscales an already-decoded upright RGBA8888 buffer into a compact
  /// single-plane luma buffer (`<= maxLongSide`) for fast in-memory OpenCV
  /// still detection without re-decoding the JPEG file on disk.
  ///
  /// Returns `null` when the source buffer is invalid or when the strided
  /// downscaled dimensions fall below [_kMinNativeLumaDimension] (16px), so
  /// extreme-aspect or tiny images never read past [rgba] and safely skip
  /// native luma detection in favour of Dart fallback detection.
  @visibleForTesting
  static ({Uint8List y, int width, int height})? extractDownscaledLuma(
    Uint8List rgba,
    int w,
    int h, {
    int maxLongSide = 720,
  }) {
    if (w <= 0 || h <= 0 || maxLongSide <= 0 || rgba.length < w * h * 4) {
      return null;
    }
    final longSide = math.max(w, h);
    final step = longSide > maxLongSide
        ? math.max(2, (longSide / maxLongSide).ceil())
        : 1;
    final dw = w ~/ step;
    final dh = h ~/ step;
    if (dw < _kMinNativeLumaDimension || dh < _kMinNativeLumaDimension) {
      return null;
    }
    final y = Uint8List(dw * dh);
    final w4 = w * 4;
    for (int dy = 0; dy < dh; dy++) {
      final srcRow = dy * step * w4;
      final dstRow = dy * dw;
      for (int dx = 0; dx < dw; dx++) {
        final i = srcRow + dx * step * 4;
        y[dstRow + dx] = (rgba[i] * 77 + rgba[i + 1] * 150 + rgba[i + 2] * 29) >> 8;
      }
    }
    return (y: y, width: dw, height: dh);
  }

  static Future<List<Offset>?> _detectStillLumaNative(
    Uint8List yBytes,
    int width,
    int height,
    DetectionSensitivity sensitivity,
  ) async {
    final detected = await _detector.detect(
      ScanInput.yuvFrame(
        width: width,
        height: height,
        rotation: 0,
        yBytes: yBytes,
        uBytes: Uint8List(0),
        vBytes: Uint8List(0),
        yRowStride: width,
        uvRowStride: 0,
        uvPixelStride: 1,
      ),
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

  /// Decodes [path] with the engine's native codec (EXIF orientation applied),
  /// downscaled so the long side is at most [maxDimension], and returns the
  /// pixels as tightly packed RGBA8888 off the UI thread.
  @visibleForTesting
  static Future<({Uint8List rgba, int width, int height})?> decodeUprightRgba(
    String path, {
    required int maxDimension,
  }) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      final bytes = await File(path).readAsBytes();
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      codec = await ui.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: (int w, int h) {
          if (math.max(w, h) <= maxDimension) return ui.TargetImageSize();
          return w >= h
              ? ui.TargetImageSize(width: maxDimension)
              : ui.TargetImageSize(height: maxDimension);
        },
      );
      image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return null;
      return (
        rgba: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        width: image.width,
        height: image.height,
      );
    } catch (_) {
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  /// Background-isolate step: projective (homography) warp of the [corners]
  /// quad out of the RGBA source, or the whole frame when [corners] is null,
  /// then JPEG encode at quality [_kJpegQuality] (`92`) to [outPath].
  static Future<bool> _warpAndEncodeSync(
    TransferableTypedData pixels,
    int w,
    int h,
    List<double>? corners,
    String outPath,
    int maxDimension,
  ) async {
    try {
      final src = pixels.materialize().asUint8List();
      final img.Image out;
      if (corners == null) {
        out = img.Image.fromBytes(
          width: w,
          height: h,
          bytes: src.buffer,
          numChannels: 4,
        ).convert(numChannels: 3);
      } else {
        out = _homographyWarp(src, w, h, corners, maxDimension);
      }
      await File(outPath).writeAsBytes(
        img.encodeJpg(out, quality: _kJpegQuality),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Inverse-maps every output pixel through the unit-square->quad homography
  /// and samples the RGBA source bilinearly so tilted page text stays evenly
  /// spaced and rectified without affine shear.
  static img.Image _homographyWarp(
    Uint8List src,
    int w,
    int h,
    List<double> c,
    int maxDimension,
  ) {
    final x0 = c[0] * (w - 1), y0 = c[1] * (h - 1); // TL
    final x1 = c[2] * (w - 1), y1 = c[3] * (h - 1); // TR
    final x2 = c[4] * (w - 1), y2 = c[5] * (h - 1); // BR
    final x3 = c[6] * (w - 1), y3 = c[7] * (h - 1); // BL

    double dist(double ax, double ay, double bx, double by) =>
        math.sqrt((ax - bx) * (ax - bx) + (ay - by) * (ay - by));
    var outW = ((dist(x0, y0, x1, y1) + dist(x3, y3, x2, y2)) / 2).round();
    var outH = ((dist(x0, y0, x3, y3) + dist(x1, y1, x2, y2)) / 2).round();
    final longSide = math.max(outW, outH);
    if (longSide > maxDimension) {
      final s = maxDimension / longSide;
      outW = (outW * s).round();
      outH = (outH * s).round();
    }
    outW = outW.clamp(16, maxDimension);
    outH = outH.clamp(16, maxDimension);

    // Heckbert's square-to-quad: x = (a u + b v + c) / (g u + h v + 1).
    final sx = x0 - x1 + x2 - x3;
    final sy = y0 - y1 + y2 - y3;
    double a, b, d, e, g, hh;
    if (sx.abs() < 1e-9 && sy.abs() < 1e-9) {
      a = x1 - x0;
      b = x3 - x0;
      d = y1 - y0;
      e = y3 - y0;
      g = 0;
      hh = 0;
    } else {
      final dx1 = x1 - x2, dx2 = x3 - x2, dy1 = y1 - y2, dy2 = y3 - y2;
      final den = dx1 * dy2 - dx2 * dy1;
      if (den.abs() < 1e-9) {
        a = x1 - x0;
        b = x3 - x0;
        d = y1 - y0;
        e = y3 - y0;
        g = 0;
        hh = 0;
      } else {
        g = (sx * dy2 - dx2 * sy) / den;
        hh = (dx1 * sy - sx * dy1) / den;
        a = x1 - x0 + g * x1;
        b = x3 - x0 + hh * x3;
        d = y1 - y0 + g * y1;
        e = y3 - y0 + hh * y3;
      }
    }

    final out = Uint8List(outW * outH * 3);
    final maxX = w - 1, maxY = h - 1;
    final du = outW > 1 ? 1.0 / (outW - 1) : 0.0;
    final dv = outH > 1 ? 1.0 / (outH - 1) : 0.0;
    var o = 0;
    for (var py = 0; py < outH; py++) {
      final v = py * dv;
      final bx = b * v + x0, by = e * v + y0, bz = hh * v + 1.0;
      for (var px = 0; px < outW; px++) {
        final u = px * du;
        final z = g * u + bz;
        var fx = z.abs() < 1e-9 ? x0 : (a * u + bx) / z;
        var fy = z.abs() < 1e-9 ? y0 : (d * u + by) / z;
        if (!fx.isFinite || fx < 0) fx = 0;
        if (!fy.isFinite || fy < 0) fy = 0;
        if (fx > maxX) fx = maxX.toDouble();
        if (fy > maxY) fy = maxY.toDouble();
        final ix = fx.toInt(), iy = fy.toInt();
        final ix1 = ix < maxX ? ix + 1 : ix;
        final iy1 = iy < maxY ? iy + 1 : iy;
        final tx = fx - ix, ty = fy - iy;
        final i00 = (iy * w + ix) * 4, i10 = (iy * w + ix1) * 4;
        final i01 = (iy1 * w + ix) * 4, i11 = (iy1 * w + ix1) * 4;
        for (var ch = 0; ch < 3; ch++) {
          final top = src[i00 + ch] + (src[i10 + ch] - src[i00 + ch]) * tx;
          final bot = src[i01 + ch] + (src[i11 + ch] - src[i01 + ch]) * tx;
          out[o++] = (top + (bot - top) * ty).round();
        }
      }
    }
    return img.Image.fromBytes(
      width: outW,
      height: outH,
      bytes: out.buffer,
      numChannels: 3,
    );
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
