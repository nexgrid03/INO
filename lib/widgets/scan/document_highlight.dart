import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show DeviceOrientation;

import '../../screens/scan/scan_theme.dart';
import 'scanner_overlay.dart' show ScanOverlayState;

/// The blue outline that traces the document the camera is actually looking at,
/// painted over the live preview.
///
/// [corners] carries the detector's latest reading as four points - top-left,
/// top-right, bottom-right, bottom-left - normalised to the analysis camera
/// frame (0..1). Each corner is rotated into display space with [quarterTurns]
/// / [mirror], aligned from [analysisSize] to [sourceSize] when the camera
/// preview and image-analysis streams have different aspect ratios, and
/// projected through the preview's exact `BoxFit.cover` fit into the viewport.
///
/// Listens to [corners] directly so live updates only repaint this overlay
/// without rebuilding the camera preview. Purely decorative (never intercepts
/// touches).
class DocumentHighlight extends StatefulWidget {
  const DocumentHighlight({
    super.key,
    required this.corners,
    required this.state,
    required this.sourceSize,
    this.analysisSize,
    this.quarterTurns = 1,
    this.mirror = false,
  });

  /// Latest document quad in normalised coordinates (TL, TR, BR, BL), or null
  /// when no valid document is locked.
  final ValueListenable<List<Offset>?> corners;

  /// Drives the outline's weight and colour: blue once detected, brighter and
  /// heavier when held steady and aligned.
  final ScanOverlayState state;

  /// The preview's un-cropped upright display size (matching `_CoverCameraPreview`),
  /// used to reproduce the preview's `BoxFit.cover` crop.
  final Size sourceSize;

  /// Actual upright dimensions of the camera analysis frame (`CameraImage`) when
  /// known. When its aspect ratio differs from [sourceSize] (e.g. `4:3` analysis
  /// vs `16:9` preview on CameraX/AVFoundation), corners are center-mapped into
  /// preview coordinates before `BoxFit.cover` projection.
  final Size? analysisSize;

  /// Clockwise quarter turns mapping input coordinates onto upright display space
  /// (`0` when corners are already upright).
  final int quarterTurns;

  /// Horizontal flip for a mirrored front-facing preview.
  final bool mirror;

  @override
  State<DocumentHighlight> createState() => _DocumentHighlightState();
}

