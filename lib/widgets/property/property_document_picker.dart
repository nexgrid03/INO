import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/app_localizations.dart';
import '../../models/document.dart';
import '../../models/property_models.dart';
import '../../repositories/document_repository.dart';
import '../../services/document_protection_store.dart';
import '../../services/camera_permission_service.dart';
import '../../screens/scan/scanner_screen.dart';
import '../../screens/scan/document_crop_editor.dart';
import '../../services/file_picker_service.dart';
import '../../services/gallery_import_service.dart';
import '../../services/property_attachment_uploader.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../pressable_scale.dart';
import '../wallet_modules/module_kit.dart';

/// Upper bound for a single gallery multi-selection batch in Property Documents
/// so mid-range Android/iOS devices never exhaust memory.
const int kMaxPropertyGalleryBatchSize = 20;

/// Injectable test hooks for deterministic widget testing of multi-gallery
/// selection and sequential independent cropping without native OS pickers.
class PropertyDocumentPickerHooks {
  PropertyDocumentPickerHooks._();

  @visibleForTesting
  static Future<List<String>> Function({int? limit, int imageQuality})?
      pickGalleryImagesOverride;

  @visibleForTesting
  static Future<DocumentCropResult> Function(
    BuildContext context,
    String imagePath, {
    required int index,
    required int total,
  })? cropImageOverride;

  @visibleForTesting
  static void reset() {
    pickGalleryImagesOverride = null;
    cropImageOverride = null;
  }
}

/// Opens the complete Property Document Picker flow supporting both single
/// documents (Scan, PDF/File, Vault, single Gallery photo) and multi-document
/// Gallery batches (multi-select → individual cropping → per-document details).
///
/// Returns the attached [PropertyAttachment] list (empty if cancelled).
Future<List<PropertyAttachment>> showPropertyAttachmentsPicker(
  BuildContext context, {
  PropertyDocKind? initialKind,
}) async {
  final result = await showModalBottomSheet<List<PropertyAttachment>>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _PropertyDocumentPickerSheet(initialKind: initialKind),
  );
  return result ?? const [];
}

/// Backward-compatible single-attachment wrapper around
/// [showPropertyAttachmentsPicker].
Future<PropertyAttachment?> showPropertyAttachmentPicker(
  BuildContext context, {
  PropertyDocKind? initialKind,
}) async {
  final attachments = await showPropertyAttachmentsPicker(
    context,
    initialKind: initialKind,
  );
  return attachments.isEmpty ? null : attachments.first;
}

class _PendingDocumentItem {
  const _PendingDocumentItem({
    required this.initialName,
    this.path,
    this.linkedDocumentId,
    this.fileSize,
    this.mimeType,
  });

  final String initialName;
  final String? path;
  final String? linkedDocumentId;
  final int? fileSize;
  final String? mimeType;
}

String _displayNameForPath(String path, {String fallback = 'Property Image'}) {
  final sep = path.contains('/') ? '/' : Platform.pathSeparator;
  final raw = path.split(sep).last.trim();
  if (raw.isEmpty || raw.startsWith('ino_crop_')) return fallback;
  return raw;
}

int? _readFileSize(String? path) {
  if (path == null || path.isEmpty) return null;
  try {
    final f = File(path);
    if (f.existsSync()) return f.lengthSync();
  } catch (_) {}
  return null;
}

enum _PickerSource { scan, gallery, file, vault }

class _PropertyDocumentPickerSheet extends StatefulWidget {
  const _PropertyDocumentPickerSheet({this.initialKind});

  final PropertyDocKind? initialKind;

  @override
  State<_PropertyDocumentPickerSheet> createState() =>
      _PropertyDocumentPickerSheetState();
}

