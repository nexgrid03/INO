import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/app_localizations.dart';
import '../../core/perf/image_decode.dart';
import '../../data/reminder_store.dart';
import '../../data/wallet_detail_repository.dart';
import '../../data/wallet_repository.dart' show SupabaseWalletRepository;
import '../../models/document_extraction.dart';
import '../../models/reminder_models.dart';
import '../../models/scan_models.dart';
import '../../models/wallet_detail_models.dart';
import '../../repositories/document_repository.dart';
import '../../services/app_settings.dart';
import '../../services/camera_permission_service.dart';
import '../../services/category_store.dart';
import '../../services/document_protection_store.dart';
import '../../services/push_service.dart';
import '../../services/reminder_scheduler.dart';
import '../../services/screen_security_service.dart';
import '../../services/storage_stats_service.dart';
import '../scan/document_crop_editor.dart';
import '../shell/shell_controller.dart';

import '../../services/gallery_import_service.dart';
import '../../services/pdf_import_service.dart';
import '../../services/scan_pdf_service.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../../widgets/common/ino_back_button.dart';
import '../../widgets/common/ino_background.dart';
import '../../widgets/common/ino_time_picker.dart';
import '../../widgets/common/save_consent_sheet.dart';
import '../../widgets/dashboard/fade_slide_in.dart';
import '../../widgets/dashboard/ino_card.dart';
import '../../widgets/documents/create_category_sheet.dart';
import '../../widgets/pressable_scale.dart';
import '../../widgets/wallet/wallet_grid.dart' show localizedWalletName;
import '../scan/scanner_screen.dart';
import 'document_upload_success_screen.dart';
import '../../widgets/common/ino_loader.dart';

/// The source a user picks to add a document.
enum _DocSource { scan, pdf, image }

extension _DocSourceX on _DocSource {
  /// The localized card title.
  String localizedTitle(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    switch (this) {
      case _DocSource.scan:
        return l10n.t('scanDocument');
      case _DocSource.pdf:
        return l10n.t('uploadPdf');
      case _DocSource.image:
        return l10n.t('uploadImage');
    }
  }

  /// The localized card description.
  String localizedDescription(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    switch (this) {
      case _DocSource.scan:
        return l10n.t('scanUsingCamera');
      case _DocSource.pdf:
        return l10n.t('choosePdfFile');
      case _DocSource.image:
        return l10n.t('selectImage');
    }
  }

  IconData get icon {
    switch (this) {
      case _DocSource.scan:
        return Icons.photo_camera_rounded;
      case _DocSource.pdf:
        return Icons.picture_as_pdf_rounded;
      case _DocSource.image:
        return Icons.image_rounded;
    }
  }

  Color get color {
    switch (this) {
      case _DocSource.scan:
        return AppColors.primaryGreen;
      case _DocSource.pdf:
        return AppColors.lightBlue;
      case _DocSource.image:
        return AppColors.secondaryGreen;
    }
  }

  IconData get fileIcon {
    switch (this) {
      case _DocSource.scan:
      case _DocSource.pdf:
        return Icons.picture_as_pdf_rounded;
      case _DocSource.image:
        return Icons.image_rounded;
    }
  }
}

/// Every wallet a document can be filed under - the built-ins plus whatever the
/// user created in the Wallet Hub. Read fresh on each use so a wallet added a
/// moment ago is already selectable here.
List<(String, IconData)> get _wallets => [
      for (final c in SupabaseWalletRepository.documentWallets) (c.name, c.icon),
    ];

/// Sentinel returned by the category picker when the user taps "Create new
/// category" instead of an existing one.
const String _kCreateCategory = '__create_category__';

/// Sentinel file name used when a scan arrives without a real file name. Kept
/// language-independent in state and translated at render time so switching
/// language re-labels it.
const String _kScannedDocument = '__scanned_document__';

/// Add Document - the fastest path to get a document into the vault.
///
/// Pick a source (scan / image), then fill a short set of details and save.
/// Deliberately minimal: no analytics, dashboards or extra sections.
class AddDocumentScreen extends StatefulWidget {
  const AddDocumentScreen({
    super.key,
    this.initialWallet,
    this.prefill,
    this.initialFilePath,
    this.initialPages,
  });

  /// Pre-selects a wallet when opened from a specific wallet's detail screen.
  final String? initialWallet;

  /// When arriving from the Scan & OCR flow, pre-populates the form with the
  /// confirmed extraction so the user lands straight on Save.
  final OcrResult? prefill;

  /// Local path of the captured/imported image, uploaded to Storage on save.
  final String? initialFilePath;

  /// Resolves the upload path for [pages]:
  /// - Single-page (< 2 pages): always returns [localFilePath] (preserving the
  ///   existing JPEG upload contract for single-page scans & images).
  /// - Multi-page (>= 2 pages): reuses [prebuiltPdfPath] when it exists and is
  ///   non-empty; otherwise delegates to [buildPdf].
  @visibleForTesting
  static Future<String?> resolveUploadPathForPages({
    required List<String> pages,
    required String? localFilePath,
    required String? prebuiltPdfPath,
    Future<String> Function(List<String> pages)? buildPdf,
  }) async {
    if (pages.length < 2) {
      return localFilePath;
    }
    if (prebuiltPdfPath != null) {
      final prebuilt = File(prebuiltPdfPath);
      if (await prebuilt.exists() && await prebuilt.length() > 0) {
        developer.log(
          '[perf.upload] stage=pdf_generation reused=true pages=${pages.length} ms=0',
          name: 'perf.upload',
        );
        return prebuiltPdfPath;
      }
    }
    final builder = buildPdf ?? ScanPdfService.instance.buildPdf;
    return builder(pages);
  }

  /// Ordered paths of captured pages for multi-page documents.
  final List<String>? initialPages;

  @override
  State<AddDocumentScreen> createState() => _AddDocumentScreenState();
}

