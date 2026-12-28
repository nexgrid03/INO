import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../repositories/document_repository.dart';

/// Downloads document files from Storage and caches them on disk (temp dir), so
/// recently viewed / shared / opened files aren't re-fetched. Keyed by the
/// Storage object path, so a fresh signed URL isn't needed each time and the
/// file works offline after the first view.
class DocumentFileService {
  DocumentFileService._();
  static final DocumentFileService instance = DocumentFileService._();

  /// Test-only platform override so unit tests on Windows/Linux can exercise
  /// iOS-only PDF caching paths without changing production Android behaviour.
  @visibleForTesting
  static bool? debugIsIosOverride;

  /// Test-only cache directory override.
  @visibleForTesting
  Future<Directory> Function()? cacheDirOverride;

  /// Test-only download override matching [DocumentRepository.downloadToFile].
  @visibleForTesting
  Future<void> Function(String objectPath, File dest)? downloadToFileOverride;

  @visibleForTesting
  void resetForTest() {
    debugIsIosOverride = null;
    cacheDirOverride = null;
    downloadToFileOverride = null;
    _dir = null;
  }

  static bool get _isIos => debugIsIosOverride ?? (!kIsWeb && Platform.isIOS);

  Directory? _dir;

  Future<Directory> _cacheDir() async {
    final override = cacheDirOverride;
    if (override != null) {
      final dir = await override();
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    }
    final existing = _dir;
    if (existing != null) return existing;
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/ino_documents');
    if (!await dir.exists()) await dir.create(recursive: true);
    _dir = dir;
    return dir;
  }

  static String extensionOf(String objectPath) =>
      objectPath.contains('.') ? objectPath.split('.').last.toLowerCase() : 'bin';

