import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Offset, Rect;

import 'package:camera/camera.dart';
import 'package:image/image.dart' as img;

import 'document_detection_tracker.dart';

/// One real-time reading of what the camera is looking at.
class DocumentSignal {
  const DocumentSignal(this.confidence, this.steady, {this.bounds, this.corners});

  /// 0..1 - how "document-like" the framed subject is right now.
  final double confidence;

  /// True when the frame is holding still (low frame-to-frame change).
  final bool steady;

  /// Document bounds normalised to the raw camera frame (0..1 sensor space).
  final Rect? bounds;

  /// Four corners TL → TR → BR → BL in the same normalised sensor coordinates.
  final List<Offset>? corners;

  static const DocumentSignal none = DocumentSignal(0, false);
}

/// Multi-strategy live & still document boundary detector.
///
/// Designed as a fast (<2 ms), allocation-free complement to native OpenCV so
/// Android live scanning and full-resolution still re-detection stay rock-solid
/// on difficult real-world scenes where single-threshold or high-Canny OpenCV
/// pipelines fail:
/// - Large/full-frame notebook pages (70%–95% of camera frame)
/// - Handwritten notebook pages & ruled lines (erased via 3×3 grayscale closing)
/// - Curved edges near notebook binding (convex-hull max-area 4-gon fitting)
/// - White paper on white/light backgrounds (adaptive contrast + edge-enclosed)
/// - Shadows across the document & uneven indoor lighting (integral-image local
///   illumination normalization)
/// - Tilted documents, portrait/landscape aspects, and competing rectangles
///
/// Every candidate quad is verified for convexity, solidity, rectangular fit,
/// aspect ratio, frame-border rejection (walls/desks), and real boundary edge
/// support so non-document clutter (tables, clothing, shadows) is rejected.
class LiveDocumentDetector {
  static const int _grid = 80;
  static const int _cellCount = _grid * _grid;

  static const double _regionStart = 0.01;
  static const double _regionEnd = 0.99;

  static const double _minBoundsExtent = 0.14;
  static const double _minAspect = 0.35;
  static const double _maxAspect = 2.85;
  static const double _minArea = 0.065;
  static const double _maxArea = 0.955;
  static const double _maxCornerCosine = 0.62;

  /// Tiny outward pad so the stroke hugs the paper edge without cutting text.
  static const double _quadPad = 0.014;

  /// Minimum connected-blob fraction of the grid.
  static const double _minBlobFill = 0.05;

  /// Maximum connected-blob fraction of the grid (rejects full-viewport wall/desk).
  static const double _maxBlobFill = 0.955;

  // Pre-allocated typed scratch buffers (zero per-frame heap churn).
  Int32List _samples = Int32List(_cellCount);
  Int32List _prev = Int32List(_cellCount);
  final Int32List _smooth = Int32List(_cellCount);
  final Int32List _paperSmooth = Int32List(_cellCount);
  final Int32List _grayTmp = Int32List(_cellCount);
  final Int32List _gradRaw = Int32List(_cellCount);
  final Int32List _gradSmooth = Int32List(_cellCount);
  final Int32List _gradPaper = Int32List(_cellCount);
  final Int32List _chroma = Int32List(_cellCount);
  final Int32List _chromaSmooth = Int32List(_cellCount);
  final Int32List _gradChroma = Int32List(_cellCount);
  final Int32List _uGrid = Int32List(_cellCount);
  final Int32List _vGrid = Int32List(_cellCount);
  final Int32List _uSmooth = Int32List(_cellCount);
  final Int32List _vSmooth = Int32List(_cellCount);
  final Int32List _bgDist = Int32List(_cellCount);
  final Int32List _gradBgDist = Int32List(_cellCount);
  bool _hasChroma = false;
  final Int32List _integral = Int32List((_grid + 1) * (_grid + 1));
  final Uint8List _mask = Uint8List(_cellCount);
  final Uint8List _scratch = Uint8List(_cellCount);
  final Int32List _labels = Int32List(_cellCount);
  final Int32List _queue = Int32List(_cellCount);
  final Int32List _borderLuma = Int32List(_grid * 4);
  final Int32List _coreLuma = Int32List(_cellCount);
  final Int32List _hist = Int32List(256);

  _DocumentShape? _prevShape;
  static const double _lockDeadband = 0.014;

  bool _hasPrev = false;

  void reset() {
    _hasPrev = false;
    _prevShape = null;
  }

  /// Analyzes a live [CameraImage] (YUV420 luma+chroma or BGRA8888) and returns
  /// a [DocumentSignal] with sensor-space corners (`0..1`).
  ///
  /// When [roi] is provided (normalized `0..1` sensor-space rect corresponding
  /// to the visible `BoxFit.cover` preview), the 80×80 sampling grid focuses on
  /// that visible area so off-screen pages, desks, or laptop keyboards outside
  /// the preview cannot contaminate or merge with the framed document.
  DocumentSignal analyze(CameraImage image, {Rect? roi}) {
    if (image.planes.isEmpty) return DocumentSignal.none;
    final plane = image.planes.first;
    final bytes = plane.bytes;
    final int w = image.width;
    final int h = image.height;
    if (w == 0 || h == 0 || bytes.isEmpty) return DocumentSignal.none;

    final int rowStride = plane.bytesPerRow;
    final bool bgra = image.format.group == ImageFormatGroup.bgra8888;
    final int pixStride = bgra
        ? (plane.bytesPerPixel ?? 4)
        : (plane.bytesPerPixel ?? 1);

    final double rLeft =
        (roi != null && roi.width >= 0.20 ? roi.left : _regionStart)
            .clamp(_regionStart, _regionEnd - 0.15);
    final double rRight =
        (roi != null && roi.width >= 0.20 ? roi.right : _regionEnd)
            .clamp(rLeft + 0.15, _regionEnd);
    final double rTop =
        (roi != null && roi.height >= 0.20 ? roi.top : _regionStart)
            .clamp(_regionStart, _regionEnd - 0.15);
    final double rBottom =
        (roi != null && roi.height >= 0.20 ? roi.bottom : _regionEnd)
            .clamp(rTop + 0.15, _regionEnd);

    final int x0 = (w * rLeft).floor();
    final int x1 = (w * rRight).ceil().clamp(x0 + 1, w);
    final int y0 = (h * rTop).floor();
    final int y1 = (h * rBottom).ceil().clamp(y0 + 1, h);
    final int rw = x1 - x0;
    final int rh = y1 - y0;
    if (rw < 8 || rh < 8) return DocumentSignal.none;

    final samples = _samples;
    final chroma = _chroma;
    final bool hasUvPlanes = !bgra &&
        image.planes.length >= 2 &&
        image.planes[1].bytes.isNotEmpty;
    final Uint8List? uBytes = hasUvPlanes ? image.planes[1].bytes : null;
    final Uint8List? vBytes = hasUvPlanes
        ? (image.planes.length >= 3 && image.planes[2].bytes.isNotEmpty
            ? image.planes[2].bytes
            : image.planes[1].bytes)
        : null;
    final int uRowStride = hasUvPlanes ? image.planes[1].bytesPerRow : 0;
    final int uPixStride = hasUvPlanes
        ? (image.planes[1].bytesPerPixel ??
            (image.planes.length == 2 ? 2 : 1))
        : 1;
    final int vRowStride = hasUvPlanes
        ? (image.planes.length >= 3
            ? image.planes[2].bytesPerRow
            : uRowStride)
        : 0;
    final int vPixStride = hasUvPlanes
        ? (image.planes.length >= 3
            ? (image.planes[2].bytesPerPixel ?? 1)
            : uPixStride)
        : 1;
    final int vOffsetInPlane =
        (hasUvPlanes && image.planes.length == 2) ? 1 : 0;

    int sampleLuma(int px, int py) {
      final idx = py * rowStride + px * pixStride;
      if (idx < 0 || idx >= bytes.length) return 0;
      return bgra ? _bgraLuma(bytes, idx) : bytes[idx];
    }

    int maxChromaSeen = 0;
    final int stepX = math.max(1, (rw / (_grid * 2.0)).floor());
    final int stepY = math.max(1, (rh / (_grid * 2.0)).floor());

    for (int gy = 0; gy < _grid; gy++) {
      final int py = (y0 + ((gy + 0.5) * rh / _grid)).floor().clamp(0, h - 1);
      final int py2 = (py + stepY).clamp(0, h - 1);
      for (int gx = 0; gx < _grid; gx++) {
        final int px = (x0 + ((gx + 0.5) * rw / _grid)).floor().clamp(0, w - 1);
        final int px2 = (px + stepX).clamp(0, w - 1);
        final cellIdx = gy * _grid + gx;
        // 2x2 spatial box average prevents single-pixel aliasing on grain/text.
        samples[cellIdx] = (sampleLuma(px, py) +
                sampleLuma(px2, py) +
                sampleLuma(px, py2) +
                sampleLuma(px2, py2)) >>
            2;

        if (uBytes != null && vBytes != null && uRowStride > 0 && vRowStride > 0) {
          final int uIdx = (py >> 1) * uRowStride + (px >> 1) * uPixStride;
          final int vIdx =
              (py >> 1) * vRowStride + (px >> 1) * vPixStride + vOffsetInPlane;
          if (uIdx >= 0 &&
              uIdx < uBytes.length &&
              vIdx >= 0 &&
              vIdx < vBytes.length) {
            final int uVal = uBytes[uIdx];
            final int vVal = vBytes[vIdx];
            _uGrid[cellIdx] = uVal;
            _vGrid[cellIdx] = vVal;
            final int c = (uVal - 128).abs() + (vVal - 128).abs();
            chroma[cellIdx] = c;
            if (c > maxChromaSeen) maxChromaSeen = c;
          } else {
            _uGrid[cellIdx] = 128;
            _vGrid[cellIdx] = 128;
            chroma[cellIdx] = 0;
          }
        } else {
          _uGrid[cellIdx] = 128;
          _vGrid[cellIdx] = 128;
          chroma[cellIdx] = 0;
        }
      }
    }
    _hasChroma = hasUvPlanes && maxChromaSeen >= 4;

    return _analyzeSampledGrid(
      rx: x0 / w,
      ry: y0 / h,
      rw: rw / w,
      rh: rh / h,
      useTemporalSmoothing: true,
    );
  }

