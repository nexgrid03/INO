import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../../models/scan_confirm_draft.dart';
import '../../models/scan_models.dart';
import '../../repositories/document_repository.dart'
    show StorageQuotaExceededException;
import '../../services/scan_pdf_service.dart';
import '../../services/scan_save_service.dart';
import '../../services/storage_stats_service.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../../widgets/common/ino_loader.dart';
import '../../widgets/common/save_consent_sheet.dart';
import '../../widgets/wallet/wallet_grid.dart' show localizedWalletName;
import '../documents/document_upload_success_screen.dart';
import '../shell/shell_controller.dart';
import 'ocr_processing_screen.dart';
import 'ocr_result_screen.dart';
import 'scan_review_screen.dart';
import 'scan_wallet_screen.dart';
import 'scanner_screen.dart';

/// The outcome handed back to callers that invoke [ScanFlowScreen] directly.
class ScanFlowResult {
  const ScanFlowResult({this.imagePath, this.pages, this.ocr, this.wallet});

  /// Local path of the captured/imported file, so the caller can upload the
  /// actual file (null when the flow produced no file). A multi-page scan
  /// yields a single assembled PDF here; a single page yields the JPEG.
  final String? imagePath;

  /// The raw page image paths for multi-page captures.
  final List<String>? pages;

  /// The confirmed OCR extraction (null when OCR produced nothing usable).
  final OcrResult? ocr;

  /// The wallet the user picked in the "Choose Wallet" step.
  final String? wallet;
}

// NOTE: _Stage.crop is handled as a pushed route, not a top-level stage,
// so it does not appear in this enum.
enum _Stage { scanner, review, processing, result, wallet }

/// Orchestrates the Scan flow: capture → review → OCR → Choose Wallet →
/// wallet-specific Confirm Details → direct save (consent, upload/PDF,
/// wallet-specific record, biometric protection, expiry reminder, success).
class ScanFlowScreen extends StatefulWidget {
  const ScanFlowScreen({super.key, this.initialWallet});

  /// The wallet this scan is already destined for (set when launched from a
  /// wallet's detail screen). When null the flow shows the wallet-choice step.
  final String? initialWallet;

  @override
  State<ScanFlowScreen> createState() => _ScanFlowScreenState();
}

class _ScanFlowScreenState extends State<ScanFlowScreen> {
  late _Stage _stage;
  String? _capturePath;
  List<String>? _pages;
  OcrResult? _ocr;
  String? _selectedWallet;

  // Shared values preserved when the user switches wallets.
  String? _sharedName;
  List<String>? _sharedTags;
  String? _sharedNotes;

  // Temp files created strictly within this scan session; cleaned up on
  // abandoned scan or after a successful Card save (never on wallet switch or
  // failed save retry).
  final Set<String> _sessionTempPaths = {};

  bool _building = false; // assembling multi-page PDF on legacy path
  bool _saving = false; // direct save in flight from Confirm Details
  bool _consenting = false; // double-tap guard around consent sheet
  bool _savedSuccessfully = false;

  bool get _isMulti => (_pages?.length ?? 0) > 1;

  @override
  void initState() {
    super.initState();
    _selectedWallet = widget.initialWallet;
    _stage = _Stage.scanner;
  }

  @override
  void dispose() {
    if (!_savedSuccessfully && _sessionTempPaths.isNotEmpty) {
      unawaited(ScanSessionCleanup.cleanup(List<String>.from(_sessionTempPaths)));
    }
    super.dispose();
  }

  void _trackPath(String? path) {
    final p = path?.trim();
    if (p != null && p.isNotEmpty) {
      _sessionTempPaths.add(p);
    }
  }

  void _trackPaths(Iterable<String>? paths) {
    if (paths == null) return;
    for (final p in paths) {
      _trackPath(p);
    }
  }

  void _go(_Stage stage) => setState(() => _stage = stage);

  void _exit(ScanFlowResult? result) => Navigator.of(context).pop(result);

  /// Retake / review-back: return to the in-app camera.
  void _recapture() {
    _pages = null;
    _capturePath = null;
    _go(_Stage.scanner);
  }

  /// Maps the system back gesture to the previous stage (instead of exiting).
  void _back() {
    if (_saving) return;
    switch (_stage) {
      case _Stage.scanner:
        _exit(null);
      case _Stage.review:
        _recapture();
      case _Stage.processing:
        _go(_Stage.review);
      case _Stage.wallet:
        _go(_Stage.review);
      case _Stage.result:
        if (widget.initialWallet != null) {
          _go(_Stage.review);
        } else {
          _go(_Stage.wallet);
        }
    }
  }

  /// A minimal, low-confidence result so the user can still file the document
  /// manually when OCR fails or the document is unsupported.
  OcrResult get _manualFallback => const OcrResult(
        documentName: '',
        detectedType: 'Document',
        suggestedWallet: 'Document Wallet',
        category: 'Other',
        confidence: DetectionConfidence.low,
      );