class _AddDocumentScreenState extends State<AddDocumentScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _tagsController = TextEditingController();
  final _notesController = TextEditingController();
  final _doctorController = TextEditingController();

  _DocSource? _source;
  String? _wallet;
  String? _category;
  DateTime? _expiry;
  TimeOfDay? _expiryTime;

  String? _tempFileName;
  String? _localFilePath; // real on-device file to upload to Storage
  /// Already-assembled PDF path (e.g. from ScannerScreen) reused on Save as
  /// long as the page list has not been modified (added/removed/replaced).
  String? _prebuiltPdfPath;

  /// Pages 2..N of a multi-page document, in order.
  ///
  /// [_localFilePath] stays page 1, so every single-page path through this
  /// screen behaves exactly as it did. When this is non-empty the pages are
  /// assembled into ONE pdf at save time (see [_resolveUploadPath]) - a
  /// document is one row with one file, and "several photos of one document"
  /// is a multi-page pdf, not several documents.
  ///
  /// Only meaningful for the image and scan sources; a picked pdf is already
  /// whatever it is.
  final List<String> _extraPages = [];

  /// Every page in order, page 1 first. Empty when nothing is attached.
  List<String> get _allPages =>
      _localFilePath == null ? const [] : [_localFilePath!, ..._extraPages];

  /// Whether the attached source is made of pages we can add to.
  bool get _isPaged =>
      (_source == _DocSource.image || _source == _DocSource.scan) &&
      !(_localFilePath?.toLowerCase().endsWith('.pdf') ?? false);
  String? _recordNumber; // OCR-extracted document number (Aadhaar / PAN / …)

  /// OCR-extracted structured fields (name / dob / gender / …) and the detected
  /// document-type key. Persisted as a [DocumentExtraction] JSON envelope so the
  /// data is always visible again when the document is reopened.
  Map<String, String> _extractedData = const {};
  String? _docTypeKey;

  bool _saving = false;
  bool _consenting = false; // prevents double-tap race before consent resolves
  bool _capturing = false; // true while the camera/gallery picker is open
  bool _protect = false; // require biometrics to open this document

  @override
  void initState() {
    super.initState();
    ScreenSecurityService.instance.enable();
    if (widget.initialPages != null && widget.initialPages!.isNotEmpty) {
      _localFilePath = widget.initialPages!.first;
      _extraPages.addAll(widget.initialPages!.skip(1));
      if (widget.initialPages!.length >= 2 &&
          widget.initialFilePath != null &&
          widget.initialFilePath!.toLowerCase().endsWith('.pdf')) {
        _prebuiltPdfPath = widget.initialFilePath;
      }
    } else {
      _localFilePath = widget.initialFilePath;
    }
    // Pre-select a wallet passed in by the launcher (e.g. from a wallet page).
    if (widget.initialWallet != null &&
        _wallets.any((w) => w.$1 == widget.initialWallet)) {
      _wallet = widget.initialWallet;
    }

    final prefill = widget.prefill;
    if (prefill != null) {
      // Arrived from the Scan → OCR flow: AUTO-FILL the form from the confirmed
      // extraction so the user just reviews and saves.
      _source = _DocSource.scan;
      _tempFileName = _localFilePath != null
          ? _localFilePath!.split(RegExp(r'[\\/]')).last
          : _kScannedDocument;
      if (prefill.documentName.isNotEmpty) {
        _nameController.text = prefill.documentName;
      }
      // Only fall back to the OCR suggestion when the launcher didn't already
      // name a wallet - an explicit choice (the Scan flow's "Choose Wallet"
      // step, or the wallet the scan was started from) must never be overridden.
      if (_wallet == null &&
          _wallets.any((w) => w.$1 == prefill.suggestedWallet)) {
        _wallet = prefill.suggestedWallet;
      }
      if (CategoryStore.instance.exists(prefill.category)) {
        _category = prefill.category;
      }
      if (prefill.tags.isNotEmpty) {
        _tagsController.text = prefill.tags.join(', ');
      }
      if (prefill.notes.isNotEmpty) {
        _notesController.text = prefill.notes;
      }
      _recordNumber = prefill.documentNumber;

      // Capture the structured extraction so it persists with the document.
      // Seed from the full extracted-field set (which includes type-specific
      // extras like passport expiry / nationality, DL validity / vehicle class),
      // then let the user's edited core fields override.
      _docTypeKey = DocumentExtraction.typeKeyFromLabel(prefill.detectedType);
      final data = <String, String>{...prefill.extractedFields};
      void put(String key, String? value) {
        final v = value?.trim();
        if (v != null && v.isNotEmpty) {
          data[key] = v;
        } else {
          data.remove(key);
        }
      }

      put('name', prefill.fullName);
      put('number', prefill.documentNumber);
      put('dob', prefill.dob);
      put('gender', prefill.gender);
      put('fatherName', prefill.fatherName);
      _extractedData = data;
    } else if (_localFilePath != null) {
      // Captured without OCR data - attach the file, leave fields for the user.
      _source = _DocSource.scan;
      _tempFileName = _localFilePath!.split(RegExp(r'[\\/]')).last;
    }
  }

  @override
  void dispose() {
    ScreenSecurityService.instance.disable();
    _nameController.dispose();
    _tagsController.dispose();
    _notesController.dispose();
    _doctorController.dispose();
    super.dispose();
  }

  bool get _hasFile => _source != null;

  /// Opens the real device source for [source] and attaches the chosen file so
  /// it uploads to Storage on save.
  Future<void> _pickSource(_DocSource source) async {
    if (_capturing) return;
    HapticFeedback.selectionClick();

    if (source == _DocSource.pdf) {
      await _pickPdf();
      return;
    }

    setState(() => _capturing = true);
    try {
      if (source == _DocSource.scan) {
        final access = await CameraPermissionService.instance.requestCamera();
        if (access != CameraAccess.granted) {
          _handleDenied(access, 'camera');
          return;
        }
        if (!mounted) return;
        String? finalPath;
        List<String>? scannedPages;
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (ctx) => ScannerScreen(
              onClose: () {
                if (ctx.mounted && Navigator.of(ctx).canPop()) {
                  Navigator.of(ctx).pop();
                }
              },
              onCaptured: (p) {
                finalPath = p;
                if (ctx.mounted && Navigator.of(ctx).canPop()) {
                  Navigator.of(ctx).pop();
                }
              },
              onCompleted: (pdfPath, pages) {
                finalPath = pdfPath;
                scannedPages = pages;
                if (ctx.mounted && Navigator.of(ctx).canPop()) {
                  Navigator.of(ctx).pop();
                }
              },
            ),
          ),
        );
        if (finalPath == null || !mounted) return;
        setState(() {
          _source = source;
          if (scannedPages != null && scannedPages!.isNotEmpty) {
            _localFilePath = scannedPages!.first;
            _extraPages
              ..clear()
              ..addAll(scannedPages!.skip(1));
            _prebuiltPdfPath = (scannedPages!.length >= 2 &&
                    finalPath!.toLowerCase().endsWith('.pdf'))
                ? finalPath
                : null;
          } else {
            _localFilePath = finalPath;
            _extraPages.clear();
            _prebuiltPdfPath = null;
          }
          _tempFileName = (_localFilePath ?? finalPath!).split(RegExp(r'[\\/]')).last;
        });
        return;
      } else {
        // Ask for photo access first (shows the "Allow" prompt), then open the
        // gallery.
        final access = await CameraPermissionService.instance.requestPhotos();
        if (access != CameraAccess.granted) {
          _handleDenied(access, 'photos');
          return;
        }
        // Multi-select: several photos of one document (a passport's two
        // sides, a multi-page statement) are pages of ONE document, not one
        // document each.
        final picked = await GalleryImportService.instance.pickImages();
        if (picked.isEmpty || !mounted) return; // cancelled
        final croppedPages = <String>[];
        for (final path in picked) {
          if (!mounted) return;
          croppedPages.add(await DocumentCropEditor.openOrKeep(context, path));
        }
        if (!mounted) return;
        setState(() {
          _source = source;
          _localFilePath = croppedPages.first;
          _prebuiltPdfPath = null;
          _tempFileName = croppedPages.first.split(RegExp(r'[\\/]')).last;
          _extraPages
            ..clear()
            ..addAll(croppedPages.skip(1));
        });
        return;
      }
    } catch (e) {
      if (!mounted) return;
      _toast(
          AppLocalizations.of(context)
              .t('couldNotOpenSource')
              .replaceAll('{source}', source.localizedTitle(context).toLowerCase())
              .replaceAll('{e}', '$e'),
          error: true);
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  /// Picks a PDF from device storage, validates it, and attaches it for upload.
  /// The name field is pre-filled from the PDF's file name (sans extension) so
  /// the user lands closer to Save.
  Future<void> _pickPdf() async {
    if (_capturing) return;
    setState(() => _capturing = true);
    try {
      final picked = await PdfImportService.instance.pickPdf();
      if (picked == null || !mounted) return; // cancelled
      setState(() {
        _source = _DocSource.pdf;
        _localFilePath = picked.path;
        _prebuiltPdfPath = null;
        _extraPages.clear();
        _tempFileName = picked.name;
        if (_nameController.text.trim().isEmpty) {
          _nameController.text = _stripExtension(picked.name);
        }
      });
    } on PdfImportException catch (e) {
      if (mounted) _toast(e.message, error: true);
    } catch (e) {
      if (mounted) {
        _toast(
            AppLocalizations.of(context)
                .t('couldNotImportPdf')
                .replaceAll('{e}', '$e'),
            error: true);
      }
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  String _stripExtension(String fileName) {
    final dot = fileName.lastIndexOf('.');
    return dot > 0 ? fileName.substring(0, dot) : fileName;
  }

  /// Shows the right message when the user declines a permission (and opens
  /// Settings if they've permanently blocked it).
  void _handleDenied(CameraAccess access, String what) {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context);
    // [what] is a canonical key ('camera' / 'photos'); localize it for display.
    final whatLabel = l10n.t(what);
    if (access == CameraAccess.permanentlyDenied) {
      _toast(l10n.t('accessBlocked').replaceAll('{what}', whatLabel),
          error: true);
      CameraPermissionService.instance.openSettings();
    } else {
      _toast(l10n.t('pleaseAllowAccess').replaceAll('{what}', whatLabel),
          error: true);
    }
  }

  void _removeFile() {
    setState(() {
      _source = null;
      _tempFileName = null;
      _localFilePath = null;
      _prebuiltPdfPath = null;
      _extraPages.clear();
    });
  }

  /// Appends more pages to the document already attached, from the same kind of
  /// source it came from: the scanner keeps scanning, the gallery keeps
  /// picking. Mixing the two would be a nicer sentence than it is a gesture -
  /// the source row above is still there to start over.
  Future<void> _addPages() async {
    if (_capturing || !_isPaged) return;
    setState(() => _capturing = true);
    try {
      final added = <String>[];
      if (_source == _DocSource.scan) {
        final access = await CameraPermissionService.instance.requestCamera();
        if (access != CameraAccess.granted) {
          _handleDenied(access, 'camera');
          return;
        }
        if (!mounted) return;
        String? captured;
        List<String>? newPages;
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
              onCompleted: (pdfPath, pages) {
                captured = pdfPath;
                newPages = pages;
                if (ctx.mounted && Navigator.of(ctx).canPop()) {
                  Navigator.of(ctx).pop();
                }
              },
            ),
          ),
        );
        if (newPages != null && newPages!.isNotEmpty) {
          added.addAll(newPages!);
        } else if (captured != null) {
          added.add(captured!);
        }
      } else {
        final access = await CameraPermissionService.instance.requestPhotos();
        if (access != CameraAccess.granted) {
          _handleDenied(access, 'photos');
          return;
        }
        final picked = await GalleryImportService.instance.pickImages();
        for (final path in picked) {
          if (!mounted) return;
          added.add(await DocumentCropEditor.openOrKeep(context, path));
        }
      }
      if (added.isEmpty || !mounted) return;
      setState(() {
        _prebuiltPdfPath = null;
        _extraPages.addAll(added);
      });
    } catch (e) {
      if (!mounted) return;
      _toast(
        AppLocalizations.of(context)
            .t('couldNotOpenSource')
            .replaceAll('{source}', _source!.localizedTitle(context).toLowerCase())
            .replaceAll('{e}', '$e'),
        error: true,
      );
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  /// Drops page [index]. Removing page 1 promotes page 2, so the document is
  /// never left holding pages with nothing to lead them.
  void _removePage(int index) {
    HapticFeedback.selectionClick();
    final pages = _allPages;
    if (index < 0 || index >= pages.length) return;
    if (pages.length == 1) {
      _removeFile();
      return;
    }
    setState(() {
      final next = [...pages]..removeAt(index);
      _localFilePath = next.first;
      _prebuiltPdfPath = null;
      _tempFileName = next.first.split(RegExp(r'[\\/]')).last;
      _extraPages
        ..clear()
        ..addAll(next.skip(1));
    });
  }

  /// The single file this document uploads as.
  ///
  /// One page uploads as itself (JPEG for scans/images, PDF for picked PDFs) -
  /// preserving the existing single-page contract. Two or more pages reuse a
  /// valid prebuilt PDF when unchanged, or assemble into one PDF when modified.
  Future<String?> _resolveUploadPath() async {
    final pages = _allPages;
    try {
      final resolved = await AddDocumentScreen.resolveUploadPathForPages(
        pages: pages,
        localFilePath: _localFilePath,
        prebuiltPdfPath: _prebuiltPdfPath,
      );
      if (pages.length >= 2 && resolved != null) {
        _prebuiltPdfPath = resolved;
      }
      return resolved;
    } catch (e) {
      // Assembly failing must not cost the user the save. Fall back to page 1,
      // exactly as the scan flow does — a document with its first page beats a
      // save that silently died holding four.
      developer.log(
        'PDF assembly failed, saving first page only: $e',
        name: 'documents',
      );
      return pages.first;
    }
  }

  Future<void> _ensureNotificationPermissions() async {
    try {
      if (AppSettings.instance.notifications.value) {
        await PushService.instance.requestPermission();
        await PushService.instance.registerToken();
      }
      await ReminderScheduler.instance.ensureExactPermission();
    } catch (_) {}
  }

  Future<void> _pickExpiry() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _expiry ?? now,
      firstDate: now,
      lastDate: DateTime(2100),
    );
    if (picked != null) {
      setState(() {
        _expiry = picked;
      });
      unawaited(_ensureNotificationPermissions());
    }
  }

  void _clearExpiry() {
    setState(() {
      _expiry = null;
      _expiryTime = null;
    });
  }

  Future<void> _pickExpiryTime() async {
    final now = TimeOfDay.now();
    final picked = await showInoTimePicker(
      context,
      initialTime: _expiryTime ??
          TimeOfDay(hour: (now.hour + 1) % 24, minute: 0),
      title: AppLocalizations.of(context).t('pickTime'),
    );
    if (picked != null) {
      setState(() => _expiryTime = picked);
      unawaited(_ensureNotificationPermissions());
    }
  }

  void _clearExpiryTime() {
    setState(() => _expiryTime = null);
  }

  Future<void> _save() async {
    if (_saving || _consenting) return;
    if (!_formKey.currentState!.validate()) return;
    if (_wallet == null) {
      _toast(AppLocalizations.of(context).t('pleaseChooseWallet'), error: true);
      return;
    }
    if (_localFilePath == null) {
      _toast(AppLocalizations.of(context).t('attachFileBeforeSaving'),
          error: true);
      return;
    }

    // The name is optional - fall back to the category, then the file name, so
    // a saved document never reads blank on its card.
    var name = _nameController.text.trim();
    if (name.isEmpty) {
      name = (_category ?? '').trim();
      if (name.isEmpty) name = _stripExtension(_tempFileName ?? '').trim();
      if (name.isEmpty) name = AppLocalizations.of(context).t('document');
    }
    final tags = _tagsController.text.trim().isEmpty
        ? <String>[]
        : _tagsController.text.trim().split(',').map((t) => t.trim()).toList();
    final userNotes = _notesController.text.trim();

    // Persist OCR-extracted fields as a structured envelope so they're always
    // visible again on reopen. When there's no extracted data (e.g. a manually
    // added file), keep the notes column as plain text - nothing to encode.
    final extraction = DocumentExtraction(
      documentType: _docTypeKey,
      data: _extractedData,
      userNotes: userNotes,
    );
    final storedNotes = extraction.hasData
        ? extraction.encode()
        : (userNotes.isEmpty ? null : userNotes);

    FocusScope.of(context).unfocus();

    // The consent gate: nothing is uploaded or stored until the user agrees.
    // Guarded by `_consenting` so rapid double-taps on Save cannot open
    // multiple consent sheets or trigger duplicate uploads.
    _consenting = true;
    final bool agreed;
    try {
      agreed = await showDataConsentSheet(
        context,
        what: AppLocalizations.of(context).t('thisDocument'),
      );
    } finally {
      _consenting = false;
    }
    if (!agreed || !mounted) return;
    setState(() => _saving = true);
    final totalSw = Stopwatch()..start();

    try {
      // 1) Upload the actual file to Storage (if we have one), getting back its
      //    location to store on the row.
      String? filePath;
      // Several pages become one pdf here, so the quota check below measures
      // what is actually going to Storage rather than just the first page.
      final uploadPath = await _resolveUploadPath();
      if (uploadPath != null) {
        final localFile = File(uploadPath);
        if (await localFile.exists()) {
          final uploadSize = await localFile.length();
          final usage = await StorageStatsService.instance.getCached();
          if (usage.usedBytes > 0 &&
              usage.usedBytes + uploadSize > StorageUsage.defaultQuotaBytes) {
            setState(() => _saving = false);
            if (!mounted) return;
            await _showStorageFullDialog(usage);
            return;
          }
        }
        filePath = await DocumentRepository.instance.uploadFile(uploadPath);
      }

      DateTime? finalExpiry = _expiry;
      if (finalExpiry != null) {
        if (_expiryTime != null) {
          finalExpiry = DateTime(
            finalExpiry.year,
            finalExpiry.month,
            finalExpiry.day,
            _expiryTime!.hour,
            _expiryTime!.minute,
          );
        } else {
          // If no expiry time set, alert fires on the date they set.
          final now = DateTime.now();
          final isToday = finalExpiry.year == now.year &&
              finalExpiry.month == now.month &&
              finalExpiry.day == now.day;
          if (isToday && now.hour >= 9) {
            // If date is today and 9 AM has passed, notify 1 minute out today
            finalExpiry = now.add(const Duration(minutes: 1));
          } else {
            // Default morning time on the selected date
            finalExpiry = DateTime(
              finalExpiry.year,
              finalExpiry.month,
              finalExpiry.day,
              9,
              0,
            );
          }
        }
      }

      // 2) Persist to Supabase (the `documents` table). RLS ties the row to the
      //    signed-in user automatically.
      final doc = await DocumentRepository.instance.create(
        wallet: _wallet!,
        name: name,
        category: _category ?? 'Other',
        recordNumber: _recordNumber,
        tags: tags,
        notes: storedNotes,
        expiresAt: finalExpiry,
        filePath: filePath,
        doctorName: _wallet == 'Health Wallet' ? _doctorController.text.trim() : null,
      );

      final postSaveSw = Stopwatch()..start();

      // 2b) If the user asked to protect it, store the secure biometric flag
      //     for this document (by its real DB id).
      if (_protect) {
        await DocumentProtectionStore.instance.setProtected(doc.id, true);
      }

      if (!mounted) return;

      // 3) Keep the in-memory wallet list in sync so the detail screen shows the
      //    new document immediately (using the real id returned by the DB).
      WalletDetailRepository.instance.addRecord(
        _wallet!,
        DocumentRecord(
          id: doc.id,
          name: doc.name,
          category: doc.category ?? 'Other',
          // Match the wallet icon strictly to the actual uploaded file format.
          icon: (_allPages.length > 1 ||
                  (doc.filePath?.toLowerCase().endsWith('.pdf') ?? false))
              ? Icons.picture_as_pdf_rounded
              : switch (_source) {
                  _DocSource.image => Icons.image_rounded,
                  _DocSource.pdf => Icons.picture_as_pdf_rounded,
                  _ => Icons.description_rounded,
                },
          uploadedAt: doc.createdAt,
          updatedAt: doc.updatedAt,
          status: DocumentStatus.active,
          expiresAt: doc.expiresAt,
          recordNumber: doc.recordNumber,
          tags: doc.tags,
          isFavorite: doc.isFavorite,
          filePath: doc.filePath,
          notes: doc.notes,
          doctorName: doc.doctorName,
        ),
      );

      // If the document has an expiry date, also create a reminder for it so it
      // shows up on the Reminders page (persisted to Supabase and scheduled locally).
      if (_expiry != null) {
        final e = finalExpiry ?? _expiry!;
        await _ensureNotificationPermissions();
        try {
          await ReminderStore.instance.add(
            Reminder(
              id: 'doc-${doc.id}',
              title: name,
              subtitle: '$_wallet · Expiry',
              category: _reminderCategoryForWallet(_wallet!),
              priority: ReminderPriority.important,
              date: e,
            ),
          );
        } catch (err) {
          debugPrint('expiry reminder not saved: $err');
        }
      }

      postSaveSw.stop();
      totalSw.stop();
      developer.log(
        '[perf.upload] stage=post_save protected=$_protect hasExpiry=${_expiry != null} ms=${postSaveSw.elapsedMilliseconds}',
        name: 'perf.upload',
      );
      developer.log(
        '[perf.upload] stage=total_upload source=${_source?.name ?? 'unknown'} pages=${_allPages.length} ms=${totalSw.elapsedMilliseconds}',
        name: 'perf.upload',
      );

      if (!mounted) return;

      final walletLabel =
          localizedWalletName(AppLocalizations.of(context), _wallet!);
      await Navigator.of(context).pushReplacement(
        PageRouteBuilder(
          pageBuilder: (context, animation, secondaryAnimation) =>
              DocumentUploadSuccessScreen(
            documentName: name,
            walletLabel: walletLabel,
            encrypted: _protect,
          ),
          transitionsBuilder: (context, animation, secondaryAnimation, child) =>
              FadeTransition(opacity: animation, child: child),
          transitionDuration: const Duration(milliseconds: 320),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      if (e is StorageQuotaExceededException) {
        final usage = await StorageStatsService.instance.load();
        if (mounted) await _showStorageFullDialog(usage);
        return;
      }
      // Surface the real reason (bucket missing, RLS denial, not signed in, …)
      // instead of a generic message, so failures are diagnosable on-device.
      _toast(
          AppLocalizations.of(context)
              .t('saveFailedDetail')
              .replaceAll('{e}', '$e'),
          error: true);
      debugPrint('Document save failed: $e');
    }
  }

  Future<void> _showStorageFullDialog(StorageUsage usage) async {
    final l10n = AppLocalizations.of(context);
    final palette = AppPalette.of(context);

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: palette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.card),
          side: BorderSide(color: palette.border),
        ),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.amber.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(AppRadius.chip),
              ),
              child: const Icon(
                Icons.warning_amber_rounded,
                color: Colors.amber,
                size: 24,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                l10n.t('storageLimitReached'),
                style: AppText.title.copyWith(color: palette.textPrimary),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.t('storageFullWarning'),
              style: AppText.body.copyWith(color: palette.textSecondary),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: palette.surfaceVariant,
                borderRadius: BorderRadius.circular(AppRadius.card),
              ),
              child: Row(
                children: [
                  Icon(Icons.storage_rounded,
                      size: 18, color: palette.textSecondary),
                  const SizedBox(width: 8),
                  Text(
                    '${usage.usedLabel} / ${usage.quotaLabel} (${usage.percent}%)',
                    style: AppText.caption.copyWith(
                      fontWeight: FontWeight.w600,
                      color: palette.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(
              l10n.t('cancel'),
              style: TextStyle(color: palette.textSecondary),
            ),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primaryGreen,
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              Navigator.of(ctx).pop();
              ShellController.tab.value = 1;
              Navigator.of(context).popUntil((r) => r.isFirst);
            },
            child: Text(l10n.t('manageDocuments')),
          ),
        ],
      ),
    );
  }

  /// Maps a wallet to the matching reminder category for auto-created expiry
  /// reminders.
  ReminderCategory _reminderCategoryForWallet(String wallet) {
    switch (wallet) {
      case 'Insurance Wallet':
        return ReminderCategory.insurance;
      case 'Health Wallet':
        return ReminderCategory.health;
      case 'Property Wallet':
        return ReminderCategory.property;
      case 'Investment Wallet':
        return ReminderCategory.investments;
      default:
        return ReminderCategory.documents;
    }
  }

  void _toast(String message, {bool error = false}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        backgroundColor: error ? AppColors.critical : AppColors.primaryGreen,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);

    return Scaffold(
      backgroundColor: palette.bg,
      body: InoBackground(
        child: SafeArea(
        child: Column(
          children: [
            const _Header(),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(AppSpacing.screen, 0,
                    AppSpacing.screen, AppSpacing.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FadeSlideIn(
                      child: _UploadOptions(
                        selected: _source,
                        busy: _capturing,
                        onPick: _pickSource,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    if (!_hasFile)
                      FadeSlideIn(
                        delay: const Duration(milliseconds: 90),
                        child: _EmptyState(busy: _capturing),
                      )
                    else ...[
                      if (_isPaged) ...[
                        FadeSlideIn(
                          delay: const Duration(milliseconds: 40),
                          child: _PageStrip(
                            pages: _allPages,
                            busy: _capturing,
                            onAdd: _addPages,
                            onRemove: _removePage,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.md),
                      ],
                      FadeSlideIn(
                        delay: const Duration(milliseconds: 60),
                        child: _DetailsForm(
                          formKey: _formKey,
                          source: _source!,
                          fileName: switch (_tempFileName) {
                            null => l10n.t('document'),
                            _kScannedDocument => l10n.t('scannedDocument'),
                            final name => name,
                          },
                          nameController: _nameController,
                          doctorController: _doctorController,
                          tagsController: _tagsController,
                          notesController: _notesController,
                          wallet: _wallet,
                          category: _category,
                          expiry: _expiry,
                          expiryTime: _expiryTime,
                          onRemoveFile: _removeFile,
                          onPickWallet: _chooseWallet,
                          onPickCategory: _chooseCategory,
                          onCategoryChanged: (v) => setState(() => _category = v),
                          onPickExpiry: _pickExpiry,
                          onClearExpiry: _clearExpiry,
                          onPickExpiryTime: _pickExpiryTime,
                          onClearExpiryTime: _clearExpiryTime,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      FadeSlideIn(
                        delay: const Duration(milliseconds: 120),
                        child: _ProtectToggle(
                          value: _protect,
                          onChanged: (v) {
                            HapticFeedback.selectionClick();
                            setState(() => _protect = v);
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
        ),
      ),
      bottomNavigationBar: _hasFile
          ? _SaveBar(
              onSave: _save,
              onCancel: () => Navigator.of(context).maybePop(),
              saving: _saving,
            )
          : null,
    );
  }

  Future<void> _chooseWallet() async {
    final l10n = AppLocalizations.of(context);
    final picked = await _showPicker(
      title: l10n.t('selectWallet'),
      options: _wallets.map((w) => (w.$1, w.$2)).toList(),
      selected: _wallet,
      labelBuilder: (v) => localizedWalletName(l10n, v),
    );
    if (picked != null) setState(() => _wallet = picked);
  }

  Future<void> _chooseCategory() async {
    final store = CategoryStore.instance;
    final palette = AppPalette.of(context);
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius:
            BorderRadius.vertical(top: Radius.circular(AppRadius.large)),
      ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: AppSpacing.sm),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: palette.border,
                borderRadius: BorderRadius.circular(AppRadius.pill),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(AppLocalizations.of(context).t('selectCategory'),
                style: AppText.title.copyWith(color: palette.textPrimary)),
            const SizedBox(height: AppSpacing.xs),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md, AppSpacing.xs, AppSpacing.md, AppSpacing.md),
                children: [
                  for (final c in store.all)
                    _PickerTile(
                      label: c.name,
                      icon: c.icon,
                      iconColor: c.color,
                      selected: c.name == _category,
                      onTap: () => Navigator.of(context).pop(c.name),
                    ),
                  Divider(color: palette.border, height: AppSpacing.md),
                  _PickerTile(
                    label: AppLocalizations.of(context).t('createNewCategory'),
                    icon: Icons.add_rounded,
                    selected: false,
                    onTap: () => Navigator.of(context).pop(_kCreateCategory),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == _kCreateCategory) {
      final created = await showCreateCategorySheet(context);
      if (created != null && mounted) setState(() => _category = created.name);
      return;
    }
    setState(() => _category = picked);
  }

  Future<String?> _showPicker({
    required String title,
    required List<(String, IconData)> options,
    required String? selected,
    String Function(String)? labelBuilder,
  }) {
    final palette = AppPalette.of(context);
    return showModalBottomSheet<String>(
      context: context,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.large)),
      ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: AppSpacing.sm),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: palette.border,
                borderRadius: BorderRadius.circular(AppRadius.pill),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(title,
                style: AppText.title.copyWith(color: palette.textPrimary)),
            const SizedBox(height: AppSpacing.xs),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md, AppSpacing.xs, AppSpacing.md, AppSpacing.md),
                children: [
                  for (final o in options)
                    _PickerTile(
                      label: labelBuilder != null ? labelBuilder(o.$1) : o.$1,
                      icon: o.$2,
                      selected: o.$1 == selected,
                      onTap: () => Navigator.of(context).pop(o.$1),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Header
// ---------------------------------------------------------------------------

class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.screen, AppSpacing.sm,
          AppSpacing.screen, AppSpacing.lg),
      child: Row(
        children: [
          const InoBackButton(),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(AppLocalizations.of(context).t('addDocument'),
                    style: AppText.headline.copyWith(
                        color: palette.textPrimary, fontSize: 21)),
                const SizedBox(height: 2),
                Text(AppLocalizations.of(context).t('storeDocsSecurely'),
                    style:
                        AppText.caption.copyWith(color: palette.textSecondary)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Upload options
// ---------------------------------------------------------------------------

class _UploadOptions extends StatelessWidget {
  const _UploadOptions({
    required this.selected,
    required this.busy,
    required this.onPick,
  });

  final _DocSource? selected;
  final bool busy;
  final void Function(_DocSource) onPick;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SectionLabel(
            AppLocalizations.of(context).t('chooseMethod').toUpperCase()),
        const SizedBox(height: AppSpacing.sm),
        for (var i = 0; i < _DocSource.values.length; i++) ...[
          if (i > 0) const SizedBox(height: AppSpacing.sm),
          _OptionCard(
            source: _DocSource.values[i],
            selected: _DocSource.values[i] == selected,
            onTap: busy ? null : () => onPick(_DocSource.values[i]),
          ),
        ],
      ],
    );
  }
}

/// Small uppercase section label (purely decorative, from the Stitch mock).
class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Text(
      text,
      style: AppText.label.copyWith(
        color: palette.textSecondary,
        fontWeight: FontWeight.w700,
        fontSize: 11,
        letterSpacing: 1.4,
      ),
    );
  }
}

class _OptionCard extends StatelessWidget {
  const _OptionCard({
    required this.source,
    required this.selected,
    required this.onTap,
  });

  final _DocSource source;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = source.color;

    final row = Row(
      children: [
        Container(
          width: AppSizes.iconContainer,
          height: AppSizes.iconContainer,
          decoration: BoxDecoration(
            color: selected
                ? Colors.white.withValues(alpha: 0.22)
                : color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(AppRadius.search),
          ),
          child: Icon(source.icon,
              color: selected ? Colors.white : color, size: 26),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                source.localizedTitle(context),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.title.copyWith(
                    color: selected ? Colors.white : palette.textPrimary,
                    fontSize: 15.5),
              ),
              const SizedBox(height: 2),
              Text(
                source.localizedDescription(context),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.caption.copyWith(
                  color: selected
                      ? Colors.white.withValues(alpha: 0.85)
                      : palette.textSecondary,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        Icon(
          selected ? Icons.check_circle_rounded : Icons.chevron_right_rounded,
          color: selected ? Colors.white : palette.textSecondary,
          size: selected ? 22 : 24,
        ),
      ],
    );

    if (!selected) {
      return InoCard(
        radius: AppRadius.card,
        padding: const EdgeInsets.all(AppSpacing.md),
        onTap: onTap,
        child: row,
      );
    }

    // Selected: filled brand-gradient tile - the "primary method" treatment
    // from the Stitch mock doubles as an unmistakable selected state.
    final card = Container(
      decoration: BoxDecoration(
        gradient: AppColors.brandGradient,
        borderRadius: BorderRadius.circular(AppRadius.card),
        boxShadow: AppShadows.glow(AppColors.primaryGreen),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.card),
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: row,
          ),
        ),
      ),
    );
    if (onTap == null) return card;
    return PressableScale(child: card);
  }
}

// ---------------------------------------------------------------------------
// Empty state
// ---------------------------------------------------------------------------

class _EmptyState extends StatelessWidget {
  const _EmptyState({this.busy = false});

  final bool busy;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    // "Secure Drop"-style zone from the Stitch mock: dashed brand border over a
    // soft gradient wash, hero icon with a lock badge.
    return CustomPaint(
      painter: _DashedBorderPainter(
        color: AppColors.primaryGreen
            .withValues(alpha: palette.isDark ? 0.45 : 0.35),
        radius: AppRadius.large,
      ),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(
            vertical: AppSpacing.xl, horizontal: AppSpacing.lg),
        decoration: BoxDecoration(
          gradient: AppGradients.wash(opacity: palette.isDark ? 0.10 : 0.06),
          borderRadius: BorderRadius.circular(AppRadius.large),
        ),
        child: Column(
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 96,
                  height: 96,
                  decoration: BoxDecoration(
                    color: palette.isDark
                        ? palette.surfaceVariant
                        : Colors.white,
                    borderRadius: BorderRadius.circular(AppRadius.card),
                    border: Border.all(color: AppColors.tealPale),
                    boxShadow: AppShadows.card,
                  ),
                  child: busy
                      ?  Center(
                          child: InoLoader(size: 34, color: AppColors.primaryGreen),
                        )
                      :  Icon(Icons.cloud_upload_rounded,
                          color: AppColors.primaryGreen, size: 44),
                ),
                Positioned(
                  right: -8,
                  bottom: -8,
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: AppColors.tealMist,
                      shape: BoxShape.circle,
                      border: Border.all(color: palette.bg, width: 2),
                    ),
                    child:  Icon(Icons.lock_rounded,
                        size: 16, color: AppColors.primaryGreen),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.lg),
            Text(
                busy
                    ? AppLocalizations.of(context).t('opening')
                    : AppLocalizations.of(context).t('noDocumentSelected'),
                style:
                    AppText.title.copyWith(color: palette.textPrimary)),
            const SizedBox(height: AppSpacing.xs),
            Text(
              AppLocalizations.of(context).t('chooseSourceHint'),
              textAlign: TextAlign.center,
              style: AppText.body
                  .copyWith(color: palette.textSecondary, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}

/// Draws a rounded dashed border - the Stitch "Secure Drop" zone edge.
class _DashedBorderPainter extends CustomPainter {
  const _DashedBorderPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(
              Offset.zero & size, Radius.circular(radius))
          .deflate(0.8));
    const dash = 7.0;
    const gap = 6.0;
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = distance + dash < metric.length
            ? distance + dash
            : metric.length;
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorderPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}

// ---------------------------------------------------------------------------
// Details form
// ---------------------------------------------------------------------------

class _DetailsForm extends StatelessWidget {
  const _DetailsForm({
    required this.formKey,
    required this.source,
    required this.fileName,
    required this.nameController,
    required this.doctorController,
    required this.tagsController,
    required this.notesController,
    required this.wallet,
    required this.category,
    required this.expiry,
    required this.expiryTime,
    required this.onRemoveFile,
    required this.onPickWallet,
    required this.onPickCategory,
    required this.onCategoryChanged,
    required this.onPickExpiry,
    required this.onClearExpiry,
    required this.onPickExpiryTime,
    required this.onClearExpiryTime,
  });

  final GlobalKey<FormState> formKey;
  final _DocSource source;
  final String fileName;
  final TextEditingController nameController;
  final TextEditingController doctorController;
  final TextEditingController tagsController;
  final TextEditingController notesController;
  final String? wallet;
  final String? category;
  final DateTime? expiry;
  final TimeOfDay? expiryTime;
  final VoidCallback onRemoveFile;
  final VoidCallback onPickWallet;
  final VoidCallback onPickCategory;
  final ValueChanged<String?> onCategoryChanged;
  final VoidCallback onPickExpiry;
  final VoidCallback onClearExpiry;
  final VoidCallback onPickExpiryTime;
  final VoidCallback onClearExpiryTime;

  String _fmt(AppLocalizations l10n, DateTime d) =>
      '${d.day} ${l10n.monthShort(d.month)} ${d.year}';

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Form(
      key: formKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _SelectedFile(source: source, fileName: fileName, onRemove: onRemoveFile),
          const SizedBox(height: AppSpacing.lg),
          _SectionLabel(l10n.t('documentDetails').toUpperCase()),
          const SizedBox(height: AppSpacing.sm),
          InoCard(
            radius: AppRadius.large,
            padding: const EdgeInsets.all(AppSpacing.internal),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _Field(
                  label: wallet == 'Health Wallet'
                       ? l10n.t('documentType')
                      : l10n.t('category'),
                  child: wallet == 'Health Wallet'
                      ? DropdownButtonFormField<String>(
                          initialValue: (category == null || category!.isEmpty) ? null : category,
                          decoration: _decoration(
                                  context, l10n.t('chooseDocumentType'))
                              .copyWith(
                            prefixIcon: Icon(Icons.medical_services_rounded, color: AppColors.primaryGreen, size: 19),
                          ),
                          dropdownColor: AppPalette.of(context).isDark ? AppPalette.of(context).surface : Colors.white,
                          style: AppText.body.copyWith(color: AppPalette.of(context).textPrimary),
                          icon: Icon(Icons.keyboard_arrow_down_rounded, color: AppPalette.of(context).textSecondary),
                          // Values stay English - they are the stored category
                          // on the row; only the labels are translated.
                          items: [
                            DropdownMenuItem(
                                value: 'X-Ray',
                                child: Text(l10n.t('docTypeXRay'))),
                            DropdownMenuItem(
                                value: 'Prescription',
                                child: Text(l10n.t('docTypePrescription'))),
                            DropdownMenuItem(
                                value: 'Lab Report',
                                child: Text(l10n.t('docTypeLabReport'))),
                            DropdownMenuItem(
                                value: 'Discharge Summary',
                                child:
                                    Text(l10n.t('docTypeDischargeSummary'))),
                            DropdownMenuItem(
                                value: 'Vaccine Record',
                                child: Text(l10n.t('docTypeVaccineRecord'))),
                            DropdownMenuItem(
                                value: 'Other', child: Text(l10n.t('catOther'))),
                          ],
                          validator: (v) => (v == null || v.isEmpty)
                              ? l10n.t('pleaseChooseDocumentType')
                              : null,
                          onChanged: onCategoryChanged,
                        )
                      : _Selector(
                          value: category,
                          placeholder: l10n.t('chooseCategory'),
                          leading: Icons.label_rounded,
                          onTap: onPickCategory,
                        ),
                ),
                const SizedBox(height: AppSpacing.internal),
                _Field(
                  label: wallet == 'Health Wallet'
                      ? l10n.t('hospitalName')
                      : l10n.t('documentName'),
                  optional: true,
                  child: TextFormField(
                    controller: nameController,
                    textInputAction: TextInputAction.next,
                    textCapitalization: TextCapitalization.words,
                    decoration: _decoration(
                        context,
                        wallet == 'Health Wallet'
                            ? l10n.t('hintHospitalName')
                            : l10n.t('hintAddDocName')),
                  ),
                ),
                if (wallet == 'Health Wallet') ...[
                  const SizedBox(height: AppSpacing.internal),
                  _Field(
                    label: l10n.t('doctorName'),
                    optional: true,
                    child: TextFormField(
                      controller: doctorController,
                      textInputAction: TextInputAction.next,
                      textCapitalization: TextCapitalization.words,
                      decoration:
                          _decoration(context, l10n.t('hintDoctorName')),
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.internal),
                _Field(
                  label: l10n.t('wallet'),
                  child: _Selector(
                    value: wallet == null
                        ? null
                        : localizedWalletName(l10n, wallet!),
                    placeholder: l10n.t('chooseWallet'),
                    leading: Icons.account_balance_wallet_rounded,
                    onTap: onPickWallet,
                  ),
                ),
                const SizedBox(height: AppSpacing.internal),
                _Field(
                  label: l10n.t('tags'),
                  optional: true,
                  child: TextFormField(
                    controller: tagsController,
                    textInputAction: TextInputAction.next,
                    decoration: _decoration(context, l10n.t('hintAddTags')),
                  ),
                ),
                const SizedBox(height: AppSpacing.internal),
                _Field(
                  label: wallet == 'Health Wallet'
                      ? l10n.t('nextAppointmentDate')
                      : l10n.t('expiryDate'),
                  optional: true,
                  child: _Selector(
                    value: expiry == null ? null : _fmt(l10n, expiry!),
                    placeholder: wallet == 'Health Wallet'
                        ? l10n.t('selectAppointmentDate')
                        : l10n.t('noExpiry'),
                    leading: Icons.event_rounded,
                    trailing: Icons.calendar_today_rounded,
                    onTap: onPickExpiry,
                    onClear: expiry == null ? null : onClearExpiry,
                  ),
                ),
                if (expiry != null) ...[
                  const SizedBox(height: AppSpacing.internal),
                  _Field(
                    label: l10n.t('dueTime'),
                    optional: true,
                    child: _Selector(
                      value: expiryTime == null
                          ? null
                          : reminderTimeLabel(DateTime(
                              2000, 1, 1, expiryTime!.hour, expiryTime!.minute)),
                      placeholder: 'No time set (alert on date at 9:00 AM)',
                      leading: Icons.access_time_rounded,
                      trailing: Icons.schedule_rounded,
                      onTap: onPickExpiryTime,
                      onClear: expiryTime == null ? null : onClearExpiryTime,
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.internal),
                _Field(
                  label: l10n.t('notes'),
                  optional: true,
                  child: TextFormField(
                    controller: notesController,
                    maxLines: 3,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: _decoration(context, l10n.t('hintNotes')),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  InputDecoration _decoration(BuildContext context, String hint) {
    final palette = AppPalette.of(context);
    OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.search),
          borderSide: BorderSide(color: c, width: w),
        );
    return InputDecoration(
      hintText: hint,
      hintStyle: AppText.body.copyWith(color: palette.textPlaceholder),
      filled: true,
      fillColor: palette.surfaceVariant,
      contentPadding: const EdgeInsets.symmetric(
          horizontal: 16, vertical: 15),
      border: border(palette.border),
      enabledBorder: border(palette.border),
      focusedBorder: border(AppColors.primaryGreen, 1.6),
      errorBorder: border(AppColors.critical),
      focusedErrorBorder: border(AppColors.critical, 1.6),
    );
  }
}

class _Field extends StatelessWidget {
  const _Field({
    required this.label,
    required this.child,
    this.optional = false,
  });

  final String label;
  final Widget child;
  final bool optional;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(label,
                style: AppText.subtitle.copyWith(
                    color: palette.textPrimary, fontSize: 13)),
            if (optional) ...[
              const SizedBox(width: 6),
              Text(AppLocalizations.of(context).t('optional'),
                  style: AppText.label.copyWith(
                      color: palette.textSecondary, fontSize: 11)),
            ],
          ],
        ),
        const SizedBox(height: 7),
        child,
      ],
    );
  }
}

class _Selector extends StatelessWidget {
  const _Selector({
    required this.value,
    required this.placeholder,
    required this.leading,
    required this.onTap,
    this.trailing = Icons.keyboard_arrow_down_rounded,
    this.onClear,
  });

  final String? value;
  final String placeholder;
  final IconData leading;
  final IconData trailing;
  final VoidCallback onTap;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final hasValue = value != null;
    return PressableScale(
      pressedScale: 0.98,
      child: Material(
        color: palette.surfaceVariant,
        borderRadius: BorderRadius.circular(AppRadius.search),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            height: AppSizes.search,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.search),
              border: Border.all(color: palette.border),
            ),
            child: Row(
              children: [
                Icon(leading, size: 19, color: AppColors.primaryGreen),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    hasValue ? value! : placeholder,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.body.copyWith(
                      color: hasValue ? palette.textPrimary : palette.textPlaceholder,
                    ),
                  ),
                ),
                if (hasValue && onClear != null)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onClear,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(Icons.close_rounded, size: 18, color: palette.textSecondary),
                    ),
                  )
                else
                  Icon(trailing, size: 20, color: palette.textSecondary),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SelectedFile extends StatelessWidget {
  const _SelectedFile({
    required this.source,
    required this.fileName,
    required this.onRemove,
  });

  final _DocSource source;
  final String fileName;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = source.color;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.sm),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: [
          Container(
            width: AppSizes.iconContainerSm,
            height: AppSizes.iconContainerSm,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(AppRadius.chip),
            ),
            child: Icon(source.fileIcon, color: color, size: 22),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.subtitle.copyWith(
                        color: palette.textPrimary, fontSize: 13.5)),
                const SizedBox(height: 1),
                Text(AppLocalizations.of(context).t('readyToSave'),
                    style: AppText.caption
                        .copyWith(color: AppColors.primaryGreen)),
              ],
            ),
          ),
          IconButton(
            onPressed: onRemove,
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.close_rounded, color: palette.textFaint, size: 20),
            tooltip: AppLocalizations.of(context).t('remove'),
          ),
        ],
      ),
    );
  }
}

