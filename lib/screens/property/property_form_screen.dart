import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/reminder_store.dart';
import '../../l10n/app_localizations.dart';
import '../../models/area_unit.dart';
import '../../models/currency.dart';
import '../../models/property_models.dart';
import '../../models/reminder_models.dart';
import '../../services/app_settings.dart';
import '../../services/property_attachment_uploader.dart';
import '../../services/property_store.dart';
import '../../services/reminder_scheduler.dart';
import '../../services/wallet_media_sync.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../../widgets/common/ino_background.dart';
import '../../widgets/common/ino_time_picker.dart';
import '../../widgets/common/liquid_glass.dart';
import '../../widgets/common/save_consent_sheet.dart';
import '../../widgets/dashboard/fade_slide_in.dart';
import '../../widgets/divine_glass/divine_glass.dart';
import '../../widgets/property/property_document_picker.dart';
import '../../widgets/wallet_modules/module_kit.dart';

/// Add / edit a property.
///
/// One long form, but broken into the six sections of the brief - Basics,
/// Location, Ownership, Legal, Financial, Notes - each in its own card so the
/// screen reads as a checklist rather than a wall of inputs. Only the property
/// name is required; everything else can be filled in whenever the user has it.
class PropertyFormScreen extends StatefulWidget {
  const PropertyFormScreen({super.key, this.existing});

  /// When set the form edits this property instead of creating a new one.
  final Property? existing;

  @override
  State<PropertyFormScreen> createState() => _PropertyFormScreenState();
}

enum _PropertyOptionalSection {
  location,
  ownership,
  legal,
  financial,
  reminder,
  notes,
}