  /// Legacy continue handler (used only if Confirm Details is invoked without
  /// direct save).
  void _detailsConfirmed(OcrResult confirmed) {
    _ocr = confirmed;
    unawaited(_finish(confirmed, wallet: confirmed.suggestedWallet));
  }

  /// The user picked a wallet: update destination without discarding scanned
  /// pages, temp files, or shared values (name, tags, notes).
  void _walletChosen(String wallet) {
    final confirmed = (_ocr ?? _manualFallback).copyWith(
      suggestedWallet: wallet,
    );
    setState(() {
      _selectedWallet = wallet;
      _ocr = confirmed;
    });
    _go(_Stage.result);
  }

  String _consentWhatFor(AppLocalizations l10n, ScanConfirmDraft draft) {
    if (draft.isCard) return l10n.t('thisCard');
    switch (draft.walletKind) {
      case ScanWalletKind.property:
        return l10n.t('thisProperty');
      case ScanWalletKind.investment:
        return l10n.t('thisInvestment');
      default:
        return l10n.t('thisDocument');
    }
  }

  Future<void> _saveDraft(ScanConfirmDraft draft) async {
    if (_saving || _consenting) return;
    final l10n = AppLocalizations.of(context);

    _consenting = true;
    final bool agreed;
    try {
      agreed = await showDataConsentSheet(
        context,
        what: _consentWhatFor(l10n, draft),
      );
    } finally {
      _consenting = false;
    }
    if (!agreed || !mounted) return;

    setState(() => _saving = true);
    try {
      final outcome = await ScanSaveService.instance.save(
        draft: draft,
        imagePath: _capturePath,
        pages: _pages,
        sessionTempPaths: _sessionTempPaths,
      );
      if (!mounted) return;
      _savedSuccessfully = true;

      final walletLabel = localizedWalletName(l10n, outcome.walletName);
      await Navigator.of(context).pushReplacement(
        PageRouteBuilder(
          pageBuilder: (_, _, _) => DocumentUploadSuccessScreen(
            documentName: outcome.displayName,
            walletLabel: walletLabel,
            encrypted: outcome.encrypted,
          ),
          transitionsBuilder: (_, animation, _, child) =>
              FadeTransition(opacity: animation, child: child),
          transitionDuration: const Duration(milliseconds: 320),
        ),
      );
    } on StorageQuotaExceededException {
      if (!mounted) return;
      setState(() => _saving = false);
      final usage = await StorageStatsService.instance.load();
      if (mounted) await _showStorageFullDialog(usage);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            l10n.t('saveFailedDetail').replaceAll('{e}', '$e'),
          ),
          behavior: SnackBarBehavior.floating,
          backgroundColor: AppColors.critical,
        ),
      );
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
                  Icon(
                    Icons.storage_rounded,
                    size: 18,
                    color: palette.textSecondary,
                  ),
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

  /// Final continue: multi-page scans are assembled into ONE PDF (falling back
  /// to the first page's JPEG if assembly fails); single pages pass through.
  Future<void> _finish(OcrResult confirmed, {String? wallet}) async {
    if (_building) return;
    var filePath = _capturePath;
    if (_isMulti &&
        (filePath == null || !filePath.toLowerCase().endsWith('.pdf'))) {
      setState(() => _building = true);
      try {
        filePath = await ScanPdfService.instance.buildPdf(_pages!);
        _trackPath(filePath);
      } catch (e) {
        developer.log(
          'PDF assembly failed, saving first page: $e',
          name: 'scan',
        );
        filePath = _pages!.first;
      }
      if (!mounted) return;
      setState(() => _building = false);
    }
    _savedSuccessfully = true;
    _exit(
      ScanFlowResult(
        imagePath: filePath,
        pages: _pages,
        ocr: confirmed,
        wallet: wallet,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _stage == _Stage.scanner,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _back();
      },
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 280),
        child: KeyedSubtree(
          key: ValueKey(_building ? 'building' : _stage),
          child: _building ? const _BuildingPdf() : _buildStage(),
        ),
      ),
    );
  }

  Widget _buildStage() {
    switch (_stage) {
      case _Stage.scanner:
        return ScannerScreen(
          onClose: () => _exit(null),
          onCaptured: (path) {
            _trackPath(path);
            setState(() {
              _capturePath = path;
              _pages = [path];
              _stage = _Stage.processing;
            });
          },
          onCompleted: (pdfPath, pages) {
            _trackPath(pdfPath);
            _trackPaths(pages);
            setState(() {
              _capturePath = pdfPath;
              _pages = pages;
              _stage = _Stage.processing;
            });
          },
        );
      case _Stage.review:
        return ScanReviewScreen(
          imagePath: _capturePath,
          pages: _pages,
          onClose: _recapture,
          onRetake: _recapture,
          onAddPage: () async {
            if (!mounted) return;
            final isAndroid =
                !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
            String? newPage;
            List<String>? newPages;
            await Navigator.of(context).push(
              MaterialPageRoute(
                builder: (ctx) => ScannerScreen(
                  onClose: () {
                    if (ctx.mounted && Navigator.of(ctx).canPop()) {
                      Navigator.of(ctx).pop();
                    }
                  },
                  onCaptured: (captured) {
                    newPage = captured;
                    if (ctx.mounted && Navigator.of(ctx).canPop()) {
                      Navigator.of(ctx).pop();
                    }
                  },
                  onCompleted: (pdf, pages) {
                    if (isAndroid && pages.isNotEmpty) {
                      newPages = List<String>.from(pages);
                    } else {
                      newPage = pages.isNotEmpty ? pages.last : pdf;
                    }
                    if (ctx.mounted && Navigator.of(ctx).canPop()) {
                      Navigator.of(ctx).pop();
                    }
                  },
                ),
              ),
            );
            if (isAndroid &&
                newPages != null &&
                newPages!.isNotEmpty &&
                mounted) {
              _trackPaths(newPages);
              setState(() {
                _pages = [...?_pages, ...newPages!];
                _capturePath = newPages!.last;
              });
            } else if (newPage != null && mounted) {
              _trackPath(newPage);
              setState(() {
                _pages = [...?_pages, newPage!];
                _capturePath = newPage;
              });
            }
          },
          onContinue: (editedPath) {
            // Use the edited image (crop / rotate / copy mode) for OCR + save.
            if (editedPath != null) {
              _trackPath(editedPath);
              _capturePath = editedPath;
              _pages = [editedPath];
            }
            _go(_Stage.processing);
          },
          onContinueAll: (processedPages) {
            // Copy mode applied to every page; OCR reads the first page.
            _trackPaths(processedPages);
            _pages = processedPages;
            _capturePath = processedPages.first;
            _go(_Stage.processing);
          },
        );
      case _Stage.processing:
        // OCR analyzes the first image page (never the assembled PDF)
        final ocrImage = (_pages != null && _pages!.isNotEmpty)
            ? _pages!.first
            : _capturePath;
        return OcrProcessingScreen(
          imagePath: ocrImage,
          assumeClean: true, // manual crop; already cropped & rectified by editor
          onResult: (result) {
            _ocr = result;
            if (widget.initialWallet != null) {
              _selectedWallet = widget.initialWallet;
              _go(_Stage.result);
            } else {
              _go(_Stage.wallet);
            }
          },
          // OCR couldn't read it → fall back to manual entry (never a dead end).
          onFailed: () {
            _ocr = _manualFallback;
            if (widget.initialWallet != null) {
              _selectedWallet = widget.initialWallet;
              _go(_Stage.result);
            } else {
              _go(_Stage.wallet);
            }
          },
        );
      case _Stage.result:
        final effectiveWallet = _selectedWallet ??
            widget.initialWallet ??
            (_ocr ?? _manualFallback).suggestedWallet;
        return OcrResultScreen(
          result: _ocr ?? _manualFallback,
          destinationWallet: effectiveWallet,
          saving: _saving,
          initialSharedName: _sharedName,
          initialSharedTags: _sharedTags,
          initialSharedNotes: _sharedNotes,
          onSharedValuesChanged: (name, tags, notes) {
            _sharedName = name;
            _sharedTags = tags;
            _sharedNotes = notes;
          },
          onChangeWallet: () => _go(_Stage.wallet),
          onClose: () => widget.initialWallet != null
              ? _go(_Stage.review)
              : _go(_Stage.wallet),
          onRetake: _recapture,
          onContinue: _detailsConfirmed,
          onSaveDraft: _saveDraft,
        );
      case _Stage.wallet:
        return ScanWalletScreen(
          suggestedWallet:
              _selectedWallet ?? (_ocr ?? _manualFallback).suggestedWallet,
          onBack: () => _go(_Stage.review),
          onSelected: _walletChosen,
        );
    }
  }
}