  /// Detects document corners directly in a decoded, EXIF-upright [img.Image].
  /// Used for full-resolution still re-detection and deterministic tests.
  DocumentSignal analyzeImage(img.Image image) {
    final int w = image.width;
    final int h = image.height;
    if (w < 16 || h < 16) return DocumentSignal.none;

    final int x0 = (w * _regionStart).floor();
    final int x1 = (w * _regionEnd).ceil().clamp(x0 + 1, w);
    final int y0 = (h * _regionStart).floor();
    final int y1 = (h * _regionEnd).ceil().clamp(y0 + 1, h);
    final int rw = x1 - x0;
    final int rh = y1 - y0;
    if (rw < 8 || rh < 8) return DocumentSignal.none;

    final samples = _samples;
    final chroma = _chroma;
    int maxChromaSeen = 0;
    final int stepX = math.max(1, (rw / (_grid * 2.0)).floor());
    final int stepY = math.max(1, (rh / (_grid * 2.0)).floor());
    for (int gy = 0; gy < _grid; gy++) {
      final int py = (y0 + ((gy + 0.5) * rh / _grid)).floor().clamp(0, h - 1);
      final int py2 = (py + stepY).clamp(0, h - 1);
      for (int gx = 0; gx < _grid; gx++) {
        final int px = (x0 + ((gx + 0.5) * rw / _grid)).floor().clamp(0, w - 1);
        final int px2 = (px + stepX).clamp(0, w - 1);
        final p1 = image.getPixel(px, py);
        final p2 = image.getPixel(px2, py);
        final p3 = image.getPixel(px, py2);
        final p4 = image.getPixel(px2, py2);
        final r = (p1.r + p2.r + p3.r + p4.r).toInt() >> 2;
        final g = (p1.g + p2.g + p3.g + p4.g).toInt() >> 2;
        final b = (p1.b + p2.b + p3.b + p4.b).toInt() >> 2;
        final cellIdx = gy * _grid + gx;
        final int luma = (r * 77 + g * 150 + b * 29) >> 8;
        samples[cellIdx] = luma;
        final int uApprox = (128 + ((b - luma) >> 1)).clamp(0, 255);
        final int vApprox = (128 + ((r - luma) >> 1)).clamp(0, 255);
        _uGrid[cellIdx] = uApprox;
        _vGrid[cellIdx] = vApprox;
        final c = (r - g).abs() + (g - b).abs();
        chroma[cellIdx] = c;
        if (c > maxChromaSeen) maxChromaSeen = c;
      }
    }
    _hasChroma = maxChromaSeen >= 4;

    return _analyzeSampledGrid(
      rx: x0 / w,
      ry: y0 / h,
      rw: rw / w,
      rh: rh / h,
      useTemporalSmoothing: false,
    );
  }

  /// Runs full-resolution still document detection on an encoded image file
  /// in a background isolate (baking EXIF orientation first so corners match
  /// upright display / crop space).
  static Future<List<Offset>?> detectInImageFile(String path) async {
    final flat = await Isolate.run(() => _detectInImageFileSync(path));
    if (flat == null || flat.length != 8) return null;
    return [
      Offset(flat[0], flat[1]),
      Offset(flat[2], flat[3]),
      Offset(flat[4], flat[5]),
      Offset(flat[6], flat[7]),
    ];
  }

  /// Same still detection as [detectInImageFile], on pixels that are already
  /// decoded and upright (RGBA8888, tightly packed). The detector only samples
  /// an 80×80 grid, so this costs a few milliseconds and needs no isolate.
  static List<Offset>? detectInRgba(Uint8List rgba, int width, int height) {
    if (width < 16 || height < 16 || rgba.length < width * height * 4) {
      return null;
    }
    final image = img.Image.fromBytes(
      width: width,
      height: height,
      bytes: rgba.buffer,
      bytesOffset: rgba.offsetInBytes,
      numChannels: 4,
    );
    final flat = _validatedCorners(LiveDocumentDetector().analyzeImage(image));
    if (flat == null) return null;
    return [
      Offset(flat[0], flat[1]),
      Offset(flat[2], flat[3]),
      Offset(flat[4], flat[5]),
      Offset(flat[6], flat[7]),
    ];
  }

  static List<double>? _validatedCorners(DocumentSignal signal) {
    final corners = signal.corners;
    if (corners == null ||
        corners.length != 4 ||
        signal.confidence < 0.36 ||
        !DocumentDetectionTracker.isValidDocumentQuad(corners)) {
      return null;
    }
    return <double>[
      for (final c in corners) ...[c.dx, c.dy],
    ];
  }