class _PropertyFormScreenState extends State<PropertyFormScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameFieldKey = GlobalKey();
  final _store = PropertyStore.instance;
  final Set<_PropertyOptionalSection> _expandedSections = {};

  // Basics
  final _name = TextEditingController();
  final _purchasePrice = TextEditingController();
  final _currentValue = TextEditingController();
  final _area = TextEditingController();
  PropertyType _type = PropertyType.house;
  PropertyStatus _status = PropertyStatus.owned;
  AreaUnit _areaUnit = AreaUnit.squareFeet;
  DateTime? _purchaseDate;
  String? _imagePath;

  // Location
  final _country = TextEditingController();
  final _state = TextEditingController();
  final _city = TextEditingController();
  final _address = TextEditingController();
  final _pin = TextEditingController();
  final _maps = TextEditingController();

  // Ownership
  final _owner = TextEditingController();
  final _ownership = TextEditingController();
  final _regNumber = TextEditingController();
  DateTime? _regDate;
  List<CoOwner> _coOwners = [];

  // Legal
  final _will = TextEditingController();
  final _nominee = TextEditingController();
  final _nomineeRelation = TextEditingController();
  final _heirs = TextEditingController();
  final _taxId = TextEditingController();
  final _encumbrance = TextEditingController();
  final _loanProvider = TextEditingController();
  final _outstanding = TextEditingController();
  bool _hasLoan = false;

  // Financial
  final _emi = TextEditingController();
  final _annualTax = TextEditingController();
  final _maintenance = TextEditingController();
  final _rent = TextEditingController();
  final _otherExpenses = TextEditingController();

  // Notes & Reminders
  final _notes = TextEditingController();
  final _reminder = TextEditingController();
  DateTime? _reminderDate;
  TimeOfDay? _reminderTime;

  List<PropertyAttachment> _attachments = [];
  bool _saving = false;

  bool get _isEdit => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final p = widget.existing;
    if (p == null) return;
    _name.text = p.name;
    _type = p.type;
    _status = p.status;
    _imagePath = p.imagePath;
    _purchaseDate = p.purchaseDate;
    _purchasePrice.text = _numText(p.purchasePrice);
    _currentValue.text = _numText(p.currentValue);
    _area.text = _numText(p.area);
    _areaUnit = p.areaUnit;
    _country.text = p.country ?? '';
    _state.text = p.state ?? '';
    _city.text = p.city ?? '';
    _address.text = p.address ?? '';
    _pin.text = p.pinCode ?? '';
    _maps.text = p.mapsUrl ?? '';
    _owner.text = p.ownerName ?? '';
    _ownership.text = _numText(p.ownershipPercent);
    _regNumber.text = p.registrationNumber ?? '';
    _regDate = p.registrationDate;
    _coOwners = [...p.coOwners];
    _will.text = p.willDetails ?? '';
    _nominee.text = p.nomineeName ?? '';
    _nomineeRelation.text = p.nomineeRelationship ?? '';
    _heirs.text = p.legalHeirs.join(', ');
    _taxId.text = p.taxId ?? '';
    _encumbrance.text = p.encumbrance ?? '';
    _hasLoan = p.hasLoan;
    _loanProvider.text = p.loanProvider ?? '';
    _outstanding.text = _numText(p.outstandingLoan);
    _emi.text = _numText(p.emi);
    _annualTax.text = _numText(p.annualTax);
    _maintenance.text = _numText(p.maintenanceCharges);
    _rent.text = _numText(p.rentalIncome);
    _otherExpenses.text = _numText(p.otherExpenses);
    _notes.text = p.notes ?? '';
    _reminder.text = p.reminderNote ?? '';
    _reminderDate = p.reminderDate;
    if (p.reminderDate != null) {
      _reminderTime = TimeOfDay(
        hour: p.reminderDate!.hour,
        minute: p.reminderDate!.minute,
      );
    }
    _attachments = [...p.attachments];
  }

  /// Renders a stored number without a trailing ".0" so the field reads the way
  /// the user typed it.
  static String _numText(double? v) {
    if (v == null) return '';
    return v == v.roundToDouble() ? v.toInt().toString() : v.toString();
  }

  @override
  void dispose() {
    for (final c in [
      _name, _purchasePrice, _currentValue, _area, //
      _country, _state, _city, _address, _pin, _maps,
      _owner, _ownership, _regNumber,
      _will, _nominee, _nomineeRelation, _heirs, _taxId, _encumbrance,
      _loanProvider, _outstanding,
      _emi, _annualTax, _maintenance, _rent, _otherExpenses,
      _notes, _reminder,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Currency get _currency =>
      Currencies.byCode(AppSettings.instance.currency.value);

  double? _parse(TextEditingController c) {
    final raw = c.text.trim().replaceAll(',', '');
    if (raw.isEmpty) return null;
    return double.tryParse(raw);
  }

  String? _emptyOrNull(TextEditingController c) {
    final v = c.text.trim();
    return v.isEmpty ? null : v;
  }

  // ---- Actions -------------------------------------------------------------

  Future<void> _pickType() async {
    final l10n = AppLocalizations.of(context);
    final i = await showModulePicker(
      context,
      title: l10n.t('propertyType'),
      labels: [for (final t in PropertyType.values) t.localizedLabel(l10n)],
      icons: [for (final t in PropertyType.values) t.icon],
      selectedIndex: PropertyType.values.indexOf(_type),
    );
    if (i == null || !mounted) return;
    setState(() => _type = PropertyType.values[i]);
  }

  Future<void> _pickStatus() async {
    final l10n = AppLocalizations.of(context);
    final i = await showModulePicker(
      context,
      title: l10n.t('propertyStatus'),
      labels: [for (final s in PropertyStatus.values) s.localizedLabel(l10n)],
      icons: [for (final s in PropertyStatus.values) s.icon],
      colors: [for (final s in PropertyStatus.values) s.color],
      selectedIndex: PropertyStatus.values.indexOf(_status),
    );
    if (i == null || !mounted) return;
    setState(() => _status = PropertyStatus.values[i]);
  }

  Future<void> _pickAreaUnit() async {
    final l10n = AppLocalizations.of(context);
    final i = await showModulePicker(
      context,
      title: l10n.t('areaUnit'),
      labels: [for (final u in AreaUnit.values) u.localizedLabel(l10n)],
      selectedIndex: AreaUnit.values.indexOf(_areaUnit),
    );
    if (i == null || !mounted) return;
    setState(() => _areaUnit = AreaUnit.values[i]);
  }

  Future<void> _pickDate({required bool purchase}) async {
    final picked = await showModuleDatePicker(
      context,
      initial: (purchase ? _purchaseDate : _regDate) ?? DateTime.now(),
      last: DateTime.now(),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (purchase) {
        _purchaseDate = picked;
      } else {
        _regDate = picked;
      }
    });
  }

  Future<void> _pickReminderDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _reminderDate ?? now,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: DateTime(2100),
      builder: (context, child) {
        final palette = AppPalette.of(context);
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: (palette.isDark
                    ? const ColorScheme.dark()
                    : const ColorScheme.light())
                .copyWith(
              primary: AppColors.primaryGreen,
              onPrimary: Colors.white,
              surface: palette.surface,
              onSurface: palette.textPrimary,
            ),
          ),
          child: child!,
        );
      },
    );
    if (picked != null) {
      setState(() {
        _reminderDate = picked;
        _reminderTime ??= const TimeOfDay(hour: 9, minute: 0);
      });
    }
  }

  Future<void> _pickReminderTime() async {
    final now = TimeOfDay.now();
    final picked = await showInoTimePicker(
      context,
      initialTime: _reminderTime ??
          TimeOfDay(hour: (now.hour + 1) % 24, minute: 0),
      title: AppLocalizations.of(context).t('pickTime'),
    );
    if (picked != null) {
      setState(() => _reminderTime = picked);
    }
  }

  void _clearReminderDate() {
    setState(() {
      _reminderDate = null;
      _reminderTime = null;
    });
  }

  Future<void> _addCoOwner() async {
    final result = await showModalBottomSheet<CoOwner>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => const _CoOwnerSheet(),
    );
    if (result == null || !mounted) return;
    setState(() => _coOwners = [..._coOwners, result]);
  }

  void _toggleSection(_PropertyOptionalSection section) {
    HapticFeedback.selectionClick();
    setState(() {
      if (!_expandedSections.remove(section)) {
        _expandedSections.add(section);
      }
    });
  }

  String? _locationSummary() {
    final fields = [_address, _city, _state, _country, _pin, _maps];
    final count = fields.where((c) => c.text.trim().isNotEmpty).length;
    if (count == 0) return null;
    if (count == 1 && _city.text.trim().isNotEmpty) {
      return _city.text.trim();
    }
    return '$count filled';
  }

  String? _ownershipSummary() {
    var count = 0;
    if (_owner.text.trim().isNotEmpty) count++;
    final share = _parse(_ownership);
    if (_ownership.text.trim().isNotEmpty && share != 100) count++;
    if (_regNumber.text.trim().isNotEmpty) count++;
    if (_regDate != null) count++;
    if (_coOwners.isNotEmpty) count++;
    if (count == 0) return null;
    return '$count filled';
  }

  String? _legalSummary() {
    var count = 0;
    if (_nominee.text.trim().isNotEmpty) count++;
    if (_nomineeRelation.text.trim().isNotEmpty) count++;
    if (_heirs.text.trim().isNotEmpty) count++;
    if (_will.text.trim().isNotEmpty) count++;
    if (_taxId.text.trim().isNotEmpty) count++;
    if (_encumbrance.text.trim().isNotEmpty) count++;
    if (_hasLoan) {
      count++;
      if (_loanProvider.text.trim().isNotEmpty) count++;
      if (_outstanding.text.trim().isNotEmpty) count++;
    }
    if (count == 0) return null;
    return '$count filled';
  }

  String? _financialSummary() {
    final fields = [_emi, _rent, _annualTax, _maintenance, _otherExpenses];
    final count = fields.where((c) => c.text.trim().isNotEmpty).length;
    if (count == 0) return null;
    return '$count filled';
  }

  String? _reminderSummary() {
    if (_reminderDate != null) return formatModuleDate(_reminderDate!);
    if (_reminder.text.trim().isNotEmpty) return '1 filled';
    return null;
  }

  String? _notesSummary() {
    final text = _notes.text.trim();
    if (text.isEmpty) return null;
    return text.replaceAll(RegExp(r'\s+'), ' ');
  }

  Future<void> _addAttachment() async {
    final attachments = await showPropertyAttachmentsPicker(context);
    if (attachments.isEmpty || !mounted) return;
    setState(() {
      _attachments = [..._attachments, ...attachments];
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    final l10n = AppLocalizations.of(context);
    if (!(_formKey.currentState?.validate() ?? false)) {
      final nameCtx = _nameFieldKey.currentContext;
      if (nameCtx != null) {
        unawaited(
          Scrollable.ensureVisible(
            nameCtx,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOut,
            alignment: 0.2,
          ),
        );
      }
      showModuleToast(context, l10n.t('givePropertyNameFirst'), error: true);
      return;
    }
    FocusScope.of(context).unfocus();

    // The consent gate: nothing is stored until the user agrees.
    if (!await showDataConsentSheet(context, what: l10n.t('thisProperty'))) {
      return;
    }
    if (!mounted) return;
    setState(() => _saving = true);

    final now = DateTime.now();
    final heirs = _heirs.text
        .split(',')
        .map((h) => h.trim())
        .where((h) => h.isNotEmpty)
        .toList();

    DateTime? finalReminderDate = _reminderDate;
    if (finalReminderDate != null && _reminderTime != null) {
      finalReminderDate = DateTime(
        finalReminderDate.year,
        finalReminderDate.month,
        finalReminderDate.day,
        _reminderTime!.hour,
        _reminderTime!.minute,
      );
    }

    // Upload the photo and every attachment BEFORE building the record, so what
    // gets stored is a storage object path rather than a path into this phone's
    // cache directory. Without this the row synced fine and the pictures did
    // not exist anywhere but here — see [WalletMediaSync].
    final imagePath = await WalletMediaSync.instance.ensureUploaded(_imagePath);
    var uploadResult = await uploadPropertyAttachments(_attachments);
    if (mounted) {
      setState(() {
        if (imagePath != _imagePath) _imagePath = imagePath;
        _attachments = uploadResult.allAttachments;
      });
    }

    // Never silently ignore partial upload failures: offer retrying ONLY the
    // failed documents (already-uploaded items are remote and will not duplicate).
    while (uploadResult.hasFailures) {
      if (!mounted) return;
      final retry = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('Some documents failed to upload'),
          content: Text(
            '${uploadResult.succeeded.length} uploaded, '
            '${uploadResult.failed.length} failed. '
            'Retry failed documents without duplicating uploaded ones, '
            'or save locally for now.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Save locally'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Retry failed'),
            ),
          ],
        ),
      );
      if (retry != true || !mounted) break;
      uploadResult = await uploadPropertyAttachments(_attachments);
      if (mounted) {
        setState(() => _attachments = uploadResult.allAttachments);
      }
    }
    if (!mounted) return;
    final uploadedAttachments = uploadResult.allAttachments;

    final property = Property(
      id: widget.existing?.id ?? _store.newId('prop'),
      name: _name.text.trim(),
      type: _type,
      status: _status,
      createdAt: widget.existing?.createdAt ?? now,
      updatedAt: now,
      imagePath: imagePath,
      purchaseDate: _purchaseDate,
      purchasePrice: _parse(_purchasePrice),
      currentValue: _parse(_currentValue),
      area: _parse(_area),
      areaUnit: _areaUnit,
      country: _emptyOrNull(_country),
      state: _emptyOrNull(_state),
      city: _emptyOrNull(_city),
      address: _emptyOrNull(_address),
      pinCode: _emptyOrNull(_pin),
      mapsUrl: _emptyOrNull(_maps),
      ownerName: _emptyOrNull(_owner),
      coOwners: _coOwners,
      ownershipPercent: _parse(_ownership),
      registrationNumber: _emptyOrNull(_regNumber),
      registrationDate: _regDate,
      willDetails: _emptyOrNull(_will),
      nomineeName: _emptyOrNull(_nominee),
      nomineeRelationship: _emptyOrNull(_nomineeRelation),
      legalHeirs: heirs,
      taxId: _emptyOrNull(_taxId),
      encumbrance: _emptyOrNull(_encumbrance),
      hasLoan: _hasLoan,
      loanProvider: _hasLoan ? _emptyOrNull(_loanProvider) : null,
      outstandingLoan: _hasLoan ? _parse(_outstanding) : null,
      emi: _parse(_emi),
      annualTax: _parse(_annualTax),
      maintenanceCharges: _parse(_maintenance),
      rentalIncome: _parse(_rent),
      otherExpenses: _parse(_otherExpenses),
      notes: _emptyOrNull(_notes),
      reminderNote: _emptyOrNull(_reminder),
      reminderDate: finalReminderDate,
      attachments: uploadedAttachments,
      isFavorite: widget.existing?.isFavorite ?? false,
    );

    if (_isEdit) {
      await _store.update(property);
    } else {
      await _store.add(property);
    }

    // Direct sync to Reminders page via central ReminderStore
    final reminderId = 'prop-${property.id}';
    if (finalReminderDate != null) {
      try {
        await ReminderScheduler.instance.ensureExactPermission();
      } catch (_) {}
      try {
        final existingMatch = ReminderStore.instance.active
            .where((r) => r.id == reminderId)
            .firstOrNull;
        if (existingMatch != null) {
          ReminderStore.instance.remove(existingMatch);
        }
        final note = _reminder.text.trim();
        final subtitle = note.isNotEmpty
            ? 'Property · $note'
            : 'Property Wallet · Due Date';
        unawaited(ReminderStore.instance.add(
          Reminder(
            id: reminderId,
            title: property.name,
            subtitle: subtitle,
            category: ReminderCategory.property,
            priority: ReminderPriority.important,
            date: finalReminderDate,
          ),
        ).catchError((Object err) {
          debugPrint('Property reminder not saved: $err');
          return Reminder(
            id: reminderId,
            title: property.name,
            subtitle: subtitle,
            category: ReminderCategory.property,
            priority: ReminderPriority.important,
            date: finalReminderDate!,
          );
        }));
      } catch (e) {
        debugPrint('Error syncing property reminder: $e');
      }
    } else {
      final existingMatch = ReminderStore.instance.active
          .where((r) => r.id == reminderId)
          .firstOrNull;
      if (existingMatch != null) {
        ReminderStore.instance.remove(existingMatch);
      }
    }

    if (!mounted) return;
    // Before the success burst: if the row never reached w_property_wallet the
    // user needs to know that now, not when a second device shows nothing.
    await warnIfNotSynced(context, _store.lastSyncError);
    if (!mounted) return;
    HapticFeedback.mediumImpact();
    if (_isEdit) {
      await showSuccessBurst(context, l10n.t('changesSaved'));
    }
    if (!mounted) return;
    Navigator.of(context).pop(property);
  }

  // ---- Build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final glass = divineGlassEnabled(context);
    final symbol = _currency.symbol;
    final basicPriceSymbol =
        (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) ? '₹' : symbol;
    return Scaffold(
      backgroundColor: palette.bg,
      body: InoBackground(
        showDots: false,
        sky: glass,
        child: SafeArea(
          top: !glass,
          bottom: false,
          child: Form(
            key: _formKey,
            child: Column(
              children: [
                ModuleHeader(
                  title: _isEdit
                      ? l10n.t('editProperty')
                      : l10n.t('addProperty'),
                  subtitle: _isEdit
                      ? widget.existing!.name
                      : l10n.t('onlyNameRequired'),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, AppSpacing.md, 16, 140),
                    children: [
                // ---- Documents (always open at top) ----
                FadeSlideIn(
                  child: ModuleSection(
                    title: l10n.t('documents'),
                    icon: Icons.folder_copy_rounded,
                    accent: const Color(0xFF0891B2),
                    subtitle: l10n.t('propertyDocumentsSubtitle'),
                    trailing: ModuleIconButton(
                      icon: Icons.add_rounded,
                      size: 34,
                      tooltip: l10n.t('attach'),
                      onTap: _addAttachment,
                    ),
                    children: [
                      if (_attachments.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Text(
                            l10n.t('nothingAttachedYet'),
                            style: AppText.caption
                                .copyWith(color: palette.textFaint),
                          ),
                        )
                      else
                        for (var i = 0; i < _attachments.length; i++)
                          _AttachmentRow(
                            attachment: _attachments[i],
                            onRemove: () {
                              cleanupTempCropFile(_attachments[i].path);
                              setState(() {
                                _attachments = [..._attachments]..removeAt(i);
                              });
                            },
                          ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                // ---- Basics (second, always open) ----
                FadeSlideIn(
                  delay: const Duration(milliseconds: 40),
                  child: ModuleSection(
                    title: l10n.t('basicInformation'),
                    icon: Icons.home_work_rounded,
                    children: [
                      KeyedSubtree(
                        key: _nameFieldKey,
                        child: ModuleField(
                          label: l10n.t('propertyName'),
                          controller: _name,
                          hint: l10n.t('propertyNameHint'),
                          textCapitalization: TextCapitalization.words,
                          validator: (v) => (v ?? '').trim().isEmpty
                              ? l10n.t('enterPropertyName')
                              : null,
                        ),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: ModulePickerField(
                              label: l10n.t('type'),
                              value: _type.localizedLabel(l10n),
                              icon: _type.icon,
                              onTap: _pickType,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModulePickerField(
                              label: l10n.t('status'),
                              value: _status.localizedLabel(l10n),
                              icon: _status.icon,
                              accent: _status.color,
                              onTap: _pickStatus,
                            ),
                          ),
                        ],
                      ),
                      ModulePickerField(
                        label: l10n.t('purchaseDate'),
                        value: _purchaseDate == null
                            ? null
                            : formatModuleDate(_purchaseDate!),
                        hint: l10n.t('selectADate'),
                        icon: Icons.event_rounded,
                        trailingIcon: Icons.calendar_month_rounded,
                        onTap: () => _pickDate(purchase: true),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('purchasePrice'),
                              controller: _purchasePrice,
                              hint: '0',
                              prefixText: '$basicPriceSymbol ',
                              keyboardType: const TextInputType.numberWithOptions(
                                  decimal: true),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('currentValue'),
                              controller: _currentValue,
                              hint: '0',
                              prefixText: '$basicPriceSymbol ',
                              keyboardType: const TextInputType.numberWithOptions(
                                  decimal: true),
                            ),
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: ModuleField(
                              label: l10n.t('area'),
                              controller: _area,
                              hint: '0',
                              keyboardType: const TextInputType.numberWithOptions(
                                  decimal: true),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            flex: 4,
                            child: ModulePickerField(
                              label: l10n.t('unit'),
                              value: _areaUnit.shortLabel,
                              icon: Icons.square_foot_rounded,
                              onTap: _pickAreaUnit,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                // ---- Location (Optional, collapsed by default) ----
                FadeSlideIn(
                  delay: const Duration(milliseconds: 80),
                  child: _CollapsiblePropertySection(
                    title: l10n.t('location'),
                    optionalLabel: l10n.t('optional'),
                    icon: Icons.place_rounded,
                    accent: const Color(0xFF4383EA),
                    expanded: _expandedSections
                        .contains(_PropertyOptionalSection.location),
                    summary: _locationSummary(),
                    onToggle: () =>
                        _toggleSection(_PropertyOptionalSection.location),
                    children: [
                      ModuleField(
                        label: l10n.t('fullAddress'),
                        controller: _address,
                        hint: l10n.t('fullAddressHint'),
                        maxLines: 2,
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('city'),
                              controller: _city,
                              textCapitalization: TextCapitalization.words,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('stateRegion'),
                              controller: _state,
                              textCapitalization: TextCapitalization.words,
                            ),
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('country'),
                              controller: _country,
                              textCapitalization: TextCapitalization.words,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('pinCode'),
                              controller: _pin,
                              keyboardType: TextInputType.number,
                              inputFormatters: [
                                FilteringTextInputFormatter.digitsOnly,
                                LengthLimitingTextInputFormatter(10),
                              ],
                            ),
                          ),
                        ],
                      ),
                      ModuleField(
                        label: l10n.t('googleMapsLink'),
                        controller: _maps,
                        hint: l10n.t('googleMapsLinkHint'),
                        keyboardType: TextInputType.url,
                        textCapitalization: TextCapitalization.none,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                // ---- Ownership (Optional, collapsed by default) ----
                FadeSlideIn(
                  delay: const Duration(milliseconds: 120),
                  child: _CollapsiblePropertySection(
                    title: l10n.t('ownership'),
                    optionalLabel: l10n.t('optional'),
                    icon: Icons.badge_rounded,
                    accent: const Color(0xFF9B6DE0),
                    expanded: _expandedSections
                        .contains(_PropertyOptionalSection.ownership),
                    summary: _ownershipSummary(),
                    onToggle: () =>
                        _toggleSection(_PropertyOptionalSection.ownership),
                    children: [
                      ModuleField(
                        label: l10n.t('ownerName'),
                        controller: _owner,
                        textCapitalization: TextCapitalization.words,
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('yourShare'),
                              controller: _ownership,
                              hint: '100',
                              suffix: const Padding(
                                padding: EdgeInsets.only(right: 12),
                                child: Text('%'),
                              ),
                              keyboardType: const TextInputType.numberWithOptions(
                                  decimal: true),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('registrationNo'),
                              controller: _regNumber,
                              textCapitalization: TextCapitalization.characters,
                            ),
                          ),
                        ],
                      ),
                      ModulePickerField(
                        label: l10n.t('registrationDate'),
                        value:
                            _regDate == null ? null : formatModuleDate(_regDate!),
                        hint: l10n.t('selectADate'),
                        icon: Icons.event_available_rounded,
                        trailingIcon: Icons.calendar_month_rounded,
                        onTap: () => _pickDate(purchase: false),
                      ),
                      _CoOwnerList(
                        coOwners: _coOwners,
                        onAdd: _addCoOwner,
                        onRemove: (i) => setState(() {
                          _coOwners = [..._coOwners]..removeAt(i);
                        }),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                // ---- Legal details (Optional, collapsed by default) ----
                FadeSlideIn(
                  delay: const Duration(milliseconds: 160),
                  child: _CollapsiblePropertySection(
                    title: l10n.t('legalDetails'),
                    optionalLabel: l10n.t('optional'),
                    icon: Icons.gavel_rounded,
                    accent: const Color(0xFFF5704A),
                    expanded: _expandedSections
                        .contains(_PropertyOptionalSection.legal),
                    summary: _legalSummary(),
                    onToggle: () =>
                        _toggleSection(_PropertyOptionalSection.legal),
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('nominee'),
                              controller: _nominee,
                              textCapitalization: TextCapitalization.words,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('relationship'),
                              controller: _nomineeRelation,
                              hint: l10n.t('relationshipHintSpouse'),
                              textCapitalization: TextCapitalization.words,
                            ),
                          ),
                        ],
                      ),
                      ModuleField(
                        label: l10n.t('legalHeirs'),
                        controller: _heirs,
                        hint: l10n.t('commaSeparatedNames'),
                        textCapitalization: TextCapitalization.words,
                      ),
                      ModuleField(
                        label: l10n.t('willDetails'),
                        controller: _will,
                        hint: l10n.t('willDetailsHint'),
                        maxLines: 3,
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('propertyTaxId'),
                              controller: _taxId,
                              textCapitalization: TextCapitalization.characters,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('encumbrance'),
                              controller: _encumbrance,
                              hint: l10n.t('encumbranceHintNone'),
                            ),
                          ),
                        ],
                      ),
                      ModuleSwitchField(
                        label: l10n.t('loanAgainstProperty'),
                        subtitle: l10n.t('loanAgainstPropertySubtitle'),
                        icon: Icons.account_balance_rounded,
                        value: _hasLoan,
                        onChanged: (v) => setState(() => _hasLoan = v),
                      ),
                      // The lender fields only exist while there IS a loan, so
                      // the form never asks for something that can't apply.
                      AnimatedSize(
                        duration: const Duration(milliseconds: 220),
                        curve: Curves.easeOut,
                        alignment: Alignment.topCenter,
                        child: _hasLoan
                            ? Row(
                                children: [
                                  Expanded(
                                    child: ModuleField(
                                      label: l10n.t('loanProvider'),
                                      controller: _loanProvider,
                                      textCapitalization:
                                          TextCapitalization.words,
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.sm),
                                  Expanded(
                                    child: ModuleField(
                                      label: l10n.t('outstanding'),
                                      controller: _outstanding,
                                      hint: '0',
                                      prefixText: '$symbol ',
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                              decimal: true),
                                    ),
                                  ),
                                ],
                              )
                            : const SizedBox(width: double.infinity),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                // ---- Financial information (Optional, collapsed by default) ----
                FadeSlideIn(
                  delay: const Duration(milliseconds: 200),
                  child: _CollapsiblePropertySection(
                    title: l10n.t('financialInformation'),
                    optionalLabel: l10n.t('optional'),
                    icon: Icons.payments_rounded,
                    accent: AppColors.success,
                    expanded: _expandedSections
                        .contains(_PropertyOptionalSection.financial),
                    summary: _financialSummary(),
                    onToggle: () =>
                        _toggleSection(_PropertyOptionalSection.financial),
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('emiPerMonth'),
                              controller: _emi,
                              hint: '0',
                              prefixText: '$symbol ',
                              keyboardType: const TextInputType.numberWithOptions(
                                  decimal: true),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('rentalIncomePerMonth'),
                              controller: _rent,
                              hint: '0',
                              prefixText: '$symbol ',
                              keyboardType: const TextInputType.numberWithOptions(
                                  decimal: true),
                            ),
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('annualPropertyTax'),
                              controller: _annualTax,
                              hint: '0',
                              prefixText: '$symbol ',
                              keyboardType: const TextInputType.numberWithOptions(
                                  decimal: true),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: ModuleField(
                              label: l10n.t('maintenancePerYear'),
                              controller: _maintenance,
                              hint: '0',
                              prefixText: '$symbol ',
                              keyboardType: const TextInputType.numberWithOptions(
                                  decimal: true),
                            ),
                          ),
                        ],
                      ),
                      ModuleField(
                        label: l10n.t('otherExpensesPerYear'),
                        controller: _otherExpenses,
                        hint: '0',
                        prefixText: '$symbol ',
                        keyboardType:
                            const TextInputType.numberWithOptions(decimal: true),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                // ---- Reminder (Optional, collapsed by default) ----
                FadeSlideIn(
                  delay: const Duration(milliseconds: 240),
                  child: _CollapsiblePropertySection(
                    title: l10n.t('reminder'),
                    optionalLabel: l10n.t('optional'),
                    icon: Icons.alarm_rounded,
                    accent: AppColors.warning,
                    expanded: _expandedSections
                        .contains(_PropertyOptionalSection.reminder),
                    summary: _reminderSummary(),
                    onToggle: () =>
                        _toggleSection(_PropertyOptionalSection.reminder),
                    trailing: _reminderDate != null
                        ? GestureDetector(
                            onTap: _clearReminderDate,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              child: Text(
                                l10n.t('clear'),
                                style: AppText.caption.copyWith(
                                  color: AppColors.critical,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          )
                        : null,
                    children: [
                      ModulePickerField(
                        label: l10n.t('reminderDate'),
                        value: _reminderDate == null
                            ? null
                            : formatModuleDate(_reminderDate!),
                        hint: l10n.t('selectReminderDate'),
                        icon: Icons.event_rounded,
                        trailingIcon: Icons.calendar_month_rounded,
                        onTap: _pickReminderDate,
                      ),
                      if (_reminderDate != null) ...[
                        ModulePickerField(
                          label: l10n.t('dueTime'),
                          value: _reminderTime == null
                              ? '9:00 AM'
                              : reminderTimeLabel(
                                  DateTime(
                                    2000,
                                    1,
                                    1,
                                    _reminderTime!.hour,
                                    _reminderTime!.minute,
                                  ),
                                ),
                          hint: l10n.t('pickTime'),
                          icon: Icons.access_time_rounded,
                          trailingIcon: Icons.schedule_rounded,
                          onTap: _pickReminderTime,
                        ),
                      ],
                      ModuleField(
                        label: l10n.t('importantReminder'),
                        controller: _reminder,
                        hint: l10n.t('importantReminderHint'),
                        maxLines: 2,
                      ),
                      if (_reminderDate != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 2, bottom: 4),
                          child: Row(
                            children: [
                              Icon(
                                Icons.info_outline_rounded,
                                size: 14,
                                color: palette.textSecondary,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  l10n.t('propertyReminderSyncNotice'),
                                  style: AppText.caption.copyWith(
                                    color: palette.textSecondary,
                                    fontSize: 11.5,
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

                // ---- Notes (Optional, collapsed by default) ----
                FadeSlideIn(
                  delay: const Duration(milliseconds: 280),
                  child: _CollapsiblePropertySection(
                    title: l10n.t('notes'),
                    optionalLabel: l10n.t('optional'),
                    icon: Icons.sticky_note_2_rounded,
                    accent: const Color(0xFF64748B),
                    expanded: _expandedSections
                        .contains(_PropertyOptionalSection.notes),
                    summary: _notesSummary(),
                    onToggle: () =>
                        _toggleSection(_PropertyOptionalSection.notes),
                    children: [
                      ModuleField(
                        label: l10n.t('customNotes'),
                        controller: _notes,
                        hint: l10n.t('customNotesHint'),
                        maxLines: 4,
                      ),
                    ],
                  ),
                ),
              ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar: _SaveBar(
        label: _isEdit ? l10n.t('saveChanges') : l10n.t('addProperty'),
        busy: _saving,
        onSave: _save,
      ),
    );
  }
}

/// Collapsible optional section card scoped strictly to [PropertyFormScreen]
/// so shared [ModuleSection] consumers across other wallets remain untouched.
class _CollapsiblePropertySection extends StatelessWidget {
  const _CollapsiblePropertySection({
    required this.title,
    required this.optionalLabel,
    required this.icon,
    required this.expanded,
    required this.onToggle,
    required this.children,
    this.accent,
    this.summary,
    this.trailing,
  });

  final String title;
  final String optionalLabel;
  final IconData icon;
  final bool expanded;
  final VoidCallback onToggle;
  final List<Widget> children;
  final Color? accent;
  final String? summary;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = accent ?? AppColors.primaryGreen;
    return LiquidGlass(
      borderRadius: BorderRadius.circular(AppRadius.card),
      enableBlur: false,
      blur: 20,
      frost: palette.isDark ? 1.05 : 0.72,
      padding: const EdgeInsets.fromLTRB(16, 14, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onToggle,
                  child: Row(
                    children: [
                      AdaptiveListIcon(
                        icon: icon,
                        accent: color,
                        size: 38,
                        iconSize: 19,
                        radius: 12,
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppText.title.copyWith(
                                color: palette.textPrimary,
                                fontSize: 15.5,
                              ),
                            ),
                            const SizedBox(height: 2),
                            if (!expanded && summary != null)
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      summary!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppText.caption.copyWith(
                                        color: color,
                                        fontWeight: FontWeight.w600,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    ' · $optionalLabel',
                                    style: AppText.caption.copyWith(
                                      color: palette.textFaint,
                                      fontSize: 11.5,
                                    ),
                                  ),
                                ],
                              )
                            else
                              Text(
                                optionalLabel,
                                style: AppText.caption.copyWith(
                                  color: palette.textFaint,
                                  fontSize: 11.5,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: AppSpacing.xs),
                trailing!,
              ],
              const SizedBox(width: 4),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onToggle,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: AnimatedRotation(
                    turns: expanded ? 0.5 : 0.0,
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOut,
                    child: Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 22,
                      color: palette.textSecondary,
                    ),
                  ),
                ),
              ),
            ],
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            alignment: Alignment.topCenter,
            child: expanded && children.isNotEmpty
                ? Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.sm),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: children,
                    ),
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }
}

/// The sticky save bar every module form carries.
class _SaveBar extends StatelessWidget {
  const _SaveBar({
    required this.label,
    required this.onSave,
    required this.busy,
  });

  final String label;
  final VoidCallback onSave;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border(top: BorderSide(color: palette.border)),
      ),
      child: SafeArea(
        top: false,
        child: GradientButton(label: label, busy: busy, onTap: onSave),
      ),
    );
  }
}

/// The co-owner list inside the Ownership section.
class _CoOwnerList extends StatelessWidget {
  const _CoOwnerList({
    required this.coOwners,
    required this.onAdd,
    required this.onRemove,
  });

  final List<CoOwner> coOwners;
  final VoidCallback onAdd;
  final ValueChanged<int> onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(l10n.t('coOwners'),
                style: AppText.label.copyWith(color: palette.textPrimary)),
            const Spacer(),
            TextButton.icon(
              onPressed: onAdd,
              icon: const Icon(Icons.person_add_alt_rounded, size: 17),
              label: Text(l10n.t('add')),
              style: TextButton.styleFrom(
                foregroundColor: AppColors.primaryGreen,
                visualDensity: VisualDensity.compact,
              ),
            ),
          ],
        ),
        if (coOwners.isEmpty)
          Text(
            l10n.t('noCoOwnersRecorded'),
            style: AppText.caption.copyWith(color: palette.textFaint),
          )
        else
          for (var i = 0; i < coOwners.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 9, 6, 9),
                decoration: BoxDecoration(
                  color: palette.surfaceVariant,
                  borderRadius: BorderRadius.circular(AppRadius.chip),
                  border: Border.all(color: palette.border),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.person_rounded,
                        size: 17, color: Color(0xFF9B6DE0)),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        coOwners[i].relationship == null
                            ? coOwners[i].name
                            : '${coOwners[i].name} · ${coOwners[i].relationship}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.body.copyWith(color: palette.textPrimary),
                      ),
                    ),
                    if (coOwners[i].sharePercent != null)
                      Text(
                        '${coOwners[i].sharePercent!.toStringAsFixed(0)}%',
                        style: AppText.label
                            .copyWith(color: palette.textSecondary),
                      ),
                    IconButton(
                      onPressed: () => onRemove(i),
                      icon: const Icon(Icons.close_rounded, size: 17),
                      color: palette.textFaint,
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
              ),
            ),
        const SizedBox(height: 4),
      ],
    );
  }
}

class _AttachmentRow extends StatelessWidget {
  const _AttachmentRow({required this.attachment, required this.onRemove});

  final PropertyAttachment attachment;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final isPdf = attachment.isPdf;
    final isImg = attachment.isImage;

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

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
        decoration: BoxDecoration(
          color: palette.surfaceVariant.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(AppRadius.chip),
          border: Border.all(
            color: attachment.isBiometricProtected
                ? AppColors.primaryGreen.withValues(alpha: 0.4)
                : palette.border,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              alignment: Alignment.center,
              child: Icon(icon, color: color, size: 18),
            ),
            const SizedBox(width: 10),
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
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppText.body.copyWith(
                            color: palette.textPrimary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (attachment.isBiometricProtected) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: AppColors.primaryGreen
                                .withValues(alpha: 0.15),
                            borderRadius:
                                BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.lock_rounded,
                                  size: 10, color: AppColors.primaryGreen),
                              const SizedBox(width: 2),
                              Text(
                                'Locked',
                                style: TextStyle(
                                  color: AppColors.primaryGreen,
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w600,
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
                      fontSize: 11,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: onRemove,
              icon: const Icon(Icons.close_rounded, size: 18),
              color: palette.textFaint,
              visualDensity: VisualDensity.compact,
            ),
          ],
        ),
      ),
    );
  }
}

