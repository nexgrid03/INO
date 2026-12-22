import 'dart:io' show File;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException;
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart';
import 'package:path_provider/path_provider.dart';

/// Signature for injecting a fake Android ML Kit scan result in tests.
typedef AndroidDocumentScanInvoker = Future<List<String>?> Function({
  required int pageLimit,
  required bool allowGalleryImport,
  required ScannerMode mode,
});

/// Wraps native on-device document scanners:
/// - Android: Google ML Kit Document Scanner (powered by Google Play services)
/// - iOS: Apple VisionKit Document Scanner (VNDocumentCameraViewController)
///
/// Both engines perform real machine-learning auto edge detection (live boundary
/// highlight), perspective correction, auto-crop and multi-page scanning.
///
/// If native document scanning is unavailable (e.g. no Play services, low-RAM
/// device under 1.7 GB, offline first use before module download, or simulator),
/// callers catch scan failures and fall back to the existing in-app camera.
class DocumentScannerService {
  DocumentScannerService._();
  static final DocumentScannerService instance = DocumentScannerService._();

  static const MethodChannel _iosChannel =
      MethodChannel('ino/document_scanner');

  /// Test-only hook to simulate Android ML Kit success, cancel (`null`), or
  /// error (`PlatformException`) without invoking the native Android Activity.
  @visibleForTesting
  AndroidDocumentScanInvoker? androidScanOverride;

  /// True where the native document scanner is available (Android and iOS).
  /// Never touches `dart:io` Platform on web.
  bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// Returns true if [error] corresponds to user cancellation (e.g. back button
  /// or cancel tapped in native ML Kit / VisionKit document scanner activity).
  static bool isUserCancelled(dynamic error) {
    if (error is PlatformException) {
      final msg = error.message?.toLowerCase() ?? '';
      final code = error.code.toLowerCase();
      return msg.contains('cancel') || code.contains('cancel');
    }
    final str = error.toString().toLowerCase();
    return str.contains('cancel');
  }

  /// True when the platform channel has no native plugin registered (e.g.
  /// headless unit/widget tests or unsupported desktop hosts).
  static bool isMissingPluginError(dynamic error) =>
      error is MissingPluginException;

  /// Returns a concise, user-facing notice explaining why the scanner fell back
  /// to the built-in camera on Android (module downloading, offline first use,
  /// or unsupported low-RAM / non-Play-Services device).
  static String fallbackMessageForError(dynamic error) {
    final lower = error.toString().toLowerCase();
    if (lower.contains('download') ||
        lower.contains('install') ||
        lower.contains('waiting') ||
        lower.contains('pending')) {
      return 'Document scanner module is downloading. Using built-in camera.';
    }
    if (lower.contains('network') ||
        lower.contains('internet') ||
        lower.contains('offline') ||
        lower.contains('connection')) {
      return 'Smart scanner needs internet on first use. Using built-in camera.';
    }
    return 'Smart document scanner is unavailable on this device. Using built-in camera.';
  }

  /// Launches the scanner for a MULTI-PAGE session (up to [pageLimit] pages)
  /// and returns the persisted scanned JPEG page paths in order, or `null` if
  /// the user cancelled.
  ///
  /// Throws on a genuine scanning failure (unsupported device < 1.7 GB RAM,
  /// missing Play Services, offline first-time download failure, etc.) so the
  /// caller can fall back cleanly to the in-app camera.
  Future<List<String>?> scanPages({
    int pageLimit = 20,
    bool allowGalleryImport = true,
    ScannerMode mode = ScannerMode.full,
  }) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      try {
        final result =
            await _iosChannel.invokeMethod<List<dynamic>>('scanPages', {
          'pageLimit': pageLimit,
        });
        if (result == null || result.isEmpty) return null;
        return result.cast<String>().toList();
      } on PlatformException catch (e) {
        if (isUserCancelled(e)) return null;
        rethrow;
      }
    }

    final override = androidScanOverride;
    if (override != null) {
      try {
        final images = await override(
          pageLimit: pageLimit,
          allowGalleryImport: allowGalleryImport,
          mode: mode,
        );
        if (images == null || images.isEmpty) return null;
        return _persistScannedPages(images);
      } on PlatformException catch (e) {
        if (isUserCancelled(e)) return null;
        rethrow;
      }
    }

    final scanner = DocumentScanner(
      options: DocumentScannerOptions(
        documentFormats: const {DocumentFormat.jpeg},
        mode: mode,
        pageLimit: pageLimit,
        isGalleryImport: allowGalleryImport,
      ),
    );
    var pluginMissing = false;
    try {
      final result = await scanner.scanDocument();
      final images = result.images;
      if (images == null || images.isEmpty) return null; // cancelled
      return _persistScannedPages(images);
    } on MissingPluginException {
      pluginMissing = true;
      rethrow;
    } on PlatformException catch (e) {
      if (isUserCancelled(e)) return null; // user pressed back / cancelled
      rethrow;
    } finally {
      if (!pluginMissing) {
        try {
          await scanner.close();
        } catch (_) {}
      }
    }
  }

  /// Copies ML Kit's temporary cache JPEGs into the app's temp directory so
  /// Google Play services cannot evict them before OCR, PDF assembly, or upload.
  Future<List<String>> _persistScannedPages(List<String> rawPaths) async {
    String? tempDirPath;
    try {
      tempDirPath = (await getTemporaryDirectory()).path;
    } catch (_) {
      tempDirPath = null;
    }

    final ts = DateTime.now().microsecondsSinceEpoch;
    final persisted = <String>[];
    for (int i = 0; i < rawPaths.length; i++) {
      var normalized = rawPaths[i].trim();
      if (normalized.isEmpty) continue;
      if (normalized.startsWith('file://')) {
        try {
          normalized = Uri.parse(normalized).toFilePath();
        } catch (_) {}
      }

      final src = File(normalized);
      if (!await src.exists() || await src.length() <= 0) {
        continue;
      }

      if (tempDirPath != null) {
        try {
          final dest = '$tempDirPath/ino_mlkit_${ts}_$i.jpg';
          await src.copy(dest);
          persisted.add(dest);
          continue;
        } catch (_) {
          // Fall back to the original readable file path if copy fails.
        }
      }
      persisted.add(normalized);
    }
    return persisted;
  }

  /// Launches the scanner and returns the file path of the first scanned page,
  /// or `null` if the user cancelled. Throws on a genuine scanning failure so
  /// the caller can surface an error. (Single-page convenience used by the
  /// Add Document "Scan" source.)
  Future<String?> scan({bool allowGalleryImport = true}) async {
    final pages = await scanPages(
      pageLimit: 1,
      allowGalleryImport: allowGalleryImport,
    );
    return (pages == null || pages.isEmpty) ? null : pages.first;
  }
}
