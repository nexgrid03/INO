import 'dart:math' as math;
import 'dart:ui' show Offset;

import '../models/document_frame_reading.dart';
import '../models/scan_models.dart';

/// Legacy source tag kept for backward compatibility with existing callers/tests.
/// New code should pass [DocumentFrameReading] with [DocumentDetectionSource].
enum DetectionEngineSource {
  native,
  localFallback,
}

/// Output of feeding one frame reading into [DocumentDetectionTracker].
///
/// Invariants:
/// - Whenever [state] is [ScannerState.idle] or [ScannerState.detecting],
///   [corners] is strictly `null` so unconfirmed single-frame false positives,
///   revalidating jumps/source switches, and stale lost detections are never
///   painted on the overlay or passed to capture.
/// - Whenever [state] is [ScannerState.documentDetected] or
///   [ScannerState.readyToScan], [corners] is a validated, clockwise-ordered,
///   4-point upright normalized quad `(0..1)`.
/// - Manual-only shutter: this tracker NEVER triggers automatic capture.
class DocumentTrackingDecision {
  const DocumentTrackingDecision({
    required this.state,
    required this.corners,
    required this.detectionSource,
    this.source,
    this.isNewDetection = false,
    this.isMissedFrame = false,
    this.isSkippedBusy = false,
    this.isUnavailable = false,
    this.isBlurry = false,
    this.isPoorLighting = false,
    this.revalidated = false,
  });

  final ScannerState state;
  final List<Offset>? corners;

  /// Concrete platform detection source of the active/pending reading.
  final DocumentDetectionSource detectionSource;

  /// Legacy coarse source accessor kept for existing callers/tests.
  final DetectionEngineSource? source;

  /// True on the exact transition frame into [ScannerState.documentDetected].
  final bool isNewDetection;

  /// True when the latest frame had no valid candidate (either holding briefly
  /// across transient loss or reset to idle).
  final bool isMissedFrame;

  /// True when the frame was skipped due to native backpressure (state held
  /// unchanged without incrementing missed-frame counters).
  final bool isSkippedBusy;

  /// True when the detection engine reported unavailable/failed.
  final bool isUnavailable;

  /// True when native sharpness metric fell below [DocumentDetectionTracker.minSharpness].
  final bool isBlurry;

  /// True when native luminance metric fell outside exposure bounds.
  final bool isPoorLighting;

  /// True when a sudden corner jump or detection-source switch cleared the old
  /// lock and entered fresh confirmation.
  final bool revalidated;

  bool get hasActiveDocument =>
      corners != null &&
      corners!.length == 4 &&
      (state == ScannerState.documentDetected ||
          state == ScannerState.readyToScan);
}