  /// Returns true when [file] exists, is non-empty, and contains the PDF magic
  /// header (`%PDF-`) within the first 1024 bytes (per PDF 1.7 §7.5.2).
  static Future<bool> isValidPdfFile(File file) async {
    try {
      if (!await file.exists()) return false;
      final length = await file.length();
      if (length < 5) return false;
      final header = <int>[];
      await for (final chunk in file.openRead(0, math.min(length, 1024))) {
        header.addAll(chunk);
        if (header.length >= 1024) break;
      }
      if (header.length < 5) return false;
      for (var i = 0; i <= header.length - 5; i++) {
        if (header[i] == 0x25 && // %
            header[i + 1] == 0x50 && // P
            header[i + 2] == 0x44 && // D
            header[i + 3] == 0x46 && // F
            header[i + 4] == 0x2D) { // -
          return true;
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  String _legacyCacheKey(String objectPath) {
    final key = objectPath.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
    return '$key.${extensionOf(objectPath)}';
  }

  String _cacheKey(String objectPath) {
    final ext = extensionOf(objectPath);
    // On iOS, strip the trailing `.pdf` before sanitizing so cached PDFs end
    // cleanly in `.pdf` rather than `_pdf.pdf` (which iOS QuickLook displays
    // as `..._pdf`). Android and non-PDF paths remain untouched.
    if (_isIos && ext == 'pdf') {
      final dot = objectPath.lastIndexOf('.');
      final stem = dot > 0 ? objectPath.substring(0, dot) : objectPath;
      final safeStem = stem.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
      return '$safeStem.pdf';
    }
    return _legacyCacheKey(objectPath);
  }

  @visibleForTesting
  String cacheFileNameFor(String objectPath) => _cacheKey(objectPath);

  /// Best-effort removal of stale legacy iOS PDF cache files (`*_pdf.pdf` or
  /// `*_pdf`) so bad cached copies are never reused or left behind.
  Future<void> _purgeLegacyIosPdfCopies(Directory dir, String objectPath) async {
    final legacyWithExt = _legacyCacheKey(objectPath);
    final legacyNoExt = objectPath.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
    final current = _cacheKey(objectPath);
    for (final name in {legacyWithExt, legacyNoExt}) {
      if (name == current) continue;
      try {
        final stale = File('${dir.path}/$name');
        if (await stale.exists()) {
          await stale.delete();
        }
      } catch (_) {}
    }
  }

  /// Returns a local [File] for [objectPath], downloading + caching if needed.
  /// Throws if the object no longer exists / the download fails (the viewer
  /// turns that into a friendly error).
  ///
  /// On iOS for PDFs: uses a clean `.pdf` filename (never `_pdf.pdf`), purges
  /// stale legacy copies, and validates the `%PDF-` header before reusing a
  /// cached copy. When [forceRefresh] is true, deletes any existing cached file
  /// and downloads a fresh copy.
  Future<File> ensureLocal(
    String objectPath, {
    bool forceRefresh = false,
  }) async {
    final dir = await _cacheDir();
    final isIosPdf = _isIos && extensionOf(objectPath) == 'pdf';
    if (isIosPdf) {
      await _purgeLegacyIosPdfCopies(dir, objectPath);
    }
    final file = File('${dir.path}/${_cacheKey(objectPath)}');
    if (forceRefresh) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    } else if (await file.exists() && await file.length() > 0) {
      if (!isIosPdf || await isValidPdfFile(file)) {
        return file;
      }
      // Cached iOS PDF copy is corrupt/non-PDF: delete it and re-download.
      try {
        await file.delete();
      } catch (_) {}
    }
    // Streamed straight to disk in chunks. The destination is a file, so there
    // is no reason to materialise a 50 MB PDF as a Uint8List first - that peak
    // is what turns "open a few big documents" into an OOM under stress.
    // downloadToFile also deletes a half-written file when a transfer fails, so
    // the `length > 0` check above can never hand back a truncated cache entry.
    final downloader =
        downloadToFileOverride ?? DocumentRepository.instance.downloadToFile;
    await downloader(objectPath, file);
    return file;
  }

  /// Ensures a clean `.pdf`-suffixed copy inside the temporary/cache
  /// `ino_documents` directory (never `Documents`, so iCloud never backs it up
  /// and [clearCache] on sign-out removes it). Used on iOS before presenting
  /// a PDF so the viewer and share sheet always see a valid `.pdf` filename.
  Future<File> ensureIosPdfPreviewFile(
    File source, {
    required String displayName,
  }) async {
    final dir = await _cacheDir();
    var safe = displayName.replaceAll(RegExp(r'[^a-zA-Z0-9 ._-]'), '').trim();
    if (safe.toLowerCase().endsWith('.pdf')) {
      safe = safe.substring(0, safe.length - 4).trim();
    }
    if (safe.toLowerCase().endsWith('_pdf')) {
      safe = safe.substring(0, safe.length - 4).trim();
    }
    final base = safe.isEmpty ? 'document' : safe;
    final target = File('${dir.path}/$base.pdf');
    if (source.path != target.path) {
      await source.copy(target.path);
    }
    return target;
  }

  /// Deletes [file] only if it resides inside this service's temporary cache
  /// directory. Safe to call after detecting a corrupt cached PDF.
  Future<void> deleteIfCached(File file) async {
    try {
      final dir = await _cacheDir();
      final cachePrefix = dir.path.endsWith(Platform.pathSeparator)
          ? dir.path
          : '${dir.path}${Platform.pathSeparator}';
      final normalizedFile = file.path.replaceAll('/', Platform.pathSeparator);
      final normalizedPrefix =
          cachePrefix.replaceAll('/', Platform.pathSeparator);
      if (normalizedFile.startsWith(normalizedPrefix) && await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  /// Max file size (1.8 MB) for an already-upright, dimension-capped JPEG to
  /// bypass redundant pure-Dart decode/re-encode.
  static const int _kSkipReencodeMaxBytes = 1800 * 1024;

  /// Max longest-side dimension for an already-upright JPEG to bypass
  /// redundant re-encoding (covers Gallery 2000px & Scanner 2400px outputs).
  static const int _kSkipReencodeMaxDim = 2400;

  /// Optimizes a local image (caps dimension to 2048px and compresses to quality 85)
  /// in a background isolate to make network upload fast.
  ///
  /// Skips redundant pure-Dart re-encoding when the file is already a small
  /// (< 500 KB) image OR an already-upright JPEG within [_kSkipReencodeMaxDim]
  /// and [_kSkipReencodeMaxBytes] (checked from the JPEG header only, preserving
  /// EXIF orientation, image quality, and OCR legibility).
  Future<String> optimizeForUpload(String localPath) async {
    final sw = Stopwatch()..start();
    final ext = extensionOf(localPath);
    if (!const ['jpg', 'jpeg', 'png', 'webp', 'bmp'].contains(ext)) {
      sw.stop();
      developer.log(
        '[perf.upload] stage=image_optimization skipped=true reason=non_image ext=$ext ms=${sw.elapsedMilliseconds}',
        name: 'perf.upload',
      );
      return localPath;
    }
    final file = File(localPath);
    if (!await file.exists()) return localPath;
    final length = await file.length();
    // If already small (< 500 KB), no need to compress further.
    if (length < 500 * 1024) {
      sw.stop();
      developer.log(
        '[perf.upload] stage=image_optimization skipped=true reason=small ext=$ext bytes=$length ms=${sw.elapsedMilliseconds}',
        name: 'perf.upload',
      );
      return localPath;
    }

    // Fast header-only inspection for JPEGs already capped & EXIF-upright
    // (e.g. from GalleryImportService, ScanCaptureProcessor, or DocumentCropService).
    if ((ext == 'jpg' || ext == 'jpeg') && length <= _kSkipReencodeMaxBytes) {
      final header = await inspectJpegHeader(file);
      if (header != null &&
          header.orientation == 1 &&
          math.max(header.width, header.height) <= _kSkipReencodeMaxDim) {
        sw.stop();
        developer.log(
          '[perf.upload] stage=image_optimization skipped=true reason=already_optimized ext=$ext bytes=$length ms=${sw.elapsedMilliseconds}',
          name: 'perf.upload',
        );
        return localPath;
      }
    }

    try {
      final outPath = await Isolate.run(() => _compressImageSync(localPath));
      final finalPath = outPath ?? localPath;
      final outLength = finalPath == localPath
          ? length
          : (await File(finalPath).exists() ? await File(finalPath).length() : length);
      sw.stop();
      developer.log(
        '[perf.upload] stage=image_optimization skipped=false ext=$ext inBytes=$length outBytes=$outLength ms=${sw.elapsedMilliseconds}',
        name: 'perf.upload',
      );
      return finalPath;
    } catch (_) {
      sw.stop();
      developer.log(
        '[perf.upload] stage=image_optimization skipped=true reason=error ext=$ext bytes=$length ms=${sw.elapsedMilliseconds}',
        name: 'perf.upload',
      );
      return localPath;
    }
  }

  /// Reads at most the first 64 KB of a JPEG file to extract pixel dimensions
  /// and EXIF orientation (1 = upright/absent) without decoding pixel data.
  static Future<({int width, int height, int orientation})?> inspectJpegHeader(
    File file,
  ) async {
    try {
      final chunks = <int>[];
      await for (final chunk in file.openRead(0, 65536)) {
        chunks.addAll(chunk);
        if (chunks.length >= 65536) break;
      }
      if (chunks.length < 4 || chunks[0] != 0xFF || chunks[1] != 0xD8) {
        return null;
      }
      final bytes = Uint8List.fromList(chunks);
      var orientation = 1;
      var i = 2;
      while (i + 4 <= bytes.length) {
        if (bytes[i] != 0xFF) break;
        while (i < bytes.length && bytes[i] == 0xFF) {
          i++;
        }
        if (i >= bytes.length) break;
        final marker = bytes[i++];
        if (marker == 0xD9 || marker == 0xDA) break; // EOI / SOS
        if (i + 2 > bytes.length) break;
        final segLen = (bytes[i] << 8) | bytes[i + 1];
        if (segLen < 2 || i + segLen > bytes.length) break;

        // APP1 (EXIF) — read orientation tag (0x0112) if present.
        if (marker == 0xE1 && segLen >= 8) {
          final parsed = _parseExifOrientation(bytes, i + 2, i + segLen);
          if (parsed == 0) {
            // Malformed or uncertain EXIF block — abort header skip so
            // optimizeForUpload safely falls back to full bakeOrientation.
            return null;
          }
          if (parsed != null) orientation = parsed;
        }

        // SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15 carry image size.
        final isSof = (marker >= 0xC0 && marker <= 0xCF) &&
            marker != 0xC4 &&
            marker != 0xC8 &&
            marker != 0xCC;
        if (isSof && segLen >= 7) {
          final height = (bytes[i + 3] << 8) | bytes[i + 4];
          final width = (bytes[i + 5] << 8) | bytes[i + 6];
          if (width > 0 && height > 0) {
            return (width: width, height: height, orientation: orientation);
          }
          return null;
        }
        i += segLen;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Parses EXIF orientation from an APP1 payload `[start, end)`.
  ///
  /// Return values:
  /// - `null`: APP1 is not an `"Exif\0\0"` segment (e.g., XMP) — safe to ignore.
  /// - `0`: `"Exif\0\0"` header is present but truncated/malformed/out-of-range —
  ///   caller MUST NOT assume upright and must fall back to full decoding.
  /// - `1..8`: verified TIFF/EXIF orientation value (`1` = upright or absent).
  static int? _parseExifOrientation(Uint8List bytes, int start, int end) {
    // Non-Exif APP1 (e.g. XMP) → ignore.
    if (start + 6 > end) return null;
    if (bytes[start] != 0x45 ||
        bytes[start + 1] != 0x78 ||
        bytes[start + 2] != 0x69 ||
        bytes[start + 3] != 0x66 ||
        bytes[start + 4] != 0x00 ||
        bytes[start + 5] != 0x00) {
      return null;
    }

    // Confirmed Exif APP1: any structural error from here on returns 0 (uncertain).
    if (start + 14 > end) return 0;
    final tiff = start + 6;
    final littleEndian = bytes[tiff] == 0x49 && bytes[tiff + 1] == 0x49;
    final bigEndian = bytes[tiff] == 0x4D && bytes[tiff + 1] == 0x4D;
    if (!littleEndian && !bigEndian) return 0;

    int readU16(int off) => littleEndian
        ? (bytes[off] | (bytes[off + 1] << 8))
        : ((bytes[off] << 8) | bytes[off + 1]);
    int readU32(int off) => littleEndian
        ? (bytes[off] |
            (bytes[off + 1] << 8) |
            (bytes[off + 2] << 16) |
            (bytes[off + 3] << 24))
        : ((bytes[off] << 24) |
            (bytes[off + 1] << 16) |
            (bytes[off + 2] << 8) |
            bytes[off + 3]);

    // TIFF magic number must equal 42 (0x002A).
    if (readU16(tiff + 2) != 42) return 0;

    final ifdOffset = readU32(tiff + 4);
    if (ifdOffset < 8) return 0;
    final ifd = tiff + ifdOffset;
    if (ifd + 2 > end) return 0;

    final count = readU16(ifd);
    for (var n = 0; n < count; n++) {
      final entry = ifd + 2 + n * 12;
      if (entry + 12 > end) {
        // Truncated IFD0 before completing scan — orientation uncertain.
        return 0;
      }
      final tag = readU16(entry);
      if (tag == 0x0112) {
        final type = readU16(entry + 2);
        final valueCount = readU32(entry + 4);
        // EXIF Orientation must be TIFF SHORT (type 3), count 1, value 1..8.
        if (type != 3 || valueCount != 1) return 0;
        final val = readU16(entry + 8);
        return (val >= 1 && val <= 8) ? val : 0;
      }
    }
    // Valid EXIF IFD0 with no orientation tag → standard upright (1).
    return 1;
  }

  static String? _compressImageSync(String srcPath) {
    try {
      final bytes = File(srcPath).readAsBytesSync();
      var image = img.decodeImage(bytes);
      if (image == null) return null;
      image = img.bakeOrientation(image);
      const maxDim = 2048;
      final longest = math.max(image.width, image.height);
      if (longest > maxDim) {
        image = image.width >= image.height
            ? img.copyResize(image,
                width: maxDim, interpolation: img.Interpolation.linear)
            : img.copyResize(image,
                height: maxDim, interpolation: img.Interpolation.linear);
      }
      final dir = File(srcPath).parent.path;
      final outPath =
          '$dir/ino_upload_${DateTime.now().microsecondsSinceEpoch}.jpg';
      final jpgBytes = img.encodeJpg(image, quality: 85);
      File(outPath).writeAsBytesSync(jpgBytes);
      return outPath;
    } catch (_) {
      return null;
    }
  }

  /// A copy of [source] named with the real document name (nice for Share /
  /// Download so the file isn't the opaque storage key).
  Future<File> namedCopy(
      File source, String displayName, String objectPath) async {
    final safe =
        displayName.replaceAll(RegExp(r'[^a-zA-Z0-9 ._-]'), '').trim();
    final base = safe.isEmpty ? 'document' : safe;
    final dir = await _cacheDir();
    final target = File('${dir.path}/$base.${extensionOf(objectPath)}');
    await source.copy(target.path);
    return target;
  }

  /// Purges all temporary document cache files on sign-out.
  Future<void> clearCache() async {
    try {
      final dir = await _cacheDir();
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
      _dir = null;
    } catch (_) {}
  }
}