  static Future<List<double>?> _detectInImageFileSync(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      var decoded = img.decodeImage(bytes);
      if (decoded == null) return null;
      decoded = img.bakeOrientation(decoded);
      final detector = LiveDocumentDetector();
      return _validatedCorners(detector.analyzeImage(decoded));
    } catch (_) {
      return null;
    }
  }

  DocumentSignal _analyzeSampledGrid({
    required double rx,
    required double ry,
    required double rw,
    required double rh,
    required bool useTemporalSmoothing,
  }) {
    final samples = _samples;

    // 1) Frame-to-frame steadiness measurement.
    bool steady = false;
    if (useTemporalSmoothing && _hasPrev) {
      final prev = _prev;
      var diff = 0;
      for (int i = 0; i < _cellCount; i++) {
        diff += (samples[i] - prev[i]).abs();
      }
      steady = (diff / _cellCount) < 8.0;
    }

    // 2) Preprocess: 3×3 smoothed luma + 3×3 grayscale closing (erases dark
    //    handwritten ink & ruled lines inside white paper) + Sobel gradients.
    _boxBlur3x3(samples, _smooth);
    _grayClose3x3(samples, _grayTmp, _paperSmooth);
    _sobelMagnitude(samples, _gradRaw);
    _sobelMagnitude(_smooth, _gradSmooth);
    _sobelMagnitude(_paperSmooth, _gradPaper);
    if (_hasChroma) {
      _boxBlur3x3(_chroma, _chromaSmooth);
      _sobelMagnitude(_chromaSmooth, _gradChroma);
      _boxBlur3x3(_uGrid, _uSmooth);
      _boxBlur3x3(_vGrid, _vSmooth);
    }

    // 3) Run multi-strategy candidate generation and pick the best verified quad.
    final shape = _detectBestCandidate(
      rx: rx,
      ry: ry,
      rw: rw,
      rh: rh,
    );

    final double confidence = shape == null ? 0.0 : shape.confidence;

    if (useTemporalSmoothing) {
      _samples = _prev;
      _prev = samples;
      _hasPrev = true;
    }

    List<Offset>? finalCorners = shape?.corners;
    Rect? finalBounds = shape?.bounds;

    if (useTemporalSmoothing) {
      if (finalCorners != null && finalCorners.length == 4) {
        finalCorners = orderClockwise(finalCorners);
        final prev = _prevShape;
        if (prev != null && prev.corners.length == 4) {
          final aligned = alignCorners(prev.corners, finalCorners);
          var totalDist = 0.0;
          for (int i = 0; i < 4; i++) {
            totalDist += (aligned[i] - prev.corners[i]).distance;
          }
          final avgDist = totalDist / 4.0;

          if (avgDist < _lockDeadband) {
            finalCorners = prev.corners;
            finalBounds = prev.bounds;
          } else if (avgDist > 0.10) {
            finalCorners = aligned;
            finalBounds = shape!.bounds;
          } else if (steady) {
            finalCorners = [
              for (int i = 0; i < 4; i++)
                Offset.lerp(prev.corners[i], aligned[i], 0.25)!,
            ];
            finalBounds = Rect.lerp(prev.bounds, shape!.bounds, 0.25);
          } else {
            finalCorners = [
              for (int i = 0; i < 4; i++)
                Offset.lerp(prev.corners[i], aligned[i], 0.45)!,
            ];
            finalBounds = Rect.lerp(prev.bounds, shape!.bounds, 0.45);
          }
        }
        _prevShape = _DocumentShape(
          finalBounds ?? shape!.bounds,
          finalCorners,
          shape?.confidence ?? prev?.confidence ?? 0,
          shape?.score ?? prev?.score ?? 0,
        );
      } else {
        // Never emit stale corners when the current frame has no valid document;
        // transient miss tolerance is owned by DocumentDetectionTracker.
        _prevShape = null;
        finalCorners = null;
        finalBounds = null;
      }
    }

    return DocumentSignal(
      confidence,
      steady,
      bounds: finalBounds,
      corners: finalCorners,
    );
  }

  _DocumentShape? _detectBestCandidate({
    required double rx,
    required double ry,
    required double rw,
    required double rh,
  }) {
    final candidates = <_DocumentShape>[];

    // Collect outer-ring and interior luminance statistics.
    final ringStats = _outerRingStats(_paperSmooth);
    final smoothRingStats = _outerRingStats(_smooth);
    final coreStats = _interiorStats(_paperSmooth);
    final smoothCoreStats = _interiorStats(_smooth);

    // Quick flatness reject: if the entire frame has almost zero dynamic range
    // and near-zero gradient energy, there is no document.
    final dynamicRange = math.max(
      coreStats.p85 - ringStats.p15,
      math.max(
        ringStats.p85 - smoothCoreStats.p15,
        coreStats.p85 - coreStats.p15,
      ),
    );
    var gradSum = 0;
    for (int i = 0; i < _cellCount; i++) {
      gradSum += _gradPaper[i];
    }
    final meanGrad = gradSum / _cellCount;

    // Border gradient level tells us if the surrounding surface is calm
    // (white/light desk) vs noisy texture, independent of dense book text inside.
    final borderGradStats = _outerRingStats(_gradSmooth);
    final double borderMeanGrad = borderGradStats.median.toDouble();

    bool hasChromaContrast = false;
    if (_hasChroma) {
      final cRing = _outerRingStats(_chromaSmooth);
      final cCore = _interiorStats(_chromaSmooth);
      hasChromaContrast = cRing.median >= 8 && (cRing.median - cCore.p25) >= 6;
    }
    var smoothGradSum = 0;
    for (int i = 0; i < _cellCount; i++) {
      smoothGradSum += _gradSmooth[i];
    }
    final double meanSmoothGrad = smoothGradSum / _cellCount;
    if (dynamicRange < 6 &&
        meanGrad < 2.5 &&
        meanSmoothGrad < 2.5 &&
        !hasChromaContrast) {
      return null;
    }

    // ---- Strategy 1A: Outer-ring adaptive contrast silhouette ----
    // Handles framed bright-on-dark, dark-on-light, and white-on-light pages.
    final brightRingDelta = coreStats.p75 - ringStats.median;
    if (brightRingDelta >= 8) {
      final thresh = (brightRingDelta * 0.42).round().clamp(6, 24);
      final bg = ringStats.median;
      for (int i = 0; i < _cellCount; i++) {
        _mask[i] = (_paperSmooth[i] - bg) >= thresh ? 1 : 0;
      }
      _collectBlobs(
        candidates: candidates,
        sourceGrid: _paperSmooth,
        gradGrid: _gradPaper,
        rx: rx,
        ry: ry,
        rw: rw,
        rh: rh,
        maxComponents: 3,
      );
    }

    final darkRingDelta = smoothRingStats.median - smoothCoreStats.p25;
    if (darkRingDelta >= 12) {
      final thresh = (darkRingDelta * 0.42).round().clamp(10, 26);
      final bg = smoothRingStats.median;
      for (int i = 0; i < _cellCount; i++) {
        _mask[i] = (bg - _smooth[i]) >= thresh ? 1 : 0;
      }
      _collectBlobs(
        candidates: candidates,
        sourceGrid: _smooth,
        gradGrid: _gradSmooth,
        rx: rx,
        ry: ry,
        rw: rw,
        rh: rh,
        maxComponents: 3,
      );
    }

    // Bounded Light-Paper vs Brighter White Wall/Table:
    // Finds smooth bright surface level across calm regions (`_gradSmooth <= 6`,
    // unaffected by noisy wooden floors/shoes on outer edges) and isolates
    // slightly shaded white/off-white pages resting on a white/light table.
    int smoothWhiteSum = 0;
    int smoothWhiteCount = 0;
    int smoothWhiteMax = 0;
    for (int i = 0; i < _cellCount; i++) {
      final v = _paperSmooth[i];
      if (_gradSmooth[i] <= 6 && v >= 135 && v <= 252) {
        smoothWhiteSum += v;
        smoothWhiteCount++;
        if (v > smoothWhiteMax) smoothWhiteMax = v;
      }
    }
    final int calmWhiteAvg = smoothWhiteCount > 24
        ? ((smoothWhiteSum ~/ smoothWhiteCount) + smoothWhiteMax) >> 1
        : 0;
    final int brightWall = math.max(ringStats.p85, calmWhiteAvg);
    final int pageGapFromWall = brightWall - smoothCoreStats.median;
    if (brightWall >= 140 && pageGapFromWall >= 6) {
      final bandThresh = (pageGapFromWall * 0.42).round().clamp(5, 18);
      final hiCut = brightWall - bandThresh;
      final loCut = brightWall - 68;
      for (int i = 0; i < _cellCount; i++) {
        final v = _paperSmooth[i];
        _mask[i] = (v <= hiCut && v >= loCut && _gradSmooth[i] < 18) ? 1 : 0;
      }
      _collectBlobs(
        candidates: candidates,
        sourceGrid: _paperSmooth,
        gradGrid: _gradRaw,
        rx: rx,
        ry: ry,
        rw: rw,
        rh: rh,
        maxComponents: 3,
      );
    }

    // Bright-Peak vs Light Surface (`ringStats.p75`):
    // Isolates bright white paper on light grey/off-white tables even if dark
    // desk edges on the bottom border pull `ringStats.median` downward.
    if (coreStats.p85 - ringStats.p75 >= 10 && borderMeanGrad < 6.0) {
      final hiRing = ringStats.p75;
      for (int i = 0; i < _cellCount; i++) {
        _mask[i] = (_paperSmooth[i] - hiRing >= 7 && _gradSmooth[i] < 18) ? 1 : 0;
      }
      _collectBlobs(
        candidates: candidates,
        sourceGrid: _paperSmooth,
        gradGrid: _gradRaw,
        rx: rx,
        ry: ry,
        rw: rw,
        rh: rh,
        maxComponents: 3,
      );
    }

    // ---- Strategy 1B: Bimodal / Otsu bright-paper segmentation ----
    // Handles LARGE notebook pages occupying 70%–95% of the camera frame where
    // the outer ring median is contaminated by the paper itself, while ringP15
    // still sees the darker desk margin.
    if (coreStats.p75 - ringStats.p15 >= 22) {
      final otsu = _otsuThreshold(_paperSmooth);
      final loBound = ringStats.p15 + 8;
      final hiBound = coreStats.p75 - 8;
      final cut = hiBound > loBound ? otsu.clamp(loBound, hiBound) : otsu;

      // Pass 1: ink-closed paper mask (solid single sheet).
      for (int i = 0; i < _cellCount; i++) {
        _mask[i] = _paperSmooth[i] >= cut ? 1 : 0;
      }
      _collectBlobs(
        candidates: candidates,
        sourceGrid: _paperSmooth,
        gradGrid: _gradPaper,
        rx: rx,
        ry: ry,
        rw: rw,
        rh: rh,
        maxComponents: 3,
      );

      // Pass 2: spine-aware split (if an open notebook has a wire / gutter /
      // grey fold crease inside bright white paper, split along that crease so
      // two adjacent pages don't merge into one frame-spanning blob).
      // Compares raw/smoothed luma against `_paperSmooth` (local white paper)
      // rather than only `cut - 14`, because a grey fold (~160) on bright paper
      // (~220) is well above the desk-vs-paper Otsu threshold (~135).
      for (int i = 0; i < _cellCount; i++) {
        final isDeepValley = (_smooth[i] < cut - 14 && _gradSmooth[i] >= 18) ||
            ((_paperSmooth[i] - _samples[i]) >= 16 && _gradRaw[i] >= 12);
        _mask[i] = (_paperSmooth[i] >= cut && !isDeepValley) ? 1 : 0;
      }
      _splitNotebookSpineCrease(cut);
      _collectBlobs(
        candidates: candidates,
        sourceGrid: _paperSmooth,
        gradGrid: _gradPaper,
        rx: rx,
        ry: ry,
        rw: rw,
        rh: rh,
        maxComponents: 3,
        closeMask: false,
      );
    }

    // ---- Strategy 2: Local illumination-normalized segmentation ----
    // Integral-image wide box average removes uneven directional lighting and
    // diagonal shadows across the page while remaining zero on smooth ramps.
    _buildIntegral(_paperSmooth, _integral);
    const int radius = 27;
    final double normCut = (brightRingDelta >= 14) ? 8.0 : 6.0;
    for (int gy = 0; gy < _grid; gy++) {
      final y1 = (gy - radius).clamp(0, _grid);
      final y2 = (gy + radius + 1).clamp(0, _grid);
      for (int gx = 0; gx < _grid; gx++) {
        final x1 = (gx - radius).clamp(0, _grid);
        final x2 = (gx + radius + 1).clamp(0, _grid);
        final area = (x2 - x1) * (y2 - y1);
        final sum = _integral[y2 * (_grid + 1) + x2] -
            _integral[y1 * (_grid + 1) + x2] -
            _integral[y2 * (_grid + 1) + x1] +
            _integral[y1 * (_grid + 1) + x1];
        final localMean = sum / area;
        _mask[gy * _grid + gx] =
            (_paperSmooth[gy * _grid + gx] - localMean) >= normCut ? 1 : 0;
      }
    }
    _collectBlobs(
      candidates: candidates,
      sourceGrid: _paperSmooth,
      gradGrid: _gradPaper,
      rx: rx,
      ry: ry,
      rw: rw,
      rh: rh,
      maxComponents: 3,
    );

    // ---- Strategy 3: Edge-enclosed region (white paper on white/light desk) ----
    // Uses _gradRaw + _gradSmooth (before _boxBlur3x3/_grayClose3x3 erase thin
    // white-on-white shadows) and bases threshold on the calm border gradient
    // rather than interior book print so paper edges stay intact.
    final edgeThresh = math.max(5, (borderMeanGrad * 1.45).round()).clamp(5, 11);
    for (int i = 0; i < _cellCount; i++) {
      final g = math.max(_gradRaw[i], math.max(_gradSmooth[i], _gradPaper[i]));
      _mask[i] = g >= edgeThresh ? 1 : 0;
    }
    _dilate(_mask, _scratch);
    _erode(_scratch, _mask);
    _fillEnclosedInterior(_mask);
    _collectBlobs(
      candidates: candidates,
      sourceGrid: _samples,
      gradGrid: _gradRaw,
      rx: rx,
      ry: ry,
      rw: rw,
      rh: rh,
      maxComponents: 2,
      closeMask: false,
    );

    // Pass 3B: On calm white/light surfaces (low border gradient), bridge up to
    // 2-cell glare/lighting breaks along white-on-white corners before flood-fill.
    if (borderMeanGrad < 4.5) {
      for (int i = 0; i < _cellCount; i++) {
        final g = math.max(_gradRaw[i], math.max(_gradSmooth[i], _gradPaper[i]));
        _mask[i] = g >= edgeThresh ? 1 : 0;
      }
      _dilate(_mask, _scratch);
      _dilate(_scratch, _mask);
      _erode(_mask, _scratch);
      _erode(_scratch, _mask);
      _fillEnclosedInterior(_mask);
      _collectBlobs(
        candidates: candidates,
        sourceGrid: _samples,
        gradGrid: _gradRaw,
        rx: rx,
        ry: ry,
        rw: rw,
        rh: rh,
        maxComponents: 2,
        closeMask: false,
      );
    }

    // ---- Strategy 4: Chroma-neutral paper vs colored/wood/fabric surface ----
    // When a light/white document rests on a warm wood, beige, cream, or
    // pastel colored background with similar luminance, chroma separates them.
    if (_hasChroma) {
      final chromaRing = _outerRingStats(_chromaSmooth);
      final chromaCore = _interiorStats(_chromaSmooth);
      final chromaDelta = chromaRing.median - chromaCore.p25;
      if (chromaRing.median >= 8 && chromaDelta >= 7) {
        final cThresh = (chromaDelta * 0.42).round().clamp(5, 28);
        final bgChroma = chromaRing.median;
        for (int i = 0; i < _cellCount; i++) {
          _mask[i] = (bgChroma - _chromaSmooth[i]) >= cThresh ? 1 : 0;
        }
        _collectBlobs(
          candidates: candidates,
          sourceGrid: _chromaSmooth,
          gradGrid: _gradChroma,
          rx: rx,
          ry: ry,
          rw: rw,
          rh: rh,
          maxComponents: 2,
        );
      }
    }

    // ---- Strategy 5: Corner-median 3D YUV background distance ----
    // Ideal for printed books, notebooks, and light papers on white, cream,
    // pale grey, or pastel desks: ink/pages both diverge from corner desk tone,
    // merging the whole book (ink + paper + cover) into one solid foreground quad.
    if (borderMeanGrad < 5.5) {
      int patchMean(Int32List grid, int xStart, int yStart) {
        int sum = 0;
        int n = 0;
        for (int y = yStart; y < yStart + 5; y++) {
          for (int x = xStart; x < xStart + 5; x++) {
            sum += grid[y * _grid + x];
            n++;
          }
        }
        return n > 0 ? sum ~/ n : 0;
      }

      int median4(int a, int b, int c, int d) {
        final list = [a, b, c, d]..sort();
        return (list[1] + list[2]) >> 1;
      }

      const c0 = 2;
      final c1 = _grid - 7;
      final bgY = median4(
        patchMean(_smooth, c0, c0),
        patchMean(_smooth, c1, c0),
        patchMean(_smooth, c0, c1),
        patchMean(_smooth, c1, c1),
      );
      final bgU = _hasChroma
          ? median4(
              patchMean(_uSmooth, c0, c0),
              patchMean(_uSmooth, c1, c0),
              patchMean(_uSmooth, c0, c1),
              patchMean(_uSmooth, c1, c1),
            )
          : 128;
      final bgV = _hasChroma
          ? median4(
              patchMean(_vSmooth, c0, c0),
              patchMean(_vSmooth, c1, c0),
              patchMean(_vSmooth, c0, c1),
              patchMean(_vSmooth, c1, c1),
            )
          : 128;

      for (int i = 0; i < _cellCount; i++) {
        final dy = (_smooth[i] - bgY).abs();
        final duv = _hasChroma
            ? (((_uSmooth[i] - bgU).abs() + (_vSmooth[i] - bgV).abs()) * 3) >> 1
            : 0;
        _bgDist[i] = (dy + duv).clamp(0, 255);
      }
      final distCore = _interiorStats(_bgDist);
      final distRing = _outerRingStats(_bgDist);
      if (distCore.p75 - distRing.p25 >= 10) {
        _sobelMagnitude(_bgDist, _gradBgDist);
        final dThresh =
            ((distCore.p75 + distRing.p25) * 0.45).round().clamp(9, 34);
        for (int i = 0; i < _cellCount; i++) {
          _mask[i] = _bgDist[i] >= dThresh ? 1 : 0;
        }
        _collectBlobs(
          candidates: candidates,
          sourceGrid: _bgDist,
          gradGrid: _gradBgDist,
          rx: rx,
          ry: ry,
          rw: rw,
          rh: rh,
          maxComponents: 2,
        );
      }
    }

    // ---- Strategy 6 (Fallback): Nested white document inside white/round table ----
    // When outer strategies fail or only find an invalid table (e.g. a round
    // or edge-to-edge white table over a wooden floor), flood inward from the
    // table's smooth outer rim and stop at the notebook's perimeter shadow.
    if (candidates.isEmpty && coreStats.p85 >= 145) {
      final int surfaceCut = (coreStats.p75 - ringStats.p15 >= 22)
          ? _otsuThreshold(_paperSmooth).clamp(115, 200)
          : 130;
      int brightCount = 0;
      for (int i = 0; i < _cellCount; i++) {
        final isBright = _paperSmooth[i] >= surfaceCut ? 1 : 0;
        _scratch[i] = isBright;
        brightCount += isBright;
      }
      if (brightCount >= (_cellCount * 0.25).round()) {
        // `_grayTmp`: 0 = traversable smooth table pixel, 1 = edge wall or
        // outside dark floor, 2 = flooded/visited table pixel.
        for (int i = 0; i < _cellCount; i++) {
          final isEdgeWall =
              _gradRaw[i] >= 7 || (_paperSmooth[i] - _samples[i]) >= 8;
          _grayTmp[i] = (_scratch[i] == 0 || isEdgeWall) ? 1 : 0;
        }
        int head = 0;
        int tail = 0;
        void seedAt(int gx, int gy) {
          if (gx < 0 || gx >= _grid || gy < 0 || gy >= _grid) return;
          final idx = gy * _grid + gx;
          if (_grayTmp[idx] != 0) return;
          _grayTmp[idx] = 2;
          _queue[tail++] = idx;
        }

        // Seed from bright smooth table cells along the viewport border AND
        // 1..3 cells inward from the dark floor boundary (`_scratch == 0`).
        for (int gx = 0; gx < _grid; gx++) {
          seedAt(gx, 0);
          seedAt(gx, _grid - 1);
        }
        for (int gy = 1; gy < _grid - 1; gy++) {
          seedAt(0, gy);
          seedAt(_grid - 1, gy);
        }
        for (int gy = 1; gy < _grid - 1; gy++) {
          for (int gx = 1; gx < _grid - 1; gx++) {
            final idx = gy * _grid + gx;
            if (_scratch[idx] == 0 || _grayTmp[idx] != 0) continue;
            bool nearOutside = false;
            for (int r = 1; r <= 3 && !nearOutside; r++) {
              if ((gy - r >= 0 && _scratch[(gy - r) * _grid + gx] == 0) ||
                  (gy + r < _grid && _scratch[(gy + r) * _grid + gx] == 0) ||
                  (gx - r >= 0 && _scratch[gy * _grid + (gx - r)] == 0) ||
                  (gx + r < _grid && _scratch[gy * _grid + (gx + r)] == 0)) {
                nearOutside = true;
              }
            }
            if (nearOutside) {
              seedAt(gx, gy);
            }
          }
        }

        while (head < tail) {
          final i = _queue[head++];
          final gx = i % _grid;
          final gy = i ~/ _grid;
          if (gx > 0 && _grayTmp[i - 1] == 0) {
            _grayTmp[i - 1] = 2;
            _queue[tail++] = i - 1;
          }
          if (gx < _grid - 1 && _grayTmp[i + 1] == 0) {
            _grayTmp[i + 1] = 2;
            _queue[tail++] = i + 1;
          }
          if (gy > 0 && _grayTmp[i - _grid] == 0) {
            _grayTmp[i - _grid] = 2;
            _queue[tail++] = i - _grid;
          }
          if (gy < _grid - 1 && _grayTmp[i + _grid] == 0) {
            _grayTmp[i + _grid] = 2;
            _queue[tail++] = i + _grid;
          }
        }

        // Everything inside `brightSurface` (plus enclosed handwriting/shadows)
        // that was NOT flooded from the empty table rim (`_grayTmp != 2`)
        // becomes a solid `1` document mask!
        for (int i = 0; i < _cellCount; i++) {
          _mask[i] = (_scratch[i] == 1 && _grayTmp[i] != 2) ? 1 : 0;
        }
        _collectBlobs(
          candidates: candidates,
          sourceGrid: _samples,
          gradGrid: _gradRaw,
          rx: rx,
          ry: ry,
          rw: rw,
          rh: rh,
          maxComponents: 2,
        );
      }
    }

    if (candidates.isEmpty) return null;

    // Pick highest-scoring verified document candidate (with mild temporal
    // continuity bonus if a previous shape exists, preventing background jumps).
    _DocumentShape? best;
    var bestTotal = -1.0;
    for (final c in candidates) {
      var total = c.score;
      if (_prevShape != null) {
        final aligned = alignCorners(_prevShape!.corners, c.corners);
        var dist = 0.0;
        for (int i = 0; i < 4; i++) {
          dist += (aligned[i] - _prevShape!.corners[i]).distance;
        }
        final avgDist = dist / 4.0;
        if (avgDist < 0.14) {
          total += (0.14 - avgDist) * 0.45;
        }
      }
      if (total > bestTotal) {
        bestTotal = total;
        best = c;
      }
    }

    // If the highest-scoring candidate touches the camera viewport borders
    // (e.g. a clipped white table, desk edge, or a 2-page notebook merged
    // across a spine into an off-screen adjacent page) AND a clean unclipped
    // single document sits inside it (pulling the clipped border cleanly
    // inward), prefer that complete unclipped document.
    if (best != null && candidates.length > 1) {
      final outer = best;
      final bool clippedLeft = outer.bounds.left <= 0.025;
      final bool clippedRight = outer.bounds.right >= 0.975;
      final bool clippedTop = outer.bounds.top <= 0.025;
      final bool clippedBottom = outer.bounds.bottom >= 0.975;
      final outerEdgesClipped = (clippedLeft ? 1 : 0) +
          (clippedRight ? 1 : 0) +
          (clippedTop ? 1 : 0) +
          (clippedBottom ? 1 : 0);
      final outerArea =
          DocumentDetectionTracker.polygonArea(outer.corners);
      if (outerEdgesClipped >= 1 && outerArea > 0.40) {
        _DocumentShape? bestNested;
        for (final cand in candidates) {
          if (identical(cand, outer)) continue;
          final b = cand.bounds;
          final unclipped = b.left >= 0.035 &&
              b.right <= 0.965 &&
              b.top >= 0.035 &&
              b.bottom <= 0.965;
          if (!unclipped) continue;
          // Must lie inside outer (allowing 0.03 tolerance on shared page edges).
          final withinOuter = b.left >= outer.bounds.left - 0.03 &&
              b.right <= outer.bounds.right + 0.03 &&
              b.top >= outer.bounds.top - 0.03 &&
              b.bottom <= outer.bounds.bottom + 0.03;
          if (!withinOuter) continue;
          final pulledInClippedEdge =
              (clippedLeft && b.left >= outer.bounds.left + 0.05) ||
                  (clippedRight && b.right <= outer.bounds.right - 0.05) ||
                  (clippedTop && b.top >= outer.bounds.top + 0.05) ||
                  (clippedBottom && b.bottom <= outer.bounds.bottom - 0.05);
          final innerArea =
              DocumentDetectionTracker.polygonArea(cand.corners);
          if (pulledInClippedEdge &&
              innerArea >= 0.14 &&
              innerArea < outerArea * 0.92 &&
              cand.confidence >= 0.45) {
            if (bestNested == null || cand.score > bestNested.score) {
              bestNested = cand;
            }
          }
        }
        if (bestNested != null) {
          return bestNested;
        }
      }
    }

    return best;
  }

  /// Detects a continuous straight vertical or horizontal fold/spine shadow
  /// running through a bright paper region in `_mask` (e.g., an open two-page
  /// notebook where both pages share bright paper above [cut]) and carves a
  /// clean split along that crease so individual pages separate cleanly.
  void _splitNotebookSpineCrease(int cut) {
    // Check vertical spine creases (columns) and horizontal spine creases (rows).
    int bestCol = -1;
    double bestColScore = 0.0;
    for (int gx = 6; gx < _grid - 6; gx++) {
      int brightCells = 0;
      int valleyCells = 0;
      int dipSum = 0;
      for (int gy = 2; gy < _grid - 2; gy++) {
        final idx = gy * _grid + gx;
        if (_paperSmooth[idx] < cut) continue;
        brightCells++;
        final leftRef = math.max(_samples[idx - 2], _samples[idx - 3]);
        final rightRef = math.max(_samples[idx + 2], _samples[idx + 3]);
        if (leftRef < cut || rightRef < cut) continue;
        final dip = math.min(leftRef, rightRef) - _samples[idx];
        if (dip >= 14) {
          valleyCells++;
          dipSum += dip;
        }
      }
      if (brightCells >= _grid ~/ 3 && valleyCells >= (brightCells * 0.50)) {
        final score = (valleyCells / brightCells) * (dipSum / valleyCells);
        if (score > bestColScore) {
          bestColScore = score;
          bestCol = gx;
        }
      }
    }
    if (bestCol >= 0) {
      for (int gy = 0; gy < _grid; gy++) {
        for (int dx = -1; dx <= 1; dx++) {
          final x = bestCol + dx;
          if (x >= 0 && x < _grid) _mask[gy * _grid + x] = 0;
        }
      }
      return;
    }

    int bestRow = -1;
    double bestRowScore = 0.0;
    for (int gy = 6; gy < _grid - 6; gy++) {
      int brightCells = 0;
      int valleyCells = 0;
      int dipSum = 0;
      for (int gx = 2; gx < _grid - 2; gx++) {
        final idx = gy * _grid + gx;
        if (_paperSmooth[idx] < cut) continue;
        brightCells++;
        final upRef =
            math.max(_samples[(gy - 2) * _grid + gx], _samples[(gy - 3) * _grid + gx]);
        final dnRef =
            math.max(_samples[(gy + 2) * _grid + gx], _samples[(gy + 3) * _grid + gx]);
        if (upRef < cut || dnRef < cut) continue;
        final dip = math.min(upRef, dnRef) - _samples[idx];
        if (dip >= 14) {
          valleyCells++;
          dipSum += dip;
        }
      }
      if (brightCells >= _grid ~/ 3 && valleyCells >= (brightCells * 0.50)) {
        final score = (valleyCells / brightCells) * (dipSum / valleyCells);
        if (score > bestRowScore) {
          bestRowScore = score;
          bestRow = gy;
        }
      }
    }
    if (bestRow >= 0) {
      for (int gx = 0; gx < _grid; gx++) {
        for (int dy = -1; dy <= 1; dy++) {
          final y = bestRow + dy;
          if (y >= 0 && y < _grid) _mask[y * _grid + gx] = 0;
        }
      }
    }
  }

  /// Extracts up to [maxComponents] largest valid blobs from `_mask`, fits a
  /// convex-hull 4-corner quad to each, verifies edge support and geometry, and
  /// appends passing candidates to [candidates].
  void _collectBlobs({
    required List<_DocumentShape> candidates,
    required Int32List sourceGrid,
    required Int32List gradGrid,
    required double rx,
    required double ry,
    required double rw,
    required double rh,
    required int maxComponents,
    bool closeMask = true,
  }) {
    if (closeMask) {
      _dilate(_mask, _scratch);
      _erode(_scratch, _mask);
    }

    final components = _labelComponents(_mask);
    if (components.isEmpty) return;

    final minCells = (_cellCount * _minBlobFill).round();
    final maxCells = (_cellCount * _maxBlobFill).round();
    final cellW = rw / _grid;
    final cellH = rh / _grid;

    var checked = 0;
    for (final comp in components) {
      if (checked >= maxComponents) break;
      if (comp.count < minCells || comp.count > maxCells) continue;
      checked++;

      final candidate = _evaluateComponent(
        labelId: comp.label,
        blobCount: comp.count,
        sourceGrid: sourceGrid,
        gradGrid: gradGrid,
        rx: rx,
        ry: ry,
        cellW: cellW,
        cellH: cellH,
      );
      if (candidate != null) {
        candidates.add(candidate);
      }
    }
  }

  _DocumentShape? _evaluateComponent({
    required int labelId,
    required int blobCount,
    required Int32List sourceGrid,
    required Int32List gradGrid,
    required double rx,
    required double ry,
    required double cellW,
    required double cellH,
  }) {
    int left = _grid, right = -1, top = _grid, bottom = -1;
    int fgSum = 0;
    int bgSum = 0;
    int bgCount = 0;
    final boundaryPts = <Offset>[];

    for (int gy = 0; gy < _grid; gy++) {
      for (int gx = 0; gx < _grid; gx++) {
        final i = gy * _grid + gx;
        if (_labels[i] != labelId) {
          bgSum += sourceGrid[i];
          bgCount++;
          continue;
        }
        fgSum += sourceGrid[i];
        if (gx < left) left = gx;
        if (gx > right) right = gx;
        if (gy < top) top = gy;
        if (gy > bottom) bottom = gy;
        if (_isLabelBoundary(labelId, gx, gy)) {
          boundaryPts.add(
            Offset(rx + (gx + 0.5) * cellW, ry + (gy + 0.5) * cellH),
          );
        }
      }
    }

    if (right <= left || bottom <= top || boundaryPts.length < 12) return null;

    const double pad = 0.55;
    final double l = (rx + (left - pad) * cellW).clamp(0.0, 1.0);
    final double t = (ry + (top - pad) * cellH).clamp(0.0, 1.0);
    final double r = (rx + (right + 1 + pad) * cellW).clamp(0.0, 1.0);
    final double b = (ry + (bottom + 1 + pad) * cellH).clamp(0.0, 1.0);
    if ((r - l) < _minBoundsExtent || (b - t) < _minBoundsExtent) return null;

    // 1) Convex hull of the silhouette boundary.
    final hull = _convexHull(boundaryPts);
    if (hull.length < 4) return null;

    final double hullArea = _polygonAreaGeneral(hull);
    final double blobArea = blobCount * cellW * cellH;
    if (hullArea <= 1e-6) return null;

    // Solidity: rejects irregular shapes (hands, tangled cables, L-shapes).
    final double solidity = (blobArea / hullArea).clamp(0.0, 1.0);
    if (solidity < 0.72) return null;

    // 2) Fit the maximum-area inscribed 4-gon to the convex hull.
    //    Straightens curved notebook binding edges while preserving real tilt.
    final rawQuad = _maxAreaQuadFromHull(hull);
    if (rawQuad == null) return null;
    final orderedRaw = orderClockwise(rawQuad);
    if (!DocumentDetectionTracker.isConvexQuad(orderedRaw)) return null;

    final double rawQuadArea = DocumentDetectionTracker.polygonArea(orderedRaw);
    // Quad-to-hull fit: rejects circles/ovals (~0.64) while accepting straight,
    // tilted, and gently curved-binding rectangular pages (>= 0.78).
    final double quadFit = (rawQuadArea / hullArea).clamp(0.0, 1.0);
    if (quadFit < 0.78) return null;

    // Reject full-width horizontal surfaces (tabletop/wall extending across both
    // left and right ROI/camera edges without filling vertically as a close-up).
    // On an 80×80 grid over [rx, rx + rw], outermost cell centers sit at
    // rx + 0.5*cellW and rx + rw - 0.5*cellW; 0.75*cellW catches true
    // edge-to-edge spans without rejecting framed close-up pages.
    final double roiW = cellW * _grid;
    final double roiH = cellH * _grid;
    final double roiLeftEdge = rx + cellW * 0.75;
    final double roiRightEdge = rx + roiW - cellW * 0.75;
    double minX = 1.0, maxX = 0.0;
    for (final p in orderedRaw) {
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
    }
    if (minX <= roiLeftEdge &&
        maxX >= roiRightEdge &&
        rawQuadArea < 0.88 * roiW * roiH) {
      return null;
    }

    // Tiny outward pad so border hugs the real paper edge without cutting text.
    final cx = orderedRaw.map((p) => p.dx).reduce((a, b) => a + b) / 4.0;
    final cy = orderedRaw.map((p) => p.dy).reduce((a, b) => a + b) / 4.0;
    final paddedQuad = [
      for (final p in orderedRaw)
        Offset(
          (p.dx + (p.dx - cx) * _quadPad).clamp(0.0, 1.0),
          (p.dy + (p.dy - cy) * _quadPad).clamp(0.0, 1.0),
        ),
    ];

    if (!DocumentDetectionTracker.isValidDocumentQuad(
      paddedQuad,
      minArea: _minArea,
      maxArea: _maxArea,
      minEdgeLength: _minBoundsExtent,
      minAspectRatio: _minAspect,
      maxAspectRatio: _maxAspect,
      maxCornerCosine: _maxCornerCosine,
    )) {
      return null;
    }

    // 3) Frame-border & boundary edge-support verification.
    //    Rejects walls, uniform surfaces, and soft cast shadows touching 3+ edges.
    final edgeCheck = _measureEdgeSupport(
      quad: orderedRaw,
      sourceGrid: sourceGrid,
      gradGrid: gradGrid,
      rx: rx,
      ry: ry,
      rw: cellW * _grid,
      rh: cellH * _grid,
    );
    if (edgeCheck.borderSides >= 3) return null;
    final visibleSides = 4 - edgeCheck.borderSides;
    if (visibleSides <= 0) return null;
    final minSupported = visibleSides >= 3 ? 3 : visibleSides;
    final bool strongRectOverride = visibleSides >= 3 &&
        edgeCheck.supportedSides >= visibleSides - 1 &&
        edgeCheck.softSupportedSides >= visibleSides &&
        quadFit >= 0.84 &&
        solidity >= 0.84 &&
        edgeCheck.meanStrength >= 5.5;
    if (edgeCheck.supportedSides < minSupported && !strongRectOverride) {
      return null;
    }
    if (edgeCheck.meanStrength < 5.5) return null;

    // 4) Candidate ranking score + calibrated confidence.
    final double quadArea = DocumentDetectionTracker.polygonArea(paddedQuad);
    final double rightness =
        (1.0 - DocumentDetectionTracker.quadMaxCornerCosine(paddedQuad))
            .clamp(0.0, 1.0);
    final double shapeScore =
        (0.45 * quadFit + 0.30 * solidity + 0.25 * rightness).clamp(0.0, 1.0);
    final double edgeScore = (edgeCheck.meanStrength / 34.0).clamp(0.0, 1.0);

    final double fgMean = fgSum / blobCount;
    final double bgMean = bgCount > 0 ? bgSum / bgCount : fgMean;
    final double contrast = (fgMean - bgMean).abs();
    final double contrastScore = (contrast / 44.0).clamp(0.0, 1.0);

    // Gentle preference for full documents over tiny stickers, while still
    // rewarding large 85%–94% notebook pages.
    final double areaScore = (quadArea >= 0.14 && quadArea <= 0.90)
        ? 1.0
        : (quadArea > 0.90 ? 0.85 : (quadArea / 0.14).clamp(0.3, 1.0));

    final double centerDist =
        Offset(cx - 0.5, cy - 0.5).distance;
    final double centerScore = (1.0 - centerDist * 1.1).clamp(0.45, 1.0);

    final double score = 0.30 * shapeScore +
        0.28 * edgeScore +
        0.16 * contrastScore +
        0.16 * areaScore +
        0.10 * centerScore;

    // For clean rectangular pages with high solidity & quad fit, ensure geometry
    // gives sufficient confidence even on subtle white-on-white contrast.
    final double geomConfidence = (solidity >= 0.80 && quadFit >= 0.80)
        ? (0.42 * shapeScore + 0.35 * edgeScore + 0.23 * contrastScore)
        : 0.0;
    final double confidence = math.max(
      score,
      math.max(
        0.55 * edgeScore + 0.45 * contrastScore,
        geomConfidence,
      ),
    ).clamp(0.0, 1.0);

    if (confidence < 0.35) return null;

    final bounds = Rect.fromLTRB(l, t, r, b);
    return _DocumentShape(bounds, paddedQuad, confidence, score);
  }

  _EdgeSupport _measureEdgeSupport({
    required List<Offset> quad,
    required Int32List sourceGrid,
    required Int32List gradGrid,
    required double rx,
    required double ry,
    required double rw,
    required double rh,
  }) {
    final cx = (quad[0].dx + quad[1].dx + quad[2].dx + quad[3].dx) / 4.0;
    final cy = (quad[0].dy + quad[1].dy + quad[2].dy + quad[3].dy) / 4.0;

    int borderSides = 0;
    int supportedSides = 0;
    int softSupportedSides = 0;
    double visibleStrengthSum = 0.0;
    int visibleCount = 0;

    int sampleAt(Int32List grid, double nx, double ny) {
      final gx = (((nx - rx) / rw) * _grid).floor().clamp(0, _grid - 1);
      final gy = (((ny - ry) / rh) * _grid).floor().clamp(0, _grid - 1);
      return grid[gy * _grid + gx];
    }

    for (int e = 0; e < 4; e++) {
      final a = quad[e];
      final b = quad[(e + 1) % 4];

      final bool onBorder = (a.dx <= 0.025 && b.dx <= 0.025) ||
          (a.dx >= 0.975 && b.dx >= 0.975) ||
          (a.dy <= 0.025 && b.dy <= 0.025) ||
          (a.dy >= 0.975 && b.dy >= 0.975);
      if (onBorder) {
        borderSides++;
        continue;
      }

      visibleCount++;
      final edgeVec = b - a;
      final len = edgeVec.distance;
      if (len < 1e-4) continue;

      // Unit outward normal pointing away from the quad centroid.
      var nx = edgeVec.dy / len;
      var ny = -edgeVec.dx / len;
      final mid = Offset((a.dx + b.dx) / 2.0, (a.dy + b.dy) / 2.0);
      if (nx * (mid.dx - cx) + ny * (mid.dy - cy) < 0) {
        nx = -nx;
        ny = -ny;
      }

      final double step = 2.2 / _grid;
      const int samplesPerEdge = 10;
      double strengthSum = 0.0;
      int strongSamples = 0;
      int softSamples = 0;
      for (int s = 1; s <= samplesPerEdge; s++) {
        final t = s / (samplesPerEdge + 1);
        final px = a.dx + edgeVec.dx * t;
        final py = a.dy + edgeVec.dy * t;

        final insideVal = sampleAt(sourceGrid, px - nx * step, py - ny * step);
        final outsideVal = sampleAt(sourceGrid, px + nx * step, py + ny * step);
        final normalContrast = (insideVal - outsideVal).abs();

        // Check local peak gradient within ±1 cell across the boundary.
        final g0 = sampleAt(gradGrid, px, py);
        final gIn = sampleAt(gradGrid, px - nx * (step * 0.5), py - ny * (step * 0.5));
        final gOut = sampleAt(gradGrid, px + nx * (step * 0.5), py + ny * (step * 0.5));
        final peakGrad = math.max(g0, math.max(gIn, gOut));

        final strength = math.max(normalContrast, peakGrad).toDouble();
        strengthSum += strength;
        if (strength >= 8.0) strongSamples++;
        if (strength >= 4.0) softSamples++;
      }

      final meanEdge = strengthSum / samplesPerEdge;
      visibleStrengthSum += meanEdge;
      if (meanEdge >= 8.0 && strongSamples >= 5) {
        supportedSides++;
      }
      if (meanEdge >= 4.0 && softSamples >= 3) {
        softSupportedSides++;
      }
    }

    return _EdgeSupport(
      borderSides: borderSides,
      supportedSides: supportedSides,
      softSupportedSides: softSupportedSides,
      meanStrength: visibleCount > 0 ? visibleStrengthSum / visibleCount : 0.0,
    );
  }

  // ---- Geometry helpers ----------------------------------------------------

  static List<Offset> orderClockwise(List<Offset> corners) =>
      DocumentDetectionTracker.orderClockwise(corners);

  static List<Offset> alignCorners(
    List<Offset> reference,
    List<Offset> candidate,
  ) =>
      DocumentDetectionTracker.alignCorners(reference, candidate);

  /// Andrew's monotone chain 2D convex hull.
  static List<Offset> _convexHull(List<Offset> points) {
    if (points.length <= 3) return List<Offset>.from(points);
    final sorted = List<Offset>.from(points)
      ..sort((a, b) {
        final cmp = a.dx.compareTo(b.dx);
        return cmp != 0 ? cmp : a.dy.compareTo(b.dy);
      });

    double cross(Offset o, Offset a, Offset b) =>
        (a.dx - o.dx) * (b.dy - o.dy) - (a.dy - o.dy) * (b.dx - o.dx);

    final lower = <Offset>[];
    for (final p in sorted) {
      while (lower.length >= 2 &&
          cross(lower[lower.length - 2], lower.last, p) <= 0) {
        lower.removeLast();
      }
      lower.add(p);
    }

    final upper = <Offset>[];
    for (int i = sorted.length - 1; i >= 0; i--) {
      final p = sorted[i];
      while (upper.length >= 2 &&
          cross(upper[upper.length - 2], upper.last, p) <= 0) {
        upper.removeLast();
      }
      upper.add(p);
    }

    lower.removeLast();
    upper.removeLast();
    return [...lower, ...upper];
  }

  /// Finds the maximum-area inscribed 4-gon on a convex polygon [hull] in
  /// `O(n^2)` time via two-pointer diagonal maximization.
  ///
  /// For any convex polygon (including a rectangular page with a curved binding
  /// edge or tilted perspective trapezoid), the maximum-area inscribed 4-gon
  /// reliably locks onto the 4 true page corners.
  static List<Offset>? _maxAreaQuadFromHull(List<Offset> hull) {
    final n = hull.length;
    if (n < 4) return null;
    if (n == 4) return hull;

    double triArea2(Offset a, Offset b, Offset c) =>
        ((b.dx - a.dx) * (c.dy - a.dy) - (b.dy - a.dy) * (c.dx - a.dx)).abs();

    var bestArea2 = -1.0;
    int bi = 0, bj = 1, bk = 2, bl = 3;

    // For every diagonal (i, k), find the farthest vertex j in (i..k) on one
    // side and l in (k..i) on the other side using monotone pointer advance.
    for (int i = 0; i < n; i++) {
      int j = (i + 1) % n;
      int l = (i + 3) % n;
      for (int k = i + 2; k < n; k++) {
        if (i == 0 && k == n - 1) continue;
        // Advance j while area(i, j, k) increases.
        while (true) {
          final nextJ = (j + 1) % n;
          if (nextJ == k) break;
          if (triArea2(hull[i], hull[nextJ], hull[k]) >=
              triArea2(hull[i], hull[j], hull[k])) {
            j = nextJ;
          } else {
            break;
          }
        }
        // Ensure l lies strictly after k cyclically.
        if (l == k) l = (k + 1) % n;
        while (true) {
          final nextL = (l + 1) % n;
          if (nextL == i) break;
          if (triArea2(hull[k], hull[nextL], hull[i]) >=
              triArea2(hull[k], hull[l], hull[i])) {
            l = nextL;
          } else {
            break;
          }
        }
        if (j == i || j == k || l == k || l == i) continue;
        final area2 = triArea2(hull[i], hull[j], hull[k]) +
            triArea2(hull[k], hull[l], hull[i]);
        if (area2 > bestArea2) {
          bestArea2 = area2;
          bi = i;
          bj = j;
          bk = k;
          bl = l;
        }
      }
    }

    if (bestArea2 <= 0) return null;
    return [hull[bi], hull[bj], hull[bk], hull[bl]];
  }

  static double _polygonAreaGeneral(List<Offset> poly) {
    if (poly.length < 3) return 0;
    var sum = 0.0;
    for (int i = 0; i < poly.length; i++) {
      final a = poly[i];
      final b = poly[(i + 1) % poly.length];
      sum += a.dx * b.dy - b.dx * a.dy;
    }
    return sum.abs() / 2.0;
  }

  // ---- Grid image processing primitives -----------------------------------

  static int _bgraLuma(List<int> bytes, int i) {
    if (i < 0 || i + 2 >= bytes.length) return 0;
    final b = bytes[i];
    final g = bytes[i + 1];
    final r = bytes[i + 2];
    return (r * 77 + g * 150 + b * 29) >> 8;
  }

  void _boxBlur3x3(Int32List src, Int32List dst) {
    for (int gy = 0; gy < _grid; gy++) {
      final y0 = gy > 0 ? gy - 1 : 0;
      final y2 = gy < _grid - 1 ? gy + 1 : _grid - 1;
      for (int gx = 0; gx < _grid; gx++) {
        final x0 = gx > 0 ? gx - 1 : 0;
        final x2 = gx < _grid - 1 ? gx + 1 : _grid - 1;
        final sum = src[y0 * _grid + x0] +
            src[y0 * _grid + gx] +
            src[y0 * _grid + x2] +
            src[gy * _grid + x0] +
            src[gy * _grid + gx] +
            src[gy * _grid + x2] +
            src[y2 * _grid + x0] +
            src[y2 * _grid + gx] +
            src[y2 * _grid + x2];
        dst[gy * _grid + gx] = sum ~/ 9;
      }
    }
  }

  /// 3×3 grayscale closing (max then min): fills dark thin handwriting strokes
  /// and notebook ruling lines inside white paper without shifting page edges.
  void _grayClose3x3(Int32List src, Int32List tmp, Int32List dst) {
    for (int gy = 0; gy < _grid; gy++) {
      final y0 = gy > 0 ? gy - 1 : 0;
      final y2 = gy < _grid - 1 ? gy + 1 : _grid - 1;
      for (int gx = 0; gx < _grid; gx++) {
        final x0 = gx > 0 ? gx - 1 : 0;
        final x2 = gx < _grid - 1 ? gx + 1 : _grid - 1;
        var m = src[y0 * _grid + x0];
        var v = src[y0 * _grid + gx];
        if (v > m) m = v;
        v = src[y0 * _grid + x2];
        if (v > m) m = v;
        v = src[gy * _grid + x0];
        if (v > m) m = v;
        v = src[gy * _grid + gx];
        if (v > m) m = v;
        v = src[gy * _grid + x2];
        if (v > m) m = v;
        v = src[y2 * _grid + x0];
        if (v > m) m = v;
        v = src[y2 * _grid + gx];
        if (v > m) m = v;
        v = src[y2 * _grid + x2];
        if (v > m) m = v;
        tmp[gy * _grid + gx] = m;
      }
    }
    for (int gy = 0; gy < _grid; gy++) {
      final y0 = gy > 0 ? gy - 1 : 0;
      final y2 = gy < _grid - 1 ? gy + 1 : _grid - 1;
      for (int gx = 0; gx < _grid; gx++) {
        final x0 = gx > 0 ? gx - 1 : 0;
        final x2 = gx < _grid - 1 ? gx + 1 : _grid - 1;
        var m = tmp[y0 * _grid + x0];
        var v = tmp[y0 * _grid + gx];
        if (v < m) m = v;
        v = tmp[y0 * _grid + x2];
        if (v < m) m = v;
        v = tmp[gy * _grid + x0];
        if (v < m) m = v;
        v = tmp[gy * _grid + gx];
        if (v < m) m = v;
        v = tmp[gy * _grid + x2];
        if (v < m) m = v;
        v = tmp[y2 * _grid + x0];
        if (v < m) m = v;
        v = tmp[y2 * _grid + gx];
        if (v < m) m = v;
        v = tmp[y2 * _grid + x2];
        if (v < m) m = v;
        dst[gy * _grid + gx] = m;
      }
    }
  }

  /// Normalized Sobel gradient magnitude (a step edge of Δ yields ~Δ).
  void _sobelMagnitude(Int32List src, Int32List dst) {
    for (int gy = 0; gy < _grid; gy++) {
      final y0 = gy > 0 ? gy - 1 : 0;
      final y2 = gy < _grid - 1 ? gy + 1 : _grid - 1;
      for (int gx = 0; gx < _grid; gx++) {
        final x0 = gx > 0 ? gx - 1 : 0;
        final x2 = gx < _grid - 1 ? gx + 1 : _grid - 1;
        final tl = src[y0 * _grid + x0];
        final tc = src[y0 * _grid + gx];
        final tr = src[y0 * _grid + x2];
        final ml = src[gy * _grid + x0];
        final mr = src[gy * _grid + x2];
        final bl = src[y2 * _grid + x0];
        final bc = src[y2 * _grid + gx];
        final br = src[y2 * _grid + x2];

        final dx = (-tl + tr - 2 * ml + 2 * mr - bl + br).abs();
        final dy = (-tl - 2 * tc - tr + bl + 2 * bc + br).abs();
        dst[gy * _grid + gx] = (dx + dy) >> 2;
      }
    }
  }

  void _buildIntegral(Int32List src, Int32List integral) {
    const w1 = _grid + 1;
    integral.fillRange(0, w1, 0);
    for (int y = 1; y <= _grid; y++) {
      integral[y * w1] = 0;
      var rowSum = 0;
      final srcRow = (y - 1) * _grid;
      final prevRow = (y - 1) * w1;
      final curRow = y * w1;
      for (int x = 1; x <= _grid; x++) {
        rowSum += src[srcRow + (x - 1)];
        integral[curRow + x] = integral[prevRow + x] + rowSum;
      }
    }
  }

  _Quantiles _outerRingStats(Int32List grid) {
    final border = _borderLuma;
    var n = 0;
    for (int gx = 0; gx < _grid; gx++) {
      border[n++] = grid[gx];
      border[n++] = grid[(_grid - 1) * _grid + gx];
    }
    for (int gy = 1; gy < _grid - 1; gy++) {
      border[n++] = grid[gy * _grid];
      border[n++] = grid[gy * _grid + (_grid - 1)];
    }
    final vals = border.sublist(0, n)..sort();
    return _Quantiles(
      p15: vals[(n * 15) ~/ 100],
      p25: vals[(n * 25) ~/ 100],
      median: vals[n ~/ 2],
      p75: vals[(n * 75) ~/ 100],
      p85: vals[(n * 85) ~/ 100],
    );
  }

  _Quantiles _interiorStats(Int32List grid) {
    const lo = _grid ~/ 6;
    const hi = _grid - lo;
    var n = 0;
    for (int gy = lo; gy < hi; gy++) {
      final row = gy * _grid;
      for (int gx = lo; gx < hi; gx++) {
        _coreLuma[n++] = grid[row + gx];
      }
    }
    final vals = _coreLuma.sublist(0, n)..sort();
    return _Quantiles(
      p15: vals[(n * 15) ~/ 100],
      p25: vals[(n * 25) ~/ 100],
      median: vals[n ~/ 2],
      p75: vals[(n * 75) ~/ 100],
      p85: vals[(n * 85) ~/ 100],
    );
  }

  int _otsuThreshold(Int32List grid) {
    _hist.fillRange(0, 256, 0);
    var weightedTotal = 0.0;
    for (int i = 0; i < _cellCount; i++) {
      final v = grid[i].clamp(0, 255);
      _hist[v]++;
      weightedTotal += v;
    }
    var sumBelow = 0.0;
    var countBelow = 0;
    var bestVar = -1.0;
    var threshold = 127;
    for (int t = 0; t < 256; t++) {
      countBelow += _hist[t];
      if (countBelow == 0) continue;
      final countAbove = _cellCount - countBelow;
      if (countAbove == 0) break;
      sumBelow += t * _hist[t];
      final meanBelow = sumBelow / countBelow;
      final meanAbove = (weightedTotal - sumBelow) / countAbove;
      final diff = meanBelow - meanAbove;
      final variance = countBelow * countAbove * diff * diff;
      if (variance > bestVar) {
        bestVar = variance;
        threshold = t;
      }
    }
    return threshold;
  }

  /// Flood-fills from the frame border through non-edge cells (`mask == 0`).
  /// Any cell NOT reached from the border is enclosed inside a closed edge loop
  /// and becomes foreground (`1`); border-reachable cells become background (`0`).
  void _fillEnclosedInterior(Uint8List edgeMask) {
    final visited = _scratch;
    visited.fillRange(0, _cellCount, 0);
    int head = 0;
    int tail = 0;

    void enqueue(int idx) {
      if (edgeMask[idx] != 0 || visited[idx] != 0) return;
      visited[idx] = 1;
      _queue[tail++] = idx;
    }

    for (int gx = 0; gx < _grid; gx++) {
      enqueue(gx);
      enqueue((_grid - 1) * _grid + gx);
    }
    for (int gy = 1; gy < _grid - 1; gy++) {
      enqueue(gy * _grid);
      enqueue(gy * _grid + (_grid - 1));
    }

    while (head < tail) {
      final i = _queue[head++];
      final gx = i % _grid;
      final gy = i ~/ _grid;
      if (gx > 0) enqueue(i - 1);
      if (gx < _grid - 1) enqueue(i + 1);
      if (gy > 0) enqueue(i - _grid);
      if (gy < _grid - 1) enqueue(i + _grid);
    }

    for (int i = 0; i < _cellCount; i++) {
      edgeMask[i] = visited[i] == 0 ? 1 : 0;
    }
  }

  bool _isLabelBoundary(int labelId, int gx, int gy) {
    for (int dy = -1; dy <= 1; dy++) {
      for (int dx = -1; dx <= 1; dx++) {
        if (dx == 0 && dy == 0) continue;
        final x = gx + dx;
        final y = gy + dy;
        if (x < 0 || x >= _grid || y < 0 || y >= _grid) return true;
        if (_labels[y * _grid + x] != labelId) return true;
      }
    }
    return false;
  }

  void _dilate(Uint8List src, Uint8List dst) {
    for (int gy = 0; gy < _grid; gy++) {
      for (int gx = 0; gx < _grid; gx++) {
        var v = 0;
        for (int dy = -1; dy <= 1 && v == 0; dy++) {
          final y = gy + dy;
          if (y < 0 || y >= _grid) continue;
          for (int dx = -1; dx <= 1; dx++) {
            final x = gx + dx;
            if (x < 0 || x >= _grid) continue;
            if (src[y * _grid + x] != 0) {
              v = 1;
              break;
            }
          }
        }
        dst[gy * _grid + gx] = v;
      }
    }
  }

  void _erode(Uint8List src, Uint8List dst) {
    for (int gy = 0; gy < _grid; gy++) {
      for (int gx = 0; gx < _grid; gx++) {
        var v = src[gy * _grid + gx] == 0 ? 0 : 1;
        if (v == 0) {
          dst[gy * _grid + gx] = 0;
          continue;
        }
        for (int dy = -1; dy <= 1 && v == 1; dy++) {
          final y = gy + dy;
          if (y < 0 || y >= _grid) continue;
          for (int dx = -1; dx <= 1; dx++) {
            final x = gx + dx;
            if (x < 0 || x >= _grid) continue;
            if (src[y * _grid + x] == 0) {
              v = 0;
              break;
            }
          }
        }
        dst[gy * _grid + gx] = v;
      }
    }
  }

  /// Flood-labels all 4-connected components in [mask] into `_labels` and
  /// returns them sorted largest-first.
  List<({int label, int count})> _labelComponents(Uint8List mask) {
    _labels.fillRange(0, _cellCount, 0);
    final result = <({int label, int count})>[];
    var nextLabel = 0;

    for (int start = 0; start < _cellCount; start++) {
      if (mask[start] == 0 || _labels[start] != 0) continue;
      nextLabel++;
      var count = 0;
      var head = 0;
      var tail = 0;
      _queue[tail++] = start;
      _labels[start] = nextLabel;

      while (head < tail) {
        final i = _queue[head++];
        count++;
        final gx = i % _grid;
        final gy = i ~/ _grid;
        if (gx > 0 && mask[i - 1] != 0 && _labels[i - 1] == 0) {
          _labels[i - 1] = nextLabel;
          _queue[tail++] = i - 1;
        }
        if (gx < _grid - 1 && mask[i + 1] != 0 && _labels[i + 1] == 0) {
          _labels[i + 1] = nextLabel;
          _queue[tail++] = i + 1;
        }
        if (gy > 0 && mask[i - _grid] != 0 && _labels[i - _grid] == 0) {
          _labels[i - _grid] = nextLabel;
          _queue[tail++] = i - _grid;
        }
        if (gy < _grid - 1 && mask[i + _grid] != 0 && _labels[i + _grid] == 0) {
          _labels[i + _grid] = nextLabel;
          _queue[tail++] = i + _grid;
        }
      }
      result.add((label: nextLabel, count: count));
    }

    result.sort((a, b) => b.count.compareTo(a.count));
    return result;
  }
}

class _Quantiles {
  const _Quantiles({
    required this.p15,
    required this.p25,
    required this.median,
    required this.p75,
    required this.p85,
  });

  final int p15;
  final int p25;
  final int median;
  final int p75;
  final int p85;
}

class _EdgeSupport {
  const _EdgeSupport({
    required this.borderSides,
    required this.supportedSides,
    required this.softSupportedSides,
    required this.meanStrength,
  });

  final int borderSides;
  final int supportedSides;
  final int softSupportedSides;
  final double meanStrength;
}

class _DocumentShape {
  const _DocumentShape(this.bounds, this.corners, this.confidence, this.score);

  final Rect bounds;
  final List<Offset> corners;
  final double confidence;
  final double score;
}
