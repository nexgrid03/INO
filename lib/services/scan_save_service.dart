import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/material.dart' show Icons;
import 'package:path_provider/path_provider.dart';

import '../data/reminder_store.dart';
import '../data/wallet_detail_repository.dart';
import '../models/card_models.dart';
import '../models/document.dart';
import '../models/document_extraction.dart';
import '../models/investment_models.dart';
import '../models/property_models.dart';
import '../models/reminder_models.dart';
import '../models/scan_confirm_draft.dart';
import '../models/wallet_detail_models.dart';
import '../repositories/document_repository.dart';
import 'card_store.dart';
import 'document_protection_store.dart';
import 'investment_store.dart';
import 'ocr_service.dart';
import 'property_store.dart';
import 'push_service.dart';
import 'reminder_scheduler.dart';
import 'scan_pdf_service.dart';
import 'storage_stats_service.dart';

/// Raised when persisting a confirmed scan fails, so the UI keeps the user's
/// typed details and never shows a false success state.
class ScanSaveException implements Exception {
  const ScanSaveException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Summary returned after a confirmed scan is saved to its target wallet.
class ScanSaveOutcome {
  const ScanSaveOutcome({
    required this.recordId,
    required this.displayName,
    required this.walletName,
    required this.encrypted,
    this.isCard = false,
  });

  final String recordId;
  final String displayName;
  final String walletName;
  final bool encrypted;
  final bool isCard;
}

/// Cleans up temporary files created strictly inside the current scan session
/// and evicts their OCR cache entries.
///
/// Safety invariant: NEVER deletes files outside the system/app temporary
/// directories (such as gallery originals, user documents, or earlier saves).
class ScanSessionCleanup {
  ScanSessionCleanup._();

  @visibleForTesting
  static Future<Directory> Function()? tempDirResolver;

  static Future<Set<String>> _allowedTempRoots() async {
    final roots = <String>{};
    if (tempDirResolver != null) {
      final dir = await tempDirResolver!();
      roots.add(_normalizeDir(dir.path));
      return roots;
    }
    try {
      final dir = await getTemporaryDirectory();
      roots.add(_normalizeDir(dir.path));
    } catch (_) {}
    try {
      roots.add(_normalizeDir(Directory.systemTemp.path));
    } catch (_) {}
    return roots;
  }

  static String _normalizePath(String raw) {
    var p = raw.trim();
    if (p.startsWith('file://')) {
      try {
        p = Uri.parse(p).toFilePath();
      } catch (_) {}
    }
    return p.replaceAll('\\', '/');
  }

  static String _normalizeDir(String raw) {
    final norm = _normalizePath(raw);
    return norm.endsWith('/') ? norm : '$norm/';
  }

  static bool _isInsideAnyRoot(String filePath, Set<String> roots) {
    final norm = _normalizePath(filePath);
    final normCmp = Platform.isWindows ? norm.toLowerCase() : norm;
    for (final root in roots) {
      final rootCmp = Platform.isWindows ? root.toLowerCase() : root;
      if (normCmp.startsWith(rootCmp) && normCmp.length > rootCmp.length) {
        return true;
      }
    }
    return false;
  }

  /// Returns true when [path] lives inside an allowed temporary directory so it
  /// is safe to track as a scan-session temporary artifact.
  static Future<bool> isSessionTempFile(String? path) async {
    if (path == null || path.trim().isEmpty) return false;
    final roots = await _allowedTempRoots();
    return _isInsideAnyRoot(path, roots);
  }

