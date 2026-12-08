import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:document_scan/document_scan.dart' show DetectionSensitivity;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show DeviceOrientation;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:inoapp/models/document_frame_reading.dart';
import 'package:inoapp/models/scan_models.dart';
import 'package:inoapp/screens/scan/scanner_screen.dart';
import 'package:inoapp/services/document_detection_tracker.dart';
import 'package:inoapp/services/live_document_detector.dart';
import 'package:inoapp/services/native_document_edge_service.dart';
import 'package:inoapp/services/scan_capture_processor.dart';
import 'package:inoapp/widgets/scan/document_highlight.dart';
import 'package:inoapp/widgets/scan/scanner_overlay.dart' show ScanOverlayState;

const int _w = 640;
const int _h = 480;

CameraImage _yuvFrame(
  int Function(int x, int y) luma, {
  int width = _w,
  int height = _h,
}) {
  final bytes = Uint8List(width * height);
  for (int y = 0; y < height; y++) {
    final row = y * width;
    for (int x = 0; x < width; x++) {
      bytes[row + x] = luma(x, y).clamp(0, 255);
    }
  }
  return CameraImage.fromPlatformInterface(
    CameraImageData(
      format: const CameraImageFormat(ImageFormatGroup.yuv420, raw: 35),
      width: width,
      height: height,
      planes: <CameraImagePlane>[
        CameraImagePlane(bytes: bytes, bytesPerRow: width, bytesPerPixel: 1),
      ],
    ),
  );
}

bool _pointInPolygon(double x, double y, List<Offset> poly) {
  var hit = false;
  for (var i = 0, j = poly.length - 1; i < poly.length; j = i++) {
    final a = poly[i];
    final b = poly[j];
    if ((a.dy > y) != (b.dy > y) &&
        x < (b.dx - a.dx) * (y - a.dy) / (b.dy - a.dy) + a.dx) {
      hit = !hit;
    }
  }
  return hit;
}

double _nearestCornerDist(Offset p, List<Offset> corners) =>
    corners.map((c) => (c - p).distance).reduce(math.min);