/// The add-co-owner sheet: name, relationship and share.
class _CoOwnerSheet extends StatefulWidget {
  const _CoOwnerSheet();

  @override
  State<_CoOwnerSheet> createState() => _CoOwnerSheetState();
}

class _CoOwnerSheetState extends State<_CoOwnerSheet> {
  final _name = TextEditingController();
  final _relation = TextEditingController();
  final _share = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _relation.dispose();
    _share.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop(
      CoOwner(
        name: name,
        relationship:
            _relation.text.trim().isEmpty ? null : _relation.text.trim(),
        sharePercent: double.tryParse(_share.text.trim()),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Container(
        decoration: BoxDecoration(
          color: palette.surface,
          borderRadius: const BorderRadius.vertical(
              top: Radius.circular(AppRadius.large)),
        ),
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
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
              Text(l10n.t('addCoOwner'),
                  style: AppText.title.copyWith(color: palette.textPrimary)),
              const SizedBox(height: AppSpacing.md),
              ModuleField(
                label: l10n.t('nameLabel'),
                controller: _name,
                autofocus: true,
                textCapitalization: TextCapitalization.words,
              ),
              Row(
                children: [
                  Expanded(
                    child: ModuleField(
                      label: l10n.t('relationship'),
                      controller: _relation,
                      hint: l10n.t('relationshipHintBrother'),
                      textCapitalization: TextCapitalization.words,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: ModuleField(
                      label: l10n.t('sharePercentLabel'),
                      controller: _share,
                      hint: '50',
                      keyboardType: TextInputType.number,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              GradientButton(label: l10n.t('addCoOwner'), onTap: _save),
            ],
          ),
        ),
      ),
    );
  }
}