  /// Deletes ONLY files in [sessionTempPaths] that exist inside the app/system
  /// temporary directory, and evicts all [sessionTempPaths] from [OcrService]'s
  /// in-memory cache.
  static Future<int> cleanup(Iterable<String> sessionTempPaths) async {
    final unique = <String>{
      for (final p in sessionTempPaths)
        if (p.trim().isNotEmpty) p.trim(),
    };
    if (unique.isEmpty) return 0;

    // Always evict OCR cache entries for these session paths.
    OcrService.instance.evictPaths(unique);

    final roots = await _allowedTempRoots();
    var deleted = 0;
    for (final path in unique) {
      if (!_isInsideAnyRoot(path, roots)) continue;
      try {
        final f = File(path);
        if (await f.exists()) {
          await f.delete();
          deleted++;
        }
      } catch (_) {
        // Best-effort temp cleanup.
      }
    }
    return deleted;
  }
}

/// Persists a confirmed post-scan [ScanConfirmDraft] directly into the chosen
/// wallet's real store/table, preserving every guarantee of the legacy flow:
/// multi-page PDF assembly, storage quota check, biometric protection, expiry
/// reminders, rollback without duplicates on error, and card image purge.
///
/// SECURITY: Never logs extracted field values, card digits, or ID numbers.
class ScanSaveService {
  ScanSaveService._();
  static ScanSaveService instance = ScanSaveService._();

  // Optional test hooks so every wallet path and failure rollback can be
  // verified without a live Supabase connection.
  @visibleForTesting
  Future<String> Function(String localPath)? uploadFileOverride;

  @visibleForTesting
  Future<void> Function(List<String> paths)? removeObjectsOverride;

  @visibleForTesting
  Future<Document> Function({
    required String wallet,
    required String name,
    String? category,
    String? recordNumber,
    List<String> tags,
    String? notes,
    DateTime? expiresAt,
    String? filePath,
    String? doctorName,
    Map<String, dynamic>? extraColumns,
  })? createDocumentOverride;

  @visibleForTesting
  Future<String> Function(List<String> pages)? buildPdfOverride;

  @visibleForTesting
  Future<StorageUsage> Function()? storageUsageOverride;

  @visibleForTesting
  Future<void> Function(Reminder reminder)? addReminderOverride;

  @visibleForTesting
  Future<void> Function(String docId, bool value)? setProtectedOverride;

  @visibleForTesting
  Future<void> Function()? ensureNotificationPermissionOverride;

  @visibleForTesting
  void resetOverridesForTest() {
    uploadFileOverride = null;
    removeObjectsOverride = null;
    createDocumentOverride = null;
    buildPdfOverride = null;
    storageUsageOverride = null;
    addReminderOverride = null;
    setProtectedOverride = null;
    ensureNotificationPermissionOverride = null;
  }

  /// Saves [draft] into its target wallet.
  ///
  /// - Throws [StorageQuotaExceededException] when quota would be exceeded.
  /// - Throws [ScanSaveException] (or rethrows storage/DB exceptions) on
  ///   failure, rolling back any uploaded file or optimistic store entry so a
  ///   retry never creates duplicates and never loses typed details.
  /// - For [BankingCardConfirmData], never uploads or stores the card image;
  ///   only deletes [sessionTempPaths] and evicts OCR cache AFTER card save
  ///   succeeds.
  Future<ScanSaveOutcome> save({
    required ScanConfirmDraft draft,
    String? imagePath,
    List<String>? pages,
    Iterable<String> sessionTempPaths = const [],
  }) async {
    final allPages = _normalizePages(imagePath: imagePath, pages: pages);

    if (draft.isCard) {
      return _saveCard(draft, sessionTempPaths: sessionTempPaths);
    }

    switch (draft.walletKind) {
      case ScanWalletKind.property:
        return _saveProperty(draft, imagePath: imagePath, pages: allPages);
      case ScanWalletKind.investment:
        return _saveInvestment(draft, imagePath: imagePath, pages: allPages);
      case ScanWalletKind.identity:
      case ScanWalletKind.document:
      case ScanWalletKind.insurance:
      case ScanWalletKind.health:
      case ScanWalletKind.banking:
      case ScanWalletKind.custom:
        return _saveDocumentBacked(
          draft,
          imagePath: imagePath,
          pages: allPages,
        );
    }
  }

  List<String> _normalizePages({String? imagePath, List<String>? pages}) {
    if (pages != null && pages.isNotEmpty) {
      return [
        for (final p in pages)
          if (p.trim().isNotEmpty) p.trim(),
      ];
    }
    if (imagePath != null && imagePath.trim().isNotEmpty) {
      return [imagePath.trim()];
    }
    return const [];
  }

