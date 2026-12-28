import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:share_plus/share_plus.dart';

import '../../utils/share_origin.dart';
import '../../utils/identifier_masker.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show StorageException, AuthException;

import '../../core/perf/image_decode.dart';
import '../../data/wallet_detail_repository.dart';
import '../../data/wallet_repository.dart' show SupabaseWalletRepository;
import '../../l10n/app_localizations.dart';
import '../../models/wallet_detail_models.dart';
import '../../repositories/document_repository.dart';
import '../../services/auth_service.dart';
import '../../services/document_file_service.dart';
import '../../services/document_pdf_service.dart';
import '../../services/document_protection_store.dart';
import '../../services/ios_pdf_viewer_service.dart';
import '../../services/offline_document_store.dart';
import '../../services/screen_security_service.dart';
import '../../services/secure_clipboard.dart';
import '../../services/vault_guard.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../../widgets/common/ino_buttons.dart';
import '../../widgets/common/shiny_icon.dart';
import '../../widgets/dashboard/fade_slide_in.dart';
import '../../widgets/divine_glass/divine_glass.dart';
import '../../widgets/wallet/wallet_grid.dart' show localizedWalletName;
import '../../widgets/wallet_detail/document_card.dart' show documentCardAccent;
import '../../widgets/wallet_detail/share_to_vault_sheet.dart';
import '../../widgets/common/ino_loader.dart';

/// What changed while viewing a document, returned to the wallet list on pop.
class DocumentViewerResult {
  const DocumentViewerResult({this.updated, this.removed = false});

  /// The document with its latest fields (favorite / name / status).
  final DocumentRecord? updated;

  /// True if the document left this wallet (deleted or moved).
  final bool removed;
}

enum _FileKind { image, pdf, text, other }

/// Every distinct failure mode when resolving a document's file - each mapped to
/// its own icon/title/message so the user (and the logs) know exactly what went
/// wrong, instead of a blanket "network" error.
enum _LoadError {
  none,
  invalidPath,
  missing,
  bucketMissing,
  permission,
  signedUrlFailed,
  network,
  timeout,
  authExpired,
  plugin,
  unknown,
}

/// A production document viewer.
///
/// Resolves the *real* stored file from Supabase Storage. Images load via a
/// **signed URL** (`createSignedUrl`) + `Image.network` - the correct path for a
/// private bucket, with no dependency on local file plugins - and the URL is
/// auto-regenerated once if it fails/expires. PDFs / office files are cached
/// locally and opened with the system app. Every step is logged (under the
/// `viewer` log name) and, in debug builds, the exact exception is shown on the
/// error screen so failures are diagnosable rather than generic.
///
/// Security: only ever pushed *after* biometric unlock for protected documents,
/// and the file is fetched in [initState] - never before authentication.
class DocumentViewerScreen extends StatefulWidget {
  const DocumentViewerScreen({
    super.key,
    required this.record,
    required this.walletName,
    required this.accent,
    this.protected = false,
  });

  final DocumentRecord record;
  final String walletName;
  final List<Color> accent;
  final bool protected;

  @override
  State<DocumentViewerScreen> createState() => _DocumentViewerScreenState();
}

class _DocumentViewerScreenState extends State<DocumentViewerScreen> {
  final TransformationController _tc = TransformationController();
  TapDownDetails? _doubleTapDetails;

  late DocumentRecord _record = widget.record;
  late bool _protected = widget.protected;

  bool _loading = true;
  _LoadError _error = _LoadError.none;
  String? _debugDetail; // exact exception, shown in debug builds