/// Unified cross-platform (Android + iOS) geometric validator, quality gate,
/// confirmation state machine, corner smoother, and stale-corner guard.
///
/// Enforces one consistent tracking policy across Android and iOS:
/// 1. Multi-frame spatially-consistent confirmation before showing a boundary.
/// 2. Tolerates occasional missed frames without flickering.
/// 3. Ignores `skippedBusy` frames without incrementing missed-frame counters.
/// 4. Revalidates on sudden corner jumps or detection-source switches so an
///    unrelated object can never inherit the previous document lock.
/// 5. Gates new locks on native sharpness/brightness metrics when available,
///    without ever permanently hiding a document once frames clear up.
/// 6. Clears stale boundaries promptly on genuine detection loss or reset.
/// 7. Strictly manual-only: never triggers automatic photography.
class DocumentDetectionTracker {
  DocumentDetectionTracker({
    this.minConfidence = 0.36,
    this.minArea = 0.065,
    this.maxArea = 0.96,
    this.minEdgeLength = 0.14,
    this.minAspectRatio = 0.34,
    this.maxAspectRatio = 2.90,
    this.maxCornerCosine = 0.56,
    this.minSharpness = 32.0,
    this.minBrightness = 22.0,
    this.maxBrightness = 248.0,
    this.confirmFrames = 2,
    this.confirmMissTolerance = 1,
    this.maxMissedFrames = 4,
    this.deadbandDistance = 0.014,
    this.snapJumpDistance = 0.16,
    this.steadyMovementLimit = 0.025,
    this.steadyHoldDuration = const Duration(milliseconds: 420),
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  final double minConfidence;
  final double minArea;
  final double maxArea;
  final double minEdgeLength;
  final double minAspectRatio;
  final double maxAspectRatio;
  final double maxCornerCosine;
  final double minSharpness;
  final double minBrightness;
  final double maxBrightness;
  final int confirmFrames;
  final int confirmMissTolerance;
  final int maxMissedFrames;
  final double deadbandDistance;
  final double snapJumpDistance;
  final double steadyMovementLimit;
  final Duration steadyHoldDuration;
  final DateTime Function() _now;

  ScannerState _state = ScannerState.idle;
  List<Offset>? _smoothedCorners;
  List<Offset>? _prevRawCorners;
  DocumentDetectionSource _activeSource = DocumentDetectionSource.none;
  int _confirmHits = 0;
  int _confirmMisses = 0;
  int _missedFrames = 0;
  DateTime? _steadySince;
  bool _lastBlurry = false;
  bool _lastPoorLighting = false;

  ScannerState get state => _state;
  DocumentDetectionSource get activeSource => _activeSource;

  List<Offset>? get activeCorners =>
      (_state == ScannerState.documentDetected ||
              _state == ScannerState.readyToScan)
          ? _smoothedCorners
          : null;

  /// Clears all tracking and smoothing state immediately so stale corners from
  /// a previous page, capture, pause, or orientation change can never reappear.
  void reset() {
    _state = ScannerState.idle;
    _smoothedCorners = null;
    _prevRawCorners = null;
    _activeSource = DocumentDetectionSource.none;
    _confirmHits = 0;
    _confirmMisses = 0;
    _missedFrames = 0;
    _steadySince = null;
    _lastBlurry = false;
    _lastPoorLighting = false;
  }

  /// Validates that [corners] represents a geometrically plausible document
  /// quadrilateral in normalized `(0..1)` upright space.
  static bool isValidDocumentQuad(
    List<Offset>? corners, {
    double minArea = 0.065,
    double maxArea = 0.96,
    double minEdgeLength = 0.14,
    double minAspectRatio = 0.34,
    double maxAspectRatio = 2.90,
    double maxCornerCosine = 0.56,
  }) {
    if (corners == null || corners.length != 4) return false;
    for (final p in corners) {
      if (!p.dx.isFinite || !p.dy.isFinite) return false;
      if (p.dx < -0.02 || p.dx > 1.02 || p.dy < -0.02 || p.dy > 1.02) {
        return false;
      }
    }

    final clamped = [
      for (final p in corners)
        Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0)),
    ];
    final ordered = orderClockwise(clamped);
    if (!isConvexQuad(ordered)) return false;

    final area = polygonArea(ordered);
    if (area < minArea || area > maxArea) return false;

    // Reject a full-viewport frame box (all 4 sides flush with camera edges)
    // which typically indicates a wall, table, or blank surface filling the view.
    var minX = 1.0, maxX = 0.0, minY = 1.0, maxY = 0.0;
    for (final p in ordered) {
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
      if (p.dy < minY) minY = p.dy;
      if (p.dy > maxY) maxY = p.dy;
    }
    if (minX <= 0.015 && maxX >= 0.985 && minY <= 0.015 && maxY >= 0.985) {
      return false;
    }

    final topW = (ordered[1] - ordered[0]).distance;
    final bottomW = (ordered[2] - ordered[3]).distance;
    final leftH = (ordered[3] - ordered[0]).distance;
    final rightH = (ordered[2] - ordered[1]).distance;
    final avgW = (topW + bottomW) / 2.0;
    final avgH = (leftH + rightH) / 2.0;
    if (avgW < minEdgeLength || avgH < minEdgeLength) return false;
    // Reject collapsed single edges (triangular / bow-tie shapes).
    if (math.min(topW, bottomW) < minEdgeLength * 0.45 ||
        math.min(leftH, rightH) < minEdgeLength * 0.45) {
      return false;
    }

    final aspect = avgW / avgH;
    if (aspect < minAspectRatio || aspect > maxAspectRatio) return false;

    if (quadMaxCornerCosine(ordered) > maxCornerCosine) return false;

    return true;
  }