  Future<String?> _prepareUploadFile({
    required String? imagePath,
    required List<String> pages,
  }) async {
    if (pages.isEmpty) return null;
    String? uploadPath;
    if (pages.length < 2) {
      uploadPath = pages.first;
    } else {
      final prebuiltPdf =
          (imagePath != null && imagePath.toLowerCase().endsWith('.pdf'))
              ? imagePath
              : null;
      if (prebuiltPdf != null) {
        final f = File(prebuiltPdf);
        if (await f.exists() && await f.length() > 0) {
          uploadPath = prebuiltPdf;
        }
      }
      uploadPath ??=
          await (buildPdfOverride ?? ScanPdfService.instance.buildPdf)(pages);
    }
    if (uploadPath.trim().isEmpty) return null;

    final file = File(uploadPath);
    if (await file.exists()) {
      final uploadSize = await file.length();
      final usage = storageUsageOverride != null
          ? await storageUsageOverride!()
          : await StorageStatsService.instance.getCached();
      if (usage.usedBytes > 0 &&
          usage.usedBytes + uploadSize > StorageUsage.defaultQuotaBytes) {
        throw const StorageQuotaExceededException();
      }
    }
    return uploadPath;
  }

  Future<String> _uploadFile(String localPath) {
    final fn = uploadFileOverride;
    if (fn != null) return fn(localPath);
    return DocumentRepository.instance.uploadFile(localPath);
  }

  Future<void> _rollbackStorageObject(String? remotePath) async {
    if (remotePath == null || remotePath.trim().isEmpty) return;
    try {
      final fn = removeObjectsOverride;
      if (fn != null) {
        await fn([remotePath]);
      } else {
        await DocumentRepository.instance.removeObjects([remotePath]);
      }
    } catch (_) {
      // Best-effort cleanup of orphaned upload after DB failure.
    }
  }

  Future<void> _ensureNotificationPermissions() async {
    if (ensureNotificationPermissionOverride != null) {
      await ensureNotificationPermissionOverride!();
      return;
    }
    try {
      await ReminderScheduler.instance.ensureExactPermission();
      await PushService.instance.requestPermission();
    } catch (_) {}
  }

  Future<void> _addReminder(Reminder reminder) async {
    if (addReminderOverride != null) {
      await addReminderOverride!(reminder);
      return;
    }
    await _ensureNotificationPermissions();
    try {
      await ReminderStore.instance.add(reminder);
    } catch (_) {
      // Non-fatal: the primary record is already saved.
    }
  }

  Future<void> _setProtected(String docId) async {
    if (setProtectedOverride != null) {
      await setProtectedOverride!(docId, true);
      return;
    }
    await DocumentProtectionStore.instance.setProtected(docId, true);
  }

  // ---- Card (w_cards_wallet via CardStore — NEVER uploads/stores image) ----

  Future<ScanSaveOutcome> _saveCard(
    ScanConfirmDraft draft, {
    required Iterable<String> sessionTempPaths,
  }) async {
    final data = draft.bankingCard!;
    final last4 = data.last4.trim();
    if (!RegExp(r'^\d{4}$').hasMatch(last4)) {
      throw const ScanSaveException('Enter the last 4 digits of the card.');
    }
    final name = draft.name.trim();
    if (name.isEmpty) {
      throw const ScanSaveException('Enter a name for this card.');
    }
    final bank = data.bank.trim();
    if (bank.isEmpty) {
      throw const ScanSaveException('Enter the bank name.');
    }
    final holder = data.holderName.trim();
    if (holder.isEmpty) {
      throw const ScanSaveException('Enter the card holder name.');
    }

    final store = CardStore.instance;
    await store.ensureLoaded();
    store.lastSyncError.value = null;

    final now = DateTime.now();
    final card = SavedCard(
      id: store.newId('card'),
      name: name,
      bank: bank,
      kind: data.kind,
      network: data.network,
      holderName: holder,
      last4: last4,
      expiryMonth: data.expiryMonth,
      expiryYear: data.expiryYear,
      themeKey: data.themeKey,
      notes: draft.notes.trim().isEmpty ? null : draft.notes.trim(),
      isFavorite: false,
      createdAt: now,
      updatedAt: now,
    );

    await store.add(card);
    final syncErr = store.lastSyncError.value;
    if (syncErr != null) {
      await store.remove(card.id);
      throw ScanSaveException(syncErr);
    }

    // Only after the Card save succeeds: purge session temp card images & OCR cache.
    await ScanSessionCleanup.cleanup(sessionTempPaths);

    return ScanSaveOutcome(
      recordId: card.id,
      displayName: card.name,
      walletName: 'Banking Wallet',
      encrypted: false,
      isCard: true,
    );
  }

