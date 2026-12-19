import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/perf/image_decode.dart';
import '../../data/reminder_store.dart';
import '../../l10n/app_localizations.dart';
import '../../models/area_unit.dart';
import '../../models/currency.dart';
import '../../models/property_models.dart';
import '../../models/reminder_models.dart';
import '../../models/wallet_detail_models.dart';
import '../../repositories/document_repository.dart';
import '../../services/app_settings.dart';
import '../../services/document_protection_store.dart';
import '../../services/property_attachment_uploader.dart';
import '../../services/property_store.dart';
import '../../services/vault_guard.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../../utils/indian_number_format.dart';
import '../../utils/share_origin.dart';
import '../../widgets/common/ino_background.dart';
import '../../widgets/common/wallet_media_image.dart';
import '../../widgets/dashboard/fade_slide_in.dart';
import '../../widgets/divine_glass/divine_glass.dart';
import '../../widgets/pressable_scale.dart';
import '../../widgets/property/property_document_picker.dart';
import '../../widgets/wallet_modules/module_kit.dart';
import '../../services/document_pdf_service.dart';
import '../reminders/all_reminders_screen.dart';
import '../share/share_settings_screen.dart';
import '../wallet/document_viewer_screen.dart';
import 'property_attachment_viewer_screen.dart';
import 'property_form_screen.dart';

/// The property dashboard - everything recorded about one property, organised
/// into the same sections the form captured it in.
///
/// Reads live from [PropertyStore], so an edit made here (or a favourite
/// toggled from the list) is reflected the moment it happens. Sections with
/// nothing in them are omitted rather than shown empty.
class PropertyDetailScreen extends StatefulWidget {
  const PropertyDetailScreen({super.key, required this.propertyId});

  final String propertyId;

  @override
  State<PropertyDetailScreen> createState() => _PropertyDetailScreenState();
}

class _PropertyDetailScreenState extends State<PropertyDetailScreen> {
  final _store = PropertyStore.instance;

  @override
  void initState() {
    super.initState();
    _store.addListener(_onChanged);
    DocumentProtectionStore.instance.addListener(_onChanged);
  }