class _PickerTile extends StatelessWidget {
  const _PickerTile({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
    this.iconColor,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final tint = iconColor ?? AppColors.primaryGreen;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.chip),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs, vertical: AppSpacing.sm),
          child: Row(
            children: [
              Container(
                width: AppSizes.iconContainerSm,
                height: AppSizes.iconContainerSm,
                decoration: BoxDecoration(
                  color: tint.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(AppRadius.chip),
                ),
                child: Icon(icon, color: tint, size: 21),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(label,
                    style: AppText.subtitle.copyWith(
                        color: palette.textPrimary,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w600)),
              ),
              if (selected)
                 Icon(Icons.check_circle_rounded,
                    color: AppColors.primaryGreen, size: 22),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Biometric protection toggle
// ---------------------------------------------------------------------------

class _ProtectToggle extends StatelessWidget {
  const _ProtectToggle({required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = value ? AppColors.primaryGreen : palette.textSecondary;
    return InoCard(
      radius: AppRadius.card,
      padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm, vertical: AppSpacing.xs),
      borderColor: value ? AppColors.primaryGreen : null,
      child: Row(
        children: [
          Container(
            width: AppSizes.iconContainerSm,
            height: AppSizes.iconContainerSm,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(AppRadius.chip),
            ),
            child: Icon(Icons.lock_rounded, color: color, size: 22),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  AppLocalizations.of(context).t('protectWithBiometrics'),
                  style: AppText.subtitle
                      .copyWith(color: palette.textPrimary, fontSize: 13.5),
                ),
                const SizedBox(height: 2),
                Text(
                  AppLocalizations.of(context).t('protectBiometricsSubtitle'),
                  style: AppText.caption.copyWith(color: palette.textSecondary),
                ),
              ],
            ),
          ),
          Switch.adaptive(
            value: value,
            onChanged: onChanged,
            activeTrackColor: AppColors.primaryGreen,
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Save bar
// ---------------------------------------------------------------------------

class _SaveBar extends StatelessWidget {
  const _SaveBar({
    required this.onSave,
    required this.onCancel,
    this.saving = false,
  });

  final VoidCallback onSave;
  final VoidCallback onCancel;
  final bool saving;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      decoration: BoxDecoration(
        color: palette.bg,
        border: Border(top: BorderSide(color: palette.border)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(AppSpacing.screen, AppSpacing.sm,
              AppSpacing.screen, AppSpacing.sm),
          child: Row(
        children: [
          PressableScale(
            child: Material(
              color: palette.surface,
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadius.button),
                side: BorderSide(color: palette.border),
              ),
              child: InkWell(
                onTap: saving ? null : onCancel,
                child: SizedBox(
                  height: AppSizes.button,
                  width: 104,
                  child: Center(
                    child: Text(AppLocalizations.of(context).t('cancel'),
                        style: AppText.subtitle
                            .copyWith(color: palette.textSecondary)),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: PressableScale(
              child: Container(
                height: AppSizes.button,
                decoration: BoxDecoration(
                  gradient: AppColors.brandGradient,
                  borderRadius: BorderRadius.circular(AppRadius.button),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.primaryGreen.withValues(alpha: 0.32),
                      blurRadius: 16,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: saving ? null : onSave,
                    borderRadius: BorderRadius.circular(AppRadius.button),
                    child: Center(
                      child: saving
                          ? const InoLoader(size: 22, color: Colors.white)
                          : Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Icon(Icons.check_rounded,
                                    color: Colors.white, size: 20),
                                const SizedBox(width: 8),
                                Text(AppLocalizations.of(context).t('saveDocument'),
                                    style: AppText.subtitle.copyWith(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w700)),
                              ],
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The pages attached to the document being created.
///
/// A document is one row with one file, so several photos of one thing — a
/// passport's two sides, a four-page statement — have to arrive as pages rather
/// than as four separate documents the user then has to keep together by
/// naming them carefully. This is where that set is visible and editable before
/// it is assembled.
///
/// Shown only for the image and scan sources; a picked pdf is already whatever
/// it is.
class _PageStrip extends StatelessWidget {
  const _PageStrip({
    required this.pages,
    required this.busy,
    required this.onAdd,
    required this.onRemove,
  });

  final List<String> pages;
  final bool busy;
  final VoidCallback onAdd;
  final ValueChanged<int> onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final multi = pages.length > 1;

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: palette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                multi
                    ? Icons.collections_rounded
                    : Icons.insert_drive_file_rounded,
                size: 16,
                color: AppColors.primaryGreen,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.t('pageCount').replaceAll('{n}', '${pages.length}'),
                  style: AppText.label.copyWith(
                    color: palette.textPrimary,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          if (multi) ...[
            const SizedBox(height: 3),
            // Says what is about to happen, so nobody has to guess whether they
            // just created one document or four.
            Text(
              l10n.t('pagesCombined'),
              style: AppText.caption.copyWith(color: palette.textFaint),
            ),
          ],
          const SizedBox(height: 12),
          SizedBox(
            height: 96,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: pages.length + 1,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (context, i) => i == pages.length
                  ? _AddPageTile(busy: busy, onTap: onAdd)
                  : _PageThumb(
                      path: pages[i],
                      index: i,
                      onRemove: () => onRemove(i),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PageThumb extends StatelessWidget {
  const _PageThumb({
    required this.path,
    required this.index,
    required this.onRemove,
  });

  final String path;
  final int index;
  final VoidCallback onRemove;

  static const double _size = 72;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return SizedBox(
      width: _size,
      height: 96,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            bottom: 20,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: palette.surfaceVariant,
                  border: Border.all(color: palette.border),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Image.file(
                  File(path),
                  fit: BoxFit.cover,
                  // Bounded decode: these are full-resolution captures, and a
                  // 72px thumbnail must never pull one in at source size.
                  cacheWidth: context.decodeWidthFor(_size),
                  errorBuilder: (_, _, _) => Icon(
                    Icons.broken_image_rounded,
                    color: palette.textFaint,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Text(
              '${index + 1}',
              textAlign: TextAlign.center,
              style: AppText.caption.copyWith(
                color: palette.textFaint,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Positioned(
            top: -6,
            right: -6,
            child: GestureDetector(
              onTap: onRemove,
              behavior: HitTestBehavior.opaque,
              child: Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: palette.surface,
                  shape: BoxShape.circle,
                  border: Border.all(color: palette.border),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.12),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.close_rounded,
                  size: 14,
                  color: AppColors.critical,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AddPageTile extends StatelessWidget {
  const _AddPageTile({required this.busy, required this.onTap});

  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return SizedBox(
      width: 72,
      height: 96,
      child: GestureDetector(
        onTap: busy ? null : onTap,
        behavior: HitTestBehavior.opaque,
        child: Column(
          children: [
            Expanded(
              child: DottedAddSurface(
                busy: busy,
                color: AppColors.primaryGreen,
                background: AppColors.primaryGreen.withValues(alpha: 0.06),
              ),
            ),
            const SizedBox(height: 2),
            Text(
              l10n.t('addPage'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: AppText.caption.copyWith(
                color: AppColors.primaryGreen,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The "add another" target: a tinted, dashed square that reads as an empty
/// slot waiting to be filled rather than as a button that happens to sit in a
/// row of thumbnails.
class DottedAddSurface extends StatelessWidget {
  const DottedAddSurface({
    super.key,
    required this.busy,
    required this.color,
    required this.background,
  });

  final bool busy;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Center(
        child: busy
            ? const InoLoader(size: 18)
            : Icon(Icons.add_rounded, color: color, size: 22),
      ),
    );
  }
}