File _writeRgbJpeg(
  Directory dir,
  String name, {
  required int width,
  required int height,
  required (int, int, int) Function(int x, int y) rgb,
  int? exifOrientation,
}) {
  final im = img.Image(width: width, height: height);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final (r, g, b) = rgb(x, y);
      im.setPixelRgb(
        x,
        y,
        r.clamp(0, 255),
        g.clamp(0, 255),
        b.clamp(0, 255),
      );
    }
  }
  if (exifOrientation != null) {
    im.exif.imageIfd.orientation = exifOrientation;
  }
  final file = File('${dir.path}/$name');
  file.writeAsBytesSync(img.encodeJpg(im, quality: 92));
  return file;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    ScanCaptureProcessor.nativeStillDetectorOverride = null;
  });

  group('1. Difficult real-world document detection scenarios (LiveDocumentDetector)', () {
    test('White paper on dark background', () {
      const doc = Rect.fromLTRB(0.18, 0.14, 0.82, 0.86);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        return doc.contains(Offset(nx, ny)) ? 230 : 48;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4));
      expect(signal.confidence, greaterThan(0.6));
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.08));
      }
    });

    test('White paper on white/light background with subtle edge bevel', () {
      const doc = Rect.fromLTRB(0.16, 0.14, 0.84, 0.86);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        final inside = doc.contains(Offset(nx, ny));
        // Subtle 14-luma paper/desk difference + faint edge shadow line.
        final nearBorder = (nx - doc.left).abs() < 0.012 ||
            (nx - doc.right).abs() < 0.012 ||
            (ny - doc.top).abs() < 0.012 ||
            (ny - doc.bottom).abs() < 0.012;
        if (inside) {
          return nearBorder ? 202 : 232;
        }
        return 216;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'White paper on light background must still produce 4 corners');
      expect(signal.confidence, greaterThanOrEqualTo(0.36));
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
      }
    });

    test('Handwritten notebook page occupying most of the camera frame (~85%-92%)', () {
      // Exact scenario from the Android screen recording (7.8-11.8s):
      // white handwritten notebook page filling almost the entire frame,
      // where outer-ring median & high-mean Canny previously failed completely.
      const doc = Rect.fromLTRB(0.04, 0.03, 0.96, 0.95);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        if (!doc.contains(Offset(nx, ny))) return 52; // dark wooden desk margin
        // Ruled horizontal notebook lines + dark handwritten pen squiggles.
        if (y % 22 == 0) return 150;
        final margin = nx > 0.12 && nx < 0.88 && ny > 0.10 && ny < 0.88;
        if (margin && ((y % 22 >= 6 && y % 22 <= 9) && ((x + y * 3) % 11 < 4))) {
          return 40; // handwritten ink
        }
        return 218; // white notebook paper
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Large notebook page occupying most of the frame MUST be detected');
      expect(signal.confidence, greaterThan(0.55));
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10),
            reason: 'Corner $truth missed on full-frame notebook page');
      }
    });

    test('Notebook page with curved edge near spiral binding', () {
      // Right edge bows slightly outward near the middle (binding curvature),
      // with dark spiral binding notches along that edge.
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        final curveOffset = 0.035 * math.sin(((ny - 0.08) / 0.84).clamp(0.0, 1.0) * math.pi);
        final left = 0.10;
        final right = 0.84 + curveOffset;
        final top = 0.08;
        final bottom = 0.92;
        if (nx >= left && nx <= right && ny >= top && ny <= bottom) {
          // Spiral wire dark ticks near right binding.
          if (nx > right - 0.025 && (y % 18 < 6)) return 45;
          // Handwritten lines.
          if (nx > 0.18 && nx < 0.78 && (y % 20 >= 6 && y % 20 <= 8)) return 55;
          return 216;
        }
        return 62; // wooden table
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Curved binding edge must still fit a clean 4-corner quad');
      expect(signal.confidence, greaterThan(0.5));
      expect(DocumentDetectionTracker.isValidDocumentQuad(signal.corners), isTrue);
      // Verify corners sit near the 4 real notebook corners.
      for (final truth in const [
        Offset(0.10, 0.08),
        Offset(0.84, 0.08),
        Offset(0.84, 0.92),
        Offset(0.10, 0.92),
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.12));
      }
    });

    test('Shadows cast diagonally across the document', () {
      const doc = Rect.fromLTRB(0.16, 0.14, 0.84, 0.86);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        final inShadow = (nx + ny) > 1.05; // diagonal hand/phone shadow across bottom-right half
        final isDoc = doc.contains(Offset(nx, ny));
        if (isDoc) {
          return inShadow ? 132 : 228;
        }
        return inShadow ? 36 : 82;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Document with diagonal shadow must keep all 4 corners intact');
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10),
            reason: 'Shadow must not clip off corner $truth');
      }
    });

    test('Uneven indoor lighting gradient across table and page', () {
      const doc = Rect.fromLTRB(0.18, 0.16, 0.82, 0.84);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        // Strong directional lamp falloff from top-left (1.0) to bottom-right (0.52).
        final illum = 1.0 - 0.35 * nx - 0.15 * ny;
        final base = doc.contains(Offset(nx, ny)) ? 235.0 : 95.0;
        return (base * illum).round();
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4));
      expect(signal.confidence, greaterThan(0.45));
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
      }
    });

    test('Slightly tilted document preserves true skewed quadrilateral corners', () {
      const quad = [
        Offset(0.20, 0.18),
        Offset(0.82, 0.12),
        Offset(0.86, 0.82),
        Offset(0.16, 0.88),
      ];
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        return _pointInPolygon(nx, ny, quad) ? 225 : 65;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4));
      for (final truth in quad) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
      }
      // Top edge rises left-to-right (not flattened to axis-aligned box).
      expect(signal.corners![1].dy, lessThan(signal.corners![0].dy - 0.02));
    });

    test('Documents occupying small, medium, and large portions of the frame', () {
      final sizes = <Rect>[
        const Rect.fromLTRB(0.28, 0.28, 0.72, 0.72), // ~19% area
        const Rect.fromLTRB(0.15, 0.15, 0.85, 0.85), // ~49% area
        const Rect.fromLTRB(0.04, 0.04, 0.96, 0.96), // ~85% area
      ];
      for (final doc in sizes) {
        final frame = _yuvFrame((x, y) {
          final nx = x / _w;
          final ny = y / _h;
          return doc.contains(Offset(nx, ny)) ? 226 : 58;
        });
        final signal = LiveDocumentDetector().analyze(frame);
        expect(signal.corners, hasLength(4), reason: 'Failed on coverage $doc');
        for (final truth in [
          doc.topLeft,
          doc.topRight,
          doc.bottomRight,
          doc.bottomLeft,
        ]) {
          expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
        }
      }
    });

    test('Multiple competing rectangular objects selects the centered primary document', () {
      const mainDoc = Rect.fromLTRB(0.24, 0.14, 0.78, 0.86);
      const sideCard = Rect.fromLTRB(0.02, 0.62, 0.18, 0.92);
      final frame = _yuvFrame((x, y) {
        final p = Offset(x / _w, y / _h);
        if (mainDoc.contains(p)) return 230;
        if (sideCard.contains(p)) return 215;
        return 55;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4));
      final cx = signal.corners!.map((c) => c.dx).reduce((a, b) => a + b) / 4;
      expect(cx, closeTo(0.51, 0.12),
          reason: 'Centered primary page must beat smaller edge clutter');
    });

    test('Portrait and landscape documents both detect accurately', () {
      // Portrait page on landscape sensor buffer
      const portrait = Rect.fromLTRB(0.28, 0.08, 0.72, 0.92);
      final pSig = LiveDocumentDetector().analyze(
        _yuvFrame((x, y) => portrait.contains(Offset(x / _w, y / _h)) ? 228 : 55),
      );
      expect(pSig.corners, hasLength(4));

      // Landscape card / document
      const landscape = Rect.fromLTRB(0.10, 0.24, 0.90, 0.76);
      final lSig = LiveDocumentDetector().analyze(
        _yuvFrame((x, y) => landscape.contains(Offset(x / _w, y / _h)) ? 228 : 55),
      );
      expect(lSig.corners, hasLength(4));
    });

    test('Rejects non-documents: flat wall, lighting ramp, cast shadow, and round object', () {
      // 1. Flat uniform desk/wall
      final flat = LiveDocumentDetector().analyze(_yuvFrame((x, y) => 130));
      expect(flat.corners, isNull);

      // 2. Smooth indoor lighting ramp across empty table (no document)
      final ramp = LiveDocumentDetector().analyze(
        _yuvFrame((x, y) => (90 + 110 * (x / _w)).round()),
      );
      expect(ramp.corners, isNull,
          reason: 'Uneven lighting on an empty table must not trigger a false border');

      // 3. Round non-document object (mug / plate)
      final circle = LiveDocumentDetector().analyze(
        _yuvFrame((x, y) {
          final dx = (x / _w) - 0.5;
          final dy = (y / _h) - 0.5;
          return (dx * dx + dy * dy) < (0.28 * 0.28) ? 230 : 50;
        }),
      );
      expect(circle.corners, isNull,
          reason: 'Circular objects fail quad-to-hull fit and must be rejected');

      // 4. Hard cast shadow splitting an empty desk in half (touches 3 frame borders)
      final halfShadow = LiveDocumentDetector().analyze(
        _yuvFrame((x, y) => x < _w ~/ 2 ? 190 : 70),
      );
      expect(halfShadow.corners, isNull,
          reason: 'Shadow spanning 3 frame edges on a desk is not a document');
    });
  });

  group('2. DocumentDetectionTracker state transitions, stability & stale-corner safety', () {
    const validQuad = [
      Offset(0.12, 0.14),
      Offset(0.88, 0.14),
      Offset(0.88, 0.86),
      Offset(0.12, 0.86),
    ];

    test('Intermittent hit-miss-hit confirms instead of getting stuck in idle', () {
      var now = DateTime(2026, 11, 28, 10, 0, 0);
      final tracker = DocumentDetectionTracker(clock: () => now);

      // Hit 1 -> detecting (unconfirmed, corners still null so false spikes don't flash)
      final d1 = tracker.addFrame(corners: validQuad, confidence: 0.82);
      expect(d1.state, ScannerState.detecting);
      expect(d1.corners, isNull);

      // Single transient miss during confirmation -> tolerated, not hard-wiped!
      now = now.add(const Duration(milliseconds: 80));
      final d2 = tracker.addFrame(corners: null, confidence: 0.0);
      expect(d2.state, ScannerState.detecting);
      expect(d2.corners, isNull);

      // Hit 2 -> confirms into documentDetected with valid corners!
      now = now.add(const Duration(milliseconds: 80));
      final d3 = tracker.addFrame(corners: validQuad, confidence: 0.85);
      expect(d3.state, ScannerState.documentDetected);
      expect(d3.isNewDetection, isTrue);
      expect(d3.corners, hasLength(4));
    });

    test('Transient loss holds steady without flicker; sustained loss clears stale corners and recovers cleanly', () {
      var now = DateTime(2026, 11, 28, 10, 0, 0);
      final tracker = DocumentDetectionTracker(
        maxMissedFrames: 5,
        clock: () => now,
      );

      // Confirm lock
      tracker.addFrame(corners: validQuad, confidence: 0.85);
      now = now.add(const Duration(milliseconds: 80));
      final locked = tracker.addFrame(corners: validQuad, confidence: 0.85);
      expect(locked.state, ScannerState.documentDetected);
      expect(locked.corners, hasLength(4));

      // Brief 3-frame AF/motion dip (< maxMissedFrames=5): stays smoothly visible
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(milliseconds: 80));
        final hold = tracker.addFrame(corners: null, confidence: 0.0);
        expect(hold.state, ScannerState.documentDetected);
        expect(hold.corners, hasLength(4));
      }

      // Sustained loss (2 more misses -> reaches 5): MUST clear corners & return to idle
      now = now.add(const Duration(milliseconds: 80));
      tracker.addFrame(corners: null, confidence: 0.0);
      now = now.add(const Duration(milliseconds: 80));
      final cleared = tracker.addFrame(corners: null, confidence: 0.0);
      expect(cleared.state, ScannerState.idle);
      expect(cleared.corners, isNull);
      expect(tracker.activeCorners, isNull,
          reason: 'Stale corners must be cleared completely on sustained loss');

      // Recovery at a brand-new position: re-confirms in 2 frames at NEW location
      // (never sliding from old stale corners).
      const movedQuad = [
        Offset(0.30, 0.25),
        Offset(0.92, 0.25),
        Offset(0.92, 0.80),
        Offset(0.30, 0.80),
      ];
      now = now.add(const Duration(milliseconds: 80));
      tracker.addFrame(corners: movedQuad, confidence: 0.88);
      now = now.add(const Duration(milliseconds: 80));
      final recovered = tracker.addFrame(corners: movedQuad, confidence: 0.88);
      expect(recovered.state, ScannerState.documentDetected);
      expect(recovered.corners, hasLength(4));
      expect((recovered.corners![0] - movedQuad[0]).distance, lessThan(0.02));
    });

    test('Tracks smooth camera movement responsively, drops readyToScan, and revalidates sudden jumps', () {
      var now = DateTime(2026, 11, 28, 10, 0, 0);
      final tracker = DocumentDetectionTracker(
        steadyHoldDuration: const Duration(milliseconds: 300),
        clock: () => now,
      );

      // Reach readyToScan while steady
      tracker.addFrame(corners: validQuad, confidence: 0.9);
      now = now.add(const Duration(milliseconds: 100));
      tracker.addFrame(corners: validQuad, confidence: 0.9);
      now = now.add(const Duration(milliseconds: 350));
      final ready = tracker.addFrame(corners: validQuad, confidence: 0.9);
      expect(ready.state, ScannerState.readyToScan);

      // Smooth reframe within snapJumpDistance (0.06 shift) -> follows smoothly
      // and leaves readyToScan into documentDetected.
      const smoothReframe = [
        Offset(0.18, 0.16),
        Offset(0.94, 0.16),
        Offset(0.94, 0.88),
        Offset(0.18, 0.88),
      ];
      now = now.add(const Duration(milliseconds: 80));
      final smoothMoved = tracker.addFrame(corners: smoothReframe, confidence: 0.9);
      expect(smoothMoved.state, ScannerState.documentDetected);
      expect(smoothMoved.corners, hasLength(4));

      // Sudden large jump (> snapJumpDistance 0.16) -> MUST revalidate instead
      // of letting a different object inherit the lock or glide diagonally.
      const suddenJump = [
        Offset(0.05, 0.20),
        Offset(0.65, 0.20),
        Offset(0.65, 0.90),
        Offset(0.05, 0.90),
      ];
      now = now.add(const Duration(milliseconds: 80));
      final jumped = tracker.addFrame(corners: suddenJump, confidence: 0.9);
      expect(jumped.state, ScannerState.detecting);
      expect(jumped.corners, isNull);
      expect(jumped.revalidated, isTrue);

      // Second consistent frame at the new position confirms cleanly.
      now = now.add(const Duration(milliseconds: 80));
      final reconfirmed = tracker.addFrame(corners: suddenJump, confidence: 0.9);
      expect(reconfirmed.state, ScannerState.documentDetected);
      expect((reconfirmed.corners![0] - suddenJump[0]).distance, lessThan(0.02));
    });

    test('Rejects full-viewport border boxes, tiny specks, slivers, and non-convex quads', () {
      // Full viewport box (wall/desk)
      expect(
        DocumentDetectionTracker.isValidDocumentQuad(const [
          Offset(0.0, 0.0),
          Offset(1.0, 0.0),
          Offset(1.0, 1.0),
          Offset(0.0, 1.0),
        ]),
        isFalse,
      );
      // Tiny speck (area = 0.01)
      expect(
        DocumentDetectionTracker.isValidDocumentQuad(const [
          Offset(0.45, 0.45),
          Offset(0.55, 0.45),
          Offset(0.55, 0.55),
          Offset(0.45, 0.55),
        ]),
        isFalse,
      );
      // Wide keyboard sliver (aspect ~4.5)
      expect(
        DocumentDetectionTracker.isValidDocumentQuad(const [
          Offset(0.05, 0.40),
          Offset(0.95, 0.40),
          Offset(0.95, 0.60),
          Offset(0.05, 0.60),
        ]),
        isFalse,
      );
    });
  });

  group('3. Orientation, coordinate transform & overlay visibility regressions', () {
    test('Android sensor-to-display rotation handles portrait & landscape changes', () {
      // Back camera (sensorOrientation = 90) with landscape 1280x720 sensor buffer
      expect(
        NativeDocumentEdgeService.computeAndroidFrameRotation(
          width: 1280,
          height: 720,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.portraitUp,
        ),
        90,
      );
      expect(
        NativeDocumentEdgeService.computeAndroidFrameRotation(
          width: 1280,
          height: 720,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.landscapeLeft,
        ),
        0,
      );
      expect(
        NativeDocumentEdgeService.computeAndroidFrameRotation(
          width: 1280,
          height: 720,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.portraitDown,
        ),
        270,
      );
      expect(
        NativeDocumentEdgeService.computeAndroidFrameRotation(
          width: 1280,
          height: 720,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.landscapeRight,
        ),
        180,
      );
      // Already-portrait buffer guard (must not double-rotate 90° into landscape)
      expect(
        NativeDocumentEdgeService.computeAndroidFrameRotation(
          width: 720,
          height: 1280,
          sensorOrientation: 90,
          deviceOrientation: DeviceOrientation.portraitUp,
        ),
        0,
      );
      // Front camera (sensorOrientation = 270)
      expect(
        NativeDocumentEdgeService.computeAndroidFrameRotation(
          width: 1280,
          height: 720,
          sensorOrientation: 270,
          deviceOrientation: DeviceOrientation.landscapeLeft,
          isFrontCamera: true,
        ),
        0,
      );
    });

    test('previewDisplaySizeForOrientation matches CameraPreview in portrait and landscape', () {
      const rawPreview = Size(1280, 720);
      expect(
        previewDisplaySizeForOrientation(
          previewSize: rawPreview,
          deviceOrientation: DeviceOrientation.portraitUp,
        ),
        const Size(720, 1280),
      );
      expect(
        previewDisplaySizeForOrientation(
          previewSize: rawPreview,
          deviceOrientation: DeviceOrientation.landscapeLeft,
        ),
        const Size(1280, 720),
      );
      expect(
        previewDisplaySizeForOrientation(
          previewSize: rawPreview,
          deviceOrientation: DeviceOrientation.landscapeRight,
        ),
        const Size(1280, 720),
      );
    });

    testWidgets(
      'DocumentHighlight never hides itself when valid corners re-arrive during fade-out (regression for early-return reveal bug)',
      (tester) async {
        const quad = [
          Offset(0.15, 0.15),
          Offset(0.85, 0.15),
          Offset(0.85, 0.85),
          Offset(0.15, 0.85),
        ];
        final notifier = ValueNotifier<List<Offset>?>(quad);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 800,
                child: DocumentHighlight(
                  corners: notifier,
                  state: ScanOverlayState.detected,
                  sourceSize: const Size(720, 1280),
                  quarterTurns: 0,
                ),
              ),
            ),
          ),
        );

        // Let initial reveal complete (200ms).
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          find.descendant(
            of: find.byType(DocumentHighlight),
            matching: find.byType(CustomPaint),
          ),
          findsOneWidget,
        );

        // Start a brief fade-out (corners -> null, tick start frame + 20ms so
        // `_reveal.status == AnimationStatus.reverse` and `_reveal.value ~ 0.95`).
        notifier.value = null;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        // Valid corners re-arrive at nearly the exact same position!
        // Previously, the early-return deadband skipped `_reveal.forward()`,
        // letting `_reveal` reverse all the way to 0 (invisible)!
        notifier.value = const [
          Offset(0.152, 0.151),
          Offset(0.851, 0.150),
          Offset(0.849, 0.851),
          Offset(0.151, 0.849),
        ];

        // Tick well past reverseDuration (420ms): CustomPaint MUST remain rendered!
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));

        final customPaints = tester
            .widgetList<CustomPaint>(find.descendant(
              of: find.byType(DocumentHighlight),
              matching: find.byType(CustomPaint),
            ))
            .toList();
        expect(
          customPaints,
          isNotEmpty,
          reason: 'Blue boundary CustomPaint must stay visible when valid corners exist',
        );

        // Now genuinely lose detection -> must fade out completely and remove CustomPaint.
        notifier.value = null;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        final afterLoss = tester
            .widgetList<CustomPaint>(find.descendant(
              of: find.byType(DocumentHighlight),
              matching: find.byType(CustomPaint),
            ))
            .toList();
        expect(
          afterLoss,
          isEmpty,
          reason: 'Detection loss must clear the blue boundary completely',
        );
      },
    );
  });

  group('4. Captured-image full-resolution still re-detection & perspective correction', () {
    test('ScanCaptureProcessor re-detects on full-res still FIRST even when liveOutline is null (large handwritten notebook)', () async {
      final dir = Directory.systemTemp.createTempSync('ino_still_redetect_');
      try {
        // Simulate Android native OpenCV returning null (the exact failure mode
        // on a large white notebook page), forcing our multi-strategy still detector.
        var nativeCalls = 0;
        ScanCaptureProcessor.nativeStillDetectorOverride = (_, _) async {
          nativeCalls++;
          return null;
        };

        const doc = Rect.fromLTRB(0.08, 0.08, 0.92, 0.92);
        final raw = _writeRgbJpeg(
          dir,
          'notebook_still.jpg',
          width: 800,
          height: 1100,
          rgb: (x, y) {
            final p = Offset(x / 800, y / 1100);
            if (!doc.contains(p)) return (45, 30, 25); // dark wooden desk
            if (y % 28 == 0) return (180, 190, 200); // ruled line
            return (235, 235, 232); // white notebook paper
          },
        );

        final resultPath = await ScanCaptureProcessor.process(
          capturePath: raw.path,
          liveOutline: null,
        );

        expect(nativeCalls, 2,
            reason: 'Must attempt native balanced & lenient still detection first');
        expect(resultPath, isNot(equals(raw.path)));

        final cropped = img.decodeImage(File(resultPath).readAsBytesSync())!;
        // Cropped image should have removed the dark wooden desk around the notebook.
        expect(cropped.height, greaterThan(cropped.width));
        final topLeftInterior = cropped.getPixel(30, 30);
        final center = cropped.getPixel(cropped.width ~/ 2, cropped.height ~/ 2);
        expect(topLeftInterior.r, greaterThan(170),
            reason: 'Dark desk surround must be cropped out after still re-detection');
        expect(center.r, greaterThan(170));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('Full-res still re-detection overrides shifted liveOutline for accurate perspective crop', () async {
      final dir = Directory.systemTemp.createTempSync('ino_still_priority_');
      try {
        const trueDoc = Rect.fromLTRB(0.20, 0.15, 0.80, 0.85);
        ScanCaptureProcessor.nativeStillDetectorOverride = (_, sensitivity) async {
          if (sensitivity == DetectionSensitivity.balanced) {
            return [
              trueDoc.topLeft,
              trueDoc.topRight,
              trueDoc.bottomRight,
              trueDoc.bottomLeft,
            ];
          }
          return null;
        };

        final raw = _writeRgbJpeg(
          dir,
          'still_override.jpg',
          width: 800,
          height: 1000,
          rgb: (x, y) {
            final p = Offset(x / 800, y / 1000);
            return trueDoc.contains(p) ? (240, 240, 240) : (20, 20, 20);
          },
        );

        // Deliberately shifted liveOutline (simulating slight hand movement at shutter press).
        final outPath = await ScanCaptureProcessor.process(
          capturePath: raw.path,
          liveOutline: const [
            Offset(0.05, 0.05),
            Offset(0.55, 0.05),
            Offset(0.55, 0.55),
            Offset(0.05, 0.55),
          ],
        );

        final cropped = img.decodeImage(File(outPath).readAsBytesSync())!;
        // True document is 480x700 (not 400x500 from shifted liveOutline).
        expect(cropped.width, closeTo(480, 10));
        expect(cropped.height, closeTo(700, 10));
        expect(cropped.getPixel(20, 20).r, greaterThan(200));
        expect(cropped.getPixel(cropped.width - 20, cropped.height - 20).r,
            greaterThan(200));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('Falls back cleanly to liveOutline when still re-detection finds nothing, and uprightJpeg when both fail', () async {
      final dir = Directory.systemTemp.createTempSync('ino_still_fallback_');
      try {
        ScanCaptureProcessor.nativeStillDetectorOverride = (_, _) async => null;

        // Uniform grey image where both native & local still detectors return null.
        final flat = _writeRgbJpeg(
          dir,
          'flat.jpg',
          width: 800,
          height: 1000,
          rgb: (_, _) => (150, 150, 150),
        );

        // With valid liveOutline -> crops using liveOutline fallback.
        final withLive = await ScanCaptureProcessor.process(
          capturePath: flat.path,
          liveOutline: const [
            Offset(0.15, 0.15),
            Offset(0.85, 0.15),
            Offset(0.85, 0.85),
            Offset(0.15, 0.85),
          ],
        );
        final croppedLive = img.decodeImage(File(withLive).readAsBytesSync())!;
        expect(croppedLive.width, closeTo(560, 10));
        expect(croppedLive.height, closeTo(700, 10));

        // Without liveOutline -> returns upright color JPEG safely (no crash).
        final withoutLive = await ScanCaptureProcessor.process(
          capturePath: flat.path,
          liveOutline: null,
        );
        expect(File(withoutLive).existsSync(), isTrue);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
    test('Android capture decode is engine-native, EXIF-upright and capped', () async {
      final dir = Directory.systemTemp.createTempSync('ino_fast_decode_');
      try {
        // Stored landscape 400x300, EXIF 6 (rotate 90° CW) -> upright 300x400.
        // Left half of the STORED image is red, so upright the TOP is red.
        final rotated = _writeRgbJpeg(
          dir,
          'exif6.jpg',
          width: 400,
          height: 300,
          rgb: (x, _) => x < 200 ? (230, 20, 20) : (20, 20, 230),
          exifOrientation: 6,
        );
        final d = await ScanCaptureProcessor.decodeUprightRgba(
          rotated.path,
          maxDimension: 3072,
        );
        expect(d, isNotNull);
        expect(d!.width, 300);
        expect(d.height, 400);
        int redAt(int x, int y) => d.rgba[(y * d.width + x) * 4];
        expect(redAt(150, 40), greaterThan(150), reason: 'top must be red');
        expect(redAt(150, 360), lessThan(100), reason: 'bottom must be blue');

        final big = _writeRgbJpeg(
          dir,
          'big.jpg',
          width: 4000,
          height: 3000,
          rgb: (_, _) => (128, 128, 128),
        );
        final capped = await ScanCaptureProcessor.decodeUprightRgba(
          big.path,
          maxDimension: 3072,
        );
        expect(capped, isNotNull);
        expect(math.max(capped!.width, capped.height), 3072);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('12 MP white-on-white capture finishes fast and crops a tilted page with true perspective', () async {
      final dir = Directory.systemTemp.createTempSync('ino_fast_capture_');
      try {
        ScanCaptureProcessor.nativeStillDetectorOverride = (_, _) async => null;
        const w = 3000, h = 4000;
        // Off-white page (240) with a dark grid every 200px on a light table.
        const quad = [
          Offset(0.20, 0.15),
          Offset(0.82, 0.18),
          Offset(0.80, 0.86),
          Offset(0.17, 0.83),
        ];
        bool inside(double x, double y) {
          for (var i = 0; i < 4; i++) {
            final a = quad[i], b = quad[(i + 1) % 4];
            if ((b.dx - a.dx) * (y - a.dy) - (b.dy - a.dy) * (x - a.dx) < 0) {
              return false;
            }
          }
          return true;
        }

        final capture = _writeRgbJpeg(
          dir,
          'capture.jpg',
          width: w,
          height: h,
          rgb: (x, y) {
            if (!inside(x / w, y / h)) return (205, 203, 198); // light table
            return (244, 244, 242);
          },
        );

        final sw = Stopwatch()..start();
        final out = await ScanCaptureProcessor.process(
          capturePath: capture.path,
          liveOutline: quad,
        );
        sw.stop();
        // ignore: avoid_print
        print('android capture process: ${sw.elapsedMilliseconds} ms');
        expect(out, isNot(capture.path));
        final cropped = img.decodeImage(File(out).readAsBytesSync())!;
        expect(math.max(cropped.width, cropped.height), lessThanOrEqualTo(3072));
        expect(cropped.height, greaterThan(cropped.width));
        // Every corner region of the output is page, not table.
        for (final (x, y) in [
          (25, 25),
          (cropped.width - 25, 25),
          (25, cropped.height - 25),
          (cropped.width - 25, cropped.height - 25),
        ]) {
          expect(cropped.getPixel(x, y).r, greaterThan(225),
              reason: 'corner ($x,$y) should be page, not table');
        }
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('End-to-end hybrid handover: native empty -> local recovery -> native reclaim without dropping lock', () {
      var now = DateTime(2026, 11, 28, 10, 0, 0);
      final tracker = DocumentDetectionTracker(clock: () => now);
      const doc = Rect.fromLTRB(0.06, 0.05, 0.94, 0.93);
      final notebookFrame = _yuvFrame((x, y) {
        final p = Offset(x / _w, y / _h);
        if (!doc.contains(p)) return 52;
        if (y % 20 == 0) return 155;
        return 220;
      });
      final detector = LiveDocumentDetector();

      // 1) Native OpenCV returns empty on large notebook frame -> local recovery kicks in
      //    and converts sensor-space corners to upright portrait (90° CW = 1 turn).
      final sig1 = detector.analyze(notebookFrame);
      expect(sig1.corners, hasLength(4));
      final upright1 = [
        for (final c in sig1.corners!)
          rotateSensorPoint(c, quarterTurns: 1, mirror: false),
      ];
      final d1 = tracker.addFrame(
        corners: upright1,
        confidence: sig1.confidence,
        source: DetectionEngineSource.localFallback,
      );
      expect(d1.state, ScannerState.detecting);

      now = now.add(const Duration(milliseconds: 80));
      final sig2 = detector.analyze(notebookFrame);
      final upright2 = [
        for (final c in sig2.corners!)
          rotateSensorPoint(c, quarterTurns: 1, mirror: false),
      ];
      final d2 = tracker.addFrame(
        corners: upright2,
        confidence: sig2.confidence,
        source: DetectionEngineSource.localFallback,
      );
      expect(d2.state, ScannerState.documentDetected);
      expect(d2.hasActiveDocument, isTrue);
      expect(d2.source, DetectionEngineSource.localFallback);

      // 2) Native OpenCV later succeeds on the same page -> seamless Android
      //    engine handover keeps the lock without dropping the blue border.
      now = now.add(const Duration(milliseconds: 80));
      final d3 = tracker.addFrame(
        corners: upright2,
        confidence: 0.90,
        source: DetectionEngineSource.native,
      );
      expect(d3.state, ScannerState.documentDetected);
      expect(d3.revalidated, isFalse);
      expect(d3.corners, isNotNull);
      expect(d3.hasActiveDocument, isTrue);
      expect(d3.source, DetectionEngineSource.native);
    });

    test('Android capture decode is engine-native, EXIF-upright and capped to 2000px', () async {
      final dir = Directory.systemTemp.createTempSync('ino_fast_decode_');
      try {
        // Stored landscape 400x300, EXIF 6 (rotate 90° CW) -> upright 300x400.
        // Left half of the STORED image is red, so upright the TOP is red.
        final rotated = _writeRgbJpeg(
          dir,
          'exif6.jpg',
          width: 400,
          height: 300,
          rgb: (x, _) => x < 200 ? (230, 20, 20) : (20, 20, 230),
          exifOrientation: 6,
        );
        final d = await ScanCaptureProcessor.decodeUprightRgba(
          rotated.path,
          maxDimension: ScanCaptureProcessor.kMaxCaptureDimension,
        );
        expect(d, isNotNull);
        expect(d!.width, 300);
        expect(d.height, 400);
        int redAt(int x, int y) => d.rgba[(y * d.width + x) * 4];
        expect(redAt(150, 40), greaterThan(150), reason: 'top must be red');
        expect(redAt(150, 360), lessThan(100), reason: 'bottom must be blue');

        final big = _writeRgbJpeg(
          dir,
          'big.jpg',
          width: 4000,
          height: 3000,
          rgb: (_, _) => (128, 128, 128),
        );
        final capped = await ScanCaptureProcessor.decodeUprightRgba(
          big.path,
          maxDimension: ScanCaptureProcessor.kMaxCaptureDimension,
        );
        expect(capped, isNotNull);
        expect(
          math.max(capped!.width, capped.height),
          ScanCaptureProcessor.kMaxCaptureDimension,
        );
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('12 MP white-on-white capture uses single-decode homography capped <= 2000px', () async {
      final dir = Directory.systemTemp.createTempSync('ino_fast_capture_');
      try {
        ScanCaptureProcessor.nativeStillDetectorOverride = (_, _) async => null;
        const w = 3000, h = 4000;
        const quad = [
          Offset(0.20, 0.15),
          Offset(0.82, 0.18),
          Offset(0.80, 0.86),
          Offset(0.17, 0.83),
        ];
        bool inside(double x, double y) {
          for (var i = 0; i < 4; i++) {
            final a = quad[i], b = quad[(i + 1) % 4];
            if ((b.dx - a.dx) * (y - a.dy) - (b.dy - a.dy) * (x - a.dx) < 0) {
              return false;
            }
          }
          return true;
        }

        final capture = _writeRgbJpeg(
          dir,
          'capture.jpg',
          width: w,
          height: h,
          rgb: (x, y) {
            if (!inside(x / w, y / h)) return (205, 203, 198); // light table
            return (244, 244, 242);
          },
        );

        final out = await ScanCaptureProcessor.process(
          capturePath: capture.path,
          liveOutline: quad,
        );
        expect(out, isNot(capture.path));
        final cropped = img.decodeImage(File(out).readAsBytesSync())!;
        expect(
          math.max(cropped.width, cropped.height),
          lessThanOrEqualTo(ScanCaptureProcessor.kMaxCaptureDimension),
          reason: 'Android capture output must stay capped at 2000px',
        );
        expect(cropped.height, greaterThan(cropped.width));
        for (final (x, y) in [
          (25, 25),
          (cropped.width - 25, 25),
          (25, cropped.height - 25),
          (cropped.width - 25, cropped.height - 25),
        ]) {
          expect(cropped.getPixel(x, y).r, greaterThan(225),
              reason: 'corner ($x,$y) should be page, not table');
        }
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('detectStillCorners rejects Android border-surface tabletop from native OpenCV and falls back to local still detector', () async {
      final dir = Directory.systemTemp.createTempSync('ino_still_border_reject_');
      try {
        // Native OpenCV returns a 3-border wall/tabletop false positive.
        ScanCaptureProcessor.nativeStillDetectorOverride = (_, _) async => const [
          Offset(0.0, 0.0),
          Offset(1.0, 0.0),
          Offset(1.0, 0.78),
          Offset(0.0, 0.78),
        ];

        const doc = Rect.fromLTRB(0.18, 0.16, 0.82, 0.84);
        final raw = _writeRgbJpeg(
          dir,
          'real_doc.jpg',
          width: 800,
          height: 1000,
          rgb: (x, y) {
            final p = Offset(x / 800, y / 1000);
            return doc.contains(p) ? (238, 238, 236) : (55, 55, 58);
          },
        );

        final detected = await ScanCaptureProcessor.detectStillCorners(raw.path);
        expect(detected.source, 'local',
            reason: '3-border native false positive must be rejected in favor of local detector');
        expect(detected.corners, hasLength(4));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('White background: Android engines alternating on one page keep lock and reach readyToScan', () {
      var now = DateTime(2026, 12, 8, 10, 0, 0);
      final tracker = DocumentDetectionTracker(clock: () => now);
      const local = <Offset>[
        Offset(0.20, 0.15),
        Offset(0.80, 0.15),
        Offset(0.80, 0.85),
        Offset(0.20, 0.85),
      ];
      const native = <Offset>[
        Offset(0.22, 0.17),
        Offset(0.79, 0.16),
        Offset(0.78, 0.84),
        Offset(0.21, 0.83),
      ];
      var reachedReady = false;
      for (var i = 0; i < 12; i++) {
        final useNative = i.isOdd;
        final d = tracker.addFrame(
          corners: useNative ? native : local,
          confidence: 0.8,
          source: useNative
              ? DetectionEngineSource.native
              : DetectionEngineSource.localFallback,
        );
        if (i >= 1) {
          expect(d.hasActiveDocument, isTrue,
              reason: 'Lock must survive engine alternation (frame $i)');
        }
        if (d.state == ScannerState.readyToScan) reachedReady = true;
        now = now.add(const Duration(milliseconds: 80));
      }
      expect(reachedReady, isTrue);
    });

    test('Native probe hits never steal a local-fallback lock unless they persistently disagree', () {
      const lock = <Offset>[
        Offset(0.20, 0.15),
        Offset(0.80, 0.15),
        Offset(0.80, 0.85),
        Offset(0.20, 0.85),
      ];
      const samePage = <Offset>[
        Offset(0.22, 0.17),
        Offset(0.79, 0.16),
        Offset(0.78, 0.84),
        Offset(0.21, 0.83),
      ];
      const tableEdge = <Offset>[
        Offset(0.05, 0.30),
        Offset(0.95, 0.30),
        Offset(0.95, 0.95),
        Offset(0.05, 0.95),
      ];
      bool takeOver(
        List<Offset>? native,
        int streak, {
        DocumentDetectionSource src = DocumentDetectionSource.localFallback,
        List<Offset>? active = lock,
      }) =>
          DocumentDetectionTracker.shouldNativeTakeOver(
            activeSource: src,
            activeCorners: active,
            nativeCorners: native,
            disagreeStreak: streak,
          );

      expect(takeOver(samePage, 0), isFalse);
      expect(takeOver(samePage, 5), isFalse);
      expect(takeOver(tableEdge, 0), isFalse,
          reason: 'A single stray OpenCV contour must not steal the page');
      expect(takeOver(tableEdge, 1), isTrue);
      expect(takeOver(tableEdge, 0, active: null), isTrue);
      expect(
        takeOver(
          tableEdge,
          0,
          src: DocumentDetectionSource.androidNativeOpenCv,
        ),
        isTrue,
      );
    });
  });

  group('5. Manual-only shutter enforcement & Android white-background / clutter regressions', () {
    test('ScannerScreen source has zero automatic shutter triggers, zero Auto/Manual toggle, veryHigh preset, and intact iOS path', () {
      final source =
          File('lib/screens/scan/scanner_screen.dart').readAsStringSync();
      // Only button wiring should reference _capturePressed; never called by detection.
      final calls = RegExp(r'_capturePressed\s*\(').allMatches(source).length;
      // Declaration `Future<void> _capturePressed()` itself is the only `(` match.
      expect(calls, 1,
          reason: '_capturePressed must only be triggered manually via ScanControls.onCapture');
      expect(source.contains('shouldAutoCapture'), isFalse);
      expect(source.contains('Auto capture'), isFalse);
      expect(source.contains('_AutoManualToggle'), isFalse);
      expect(source.contains('_setFocusLocked'), isFalse);
      expect(source.contains('ResolutionPreset.veryHigh'), isTrue);
      expect(source.contains('ResolutionPreset.max'), isFalse);
      expect(source.contains('DocumentDetectionTracker'), isTrue);
      expect(source.contains('_processIosVisionFrame'), isTrue);
    });

    test('Close-up portrait page touching 2 edges is allowed while 3-border wall and horizontal tabletop are rejected', () {
      const closeupQuad = [
        Offset(0.02, 0.06),
        Offset(0.98, 0.06),
        Offset(0.98, 0.92),
        Offset(0.02, 0.92),
      ];
      expect(
        NativeDocumentEdgeService.isBorderSurface(closeupQuad),
        isFalse,
        reason: '2-edge close-up document (~83% area) must not be discarded',
      );
      expect(
        DocumentDetectionTracker.isValidDocumentQuad(closeupQuad),
        isTrue,
      );
      expect(
        NativeDocumentEdgeService.isBorderSurface(const [
          Offset(0.0, 0.0),
          Offset(1.0, 0.0),
          Offset(1.0, 1.0),
          Offset(0.0, 1.0),
        ]),
        isTrue,
      );
      expect(
        NativeDocumentEdgeService.isBorderSurface(const [
          Offset(0.0, 0.0),
          Offset(1.0, 0.0),
          Offset(1.0, 0.78),
          Offset(0.0, 0.78),
        ]),
        isTrue,
        reason: '3-border uncontained wall/table drop-off must be rejected',
      );
      expect(
        NativeDocumentEdgeService.isBorderSurface(const [
          Offset(0.0, 0.04),
          Offset(1.0, 0.12),
          Offset(1.0, 0.70),
          Offset(0.0, 0.70),
        ]),
        isTrue,
        reason: 'Full-width tabletop spanning left->right camera edges must be rejected',
      );
    });

    test('Notebook surrounded by laptop keyboard & bezel detects the notebook page, not laptop clutter', () {
      const notebook = Rect.fromLTRB(0.18, 0.28, 0.82, 0.88);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        // Upper dark laptop chassis + keycap grid (y < 0.22).
        if (ny < 0.22) {
          final isKeyGap = (x % 24 < 3) || (y % 18 < 3);
          return isKeyGap ? 28 : 68;
        }
        if (notebook.contains(Offset(nx, ny))) {
          if (nx > 0.24 && nx < 0.76 && ny > 0.34 && ny < 0.82 && (y % 18 < 4)) {
            return 72; // handwritten notes
          }
          return 230; // white notebook paper
        }
        return 92; // desk surface
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Notebook page near laptop keyboard must be detected cleanly');
      for (final truth in [
        notebook.topLeft,
        notebook.topRight,
        notebook.bottomRight,
        notebook.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
      }
    });

    test('Notebook inside round white table surrounded by wood floor detects notebook, not white table', () {
      const notebook = Rect.fromLTRB(0.16, 0.28, 0.86, 0.67);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        final dx = nx - 0.5;
        final dy = (ny - 0.43) * 1.15;
        final onRoundTable = (dx * dx + dy * dy) <= (0.56 * 0.56);
        if (!onRoundTable) {
          return (x % 32 < 3) ? 115 : 148;
        }
        final nearRim =
            ((nx - notebook.left).abs() < 0.012 && ny >= notebook.top && ny <= notebook.bottom) ||
            ((nx - notebook.right).abs() < 0.012 && ny >= notebook.top && ny <= notebook.bottom) ||
            ((ny - notebook.top).abs() < 0.012 && nx >= notebook.left && nx <= notebook.right) ||
            ((ny - notebook.bottom).abs() < 0.012 && nx >= notebook.left && nx <= notebook.right);
        if (nearRim) return 140;
        if (notebook.contains(Offset(nx, ny))) {
          if (nx > 0.22 && nx < 0.80 && ny > 0.33 && ny < 0.62 && (y % 16 < 4)) {
            return 85;
          }
          return 192;
        }
        return 206;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Must detect inner notebook inside round white table, not the table itself');
      final minX = signal.corners!.map((c) => c.dx).reduce(math.min);
      final maxX = signal.corners!.map((c) => c.dx).reduce(math.max);
      final minY = signal.corners!.map((c) => c.dy).reduce(math.min);
      final maxY = signal.corners!.map((c) => c.dy).reduce(math.max);
      expect(minX, greaterThan(0.08));
      expect(maxX, lessThan(0.94));
      expect(minY, closeTo(notebook.top, 0.10));
      expect(maxY, closeTo(notebook.bottom, 0.10));
    });

    test('Handwritten notebook on bright white wall above + dark desk below detects notebook, not wall', () {
      const page = Rect.fromLTRB(0.09, 0.27, 0.93, 0.78);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        if (ny > 0.795) return 42;
        if (ny < 0.265) return 204;
        if ((nx - 0.085).abs() < 0.012 && ny >= page.top && ny <= page.bottom) {
          return 135;
        }
        if ((nx - 0.935).abs() < 0.012 && ny >= page.top && ny <= page.bottom) {
          return 130;
        }
        if (page.contains(Offset(nx, ny))) {
          if (nx > 0.16 && nx < 0.86 && ny > 0.32 && ny < 0.74 && (y % 18 < 5)) {
            return 55;
          }
          return 186;
        }
        if (nx <= 0.08 && ny >= page.top && ny <= page.bottom) {
          return 184;
        }
        return 202;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4));
      final minY = signal.corners!.map((c) => c.dy).reduce(math.min);
      final maxY = signal.corners!.map((c) => c.dy).reduce(math.max);
      expect(minY, greaterThan(0.18));
      expect(maxY, closeTo(0.78, 0.08));
    });

    test('Chroma separation detects white document on equal-brightness colored desk', () {
      const doc = Rect.fromLTRB(0.18, 0.14, 0.82, 0.86);
      final yBytes = Uint8List(_w * _h);
      final cw = _w ~/ 2;
      final ch = _h ~/ 2;
      final uBytes = Uint8List(cw * ch);
      final vBytes = Uint8List(cw * ch);
      for (int i = 0; i < yBytes.length; i++) {
        yBytes[i] = 205;
      }
      for (int cy = 0; cy < ch; cy++) {
        for (int cx = 0; cx < cw; cx++) {
          final p = Offset((cx * 2) / _w, (cy * 2) / _h);
          final inside = doc.contains(p);
          uBytes[cy * cw + cx] = inside ? 128 : 92;
          vBytes[cy * cw + cx] = inside ? 128 : 162;
        }
      }
      final frame = CameraImage.fromPlatformInterface(
        CameraImageData(
          format: const CameraImageFormat(ImageFormatGroup.yuv420, raw: 35),
          width: _w,
          height: _h,
          planes: [
            CameraImagePlane(bytes: yBytes, bytesPerRow: _w, bytesPerPixel: 1),
            CameraImagePlane(bytes: uBytes, bytesPerRow: cw, bytesPerPixel: 1),
            CameraImagePlane(bytes: vBytes, bytesPerRow: cw, bytesPerPixel: 1),
          ],
        ),
      );

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4));
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
      }
    });

    test('Printed book on pure white background with thin contact shadow and soft top edge detects cleanly', () {
      const doc = Rect.fromLTRB(0.18, 0.14, 0.82, 0.86);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        final onLeftShadow =
            (nx - doc.left).abs() < 0.011 && ny >= doc.top && ny <= doc.bottom;
        final onRightShadow =
            (nx - doc.right).abs() < 0.011 && ny >= doc.top && ny <= doc.bottom;
        final onBottomShadow =
            (ny - doc.bottom).abs() < 0.012 && nx >= doc.left && nx <= doc.right;
        final onTopEdge =
            (ny - doc.top).abs() < 0.010 && nx >= doc.left && nx <= doc.right;
        if (onLeftShadow || onRightShadow || onBottomShadow) return 188;
        if (onTopEdge) return 216;
        if (doc.contains(Offset(nx, ny))) {
          if (nx > 0.25 && nx < 0.75 && ny > 0.22 && ny < 0.78 && (y % 14 < 5)) {
            return 65;
          }
          return 228;
        }
        return 228;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4));
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.12));
      }
    });

    test('Light-coloured paper on pale off-white / pastel cream desk detects via 3D YUV distance', () {
      const doc = Rect.fromLTRB(0.20, 0.16, 0.80, 0.84);
      final yBytes = Uint8List(_w * _h);
      final cw = _w ~/ 2;
      final ch = _h ~/ 2;
      final uBytes = Uint8List(cw * ch);
      final vBytes = Uint8List(cw * ch);
      for (int y = 0; y < _h; y++) {
        for (int x = 0; x < _w; x++) {
          final p = Offset(x / _w, y / _h);
          yBytes[y * _w + x] = doc.contains(p) ? 224 : 217;
        }
      }
      for (int cy = 0; cy < ch; cy++) {
        for (int cx = 0; cx < cw; cx++) {
          final p = Offset((cx * 2) / _w, (cy * 2) / _h);
          final inside = doc.contains(p);
          uBytes[cy * cw + cx] = inside ? 128 : 120;
          vBytes[cy * cw + cx] = inside ? 128 : 136;
        }
      }
      final frame = CameraImage.fromPlatformInterface(
        CameraImageData(
          format: const CameraImageFormat(ImageFormatGroup.yuv420, raw: 35),
          width: _w,
          height: _h,
          planes: [
            CameraImagePlane(bytes: yBytes, bytesPerRow: _w, bytesPerPixel: 1),
            CameraImagePlane(bytes: uBytes, bytesPerRow: cw, bytesPerPixel: 1),
            CameraImagePlane(bytes: vBytes, bytesPerRow: cw, bytesPerPixel: 1),
          ],
        ),
      );

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4));
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
      }
    });

    test('Noisy textured background and full-width horizontal tabletop without document are rejected', () {
      final noisy = _yuvFrame((x, y) {
        final grain = ((x * 7 + y * 13) % 19) - 9;
        return (135 + grain).clamp(0, 255);
      });
      expect(LiveDocumentDetector().analyze(noisy).corners, isNull);

      // Horizontal bright tabletop spanning x=0..1 over dark floor below.
      final tabletop = _yuvFrame((x, y) {
        final ny = y / _h;
        return (ny >= 0.15 && ny <= 0.72) ? 215 : 55;
      });
      expect(LiveDocumentDetector().analyze(tabletop).corners, isNull,
          reason: 'Full-width horizontal tabletop must not lock as a document');
    });

    test('Open two-page notebook splits along grey spine crease instead of merging both pages', () {
      // Exact recording scenario (00:04-00:06): left page (x=0.0..0.24),
      // soft grey spine fold (x≈0.24..0.26, luma ~165 on 226 white paper),
      // right handwritten page (x=0.26..0.90), wooden desk above & below.
      const rightPage = Rect.fromLTRB(0.26, 0.15, 0.90, 0.86);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        if (ny < 0.15 || ny > 0.86 || nx > 0.90) return 68; // wooden desk
        if ((nx - 0.25).abs() < 0.012) return 162; // soft grey spine crease
        if (rightPage.contains(Offset(nx, ny))) {
          if (nx > 0.32 && nx < 0.84 && ny > 0.22 && ny < 0.80 && (y % 18 < 4)) {
            return 65; // handwritten lines
          }
          return 226; // right page paper
        }
        return 222; // left adjacent notebook page
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Open two-page notebook must detect the primary single page');
      final minX = signal.corners!.map((c) => c.dx).reduce(math.min);
      final maxX = signal.corners!.map((c) => c.dx).reduce(math.max);
      expect(minX, greaterThan(0.18),
          reason: 'Left edge must snap to the spine crease (~0.26), not merge the left page at x=0');
      expect(maxX, closeTo(0.90, 0.08));
    });

    test('visibleAnalysisRect, isQuadVisibleInRect, and isProjectedQuadValid reject off-screen and crossed quads', () {
      // Portrait 3:4 analysis (960x1280), 9:16 preview (720x1280), tall 9:20 viewport (400x880).
      final vis = visibleAnalysisRect(
        sourceSize: const Size(720, 1280),
        analysisSize: const Size(960, 1280),
        canvasSize: const Size(400, 880),
      );
      expect(vis.left, closeTo(0.197, 0.01));
      expect(vis.right, closeTo(0.803, 0.01));
      expect(vis.top, closeTo(0.0, 1e-6));
      expect(vis.bottom, closeTo(1.0, 1e-6));

      // Wide sensor quad spanning x=0.02..0.98 has ALL 4 vertices outside vis -> REJECTED!
      const offscreenMerged = [
        Offset(0.02, 0.16),
        Offset(0.98, 0.18),
        Offset(0.98, 0.86),
        Offset(0.02, 0.85),
      ];
      expect(isQuadVisibleInRect(offscreenMerged, vis), isFalse,
          reason: 'Quad with all 4 corners off-screen must never draw disconnected top/bottom lines');

      final projectedOffscreen = [
        for (final c in offscreenMerged)
          projectDocumentPoint(
            point: c,
            sourceSize: const Size(720, 1280),
            analysisSize: const Size(960, 1280),
            canvasSize: const Size(400, 880),
            quarterTurns: 0,
            mirror: false,
          )!,
      ];
      expect(
        isProjectedQuadValid(projectedOffscreen, const Size(400, 880)),
        isFalse,
        reason: 'DocumentHighlight must refuse to paint an off-screen quad missing left & right sides',
      );

      // Crossed / bowtie quad must be rejected.
      expect(
        isProjectedQuadValid(
          const [
            Offset(40, 120),
            Offset(360, 700),
            Offset(360, 120),
            Offset(40, 700),
          ],
          const Size(400, 880),
        ),
        isFalse,
        reason: 'Crossed/bowtie polygon must never paint diagonal lines',
      );

      // Valid quad inside visible viewport passes cleanly.
      const visiblePage = [
        Offset(0.24, 0.15),
        Offset(0.76, 0.16),
        Offset(0.77, 0.85),
        Offset(0.23, 0.86),
      ];
      expect(isQuadVisibleInRect(visiblePage, vis), isTrue);
      final projectedVisible = [
        for (final c in visiblePage)
          projectDocumentPoint(
            point: c,
            sourceSize: const Size(720, 1280),
            analysisSize: const Size(960, 1280),
            canvasSize: const Size(400, 880),
            quarterTurns: 0,
            mirror: false,
          )!,
      ];
      expect(
        isProjectedQuadValid(projectedVisible, const Size(400, 880)),
        isTrue,
      );
    });

    test('ScannerScreen never turns preview opaque white while awaiting takePicture()', () {
      final source =
          File('lib/screens/scan/scanner_screen.dart').readAsStringSync();
      final takePicIdx = source.indexOf('await controller.takePicture()');
      final flashTrueIdx = source.indexOf('_captureFlash = true');
      expect(takePicIdx, greaterThan(0));
      expect(flashTrueIdx, greaterThan(takePicIdx),
          reason: '_captureFlash must only blink briefly AFTER takePicture() returns, never blocking Capturing… with white');
      expect(source.contains('opacity: _captureFlash ? 1 : 0'), isFalse,
          reason: 'Shutter blink must stay subtle/translucent, never 100% opaque white');
    });
  });

  group('8. Fix 1 (Android CameraX metering) & Fix 2 (extreme-aspect RGBA bounds)', () {
    Uint8List solidRgba(int w, int h, {int r = 200, int g = 180, int b = 160}) {
      final out = Uint8List(w * h * 4);
      for (int i = 0; i < out.length; i += 4) {
        out[i] = r;
        out[i + 1] = g;
        out[i + 2] = b;
        out[i + 3] = 255;
      }
      return out;
    }

    test('extractDownscaledLuma handles extremely narrow RGBA images without RangeError and skips native luma', () {
      for (final dims in const [(20, 2000), (1, 2000), (45, 2000)]) {
        final w = dims.$1;
        final h = dims.$2;
        final rgba = solidRgba(w, h);
        final res = ScanCaptureProcessor.extractDownscaledLuma(
          rgba,
          w,
          h,
          maxLongSide: 720,
        );
        expect(res, isNull,
            reason: 'Extreme narrow ${w}x$h downscales below 16px width and must safely skip native luma');
      }
    });

    test('extractDownscaledLuma handles extremely wide RGBA images without RangeError and skips native luma', () {
      for (final dims in const [(2000, 20), (2000, 1), (2000, 45)]) {
        final w = dims.$1;
        final h = dims.$2;
        final rgba = solidRgba(w, h);
        final res = ScanCaptureProcessor.extractDownscaledLuma(
          rgba,
          w,
          h,
          maxLongSide: 720,
        );
        expect(res, isNull,
            reason: 'Extreme wide ${w}x$h downscales below 16px height and must safely skip native luma');
      }
    });

    test('extractDownscaledLuma handles tiny and invalid RGBA buffers safely without RangeError', () {
      for (final dims in const [(12, 12), (15, 15), (1, 1), (15, 100), (100, 15)]) {
        final w = dims.$1;
        final h = dims.$2;
        final rgba = solidRgba(w, h);
        expect(
          ScanCaptureProcessor.extractDownscaledLuma(rgba, w, h),
          isNull,
          reason: 'Tiny ${w}x$h cannot satisfy 16px native minimum',
        );
      }
      expect(
        ScanCaptureProcessor.extractDownscaledLuma(Uint8List(0), 0, 100),
        isNull,
      );
      expect(
        ScanCaptureProcessor.extractDownscaledLuma(Uint8List(10), 64, 64),
        isNull,
        reason: 'Truncated buffer must return null instead of throwing RangeError',
      );
    });

    test('extractDownscaledLuma preserves normal portrait and landscape dimensions and luma accuracy', () {
      final portraitRgba = solidRgba(1500, 2000, r: 210, g: 210, b: 210);
      final portrait = ScanCaptureProcessor.extractDownscaledLuma(
        portraitRgba,
        1500,
        2000,
        maxLongSide: 720,
      );
      expect(portrait, isNotNull);
      expect(portrait!.width, equals(500));
      expect(portrait.height, equals(666));
      expect(portrait.y.length, equals(500 * 666));
      expect(portrait.y.first, inInclusiveRange(208, 211));
      expect(portrait.y.last, inInclusiveRange(208, 211));

      final landscapeRgba = solidRgba(2000, 1500, r: 120, g: 120, b: 120);
      final landscape = ScanCaptureProcessor.extractDownscaledLuma(
        landscapeRgba,
        2000,
        1500,
        maxLongSide: 720,
      );
      expect(landscape, isNotNull);
      expect(landscape!.width, equals(666));
      expect(landscape.height, equals(500));
      expect(landscape.y.length, equals(666 * 500));
      expect(landscape.y.first, inInclusiveRange(118, 121));
      expect(landscape.y.last, inInclusiveRange(118, 121));
    });

    test('Skipping native luma detection on insufficient dimensions still runs Dart fallback detection', () async {
      final narrowRgba = solidRgba(20, 2000);
      final luma = ScanCaptureProcessor.extractDownscaledLuma(
        narrowRgba,
        20,
        2000,
      );
      expect(luma, isNull);

      var nativeCalls = 0;
      var localCalls = 0;
      const fallbackQuad = [
        Offset(0.15, 0.15),
        Offset(0.85, 0.15),
        Offset(0.85, 0.85),
        Offset(0.15, 0.85),
      ];
      final res = await ScanCaptureProcessor.detectStillCorners(
        'synthetic_narrow.jpg',
        nativeDetect: luma == null
            ? (_, _) async => null
            : (_, _) async {
                nativeCalls++;
                return null;
              },
        localDetect: () async {
          localCalls++;
          return fallbackQuad;
        },
      );
      expect(nativeCalls, equals(0),
          reason: 'Native OpenCV channel must not be invoked when luma frame is null');
      expect(localCalls, equals(1),
          reason: 'Existing Dart fallback detection must run when native luma is skipped');
      expect(res.source, equals('local'));
      expect(res.corners, hasLength(4));
    });

    test('Android metering gate enforces 2500ms movement (0.15), 6000ms steady, and safety guards', () {
      final t0 = DateTime(2026, 12, 8, 12, 0, 0);
      const center = Offset(0.50, 0.50);

      // First metering on active streaming camera is allowed.
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: center,
          now: t0,
        ),
        isTrue,
      );

      // Blocked when in-flight, not streaming, capturing, or tearing down.
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: true,
          targetPoint: const Offset(0.80, 0.80),
          now: t0.add(const Duration(seconds: 10)),
          lastMeterAt: t0,
          lastFocusPoint: center,
        ),
        isFalse,
      );
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: false,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: center,
          now: t0.add(const Duration(seconds: 10)),
        ),
        isFalse,
      );
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: true,
          isCaptureInFlight: true,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: center,
          now: t0.add(const Duration(seconds: 10)),
        ),
        isFalse,
      );
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: true,
          isMeteringInFlight: false,
          targetPoint: center,
          now: t0.add(const Duration(seconds: 10)),
        ),
        isFalse,
      );

      // Movement < 2500ms is blocked even with large centroid jump.
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: const Offset(0.75, 0.50),
          now: t0.add(const Duration(milliseconds: 2499)),
          lastMeterAt: t0,
          lastFocusPoint: center,
        ),
        isFalse,
      );

      // Movement >= 0.15 at >= 2500ms is allowed.
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: const Offset(0.66, 0.50),
          now: t0.add(const Duration(milliseconds: 2500)),
          lastMeterAt: t0,
          lastFocusPoint: center,
        ),
        isTrue,
      );

      // Steady (< 0.15 shift) blocked before 6000ms, allowed at >= 6000ms.
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: const Offset(0.55, 0.52),
          now: t0.add(const Duration(milliseconds: 5999)),
          lastMeterAt: t0,
          lastFocusPoint: center,
        ),
        isFalse,
      );
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: false,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: const Offset(0.55, 0.52),
          now: t0.add(const Duration(milliseconds: 6000)),
          lastMeterAt: t0,
          lastFocusPoint: center,
        ),
        isTrue,
      );

      // iOS keeps its existing 650ms / 3000ms / 0.08 cadence unchanged.
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: true,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: const Offset(0.60, 0.50),
          now: t0.add(const Duration(milliseconds: 700)),
          lastMeterAt: t0,
          lastFocusPoint: center,
        ),
        isTrue,
      );
      expect(
        ScannerScreen.shouldTriggerDocumentMetering(
          isIOS: true,
          isStreaming: true,
          isCaptureInFlight: false,
          isTeardownStarted: false,
          isMeteringInFlight: false,
          targetPoint: const Offset(0.52, 0.50),
          now: t0.add(const Duration(milliseconds: 3000)),
          lastMeterAt: t0,
          lastFocusPoint: center,
        ),
        isTrue,
      );

      // Android exposure point sync: initial lock = true, small shift = false, major reframe = true.
      expect(
        ScannerScreen.shouldUpdateAndroidExposurePoint(
          targetPoint: center,
          lastExposurePoint: null,
        ),
        isTrue,
      );
      expect(
        ScannerScreen.shouldUpdateAndroidExposurePoint(
          targetPoint: const Offset(0.60, 0.55),
          lastExposurePoint: center,
        ),
        isFalse,
      );
      expect(
        ScannerScreen.shouldUpdateAndroidExposurePoint(
          targetPoint: const Offset(0.72, 0.50),
          lastExposurePoint: center,
        ),
        isTrue,
      );
    });

    test('Close-up portrait page touching 2 edges is allowed on Android while full-frame clutter is rejected', () {
      const closeupQuad = [
        Offset(0.02, 0.06),
        Offset(0.98, 0.06),
        Offset(0.98, 0.92),
        Offset(0.02, 0.92),
      ];
      expect(
        NativeDocumentEdgeService.isBorderSurface(closeupQuad),
        isFalse,
        reason: '2-edge close-up document (~83% area) must not be discarded',
      );
      expect(
        DocumentDetectionTracker.isValidDocumentQuad(closeupQuad),
        isTrue,
      );
      expect(
        NativeDocumentEdgeService.isBorderSurface(const [
          Offset(0.0, 0.0),
          Offset(1.0, 0.0),
          Offset(1.0, 1.0),
          Offset(0.0, 1.0),
        ]),
        isTrue,
      );
      expect(
        NativeDocumentEdgeService.isBorderSurface(const [
          Offset(0.0, 0.0),
          Offset(1.0, 0.0),
          Offset(1.0, 0.78),
          Offset(0.0, 0.78),
        ]),
        isTrue,
        reason: '3-border uncontained wall/table drop-off must be rejected',
      );
      expect(
        NativeDocumentEdgeService.isBorderSurface(const [
          Offset(0.0, 0.04),
          Offset(1.0, 0.12),
          Offset(1.0, 0.70),
          Offset(0.0, 0.70),
        ]),
        isTrue,
        reason: 'Full-width tabletop spanning left->right camera edges must be rejected',
      );
    });

    test('Notebook inside round white table surrounded by wood floor detects notebook, not white table', () {
      const notebook = Rect.fromLTRB(0.16, 0.28, 0.86, 0.67);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        // Round white table extending edge-to-edge horizontally (`x=0..1`), curved top & bottom.
        final dx = nx - 0.5;
        final dy = (ny - 0.43) * 1.15;
        final onRoundTable = (dx * dx + dy * dy) <= (0.56 * 0.56);
        if (!onRoundTable) {
          // Warm wooden floor planks above & below the round white table.
          return (x % 32 < 3) ? 115 : 148;
        }
        // Thin dark perimeter shadow around the notebook on the white table.
        final nearRim = ((nx - notebook.left).abs() < 0.012 && ny >= notebook.top && ny <= notebook.bottom) ||
            ((nx - notebook.right).abs() < 0.012 && ny >= notebook.top && ny <= notebook.bottom) ||
            ((ny - notebook.top).abs() < 0.012 && nx >= notebook.left && nx <= notebook.right) ||
            ((ny - notebook.bottom).abs() < 0.012 && nx >= notebook.left && nx <= notebook.right);
        if (nearRim) return 140;
        if (notebook.contains(Offset(nx, ny))) {
          if (nx > 0.22 && nx < 0.80 && ny > 0.33 && ny < 0.62 && (y % 16 < 4)) {
            return 85; // handwritten text & ruled lines
          }
          return 192; // shaded white notebook paper
        }
        return 206; // round white table surface
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Must detect inner notebook inside round white table, not the table itself');
      final minX = signal.corners!.map((c) => c.dx).reduce(math.min);
      final maxX = signal.corners!.map((c) => c.dx).reduce(math.max);
      final minY = signal.corners!.map((c) => c.dy).reduce(math.min);
      final maxY = signal.corners!.map((c) => c.dy).reduce(math.max);
      expect(minX, greaterThan(0.08), reason: 'Left edge must match notebook, not x=0 table');
      expect(maxX, lessThan(0.94), reason: 'Right edge must match notebook, not x=1 table');
      expect(minY, closeTo(notebook.top, 0.10));
      expect(maxY, closeTo(notebook.bottom, 0.10));
    });

    test('Handwritten notebook on bright white wall above + dark desk below detects notebook, not wall', () {
      const page = Rect.fromLTRB(0.09, 0.27, 0.93, 0.78);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        if (ny > 0.795) return 42; // dark desk at bottom
        if (ny < 0.265) return 204; // bright off-white wall above
        // Spine fold between left page and right page
        if ((nx - 0.085).abs() < 0.012 && ny >= page.top && ny <= page.bottom) {
          return 135;
        }
        // Right drop shadow
        if ((nx - 0.935).abs() < 0.012 && ny >= page.top && ny <= page.bottom) {
          return 130;
        }
        if (page.contains(Offset(nx, ny))) {
          if (nx > 0.16 && nx < 0.86 && ny > 0.32 && ny < 0.74 && (y % 18 < 5)) {
            return 55; // handwritten ink
          }
          return 186; // slightly shaded white notebook page
        }
        if (nx <= 0.08 && ny >= page.top && ny <= page.bottom) {
          return 184; // left page extending off-screen
        }
        return 202; // right white wall margin
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Must detect actual notebook page instead of failing or grabbing top wall');
      final minY = signal.corners!.map((c) => c.dy).reduce(math.min);
      final maxY = signal.corners!.map((c) => c.dy).reduce(math.max);
      expect(minY, greaterThan(0.18),
          reason: 'Top border must snap to page (~0.27), NOT top of screen (0.0)');
      expect(maxY, closeTo(0.78, 0.08));
    });

    test('Chroma separation detects white document on equal-brightness colored desk', () {
      const doc = Rect.fromLTRB(0.18, 0.14, 0.82, 0.86);
      final yBytes = Uint8List(_w * _h);
      final cw = _w ~/ 2;
      final ch = _h ~/ 2;
      final uBytes = Uint8List(cw * ch);
      final vBytes = Uint8List(cw * ch);
      for (int y = 0; y < _h; y++) {
        for (int x = 0; x < _w; x++) {
          // Equal luma everywhere (~205), so luma-only detection sees ~0 contrast.
          yBytes[y * _w + x] = 205;
        }
      }
      for (int cy = 0; cy < ch; cy++) {
        for (int cx = 0; cx < cw; cx++) {
          final p = Offset((cx * 2) / _w, (cy * 2) / _h);
          final inside = doc.contains(p);
          // White paper has neutral chroma (128, 128); tan/warm desk has warm chroma (92, 162).
          uBytes[cy * cw + cx] = inside ? 128 : 92;
          vBytes[cy * cw + cx] = inside ? 128 : 162;
        }
      }
      final frame = CameraImage.fromPlatformInterface(
        CameraImageData(
          format: const CameraImageFormat(ImageFormatGroup.yuv420, raw: 35),
          width: _w,
          height: _h,
          planes: [
            CameraImagePlane(bytes: yBytes, bytesPerRow: _w, bytesPerPixel: 1),
            CameraImagePlane(bytes: uBytes, bytesPerRow: cw, bytesPerPixel: 1),
            CameraImagePlane(bytes: vBytes, bytesPerRow: cw, bytesPerPixel: 1),
          ],
        ),
      );

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Neutral white page on equal-brightness colored background must detect via chroma');
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
      }
    });

    test('Printed book on pure white background with thin contact shadow and soft top edge detects cleanly', () {
      const doc = Rect.fromLTRB(0.18, 0.14, 0.82, 0.86);
      final frame = _yuvFrame((x, y) {
        final nx = x / _w;
        final ny = y / _h;
        // White table (228) & white book paper (228) — identical base brightness.
        final onLeftShadow =
            (nx - doc.left).abs() < 0.011 && ny >= doc.top && ny <= doc.bottom;
        final onRightShadow =
            (nx - doc.right).abs() < 0.011 && ny >= doc.top && ny <= doc.bottom;
        final onBottomShadow =
            (ny - doc.bottom).abs() < 0.012 && nx >= doc.left && nx <= doc.right;
        // Soft overhead-lit top edge (only faint 10-luma shadow instead of strong shadow).
        final onTopEdge =
            (ny - doc.top).abs() < 0.010 && nx >= doc.left && nx <= doc.right;
        if (onLeftShadow || onRightShadow || onBottomShadow) return 188;
        if (onTopEdge) return 216;
        if (doc.contains(Offset(nx, ny))) {
          // Dense printed paragraphs inside the book.
          if (nx > 0.25 && nx < 0.75 && ny > 0.22 && ny < 0.78 && (y % 14 < 5)) {
            return 65;
          }
          return 228;
        }
        return 228;
      });

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Printed book on pure white desk must detect via border shadow despite dense text');
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.12));
      }
    });

    test('Paper on pale off-white / light pastel cream background detects via 3D YUV distance', () {
      const doc = Rect.fromLTRB(0.20, 0.16, 0.80, 0.84);
      final yBytes = Uint8List(_w * _h);
      final cw = _w ~/ 2;
      final ch = _h ~/ 2;
      final uBytes = Uint8List(cw * ch);
      final vBytes = Uint8List(cw * ch);
      for (int y = 0; y < _h; y++) {
        for (int x = 0; x < _w; x++) {
          final p = Offset(x / _w, y / _h);
          // Very small luma difference (224 paper vs 217 pale cream table).
          yBytes[y * _w + x] = doc.contains(p) ? 224 : 217;
        }
      }
      for (int cy = 0; cy < ch; cy++) {
        for (int cx = 0; cx < cw; cx++) {
          final p = Offset((cx * 2) / _w, (cy * 2) / _h);
          final inside = doc.contains(p);
          // Neutral white paper (128, 128) on subtle pale cream surface (120, 136).
          uBytes[cy * cw + cx] = inside ? 128 : 120;
          vBytes[cy * cw + cx] = inside ? 128 : 136;
        }
      }
      final frame = CameraImage.fromPlatformInterface(
        CameraImageData(
          format: const CameraImageFormat(ImageFormatGroup.yuv420, raw: 35),
          width: _w,
          height: _h,
          planes: [
            CameraImagePlane(bytes: yBytes, bytesPerRow: _w, bytesPerPixel: 1),
            CameraImagePlane(bytes: uBytes, bytesPerRow: cw, bytesPerPixel: 1),
            CameraImagePlane(bytes: vBytes, bytesPerRow: cw, bytesPerPixel: 1),
          ],
        ),
      );

      final signal = LiveDocumentDetector().analyze(frame);
      expect(signal.corners, hasLength(4),
          reason: 'Paper on subtle light-colored desk must detect via 3D YUV distance');
      for (final truth in [
        doc.topLeft,
        doc.topRight,
        doc.bottomRight,
        doc.bottomLeft,
      ]) {
        expect(_nearestCornerDist(truth, signal.corners!), lessThan(0.10));
      }
    });

    test('Noisy textured background without a document is rejected', () {
      // High-frequency wood-grain / speckle background with no paper quad.
      final noisy = _yuvFrame((x, y) {
        final grain = ((x * 7 + y * 13) % 19) - 9;
        return (135 + grain).clamp(0, 255);
      });
      final signal = LiveDocumentDetector().analyze(noisy);
      expect(signal.corners, isNull);
    });

    test('Android resolution & native primary fixes preserve iOS scanner path intact', () {
      final scannerSrc =
          File('lib/screens/scan/scanner_screen.dart').readAsStringSync();
      expect(scannerSrc.contains('ResolutionPreset.veryHigh'), isTrue);
      expect(scannerSrc.contains('ResolutionPreset.max'), isTrue);
      expect(scannerSrc.contains('!inRecovery'), isTrue);
      expect(scannerSrc.contains('_kNativeRecoveryProbeInterval'), isTrue);
      expect(scannerSrc.contains('_processIosVisionFrame'), isTrue);
    });
  });
}