  @override
  void dispose() {
    _store.removeListener(_onChanged);
    DocumentProtectionStore.instance.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Currency get _currency =>
      Currencies.byCode(AppSettings.instance.currency.value);

  Future<void> _edit(Property p) async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => PropertyFormScreen(existing: p)),
    );
  }

  Future<void> _addAttachment(Property p) async {
    final picked = await showPropertyAttachmentsPicker(context);
    if (picked.isEmpty || !mounted) return;

    var pending = picked;
    var totalAttached = 0;

    while (pending.isNotEmpty) {
      if (!mounted) return;
      final progress = ValueNotifier<String>(
        pending.length == 1
            ? 'Uploading document...'
            : 'Uploading 1 of ${pending.length}...',
      );

      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PopScope(
          canPop: false,
          child: AlertDialog(
            content: Row(
              children: [
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: ValueListenableBuilder<String>(
                    valueListenable: progress,
                    builder: (_, label, _) => Text(label),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      PropertyAttachmentUploadResult result;
      try {
        result = await uploadPropertyAttachments(
          pending,
          onProgress: (done, total) {
            if (done < total) {
              progress.value = 'Uploading ${done + 1} of $total...';
            }
          },
        );
      } finally {
        progress.dispose();
        if (mounted && Navigator.of(context, rootNavigator: true).canPop()) {
          Navigator.of(context, rootNavigator: true).pop();
        }
      }

      if (!mounted) return;

      // Persist all succeeded uploads immediately so retries never duplicate them.
      if (result.succeeded.isNotEmpty) {
        final latest = _store.byId(p.id) ?? p;
        final existingIds = {for (final a in latest.attachments) a.id};
        final toAdd = [
          for (final a in result.succeeded)
            if (!existingIds.contains(a.id)) a,
        ];
        if (toAdd.isNotEmpty) {
          final updated =
              latest.copyWith(attachments: [...latest.attachments, ...toAdd]);
          await _store.update(updated);
          totalAttached += toAdd.length;
        }
      }

      if (!mounted) return;

      if (!result.hasFailures) {
        showModuleToast(
          context,
          totalAttached == 1
              ? 'Document attached successfully'
              : '$totalAttached documents attached successfully',
        );
        return;
      }

      // Partial or full failure: never report silent success; allow retrying
      // ONLY the failed documents without duplicating already-attached ones.
      final retry = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('Some documents failed to upload'),
          content: Text(
            totalAttached > 0
                ? '$totalAttached attached, ${result.failed.length} failed to upload. '
                    'Retry the failed documents without duplicating uploaded ones?'
                : '${result.failed.length} document${result.failed.length == 1 ? '' : 's'} '
                    'failed to upload. Check your connection and try again.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Close'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Retry failed'),
            ),
          ],
        ),
      );

      if (retry != true) {
        // User gave up on remaining failed items: clean up their temp crop files.
        cleanupTempCropFiles(result.failed.map((a) => a.path));
        return;
      }
      pending = result.failed;
    }
  }

  DocumentRecord _docRecordForAttachment(PropertyAttachment a) {
    final l10n = AppLocalizations.of(context);
    final now = a.addedAt ?? DateTime.now();
    return DocumentRecord(
      id: a.linkedDocumentId ?? a.id,
      name: a.name,
      category: a.kind.localizedLabel(l10n),
      icon: a.isImage ? Icons.image_rounded : Icons.description_rounded,
      uploadedAt: now,
      updatedAt: now,
      status: DocumentStatus.active,
      filePath: a.path,
      notes: null,
      tags: const [],
      isFavorite: false,
    );
  }

  Future<void> _openAttachment(Property p, PropertyAttachment a) async {
    final l10n = AppLocalizations.of(context);
    final isProtected = a.isBiometricProtected ||
        DocumentProtectionStore.instance.isProtected(a.id);

    if (isProtected) {
      final unlocked = await VaultGuard.instance.ensureUnlocked(
        context,
        reason: l10n.t('authProtectedDocReason'),
        title: l10n.t('verifyIdentity'),
      );
      if (!unlocked || !mounted) return;
    }

    DocumentRecord? record;
    if (a.linkedDocumentId != null) {
      try {
        final doc = await DocumentRepository.instance.getById(
          a.linkedDocumentId!,
          wallet: 'Property Wallet',
        );
        if (doc != null) {
          record = DocumentRecord(
            id: doc.id,
            name: doc.name,
            category: doc.category ?? a.kind.localizedLabel(l10n),
            icon: a.isImage ? Icons.image_rounded : Icons.description_rounded,
            uploadedAt: doc.createdAt,
            updatedAt: doc.updatedAt,
            status: DocumentStatus.active,
            filePath: doc.filePath ?? a.path,
            notes: doc.notes,
            doctorName: doc.doctorName,
            expiresAt: doc.expiresAt,
            recordNumber: doc.recordNumber,
            tags: doc.tags,
            isFavorite: doc.isFavorite,
          );
        }
      } catch (_) {}
    }

    record ??= _docRecordForAttachment(a);

    if (record.filePath != null && record.filePath!.isNotEmpty) {
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => DocumentViewerScreen(
            record: record!,
            walletName: 'Property Wallet',
            accent: [
              AppColors.primaryGreen,
              AppColors.skyBrandSecondary,
            ],
            protected: isProtected,
          ),
        ),
      );
      return;
    }

    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PropertyAttachmentViewerScreen(
          propertyId: p.id,
          attachment: a,
        ),
      ),
    );
  }

  Future<void> _showAttachmentOptions(
      Property p, PropertyAttachment a) async {
    final l10n = AppLocalizations.of(context);
    final palette = AppPalette.of(context);
    final isProtected = a.isBiometricProtected ||
        DocumentProtectionStore.instance.isProtected(a.id);

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            color: palette.surface,
            borderRadius: const BorderRadius.vertical(
              top: Radius.circular(AppRadius.large),
            ),
          ),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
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
                const SizedBox(height: AppSpacing.xs),
                ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: Icon(a.kind.icon, color: AppColors.primaryGreen),
                  title: Text(a.name,
                      style: AppText.title.copyWith(color: palette.textPrimary)),
                  subtitle: Text(a.kind.localizedLabel(l10n),
                      style:
                          AppText.caption.copyWith(color: palette.textSecondary)),
                ),
                const Divider(height: 1),
                ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const Icon(Icons.visibility_rounded,
                      color: Color(0xFF0891B2)),
                  title: const Text('Open / View Document'),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _openAttachment(p, a);
                  },
                ),
                ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: Icon(
                    isProtected
                        ? Icons.lock_open_rounded
                        : Icons.fingerprint_rounded,
                    color:
                        isProtected ? AppColors.warning : AppColors.primaryGreen,
                  ),
                  title: Text(isProtected
                      ? 'Remove Biometric Lock'
                      : 'Protect with Biometrics'),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _toggleProtection(p, a);
                  },
                ),
                if (a.path != null && a.path!.isNotEmpty) ...[
                  ListTile(
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    leading: const Icon(Icons.qr_code_2_rounded,
                        color: Color(0xFF0284C7)),
                    title: Text(l10n.t('shareViaQr').isNotEmpty
                        ? l10n.t('shareViaQr')
                        : 'Share via QR'),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _shareAttachmentViaQr(a);
                    },
                  ),
                  ListTile(
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    leading: const Icon(Icons.picture_as_pdf_rounded,
                        color: Color(0xFFEF4444)),
                    title: Text(l10n.t('shareAsPdf').isNotEmpty
                        ? l10n.t('shareAsPdf')
                        : 'Share as PDF'),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _shareAttachmentAsPdf(a);
                    },
                  ),
                ],
                ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const Icon(Icons.delete_outline_rounded,
                      color: AppColors.critical),
                  title: const Text('Remove Document',
                      style: TextStyle(color: AppColors.critical)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _deleteAttachment(p, a);
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _toggleProtection(Property p, PropertyAttachment a) async {
    final isProtected = a.isBiometricProtected ||
        DocumentProtectionStore.instance.isProtected(a.id);

    final ok = await VaultGuard.instance.ensureUnlocked(
      context,
      reason: isProtected
          ? 'Authenticate to unlock this document'
          : 'Authenticate to protect this document with biometrics',
      title: 'Biometric Verification',
    );
    if (!ok || !mounted) return;

    final next = !isProtected;
    await DocumentProtectionStore.instance.setProtected(a.id, next);

    final updated = p.copyWith(
      attachments: p.attachments
          .map((att) => att.id == a.id
              ? att.copyWith(isBiometricProtected: next)
              : att)
          .toList(),
    );
    await _store.update(updated);

    if (mounted) {
      showModuleToast(
        context,
        next
            ? 'Biometric protection enabled'
            : 'Biometric protection removed',
      );
    }
  }

  Future<void> _shareAttachmentViaQr(PropertyAttachment a) async {
    final record = _docRecordForAttachment(a);
    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ShareSettingsScreen(documents: [record]),
      ),
    );
  }

  Future<void> _shareAttachmentAsPdf(PropertyAttachment a) async {
    final l10n = AppLocalizations.of(context);
    final record = _docRecordForAttachment(a);
    final origin = shareOrigin(context);

    showModuleToast(
      context,
      l10n.t('preparingPdf').isNotEmpty
          ? l10n.t('preparingPdf')
          : 'Preparing PDF...',
    );

    final success = await DocumentPdfService.instance.shareDocumentAsPdf(
      record,
      sharePositionOrigin: origin,
    );

    if (!success && mounted) {
      showModuleToast(context, 'Unable to share as PDF', error: true);
    }
  }

  Future<void> _deleteAttachment(Property p, PropertyAttachment a) async {
    final l10n = AppLocalizations.of(context);
    final ok = await confirmDestructive(
      context,
      title: 'Remove Document',
      message: 'Remove "${a.name}" from this property?',
      confirmLabel: l10n.t('delete'),
    );
    if (!ok || !mounted) return;

    final updated = p.copyWith(
      attachments: p.attachments.where((att) => att.id != a.id).toList(),
    );
    await _store.update(updated);
    await DocumentProtectionStore.instance.setProtected(a.id, false);

    if (mounted) {
      showModuleToast(context, 'Document removed');
    }
  }

  Future<void> _delete(Property p) async {
    final l10n = AppLocalizations.of(context);
    final ok = await confirmDestructive(
      context,
      title: l10n.t('deletePropertyQ'),
      message: l10n.t('deletePropertyBody').replaceAll('{name}', p.name),
      confirmLabel: l10n.t('delete'),
    );
    if (!ok || !mounted) return;
    final reminderId = 'prop-${p.id}';
    final match = ReminderStore.instance.active
        .where((r) => r.id == reminderId)
        .firstOrNull;
    if (match != null) {
      ReminderStore.instance.remove(match);
    }
    await _store.remove(p.id);
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  bool _isValidGoogleMapsUrl(String url) {
    final clean = url.trim();
    return clean.startsWith('https://maps.app.goo.gl/') ||
        clean.startsWith('https://maps.google.com/') ||
        clean.startsWith('https://www.google.com/maps/');
  }

  Future<void> _openMaps(String url) async {
    final clean = url.trim();
    if (!_isValidGoogleMapsUrl(clean)) {
      showModuleToast(context, AppLocalizations.of(context).t('invalidMapsLink'),
          error: true);
      return;
    }
    final uri = Uri.parse(clean);
    try {
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalNonBrowserApplication,
      );
      if (!launched) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    } catch (_) {
      try {
        await launchUrl(uri, mode: LaunchMode.platformDefault);
      } catch (_) {
        if (!mounted) return;
        showModuleToast(
            context, AppLocalizations.of(context).t('couldNotOpenMapsLink'),
            error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final p = _store.byId(widget.propertyId);

    // The property can vanish underneath us (deleted from another screen).
    if (p == null) {
      return Scaffold(
        backgroundColor: palette.bg,
        body: SafeArea(
          child: Center(
            child: Text(l10n.t('propertyNoLongerAvailable'),
                style: AppText.body.copyWith(color: palette.textSecondary)),
          ),
        ),
      );
    }

    final currency = _currency;
    final appreciation = p.appreciation;
    final gain = p.gain;

    final glass = divineGlassEnabled(context);
    return Scaffold(
      backgroundColor: palette.bg,
      body: InoBackground(
        showDots: false,
        sky: glass,
        child: SafeArea(
          // Frosted ModuleHeader paints under the status bar itself.
          top: !glass,
          bottom: false,
          child: Column(
            children: [
              ModuleHeader(
                title: p.name,
                subtitle: p.locationLine.isEmpty
                    ? p.type.localizedLabel(l10n)
                    : '${p.type.localizedLabel(l10n)} · ${p.locationLine}',
                actions: [
                  ModuleIconButton(
                    icon: p.isFavorite
                        ? Icons.star_rounded
                        : Icons.star_outline_rounded,
                    color: p.isFavorite ? AppColors.warning : null,
                    tooltip: l10n.t('favorite'),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _store.toggleFavorite(p.id);
                    },
                  ),
                  ModuleIconButton(
                    icon: Icons.edit_rounded,
                    tooltip: l10n.t('edit'),
                    onTap: () => _edit(p),
                  ),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, AppSpacing.md, 16, 40),
                  children: [
              // ---- Hero: photo + status ----
              FadeSlideIn(child: _HeroCard(property: p)),
              const SizedBox(height: AppSpacing.md),

              // ---- Valuation ----
              FadeSlideIn(
                delay: const Duration(milliseconds: 40),
                child: _ValuationCard(
                  l10n: l10n,
                  property: p,
                  currency: currency,
                  appreciation: appreciation,
                  gain: gain,
                ),
              ),
              const SizedBox(height: AppSpacing.md),

              // ---- Quick facts ----
              FadeSlideIn(
                delay: const Duration(milliseconds: 70),
                child: Row(
                  children: [
                    Expanded(
                      child: StatTile(
                        value: p.area == null
                            ? '—'
                            : '${_trim(p.area!)} ${p.areaUnit.shortLabel}',
                        label: l10n.t('area'),
                        icon: Icons.square_foot_rounded,
                        accent: const Color(0xFF0D9488),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: StatTile(
                        value: p.rentalIncome == null
                            ? '—'
                            : moneyWords(p.rentalIncome!, currency),
                        label: l10n.t('rentPerMonth'),
                        icon: Icons.payments_rounded,
                        accent: AppColors.success,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: StatTile(
                        value: p.annualCost > 0
                            ? moneyWords(p.annualCost, currency)
                            : '—',
                        label: l10n.t('costPerYear'),
                        icon: Icons.receipt_long_rounded,
                        accent: AppColors.warning,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.md),

              // ---- Location ----
              if (_hasLocation(p)) ...[
                FadeSlideIn(
                  delay: const Duration(milliseconds: 100),
                  child: ModuleSection(
                    title: l10n.t('location'),
                    icon: Icons.place_rounded,
                    accent: AppColors.aquaPrimary,
                    children: [
                      DetailRow(label: l10n.t('address'), value: p.address),
                      DetailRow(label: l10n.t('city'), value: p.city),
                      DetailRow(label: l10n.t('stateRegion'), value: p.state),
                      DetailRow(label: l10n.t('country'), value: p.country),
                      DetailRow(label: l10n.t('pinCode'), value: p.pinCode),
                      DetailRow(
                        label: l10n.t('maps'),
                        value: (p.mapsUrl ?? '').trim().isEmpty
                            ? l10n.t('noLocationAdded')
                            : p.mapsUrl,
                        copyable: (p.mapsUrl ?? '').trim().isNotEmpty,
                        copyMessage: l10n.t('locationLinkCopied'),
                        onTap: (p.mapsUrl ?? '').trim().isNotEmpty
                            ? () => _openMaps(p.mapsUrl!)
                            : null,
                        valueColor: (p.mapsUrl ?? '').trim().isNotEmpty
                            ? AppColors.primaryGreen
                            : null,
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      ElevatedButton.icon(
                        onPressed: (p.mapsUrl ?? '').trim().isNotEmpty
                            ? () => _openMaps(p.mapsUrl!)
                            : null,
                        icon: const Text('📍', style: TextStyle(fontSize: 16)),
                        label: Text(
                          l10n.t('openInGoogleMaps'),
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13.5,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primaryGreen,
                          foregroundColor: Colors.white,
                          disabledBackgroundColor:
                              palette.border.withValues(alpha: 0.3),
                          disabledForegroundColor: palette.textFaint,
                          minimumSize: const Size.fromHeight(46),
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(AppRadius.button),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
              ],

              // ---- Ownership ----
              if (_hasOwnership(p)) ...[
                FadeSlideIn(
                  delay: const Duration(milliseconds: 130),
                  child: ModuleSection(
                    title: l10n.t('ownership'),
                    icon: Icons.badge_rounded,
                    accent: const Color(0xFF9B6DE0),
                    children: [
                      DetailRow(label: l10n.t('owner'), value: p.ownerName),
                      DetailRow(
                        label: l10n.t('ownershipShare'),
                        value: p.ownershipPercent == null
                            ? null
                            : '${_trim(p.ownershipPercent!)}%',
                      ),
                      DetailRow(
                        label: l10n.t('registrationNo'),
                        value: p.registrationNumber,
                        copyable: true,
                        monospace: true,
                      ),
                      DetailRow(
                        label: l10n.t('registeredOn'),
                        value: p.registrationDate == null
                            ? null
                            : formatModuleDate(p.registrationDate!),
                      ),
                      for (final c in p.coOwners)
                        DetailRow(
                          label: c.relationship == null
                              ? l10n.t('coOwner')
                              : '${l10n.t('coOwner')} · ${c.relationship}',
                          value: c.sharePercent == null
                              ? c.name
                              : '${c.name} (${_trim(c.sharePercent!)}%)',
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
              ],

              // ---- Legal ----
              if (_hasLegal(p)) ...[
                FadeSlideIn(
                  delay: const Duration(milliseconds: 160),
                  child: ModuleSection(
                    title: l10n.t('legalDetails'),
                    icon: Icons.gavel_rounded,
                    accent: const Color(0xFFF5704A),
                    children: [
                      DetailRow(label: l10n.t('nominee'), value: p.nomineeName),
                      DetailRow(
                          label: l10n.t('relationship'),
                          value: p.nomineeRelationship),
                      DetailRow(
                        label: l10n.t('legalHeirs'),
                        value:
                            p.legalHeirs.isEmpty ? null : p.legalHeirs.join(', '),
                      ),
                      DetailRow(label: l10n.t('will'), value: p.willDetails),
                      DetailRow(
                        label: l10n.t('propertyTaxId'),
                        value: p.taxId,
                        copyable: true,
                        monospace: true,
                      ),
                      DetailRow(
                          label: l10n.t('encumbrance'), value: p.encumbrance),
                      if (p.hasLoan) ...[
                        DetailRow(
                            label: l10n.t('loanProvider'),
                            value: p.loanProvider),
                        DetailRow(
                          label: l10n.t('outstandingLoan'),
                          value: p.outstandingLoan == null
                              ? null
                              : money(p.outstandingLoan!, currency),
                          valueColor: AppColors.critical,
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
              ],

              // ---- Financial ----
              if (_hasFinancial(p)) ...[
                FadeSlideIn(
                  delay: const Duration(milliseconds: 190),
                  child: ModuleSection(
                    title: l10n.t('financial'),
                    icon: Icons.payments_rounded,
                    accent: AppColors.success,
                    children: [
                      DetailRow(
                        label: l10n.t('emiPerMonth'),
                        value: p.emi == null ? null : money(p.emi!, currency),
                      ),
                      DetailRow(
                        label: l10n.t('rentalIncomePerMonth'),
                        value: p.rentalIncome == null
                            ? null
                            : money(p.rentalIncome!, currency),
                        valueColor: AppColors.success,
                      ),
                      DetailRow(
                        label: l10n.t('annualPropertyTax'),
                        value: p.annualTax == null
                            ? null
                            : money(p.annualTax!, currency),
                      ),
                      DetailRow(
                        label: l10n.t('maintenancePerYear'),
                        value: p.maintenanceCharges == null
                            ? null
                            : money(p.maintenanceCharges!, currency),
                      ),
                      DetailRow(
                        label: l10n.t('otherExpensesPerYear'),
                        value: p.otherExpenses == null
                            ? null
                            : money(p.otherExpenses!, currency),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
              ],

              // ---- Documents ----
              FadeSlideIn(
                delay: const Duration(milliseconds: 220),
                child: ModuleSection(
                  title: l10n.t('documents'),
                  icon: Icons.folder_copy_rounded,
                  accent: const Color(0xFF0891B2),
                  trailing: ModuleIconButton(
                    icon: Icons.add_rounded,
                    size: 34,
                    tooltip: l10n.t('attach'),
                    onTap: () => _addAttachment(p),
                  ),
                  children: [
                    if (p.attachments.isEmpty)
                      GestureDetector(
                        onTap: () => _addAttachment(p),
                        child: PressableScale(
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                                vertical: 16, horizontal: 16),
                            decoration: BoxDecoration(
                              color:
                                  palette.surfaceVariant.withValues(alpha: 0.5),
                              borderRadius:
                                  BorderRadius.circular(AppRadius.card),
                              border: Border.all(
                                color: palette.border,
                                style: BorderStyle.solid,
                              ),
                            ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 42,
                                height: 42,
                                decoration: BoxDecoration(
                                  color: const Color(0xFF0891B2)
                                      .withValues(alpha: 0.12),
                                  shape: BoxShape.circle,
                                ),
                                alignment: Alignment.center,
                                child: const Icon(
                                  Icons.add_photo_alternate_rounded,
                                  color: Color(0xFF0891B2),
                                  size: 22,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                'No documents attached yet',
                                style: AppText.body.copyWith(
                                  color: palette.textPrimary,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13.5,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Tap to scan, upload from gallery, or link from vault',
                                style: AppText.caption.copyWith(
                                  color: palette.textFaint,
                                  fontSize: 11.5,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                    else
                      for (final a in p.attachments)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: _PropertyDocumentTile(
                            attachment: a,
                            onTap: () => _openAttachment(p, a),
                            onOptions: () => _showAttachmentOptions(p, a),
                          ),
                        ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.md),

              // ---- Reminder ----
              if (p.reminderDate != null ||
                  (p.reminderNote ?? '').isNotEmpty) ...[
                FadeSlideIn(
                  delay: const Duration(milliseconds: 240),
                  child: ModuleSection(
                    title: l10n.t('reminder'),
                    icon: Icons.alarm_rounded,
                    accent: AppColors.warning,
                    trailing: PressableScale(
                      pressedScale: 0.95,
                      child: GestureDetector(
                        onTap: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const AllRemindersScreen(
                                initialFilter: ReminderFilterKind.property,
                              ),
                            ),
                          );
                        },
                        behavior: HitTestBehavior.opaque,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                l10n.t('viewInReminders'),
                                style: AppText.caption.copyWith(
                                  color: AppColors.primaryGreen,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 11.5,
                                ),
                              ),
                              const SizedBox(width: 3),
                              Icon(
                                Icons.arrow_forward_ios_rounded,
                                size: 11,
                                color: AppColors.primaryGreen,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    children: [
                      if (p.reminderDate != null) ...[
                        DetailRow(
                          label: l10n.t('reminderDate'),
                          value:
                              '${formatModuleDate(p.reminderDate!)} · ${reminderTimeLabel(p.reminderDate!)}',
                          icon: Icons.event_rounded,
                        ),
                      ],
                      if ((p.reminderNote ?? '').isNotEmpty)
                        Container(
                          margin: const EdgeInsets.only(top: 6),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppColors.warning.withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(AppRadius.chip),
                            border: Border.all(
                              color: AppColors.warning.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.notifications_active_rounded,
                                size: 17,
                                color: AppColors.warning,
                              ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Text(
                                  p.reminderNote!,
                                  style: AppText.caption.copyWith(
                                    color: palette.textPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
              ],

              // ---- Notes ----
              if ((p.notes ?? '').isNotEmpty) ...[
                FadeSlideIn(
                  delay: const Duration(milliseconds: 250),
                  child: ModuleSection(
                    title: l10n.t('notes'),
                    icon: Icons.sticky_note_2_rounded,
                    accent: const Color(0xFF64748B),
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Text(
                          p.notes!,
                          style: AppText.body.copyWith(
                            color: palette.textPrimary,
                            height: 1.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
              ],

              // ---- Danger zone ----
              FadeSlideIn(
                delay: const Duration(milliseconds: 280),
                child: TextButton.icon(
                  onPressed: () => _delete(p),
                  icon: const Icon(Icons.delete_outline_rounded, size: 19),
                  label: Text(l10n.t('deleteProperty')),
                  style: TextButton.styleFrom(
                    foregroundColor: AppColors.critical,
                    minimumSize: const Size.fromHeight(48),
                  ),
                ),
              ),
            ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static bool _hasLocation(Property p) => [
        p.address,
        p.city,
        p.state,
        p.country,
        p.pinCode,
        p.mapsUrl
      ].any((v) => (v ?? '').isNotEmpty);

  static bool _hasOwnership(Property p) =>
      (p.ownerName ?? '').isNotEmpty ||
      (p.registrationNumber ?? '').isNotEmpty ||
      p.ownershipPercent != null ||
      p.registrationDate != null ||
      p.coOwners.isNotEmpty;

  static bool _hasLegal(Property p) =>
      (p.nomineeName ?? '').isNotEmpty ||
      (p.willDetails ?? '').isNotEmpty ||
      (p.taxId ?? '').isNotEmpty ||
      (p.encumbrance ?? '').isNotEmpty ||
      p.legalHeirs.isNotEmpty ||
      p.hasLoan;

  static bool _hasFinancial(Property p) =>
      p.emi != null ||
      p.annualTax != null ||
      p.maintenanceCharges != null ||
      p.rentalIncome != null ||
      p.otherExpenses != null;

  /// Drops a pointless ".0" from whole numbers.
  static String _trim(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toString();
}

/// The photo hero with the status pill and type badge over it.
class _HeroCard extends StatelessWidget {
  const _HeroCard({required this.property});

  final Property property;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final path = property.imagePath;
    // No `existsSync()` here — that was a blocking disk stat on the UI thread
    // every build. `errorBuilder` already renders the same fallback when the
    // file has been moved or deleted.
    final has = path != null && path.isNotEmpty;
    final accent = property.status.color;
    return Container(
      height: 190,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: palette.border),
        boxShadow: palette.cardShadow,
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (has)
            WalletMediaImage(
              path: path,
              fit: BoxFit.cover,
              // Bound the decode to the 190px band this actually paints into.
              // Passing only the height keeps the aspect ratio intact.
              cacheHeight: context.decodeWidthFor(190),
              fallback: _fallback(context, accent),
            )
          else
            _fallback(context, accent),
          // A bottom scrim so the pills stay legible over any photo.
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 84,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.black.withValues(alpha: 0),
                    Colors.black.withValues(alpha: 0.55),
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            left: 14,
            right: 14,
            bottom: 12,
            child: Row(
              children: [
                _GlassPill(
                  icon: property.type.icon,
                  label: property.type.localizedLabel(l10n),
                ),
                const SizedBox(width: 8),
                _GlassPill(
                  icon: property.status.icon,
                  label: property.status.localizedLabel(l10n),
                  accent: accent,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _fallback(BuildContext context, Color accent) => Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              accent.withValues(alpha: 0.34),
              accent.withValues(alpha: 0.12),
            ],
          ),
        ),
        alignment: Alignment.center,
        child: Icon(
          property.type.icon,
          size: 54,
          color: Colors.white.withValues(alpha: 0.92),
        ),
      );
}

class _GlassPill extends StatelessWidget {
  const _GlassPill({required this.icon, required this.label, this.accent});

  final IconData icon;
  final String label;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.90),
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: accent ?? AppColors.textDark),
          const SizedBox(width: 5),
          Text(
            label,
            style: AppText.label.copyWith(color: AppColors.textDark),
          ),
        ],
      ),
    );
  }
}

/// Purchase price → current value, with the gain rendered as a progress bar so
/// the appreciation is felt, not just read.
class _ValuationCard extends StatelessWidget {
  const _ValuationCard({
    required this.l10n,
    required this.property,
    required this.currency,
    required this.appreciation,
    required this.gain,
  });

  final AppLocalizations l10n;
  final Property property;
  final Currency currency;
  final double? appreciation;
  final double? gain;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final up = (appreciation ?? 0) >= 0;
    final positiveColor =
        palette.isDark ? AppColors.positive : const Color(0xFF15803D);
    final color = up ? positiveColor : AppColors.critical;
    // The bar shows the purchase price as a share of the current value, so a
    // gain leaves visible headroom. Capped at 1 for a loss.
    final ratio = (property.purchasePrice == null ||
            property.currentValue == null ||
            property.currentValue! <= 0)
        ? null
        : (property.purchasePrice! / property.currentValue!).clamp(0.0, 1.0);

    return ModuleSection(
      title: l10n.t('valuation'),
      icon: Icons.trending_up_rounded,
      accent: color,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(l10n.t('currentValue'),
                      style: AppText.caption
                          .copyWith(color: palette.textSecondary)),
                  const SizedBox(height: 2),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      property.currentValue == null
                          ? l10n.t('notSet')
                          : money(property.currentValue!, currency),
                      style: AppText.headline.copyWith(
                        color: property.currentValue == null
                            ? palette.textFaint
                            : palette.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (appreciation != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                  border: Border.all(color: color.withValues(alpha: 0.35)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      up
                          ? Icons.arrow_upward_rounded
                          : Icons.arrow_downward_rounded,
                      size: 13,
                      color: color,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      '${(appreciation!.abs() * 100).toStringAsFixed(1)}%',
                      style: AppText.label.copyWith(color: color),
                    ),
                  ],
                ),
              ),
          ],
        ),
        if (ratio != null) ...[
          const SizedBox(height: AppSpacing.sm),
          ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.pill),
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: ratio),
              duration: const Duration(milliseconds: 700),
              curve: Curves.easeOutCubic,
              builder: (context, v, _) => Stack(
                children: [
                  Container(height: 8, color: color.withValues(alpha: 0.18)),
                  FractionallySizedBox(
                    widthFactor: v,
                    child: Container(
                      height: 8,
                      decoration: BoxDecoration(
                        gradient: AppColors.brandGradient,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 6),
        DetailRow(
          label: l10n.t('purchasePrice'),
          value: property.purchasePrice == null
              ? null
              : money(property.purchasePrice!, currency),
        ),
        DetailRow(
          label: l10n.t('purchasedOn'),
          value: property.purchaseDate == null
              ? null
              : formatModuleDate(property.purchaseDate!),
        ),
        DetailRow(
          label: up ? l10n.t('gain') : l10n.t('loss'),
          value: gain == null ? null : money(gain!.abs(), currency),
          valueColor: color,
        ),
      ],
    );
  }
}

class _PropertyDocumentTile extends StatelessWidget {
  const _PropertyDocumentTile({
    required this.attachment,
    required this.onTap,
    required this.onOptions,
  });

  final PropertyAttachment attachment;
  final VoidCallback onTap;
  final VoidCallback onOptions;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final isProtected = attachment.isBiometricProtected ||
        DocumentProtectionStore.instance.isProtected(attachment.id);

    final isImg = attachment.isImage;
    final isPdf = attachment.isPdf;

    final color = isPdf
        ? const Color(0xFFE11D48)
        : isImg
            ? const Color(0xFF0284C7)
            : const Color(0xFF0891B2);

    final icon = isPdf
        ? Icons.picture_as_pdf_rounded
        : isImg
            ? Icons.image_rounded
            : attachment.kind.icon;

    return GestureDetector(
      onTap: onTap,
      onLongPress: onOptions,
      child: PressableScale(
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
          decoration: BoxDecoration(
            color: palette.surfaceVariant.withValues(alpha: 0.65),
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(
              color: isProtected
                  ? AppColors.primaryGreen.withValues(alpha: 0.45)
                  : palette.border,
              width: isProtected ? 1.4 : 1.0,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: Icon(icon, color: color, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            attachment.name,
                            style: AppText.body.copyWith(
                              color: palette.textPrimary,
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isProtected) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 1.5),
                            decoration: BoxDecoration(
                              color: AppColors.primaryGreen
                                  .withValues(alpha: 0.15),
                              borderRadius:
                                  BorderRadius.circular(AppRadius.pill),
                              border: Border.all(
                                color: AppColors.primaryGreen
                                    .withValues(alpha: 0.5),
                                width: 1,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.lock_rounded,
                                    size: 10, color: AppColors.primaryGreen),
                                const SizedBox(width: 2.5),
                                Text(
                                  'Locked',
                                  style: TextStyle(
                                    color: AppColors.primaryGreen,
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                  Text(
                    [
                      attachment.kind.localizedLabel(l10n),
                      if (attachment.formattedSize != null)
                        attachment.formattedSize!,
                      if (attachment.linkedDocumentId != null) 'Vault Linked',
                    ].join(' · '),
                    style: AppText.caption.copyWith(
                      color: palette.textSecondary,
                      fontSize: 11.5,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            IconButton(
              icon: Icon(Icons.more_vert_rounded,
                  size: 20, color: palette.textSecondary),
              tooltip: 'Options',
              onPressed: onOptions,
              visualDensity: VisualDensity.compact,
            ),
          ],
        ),
      ),
    ),
  );
}
}

