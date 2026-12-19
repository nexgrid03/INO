import 'dart:developer' as developer;

import 'package:image_picker/image_picker.dart';

/// Picks an existing image from the device gallery to feed into the scan
/// pipeline. Thin wrapper over [image_picker] so the screen stays plugin-free.
///
/// Gallery images are down-sampled to 2000px max dimension at quality 85 —
/// full-resolution gallery photos (8-20 MB) OOM on mid-range devices when
/// the scan pipeline decodes them on the UI isolate.
class GalleryImportService {
  GalleryImportService._();
  static final GalleryImportService instance = GalleryImportService._();

  final ImagePicker _picker = ImagePicker();

  /// Opens the system gallery and returns the chosen image path, or `null` if
  /// the user dismissed the picker.
  Future<String?> pickImage() async {
    final sw = Stopwatch()..start();
    try {
      final XFile? file = await _picker.pickImage(
        source: ImageSource.gallery,
        imageQuality: 85,
        maxWidth: 2000,
        maxHeight: 2000,
      );
      sw.stop();
      developer.log(
        '[perf.upload] stage=file_selection source=gallery count=${file == null ? 0 : 1} ms=${sw.elapsedMilliseconds}',
        name: 'perf.upload',
      );
      return file?.path;
    } on Object catch (_) {
      return null;
    }
  }

  /// Opens the gallery for a MULTI-selection and returns the chosen images'
  /// paths in pick order, or an empty list if the user dismissed it.
  ///
  /// Same bounds as [pickImage]: a document is a handful of pages, and a
  /// selection of full-resolution gallery photos decoded at source size is what
  /// OOMs a mid-range phone before the pages are ever assembled.
  ///
  /// When [limit] is provided (`>= 2`), the OS multi-picker caps selection
  /// count natively where supported (Android Photo Picker / iOS PHPicker).
  Future<List<String>> pickImages({
    int? limit,
    int imageQuality = 85,
  }) async {
    final sw = Stopwatch()..start();
    try {
      final safeLimit = (limit != null && limit >= 2) ? limit : null;
      final List<XFile> files = await _picker.pickMultiImage(
        imageQuality: imageQuality,
        maxWidth: 2000,
        maxHeight: 2000,
        limit: safeLimit,
      );
      sw.stop();
      developer.log(
        '[perf.upload] stage=file_selection source=gallery_multi count=${files.length} ms=${sw.elapsedMilliseconds}',
        name: 'perf.upload',
      );
      return [
        for (final f in files)
          if (f.path.trim().isNotEmpty) f.path,
      ];
    } on Object catch (_) {
      return const [];
    }
  }

  /// Recovers pending gallery images on Android if the OS destroyed the Flutter
  /// activity while the system photo picker was open. Safe no-op on iOS.
  Future<List<String>> retrieveLostImages() async {
    try {
      final response = await _picker.retrieveLostData();
      if (response.isEmpty) return const [];
      final files = response.files;
      if (files != null && files.isNotEmpty) {
        return [
          for (final f in files)
            if (f.path.trim().isNotEmpty) f.path,
        ];
      }
      final single = response.file;
      if (single != null && single.path.trim().isNotEmpty) {
        return [single.path];
      }
      return const [];
    } on Object catch (_) {
      return const [];
    }
  }

  /// Opens the device camera to capture a photo and returns its path, or `null`
  /// if the user backed out. Down-samples large captures (quality 88,
  /// max 2400px) so the receipt scan stays fast and upload-skip compatible
  /// without hurting legibility.
  Future<String?> captureFromCamera() async {
    try {
      final XFile? file = await _picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 88,
        maxWidth: 2400,
        maxHeight: 2400,
      );
      return file?.path;
    } on Object catch (_) {
      return null;
    }
  }
}