class _DocumentHighlightState extends State<DocumentHighlight>
    with TickerProviderStateMixin {
  /// Maximum per-corner displacement allowed to animate smoothly with `_move`.
  /// Larger jumps represent a different object or sharp reframe and MUST snap
  /// cleanly instead of interpolating diagonal lines across the preview.
  static const double _kMaxGlideCornerJump = 0.16;

  /// Fades the outline in when a document appears and out when it is lost.
  late final AnimationController _reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
    reverseDuration: const Duration(milliseconds: 340),
  );

  /// Eases `documentDetected` → `readyToScan` (brighter, heavier).
  late final AnimationController _lock = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
  );

  /// Glides the outline smoothly between successive tracking readings for the
  /// same document (never across unrelated jumps).
  late final AnimationController _move = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 160),
    value: 1,
  );

  List<Offset>? _from;
  List<Offset>? _to;

  @override
  void initState() {
    super.initState();
    _reveal.addStatusListener(_onRevealStatus);
    widget.corners.addListener(_onCorners);
    _onCorners();
    _syncLock();
  }

  void _onRevealStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed) {
      // Clear cached endpoints once faded out so stale corners can never be
      // interpolated back onto screen when a new document enters.
      _from = null;
      _to = null;
    }
  }

  @override
  void didUpdateWidget(covariant DocumentHighlight old) {
    super.didUpdateWidget(old);
    if (widget.corners != old.corners) {
      old.corners.removeListener(_onCorners);
      widget.corners.addListener(_onCorners);
      _onCorners();
    }
    if (widget.state != old.state) _syncLock();
  }

  @override
  void dispose() {
    _reveal.removeStatusListener(_onRevealStatus);
    widget.corners.removeListener(_onCorners);
    _reveal.dispose();
    _lock.dispose();
    _move.dispose();
    super.dispose();
  }

  void _onCorners() {
    final next = widget.corners.value;
    if (next == null || next.length != 4) {
      if (_reveal.value != 0) _reveal.reverse();
      return;
    }

    // Always re-reveal immediately if a fade-out was in progress — even when
    // the re-acquired quad sits at almost the same coordinates (otherwise the
    // deadband early return below would let `_reveal` finish reversing to 0
    // and hide the overlay while valid corners exist).
    if (_reveal.status != AnimationStatus.completed &&
        _reveal.status != AnimationStatus.forward) {
      _reveal.forward();
    }

    final current = _reveal.value == 0 ? null : _quadNow();
    if (current != null && current.length == 4) {
      final aligned = _alignQuad(current, next);
      var maxCornerJump = 0.0;
      var totalDist = 0.0;
      for (int i = 0; i < 4; i++) {
        final d = (current[i] - aligned[i]).distance;
        totalDist += d;
        if (d > maxCornerJump) maxCornerJump = d;
      }

      // Large jump = different object or sharp reframe: snap immediately
      // without gliding so diagonal cross-screen lines can never appear.
      if (maxCornerJump > _kMaxGlideCornerJump) {
        _from = null;
        _to = next;
        _move.value = 1;
        return;
      }

      // Skip re-animating tiny jitter once fully revealed.
      if (totalDist / 4.0 < 0.015 && _reveal.status == AnimationStatus.completed) {
        _from = aligned;
        _to = aligned;
        _move.value = 1;
        return;
      }

      _from = current;
      _to = aligned;
      _move
        ..value = 0
        ..duration = const Duration(milliseconds: 160)
        ..forward();
    } else {
      // Fresh quad after faded-out/empty state: place cleanly without sliding
      // from stale coordinates.
      _from = null;
      _to = next;
      _move.value = 1;
    }
  }

  static List<Offset> _alignQuad(List<Offset> prev, List<Offset> next) {
    if (prev.length != 4 || next.length != 4) return next;
    double bestDist = double.infinity;
    int bestShift = 0;
    for (int shift = 0; shift < 4; shift++) {
      double d = 0;
      for (int i = 0; i < 4; i++) {
        d += (prev[i] - next[(i + shift) % 4]).distanceSquared;
      }
      if (d < bestDist) {
        bestDist = d;
        bestShift = shift;
      }
    }
    return [for (int i = 0; i < 4; i++) next[(i + bestShift) % 4]];
  }

  void _syncLock() {
    if (widget.state == ScanOverlayState.ready) {
      _lock.forward();
    } else {
      _lock.reverse();
    }
  }

  /// The quad the painter should use right now, mid-glide.
  List<Offset>? _quadNow() {
    final from = _from;
    final to = _to;
    if (to == null) return null;
    if (from == null || from.length != to.length) return to;
    final t = Curves.easeOutCubic.transform(_move.value);
    return [
      for (var i = 0; i < to.length; i++) Offset.lerp(from[i], to[i], t)!,
    ];
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: Listenable.merge([_reveal, _lock, _move]),
          builder: (context, _) {
            final quad = _quadNow();
            final reveal = Curves.easeOut.transform(_reveal.value);
            if (quad == null || reveal <= 0.01) {
              return const SizedBox.expand();
            }
            return CustomPaint(
              painter: _HighlightPainter(
                corners: quad,
                reveal: reveal,
                lock: Curves.easeOut.transform(_lock.value),
                sourceSize: widget.sourceSize,
                analysisSize: widget.analysisSize,
                quarterTurns: widget.quarterTurns,
                mirror: widget.mirror,
              ),
              child: const SizedBox.expand(),
            );
          },
        ),
      ),
    );
  }
}

