import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';

/// Outcome of presenting a local PDF via the iOS-only native PDFKit viewer.
enum IosPdfOpenResult {
  opened,
  invalidPdf,
  fileNotFound,
  unavailable,
  error,
}

/// Thin iOS-only MethodChannel wrapper for rendering PDF pages natively with
/// Apple's PDFKit (`PDFView`) in `ios/Runner/AppDelegate.swift`.
///
/// Android and other platforms always receive [IosPdfOpenResult.unavailable]
/// and keep their existing `OpenFilex` flow unchanged.
class IosPdfViewerService {
  IosPdfViewerService._();
  static final IosPdfViewerService instance = IosPdfViewerService._();

  static const MethodChannel _channel = MethodChannel('ino/pdf_viewer');

  /// Test-only override for deterministic unit/widget tests on non-iOS hosts.
  @visibleForTesting
  Future<IosPdfOpenResult> Function(String filePath, String title)?
      openPdfOverride;

  @visibleForTesting
  static bool? debugIsIosOverride;

  @visibleForTesting
  void resetForTest() {
    openPdfOverride = null;
    debugIsIosOverride = null;
  }

  static bool get _isIos => debugIsIosOverride ?? (!kIsWeb && Platform.isIOS);

  /// True when running on iOS (the only platform that uses the native PDFKit
  /// viewer). Android and other platforms always return false.
  static bool get isSupportedPlatform => _isIos;

  Future<IosPdfOpenResult> openPdf({
    required String filePath,
    required String title,
  }) async {
    final override = openPdfOverride;
    if (override != null) {
      return override(filePath, title);
    }
    if (!_isIos) return IosPdfOpenResult.unavailable;
    try {
      final res = await _channel.invokeMethod<String>('openPdf', {
        'filePath': filePath,
        'title': title,
      });
      return switch (res) {
        'opened' => IosPdfOpenResult.opened,
        'invalid_pdf' => IosPdfOpenResult.invalidPdf,
        'file_not_found' => IosPdfOpenResult.fileNotFound,
        _ => IosPdfOpenResult.error,
      };
    } on MissingPluginException {
      return IosPdfOpenResult.unavailable;
    } on PlatformException {
      return IosPdfOpenResult.error;
    }
  }
}