  // ---- Property (w_property_wallet via PropertyStore) ----------------------

  Future<ScanSaveOutcome> _saveProperty(
    ScanConfirmDraft draft, {
    required String? imagePath,
    required List<String> pages,
  }) async {
    final data = draft.property!;
    final name = draft.name.trim();
    if (name.isEmpty) {
      throw const ScanSaveException('Enter a property name.');
    }

    String? remotePath;
    int? fileSize;
    String? mimeType;
    final uploadPath = await _prepareUploadFile(
      imagePath: imagePath,
      pages: pages,
    );
    if (uploadPath != null) {
      final f = File(uploadPath);
      if (await f.exists()) {
        fileSize = await f.length();
      }
      mimeType = uploadPath.toLowerCase().endsWith('.pdf')
          ? 'application/pdf'
          : 'image/jpeg';
      remotePath = await _uploadFile(uploadPath);
    }

    final store = PropertyStore.instance;
    await store.ensureLoaded();
    store.lastSyncError.value = null;

    final now = DateTime.now();
    final attachments = <PropertyAttachment>[
      if (remotePath != null)
        PropertyAttachment(
          id: 'prop_att_${now.microsecondsSinceEpoch}',
          kind: data.docKind,
          name: '$name - ${data.docKind.label}',
          path: remotePath,
          addedAt: now,
          isBiometricProtected: draft.protectWithBiometrics,
          fileSize: fileSize,
          mimeType: mimeType,
        ),
    ];

    final property = Property(
      id: store.newId('prop'),
      name: name,
      type: data.propertyType,
      status: data.status,
      createdAt: now,
      updatedAt: now,
      purchaseDate: data.purchaseDate,
      purchasePrice: data.purchasePrice,
      currentValue: data.currentValue,
      area: data.area,
      areaUnit: data.areaUnit,
      country: _clean(data.country),
      state: _clean(data.state),
      city: _clean(data.city),
      address: _clean(data.address),
      pinCode: _clean(data.pinCode),
      mapsUrl: _clean(data.mapsUrl),
      ownerName: _clean(data.ownerName),
      ownershipPercent: data.ownershipPercent,
      registrationNumber: _clean(data.registrationNumber),
      registrationDate: data.registrationDate,
      willDetails: _clean(data.willDetails),
      nomineeName: _clean(data.nomineeName),
      nomineeRelationship: _clean(data.nomineeRelationship),
      legalHeirs: data.legalHeirs,
      taxId: _clean(data.taxId),
      encumbrance: _clean(data.encumbrance),
      hasLoan: data.hasLoan,
      loanProvider: data.hasLoan ? _clean(data.loanProvider) : null,
      outstandingLoan: data.hasLoan ? data.outstandingLoan : null,
      emi: data.emi,
      annualTax: data.annualTax,
      maintenanceCharges: data.maintenanceCharges,
      rentalIncome: data.rentalIncome,
      otherExpenses: data.otherExpenses,
      notes: _clean(draft.notes),
      reminderNote: _clean(data.reminderNote),
      reminderDate: data.reminderDate,
      attachments: attachments,
      isFavorite: false,
    );

    try {
      await store.add(property);
      final syncErr = store.lastSyncError.value;
      if (syncErr != null) {
        await store.remove(property.id);
        await _rollbackStorageObject(remotePath);
        throw ScanSaveException(syncErr);
      }
    } catch (e) {
      if (e is! ScanSaveException) {
        await store.remove(property.id);
        await _rollbackStorageObject(remotePath);
      }
      rethrow;
    }

    if (property.reminderDate != null) {
      final subtitle = (property.reminderNote?.trim().isNotEmpty ?? false)
          ? property.reminderNote!.trim()
          : 'Property Wallet · Reminder';
      await _addReminder(
        Reminder(
          id: 'prop-${property.id}',
          title: property.name,
          subtitle: subtitle,
          category: ReminderCategory.property,
          priority: ReminderPriority.important,
          date: property.reminderDate!,
        ),
      );
    }

    return ScanSaveOutcome(
      recordId: property.id,
      displayName: property.name,
      walletName: 'Property Wallet',
      encrypted: draft.protectWithBiometrics,
    );
  }