class _HighlightPainter extends CustomPainter {
  _HighlightPainter({
    required this.corners,
    required this.reveal,
    required this.lock,
    required this.sourceSize,
    required this.analysisSize,
    required this.quarterTurns,
    required this.mirror,
  });

  final List<Offset> corners;
  final double reveal;
  final double lock;
  final Size sourceSize;
  final Size? analysisSize;
  final int quarterTurns;
  final bool mirror;

  @override
  void paint(Canvas canvas, Size size) {
    final points = <Offset>[];
    for (final c in corners) {
      final p = projectDocumentPoint(
        point: c,
        sourceSize: sourceSize,
        analysisSize: analysisSize,
        canvasSize: size,
        quarterTurns: quarterTurns,
        mirror: mirror,
      );
      if (p == null) return;
      points.add(p);
    }

    final path = Path()..addPolygon(points, true);

    // ---- Interior wash - just enough to read as "this is the document" -----
    canvas.drawPath(
      path,
      Paint()
        ..color =
            ScanColors.accent.withValues(alpha: reveal * (0.08 + 0.06 * lock)),
    );

    // ---- Soft outer glow ---------------------------------------------------
    canvas.drawPath(
      path,
      Paint()
        ..color = ScanColors.accent.withValues(alpha: reveal * 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5 + 3 * lock
        ..strokeJoin = StrokeJoin.round
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 6 + 3 * lock),
    );

    // ---- The border itself -------------------------------------------------
    canvas.drawPath(
      path,
      Paint()
        ..color = Color.lerp(ScanColors.accent, ScanColors.accentDeep, lock)!
            .withValues(alpha: reveal)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4 + 1.2 * lock
        ..strokeJoin = StrokeJoin.round,
    );

    // ---- Corner ticks - short accents running from each vertex along both
    // of its edges, so the quad's corners read even over a busy page.
    final tick = Paint()
      ..color = Colors.white.withValues(alpha: reveal * (0.55 + 0.35 * lock))
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3 + 0.8 * lock
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      for (final neighbour in [
        points[(i + 1) % points.length],
        points[(i + points.length - 1) % points.length],
      ]) {
        final v = neighbour - p;
        final len = v.distance;
        if (len < 1) continue;
        final run = math.min(len * 0.2, 26.0);
        canvas.drawLine(p, p + v / len * run, tick);
      }
    }
  }

  @override
  bool shouldRepaint(_HighlightPainter old) =>
      !listEquals(old.corners, corners) ||
      old.reveal != reveal ||
      old.lock != lock ||
      old.sourceSize != sourceSize ||
      old.analysisSize != analysisSize ||
      old.quarterTurns != quarterTurns ||
      old.mirror != mirror;
}

/// Maps an upright normalized point `(0..1)` from [analysisSize] coordinates
/// into [previewSize] coordinates when the camera preview and image-analysis
/// streams share the same centered sensor FOV but have different aspect ratios
/// (for example `4:3` analysis vs `16:9` preview on CameraX/AVFoundation).
///
/// Returns [point] unchanged when [analysisSize] is null, empty, or matches
/// [previewSize]'s aspect ratio within `1e-3`.
@visibleForTesting
Offset mapAnalysisToPreviewPoint({
  required Offset point,
  required Size previewSize,
  required Size? analysisSize,
}) {
  if (analysisSize == null || analysisSize.isEmpty || previewSize.isEmpty) {
    return point;
  }
  final previewAspect = previewSize.width / previewSize.height;
  final analysisAspect = analysisSize.width / analysisSize.height;
  if ((previewAspect - analysisAspect).abs() < 1e-3) {
    return point;
  }

  // Portrait upright (`height >= width`): sensor height is shared, width scales
  // with aspect ratio (e.g. 3:4 analysis vs 9:16 preview).
  if (previewSize.height >= previewSize.width) {
    final scaleX = analysisAspect / previewAspect;
    return Offset(0.5 + (point.dx - 0.5) * scaleX, point.dy);
  }

  // Landscape upright (`width > height`): sensor width is shared, height scales
  // inversely with aspect ratio (e.g. 4:3 analysis vs 16:9 preview).
  final scaleY = previewAspect / analysisAspect;
  return Offset(point.dx, 0.5 + (point.dy - 0.5) * scaleY);
}