class _PropertyDocumentPickerSheetState
    extends State<_PropertyDocumentPickerSheet> {
  bool _busy = false;

  Future<void> _pickGalleryBatch(PropertyDocKind chosenKind) async {
    final picker = PropertyDocumentPickerHooks.pickGalleryImagesOverride ??
        GalleryImportService.instance.pickImages;
    final picked = await picker(
      limit: kMaxPropertyGalleryBatchSize,
      imageQuality: 92,
    );
    if (picked.isEmpty || !mounted) return;

    // When multiple images are chosen, show a lightweight review strip displaying
    // selected count and individual deselect controls before sequential cropping.
    List<String> selected = picked;
    if (picked.length > 1) {
      final reviewed = await showModalBottomSheet<List<String>>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (_) => _BatchSelectionSheet(initialPaths: picked),
      );
      if (reviewed == null || reviewed.isEmpty || !mounted) return;
      selected = reviewed;
    }

    // Sequentially crop each selected image independently (never loading all
    // full-resolution bitmaps into memory at once).
    final croppedPaths = List<String?>.filled(selected.length, null);
    final createdTempCrops = <String>{};
    var skippedCount = 0;
    var corruptCount = 0;

    final cropFn = PropertyDocumentPickerHooks.cropImageOverride ??
        DocumentCropEditor.openForBatch;

    var i = 0;
    while (i < selected.length) {
      if (!mounted) {
        cleanupTempCropFiles(createdTempCrops);
        return;
      }

      final sourcePath = selected[i];
      final result = await cropFn(
        context,
        sourcePath,
        index: i,
        total: selected.length,
      );

      if (!mounted) {
        cleanupTempCropFiles(createdTempCrops);
        return;
      }

      switch (result.status) {
        case DocumentCropStatus.applied:
          final outPath = result.path;
          if (outPath == null || outPath.trim().isEmpty) {
            corruptCount++;
            showModuleToast(
              context,
              'Could not crop image ${i + 1} of ${selected.length}',
              error: true,
            );
            if (selected.length == 1) {
              cleanupTempCropFiles(createdTempCrops);
              return;
            }
            i++;
            break;
          }
          final previous = croppedPaths[i];
          if (previous != null &&
              previous != outPath &&
              previous != sourcePath) {
            cleanupTempCropFile(previous);
            createdTempCrops.remove(previous);
          }
          croppedPaths[i] = outPath;
          if (outPath != sourcePath) {
            createdTempCrops.add(outPath);
          }
          i++;
          break;

        case DocumentCropStatus.back:
          if (i > 0) i--;
          break;

        case DocumentCropStatus.skipped:
          final previous = croppedPaths[i];
          if (previous != null && previous != sourcePath) {
            cleanupTempCropFile(previous);
            createdTempCrops.remove(previous);
          }
          croppedPaths[i] = null;
          skippedCount++;
          if (selected.length == 1) {
            cleanupTempCropFiles(createdTempCrops);
            return;
          }
          showModuleToast(
            context,
            'Skipped image ${i + 1} of ${selected.length}',
          );
          i++;
          break;

        case DocumentCropStatus.corrupt:
          croppedPaths[i] = null;
          corruptCount++;
          showModuleToast(
            context,
            'Image ${i + 1} is corrupted or unsupported and was skipped',
            error: true,
          );
          if (selected.length == 1) {
            cleanupTempCropFiles(createdTempCrops);
            return;
          }
          i++;
          break;

        case DocumentCropStatus.cancelBatch:
          cleanupTempCropFiles(createdTempCrops);
          return;
      }
    }

    final pending = <_PendingDocumentItem>[];
    for (var k = 0; k < selected.length; k++) {
      final path = croppedPaths[k];
      if (path == null) continue;
      final fallbackName = selected.length > 1
          ? 'Property Image ${pending.length + 1}'
          : 'Property Image';
      pending.add(
        _PendingDocumentItem(
          initialName: _displayNameForPath(selected[k], fallback: fallbackName),
          path: path,
          fileSize: _readFileSize(path),
          mimeType: 'image/jpeg',
        ),
      );
    }

    if (pending.isEmpty) {
      cleanupTempCropFiles(createdTempCrops);
      if (mounted && (skippedCount > 0 || corruptCount > 0)) {
        showModuleToast(
          context,
          corruptCount > 0
              ? 'No valid images could be opened'
              : 'No images were kept from selection',
          error: corruptCount > 0,
        );
      }
      return;
    }

    if (!mounted) {
      cleanupTempCropFiles(createdTempCrops);
      return;
    }

    final configured = await showModalBottomSheet<List<PropertyAttachment>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _AttachmentConfigSheet(
        items: pending,
        initialKind: chosenKind,
      ),
    );

    if (configured == null || configured.isEmpty) {
      cleanupTempCropFiles(createdTempCrops);
      return;
    }

    // Clean up any temp crop files for items removed inside Document Details.
    final keptPaths = {for (final a in configured) a.path};
    for (final temp in createdTempCrops) {
      if (!keptPaths.contains(temp)) {
        cleanupTempCropFile(temp);
      }
    }

    if (mounted) {
      Navigator.of(context).pop(configured);
    }
  }

  Future<void> _pickSource(_PickerSource source) async {
    setState(() => _busy = true);

    try {
      final PropertyDocKind chosenKind =
          widget.initialKind ?? PropertyDocKind.custom;

      if (source == _PickerSource.gallery) {
        await _pickGalleryBatch(chosenKind);
        return;
      }

      String? localPath;
      String? originalName;
      int? fileSize;
      String? mimeType;
      String? linkedDocId;

      switch (source) {
        case _PickerSource.scan:
          final access = await CameraPermissionService.instance.requestCamera();
          if (access != CameraAccess.granted) return;
          if (!mounted) return;
          String? captured;
          await Navigator.of(context).push(
            MaterialPageRoute(
              builder: (ctx) => ScannerScreen(
                onClose: () {
                  if (ctx.mounted && Navigator.of(ctx).canPop()) {
                    Navigator.of(ctx).pop();
                  }
                },
                onCaptured: (p) {
                  captured = p;
                  if (ctx.mounted && Navigator.of(ctx).canPop()) {
                    Navigator.of(ctx).pop();
                  }
                },
                onCompleted: (pdfPath, _) {
                  captured = pdfPath;
                  if (ctx.mounted && Navigator.of(ctx).canPop()) {
                    Navigator.of(ctx).pop();
                  }
                },
              ),
            ),
          );
          if (captured == null || !mounted) return;
          localPath = captured;
          originalName = 'Scanned Document';
          break;

        case _PickerSource.gallery:
          return;

        case _PickerSource.file:
          final files = await FilePickerService.instance.pickDocuments();
          if (files.isEmpty) return;
          final file = files.first;
          localPath = file.path;
          originalName = file.name;
          fileSize = file.size;
          if (localPath != null &&
              DocumentCropEditor.isCropSupportedImage(localPath)) {
            if (!mounted) return;
            localPath = await DocumentCropEditor.openOrKeep(context, localPath);
            fileSize = null;
          }
          if (file.extension != null) {
            mimeType = file.extension!.toLowerCase() == 'pdf'
                ? 'application/pdf'
                : 'file/${file.extension}';
          }
          break;

        case _PickerSource.vault:
          // Show Vault Document Browser
          if (!mounted) return;
          final doc = await _showVaultPicker(context);
          if (doc == null) return;
          linkedDocId = doc.id;
          originalName = doc.name;
          if (doc.filePath != null && doc.filePath!.isNotEmpty) {
            localPath = doc.filePath;
          }
          break;
      }

      fileSize ??= _readFileSize(localPath);

      if (!mounted) return;

      // Show configuration dialog / sheet to set document kind and biometrics
      final configured = await showModalBottomSheet<List<PropertyAttachment>>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (_) => _AttachmentConfigSheet(
          items: [
            _PendingDocumentItem(
              initialName: originalName ?? 'Document',
              path: localPath,
              linkedDocumentId: linkedDocId,
              fileSize: fileSize,
              mimeType: mimeType,
            ),
          ],
          initialKind: chosenKind,
        ),
      );

      if (configured != null && configured.isNotEmpty && mounted) {
        Navigator.of(context).pop(configured);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<Document?> _showVaultPicker(BuildContext context) async {
    return showModalBottomSheet<Document>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => const _VaultDocumentPickerModal(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);

    return Container(
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(AppRadius.large)),
      ),
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Handle bar
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: palette.border,
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.t('attachDocument'),
                        style: AppText.title.copyWith(
                          color: palette.textPrimary,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Add deeds, tax receipts, building plans, or agreements',
                        style: AppText.caption
                            .copyWith(color: palette.textSecondary),
                      ),
                    ],
                  ),
                ),
                if (_busy)
                  const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.4,
                      color: Color(0xFF0891B2),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.lg),

            // 4 Grid Options
            Row(
              children: [
                Expanded(
                  child: _SourceTile(
                    title: l10n.t('scanDocument'),
                    subtitle: l10n.t('scanUsingCamera'),
                    icon: Icons.document_scanner_rounded,
                    accent: AppColors.primaryGreen,
                    onTap: _busy ? null : () => _pickSource(_PickerSource.scan),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: _SourceTile(
                    title: 'Gallery',
                    subtitle: 'Photos & Images',
                    icon: Icons.photo_library_rounded,
                    accent: const Color(0xFF0284C7),
                    onTap:
                        _busy ? null : () => _pickSource(_PickerSource.gallery),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Row(
              children: [
                Expanded(
                  child: _SourceTile(
                    title: 'PDF & Files',
                    subtitle: 'PDFs, Docs, Records',
                    icon: Icons.picture_as_pdf_rounded,
                    accent: const Color(0xFFE11D48),
                    onTap: _busy ? null : () => _pickSource(_PickerSource.file),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: _SourceTile(
                    title: 'From Vault',
                    subtitle: 'Link Existing Docs',
                    icon: Icons.folder_shared_rounded,
                    accent: const Color(0xFF8B5CF6),
                    onTap:
                        _busy ? null : () => _pickSource(_PickerSource.vault),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
          ],
        ),
      ),
    );
  }
}

class _SourceTile extends StatelessWidget {
  const _SourceTile({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.accent,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final Color accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return GestureDetector(
      onTap: onTap,
      child: PressableScale(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            color: palette.surfaceVariant.withValues(alpha: 0.65),
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(color: palette.border.withValues(alpha: 0.8)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: Icon(icon, color: accent, size: 20),
              ),
              const SizedBox(height: 10),
              Text(
                title,
                style: AppText.body.copyWith(
                  color: palette.textPrimary,
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: AppText.caption.copyWith(
                  color: palette.textFaint,
                  fontSize: 11.5,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact pre-crop review sheet shown when multiple gallery images are chosen:
/// displays the selected count, lightweight thumbnails, individual deselect
/// buttons, and a primary action to begin sequential cropping.
class _BatchSelectionSheet extends StatefulWidget {
  const _BatchSelectionSheet({required this.initialPaths});

  final List<String> initialPaths;

  @override
  State<_BatchSelectionSheet> createState() => _BatchSelectionSheetState();
}

class _BatchSelectionSheetState extends State<_BatchSelectionSheet> {
  late List<String> _selected;

  @override
  void initState() {
    super.initState();
    _selected = [...widget.initialPaths];
  }

  void _removeAt(int index) {
    HapticFeedback.selectionClick();
    setState(() {
      _selected = [..._selected]..removeAt(index);
    });
    if (_selected.isEmpty && mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final count = _selected.length;

    return Container(
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(AppRadius.large),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: palette.border,
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Selected Documents',
                        style: AppText.title.copyWith(
                          color: palette.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '$count selected · Each image will be cropped individually',
                        style: AppText.caption
                            .copyWith(color: palette.textSecondary),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: AppColors.primaryGreen.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                  child: Text(
                    '$count',
                    style: AppText.label.copyWith(
                      color: AppColors.primaryGreen,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            SizedBox(
              height: 108,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _selected.length,
                separatorBuilder: (_, _) => const SizedBox(width: 10),
                itemBuilder: (context, index) {
                  final path = _selected[index];
                  return Stack(
                    children: [
                      Container(
                        width: 86,
                        height: 108,
                        clipBehavior: Clip.antiAlias,
                        decoration: BoxDecoration(
                          color: palette.surfaceVariant,
                          borderRadius: BorderRadius.circular(AppRadius.chip),
                          border: Border.all(color: palette.border),
                        ),
                        child: Image.file(
                          File(path),
                          fit: BoxFit.cover,
                          cacheWidth: 180,
                          errorBuilder: (_, _, _) => Center(
                            child: Icon(
                              Icons.broken_image_rounded,
                              color: palette.textFaint,
                              size: 24,
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        left: 5,
                        bottom: 5,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.65),
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            '${index + 1}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 4,
                        right: 4,
                        child: GestureDetector(
                          key: ValueKey('deselect_gallery_$index'),
                          onTap: () => _removeAt(index),
                          child: Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.7),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.close_rounded,
                              size: 14,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: palette.textPrimary,
                      side: BorderSide(color: palette.border),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: const StadiumBorder(),
                    ),
                    child: const Text('Cancel'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: GradientButton(
                    label: count == 1
                        ? 'Crop Document'
                        : 'Crop $count Documents',
                    icon: Icons.crop_rounded,
                    onTap: () => Navigator.of(context).pop(_selected),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _BatchDocumentDraft {
  _BatchDocumentDraft({
    required this.item,
    required this.kind,
  }) : nameController = TextEditingController(text: item.initialName);

  final _PendingDocumentItem item;
  final TextEditingController nameController;
  PropertyDocKind kind;
  bool isBiometricProtected = false;

  void dispose() => nameController.dispose();
}

/// Modal configuration sheet allowing user to edit document name, select kind,
/// and enable Biometric Protection before attaching one or multiple documents.
class _AttachmentConfigSheet extends StatefulWidget {
  const _AttachmentConfigSheet({
    required this.items,
    this.initialKind = PropertyDocKind.custom,
  });

  final List<_PendingDocumentItem> items;
  final PropertyDocKind initialKind;

  @override
  State<_AttachmentConfigSheet> createState() => _AttachmentConfigSheetState();
}

class _AttachmentConfigSheetState extends State<_AttachmentConfigSheet> {
  late List<_BatchDocumentDraft> _drafts;
  int _activeIndex = 0;

  @override
  void initState() {
    super.initState();
    _drafts = [
      for (final item in widget.items)
        _BatchDocumentDraft(item: item, kind: widget.initialKind),
    ];
  }

  @override
  void dispose() {
    for (final d in _drafts) {
      d.dispose();
    }
    super.dispose();
  }

  _BatchDocumentDraft get _current => _drafts[_activeIndex];
  bool get _isBatch => _drafts.length > 1;

  void _removeDraftAt(int index) {
    if (_drafts.length <= 1) {
      Navigator.of(context).pop();
      return;
    }
    HapticFeedback.selectionClick();
    final removed = _drafts[index];
    setState(() {
      _drafts = [..._drafts]..removeAt(index);
      if (_activeIndex >= _drafts.length) {
        _activeIndex = _drafts.length - 1;
      }
    });
    removed.dispose();
  }

  void _confirm() {
    // Ensure every document in the batch has a non-empty title before attaching.
    for (var i = 0; i < _drafts.length; i++) {
      if (_drafts[i].nameController.text.trim().isEmpty) {
        setState(() => _activeIndex = i);
        showModuleToast(
          context,
          _isBatch
              ? 'Enter a title for document ${i + 1}'
              : 'Enter a document title',
          error: true,
        );
        return;
      }
    }

    final baseTs = DateTime.now().microsecondsSinceEpoch;
    final addedAt = DateTime.now();
    final attachments = <PropertyAttachment>[];

    for (var i = 0; i < _drafts.length; i++) {
      final d = _drafts[i];
      final id = _drafts.length == 1 ? 'att_$baseTs' : 'att_${baseTs}_$i';
      if (d.isBiometricProtected) {
        DocumentProtectionStore.instance.setProtected(id, true);
      }
      attachments.add(
        PropertyAttachment(
          id: id,
          kind: d.kind,
          name: d.nameController.text.trim(),
          path: d.item.path,
          linkedDocumentId: d.item.linkedDocumentId,
          addedAt: addedAt,
          isBiometricProtected: d.isBiometricProtected,
          fileSize: d.item.fileSize,
          mimeType: d.item.mimeType,
        ),
      );
    }

    Navigator.of(context).pop(attachments);
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final draft = _current;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Container(
        decoration: BoxDecoration(
          color: palette.surface,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(AppRadius.large),
          ),
        ),
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: palette.border,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Document Details',
                        style: AppText.title.copyWith(
                          color: palette.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (_isBatch)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.primaryGreen.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                        child: Text(
                          '${_activeIndex + 1} of ${_drafts.length}',
                          style: AppText.caption.copyWith(
                            color: AppColors.primaryGreen,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                  ],
                ),

                if (_isBatch) ...[
                  const SizedBox(height: AppSpacing.sm),
                  SizedBox(
                    height: 76,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: _drafts.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (context, idx) {
                        final item = _drafts[idx].item;
                        final selected = idx == _activeIndex;
                        return GestureDetector(
                          key: ValueKey('batch_doc_tab_$idx'),
                          onTap: () => setState(() => _activeIndex = idx),
                          child: Stack(
                            children: [
                              Container(
                                width: 64,
                                height: 76,
                                clipBehavior: Clip.antiAlias,
                                decoration: BoxDecoration(
                                  color: palette.surfaceVariant,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: selected
                                        ? AppColors.primaryGreen
                                        : palette.border,
                                    width: selected ? 2 : 1,
                                  ),
                                ),
                                child: item.path != null &&
                                        item.path!.isNotEmpty
                                    ? Image.file(
                                        File(item.path!),
                                        fit: BoxFit.cover,
                                        cacheWidth: 160,
                                        errorBuilder: (_, _, _) => Center(
                                          child: Icon(
                                            Icons.description_rounded,
                                            size: 22,
                                            color: palette.textSecondary,
                                          ),
                                        ),
                                      )
                                    : Center(
                                        child: Icon(
                                          Icons.description_rounded,
                                          size: 22,
                                          color: palette.textSecondary,
                                        ),
                                      ),
                              ),
                              Positioned(
                                left: 4,
                                bottom: 4,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? AppColors.primaryGreen
                                        : Colors.black.withValues(alpha: 0.65),
                                    borderRadius:
                                        BorderRadius.circular(AppRadius.pill),
                                  ),
                                  child: Text(
                                    '${idx + 1}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ),
                              Positioned(
                                top: 2,
                                right: 2,
                                child: GestureDetector(
                                  key: ValueKey('remove_batch_doc_$idx'),
                                  onTap: () => _removeDraftAt(idx),
                                  child: Container(
                                    width: 20,
                                    height: 20,
                                    decoration: BoxDecoration(
                                      color:
                                          Colors.black.withValues(alpha: 0.65),
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Icon(
                                      Icons.close_rounded,
                                      size: 12,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ],

                const SizedBox(height: AppSpacing.md),

                // Document Name Field (independent per document)
                ModuleField(
                  key: ValueKey('doc_title_field_$_activeIndex'),
                  label: 'Document Title',
                  controller: draft.nameController,
                  hint: 'e.g. Sale Deed 2026',
                  autofocus: false,
                  textCapitalization: TextCapitalization.words,
                ),

                const SizedBox(height: AppSpacing.sm),
                Text(
                  'Document Category',
                  style: AppText.label.copyWith(
                    color: palette.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 8),

                // Category selector chips (independent per document)
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final k in PropertyDocKind.values)
                      GestureDetector(
                        onTap: () {
                          setState(() {
                            draft.kind = k;
                            final cur = draft.nameController.text.trim();
                            if (cur.isEmpty ||
                                cur == 'Document' ||
                                cur == 'Scanned Document') {
                              draft.nameController.text =
                                  k.localizedLabel(l10n);
                            }
                          });
                        },
                        child: PressableScale(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 11, vertical: 7),
                            decoration: BoxDecoration(
                              color: draft.kind == k
                                  ? AppColors.primaryGreen
                                      .withValues(alpha: 0.15)
                                  : palette.surfaceVariant,
                              borderRadius:
                                  BorderRadius.circular(AppRadius.pill),
                              border: Border.all(
                                color: draft.kind == k
                                    ? AppColors.primaryGreen
                                    : palette.border,
                                width: draft.kind == k ? 1.5 : 1.0,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  k.icon,
                                  size: 15,
                                  color: draft.kind == k
                                      ? AppColors.primaryGreen
                                      : palette.textSecondary,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  k.localizedLabel(l10n),
                                  style: AppText.caption.copyWith(
                                    color: draft.kind == k
                                        ? AppColors.primaryGreen
                                        : palette.textPrimary,
                                    fontWeight: draft.kind == k
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),

                const SizedBox(height: AppSpacing.lg),

                // Biometric Lock Toggle (independent per document)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color: draft.isBiometricProtected
                        ? AppColors.primaryGreen.withValues(alpha: 0.10)
                        : palette.surfaceVariant.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(AppRadius.card),
                    border: Border.all(
                      color: draft.isBiometricProtected
                          ? AppColors.primaryGreen.withValues(alpha: 0.45)
                          : palette.border,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: draft.isBiometricProtected
                              ? AppColors.primaryGreen.withValues(alpha: 0.20)
                              : palette.surface,
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          draft.isBiometricProtected
                              ? Icons.lock_rounded
                              : Icons.lock_open_rounded,
                          size: 18,
                          color: draft.isBiometricProtected
                              ? AppColors.primaryGreen
                              : palette.textSecondary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Biometric Protection',
                              style: AppText.body.copyWith(
                                color: palette.textPrimary,
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'Require fingerprint / Face ID to open and view',
                              style: AppText.caption.copyWith(
                                color: palette.textSecondary,
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Switch.adaptive(
                        value: draft.isBiometricProtected,
                        activeTrackColor: AppColors.primaryGreen,
                        onChanged: (val) {
                          HapticFeedback.selectionClick();
                          setState(() => draft.isBiometricProtected = val);
                        },
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: AppSpacing.lg),

                if (_isBatch && _activeIndex < _drafts.length - 1)
                  Row(
                    children: [
                      if (_activeIndex > 0) ...[
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () =>
                                setState(() => _activeIndex -= 1),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: palette.textPrimary,
                              side: BorderSide(color: palette.border),
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: const StadiumBorder(),
                            ),
                            child: const Text('Previous'),
                          ),
                        ),
                        const SizedBox(width: 10),
                      ],
                      Expanded(
                        flex: 2,
                        child: GradientButton(
                          label:
                              'Next (${_activeIndex + 2} of ${_drafts.length})',
                          icon: Icons.arrow_forward_rounded,
                          onTap: () => setState(() => _activeIndex += 1),
                        ),
                      ),
                    ],
                  )
                else
                  Row(
                    children: [
                      if (_isBatch && _activeIndex > 0) ...[
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () =>
                                setState(() => _activeIndex -= 1),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: palette.textPrimary,
                              side: BorderSide(color: palette.border),
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: const StadiumBorder(),
                            ),
                            child: const Text('Previous'),
                          ),
                        ),
                        const SizedBox(width: 10),
                      ],
                      Expanded(
                        flex: 2,
                        child: GradientButton(
                          label: _isBatch
                              ? 'Attach ${_drafts.length} Documents'
                              : 'Attach to Property',
                          icon: Icons.check_circle_rounded,
                          onTap: _confirm,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Interactive Vault Document Selector Modal
class _VaultDocumentPickerModal extends StatefulWidget {
  const _VaultDocumentPickerModal();

  @override
  State<_VaultDocumentPickerModal> createState() =>
      _VaultDocumentPickerModalState();
}

class _VaultDocumentPickerModalState extends State<_VaultDocumentPickerModal> {
  final _searchController = TextEditingController();
  List<Document>? _allDocs;
  bool _loading = true;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _loadVaultDocs();
    _searchController.addListener(() {
      setState(() => _query = _searchController.text.trim().toLowerCase());
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadVaultDocs() async {
    try {
      final docs = await DocumentRepository.instance.listAll();
      if (mounted) {
        setState(() {
          _allDocs = docs;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);

    final filtered = (_allDocs ?? []).where((d) {
      if (_query.isEmpty) return true;
      return d.name.toLowerCase().contains(_query) ||
          d.wallet.toLowerCase().contains(_query) ||
          (d.category ?? '').toLowerCase().contains(_query);
    }).toList();

    return Container(
      height: MediaQuery.sizeOf(context).height * 0.75,
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(AppRadius.large)),
      ),
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: palette.border,
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              'Select from Document Vault',
              style: AppText.title.copyWith(
                color: palette.textPrimary,
                fontSize: 17,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),

            // Search Bar
            Container(
              decoration: BoxDecoration(
                color: palette.surfaceVariant,
                borderRadius: BorderRadius.circular(AppRadius.chip),
                border: Border.all(color: palette.border),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Icon(Icons.search_rounded,
                      size: 20, color: palette.textSecondary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _searchController,
                      style: AppText.body.copyWith(color: palette.textPrimary),
                      decoration: InputDecoration(
                        hintText: 'Search vault documents...',
                        hintStyle: AppText.caption
                            .copyWith(color: palette.textFaint),
                        border: InputBorder.none,
                        isDense: true,
                        contentPadding:
                            const EdgeInsets.symmetric(vertical: 10),
                      ),
                    ),
                  ),
                  if (_query.isNotEmpty)
                    GestureDetector(
                      onTap: () => _searchController.clear(),
                      child: Icon(Icons.close_rounded,
                          size: 18, color: palette.textFaint),
                    ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.md),

            // List of Documents
            Expanded(
              child: _loading
                  ? const Center(
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        color: Color(0xFF0891B2),
                      ),
                    )
                  : filtered.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.folder_open_rounded,
                                  size: 48, color: palette.textFaint),
                              const SizedBox(height: 8),
                              Text(
                                _allDocs?.isEmpty ?? true
                                    ? 'No documents in your Vault yet'
                                    : 'No matching documents found',
                                style: AppText.body.copyWith(
                                    color: palette.textSecondary),
                              ),
                            ],
                          ),
                        )
                      : ListView.separated(
                          itemCount: filtered.length,
                          separatorBuilder: (_, _) =>
                              const SizedBox(height: 8),
                          itemBuilder: (context, index) {
                            final doc = filtered[index];
                            return GestureDetector(
                              onTap: () => Navigator.of(context).pop(doc),
                              child: PressableScale(
                                child: Container(
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: palette.surfaceVariant
                                        .withValues(alpha: 0.5),
                                    borderRadius:
                                        BorderRadius.circular(AppRadius.chip),
                                    border: Border.all(color: palette.border),
                                  ),
                                  child: Row(
                                    children: [
                                      Container(
                                        width: 36,
                                        height: 36,
                                        decoration: BoxDecoration(
                                          color: AppColors.primaryGreen
                                              .withValues(alpha: 0.12),
                                          borderRadius:
                                              BorderRadius.circular(8),
                                        ),
                                        alignment: Alignment.center,
                                        child: const Icon(
                                          Icons.description_rounded,
                                          size: 18,
                                          color: Color(0xFF0891B2),
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              doc.name,
                                              style: AppText.body.copyWith(
                                                color: palette.textPrimary,
                                                fontWeight: FontWeight.w600,
                                              ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              doc.wallet,
                                              style: AppText.caption.copyWith(
                                                color: palette.textSecondary,
                                                fontSize: 11.5,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const Icon(
                                        Icons.chevron_right_rounded,
                                        size: 20,
                                        color: Color(0xFF0891B2),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
            ),
          ],
        ),
      ),
    );
  }
}