/// Full-screen "assembling your PDF" state for multi-page saves.
class _BuildingPdf extends StatelessWidget {
  const _BuildingPdf();

  @override
  Widget build(BuildContext context) {
    final chrome = AppPalette.dark;
    return Scaffold(
      backgroundColor: chrome.bg,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            InoLoader(color: AppColors.primaryGreen),
            const SizedBox(height: 16),
            Text(
              'Preparing PDF…',
              style: AppText.subtitle.copyWith(color: chrome.textPrimary),
            ),
          ],
        ),
      ),
    );
  }
}

/// Launches the Scan flow. Saving happens directly from Confirm Details
/// (wallet-specific fields, consent, upload/PDF, biometric protection, expiry
/// reminders, and upload success screen).
Future<void> launchScanFlow(
  BuildContext context, {
  String? initialWallet,
}) async {
  await Navigator.of(context).push<ScanFlowResult>(
    PageRouteBuilder<ScanFlowResult>(
      transitionDuration: const Duration(milliseconds: 350),
      reverseTransitionDuration: const Duration(milliseconds: 280),
      pageBuilder: (_, _, _) => ScanFlowScreen(initialWallet: initialWallet),
      transitionsBuilder: (_, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 1),
            end: Offset.zero,
          ).animate(curved),
          child: child,
        );
      },
    ),
  );
}