/// Maps a point normalised to the camera frame onto canvas pixels: rotate
/// [quarterTurns] clockwise into display space (and [mirror] for a front
/// camera), center-align from [analysisSize] to [sourceSize] if their aspect
/// ratios differ, then replay the preview's `BoxFit.cover` crop of [sourceSize]
/// into [canvasSize].
///
/// Returns null when either size is degenerate.
@visibleForTesting
Offset? projectDocumentPoint({
  required Offset point,
  required Size sourceSize,
  required Size canvasSize,
  Size? analysisSize,
  required int quarterTurns,
  required bool mirror,
}) {
  if (canvasSize.isEmpty || sourceSize.isEmpty) return null;

  var p = rotateSensorPoint(
    point,
    quarterTurns: quarterTurns,
    mirror: mirror,
  );
  p = mapAnalysisToPreviewPoint(
    point: p,
    previewSize: sourceSize,
    analysisSize: analysisSize,
  );

  final double fit = math.max(
    canvasSize.width / sourceSize.width,
    canvasSize.height / sourceSize.height,
  );
  final double w = sourceSize.width * fit;
  final double h = sourceSize.height * fit;
  return Offset(
    (canvasSize.width - w) / 2 + p.dx * w,
    (canvasSize.height - h) / 2 + p.dy * h,
  );
}

/// Quarter-turns that take a detected point from the live camera buffer into
/// the upright image the preview and the captured still share.
int outlineQuarterTurns({
  required bool streamMatchesPreview,
  required int sensorOrientation,
}) {
  if (streamMatchesPreview) return 0;
  return (sensorOrientation ~/ 90) % 4;
}

/// Turns a point normalised to the raw sensor frame into one normalised to the
/// *upright* frame the user actually sees - [quarterTurns] clockwise, then a
/// horizontal flip for a mirrored front camera.
Offset rotateSensorPoint(
  Offset point, {
  required int quarterTurns,
  required bool mirror,
}) {
  var p = point;
  for (int i = 0; i < (quarterTurns % 4 + 4) % 4; i++) {
    p = Offset(1 - p.dy, p.dx);
  }
  return mirror ? Offset(1 - p.dx, p.dy) : p;
}

/// Returns the upright preview display size matching Flutter's `CameraPreview`
/// aspect ratio for the active [deviceOrientation].
Size previewDisplaySizeForOrientation({
  required Size? previewSize,
  required DeviceOrientation deviceOrientation,
}) {
  if (previewSize == null || previewSize.isEmpty) return const Size(1, 1);
  final double longSide = math.max(previewSize.width, previewSize.height);
  final double shortSide = math.min(previewSize.width, previewSize.height);
  final bool isLandscape =
      deviceOrientation == DeviceOrientation.landscapeLeft ||
      deviceOrientation == DeviceOrientation.landscapeRight;
  return isLandscape ? Size(longSide, shortSide) : Size(shortSide, longSide);
}

/// [projectDocumentPoint] applied to a rect's opposite corners, returned as the
/// upright box that contains them. Exposed for tests.
@visibleForTesting
Rect? projectDocumentBounds({
  required Rect bounds,
  required Size sourceSize,
  required Size canvasSize,
  Size? analysisSize,
  required int quarterTurns,
  required bool mirror,
}) {
  final mapped = <Offset>[];
  for (final c in [bounds.topLeft, bounds.bottomRight]) {
    final p = projectDocumentPoint(
      point: c,
      sourceSize: sourceSize,
      analysisSize: analysisSize,
      canvasSize: canvasSize,
      quarterTurns: quarterTurns,
      mirror: mirror,
    );
    if (p == null) return null;
    mapped.add(p);
  }
  return Rect.fromPoints(mapped[0], mapped[1]);
}
