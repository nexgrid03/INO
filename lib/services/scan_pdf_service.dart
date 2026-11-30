import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'document_file_service.dart';
import 'image_enhancer.dart';
import 'scan_capture_processor.dart';

/// Assembles a multi-page scan into ONE optimized PDF (the WhatsApp / Adobe
/// Scan "Scan Page 1 … Page N → single PDF" behaviour).
///
/// Every page is ensured to be orientation-baked, longest-side capped (<=2000px),
/// and compact before embedding so multi-page scans stay fast and sensible in
/// file size. Pages are laid out on A4 (portrait or landscape matching the page)
/// with a small margin, in exact capture order.
class ScanPdfService {
  ScanPdfService._();
  static final ScanPdfService instance = ScanPdfService._();

  /// Maximum longest-side dimension for direct JPEG embedding without a
  /// redundant pure-Dart decode/re-encode pass.
  static const int _kDirectEmbedMaxDim = 2000;

  /// Maximum byte size (600 KB) for an already-upright, dimension-capped JPEG
  /// to embed directly into the PDF without recompressing.
  static const int _kDirectEmbedMaxBytes = 600 * 1024;
  static const int _kAndroidDirectEmbedMaxBytes = 1536 * 1024;

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Maximum concurrent page-optimization isolates per batch (bounds peak RAM).
  static const int _kParallelBatchSize = 4;

  /// Builds a single PDF from [pagePaths] (in order) and returns its file
  /// path. Throws when no page could be embedded.
  Future<String> buildPdf(List<String> pagePaths, {String? fileName}) async {
    final sw = Stopwatch()..start();
    final prepareSw = Stopwatch()..start();

    final prepared = <_PreparedPdfPage?>[];
    for (var start = 0; start < pagePaths.length; start += _kParallelBatchSize) {
      final end = math.min(start + _kParallelBatchSize, pagePaths.length);
      final batch = pagePaths.sublist(start, end);
      final batchResults = await Future.wait(batch.map(_preparePageForPdf));
      prepared.addAll(batchResults);
    }
    prepareSw.stop();

    final doc = pw.Document();
    var embedded = 0;
    var directCount = 0;
    var reencodedCount = 0;

    for (final page in prepared) {
      if (page == null) continue;
      try {
        final pageFormat =
            page.isLandscape ? PdfPageFormat.a4.landscape : PdfPageFormat.a4;
        final image = pw.MemoryImage(page.bytes);
        doc.addPage(
          pw.Page(
            pageFormat: pageFormat,
            margin: const pw.EdgeInsets.all(16),
            build: (context) => pw.Center(
              child: pw.Image(image, fit: pw.BoxFit.contain),
            ),
          ),
        );
        embedded++;
        if (page.directEmbed) {
          directCount++;
        } else {
          reencodedCount++;
        }
      } catch (_) {
        // Skip an unreadable page rather than failing the whole document.
      }
    }

    if (embedded == 0) {
      throw const FileSystemException('No scanned page could be embedded');
    }

    String tempPath;
    try {
      final dir = await getTemporaryDirectory();
      tempPath = dir.path;
    } catch (_) {
      tempPath = Directory.systemTemp.path;
    }

    final saveSw = Stopwatch()..start();
    final name =
        fileName ?? 'ino_scan_${DateTime.now().millisecondsSinceEpoch}.pdf';
    final out = '$tempPath/$name';
    final pdfBytes = await doc.save();
    await File(out).writeAsBytes(pdfBytes);
    saveSw.stop();
    sw.stop();
    developer.log(
      '[perf.upload] stage=pdf_generation reused=false pages=$embedded directEmbed=$directCount reencoded=$reencodedCount bytes=${pdfBytes.length} prepareMs=${prepareSw.elapsedMilliseconds} saveMs=${saveSw.elapsedMilliseconds} ms=${sw.elapsedMilliseconds}',
      name: 'perf.upload',
    );
    return out;
  }

  Future<_PreparedPdfPage?> _preparePageForPdf(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return null;

      final int maxDirectDim = _isAndroid
          ? ScanCaptureProcessor.kAndroidMaxCaptureDimension
          : _kDirectEmbedMaxDim;
      final int maxDirectBytes =
          _isAndroid ? _kAndroidDirectEmbedMaxBytes : _kDirectEmbedMaxBytes;

      final ext = DocumentFileService.extensionOf(path);
      final length = await file.length();
      if ((ext == 'jpg' || ext == 'jpeg') &&
          length > 0 &&
          length <= maxDirectBytes) {
        final header = await DocumentFileService.inspectJpegHeader(file);
        if (header != null &&
            header.orientation == 1 &&
            header.width > 0 &&
            header.height > 0 &&
            math.max(header.width, header.height) <= maxDirectDim) {
          final bytes = await file.readAsBytes();
          return _PreparedPdfPage(
            bytes: bytes,
            isLandscape: header.width > header.height,
            directEmbed: true,
          );
        }
      }

      // One isolate decode only — orientation baked, dimension capped, recompressed.
      final optimized = await ImageEnhancer.optimizeForPdfSized(
        path,
        maxDim: maxDirectDim,
        quality: _isAndroid ? 92 : 90,
      );
      final bytes = await File(optimized.path).readAsBytes();
      final isLandscape =
          optimized.width > 0 && optimized.width > optimized.height;
      if (optimized.path != path) {
        try {
          File(optimized.path).deleteSync();
        } catch (_) {}
      }
      return _PreparedPdfPage(
        bytes: bytes,
        isLandscape: isLandscape,
        directEmbed: false,
      );
    } catch (_) {
      return null;
    }
  }
}

class _PreparedPdfPage {
  const _PreparedPdfPage({
    required this.bytes,
    required this.isLandscape,
    required this.directEmbed,
  });

  final Uint8List bytes;
  final bool isLandscape;
  final bool directEmbed;
}