  // ---- Investment (w_investment_wallet via InvestmentStore) ----------------

  Future<ScanSaveOutcome> _saveInvestment(
    ScanConfirmDraft draft, {
    required String? imagePath,
    required List<String> pages,
  }) async {
    final data = draft.investment!;
    final name = draft.name.trim();
    if (name.isEmpty) {
      throw const ScanSaveException('Enter an investment name.');
    }

    String? remotePath;
    final uploadPath = await _prepareUploadFile(
      imagePath: imagePath,
      pages: pages,
    );
    if (uploadPath != null) {
      remotePath = await _uploadFile(uploadPath);
    }

    final store = InvestmentStore.instance;
    await store.ensureLoaded();
    store.lastSyncError.value = null;

    final now = DateTime.now();
    final showsUnits = switch (data.type) {
      InvestmentType.stocks ||
      InvestmentType.mutualFunds ||
      InvestmentType.etf ||
      InvestmentType.gold ||
      InvestmentType.crypto =>
        true,
      _ => false,
    };

    final investment = Investment(
      id: store.newId('inv'),
      name: name,
      type: data.type,
      createdAt: now,
      updatedAt: now,
      institution: _clean(data.institution),
      accountNumber: _clean(data.accountNumber),
      units: showsUnits ? data.units : null,
      purchasePrice: showsUnits ? data.purchasePrice : null,
      investedAmount: data.investedAmount,
      currentValue: data.currentValue,
      purchaseDate: data.purchaseDate,
      maturityDate: data.type.hasMaturity ? data.maturityDate : null,
      nominee: _clean(data.nominee),
      notes: _clean(draft.notes),
      attachments: [
        if (remotePath != null)
          InvestmentAttachment(
            id: 'inv_att_${now.microsecondsSinceEpoch}',
            name: '$name - Statement',
            path: remotePath,
          ),
      ],
      isFavorite: false,
    );

    try {
      await store.add(investment);
      final syncErr = store.lastSyncError.value;
      if (syncErr != null) {
        await store.remove(investment.id);
        await _rollbackStorageObject(remotePath);
        throw ScanSaveException(syncErr);
      }
    } catch (e) {
      if (e is! ScanSaveException) {
        await store.remove(investment.id);
        await _rollbackStorageObject(remotePath);
      }
      rethrow;
    }

    return ScanSaveOutcome(
      recordId: investment.id,
      displayName: investment.name,
      walletName: 'Investment Wallet',
      encrypted: false,
    );
  }

  // ---- Document-backed wallets (Identity, Document, Insurance, Health,
  //      Banking Account/Statement, User-created custom wallets) -------------

