import 'dart:io';

import '../models/property_models.dart';
import 'wallet_media_sync.dart';

/// Signature matching [WalletMediaSync.ensureUploaded] for deterministic tests.
typedef AttachmentUploadFn = Future<String?> Function(String? path);

/// Result of uploading a batch of [PropertyAttachment]s sequentially.
class PropertyAttachmentUploadResult {
  const PropertyAttachmentUploadResult({
    required this.allAttachments,
    required this.succeeded,
    required this.failed,
  });

  /// Full list in original order, with succeeded items updated to remote paths
  /// and failed items retaining their local paths for safe retry.
  final List<PropertyAttachment> allAttachments;

  /// Items that are already remote, vault-linked (no local file), or uploaded
  /// successfully during this pass.
  final List<PropertyAttachment> succeeded;

  /// Items that had a local file to upload and failed to reach remote storage.
  final List<PropertyAttachment> failed;

  bool get hasFailures => failed.isNotEmpty;
}

/// Uploads [attachments] sequentially via [WalletMediaSync], tracking partial
/// failures so retries upload ONLY failed items without duplicating succeeded
/// uploads. Cleans up temporary crop files (`ino_crop_*`) only after their
/// upload succeeds.
Future<PropertyAttachmentUploadResult> uploadPropertyAttachments(
  List<PropertyAttachment> attachments, {
  AttachmentUploadFn? uploadFn,
  bool Function(String? path)? isLocalFileFn,
  bool Function(String? path)? isRemoteFn,
  void Function(int completed, int total)? onProgress,
  bool cleanupTempCrops = true,
}) async {
  final uploader = uploadFn ?? WalletMediaSync.instance.ensureUploaded;
  final isLocal = isLocalFileFn ?? WalletMediaSync.isLocalFile;
  final isRemote = isRemoteFn ?? WalletMediaSync.isRemote;

  final allOut = <PropertyAttachment>[];
  final succeeded = <PropertyAttachment>[];
  final failed = <PropertyAttachment>[];

  final total = attachments.length;
  for (var i = 0; i < total; i++) {
    final attachment = attachments[i];
    final path = attachment.path;

    // Already uploaded or vault-linked without a local device file: never
    // re-upload on retry.
    if (path == null || path.trim().isEmpty || isRemote(path)) {
      allOut.add(attachment);
      succeeded.add(attachment);
      onProgress?.call(i + 1, total);
      continue;
    }

    if (!isLocal(path)) {
      // Missing/unreadable local file cannot be uploaded.
      allOut.add(attachment);
      failed.add(attachment);
      onProgress?.call(i + 1, total);
      continue;
    }

    try {
      final remote = await uploader(path);
      if (remote != null && isRemote(remote)) {
        final updated = attachment.copyWith(path: remote);
        allOut.add(updated);
        succeeded.add(updated);
        if (cleanupTempCrops) {
          cleanupTempCropFile(path);
        }
      } else {
        allOut.add(attachment);
        failed.add(attachment);
      }
    } catch (_) {
      allOut.add(attachment);
      failed.add(attachment);
    }

    onProgress?.call(i + 1, total);
  }

  return PropertyAttachmentUploadResult(
    allAttachments: allOut,
    succeeded: succeeded,
    failed: failed,
  );
}

/// Safely removes temporary cropped files created by [DocumentCropService]
/// (`ino_crop_*.jpg`) without touching original gallery photos or user files.
void cleanupTempCropFile(String? path) {
  if (path == null || path.trim().isEmpty) return;
  try {
    final file = File(path);
    final name = file.uri.pathSegments.isNotEmpty
        ? file.uri.pathSegments.last
        : path.split(Platform.pathSeparator).last;
    if (!name.startsWith('ino_crop_')) return;
    if (file.existsSync()) {
      file.deleteSync();
    }
  } catch (_) {
    // Best-effort cleanup; never crash user flow.
  }
}

/// Best-effort batch cleanup for temporary crop files created during a cancelled
/// or abandoned crop session.
void cleanupTempCropFiles(Iterable<String?> paths) {
  for (final p in paths) {
    cleanupTempCropFile(p);
  }
}