  /// Primary unified cross-platform entry point consuming [DocumentFrameReading].
  DocumentTrackingDecision addReading(DocumentFrameReading reading) {
    // 1) Busy/skipped frame: preserve state verbatim without penalizing misses
    //    or resetting confirmation/steadiness.
    if (reading.isSkippedBusy) {
      return _holdCurrent(isSkippedBusy: true);
    }

    // 2) Unavailable engine: do not interpret as proof that no document exists;
    //    preserve current state and flag unavailability for caller fallback.
    if (reading.isUnavailable) {
      return _holdCurrent(isUnavailable: true);
    }

    final bool isBlurry =
        reading.sharpness != null && reading.sharpness! < minSharpness;
    final bool isPoorLighting = reading.brightness != null &&
        (reading.brightness! < minBrightness ||
            reading.brightness! > maxBrightness);
    _lastBlurry = isBlurry;
    _lastPoorLighting = isPoorLighting;

    // Confidence is enforced ONLY when the engine actually provides one.
    final bool confidenceOk =
        reading.confidence == null || reading.confidence! >= minConfidence;
    final bool valid = reading.hasValidCornerCount &&
        confidenceOk &&
        isValidDocumentQuad(
          reading.corners,
          minArea: minArea,
          maxArea: maxArea,
          minEdgeLength: minEdgeLength,
          minAspectRatio: minAspectRatio,
          maxAspectRatio: maxAspectRatio,
          maxCornerCosine: maxCornerCosine,
        );

    if (!valid) {
      return _onMissedFrame(isBlurry: isBlurry, isPoorLighting: isPoorLighting);
    }

    final now = _now();
    final clamped = [
      for (final p in reading.corners!)
        Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0)),
    ];
    final ordered = orderClockwise(clamped);

    final bool wasLocked = _state == ScannerState.documentDetected ||
        _state == ScannerState.readyToScan;
    final bool sourceChanged = _activeSource != DocumentDetectionSource.none &&
        reading.source != _activeSource;

    // 3) Measure displacement relative to current tracked quad (when present).
    List<Offset> alignedToPrev = ordered;
    double rawMovement = 0.0;
    double maxCornerJump = 0.0;
    if (_prevRawCorners != null) {
      alignedToPrev = alignCorners(_prevRawCorners!, ordered);
      rawMovement = meanDistance(_prevRawCorners!, alignedToPrev);
      maxCornerJump = maxDistance(_prevRawCorners!, alignedToPrev);
    } else if (_smoothedCorners != null) {
      alignedToPrev = alignCorners(_smoothedCorners!, ordered);
      rawMovement = meanDistance(_smoothedCorners!, alignedToPrev);
      maxCornerJump = maxDistance(_smoothedCorners!, alignedToPrev);
    }

    final bool suddenJump =
        (_smoothedCorners != null || _prevRawCorners != null) &&
            maxCornerJump > snapJumpDistance;

    // 4) Revalidate when switching detection sources OR when corners suddenly
    //    jump to a different region, so an unrelated object can NEVER inherit
    //    the previous document lock or trigger diagonal cross-screen gliders.
    //    Android exception: an engine handover between OpenCV and localFallback
    //    onto the SAME page (corners agree within engineAgreementDistance) keeps
    //    the lock and steady timer instead of flashing/dropping the blue border.
    //    iOS uses a single Vision engine, so its behaviour is unchanged.
    final bool isAndroidEnginePair =
        (_activeSource == DocumentDetectionSource.androidNativeOpenCv &&
                reading.source == DocumentDetectionSource.localFallback) ||
            (_activeSource == DocumentDetectionSource.localFallback &&
                reading.source == DocumentDetectionSource.androidNativeOpenCv);
    final bool samePageSwitch = sourceChanged &&
        isAndroidEnginePair &&
        !suddenJump &&
        (_smoothedCorners != null || _prevRawCorners != null) &&
        rawMovement <= engineAgreementDistance;
    final bool engineHandover = wasLocked && samePageSwitch;
    if (samePageSwitch) {
      // The two Android engines pad differently; don't count that offset as movement.
      rawMovement = 0.0;
    }
    if (wasLocked && ((sourceChanged && !engineHandover) || suddenJump)) {
      _missedFrames = 0;
      _confirmMisses = 0;
      _steadySince = null;
      _activeSource = reading.source;
      _state = ScannerState.detecting;
      if (isBlurry || isPoorLighting) {
        _confirmHits = 0;
        _smoothedCorners = null;
        _prevRawCorners = null;
      } else {
        _confirmHits = 1;
        _smoothedCorners = ordered;
        _prevRawCorners = ordered;
      }
      return DocumentTrackingDecision(
        state: _state,
        corners: null,
        detectionSource: _activeSource,
        source: _toLegacySource(_activeSource),
        isBlurry: isBlurry,
        isPoorLighting: isPoorLighting,
        revalidated: true,
      );
    }

    // 5) Confirmation phase (`idle` / `detecting`):
    //    - A blurry or badly exposed frame must NOT establish a new lock.
    //    - Consecutive hits must come from the same source and stay spatially
    //      consistent (within `snapJumpDistance`), otherwise confirmation
    //      restarts on the new candidate.
    if (!wasLocked) {
      if (isBlurry || isPoorLighting) {
        // Hold without confirming; as soon as frames clear up, confirmation
        // proceeds normally (never permanently hides a document).
        _steadySince = null;
        return DocumentTrackingDecision(
          state: _state,
          corners: null,
          detectionSource: reading.source,
          source: _toLegacySource(reading.source),
          isBlurry: isBlurry,
          isPoorLighting: isPoorLighting,
        );
      }

      _missedFrames = 0;
      _confirmMisses = 0;

      if ((sourceChanged && !samePageSwitch) ||
          suddenJump ||
          _smoothedCorners == null) {
        _activeSource = reading.source;
        _smoothedCorners = ordered;
        _prevRawCorners = ordered;
        _confirmHits = 1;
      } else {
        final alignedToSmooth = alignCorners(_smoothedCorners!, ordered);
        final smoothDist = meanDistance(_smoothedCorners!, alignedToSmooth);
        if (smoothDist >= deadbandDistance) {
          _smoothedCorners = [
            for (int i = 0; i < 4; i++)
              Offset.lerp(_smoothedCorners![i], alignedToSmooth[i], 0.45)!,
          ];
        }
        _prevRawCorners = alignedToPrev;
        _activeSource = reading.source;
        _confirmHits++;
      }

      if (_confirmHits >= confirmFrames) {
        _state = ScannerState.documentDetected;
        _steadySince = rawMovement <= steadyMovementLimit ? now : null;
        return DocumentTrackingDecision(
          state: _state,
          corners: List<Offset>.unmodifiable(_smoothedCorners!),
          detectionSource: _activeSource,
          source: _toLegacySource(_activeSource),
          isNewDetection: true,
        );
      }

      _state = ScannerState.detecting;
      return DocumentTrackingDecision(
        state: _state,
        corners: null,
        detectionSource: _activeSource,
        source: _toLegacySource(_activeSource),
      );
    }

    // 6) Locked tracking phase (`documentDetected` / `readyToScan`):
    _missedFrames = 0;
    _confirmMisses = 0;
    _activeSource = reading.source;
    _prevRawCorners = alignedToPrev;

    if (_smoothedCorners == null) {
      _smoothedCorners = alignedToPrev;
    } else {
      final alignedToSmooth = alignCorners(_smoothedCorners!, alignedToPrev);
      final smoothDist = meanDistance(_smoothedCorners!, alignedToSmooth);
      if (smoothDist >= deadbandDistance) {
        final alpha = rawMovement <= steadyMovementLimit ? 0.28 : 0.50;
        _smoothedCorners = [
          for (int i = 0; i < 4; i++)
            Offset.lerp(_smoothedCorners![i], alignedToSmooth[i], alpha)!,
        ];
      }
    }

    final bool isSteady =
        !isBlurry && !isPoorLighting && rawMovement <= steadyMovementLimit;
    if (isSteady) {
      _steadySince ??= now;
      if (now.difference(_steadySince!) >= steadyHoldDuration) {
        _state = ScannerState.readyToScan;
      } else {
        _state = ScannerState.documentDetected;
      }
    } else {
      _steadySince = null;
      _state = ScannerState.documentDetected;
    }

    return DocumentTrackingDecision(
      state: _state,
      corners: List<Offset>.unmodifiable(_smoothedCorners!),
      detectionSource: _activeSource,
      source: _toLegacySource(_activeSource),
      isBlurry: isBlurry,
      isPoorLighting: isPoorLighting,
    );
  }

  /// Backward-compatible wrapper around [addReading] for callers/tests passing
  /// raw corners and [DetectionEngineSource].
  DocumentTrackingDecision addFrame({
    required List<Offset>? corners,
    required double confidence,
    DetectionEngineSource source = DetectionEngineSource.native,
  }) {
    final mappedSource = source == DetectionEngineSource.native
        ? DocumentDetectionSource.androidNativeOpenCv
        : DocumentDetectionSource.localFallback;
    if (corners == null || corners.length != 4) {
      return addReading(DocumentFrameReading.empty(source: mappedSource));
    }
    return addReading(
      DocumentFrameReading.detected(
        corners: corners,
        source: mappedSource,
        confidence: confidence,
      ),
    );
  }

  DocumentTrackingDecision _holdCurrent({
    bool isSkippedBusy = false,
    bool isUnavailable = false,
  }) {
    final active = activeCorners;
    return DocumentTrackingDecision(
      state: _state,
      corners: active == null ? null : List<Offset>.unmodifiable(active),
      detectionSource: _activeSource,
      source: _toLegacySource(_activeSource),
      isSkippedBusy: isSkippedBusy,
      isUnavailable: isUnavailable,
      isBlurry: _lastBlurry,
      isPoorLighting: _lastPoorLighting,
    );
  }

  DocumentTrackingDecision _onMissedFrame({
    required bool isBlurry,
    required bool isPoorLighting,
  }) {
    _steadySince = null;
    _prevRawCorners = null;

    if (_state == ScannerState.idle || _state == ScannerState.detecting) {
      if (_confirmHits > 0 && _confirmMisses < confirmMissTolerance) {
        _confirmMisses++;
        return DocumentTrackingDecision(
          state: _state,
          corners: null,
          detectionSource: _activeSource,
          source: _toLegacySource(_activeSource),
          isMissedFrame: true,
          isBlurry: isBlurry,
          isPoorLighting: isPoorLighting,
        );
      }
      reset();
      return DocumentTrackingDecision(
        state: ScannerState.idle,
        corners: null,
        detectionSource: DocumentDetectionSource.none,
        source: null,
        isMissedFrame: true,
        isBlurry: isBlurry,
        isPoorLighting: isPoorLighting,
      );
    }

    // Currently locked (`documentDetected` or `readyToScan`).
    _missedFrames++;
    if (_missedFrames >= maxMissedFrames || _smoothedCorners == null) {
      reset();
      return DocumentTrackingDecision(
        state: ScannerState.idle,
        corners: null,
        detectionSource: DocumentDetectionSource.none,
        source: null,
        isMissedFrame: true,
        isBlurry: isBlurry,
        isPoorLighting: isPoorLighting,
      );
    }

    _state = ScannerState.documentDetected;
    return DocumentTrackingDecision(
      state: _state,
      corners: List<Offset>.unmodifiable(_smoothedCorners!),
      detectionSource: _activeSource,
      source: _toLegacySource(_activeSource),
      isMissedFrame: true,
      isBlurry: isBlurry,
      isPoorLighting: isPoorLighting,
    );
  }

  static DetectionEngineSource? _toLegacySource(DocumentDetectionSource src) {
    switch (src) {
      case DocumentDetectionSource.androidNativeOpenCv:
      case DocumentDetectionSource.iosVisionSegmentation:
      case DocumentDetectionSource.iosVisionRectangle:
        return DetectionEngineSource.native;
      case DocumentDetectionSource.localFallback:
        return DetectionEngineSource.localFallback;
      case DocumentDetectionSource.none:
        return null;
    }
  }

  /// Orders 4 points clockwise in screen/image space starting at Top-Left
  /// (smallest `x + y`).
  static List<Offset> orderClockwise(List<Offset> corners) {
    if (corners.length != 4) return corners;
    final cx =
        (corners[0].dx + corners[1].dx + corners[2].dx + corners[3].dx) / 4.0;
    final cy =
        (corners[0].dy + corners[1].dy + corners[2].dy + corners[3].dy) / 4.0;
    final sorted = List<Offset>.from(corners)
      ..sort((a, b) {
        final angleA = math.atan2(a.dy - cy, a.dx - cx);
        final angleB = math.atan2(b.dy - cy, b.dx - cx);
        return angleA.compareTo(angleB);
      });

    var tlIndex = 0;
    var minSum = double.infinity;
    for (int i = 0; i < 4; i++) {
      final sum = sorted[i].dx + sorted[i].dy;
      if (sum < minSum) {
        minSum = sum;
        tlIndex = i;
      }
    }
    return [
      sorted[tlIndex],
      sorted[(tlIndex + 1) % 4],
      sorted[(tlIndex + 2) % 4],
      sorted[(tlIndex + 3) % 4],
    ];
  }

  /// Cyclic shift of [candidate] minimizing squared distance to [reference].
  static List<Offset> alignCorners(
    List<Offset> reference,
    List<Offset> candidate,
  ) {
    if (reference.length != 4 || candidate.length != 4) return candidate;
    var bestDist = double.infinity;
    var bestShift = 0;
    for (int shift = 0; shift < 4; shift++) {
      var d = 0.0;
      for (int i = 0; i < 4; i++) {
        d += (reference[i] - candidate[(i + shift) % 4]).distanceSquared;
      }
      if (d < bestDist) {
        bestDist = d;
        bestShift = shift;
      }
    }
    return [for (int i = 0; i < 4; i++) candidate[(i + bestShift) % 4]];
  }

  static double polygonArea(List<Offset> q) {
    if (q.length != 4) return 0;
    var sum = 0.0;
    for (int i = 0; i < 4; i++) {
      final a = q[i];
      final b = q[(i + 1) % 4];
      sum += a.dx * b.dy - b.dx * a.dy;
    }
    return sum.abs() / 2.0;
  }

  static bool isConvexQuad(List<Offset> q) {
    if (q.length != 4) return false;
    bool? prevPos;
    for (int i = 0; i < 4; i++) {
      final a = q[i];
      final b = q[(i + 1) % 4];
      final c = q[(i + 2) % 4];
      final cross =
          (b.dx - a.dx) * (c.dy - b.dy) - (b.dy - a.dy) * (c.dx - b.dx);
      if (cross.abs() < 1e-8) return false;
      final pos = cross > 0;
      if (prevPos != null && pos != prevPos) return false;
      prevPos = pos;
    }
    return prevPos != null;
  }

  /// Largest `|cos(angle)|` across all 4 corners (0 = right angle, 1 = flat).
  static double quadMaxCornerCosine(List<Offset> q) {
    if (q.length != 4) return 1.0;
    var maxCos = 0.0;
    for (int i = 0; i < 4; i++) {
      final p0 = q[i];
      final p1 = q[(i + 1) % 4];
      final p2 = q[(i + 3) % 4];
      final dx1 = p1.dx - p0.dx;
      final dy1 = p1.dy - p0.dy;
      final dx2 = p2.dx - p0.dx;
      final dy2 = p2.dy - p0.dy;
      final denom = math.sqrt((dx1 * dx1 + dy1 * dy1) * (dx2 * dx2 + dy2 * dy2));
      final cos = denom > 1e-9 ? ((dx1 * dx2 + dy1 * dy2) / denom).abs() : 1.0;
      if (cos > maxCos) maxCos = cos;
    }
    return maxCos;
  }

  static double meanDistance(List<Offset> a, List<Offset> b) {
    var sum = 0.0;
    for (int i = 0; i < 4; i++) {
      sum += (a[i] - b[i]).distance;
    }
    return sum / 4.0;
  }

  static double maxDistance(List<Offset> a, List<Offset> b) {
    var m = 0.0;
    for (int i = 0; i < 4; i++) {
      final d = (a[i] - b[i]).distance;
      if (d > m) m = d;
    }
    return m;
  }

  /// Mean corner distance under which two Android engines are taken to be
  /// outlining the same page (local fallback pads its quad on an 80-cell grid,
  /// so its corners sit slightly off OpenCV's even on the same sheet).
  static const double engineAgreementDistance = 0.06;

  /// Consecutive disagreeing native hits needed before Android OpenCV may take
  /// over a lock held by the local fallback detector.
  static const int nativeTakeOverHits = 2;

  /// True when [native] outlines the same page as the current [lock].
  static bool nativeAgreesWithLock(List<Offset> lock, List<Offset> native) {
    if (lock.length != 4 || native.length != 4) return false;
    final aligned = alignCorners(lock, orderClockwise(native));
    return meanDistance(lock, aligned) <= engineAgreementDistance;
  }

  /// Android hybrid arbitration: decides whether a native OpenCV detection
  /// should replace the current lock.
  ///
  /// Native may always take over when nothing is locked, or when native itself
  /// holds the lock. When the local fallback holds it, a native hit that agrees
  /// adds nothing (and switching engines would churn tracking), and a
  /// disagreeing hit only wins once it repeats [nativeTakeOverHits] times in a
  /// row, so one stray OpenCV contour on a white table can't steal the page.
  static bool shouldNativeTakeOver({
    required DocumentDetectionSource activeSource,
    required List<Offset>? activeCorners,
    required List<Offset>? nativeCorners,
    required int disagreeStreak,
  }) {
    if (activeCorners == null ||
        activeSource != DocumentDetectionSource.localFallback) {
      return true;
    }
    if (nativeCorners == null || nativeCorners.length != 4) return false;
    if (nativeAgreesWithLock(activeCorners, nativeCorners)) return false;
    return disagreeStreak + 1 >= nativeTakeOverHits;
  }
}