  Future<ScanSaveOutcome> _saveDocumentBacked(
    ScanConfirmDraft draft, {
    required String? imagePath,
    required List<String> pages,
  }) async {
    final uploadPath = await _prepareUploadFile(
      imagePath: imagePath,
      pages: pages,
    );
    String? remotePath;
    if (uploadPath != null) {
      remotePath = await _uploadFile(uploadPath);
    }

    final payload = _buildDocumentPayload(draft, pageCount: pages.length);

    final Document doc;
    try {
      final createFn = createDocumentOverride;
      if (createFn != null) {
        doc = await createFn(
          wallet: draft.wallet,
          name: payload.name,
          category: payload.category,
          recordNumber: payload.recordNumber,
          tags: draft.tags,
          notes: payload.storedNotes,
          expiresAt: payload.expiresAt,
          filePath: remotePath,
          doctorName: payload.doctorName,
          extraColumns: payload.extraColumns,
        );
      } else {
        doc = await DocumentRepository.instance.create(
          wallet: draft.wallet,
          name: payload.name,
          category: payload.category,
          recordNumber: payload.recordNumber,
          tags: draft.tags,
          notes: payload.storedNotes,
          expiresAt: payload.expiresAt,
          filePath: remotePath,
          doctorName: payload.doctorName,
          extraColumns: payload.extraColumns,
        );
      }
    } catch (_) {
      await _rollbackStorageObject(remotePath);
      rethrow;
    }

    if (draft.protectWithBiometrics) {
      await _setProtected(doc.id);
    }

    final isPdf = pages.length > 1 ||
        (doc.filePath?.toLowerCase().endsWith('.pdf') ?? false);
    WalletDetailRepository.instance.addRecord(
      draft.wallet,
      DocumentRecord(
        id: doc.id,
        name: doc.name,
        category: doc.category ?? 'Other',
        icon: isPdf ? Icons.picture_as_pdf_rounded : Icons.image_rounded,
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

    if (payload.expiresAt != null) {
      final reminderDate = _normalizeReminderDate(payload.expiresAt!);
      await _addReminder(
        Reminder(
          id: 'doc-${doc.id}',
          title: doc.name,
          subtitle: draft.walletKind == ScanWalletKind.health
              ? '${draft.wallet} · Appointment'
              : '${draft.wallet} · Expiry',
          category: _reminderCategoryForWallet(draft.wallet),
          priority: ReminderPriority.important,
          date: reminderDate,
        ),
      );
    }

    return ScanSaveOutcome(
      recordId: doc.id,
      displayName: doc.name,
      walletName: draft.wallet,
      encrypted: draft.protectWithBiometrics,
    );
  }

  _DocPayload _buildDocumentPayload(
    ScanConfirmDraft draft, {
    required int pageCount,
  }) {
    final userNotes = draft.notes.trim();

    switch (draft.walletKind) {
      case ScanWalletKind.identity:
        final d = draft.identity!;
        final data = <String, String>{};
        void put(String k, String? v) {
          final c = _clean(v);
          if (c != null) data[k] = c;
        }

        put('name', d.holderName);
        put('number', d.documentNumber);
        put('dob', d.dob);
        if (d.idType.showsGender || _clean(d.gender) != null) {
          put('gender', d.gender);
        }
        if (d.idType.showsFatherName || _clean(d.fatherName) != null) {
          put('fatherName', d.fatherName);
        }
        if (d.idType.showsNationality || _clean(d.nationality) != null) {
          put('nationality', d.nationality);
        }
        if (d.idType.showsVehicleClass || _clean(d.vehicleClass) != null) {
          put('vehicleClass', d.vehicleClass);
        }
        if (d.expiryDate != null) {
          put(
            d.idType == IdentitySubType.licence ? 'validity' : 'expiryDate',
            _dateOnly(d.expiryDate!),
          );
        }
        final extraction = DocumentExtraction(
          documentType: d.idType.docTypeKey,
          data: data,
          userNotes: userNotes,
        );
        final storedNotes = extraction.hasData
            ? extraction.encode()
            : (userNotes.isEmpty ? null : userNotes);

        final dobIso = _parseDobToIsoDate(d.dob);
        final extra = <String, dynamic>{
          'id_type': d.idType.dbValue,
          if (_clean(d.holderName) != null)
            'holder_name': _clean(d.holderName),
          if (_clean(d.issuingAuthority) != null)
            'issuing_authority': _clean(d.issuingAuthority),
          if (_clean(d.placeOfIssue) != null)
            'place_of_issue': _clean(d.placeOfIssue),
          if (d.issueDate != null) 'issue_date': _dateOnly(d.issueDate!),
          'date_of_birth': ?dobIso,
          if (_clean(d.gender) != null) 'gender': _clean(d.gender),
          if (_clean(d.nationality) != null)
            'nationality': _clean(d.nationality),
        };
        return _DocPayload(
          name: draft.displayName,
          category: 'Identity',
          recordNumber: _clean(d.documentNumber),
          expiresAt: d.expiryDate,
          storedNotes: storedNotes,
          extraColumns: extra,
        );

      case ScanWalletKind.document:
        final d = draft.document!;
        final extra = <String, dynamic>{
          if (_clean(d.docType) != null) 'doc_type': _clean(d.docType),
          if (_clean(d.issuedBy) != null) 'issued_by': _clean(d.issuedBy),
          if (d.issueDate != null) 'issue_date': _dateOnly(d.issueDate!),
          if (pageCount > 0) 'page_count': pageCount,
        };
        return _DocPayload(
          name: draft.displayName,
          category: _clean(d.category) ?? 'Other',
          recordNumber: _clean(d.documentNumber),
          expiresAt: d.expiryDate,
          storedNotes: userNotes.isEmpty ? null : userNotes,
          extraColumns: extra.isEmpty ? null : extra,
        );

      case ScanWalletKind.insurance:
        final d = draft.insurance!;
        final data = <String, String>{};
        void put(String k, String? v) {
          final c = _clean(v);
          if (c != null) data[k] = c;
        }

        put('insurer', d.insurer);
        put('policyNumber', d.policyNumber);
        put('policyHolder', d.policyHolder);
        if (d.sumAssured != null) put('sumAssured', _numStr(d.sumAssured!));
        if (d.premiumAmount != null) {
          put('premiumAmount', _numStr(d.premiumAmount!));
        }
        if (d.premiumFrequency != null) {
          put('premiumFrequency', d.premiumFrequency!.label);
        }
        if (d.startDate != null) put('startDate', _dateOnly(d.startDate!));
        if (d.renewalDate != null && d.policyType.showsRenewal) {
          put('renewalDate', _dateOnly(d.renewalDate!));
        }
        if (d.policyType.showsNominee) put('nomineeName', d.nomineeName);
        put('agentName', d.agentName);
        put('agentPhone', d.agentPhone);

        final extraction = DocumentExtraction(
          documentType: 'insurance',
          data: data,
          userNotes: userNotes,
        );
        final storedNotes = extraction.hasData
            ? extraction.encode()
            : (userNotes.isEmpty ? null : userNotes);

        final extra = <String, dynamic>{
          'policy_type': d.policyType.dbValue,
          if (_clean(d.insurer) != null) 'insurer': _clean(d.insurer),
          if (_clean(d.policyHolder) != null)
            'policy_holder': _clean(d.policyHolder),
          if (d.sumAssured != null) 'sum_assured': d.sumAssured,
          if (d.premiumAmount != null) 'premium_amount': d.premiumAmount,
          if (d.premiumFrequency != null)
            'premium_frequency': d.premiumFrequency!.dbValue,
          if (d.startDate != null) 'start_date': _dateOnly(d.startDate!),
          if (d.renewalDate != null && d.policyType.showsRenewal)
            'renewal_date': _dateOnly(d.renewalDate!),
          if (d.policyType.showsNominee && _clean(d.nomineeName) != null)
            'nominee_name': _clean(d.nomineeName),
          if (_clean(d.agentName) != null) 'agent_name': _clean(d.agentName),
          if (_clean(d.agentPhone) != null)
            'agent_phone': _clean(d.agentPhone),
        };
        return _DocPayload(
          name: draft.displayName,
          category: d.policyType.categoryValue,
          recordNumber: _clean(d.policyNumber),
          expiresAt: d.expiryDate,
          storedNotes: storedNotes,
          extraColumns: extra,
        );

      case ScanWalletKind.health:
        final d = draft.health!;
        return _DocPayload(
          name: draft.displayName,
          category: d.documentType,
          recordNumber: null,
          expiresAt: d.nextAppointmentDate,
          storedNotes: userNotes.isEmpty ? null : userNotes,
          doctorName: _clean(d.doctorName),
        );

      case ScanWalletKind.banking:
        final d = draft.bankingAccount!;
        final isAccount = d.kind == BankingRecordKind.account;
        final data = <String, String>{};
        void put(String k, String? v) {
          final c = _clean(v);
          if (c != null) data[k] = c;
        }

        put('bankName', d.bankName);
        put('accountHolder', d.accountHolder);
        put('number', d.accountNumber);
        if (isAccount && d.accountType != null) {
          put('accountType', d.accountType!.label);
        }
        put('ifscCode', d.ifscCode?.toUpperCase());
        if (isAccount) {
          put('branchName', d.branchName);
          put('customerId', d.customerId);
          put('upiId', d.upiId);
          put('nomineeName', d.nomineeName);
        }
        if (d.openedOn != null) {
          put(isAccount ? 'openedOn' : 'statementDate', _dateOnly(d.openedOn!));
        }

        final extraction = DocumentExtraction(
          documentType: null,
          data: data,
          userNotes: userNotes,
        );
        final storedNotes = extraction.hasData
            ? extraction.encode()
            : (userNotes.isEmpty ? null : userNotes);

        final extra = <String, dynamic>{
          if (_clean(d.bankName) != null) 'bank_name': _clean(d.bankName),
          if (_clean(d.accountHolder) != null)
            'account_holder': _clean(d.accountHolder),
          if (_clean(d.accountNumber) != null)
            'account_number': _clean(d.accountNumber),
          if (isAccount && d.accountType != null)
            'account_type': d.accountType!.dbValue,
          if (_clean(d.ifscCode) != null)
            'ifsc_code': _clean(d.ifscCode)!.toUpperCase(),
          if (isAccount && _clean(d.branchName) != null)
            'branch_name': _clean(d.branchName),
          if (isAccount && _clean(d.customerId) != null)
            'customer_id': _clean(d.customerId),
          if (isAccount && _clean(d.upiId) != null) 'upi_id': _clean(d.upiId),
          if (d.openedOn != null) 'opened_on': _dateOnly(d.openedOn!),
          if (isAccount && _clean(d.nomineeName) != null)
            'nominee_name': _clean(d.nomineeName),
        };
        return _DocPayload(
          name: draft.displayName,
          category: d.kind.categoryValue,
          recordNumber: _clean(d.accountNumber),
          expiresAt: null,
          storedNotes: storedNotes,
          extraColumns: extra.isEmpty ? null : extra,
        );

      case ScanWalletKind.custom:
      case ScanWalletKind.property:
      case ScanWalletKind.investment:
        final d = draft.custom;
        return _DocPayload(
          name: draft.displayName,
          category: _clean(d?.category) ?? 'Other',
          recordNumber: _clean(d?.documentNumber),
          expiresAt: d?.expiryDate,
          storedNotes: userNotes.isEmpty ? null : userNotes,
          extraColumns: null, // Custom wallets save the exact same columns as today.
        );
    }
  }

  static String? _clean(String? v) {
    if (v == null) return null;
    final t = v.trim();
    return t.isEmpty ? null : t;
  }

  static String _dateOnly(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  /// Converts DD/MM/YYYY or YYYY-MM-DD DOB strings into Postgres `date` format.
  static String? _parseDobToIsoDate(String? raw) {
    final v = _clean(raw);
    if (v == null) return null;
    final dmy = RegExp(r'^(\d{1,2})[/\-.](\d{1,2})[/\-.](\d{4})$').firstMatch(v);
    if (dmy != null) {
      final day = int.tryParse(dmy.group(1)!);
      final month = int.tryParse(dmy.group(2)!);
      final year = int.tryParse(dmy.group(3)!);
      if (day != null &&
          month != null &&
          year != null &&
          month >= 1 &&
          month <= 12 &&
          day >= 1 &&
          day <= 31) {
        return _dateOnly(DateTime(year, month, day));
      }
    }
    final iso = DateTime.tryParse(v);
    return iso == null ? null : _dateOnly(iso);
  }

  static String _numStr(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toString();

  static DateTime _normalizeReminderDate(DateTime d) {
    final now = DateTime.now();
    final isToday =
        d.year == now.year && d.month == now.month && d.day == now.day;
    if (isToday && now.hour >= 9) {
      return now.add(const Duration(minutes: 1));
    }
    return DateTime(d.year, d.month, d.day, 9, 0);
  }

  static ReminderCategory _reminderCategoryForWallet(String wallet) {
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
}

class _DocPayload {
  const _DocPayload({
    required this.name,
    required this.category,
    required this.recordNumber,
    required this.expiresAt,
    required this.storedNotes,
    this.doctorName,
    this.extraColumns,
  });

  final String name;
  final String category;
  final String? recordNumber;
  final DateTime? expiresAt;
  final String? storedNotes;
  final String? doctorName;
  final Map<String, dynamic>? extraColumns;
}