  _FileKind _kind = _FileKind.other;
  String? _storagePath; // the normalised path actually used against Storage
  String? _imageUrl; // signed URL for images
  int _imageAttempt = 0; // auto-regen counter
  File? _file; // local cache (non-images + share/download)
  int _fileSize = 0;
  String? _textContent;
  int _rotation = 0;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    ScreenSecurityService.instance.enable();
    // Hydrate the offline library so the save-offline button shows the right
    // state on first paint (a purely local read - no network).
    OfflineDocumentStore.instance.ensureLoaded();
    _resolve();
  }

  @override
  void dispose() {
    ScreenSecurityService.instance.disable();
    _tc.dispose();
    unawaited(OfflineDocumentStore.instance.clearDecryptedFiles());
    super.dispose();
  }

  bool get _isImageView =>
      _kind == _FileKind.image &&
      (_imageUrl != null || _file != null) &&
      _error == _LoadError.none;

  // ---- File resolution ------------------------------------------------------

  static _FileKind _kindOf(String path) {
    final ext = DocumentFileService.extensionOf(path);
    // Formats Flutter's image codec can render inline.
    if (const ['jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp'].contains(ext)) {
      return _FileKind.image;
    }
    if (ext == 'pdf') return _FileKind.pdf;
    if (const ['txt', 'md', 'csv', 'json', 'log', 'xml'].contains(ext)) {
      return _FileKind.text;
    }
    // HEIC/HEIF etc. - real images Flutter can't decode inline → open with the
    // device's photo viewer instead of silently failing in Image.network.
    return _FileKind.other;
  }

  Future<void> _resolve() async {
    final rawPath = _record.filePath;
    final uid = AuthService.instance.currentUser?.id;

    // Step 1–2: the record we read from the DB, and its stored file_path.
    developer.log(
      '── OPEN DOCUMENT ──\n'
      'documentId = ${_record.id}\n'
      'fileName   = ${_record.name}\n'
      'file_path  = $rawPath   (from DB)\n'
      'bucket     = documents\n'
      'authUserId = $uid',
      name: 'viewer',
    );

    // Fast-path 1: Check if rawPath is already a local on-device file (e.g. freshly uploaded or cached)
    if (rawPath != null && rawPath.trim().isNotEmpty) {
      final localFile = File(rawPath.trim());
      if (localFile.existsSync() && localFile.lengthSync() > 0) {
        final kind = _kindOf(rawPath);
        final size = localFile.lengthSync();
        final text =
            kind == _FileKind.text ? await localFile.readAsString() : null;
        if (!mounted) return;
        setState(() {
          _kind = kind;
          _file = localFile;
          _fileSize = size;
          _textContent = text;
          _loading = false;
          _error = _LoadError.none;
        });
        return;
      }
    }

    // Fast-path 2: Check if offline store has a decrypted file
    try {
      final offlineDoc = OfflineDocumentStore.instance.byId(_record.id);
      if (offlineDoc != null) {
        final offlineDecrypted =
            await OfflineDocumentStore.instance.getDecryptedFile(offlineDoc);
        if (offlineDecrypted != null &&
            offlineDecrypted.existsSync() &&
            offlineDecrypted.lengthSync() > 0) {
          final kind = _kindOf(offlineDecrypted.path);
          final size = offlineDecrypted.lengthSync();
          final text = kind == _FileKind.text
              ? await offlineDecrypted.readAsString()
              : null;
          if (!mounted) return;
          setState(() {
            _kind = kind;
            _file = offlineDecrypted;
            _fileSize = size;
            _textContent = text;
            _loading = false;
            _error = _LoadError.none;
          });
          return;
        }
      }
    } catch (_) {}

    if (rawPath == null || rawPath.trim().isEmpty) {
      _fail(
        _LoadError.invalidPath,
        'file_path is null/empty for document ${_record.id}. The upload row was '
        'saved without a storage path.',
      );
      return;
    }

    // Step 3–4: normalise to the EXACT storage object path, repairing a bare
    // filename (missing "<uid>/" folder), a leading slash, or a stray bucket
    // prefix - the exact "wrong file_path" cases.
    final storagePath = _normalizeStoragePath(rawPath, uid);
    final folder = storagePath.contains('/') ? storagePath.split('/').first : '(none)';
    developer.log(
      'storagePath = $storagePath   (used for createSignedUrl)\n'
      'pathFolder  = $folder\n'
      'includesFolder = ${storagePath.contains('/')}\n'
      'folderMatchesUser = ${folder == uid}',
      name: 'viewer',
    );
    if (storagePath != rawPath && !rawPath.contains(':\\') && !rawPath.startsWith('/data/')) {
      developer.log(
        'file_path REPAIRED: "$rawPath" -> "$storagePath" - migrating the row.',
        name: 'viewer',
      );
      // Step 7: auto-migrate the incorrect record so it's permanently fixed.
      unawaited(_persistPathFix(storagePath));
    }

    setState(() {
      _storagePath = storagePath;
      _loading = true;
      _error = _LoadError.none;
      _debugDetail = null;
      _imageUrl = null;
      _imageAttempt = 0;
    });

    final kind = _kindOf(storagePath);
    try {
      if (kind == _FileKind.image) {
        // Private bucket → createSignedUrl with the EXACT stored path.
        final url =
            await _retry(() => DocumentRepository.instance.signedUrl(storagePath));
        developer.log('signedUrl = $url', name: 'viewer');
        // Step 6: log the real HTTP status of that URL (debug only).
        if (kDebugMode) unawaited(_probeUrl(url));
        if (!mounted) return;
        setState(() {
          _kind = kind;
          _imageUrl = url;
          _loading = false;
        });
        // Best-effort: cache bytes for size/offline/share, without blocking (or
        // breaking) the image display.
        unawaited(_warmLocalFile(storagePath));
      } else {
        final file = await _retry(
            () => DocumentFileService.instance.ensureLocal(storagePath));
        final size = await file.length();
        final text = kind == _FileKind.text ? await file.readAsString() : null;
        developer.log('cached file ready (${size}B) for $storagePath',
            name: 'viewer');
        if (!mounted) return;
        setState(() {
          _kind = kind;
          _file = file;
          _fileSize = size;
          _textContent = text;
          _loading = false;
        });
      }
    } catch (e, st) {
      // Step 5/7/8: the EXACT Supabase Storage exception.
      developer.log('DOCUMENT LOAD FAILED for $storagePath: $e',
          name: 'viewer', error: e, stackTrace: st);
      _fail(_classify(e), e.toString());
    }
  }

  /// Repairs a stored `file_path` to the exact Storage object path:
  ///   • strips a leading "/",
  ///   • strips a stray "documents/" bucket prefix,
  ///   • prepends `<uid>/` when the value is a bare filename (no folder).
  /// Full, correct paths (already `<uid>/<file>`) pass through untouched.
  String _normalizeStoragePath(String path, String? uid) {
    var p = path.trim();
    if (p.startsWith('file://')) p = p.substring('file://'.length);
    if (p.contains(':\\') || p.contains(':/') || p.startsWith('/data/')) {
      return p;
    }
    if (p.startsWith('/')) p = p.substring(1);
    if (p.startsWith('documents/')) p = p.substring('documents/'.length);
    if (!p.contains('/') && uid != null && uid.isNotEmpty) {
      p = '$uid/$p';
    }
    return p;
  }

  Future<void> _persistPathFix(String fixed) async {
    try {
      await DocumentRepository.instance.update(
          _record.id, {'file_path': fixed},
          wallet: widget.walletName);
      developer.log('migrated file_path for ${_record.id} -> $fixed',
          name: 'viewer');
    } catch (e) {
      developer.log('file_path migration failed (non-fatal): $e', name: 'viewer');
    }
  }

  /// Fetches the signed URL once to log its real HTTP status/content-type - the
  /// definitive "does the URL return 200?" check. Debug-only (avoids a second
  /// download in release).
  Future<void> _probeUrl(String url) async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      developer.log(
        'signed URL HTTP status = ${response.statusCode}  '
        'contentType = ${response.headers.contentType}',
        name: 'viewer',
      );
      await response.drain<void>();
    } catch (e) {
      developer.log('signed URL probe failed: $e', name: 'viewer');
    } finally {
      client?.close(force: true);
    }
  }

  /// Runs [action], retrying once automatically on failure (per the brief's
  /// "retry once before showing an error").
  Future<T> _retry<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (e) {
      developer.log('first attempt failed ($e) - retrying once', name: 'viewer');
      return await action();
    }
  }

  void _fail(_LoadError error, String detail) {
    if (!mounted) return;
    setState(() {
      _loading = false;
      _error = error;
      _debugDetail = detail;
    });
  }

  /// Downloads + caches the bytes in the background so File-based actions
  /// (share / download / size) work - failures here are non-fatal (the image is
  /// already showing via the signed URL).
  Future<void> _warmLocalFile(String path) async {
    try {
      final file = await DocumentFileService.instance.ensureLocal(path);
      final size = await file.length();
      if (!mounted) return;
      setState(() {
        _file = file;
        _fileSize = size;
      });
    } catch (e) {
      developer.log('background cache warm failed (non-fatal): $e', name: 'viewer');
    }
  }

  _LoadError _classify(Object e) {
    if (e is AuthException) return _LoadError.authExpired;
    if (e is MissingPluginException) return _LoadError.plugin;
    if (e is TimeoutException) return _LoadError.timeout;
    if (e is SocketException) return _LoadError.network;
    if (e is StorageException) {
      final msg = e.message.toLowerCase();
      final code = (e.statusCode ?? '').toString();
      if (code == '404' ||
          msg.contains('not found') ||
          msg.contains('does not exist') ||
          msg.contains('not_found')) {
        return _LoadError.missing;
      }
      if (code == '403' ||
          msg.contains('permission') ||
          msg.contains('denied') ||
          msg.contains('unauthor') ||
          msg.contains('row-level') ||
          msg.contains('violates') ||
          msg.contains('policy')) {
        return _LoadError.permission;
      }
      if (msg.contains('bucket not found') || msg.contains('bucket')) {
        return _LoadError.bucketMissing;
      }
      return _LoadError.signedUrlFailed;
    }
    final s = e.toString().toLowerCase();
    if (s.contains('failed host lookup') ||
        s.contains('socketexception') ||
        s.contains('connection')) {
      return _LoadError.network;
    }
    if (s.contains('timeout')) return _LoadError.timeout;
    if (s.contains('missingplugin') || s.contains('no implementation found')) {
      return _LoadError.plugin;
    }
    if (s.contains('not found') || s.contains('does not exist')) {
      return _LoadError.missing;
    }
    if (s.contains('permission') ||
        s.contains('denied') ||
        s.contains('row-level') ||
        s.contains('policy') ||
        s.contains('unauthor')) {
      return _LoadError.permission;
    }
    return _LoadError.unknown;
  }

  /// Auto-recovery: regenerate the signed URL once when the image fails to load
  /// (e.g. an expired URL).
  Future<void> _regenerateImageUrl(Object renderError) async {
    developer.log('image render failed ($renderError) - regenerating signed URL',
        name: 'viewer');
    final path = _storagePath ?? _record.filePath;
    if (path == null || !mounted) return;
    try {
      final url = await DocumentRepository.instance.signedUrl(path);
      if (!mounted) return;
      setState(() {
        _imageUrl = url;
        _imageAttempt += 1;
      });
    } catch (e) {
      _fail(_classify(e), e.toString());
    }
  }

  /// Ensures a local copy exists (for share / download / open), fetching on
  /// demand if the background warm hasn't finished.
  Future<File?> _localFile() async {
    if (_file != null && await _file!.exists()) return _file;
    final raw = _record.filePath;
    if (raw != null && raw.isNotEmpty) {
      final f = File(raw);
      if (await f.exists()) {
        if (mounted) setState(() => _file = f);
        return f;
      }
    }
    final path = _storagePath ?? _record.filePath;
    if (path == null) return null;
    try {
      final file = await DocumentFileService.instance.ensureLocal(path);
      if (mounted) setState(() => _file = file);
      return file;
    } catch (e) {
      developer.log('on-demand file fetch failed: $e', name: 'viewer');
      return null;
    }
  }

  // ---- Result plumbing ------------------------------------------------------

  void _popUpdated() =>
      Navigator.of(context).pop(DocumentViewerResult(updated: _record));

  void _popRemoved() =>
      Navigator.of(context).pop(const DocumentViewerResult(removed: true));

  void _snack(String message, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: error ? AppColors.critical : AppColors.primaryGreen,
          content: Text(message),
        ),
      );
  }

  // ---- Actions --------------------------------------------------------------

  void _toggleFavorite() {
    setState(() => _record = _record.copyWith(isFavorite: !_record.isFavorite));
    WalletDetailRepository.instance.updateRecord(widget.walletName, _record);
    HapticFeedback.selectionClick();
  }

  Future<void> _share() async {
    if (_busy) return;
    setState(() => _busy = true);
    final origin = shareOrigin(context);
    try {
      final file = await _localFile();
      final path = _record.filePath;
      if (file == null || path == null) {
        if (!mounted) return;
        _snack(AppLocalizations.of(context).t('nothingToShare'), error: true);
        return;
      }
      final named =
          await DocumentFileService.instance.namedCopy(file, _record.name, path);
      await Share.shareXFiles(
        [XFile(named.path)],
        subject: _record.name,
        sharePositionOrigin: origin,
      );
    } catch (_) {
      if (mounted) {
        _snack(AppLocalizations.of(context).t('couldNotShareDocument'),
            error: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sharePdf() async {
    if (_busy) return;
    setState(() => _busy = true);
    final l10n = AppLocalizations.of(context);
    final origin = shareOrigin(context);
    try {
      final ok = await DocumentPdfService.instance.shareDocumentAsPdf(
        _record,
        sharePositionOrigin: origin,
      );
      if (!ok && mounted) {
        _snack(l10n.t('couldNotShareDocument'), error: true);
      }
    } catch (_) {
      if (mounted) {
        _snack(l10n.t('couldNotShareDocument'), error: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Saves (or removes) this document's durable offline copy.
  ///
  /// Saving reuses the file already displayed in the viewer, so with a warm
  /// cache it is instant and needs no network at all.
  Future<void> _toggleOffline() async {
    final store = OfflineDocumentStore.instance;
    if (store.isSaved(_record.id)) {
      await store.remove(_record.id);
      if (!mounted) return;
      setState(() {});
      _snack(AppLocalizations.of(context).t('removedFromOffline'));
      return;
    }
    final path = _storagePath ?? _record.filePath;
    if (path == null) {
      _snack(AppLocalizations.of(context).t('noFileToSave'), error: true);
      return;
    }
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final file = await _localFile();
      final saved = await store.save(
        docId: _record.id,
        name: _record.name,
        wallet: widget.walletName,
        category: _record.category,
        objectPath: path,
        sourceFile: file,
      );
      if (!mounted) return;
      setState(() {});
      if (saved != null) {
        _snack(AppLocalizations.of(context).t('savedOfflineToast'));
      } else {
        _snack(AppLocalizations.of(context).t('couldNotSaveDocOffline'),
            error: true);
      }
    } catch (e) {
      if (!mounted) return;
      _snack(
        'Offline save failed: ${e.toString().replaceAll("Exception: ", "").replaceAll("StateError: ", "")}',
        error: true,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Shares this document into a Family Vault.
  ///
  /// Only the storage object path is registered - the file is not copied, so
  /// withdrawing it (or removing a member) revokes access rather than leaving
  /// duplicates scattered across other accounts.
  Future<void> _shareToFamilyVault() async {
    final path = _storagePath ?? _record.filePath;
    if (path == null) {
      _snack(AppLocalizations.of(context).t('noFileToShare'), error: true);
      return;
    }
    final shared = await showShareToVaultSheet(
      context,
      objectPath: path,
      documentName: _record.name,
      category: _record.category,
      sourceTable: widget.walletName,
      sourceId: _record.id,
    );
    if (!mounted || !shared) return;
    _snack(AppLocalizations.of(context).t('sharedToFamilyVault'));
  }

  Future<void> _download() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final file = await _localFile();
      final path = _record.filePath;
      if (file == null || path == null) {
        if (!mounted) return;
        _snack(AppLocalizations.of(context).t('nothingToDownload'),
            error: true);
        return;
      }
      final named =
          await DocumentFileService.instance.namedCopy(file, _record.name, path);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            backgroundColor: AppColors.primaryGreen,
            content: Text(AppLocalizations.of(context).t('savedCopyToApp')),
            action: SnackBarAction(
              label: AppLocalizations.of(context).t('open'),
              textColor: Colors.white,
              onPressed: () {
                if (IosPdfViewerService.isSupportedPlatform &&
                    _kind == _FileKind.pdf) {
                  _openPdfOnIos();
                } else {
                  OpenFilex.open(named.path);
                }
              },
            ),
          ),
        );
    } catch (_) {
      _snack(AppLocalizations.of(context).t('downloadFailed'), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openExternally() async {
    final l10n = AppLocalizations.of(context);
    // iOS PDFs use the native PDFKit viewer (with clean .pdf cache file,
    // validation, single re-download on corruption, and app-switcher privacy
    // cover). Android and all non-PDF files keep the existing OpenFilex path.
    if (IosPdfViewerService.isSupportedPlatform && _kind == _FileKind.pdf) {
      await _openPdfOnIos();
      return;
    }
    final file = await _localFile();
    if (file == null) {
      if (mounted) _snack(l10n.t('couldNotLoadFile'), error: true);
      return;
    }
    final result = await OpenFilex.open(file.path);
    if (result.type != ResultType.done && mounted) {
      _snack(l10n.t('noAppToOpen'), error: true);
    }
  }

  Future<void> _openPdfOnIos() async {
    final l10n = AppLocalizations.of(context);
    final remotePath = _storagePath ?? _record.filePath;
    final canRedownload = remotePath != null &&
        remotePath.trim().isNotEmpty &&
        !File(remotePath).existsSync();

    var file = await _localFile();
    var redownloaded = false;

    Future<File?> redownloadOnce() async {
      if (redownloaded || !canRedownload) return null;
      redownloaded = true;
      try {
        final fresh = await DocumentFileService.instance.ensureLocal(
          remotePath,
          forceRefresh: true,
        );
        final size = await fresh.length();
        if (mounted) {
          setState(() {
            _file = fresh;
            _fileSize = size;
          });
        }
        return fresh;
      } catch (e) {
        developer.log('iOS PDF re-download failed: $e', name: 'viewer');
        return null;
      }
    }

    if (file == null || !await DocumentFileService.isValidPdfFile(file)) {
      if (file != null) {
        await DocumentFileService.instance.deleteIfCached(file);
      }
      file = await redownloadOnce();
    }

    if (file == null || !await DocumentFileService.isValidPdfFile(file)) {
      if (file != null) {
        await DocumentFileService.instance.deleteIfCached(file);
      }
      if (mounted) {
        _snack(
          'Unable to open PDF. The file is damaged or not a valid PDF.',
          error: true,
        );
      }
      return;
    }

    var previewFile = await DocumentFileService.instance.ensureIosPdfPreviewFile(
      file,
      displayName: _record.name,
    );
    var outcome = await IosPdfViewerService.instance.openPdf(
      filePath: previewFile.path,
      title: _record.name,
    );

    if (outcome == IosPdfOpenResult.invalidPdf &&
        !redownloaded &&
        canRedownload) {
      await DocumentFileService.instance.deleteIfCached(file);
      await DocumentFileService.instance.deleteIfCached(previewFile);
      final fresh = await redownloadOnce();
      if (fresh != null && await DocumentFileService.isValidPdfFile(fresh)) {
        previewFile = await DocumentFileService.instance.ensureIosPdfPreviewFile(
          fresh,
          displayName: _record.name,
        );
        outcome = await IosPdfViewerService.instance.openPdf(
          filePath: previewFile.path,
          title: _record.name,
        );
      }
    }

    if (!mounted) return;
    switch (outcome) {
      case IosPdfOpenResult.opened:
        return;
      case IosPdfOpenResult.invalidPdf:
        await DocumentFileService.instance.deleteIfCached(file);
        await DocumentFileService.instance.deleteIfCached(previewFile);
        if (!mounted) return;
        _snack(
          'Unable to open PDF. The file is damaged or not a valid PDF.',
          error: true,
        );
      case IosPdfOpenResult.unavailable:
        final result = await OpenFilex.open(
          previewFile.path,
          type: 'application/pdf',
          uti: 'com.adobe.pdf',
        );
        if (result.type != ResultType.done && mounted) {
          _snack(l10n.t('noAppToOpen'), error: true);
        }
      case IosPdfOpenResult.fileNotFound:
      case IosPdfOpenResult.error:
        _snack(l10n.t('couldNotLoadFile'), error: true);
    }
  }

  Future<void> _rename() async {
    final controller = TextEditingController(text: _record.name);
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final newName = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: palette.surface,
        title: Text(l10n.t('renameDocument')),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: InputDecoration(hintText: l10n.t('renameHint')),
          onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: Text(l10n.t('save')),
          ),
        ],
      ),
    );
    if (newName == null || newName.isEmpty || newName == _record.name) return;
    setState(() => _record = _record.copyWith(name: newName));
    try {
      await DocumentRepository.instance
          .rename(_record.id, newName, wallet: widget.walletName);
      WalletDetailRepository.instance.updateRecord(widget.walletName, _record);
      if (!mounted) return;
      _snack(AppLocalizations.of(context)
          .t('renamedTo')
          .replaceAll('{name}', newName));
    } catch (_) {
      if (!mounted) return;
      _snack(AppLocalizations.of(context).t('renameFailed'), error: true);
    }
  }

  Future<void> _move() async {
    // Built-ins + the user's own wallets, so a document can be moved into a
    // wallet they created in the hub. Password Vault is excluded - it no
    // longer stores documents.
    final wallets = SupabaseWalletRepository.documentWallets;
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final target = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.large)),
      ),
      builder: (context) => SafeArea(
        // The list grows with every wallet the user adds - scroll rather than
        // overflow once it outgrows the sheet.
        child: SingleChildScrollView(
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
              Text(l10n.t('moveToWallet'),
                  style: AppText.title.copyWith(color: palette.textPrimary)),
              const SizedBox(height: AppSpacing.xs),
              for (final w in wallets.where((w) => w.name != widget.walletName))
                ListTile(
                  leading: Icon(w.icon, color: AppColors.primaryGreen),
                  title: Text(localizedWalletName(l10n, w.name),
                      style: TextStyle(color: palette.textPrimary)),
                  onTap: () => Navigator.of(context).pop(w.name),
                ),
              const SizedBox(height: AppSpacing.sm),
            ],
          ),
        ),
      ),
    );
    if (target == null) return;
    try {
      await DocumentRepository.instance
          .move(_record.id, fromWallet: widget.walletName, toWallet: target);
      WalletDetailRepository.instance
          .deleteRecordLocal(widget.walletName, _record.id);
      if (!mounted) return;
      _snack(AppLocalizations.of(context)
          .t('movedToWallet')
          .replaceAll('{wallet}',
              localizedWalletName(AppLocalizations.of(context), target)));
      if (mounted) _popRemoved();
    } catch (_) {
      if (!mounted) return;
      _snack(AppLocalizations.of(context).t('moveFailed'), error: true);
    }
  }

  Future<void> _archive() async {
    setState(() => _record = _record.copyWith(status: DocumentStatus.archived));
    WalletDetailRepository.instance.updateRecord(widget.walletName, _record);
    _snack(AppLocalizations.of(context)
        .t('archivedName')
        .replaceAll('{name}', _record.name));
  }

  Future<void> _delete() async {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: palette.surface,
        title: Text(l10n.t('deleteDocumentTitle')),
        content: Text(
          l10n.t('deleteDocBodyName').replaceAll('{name}', _record.name),
          style: TextStyle(color: palette.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.t('delete'),
                style: const TextStyle(color: AppColors.critical)),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    WalletDetailRepository.instance.deleteRecord(widget.walletName, _record.id);
    // A deleted document must not linger in the offline library.
    await OfflineDocumentStore.instance.handleDocumentDeleted(_record.id);
    if (mounted) _popRemoved();
  }

  Future<void> _removeProtection() async {
    final ok = await VaultGuard.instance.ensureUnlocked(
      context,
      reason: AppLocalizations.of(context).t('authRemoveProtectionReason'),
      title: AppLocalizations.of(context).t('verifyIdentity'),
    );
    if (!ok || !mounted) return;
    await DocumentProtectionStore.instance.setProtected(_record.id, false);
    if (!mounted) return;
    _snack(AppLocalizations.of(context)
        .t('noLongerProtected')
        .replaceAll('{name}', _record.name));
    setState(() => _protected = false);
  }

  void _showInfo() {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.large)),
      ),
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(AppSpacing.lg, AppSpacing.sm,
                AppSpacing.lg, AppSpacing.lg),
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
                // Hero icon matches wallet DocumentCard chrome (round soft
                // disc under Divine Glass; glossy chip in classic) — no
                // extra accent border that fought the list card look.
                Row(
                  children: [
                    Builder(
                      builder: (context) {
                        final iconAccent = documentCardAccent(
                          _record,
                          walletAccent: widget.accent.first,
                        );
                        return divineGlassEnabled(context)
                            ? DivineGlassRoundIcon(
                                icon: _record.icon,
                                accent: iconAccent,
                                size: AppSizes.iconContainer,
                                iconSize: 26,
                              )
                            : ShinyIcon(
                                icon: _record.icon,
                                color: iconAccent,
                                size: AppSizes.iconContainer,
                                iconSize: 26,
                                radius: 13,
                              );
                      },
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Text(l10n.t('documentInformation'),
                          style: AppText.title
                              .copyWith(color: palette.textPrimary)),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.md),
                // Stitch identity panel: 2-column label/value grid.
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(AppSpacing.md),
                  decoration: BoxDecoration(
                    color: palette.surfaceVariant,
                    borderRadius: BorderRadius.circular(AppRadius.card),
                    border: Border.all(color: palette.border),
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final cell = (constraints.maxWidth - AppSpacing.md) / 2;
                      return Wrap(
                        spacing: AppSpacing.md,
                        runSpacing: AppSpacing.xs,
                        children: [
                          SizedBox(
                            width: constraints.maxWidth,
                            child: _InfoRow(
                                label: l10n.t('fileName'),
                                value: _record.name),
                          ),
                          SizedBox(
                            width: cell,
                            child: _InfoRow(
                                label: l10n.t('category'),
                                value: _record.category),
                          ),
                          SizedBox(
                            width: cell,
                            child: _InfoRow(
                                label: l10n.t('uploadDate'),
                                value: inoFormatDate(_record.uploadedAt)),
                          ),
                          SizedBox(
                            width: cell,
                            child: _InfoRow(
                                label: l10n.t('fileSize'),
                                value: _fileSize > 0
                                    ? _formatBytes(_fileSize)
                                    : '-'),
                          ),
                          SizedBox(
                            width: cell,
                            child: _InfoRow(
                                label: l10n.t('protection'),
                                value: _protected
                                    ? l10n.t('biometricProtected')
                                    : l10n.t('notProtected')),
                          ),
                          SizedBox(
                            width: cell,
                            child: _InfoRow(
                                label: l10n.t('favorite'),
                                value: _record.isFavorite
                                    ? l10n.t('yes')
                                    : l10n.t('no')),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                ..._extractedInfoRows(palette),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The "Extracted Information" section for the info sheet - the OCR fields
  /// captured when the document was scanned, surfaced again on every reopen.
  /// Styled as the Stitch insights panel: tinted wash card, accent hairline,
  /// label-over-value rows with the copy affordance.
  List<Widget> _extractedInfoRows(AppPalette palette) {
    final l10n = AppLocalizations.of(context);
    final isHealth = widget.walletName == 'Health Wallet';
    final extraction = _record.extraction;
    final fields = extraction.displayFieldsDetailed();
    final List<Widget> rows;
    if (isHealth) {
      rows = [
        _InfoRow(
            label: l10n.t('hospitalName'),
            value: _record.name,
            copyable: true),
        _InfoRow(
            label: l10n.t('documentType'),
            value: _record.category,
            copyable: true),
        if (_record.doctorName != null && _record.doctorName!.trim().isNotEmpty)
          _InfoRow(
              label: l10n.t('doctorName'),
              value: _record.doctorName!,
              copyable: true),
        if (_record.expiresAt != null)
          _InfoRow(
              label: l10n.t('nextAppointmentDate'),
              value: inoFormatDate(_record.expiresAt!),
              copyable: true),
        if (extraction.userNotes.trim().isNotEmpty)
          _InfoRow(label: l10n.t('notes'), value: extraction.userNotes.trim()),
      ];
    } else if (fields.isEmpty) {
      // No structured data, but a bare record number may still exist.
      final number = _record.recordNumber;
      if (number == null || number.trim().isEmpty) return const [];
      final masked = IdentifierMasker.mask(number, docType: _record.category);
      rows = [
        _InfoRow(
          label: l10n.t('documentNumber'),
          value: masked,
          rawValue: number,
          isSensitive: true,
          copyable: true,
        ),
      ];
    } else {
      rows = [
        for (final f in fields)
          _InfoRow(
            label: f.label,
            value: f.value,
            rawValue: f.rawValue,
            isSensitive: f.isSensitive,
            copyable: true,
          ),
        if (extraction.userNotes.trim().isNotEmpty)
          _InfoRow(label: l10n.t('notes'), value: extraction.userNotes.trim()),
      ];
    }
    return [
      const SizedBox(height: AppSpacing.md),
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(AppSpacing.md),
        decoration: BoxDecoration(
          gradient: AppGradients.wash(),
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: AppBorders.accent(opacity: 0.25),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _ExtractedHeader(isHealth: isHealth),
            const SizedBox(height: 6),
            ...rows,
          ],
        ),
      ),
    ];
  }

  /// A standalone "Extracted Information" card, shown at the top of non-image
  /// document bodies so the OCR data is visible immediately on reopen. Returns
  /// null when there's nothing extracted.
  Widget? _extractedCard(AppPalette palette) {
    final l10n = AppLocalizations.of(context);
    final isHealth = widget.walletName == 'Health Wallet';
    final extraction = _record.extraction;
    final fields = extraction.displayFieldsDetailed();
    final number = _record.recordNumber;
    if (!isHealth && fields.isEmpty && (number == null || number.trim().isEmpty)) return null;

    final List<Widget> rows;
    if (isHealth) {
      rows = [
        _InfoRow(
            label: l10n.t('hospitalName'),
            value: _record.name,
            copyable: true),
        _InfoRow(
            label: l10n.t('documentType'),
            value: _record.category,
            copyable: true),
        if (_record.doctorName != null && _record.doctorName!.trim().isNotEmpty)
          _InfoRow(
              label: l10n.t('doctorName'),
              value: _record.doctorName!,
              copyable: true),
        if (_record.expiresAt != null)
          _InfoRow(
              label: l10n.t('nextAppointmentDate'),
              value: inoFormatDate(_record.expiresAt!),
              copyable: true),
        if (extraction.userNotes.trim().isNotEmpty)
          _InfoRow(label: l10n.t('notes'), value: extraction.userNotes.trim()),
      ];
    } else if (fields.isEmpty) {
      final masked = IdentifierMasker.mask(number!, docType: _record.category);
      rows = [
        _InfoRow(
          label: l10n.t('documentNumber'),
          value: masked,
          rawValue: number,
          isSensitive: true,
          copyable: true,
        ),
      ];
    } else {
      rows = [
        for (final f in fields)
          _InfoRow(
            label: f.label,
            value: f.value,
            rawValue: f.rawValue,
            isSensitive: f.isSensitive,
            copyable: true,
          ),
        if (extraction.userNotes.trim().isNotEmpty)
          _InfoRow(label: l10n.t('notes'), value: extraction.userNotes.trim()),
      ];
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        gradient: AppGradients.wash(),
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: AppBorders.accent(opacity: 0.25),
        boxShadow: palette.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _ExtractedHeader(isHealth: isHealth),
          const SizedBox(height: 4),
          ...rows,
        ],
      ),
    );
  }

  static String _formatBytes(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
    return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  // ---- Build ----------------------------------------------------------------

  ButtonStyle _viewerActionStyle(Color enabledColor, Color disabledColor) =>
      IconButton.styleFrom(
        foregroundColor: enabledColor,
        disabledForegroundColor: disabledColor,
        minimumSize: const Size(48, 48),
        tapTargetSize: MaterialTapTargetSize.padded,
      );

  Widget _menuItemRow(
    IconData icon,
    String label, {
    required Color iconColor,
    required Color textColor,
  }) {
    return Row(
      children: [
        Icon(icon, size: 19, color: iconColor),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            label,
            style: TextStyle(color: textColor),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final materialL10n = MaterialLocalizations.of(context);
    final dark = _isImageView;
    final fg = dark ? Colors.white : palette.textPrimary;
    final disabledFg = dark
        ? Colors.white.withValues(alpha: 0.48)
        : palette.textPrimary.withValues(alpha: 0.42);
    final barBg = dark ? Colors.black.withValues(alpha: 0.72) : palette.bg;
    final overlayStyle = dark || palette.isDark
        ? SystemUiOverlayStyle.light
        : SystemUiOverlayStyle.dark;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final showFavoriteInBar = screenWidth >= 540;
    final showOfflineInBar = screenWidth >= 540;
    final showFamilyInBar = screenWidth >= 420;
    final actionStyle = _viewerActionStyle(fg, disabledFg);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _popUpdated();
      },
      child: Scaffold(
        backgroundColor: dark ? Colors.black : palette.bg,
        extendBodyBehindAppBar: dark,
        appBar: AppBar(
          backgroundColor: barBg,
          surfaceTintColor: Colors.transparent,
          foregroundColor: fg,
          iconTheme: IconThemeData(color: fg, size: 22),
          actionsIconTheme: IconThemeData(color: fg, size: 22),
          systemOverlayStyle: overlayStyle,
          elevation: 0,
          scrolledUnderElevation: 0,
          titleSpacing: 0,
          leading: IconButton(
            tooltip: materialL10n.backButtonTooltip,
            style: actionStyle,
            icon: Icon(Icons.arrow_back_rounded, color: fg),
            onPressed: _popUpdated,
          ),
          title: Text(
            _record.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: fg,
              fontWeight: FontWeight.w700,
              fontSize: 16,
            ),
          ),
          actions: [
            if (showFavoriteInBar)
              IconButton(
                tooltip: _record.isFavorite
                    ? l10n.t('unfavorite')
                    : l10n.t('favorite'),
                style: _viewerActionStyle(
                  _record.isFavorite ? AppColors.warning : fg,
                  disabledFg,
                ),
                icon: Icon(
                  _record.isFavorite
                      ? Icons.star_rounded
                      : Icons.star_outline_rounded,
                  color: _record.isFavorite ? AppColors.warning : fg,
                ),
                onPressed: _toggleFavorite,
              ),
            if (showOfflineInBar)
              ListenableBuilder(
                listenable: OfflineDocumentStore.instance,
                builder: (context, _) {
                  final saved =
                      OfflineDocumentStore.instance.isSaved(_record.id);
                  final disabled = !saved && _busy;
                  final activeColor = saved ? AppColors.primaryGreen : fg;
                  return IconButton(
                    tooltip: l10n.t(saved ? 'removeOfflineCopy' : 'saveOffline'),
                    style: _viewerActionStyle(activeColor, disabledFg),
                    icon: Icon(
                      saved
                          ? Icons.offline_pin_rounded
                          : Icons.download_for_offline_outlined,
                      color: disabled ? disabledFg : activeColor,
                    ),
                    onPressed: disabled ? null : _toggleOffline,
                  );
                },
              ),
            if (showFamilyInBar)
              IconButton(
                tooltip: l10n.t('shareToFamilyVault'),
                style: actionStyle,
                icon: Icon(Icons.family_restroom_rounded, color: fg),
                onPressed: _shareToFamilyVault,
              ),
            IconButton(
              tooltip: l10n.t('share'),
              style: actionStyle,
              icon: Icon(
                Icons.ios_share_rounded,
                color: _busy ? disabledFg : fg,
              ),
              onPressed: _busy ? null : _share,
            ),
            IconButton(
              tooltip: l10n.t('download'),
              style: actionStyle,
              icon: Icon(
                Icons.download_rounded,
                color: _busy ? disabledFg : fg,
              ),
              onPressed: _busy ? null : _download,
            ),
            _moreMenu(
              context,
              palette: palette,
              fg: fg,
              disabledFg: disabledFg,
              includeFavorite: !showFavoriteInBar,
              includeFamilyVault: !showFamilyInBar,
            ),
          ],
        ),
        body: _body(palette),
      ),
    );
  }

  Widget _moreMenu(
    BuildContext context, {
    required AppPalette palette,
    required Color fg,
    required Color disabledFg,
    required bool includeFavorite,
    required bool includeFamilyVault,
  }) {
    final materialL10n = MaterialLocalizations.of(context);
    return PopupMenuButton<String>(
      tooltip: materialL10n.showMenuTooltip,
      color: palette.surface,
      style: _viewerActionStyle(fg, disabledFg),
      icon: Icon(Icons.more_vert_rounded, color: fg),
      onSelected: (value) {
        switch (value) {
          case 'favorite':
            _toggleFavorite();
          case 'familyVault':
            _shareToFamilyVault();
          case 'offline':
            _toggleOffline();
          case 'sharePdf':
            _sharePdf();
          case 'rename':
            _rename();
          case 'move':
            _move();
          case 'archive':
            _archive();
          case 'delete':
            _delete();
          case 'unprotect':
            _removeProtection();
          case 'info':
            _showInfo();
        }
      },
      itemBuilder: (context) {
        final l10n = AppLocalizations.of(context);
        final menuFg = palette.textPrimary;
        final menuDisabledFg = palette.textPrimary.withValues(alpha: 0.42);
        final savedOffline = OfflineDocumentStore.instance.isSaved(_record.id);
        final offlineDisabled = !savedOffline && _busy;
        return [
          if (includeFavorite)
            PopupMenuItem(
              value: 'favorite',
              child: _menuItemRow(
                _record.isFavorite
                    ? Icons.star_rounded
                    : Icons.star_outline_rounded,
                _record.isFavorite ? l10n.t('unfavorite') : l10n.t('favorite'),
                iconColor: _record.isFavorite ? AppColors.warning : menuFg,
                textColor: menuFg,
              ),
            ),
          if (includeFamilyVault)
            PopupMenuItem(
              value: 'familyVault',
              child: _menuItemRow(
                Icons.family_restroom_rounded,
                l10n.t('shareToFamilyVault'),
                iconColor: menuFg,
                textColor: menuFg,
              ),
            ),
          PopupMenuItem(
            value: 'offline',
            enabled: !offlineDisabled,
            child: _menuItemRow(
              savedOffline
                  ? Icons.offline_pin_rounded
                  : Icons.download_for_offline_outlined,
              l10n.t(savedOffline ? 'removeOfflineCopy' : 'saveToAppOffline'),
              iconColor: offlineDisabled
                  ? menuDisabledFg
                  : (savedOffline ? AppColors.primaryGreen : menuFg),
              textColor: offlineDisabled ? menuDisabledFg : menuFg,
            ),
          ),
          PopupMenuItem(
            value: 'sharePdf',
            enabled: !_busy,
            child: _menuItemRow(
              Icons.picture_as_pdf_rounded,
              l10n.t('shareAsPdf'),
              iconColor: _busy ? menuDisabledFg : AppColors.primaryGreen,
              textColor: _busy ? menuDisabledFg : menuFg,
            ),
          ),
          PopupMenuItem(
            value: 'rename',
            child: _menuItemRow(
              Icons.drive_file_rename_outline_rounded,
              l10n.t('rename'),
              iconColor: menuFg,
              textColor: menuFg,
            ),
          ),
          PopupMenuItem(
            value: 'move',
            child: _menuItemRow(
              Icons.drive_file_move_rounded,
              l10n.t('move'),
              iconColor: menuFg,
              textColor: menuFg,
            ),
          ),
          PopupMenuItem(
            value: 'archive',
            child: _menuItemRow(
              Icons.archive_outlined,
              l10n.t('archive'),
              iconColor: menuFg,
              textColor: menuFg,
            ),
          ),
          if (_protected)
            PopupMenuItem(
              value: 'unprotect',
              child: _menuItemRow(
                Icons.lock_open_rounded,
                l10n.t('removeProtection'),
                iconColor: menuFg,
                textColor: menuFg,
              ),
            ),
          PopupMenuItem(
            value: 'info',
            child: _menuItemRow(
              Icons.info_outline_rounded,
              l10n.t('documentInformation'),
              iconColor: menuFg,
              textColor: menuFg,
            ),
          ),
          PopupMenuItem(
            value: 'delete',
            child: _menuItemRow(
              Icons.delete_outline_rounded,
              l10n.t('delete'),
              iconColor: AppColors.critical,
              textColor: AppColors.critical,
            ),
          ),
        ];
      },
    );
  }

  Widget _body(AppPalette palette) {
    if (_loading) {
      return  Center(
        child: InoLoader(color: AppColors.primaryGreen),
      );
    }
    if (_error != _LoadError.none) {
      return _errorView();
    }
    switch (_kind) {
      case _FileKind.image:
        return _imageBody();
      case _FileKind.text:
        return _textBody(palette);
      case _FileKind.pdf:
      case _FileKind.other:
        return _launchBody(palette);
    }
  }

  Widget _errorView() {
    final spec = _specFor(AppLocalizations.of(context), _error);
    return _ErrorView(
      icon: spec.icon,
      title: spec.title,
      message: spec.message,
      debugDetail: _debugDetail,
      onRetry: spec.retryable ? _resolve : null,
    );
  }

  ({IconData icon, String title, String message, bool retryable}) _specFor(
      AppLocalizations l10n, _LoadError e) {
    switch (e) {
      case _LoadError.invalidPath:
        return (
          icon: Icons.link_off_rounded,
          title: l10n.t('errNoFileAttached'),
          message: l10n.t('errNoFileAttachedBody'),
          retryable: false,
        );
      case _LoadError.missing:
        return (
          icon: Icons.broken_image_rounded,
          title: l10n.t('errDocUnavailable'),
          message: l10n.t('errDocUnavailableBody'),
          retryable: false,
        );
      case _LoadError.bucketMissing:
        return (
          icon: Icons.folder_off_rounded,
          title: l10n.t('errStorageNotConfigured'),
          message: l10n.t('errStorageNotConfiguredBody'),
          retryable: true,
        );
      case _LoadError.permission:
        return (
          icon: Icons.lock_outline_rounded,
          title: l10n.t('errAccessDenied'),
          message: l10n.t('errAccessDeniedBody'),
          retryable: true,
        );
      case _LoadError.signedUrlFailed:
        return (
          icon: Icons.link_off_rounded,
          title: l10n.t('errSignedUrlFailed'),
          message: l10n.t('errSignedUrlFailedBody'),
          retryable: true,
        );
      case _LoadError.timeout:
        return (
          icon: Icons.timer_off_rounded,
          title: l10n.t('errLoadingTimedOut'),
          message: l10n.t('errLoadingTimedOutBody'),
          retryable: true,
        );
      case _LoadError.authExpired:
        return (
          icon: Icons.logout_rounded,
          title: l10n.t('errSessionExpired'),
          message: l10n.t('errSessionExpiredBody'),
          retryable: true,
        );
      case _LoadError.plugin:
        return (
          icon: Icons.extension_off_rounded,
          title: l10n.t('errRestartRequired'),
          message: l10n.t('errRestartRequiredBody'),
          retryable: true,
        );
      case _LoadError.network:
        return (
          icon: Icons.wifi_off_rounded,
          title: l10n.t('errCouldntLoadDocument'),
          message: l10n.t('checkConnection'),
          retryable: true,
        );
      case _LoadError.unknown:
      case _LoadError.none:
        return (
          icon: Icons.error_outline_rounded,
          title: l10n.t('errCouldntOpenDocument'),
          message: l10n.t('errUnexpected'),
          retryable: true,
        );
    }
  }

  Widget _imageBody() {
    final hasLocal = _file != null && _file!.existsSync();
    final ImageProvider provider = hasLocal
        ? zoomableFileImage(context, _file!)
        : zoomableNetworkImage(context, _imageUrl ?? '');

    return Stack(
      fit: StackFit.expand,
      children: [
        GestureDetector(
          onDoubleTapDown: (d) => _doubleTapDetails = d,
          onDoubleTap: _handleDoubleTap,
          child: InteractiveViewer(
            transformationController: _tc,
            minScale: 1,
            maxScale: 6,
            child: Center(
              child: RotatedBox(
                quarterTurns: _rotation,
                child: Hero(
                  tag: 'doc-${_record.id}',
                  child: Image(
                    image: provider,
                    key: ValueKey('img-$_imageAttempt-${_file?.path ?? _imageUrl}'),
                    fit: BoxFit.contain,
                    loadingBuilder: (context, child, progress) {
                      if (progress == null) return child;
                      return Center(
                        child: InoLoader(color: AppColors.primaryGreen),
                      );
                    },
                    errorBuilder: (context, error, stack) {
                      if (_file != null && _file!.existsSync()) {
                        // Bounded decode, same as the primary path: a raw
                        // Image.file here would decode a 50MP camera photo at
                        // full size — ~200MB of RGBA, which is an OOM kill on
                        // most phones, and past the GPU texture cap it paints
                        // nothing at all.
                        return Image(
                          image: zoomableFileImage(context, _file!),
                          fit: BoxFit.contain,
                        );
                      }
                      // Auto-recover once (expired / transient), then surface a
                      // real, classified error.
                      if (_imageAttempt < 1) {
                        WidgetsBinding.instance.addPostFrameCallback(
                            (_) => _regenerateImageUrl(error));
                      } else {
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted && _error == _LoadError.none) {
                            _fail(_classify(error), error.toString());
                          }
                        });
                      }
                      return Center(
                        child: InoLoader(color: AppColors.primaryGreen),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
        Positioned(left: 0, right: 0, bottom: 0, child: _imageInfoBar()),
      ],
    );
  }

  void _handleDoubleTap() {
    if (_tc.value != Matrix4.identity()) {
      _tc.value = Matrix4.identity();
    } else {
      final pos = _doubleTapDetails?.localPosition;
      if (pos == null) return;
      const scale = 2.6;
      _tc.value = Matrix4.identity()
        ..translateByDouble(-pos.dx * (scale - 1), -pos.dy * (scale - 1), 0, 1)
        ..scaleByDouble(scale, scale, scale, 1);
    }
  }

  Widget _imageInfoBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, Colors.black.withValues(alpha: 0.75)],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _record.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700),
                ),
              ),
              _RoundIconButton(
                icon: Icons.rotate_90_degrees_ccw_rounded,
                onTap: () => setState(() => _rotation = (_rotation + 1) % 4),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _MetaChip(label: _record.category, icon: Icons.folder_rounded),
              _MetaChip(
                  label: inoFormatDate(_record.uploadedAt),
                  icon: Icons.event_rounded),
              if (_fileSize > 0)
                _MetaChip(
                    label: _formatBytes(_fileSize),
                    icon: Icons.sd_storage_rounded),
              if (_protected)
                _MetaChip(
                    label: AppLocalizations.of(context).t('protected'),
                    icon: Icons.lock_rounded,
                    accent: AppColors.primaryGreen),
            ],
          ),
          if (_record.extraction.hasData ||
              (_record.recordNumber?.isNotEmpty ?? false) ||
              widget.walletName == 'Health Wallet') ...[
            const SizedBox(height: 12),
            _DetailsPill(onTap: _showInfo),
          ],
        ],
      ),
    );
  }

  Widget _textBody(AppPalette palette) {
    final card = _extractedCard(palette);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (card != null) ...[
            FadeSlideIn(child: card),
            const SizedBox(height: AppSpacing.lg),
          ],
          FadeSlideIn(
            delay: const Duration(milliseconds: 70),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(AppSpacing.md),
              decoration: BoxDecoration(
                color: palette.surface,
                borderRadius: BorderRadius.circular(AppRadius.card),
                border: Border.all(color: palette.border),
                boxShadow: palette.cardShadow,
              ),
              child: SelectableText(
                _textContent ?? '',
                style: TextStyle(
                  color: palette.textPrimary,
                  fontSize: 14,
                  height: 1.55,
                  fontFamily: 'monospace',
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _launchBody(AppPalette palette) {
    final isPdf = _kind == _FileKind.pdf;
    final card = _extractedCard(palette);
    final l10n = AppLocalizations.of(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Stitch hero preview: large rounded surface with a centred gradient
          // icon container and a glassmorphic overlay pill.
          FadeSlideIn(
            child: Container(
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: palette.surfaceVariant,
                borderRadius: BorderRadius.circular(AppRadius.large),
                border: Border.all(color: palette.border),
                boxShadow: palette.cardShadow,
              ),
              child: AspectRatio(
                aspectRatio: 4 / 3,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: AppGradients.wash(opacity: 0.10),
                      ),
                    ),
                    Center(
                      child: Container(
                        width: 92,
                        height: 92,
                        decoration: BoxDecoration(
                          color: palette.isDark
                              ? palette.surfaceVariant
                              : Colors.white,
                          borderRadius: BorderRadius.circular(AppRadius.card),
                          border: Border.all(
                              color: widget.accent.first
                                  .withValues(alpha: 0.30)),
                          boxShadow: AppShadows.card,
                        ),
                        child: Icon(
                          isPdf
                              ? Icons.picture_as_pdf_rounded
                              : Icons.insert_drive_file_rounded,
                          color: widget.accent.first,
                          size: 44,
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 14,
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 8),
                          decoration: BoxDecoration(
                            color: palette.surface.withValues(alpha: 0.92),
                            borderRadius:
                                BorderRadius.circular(AppRadius.pill),
                            border: Border.all(color: palette.border),
                            boxShadow: AppShadows.card,
                          ),
                          child: Text(
                            _fileSize > 0
                                ? '${_record.category} · ${_formatBytes(_fileSize)}'
                                : _record.category,
                            style: AppText.caption.copyWith(
                                color: palette.textSecondary,
                                fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          FadeSlideIn(
            delay: const Duration(milliseconds: 70),
            child: Text(_record.name,
                textAlign: TextAlign.center,
                style: AppText.title.copyWith(color: palette.textPrimary)),
          ),
          if (card != null) ...[
            const SizedBox(height: AppSpacing.lg),
            FadeSlideIn(
                delay: const Duration(milliseconds: 140), child: card),
          ],
          const SizedBox(height: AppSpacing.lg),
          FadeSlideIn(
            delay: const Duration(milliseconds: 210),
            child: Column(
              children: [
                PrimaryButton(
                  label: l10n.t(isPdf ? 'openPdf' : 'openFile'),
                  icon: Icons.open_in_new_rounded,
                  onPressed: _openExternally,
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l10n.t(isPdf ? 'opensWithPdfApp' : 'opensWithDefaultApp'),
                  textAlign: TextAlign.center,
                  style: AppText.caption.copyWith(color: palette.textFaint),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _RoundIconButton extends StatelessWidget {
  const _RoundIconButton({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white.withValues(alpha: 0.16),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: 40,
          height: 40,
          child: Icon(icon, color: Colors.white, size: 20),
        ),
      ),
    );
  }
}

class _DetailsPill extends StatelessWidget {
  const _DetailsPill({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white.withValues(alpha: 0.16),
      borderRadius: BorderRadius.circular(AppRadius.pill),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.auto_awesome_rounded,
                  size: 15, color: Colors.white),
              const SizedBox(width: 7),
              Text(AppLocalizations.of(context).t('viewExtractedDetails'),
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700)),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  const _MetaChip({required this.label, required this.icon, this.accent});

  final String label;
  final IconData icon;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final color = accent ?? Colors.white;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: (accent ?? Colors.white)
            .withValues(alpha: accent != null ? 0.20 : 0.14),
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: 5),
          Text(label,
              style: TextStyle(
                  color: color, fontSize: 11.5, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

class _ExtractedHeader extends StatelessWidget {
  const _ExtractedHeader({this.isHealth = false});

  final bool isHealth;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      children: [
        Icon(isHealth ? Icons.medical_services_rounded : Icons.psychology_rounded,
            size: 15, color: AppColors.primaryGreen),
        const SizedBox(width: 6),
        Text(
            AppLocalizations.of(context)
                .t(isHealth ? 'healthDetails' : 'extractedInformation'),
            style: AppText.label
                .copyWith(color: palette.textFaint, letterSpacing: 1.0)),
      ],
    );
  }
}

class _InfoRow extends StatefulWidget {
  const _InfoRow({
    required this.label,
    required this.value,
    this.rawValue,
    this.isSensitive = false,
    this.copyable = false,
  });

  final String label;
  final String value;
  final String? rawValue;
  final bool isSensitive;
  final bool copyable;

  @override
  State<_InfoRow> createState() => _InfoRowState();
}

class _InfoRowState extends State<_InfoRow> {
  bool _revealed = false;
  Timer? _autoHideTimer;

  @override
  void dispose() {
    _autoHideTimer?.cancel();
    super.dispose();
  }

  Future<void> _toggleReveal() async {
    if (_revealed) {
      _autoHideTimer?.cancel();
      setState(() => _revealed = false);
      return;
    }

    final l10n = AppLocalizations.of(context);
    final ok = await VaultGuard.instance.ensureUnlocked(
      context,
      reason: l10n.t('verifyIdentity'),
      title: l10n.t('verifyIdentity'),
      force: true,
    );

    if (!ok || !mounted) return;

    setState(() => _revealed = true);
    _autoHideTimer?.cancel();
    _autoHideTimer = Timer(const Duration(seconds: 30), () {
      if (mounted) {
        setState(() => _revealed = false);
      }
    });
  }

  Future<void> _handleCopy() async {
    if (widget.isSensitive) {
      final l10n = AppLocalizations.of(context);
      final ok = await VaultGuard.instance.ensureUnlocked(
        context,
        reason: l10n.t('verifyIdentity'),
        title: l10n.t('verifyIdentity'),
        force: true,
      );
      if (!ok || !mounted) return;
    }
    final textToCopy = (widget.rawValue != null && widget.rawValue!.isNotEmpty)
        ? widget.rawValue!
        : widget.value;
    if (!mounted) return;
    SecureClipboard.copy(context, textToCopy, label: widget.label);
    HapticFeedback.selectionClick();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final displayedText = _revealed
        ? (widget.rawValue ?? widget.value)
        : widget.value;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 108,
            child: Text(
              widget.label,
              style: AppText.caption.copyWith(color: palette.textSecondary),
            ),
          ),
          Expanded(
            child: Text(
              displayedText,
              style: AppText.body.copyWith(
                color: palette.textPrimary,
                fontWeight: FontWeight.w600,
                fontFamily: widget.isSensitive ? 'monospace' : null,
              ),
            ),
          ),
          if (widget.isSensitive)
            InkResponse(
              radius: 18,
              onTap: _toggleReveal,
              child: Padding(
                padding: const EdgeInsets.only(left: 6, top: 1, right: 2),
                child: Icon(
                  _revealed ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                  size: 17,
                  color: _revealed ? AppColors.primaryGreen : palette.textFaint,
                ),
              ),
            ),
          if (widget.copyable)
            InkResponse(
              radius: 18,
              onTap: _handleCopy,
              child: Padding(
                padding: const EdgeInsets.only(left: 6, top: 1),
                child: Icon(Icons.copy_rounded, size: 16, color: palette.textFaint),
              ),
            ),
        ],
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({
    required this.icon,
    required this.title,
    required this.message,
    this.debugDetail,
    this.onRetry,
  });

  final IconData icon;
  final String title;
  final String message;
  final String? debugDetail;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: palette.textFaint),
            const SizedBox(height: AppSpacing.md),
            Text(title,
                textAlign: TextAlign.center,
                style: AppText.title.copyWith(color: palette.textPrimary)),
            const SizedBox(height: 8),
            Text(message,
                textAlign: TextAlign.center,
                style: AppText.body.copyWith(color: palette.textSecondary)),
            // In debug builds, surface the exact exception so failures are
            // diagnosable instead of generic.
            if (kDebugMode && debugDetail != null) ...[
              const SizedBox(height: AppSpacing.md),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.critical.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(AppRadius.chip),
                  border: Border.all(
                      color: AppColors.critical.withValues(alpha: 0.3)),
                ),
                child: SelectableText(
                  debugDetail!,
                  style: const TextStyle(
                    color: AppColors.critical,
                    fontSize: 11.5,
                    fontFamily: 'monospace',
                    height: 1.4,
                  ),
                ),
              ),
            ],
            if (onRetry != null) ...[
              const SizedBox(height: AppSpacing.lg),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primaryGreen),
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded),
                label: Text(AppLocalizations.of(context).t('retry')),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
