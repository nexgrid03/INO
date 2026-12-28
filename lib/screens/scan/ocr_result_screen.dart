import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/app_localizations.dart';
import '../../models/area_unit.dart';
import '../../models/card_models.dart';
import '../../models/currency.dart';
import '../../models/investment_models.dart';
import '../../models/property_models.dart';
import '../../models/scan_confirm_draft.dart';
import '../../models/scan_models.dart';
import '../../services/app_settings.dart';
import '../../services/category_store.dart';
import '../../services/screen_security_service.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../../utils/date_normalizer.dart';
import '../../widgets/common/ino_back_button.dart';
import '../../widgets/common/ino_background.dart';
import '../../widgets/common/ino_loader.dart';
import '../../widgets/dashboard/fade_slide_in.dart';
import '../../widgets/dashboard/ino_card.dart';
import '../../widgets/documents/create_category_sheet.dart';
import '../../widgets/pressable_scale.dart';
import '../../widgets/scan/detection_badge.dart';
import '../../widgets/scan/ocr_field_tile.dart';
import '../../widgets/wallet/wallet_grid.dart' show localizedWalletName;

/// Label used for the "create a new category" entry in the category picker.
const String _kCreateCategory = 'Create new category';

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

String _fmtDate(DateTime d) => '${d.day} ${_months[d.month - 1]} ${d.year}';

/// Post-scan Confirm Details screen.
///
/// Renders ONLY the fields that belong to the selected wallet (Identity,
/// Document, Property, Insurance, Health, Investment, Banking
/// [Account / Statement / Card], or user-created custom wallets).
///
/// - Prefills only values actually extracted by OCR; leaves the rest empty.
/// - Changing wallet updates the form while preserving shared values (name,
///   tags, notes) and scanned pages, never carrying values into unrelated
///   wallet fields.
/// - Never includes CVV or PIN fields, never stores card images, and never
///   logs extracted field values.
class OcrResultScreen extends StatefulWidget {
  const OcrResultScreen({
    super.key,
    required this.result,
    required this.onRetake,
    required this.onContinue,
    required this.onClose,
    this.destinationWallet,
    this.onSaveDraft,
    this.onChangeWallet,
    this.saving = false,
    this.initialSharedName,
    this.initialSharedTags,
    this.initialSharedNotes,
    this.onSharedValuesChanged,
  });

  final OcrResult result;

  /// The wallet this scan is headed for.
  final String? destinationWallet;
  final VoidCallback onRetake;
  final ValueChanged<OcrResult> onContinue;
  final VoidCallback onClose;

  /// Direct-save callback used by [ScanFlowScreen]. When provided, the primary
  /// button validates and emits a typed [ScanConfirmDraft] to save directly
  /// without pushing a second generic form.
  final ValueChanged<ScanConfirmDraft>? onSaveDraft;

  /// Optional trigger to switch destination wallet (returns to Choose Wallet).
  final VoidCallback? onChangeWallet;

  /// True while a direct save is in flight (keeps typed details intact and
  /// prevents duplicate submissions).
  final bool saving;

  /// Optional preserved shared values carried across wallet switches.
  final String? initialSharedName;
  final List<String>? initialSharedTags;
  final String? initialSharedNotes;

  /// Notifies the parent flow when shared values (name, tags, notes) change so
  /// they survive switching wallets via Back / Change.
  final void Function(String name, List<String> tags, String notes)?
      onSharedValuesChanged;

  @override
  State<OcrResultScreen> createState() => _OcrResultScreenState();
}

class _OcrResultScreenState extends State<OcrResultScreen> {
  final _formKey = GlobalKey<FormState>();

  // ---- Shared fields (preserved across wallet switches) ----
  late final TextEditingController _name;
  late final TextEditingController _tags;
  late final TextEditingController _notes;

  // ---- Identity Wallet fields ----
  late final TextEditingController _idNumber;
  late final TextEditingController _holderName;
  late final TextEditingController _dob;
  late final TextEditingController _fatherName;
  late final TextEditingController _nationality;
  late final TextEditingController _vehicleClass;
  late final TextEditingController _issuingAuthority;
  late final TextEditingController _placeOfIssue;
  IdentitySubType _idType = IdentitySubType.other;
  String? _gender;
  DateTime? _idIssueDate;
  DateTime? _idExpiryDate;

  // ---- Document / Custom Wallet fields ----
  late final TextEditingController _docType;
  late final TextEditingController _docNumber;
  late final TextEditingController _issuedBy;
  String _category = 'Other';
  DateTime? _docIssueDate;
  DateTime? _docExpiryDate;

  // ---- Property Wallet fields ----
  PropertyType _propertyType = PropertyType.house;
  PropertyStatus _propertyStatus = PropertyStatus.owned;
  PropertyDocKind _propertyDocKind = PropertyDocKind.saleDeed;
  AreaUnit _areaUnit = AreaUnit.squareFeet;
  DateTime? _propPurchaseDate;
  final _propPurchasePrice = TextEditingController();
  final _propCurrentValue = TextEditingController();
  final _propArea = TextEditingController();
  final _propCountry = TextEditingController();
  final _propState = TextEditingController();
  final _propCity = TextEditingController();
  final _propAddress = TextEditingController();
  final _propPinCode = TextEditingController();
  final _propMapsUrl = TextEditingController();
  final _propOwnerName = TextEditingController();
  final _propOwnershipPercent = TextEditingController();
  final _propRegNumber = TextEditingController();
  DateTime? _propRegDate;
  final _propWill = TextEditingController();
  final _propNominee = TextEditingController();
  final _propNomineeRelation = TextEditingController();
  final _propHeirs = TextEditingController();
  final _propTaxId = TextEditingController();
  final _propEncumbrance = TextEditingController();
  bool _propHasLoan = false;
  final _propLoanProvider = TextEditingController();
  final _propOutstandingLoan = TextEditingController();
  final _propEmi = TextEditingController();
  final _propAnnualTax = TextEditingController();
  final _propMaintenance = TextEditingController();
  final _propRent = TextEditingController();
  final _propOtherExpenses = TextEditingController();
  final _propReminderNote = TextEditingController();
  DateTime? _propReminderDate;
  final Set<String> _expandedPropSections = {};

  // ---- Insurance Wallet fields ----
  InsurancePolicyType _insuranceType = InsurancePolicyType.health;
  final _insurer = TextEditingController();
  final _policyNumber = TextEditingController();
  final _policyHolder = TextEditingController();
  final _sumAssured = TextEditingController();
  final _premiumAmount = TextEditingController();
  PremiumFrequency? _premiumFrequency;
  DateTime? _insStartDate;
  DateTime? _insRenewalDate;
  DateTime? _insExpiryDate;
  final _insNominee = TextEditingController();
  final _insAgentName = TextEditingController();
  final _insAgentPhone = TextEditingController();

  // ---- Health Wallet fields ----
  String? _healthDocType;
  final _doctorName = TextEditingController();
  DateTime? _healthAppointmentDate;

  // ---- Investment Wallet fields ----
  InvestmentType _investmentType = InvestmentType.stocks;
  final _invInstitution = TextEditingController();
  final _invAccount = TextEditingController();
  final _invUnits = TextEditingController();
  final _invUnitPrice = TextEditingController();
  final _invInvested = TextEditingController();
  final _invCurrent = TextEditingController();
  DateTime? _invPurchaseDate;
  DateTime? _invMaturityDate;
  final _invNominee = TextEditingController();

  // ---- Banking Wallet fields (Account / Statement / Card) ----
  BankingRecordKind _bankingKind = BankingRecordKind.account;
  final _bankName = TextEditingController();
  final _accountHolder = TextEditingController();
  final _accountNumber = TextEditingController();
  BankAccountType? _accountType;
  final _ifscCode = TextEditingController();
  final _branchName = TextEditingController();
  final _customerId = TextEditingController();
  final _upiId = TextEditingController();
  DateTime? _bankDate;
  final _bankNominee = TextEditingController();

  // Card sub-type (strictly last4 only, NO CVV, NO PIN)
  final _cardBank = TextEditingController();
  final _cardHolder = TextEditingController();
  final _cardLast4 = TextEditingController();
  CardKind _cardKind = CardKind.debit;
  CardNetwork _cardNetwork = CardNetwork.visa;
  int? _cardExpiryMonth;
  int? _cardExpiryYear;
  String _cardThemeKey = kCardSkins.first.key;

  // ---- Active wallet & biometric protection ----
  late String _wallet;
  bool _protect = false;

  ScanWalletKind get _walletKind => ScanWalletKind.fromWalletName(_wallet);

  bool get _showsInvestmentUnits => switch (_investmentType) {
        InvestmentType.stocks ||
        InvestmentType.mutualFunds ||
        InvestmentType.etf ||
        InvestmentType.gold ||
        InvestmentType.crypto =>
          true,
        _ => false,
      };

  Currency get _currency =>
      Currencies.byCode(AppSettings.instance.currency.value);

  @override
  void initState() {
    super.initState();
    ScreenSecurityService.instance.enable();
    final r = widget.result;
    _wallet = widget.destinationWallet ?? r.suggestedWallet;

    _name = TextEditingController(
      text: widget.initialSharedName ?? r.documentName,
    )..addListener(_notifyShared);
    _tags = TextEditingController(
      text: (widget.initialSharedTags ?? r.tags).join(', '),
    )..addListener(_notifyShared);
    _notes = TextEditingController(
      text: widget.initialSharedNotes ?? r.notes,
    )..addListener(_notifyShared);

    _idNumber = TextEditingController();
    _holderName = TextEditingController();
    _dob = TextEditingController();
    _fatherName = TextEditingController();
    _nationality = TextEditingController();
    _vehicleClass = TextEditingController();
    _issuingAuthority = TextEditingController();
    _placeOfIssue = TextEditingController();

    _docType = TextEditingController();
    _docNumber = TextEditingController();
    _issuedBy = TextEditingController();

    _applyOcrPrefillForActiveWallet(r);
  }

  @override
  void didUpdateWidget(covariant OcrResultScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextWallet = widget.destinationWallet ?? widget.result.suggestedWallet;
    if (nextWallet != _wallet) {
      setState(() {
        _wallet = nextWallet;
        _resetWalletSpecificFields();
        _applyOcrPrefillForActiveWallet(widget.result);
      });
    }
  }

  void _notifyShared() {
    widget.onSharedValuesChanged?.call(
      _name.text,
      _parseTags(_tags.text),
      _notes.text,
    );
  }

  /// Prefills ONLY what OCR actually found for the active wallet. Never carries
  /// values from an unrelated wallet type.
  void _applyOcrPrefillForActiveWallet(OcrResult r) {
    switch (_walletKind) {
      case ScanWalletKind.identity:
        _idType = IdentitySubType.fromDetectedType(r.detectedType);
        _idNumber.text = _clean(r.documentNumber) ?? '';
        _holderName.text = _clean(r.fullName) ?? '';
        _dob.text = _clean(r.dob) ?? '';
        _gender = _clean(r.gender);
        _fatherName.text = _clean(r.fatherName) ?? '';
        _nationality.text = _clean(r.extractedFields['nationality']) ?? '';
        _vehicleClass.text = _clean(r.extractedFields['vehicleClass']) ?? '';
        _idIssueDate = r.issueDate;
        _idExpiryDate = r.expiryDate ??
            _tryParseDateString(
              r.extractedFields['expiryDate'] ?? r.extractedFields['validity'],
            );
        break;
      case ScanWalletKind.document:
      case ScanWalletKind.custom:
        _category = CategoryStore.instance.exists(r.category)
            ? r.category
            : 'Other';
        // Only prefill document number when OCR detected a non-identity doc or
        // explicitly suggested this wallet.
        if (r.suggestedWallet == _wallet) {
          _docNumber.text = _clean(r.documentNumber) ?? '';
          _docIssueDate = r.issueDate;
          _docExpiryDate = r.expiryDate;
        }
        break;
      case ScanWalletKind.property:
      case ScanWalletKind.insurance:
      case ScanWalletKind.health:
      case ScanWalletKind.investment:
      case ScanWalletKind.banking:
        // OCR currently has no parsers for these wallets — leave all
        // wallet-specific fields empty rather than carrying unrelated data.
        break;
    }
  }

  /// Clears every wallet-specific field when switching wallets while keeping
  /// shared values (`_name`, `_tags`, `_notes`) intact.
  void _resetWalletSpecificFields() {
    // Identity
    _idType = IdentitySubType.other;
    _idNumber.clear();
    _holderName.clear();
    _dob.clear();
    _gender = null;
    _fatherName.clear();
    _nationality.clear();
    _vehicleClass.clear();
    _issuingAuthority.clear();
    _placeOfIssue.clear();
    _idIssueDate = null;
    _idExpiryDate = null;

    // Document / Custom
    _category = 'Other';
    _docType.clear();
    _docNumber.clear();
    _issuedBy.clear();
    _docIssueDate = null;
    _docExpiryDate = null;

    // Property
    _propertyType = PropertyType.house;
    _propertyStatus = PropertyStatus.owned;
    _propertyDocKind = PropertyDocKind.saleDeed;
    _areaUnit = AreaUnit.squareFeet;
    _propPurchaseDate = null;
    for (final c in [
      _propPurchasePrice, _propCurrentValue, _propArea, _propCountry,
      _propState, _propCity, _propAddress, _propPinCode, _propMapsUrl,
      _propOwnerName, _propOwnershipPercent, _propRegNumber, _propWill,
      _propNominee, _propNomineeRelation, _propHeirs, _propTaxId,
      _propEncumbrance, _propLoanProvider, _propOutstandingLoan, _propEmi,
      _propAnnualTax, _propMaintenance, _propRent, _propOtherExpenses,
      _propReminderNote,
    ]) {
      c.clear();
    }
    _propRegDate = null;
    _propHasLoan = false;
    _propReminderDate = null;
    _expandedPropSections.clear();

    // Insurance
    _insuranceType = InsurancePolicyType.health;
    for (final c in [
      _insurer, _policyNumber, _policyHolder, _sumAssured, _premiumAmount,
      _insNominee, _insAgentName, _insAgentPhone,
    ]) {
      c.clear();
    }
    _premiumFrequency = null;
    _insStartDate = null;
    _insRenewalDate = null;
    _insExpiryDate = null;

    // Health
    _healthDocType = null;
    _doctorName.clear();
    _healthAppointmentDate = null;

    // Investment
    _investmentType = InvestmentType.stocks;
    for (final c in [
      _invInstitution, _invAccount, _invUnits, _invUnitPrice,
      _invInvested, _invCurrent, _invNominee,
    ]) {
      c.clear();
    }
    _invPurchaseDate = null;
    _invMaturityDate = null;

    // Banking
    _bankingKind = BankingRecordKind.account;
    for (final c in [
      _bankName, _accountHolder, _accountNumber, _ifscCode, _branchName,
      _customerId, _upiId, _bankNominee, _cardBank, _cardHolder, _cardLast4,
    ]) {
      c.clear();
    }
    _accountType = null;
    _bankDate = null;
    _cardKind = CardKind.debit;
    _cardNetwork = CardNetwork.visa;
    _cardExpiryMonth = null;
    _cardExpiryYear = null;
    _cardThemeKey = kCardSkins.first.key;
  }

  @override
  void dispose() {
    ScreenSecurityService.instance.disable();
    for (final c in [
      _name, _tags, _notes,
      _idNumber, _holderName, _dob, _fatherName, _nationality, _vehicleClass,
      _issuingAuthority, _placeOfIssue,
      _docType, _docNumber, _issuedBy,
      _propPurchasePrice, _propCurrentValue, _propArea, _propCountry,
      _propState, _propCity, _propAddress, _propPinCode, _propMapsUrl,
      _propOwnerName, _propOwnershipPercent, _propRegNumber, _propWill,
      _propNominee, _propNomineeRelation, _propHeirs, _propTaxId,
      _propEncumbrance, _propLoanProvider, _propOutstandingLoan, _propEmi,
      _propAnnualTax, _propMaintenance, _propRent, _propOtherExpenses,
      _propReminderNote,
      _insurer, _policyNumber, _policyHolder, _sumAssured, _premiumAmount,
      _insNominee, _insAgentName, _insAgentPhone,
      _doctorName,
      _invInstitution, _invAccount, _invUnits, _invUnitPrice, _invInvested,
      _invCurrent, _invNominee,
      _bankName, _accountHolder, _accountNumber, _ifscCode, _branchName,
      _customerId, _upiId, _bankNominee,
      _cardBank, _cardHolder, _cardLast4,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  static String? _clean(String? v) {
    if (v == null) return null;
    final t = v.trim();
    return t.isEmpty ? null : t;
  }

  static double? _parseNum(TextEditingController c) {
    final raw = c.text.trim().replaceAll(',', '');
    if (raw.isEmpty) return null;
    return double.tryParse(raw);
  }

  static List<String> _parseTags(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    return trimmed
        .split(',')
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toList();
  }

  static DateTime? _tryParseDateString(String? raw) {
    final v = _clean(raw);
    if (v == null) return null;
    final dmy = RegExp(r'^(\d{1,2})[/\-.](\d{1,2})[/\-.](\d{4})$').firstMatch(v);
    if (dmy != null) {
      final d = int.tryParse(dmy.group(1)!);
      final m = int.tryParse(dmy.group(2)!);
      final y = int.tryParse(dmy.group(3)!);
      if (d != null && m != null && y != null && m >= 1 && m <= 12) {
        return DateTime(y, m, d);
      }
    }
    return DateTime.tryParse(v);
  }

  Future<DateTime?> _pickCalendarDate({
    DateTime? initial,
    DateTime? firstDate,
    DateTime? lastDate,
  }) async {
    final now = DateTime.now();
    return showDatePicker(
      context: context,
      initialDate: initial ?? now,
      firstDate: firstDate ?? DateTime(1900),
      lastDate: lastDate ?? DateTime(2100),
    );
  }

  Future<void> _pickCategory() async {
    final l10n = AppLocalizations.of(context);
    final store = CategoryStore.instance;
    final picked = await _showOptions(
      title: l10n.t('selectCategory'),
      options: [
        for (final c in store.all) (c.name, c.icon),
        (_kCreateCategory, Icons.add_rounded),
      ],
      selected: _category,
      labelBuilder: (v) =>
          v == _kCreateCategory ? l10n.t('createNewCategory') : v,
    );
    if (picked == null || !mounted) return;
    if (picked == _kCreateCategory) {
      final created = await showCreateCategorySheet(context);
      if (created != null && mounted) setState(() => _category = created.name);
      return;
    }
    setState(() => _category = picked);
  }

  Future<void> _pickCardExpiry() async {
    final now = DateTime.now();
    final years = [for (var y = now.year; y <= now.year + 20; y++) y];
    final result = await showModalBottomSheet<(int, int)>(
      context: context,
      backgroundColor: AppPalette.of(context).surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.large),
        ),
      ),
      builder: (_) => _CardExpiryPickerSheet(
        initialMonth: _cardExpiryMonth,
        initialYear: _cardExpiryYear,
        years: years,
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _cardExpiryMonth = result.$1;
      _cardExpiryYear = result.$2;
    });
  }

  ScanConfirmDraft _buildDraft() {
    final sharedTags = _parseTags(_tags.text);
    final sharedNotes = _notes.text.trim();
    final sharedName = _name.text.trim();

    switch (_walletKind) {
      case ScanWalletKind.identity:
        return ScanConfirmDraft(
          wallet: _wallet,
          name: sharedName,
          tags: sharedTags,
          notes: sharedNotes,
          protectWithBiometrics: _protect,
          identity: IdentityConfirmData(
            idType: _idType,
            documentNumber: _clean(_idNumber.text),
            holderName: _clean(_holderName.text),
            dob: DateNormalizer.normalizeDob(_dob.text) ?? _clean(_dob.text),
            gender: _idType.showsGender || _clean(_gender) != null
                ? _clean(_gender)
                : null,
            fatherName:
                _idType.showsFatherName || _clean(_fatherName.text) != null
                    ? _clean(_fatherName.text)
                    : null,
            nationality:
                _idType.showsNationality || _clean(_nationality.text) != null
                    ? _clean(_nationality.text)
                    : null,
            vehicleClass:
                _idType.showsVehicleClass || _clean(_vehicleClass.text) != null
                    ? _clean(_vehicleClass.text)
                    : null,
            issuingAuthority: _clean(_issuingAuthority.text),
            placeOfIssue: _idType.showsPlaceOfIssue
                ? _clean(_placeOfIssue.text)
                : null,
            issueDate: _idIssueDate,
            expiryDate: _idType.showsExpiry ? _idExpiryDate : null,
          ),
        );

      case ScanWalletKind.document:
        return ScanConfirmDraft(
          wallet: _wallet,
          name: sharedName,
          tags: sharedTags,
          notes: sharedNotes,
          protectWithBiometrics: _protect,
          document: DocumentConfirmData(
            category: _category,
            docType: _clean(_docType.text),
            documentNumber: _clean(_docNumber.text),
            issuedBy: _clean(_issuedBy.text),
            issueDate: _docIssueDate,
            expiryDate: _docExpiryDate,
          ),
        );

      case ScanWalletKind.property:
        return ScanConfirmDraft(
          wallet: _wallet,
          name: sharedName,
          tags: const [],
          notes: sharedNotes,
          protectWithBiometrics: _protect,
          property: PropertyConfirmData(
            propertyType: _propertyType,
            status: _propertyStatus,
            docKind: _propertyDocKind,
            purchaseDate: _propPurchaseDate,
            purchasePrice: _parseNum(_propPurchasePrice),
            currentValue: _parseNum(_propCurrentValue),
            area: _parseNum(_propArea),
            areaUnit: _areaUnit,
            country: _clean(_propCountry.text),
            state: _clean(_propState.text),
            city: _clean(_propCity.text),
            address: _clean(_propAddress.text),
            pinCode: _clean(_propPinCode.text),
            mapsUrl: _clean(_propMapsUrl.text),
            ownerName: _clean(_propOwnerName.text),
            ownershipPercent: _parseNum(_propOwnershipPercent),
            registrationNumber: _clean(_propRegNumber.text),
            registrationDate: _propRegDate,
            willDetails: _clean(_propWill.text),
            nomineeName: _clean(_propNominee.text),
            nomineeRelationship: _clean(_propNomineeRelation.text),
            legalHeirs: _parseTags(_propHeirs.text),
            taxId: _clean(_propTaxId.text),
            encumbrance: _clean(_propEncumbrance.text),
            hasLoan: _propHasLoan,
            loanProvider: _propHasLoan ? _clean(_propLoanProvider.text) : null,
            outstandingLoan:
                _propHasLoan ? _parseNum(_propOutstandingLoan) : null,
            emi: _parseNum(_propEmi),
            annualTax: _parseNum(_propAnnualTax),
            maintenanceCharges: _parseNum(_propMaintenance),
            rentalIncome: _parseNum(_propRent),
            otherExpenses: _parseNum(_propOtherExpenses),
            reminderNote: _clean(_propReminderNote.text),
            reminderDate: _propReminderDate,
          ),
        );

      case ScanWalletKind.insurance:
        return ScanConfirmDraft(
          wallet: _wallet,
          name: sharedName,
          tags: sharedTags,
          notes: sharedNotes,
          protectWithBiometrics: _protect,
          insurance: InsuranceConfirmData(
            policyType: _insuranceType,
            insurer: _clean(_insurer.text),
            policyNumber: _clean(_policyNumber.text),
            policyHolder: _clean(_policyHolder.text),
            sumAssured: _parseNum(_sumAssured),
            premiumAmount: _parseNum(_premiumAmount),
            premiumFrequency: _premiumFrequency,
            startDate: _insStartDate,
            renewalDate: _insuranceType.showsRenewal ? _insRenewalDate : null,
            expiryDate: _insExpiryDate,
            nomineeName:
                _insuranceType.showsNominee ? _clean(_insNominee.text) : null,
            agentName: _clean(_insAgentName.text),
            agentPhone: _clean(_insAgentPhone.text),
          ),
        );

      case ScanWalletKind.health:
        return ScanConfirmDraft(
          wallet: _wallet,
          name: sharedName,
          tags: sharedTags,
          notes: sharedNotes,
          protectWithBiometrics: _protect,
          health: HealthConfirmData(
            documentType: _healthDocType ?? 'Other',
            doctorName: _clean(_doctorName.text),
            nextAppointmentDate: _healthAppointmentDate,
          ),
        );

      case ScanWalletKind.investment:
        return ScanConfirmDraft(
          wallet: _wallet,
          name: sharedName,
          tags: const [],
          notes: sharedNotes,
          protectWithBiometrics: false,
          investment: InvestmentConfirmData(
            type: _investmentType,
            institution: _clean(_invInstitution.text),
            accountNumber: _clean(_invAccount.text),
            units: _showsInvestmentUnits ? _parseNum(_invUnits) : null,
            purchasePrice:
                _showsInvestmentUnits ? _parseNum(_invUnitPrice) : null,
            investedAmount: _parseNum(_invInvested),
            currentValue: _parseNum(_invCurrent),
            purchaseDate: _invPurchaseDate,
            maturityDate:
                _investmentType.hasMaturity ? _invMaturityDate : null,
            nominee: _clean(_invNominee.text),
          ),
        );

      case ScanWalletKind.banking:
        if (_bankingKind == BankingRecordKind.card) {
          return ScanConfirmDraft(
            wallet: _wallet,
            name: sharedName,
            tags: const [],
            notes: sharedNotes,
            protectWithBiometrics: false,
            bankingCard: BankingCardConfirmData(
              bank: _cardBank.text.trim(),
              holderName: _cardHolder.text.trim(),
              kind: _cardKind,
              network: _cardNetwork,
              last4: _cardLast4.text.trim(),
              expiryMonth: _cardExpiryMonth,
              expiryYear: _cardExpiryYear,
              themeKey: _cardThemeKey,
            ),
          );
        }
        final isAccount = _bankingKind == BankingRecordKind.account;
        return ScanConfirmDraft(
          wallet: _wallet,
          name: sharedName,
          tags: sharedTags,
          notes: sharedNotes,
          protectWithBiometrics: _protect,
          bankingAccount: BankingAccountConfirmData(
            kind: _bankingKind,
            bankName: _clean(_bankName.text),
            accountHolder: _clean(_accountHolder.text),
            accountNumber: _clean(_accountNumber.text),
            accountType: isAccount ? _accountType : null,
            ifscCode: _clean(_ifscCode.text)?.toUpperCase(),
            branchName: isAccount ? _clean(_branchName.text) : null,
            customerId: isAccount ? _clean(_customerId.text) : null,
            upiId: isAccount ? _clean(_upiId.text) : null,
            openedOn: _bankDate,
            nomineeName: isAccount ? _clean(_bankNominee.text) : null,
          ),
        );

      case ScanWalletKind.custom:
        return ScanConfirmDraft(
          wallet: _wallet,
          name: sharedName,
          tags: sharedTags,
          notes: sharedNotes,
          protectWithBiometrics: _protect,
          custom: CustomWalletConfirmData(
            category: _category,
            documentNumber: _clean(_docNumber.text),
            expiryDate: _docExpiryDate,
          ),
        );
    }
  }

  void _submit() {
    if (widget.saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    FocusScope.of(context).unfocus();

    final saveDraft = widget.onSaveDraft;
    if (saveDraft != null) {
      saveDraft(_buildDraft());
      return;
    }

    // Legacy standalone callback path (preserved for unit/widget tests).
    final docName = _name.text.trim().isNotEmpty
        ? _name.text.trim()
        : (_category.isNotEmpty ? _category : widget.result.detectedType);
    final updated = widget.result.copyWith(
      documentName: docName,
      documentNumber: _walletKind == ScanWalletKind.identity
          ? _idNumber.text.trim()
          : _docNumber.text.trim(),
      issueDate: _walletKind == ScanWalletKind.identity
          ? _idIssueDate
          : _docIssueDate,
      expiryDate: _walletKind == ScanWalletKind.identity
          ? _idExpiryDate
          : _docExpiryDate,
      category: _walletKind == ScanWalletKind.identity
          ? 'Identity'
          : _category,
      suggestedWallet: _wallet,
      tags: _parseTags(_tags.text),
      notes: _notes.text.trim(),
      fullName: _holderName.text.trim(),
      dob: DateNormalizer.normalizeDob(_dob.text) ?? _dob.text.trim(),
      gender: _gender ?? '',
      fatherName: _fatherName.text.trim(),
    );
    widget.onContinue(updated);
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final r = widget.result;

    return Scaffold(
      backgroundColor: palette.bg,
      body: InoBackground(
        child: SafeArea(
          child: Column(
            children: [
              _Header(
                onBack: widget.onClose,
                walletLabel: localizedWalletName(l10n, _wallet),
                onChangeWallet: widget.onChangeWallet,
              ),
              Expanded(
                child: Form(
                  key: _formKey,
                  child: ListView(
                    key: ValueKey('confirm_list_$_wallet'),
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.screen,
                      0,
                      AppSpacing.screen,
                      AppSpacing.lg,
                    ),
                    children: [
                      FadeSlideIn(
                        child: DetectionBadge(
                          detectedType: r.detectedType,
                          suggestedWallet: _wallet,
                          confidence: r.confidence,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.lg),
                      ..._buildWalletSections(context, l10n),
                    ],
                  ),
                ),
              ),
              _ActionBar(
                label: widget.onSaveDraft != null
                    ? l10n.t('save')
                    : l10n.t('continue'),
                saving: widget.saving,
                onSubmit: _submit,
                onRetake: widget.onRetake,
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildWalletSections(
    BuildContext context,
    AppLocalizations l10n,
  ) {
    switch (_walletKind) {
      case ScanWalletKind.identity:
        return _buildIdentitySections(l10n);
      case ScanWalletKind.document:
        return _buildDocumentSections(l10n);
      case ScanWalletKind.property:
        return _buildPropertySections(l10n);
      case ScanWalletKind.insurance:
        return _buildInsuranceSections(l10n);
      case ScanWalletKind.health:
        return _buildHealthSections(l10n);
      case ScanWalletKind.investment:
        return _buildInvestmentSections(l10n);
      case ScanWalletKind.banking:
        return _buildBankingSections(l10n);
      case ScanWalletKind.custom:
        return _buildCustomWalletSections(l10n);
    }
  }

  // ---- 1. Identity Wallet --------------------------------------------------

  List<Widget> _buildIdentitySections(AppLocalizations l10n) {
    final showGender = _idType.showsGender || _clean(_gender) != null;
    final showFather =
        _idType.showsFatherName || _clean(_fatherName.text) != null;
    final showNationality =
        _idType.showsNationality || _clean(_nationality.text) != null;
    final showVehicleClass =
        _idType.showsVehicleClass || _clean(_vehicleClass.text) != null;
    final showPlace = _idType.showsPlaceOfIssue;
    final showExpiry = _idType.showsExpiry || _idExpiryDate != null;

    return [
      _CardSection(
        title: 'Identity Document',
        icon: Icons.badge_rounded,
        delay: const Duration(milliseconds: 60),
        children: [
          OcrField(
            label: 'ID Type',
            child: OcrSelector(
              value: _idType.label,
              placeholder: 'Choose ID type',
              leading: Icons.badge_rounded,
              onTap: () async {
                final picked = await _showOptions(
                  title: 'ID Type',
                  options: [
                    for (final t in IdentitySubType.values)
                      (t.dbValue, Icons.badge_rounded),
                  ],
                  selected: _idType.dbValue,
                  labelBuilder: (v) => IdentitySubType.values
                      .firstWhere((e) => e.dbValue == v)
                      .label,
                );
                if (picked != null && mounted) {
                  setState(() {
                    _idType = IdentitySubType.values
                        .firstWhere((e) => e.dbValue == picked);
                  });
                }
              },
            ),
          ),
          OcrField(
            label: l10n.t('documentName'),
            optional: true,
            child: OcrTextField(
              controller: _name,
              hint: l10n.t('hintDocumentName'),
            ),
          ),
          OcrField(
            label: _idType.numberLabel,
            optional: true,
            child: OcrTextField(
              controller: _idNumber,
              hint: l10n.t('hintDocumentNumber'),
              textCapitalization: TextCapitalization.characters,
            ),
          ),
          OcrField(
            label: l10n.t('fullName'),
            optional: true,
            child: OcrTextField(
              controller: _holderName,
              hint: l10n.t('hintFullName'),
              textCapitalization: TextCapitalization.words,
            ),
          ),
          OcrField(
            label: l10n.t('dateOfBirth'),
            optional: true,
            child: OcrTextField(
              controller: _dob,
              hint: l10n.t('hintDob'),
              textCapitalization: TextCapitalization.none,
            ),
          ),
          if (showGender)
            OcrField(
              label: l10n.t('gender'),
              optional: true,
              child: _ClearableSelector(
                value: _gender,
                placeholder: l10n.t('hintGender'),
                leading: Icons.person_outline_rounded,
                onClear: _gender == null
                    ? null
                    : () => setState(() => _gender = null),
                onTap: () async {
                  final picked = await _showOptions(
                    title: l10n.t('gender'),
                    options: const [
                      ('Male', Icons.male_rounded),
                      ('Female', Icons.female_rounded),
                      ('Other', Icons.transgender_rounded),
                    ],
                    selected: _gender,
                  );
                  if (picked != null && mounted) {
                    setState(() => _gender = picked);
                  }
                },
              ),
            ),
          if (showFather)
            OcrField(
              label: l10n.t('fathersName'),
              optional: true,
              child: OcrTextField(
                controller: _fatherName,
                hint: l10n.t('hintFathersName'),
              ),
            ),
          if (showNationality)
            OcrField(
              label: 'Nationality',
              optional: true,
              child: OcrTextField(
                controller: _nationality,
                hint: 'e.g. Indian',
              ),
            ),
          if (showVehicleClass)
            OcrField(
              label: 'Vehicle Class',
              optional: true,
              child: OcrTextField(
                controller: _vehicleClass,
                hint: 'e.g. LMV, MCWG',
                textCapitalization: TextCapitalization.characters,
              ),
            ),
          OcrField(
            label: 'Issuing Authority',
            optional: true,
            child: OcrTextField(
              controller: _issuingAuthority,
              hint: 'e.g. UIDAI, Income Tax Dept',
            ),
          ),
          if (showPlace)
            OcrField(
              label: 'Place of Issue',
              optional: true,
              child: OcrTextField(
                controller: _placeOfIssue,
                hint: 'e.g. Hyderabad',
              ),
            ),
          OcrField(
            label: l10n.t('issueDate'),
            optional: true,
            child: _ClearableSelector(
              value: _idIssueDate == null ? null : _fmtDate(_idIssueDate!),
              placeholder: l10n.t('notDetected'),
              leading: Icons.event_available_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _idIssueDate == null
                  ? null
                  : () => setState(() => _idIssueDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(initial: _idIssueDate);
                if (d != null && mounted) setState(() => _idIssueDate = d);
              },
            ),
          ),
          if (showExpiry)
            OcrField(
              label: _idType == IdentitySubType.licence
                  ? 'Valid Till'
                  : l10n.t('expiryDate'),
              optional: true,
              child: _ClearableSelector(
                value: _idExpiryDate == null ? null : _fmtDate(_idExpiryDate!),
                placeholder: l10n.t('noExpiry'),
                leading: Icons.event_busy_rounded,
                trailing: Icons.calendar_today_rounded,
                onClear: _idExpiryDate == null
                    ? null
                    : () => setState(() => _idExpiryDate = null),
                onTap: () async {
                  final d = await _pickCalendarDate(initial: _idExpiryDate);
                  if (d != null && mounted) setState(() => _idExpiryDate = d);
                },
              ),
            ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _buildFilingCard(l10n, showBiometric: true),
    ];
  }

  // ---- 2. Document Wallet --------------------------------------------------

  List<Widget> _buildDocumentSections(AppLocalizations l10n) {
    return [
      _CardSection(
        title: l10n.t('document'),
        icon: Icons.description_rounded,
        delay: const Duration(milliseconds: 60),
        children: [
          OcrField(
            label: l10n.t('category'),
            child: OcrSelector(
              value: _category,
              placeholder: l10n.t('chooseCategory'),
              leading: Icons.label_rounded,
              onTap: _pickCategory,
            ),
          ),
          OcrField(
            label: l10n.t('documentName'),
            optional: true,
            child: OcrTextField(
              controller: _name,
              hint: l10n.t('hintDocumentName'),
            ),
          ),
          OcrField(
            label: l10n.t('documentType'),
            optional: true,
            child: OcrTextField(
              controller: _docType,
              hint: 'e.g. Certificate, Contract',
            ),
          ),
          OcrField(
            label: l10n.t('documentNumber'),
            optional: true,
            child: OcrTextField(
              controller: _docNumber,
              hint: l10n.t('hintDocumentNumber'),
              textCapitalization: TextCapitalization.characters,
            ),
          ),
          OcrField(
            label: 'Issued By',
            optional: true,
            child: OcrTextField(
              controller: _issuedBy,
              hint: 'e.g. University, Employer',
            ),
          ),
          OcrField(
            label: l10n.t('issueDate'),
            optional: true,
            child: _ClearableSelector(
              value: _docIssueDate == null ? null : _fmtDate(_docIssueDate!),
              placeholder: l10n.t('notDetected'),
              leading: Icons.event_available_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _docIssueDate == null
                  ? null
                  : () => setState(() => _docIssueDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(initial: _docIssueDate);
                if (d != null && mounted) setState(() => _docIssueDate = d);
              },
            ),
          ),
          OcrField(
            label: l10n.t('expiryDate'),
            optional: true,
            child: _ClearableSelector(
              value: _docExpiryDate == null ? null : _fmtDate(_docExpiryDate!),
              placeholder: l10n.t('noExpiry'),
              leading: Icons.event_busy_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _docExpiryDate == null
                  ? null
                  : () => setState(() => _docExpiryDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(initial: _docExpiryDate);
                if (d != null && mounted) setState(() => _docExpiryDate = d);
              },
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _buildFilingCard(l10n, showBiometric: true),
    ];
  }

  // ---- 3. Property Wallet --------------------------------------------------

  List<Widget> _buildPropertySections(AppLocalizations l10n) {
    final symbol = _currency.symbol;
    return [
      _CardSection(
        title: l10n.t('basicInformation'),
        icon: Icons.home_work_rounded,
        delay: const Duration(milliseconds: 60),
        children: [
          OcrField(
            label: l10n.t('propertyName'),
            child: OcrTextField(
              controller: _name,
              hint: l10n.t('propertyNameHint'),
              validator: (v) =>
                  (v ?? '').trim().isEmpty ? l10n.t('enterPropertyName') : null,
            ),
          ),
          OcrField(
            label: l10n.t('propertyType'),
            child: OcrSelector(
              value: _propertyType.localizedLabel(l10n),
              placeholder: l10n.t('propertyType'),
              leading: _propertyType.icon,
              onTap: () async {
                final picked = await _showOptions(
                  title: l10n.t('propertyType'),
                  options: [
                    for (final t in PropertyType.values) (t.name, t.icon),
                  ],
                  selected: _propertyType.name,
                  labelBuilder: (v) =>
                      PropertyTypeX.fromName(v).localizedLabel(l10n),
                );
                if (picked != null && mounted) {
                  setState(() => _propertyType = PropertyTypeX.fromName(picked));
                }
              },
            ),
          ),
          OcrField(
            label: l10n.t('status'),
            child: OcrSelector(
              value: _propertyStatus.localizedLabel(l10n),
              placeholder: l10n.t('status'),
              leading: _propertyStatus.icon,
              onTap: () async {
                final picked = await _showOptions(
                  title: l10n.t('status'),
                  options: [
                    for (final s in PropertyStatus.values) (s.name, s.icon),
                  ],
                  selected: _propertyStatus.name,
                  labelBuilder: (v) =>
                      PropertyStatusX.fromName(v).localizedLabel(l10n),
                );
                if (picked != null && mounted) {
                  setState(
                    () => _propertyStatus = PropertyStatusX.fromName(picked),
                  );
                }
              },
            ),
          ),
          OcrField(
            label: l10n.t('documentType'),
            child: OcrSelector(
              value: _propertyDocKind.localizedLabel(l10n),
              placeholder: l10n.t('documentType'),
              leading: _propertyDocKind.icon,
              onTap: () async {
                final picked = await _showOptions(
                  title: l10n.t('documentType'),
                  options: [
                    for (final k in PropertyDocKind.values) (k.name, k.icon),
                  ],
                  selected: _propertyDocKind.name,
                  labelBuilder: (v) =>
                      PropertyDocKindX.fromName(v).localizedLabel(l10n),
                );
                if (picked != null && mounted) {
                  setState(
                    () => _propertyDocKind = PropertyDocKindX.fromName(picked),
                  );
                }
              },
            ),
          ),
          OcrField(
            label: l10n.t('purchaseDate'),
            optional: true,
            child: _ClearableSelector(
              value: _propPurchaseDate == null
                  ? null
                  : _fmtDate(_propPurchaseDate!),
              placeholder: l10n.t('selectADate'),
              leading: Icons.event_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _propPurchaseDate == null
                  ? null
                  : () => setState(() => _propPurchaseDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(
                  initial: _propPurchaseDate,
                  lastDate: DateTime.now(),
                );
                if (d != null && mounted) setState(() => _propPurchaseDate = d);
              },
            ),
          ),
          _ResponsiveFieldRow(
            first: OcrField(
              label: l10n.t('purchasePrice'),
              optional: true,
              child: _NumberTextField(
                controller: _propPurchasePrice,
                hint: '0',
                prefixText: '$symbol ',
              ),
            ),
            second: OcrField(
              label: l10n.t('currentValue'),
              optional: true,
              child: _NumberTextField(
                controller: _propCurrentValue,
                hint: '0',
                prefixText: '$symbol ',
              ),
            ),
          ),
          _ResponsiveFieldRow(
            first: OcrField(
              label: l10n.t('area'),
              optional: true,
              child: _NumberTextField(
                controller: _propArea,
                hint: '0',
              ),
            ),
            second: OcrField(
              label: l10n.t('unit'),
              child: OcrSelector(
                value: _areaUnit.label,
                placeholder: l10n.t('unit'),
                leading: Icons.square_foot_rounded,
                onTap: () async {
                  final picked = await _showOptions(
                    title: l10n.t('areaUnit'),
                    options: [
                      for (final u in AreaUnit.values)
                        (u.name, Icons.square_foot_rounded),
                    ],
                    selected: _areaUnit.name,
                    labelBuilder: (v) => AreaUnit.values
                        .firstWhere((u) => u.name == v)
                        .label,
                  );
                  if (picked != null && mounted) {
                    setState(() {
                      _areaUnit = AreaUnit.values
                          .firstWhere((u) => u.name == picked);
                    });
                  }
                },
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _CollapsibleSection(
        title: l10n.t('location'),
        icon: Icons.location_on_rounded,
        expanded: _expandedPropSections.contains('location'),
        onToggle: () => _togglePropSection('location'),
        children: [
          OcrField(
            label: l10n.t('country'),
            optional: true,
            child: OcrTextField(controller: _propCountry, hint: 'India'),
          ),
          _ResponsiveFieldRow(
            first: OcrField(
              label: l10n.t('stateRegion'),
              optional: true,
              child: OcrTextField(controller: _propState, hint: 'State'),
            ),
            second: OcrField(
              label: l10n.t('city'),
              optional: true,
              child: OcrTextField(controller: _propCity, hint: 'City'),
            ),
          ),
          OcrField(
            label: l10n.t('fullAddress'),
            optional: true,
            child: OcrTextField(
              controller: _propAddress,
              hint: l10n.t('fullAddressHint'),
              maxLines: 2,
            ),
          ),
          OcrField(
            label: l10n.t('pinCode'),
            optional: true,
            child: OcrTextField(
              controller: _propPinCode,
              hint: '500001',
              textCapitalization: TextCapitalization.none,
            ),
          ),
          OcrField(
            label: l10n.t('googleMapsLink'),
            optional: true,
            child: OcrTextField(
              controller: _propMapsUrl,
              hint: 'https://maps.google.com/...',
              textCapitalization: TextCapitalization.none,
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.sm),
      _CollapsibleSection(
        title: l10n.t('ownership'),
        icon: Icons.person_pin_rounded,
        expanded: _expandedPropSections.contains('ownership'),
        onToggle: () => _togglePropSection('ownership'),
        children: [
          OcrField(
            label: l10n.t('ownerName'),
            optional: true,
            child: OcrTextField(
              controller: _propOwnerName,
              hint: l10n.t('ownerName'),
            ),
          ),
          OcrField(
            label: l10n.t('ownershipShare'),
            optional: true,
            child: _NumberTextField(
              controller: _propOwnershipPercent,
              hint: '100',
            ),
          ),
          OcrField(
            label: l10n.t('registrationNo'),
            optional: true,
            child: OcrTextField(
              controller: _propRegNumber,
              hint: l10n.t('registrationNo'),
              textCapitalization: TextCapitalization.characters,
            ),
          ),
          OcrField(
            label: l10n.t('registrationDate'),
            optional: true,
            child: _ClearableSelector(
              value: _propRegDate == null ? null : _fmtDate(_propRegDate!),
              placeholder: l10n.t('selectADate'),
              leading: Icons.event_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _propRegDate == null
                  ? null
                  : () => setState(() => _propRegDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(
                  initial: _propRegDate,
                  lastDate: DateTime.now(),
                );
                if (d != null && mounted) setState(() => _propRegDate = d);
              },
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.sm),
      _CollapsibleSection(
        title: l10n.t('legalDetails'),
        icon: Icons.gavel_rounded,
        expanded: _expandedPropSections.contains('legal'),
        onToggle: () => _togglePropSection('legal'),
        children: [
          OcrField(
            label: l10n.t('willDetails'),
            optional: true,
            child: OcrTextField(
              controller: _propWill,
              hint: l10n.t('willDetails'),
            ),
          ),
          OcrField(
            label: l10n.t('nominee'),
            optional: true,
            child: OcrTextField(
              controller: _propNominee,
              hint: l10n.t('nominee'),
            ),
          ),
          OcrField(
            label: l10n.t('relationship'),
            optional: true,
            child: OcrTextField(
              controller: _propNomineeRelation,
              hint: l10n.t('relationshipHintSpouse'),
            ),
          ),
          OcrField(
            label: l10n.t('legalHeirs'),
            optional: true,
            child: OcrTextField(
              controller: _propHeirs,
              hint: l10n.t('commaSeparatedNames'),
            ),
          ),
          OcrField(
            label: l10n.t('propertyTaxId'),
            optional: true,
            child: OcrTextField(
              controller: _propTaxId,
              hint: l10n.t('propertyTaxId'),
              textCapitalization: TextCapitalization.characters,
            ),
          ),
          OcrField(
            label: l10n.t('encumbrance'),
            optional: true,
            child: OcrTextField(
              controller: _propEncumbrance,
              hint: l10n.t('encumbranceHintNone'),
            ),
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: Text(
              l10n.t('loanAgainstProperty'),
              style: AppText.subtitle.copyWith(
                color: AppPalette.of(context).textPrimary,
                fontSize: 13.5,
              ),
            ),
            activeTrackColor: AppColors.primaryGreen,
            value: _propHasLoan,
            onChanged: (v) => setState(() => _propHasLoan = v),
          ),
          if (_propHasLoan) ...[
            OcrField(
              label: l10n.t('loanProvider'),
              optional: true,
              child: OcrTextField(
                controller: _propLoanProvider,
                hint: 'e.g. HDFC Home Loans',
              ),
            ),
            OcrField(
              label: l10n.t('outstanding'),
              optional: true,
              child: _NumberTextField(
                controller: _propOutstandingLoan,
                hint: '0',
                prefixText: '$symbol ',
              ),
            ),
          ],
        ],
      ),
      const SizedBox(height: AppSpacing.sm),
      _CollapsibleSection(
        title: l10n.t('financialInformation'),
        icon: Icons.payments_rounded,
        expanded: _expandedPropSections.contains('financial'),
        onToggle: () => _togglePropSection('financial'),
        children: [
          OcrField(
            label: l10n.t('emiPerMonth'),
            optional: true,
            child: _NumberTextField(
              controller: _propEmi,
              hint: '0',
              prefixText: '$symbol ',
            ),
          ),
          OcrField(
            label: l10n.t('annualPropertyTax'),
            optional: true,
            child: _NumberTextField(
              controller: _propAnnualTax,
              hint: '0',
              prefixText: '$symbol ',
            ),
          ),
          OcrField(
            label: l10n.t('maintenancePerYear'),
            optional: true,
            child: _NumberTextField(
              controller: _propMaintenance,
              hint: '0',
              prefixText: '$symbol ',
            ),
          ),
          OcrField(
            label: l10n.t('rentalIncomePerMonth'),
            optional: true,
            child: _NumberTextField(
              controller: _propRent,
              hint: '0',
              prefixText: '$symbol ',
            ),
          ),
          OcrField(
            label: l10n.t('otherExpensesPerYear'),
            optional: true,
            child: _NumberTextField(
              controller: _propOtherExpenses,
              hint: '0',
              prefixText: '$symbol ',
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.sm),
      _CollapsibleSection(
        title: l10n.t('reminder'),
        icon: Icons.notifications_active_rounded,
        expanded: _expandedPropSections.contains('reminder'),
        onToggle: () => _togglePropSection('reminder'),
        children: [
          OcrField(
            label: l10n.t('importantReminder'),
            optional: true,
            child: OcrTextField(
              controller: _propReminderNote,
              hint: l10n.t('importantReminderHint'),
            ),
          ),
          OcrField(
            label: l10n.t('reminderDate'),
            optional: true,
            child: _ClearableSelector(
              value: _propReminderDate == null
                  ? null
                  : _fmtDate(_propReminderDate!),
              placeholder: l10n.t('selectADate'),
              leading: Icons.event_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _propReminderDate == null
                  ? null
                  : () => setState(() => _propReminderDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(
                  initial: _propReminderDate,
                  firstDate: DateTime.now(),
                );
                if (d != null && mounted) {
                  setState(() => _propReminderDate = d);
                }
              },
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _CardSection(
        title: l10n.t('notes'),
        icon: Icons.sticky_note_2_rounded,
        children: [
          OcrField(
            label: l10n.t('notes'),
            optional: true,
            child: OcrTextField(
              controller: _notes,
              hint: l10n.t('hintNotes'),
              maxLines: 3,
              textCapitalization: TextCapitalization.sentences,
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _BiometricToggle(
        value: _protect,
        onChanged: (v) => setState(() => _protect = v),
      ),
    ];
  }

  void _togglePropSection(String key) {
    setState(() {
      if (!_expandedPropSections.remove(key)) {
        _expandedPropSections.add(key);
      }
    });
  }

  // ---- 4. Insurance Wallet -------------------------------------------------

  List<Widget> _buildInsuranceSections(AppLocalizations l10n) {
    final symbol = _currency.symbol;
    return [
      _CardSection(
        title: 'Policy Details',
        icon: Icons.shield_rounded,
        delay: const Duration(milliseconds: 60),
        children: [
          OcrField(
            label: 'Policy Type',
            child: OcrSelector(
              value: _insuranceType.label,
              placeholder: 'Choose policy type',
              leading: Icons.shield_rounded,
              onTap: () async {
                final picked = await _showOptions(
                  title: 'Policy Type',
                  options: [
                    for (final t in InsurancePolicyType.values)
                      (t.dbValue, Icons.shield_rounded),
                  ],
                  selected: _insuranceType.dbValue,
                  labelBuilder: (v) => InsurancePolicyType.values
                      .firstWhere((e) => e.dbValue == v)
                      .label,
                );
                if (picked != null && mounted) {
                  setState(() {
                    _insuranceType = InsurancePolicyType.values
                        .firstWhere((e) => e.dbValue == picked);
                  });
                }
              },
            ),
          ),
          OcrField(
            label: 'Policy Name',
            optional: true,
            child: OcrTextField(
              controller: _name,
              hint: 'e.g. Family Floater Plan',
            ),
          ),
          OcrField(
            label: 'Insurer',
            optional: true,
            child: OcrTextField(
              controller: _insurer,
              hint: 'e.g. HDFC ERGO, LIC',
            ),
          ),
          OcrField(
            label: 'Policy Number',
            optional: true,
            child: OcrTextField(
              controller: _policyNumber,
              hint: 'Policy number',
              textCapitalization: TextCapitalization.characters,
            ),
          ),
          OcrField(
            label: 'Policy Holder',
            optional: true,
            child: OcrTextField(
              controller: _policyHolder,
              hint: l10n.t('hintFullName'),
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _CardSection(
        title: 'Coverage & Dates',
        icon: Icons.payments_rounded,
        delay: const Duration(milliseconds: 110),
        children: [
          _ResponsiveFieldRow(
            first: OcrField(
              label: 'Sum Assured',
              optional: true,
              child: _NumberTextField(
                controller: _sumAssured,
                hint: '0',
                prefixText: '$symbol ',
              ),
            ),
            second: OcrField(
              label: 'Premium Amount',
              optional: true,
              child: _NumberTextField(
                controller: _premiumAmount,
                hint: '0',
                prefixText: '$symbol ',
              ),
            ),
          ),
          OcrField(
            label: 'Premium Frequency',
            optional: true,
            child: _ClearableSelector(
              value: _premiumFrequency?.label,
              placeholder: 'Monthly / Quarterly / Yearly',
              leading: Icons.autorenew_rounded,
              onClear: _premiumFrequency == null
                  ? null
                  : () => setState(() => _premiumFrequency = null),
              onTap: () async {
                final picked = await _showOptions(
                  title: 'Premium Frequency',
                  options: [
                    for (final f in PremiumFrequency.values)
                      (f.dbValue, Icons.autorenew_rounded),
                  ],
                  selected: _premiumFrequency?.dbValue,
                  labelBuilder: (v) => PremiumFrequency.values
                      .firstWhere((e) => e.dbValue == v)
                      .label,
                );
                if (picked != null && mounted) {
                  setState(() {
                    _premiumFrequency = PremiumFrequency.values
                        .firstWhere((e) => e.dbValue == picked);
                  });
                }
              },
            ),
          ),
          OcrField(
            label: 'Start Date',
            optional: true,
            child: _ClearableSelector(
              value: _insStartDate == null ? null : _fmtDate(_insStartDate!),
              placeholder: l10n.t('selectADate'),
              leading: Icons.event_available_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _insStartDate == null
                  ? null
                  : () => setState(() => _insStartDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(initial: _insStartDate);
                if (d != null && mounted) setState(() => _insStartDate = d);
              },
            ),
          ),
          if (_insuranceType.showsRenewal)
            OcrField(
              label: 'Renewal Date',
              optional: true,
              child: _ClearableSelector(
                value: _insRenewalDate == null
                    ? null
                    : _fmtDate(_insRenewalDate!),
                placeholder: l10n.t('selectADate'),
                leading: Icons.event_repeat_rounded,
                trailing: Icons.calendar_today_rounded,
                onClear: _insRenewalDate == null
                    ? null
                    : () => setState(() => _insRenewalDate = null),
                onTap: () async {
                  final d = await _pickCalendarDate(initial: _insRenewalDate);
                  if (d != null && mounted) setState(() => _insRenewalDate = d);
                },
              ),
            ),
          OcrField(
            label: l10n.t('expiryDate'),
            optional: true,
            child: _ClearableSelector(
              value: _insExpiryDate == null ? null : _fmtDate(_insExpiryDate!),
              placeholder: l10n.t('noExpiry'),
              leading: Icons.event_busy_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _insExpiryDate == null
                  ? null
                  : () => setState(() => _insExpiryDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(initial: _insExpiryDate);
                if (d != null && mounted) setState(() => _insExpiryDate = d);
              },
            ),
          ),
          if (_insuranceType.showsNominee)
            OcrField(
              label: l10n.t('nominee'),
              optional: true,
              child: OcrTextField(
                controller: _insNominee,
                hint: l10n.t('nominee'),
              ),
            ),
          OcrField(
            label: 'Agent Name',
            optional: true,
            child: OcrTextField(
              controller: _insAgentName,
              hint: 'Agent name',
            ),
          ),
          OcrField(
            label: 'Agent Phone',
            optional: true,
            child: _NumberTextField(
              controller: _insAgentPhone,
              hint: 'Phone number',
              isPhone: true,
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _buildFilingCard(l10n, showBiometric: true),
    ];
  }

  // ---- 5. Health Wallet ----------------------------------------------------

  List<Widget> _buildHealthSections(AppLocalizations l10n) {
    final palette = AppPalette.of(context);
    OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.chip),
          borderSide: BorderSide(color: c, width: w),
        );
    return [
      _CardSection(
        title: l10n.t('healthDetails'),
        icon: Icons.medical_services_rounded,
        delay: const Duration(milliseconds: 60),
        children: [
          OcrField(
            label: l10n.t('documentType'),
            child: DropdownButtonFormField<String>(
              isExpanded: true,
              initialValue: _healthDocType,
              dropdownColor:
                  palette.isDark ? palette.surface : Colors.white,
              style: AppText.body.copyWith(color: palette.textPrimary),
              decoration: InputDecoration(
                hintText: l10n.t('chooseDocumentType'),
                hintStyle: AppText.body.copyWith(color: palette.textFaint),
                prefixIcon: Icon(
                  Icons.medical_services_rounded,
                  color: AppColors.primaryGreen,
                  size: 19,
                ),
                filled: true,
                fillColor: palette.surfaceVariant,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                border: border(palette.border),
                enabledBorder: border(palette.border),
                focusedBorder: border(AppColors.primaryGreen, 1.6),
                errorBorder: border(AppColors.critical),
                focusedErrorBorder: border(AppColors.critical, 1.6),
              ),
              items: [
                for (final t in kHealthDocumentTypes)
                  DropdownMenuItem(value: t, child: Text(t)),
              ],
              validator: (v) => (v == null || v.isEmpty)
                  ? l10n.t('pleaseChooseDocumentType')
                  : null,
              onChanged: (v) => setState(() => _healthDocType = v),
            ),
          ),
          OcrField(
            label: l10n.t('hospitalName'),
            optional: true,
            child: OcrTextField(
              controller: _name,
              hint: l10n.t('hintHospitalName'),
            ),
          ),
          OcrField(
            label: l10n.t('doctorName'),
            optional: true,
            child: OcrTextField(
              controller: _doctorName,
              hint: l10n.t('hintDoctorName'),
            ),
          ),
          OcrField(
            label: l10n.t('nextAppointmentDate'),
            optional: true,
            child: _ClearableSelector(
              value: _healthAppointmentDate == null
                  ? null
                  : _fmtDate(_healthAppointmentDate!),
              placeholder: l10n.t('selectAppointmentDate'),
              leading: Icons.event_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _healthAppointmentDate == null
                  ? null
                  : () => setState(() => _healthAppointmentDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(
                  initial: _healthAppointmentDate,
                  firstDate: DateTime.now(),
                );
                if (d != null && mounted) {
                  setState(() => _healthAppointmentDate = d);
                }
              },
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _buildFilingCard(l10n, showBiometric: true),
    ];
  }

  // ---- 6. Investment Wallet ------------------------------------------------

  List<Widget> _buildInvestmentSections(AppLocalizations l10n) {
    final symbol = _currency.symbol;
    return [
      _CardSection(
        title: l10n.t('instrument'),
        icon: _investmentType.icon,
        delay: const Duration(milliseconds: 60),
        children: [
          OcrField(
            label: l10n.t('investmentType'),
            child: OcrSelector(
              value: _investmentType.localizedLabel(l10n),
              placeholder: l10n.t('investmentType'),
              leading: _investmentType.icon,
              onTap: () async {
                final picked = await _showOptions(
                  title: l10n.t('investmentType'),
                  options: [
                    for (final t in InvestmentType.values) (t.name, t.icon),
                  ],
                  selected: _investmentType.name,
                  labelBuilder: (v) =>
                      InvestmentTypeX.fromName(v).localizedLabel(l10n),
                );
                if (picked != null && mounted) {
                  setState(
                    () => _investmentType = InvestmentTypeX.fromName(picked),
                  );
                }
              },
            ),
          ),
          OcrField(
            label: l10n.t('investmentName'),
            child: OcrTextField(
              controller: _name,
              hint: l10n.t('investmentNameHint'),
              validator: (v) =>
                  (v ?? '').trim().isEmpty ? l10n.t('enterAName') : null,
            ),
          ),
          OcrField(
            label: l10n.t('institutionBroker'),
            optional: true,
            child: OcrTextField(
              controller: _invInstitution,
              hint: l10n.t('institutionBrokerHint'),
            ),
          ),
          OcrField(
            label: l10n.t('accountFolioNumber'),
            optional: true,
            child: OcrTextField(
              controller: _invAccount,
              hint: l10n.t('onlyLast4DigitsShown'),
              textCapitalization: TextCapitalization.characters,
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _CardSection(
        title: l10n.t('amounts'),
        icon: Icons.payments_rounded,
        delay: const Duration(milliseconds: 110),
        children: [
          if (_showsInvestmentUnits)
            _ResponsiveFieldRow(
              first: OcrField(
                label: l10n.t('units'),
                optional: true,
                child: _NumberTextField(controller: _invUnits, hint: '0'),
              ),
              second: OcrField(
                label: l10n.t('pricePerUnit'),
                optional: true,
                child: _NumberTextField(
                  controller: _invUnitPrice,
                  hint: '0',
                  prefixText: '$symbol ',
                ),
              ),
            ),
          _ResponsiveFieldRow(
            first: OcrField(
              label: l10n.t('investedAmount'),
              optional: true,
              child: _NumberTextField(
                controller: _invInvested,
                hint: '0',
                prefixText: '$symbol ',
              ),
            ),
            second: OcrField(
              label: l10n.t('currentValue'),
              optional: true,
              child: _NumberTextField(
                controller: _invCurrent,
                hint: '0',
                prefixText: '$symbol ',
              ),
            ),
          ),
          OcrField(
            label: l10n.t('purchaseDate'),
            optional: true,
            child: _ClearableSelector(
              value:
                  _invPurchaseDate == null ? null : _fmtDate(_invPurchaseDate!),
              placeholder: l10n.t('selectADate'),
              leading: Icons.event_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _invPurchaseDate == null
                  ? null
                  : () => setState(() => _invPurchaseDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(
                  initial: _invPurchaseDate,
                  lastDate: DateTime.now(),
                );
                if (d != null && mounted) setState(() => _invPurchaseDate = d);
              },
            ),
          ),
          if (_investmentType.hasMaturity)
            OcrField(
              label: l10n.t('maturityDate'),
              optional: true,
              child: _ClearableSelector(
                value: _invMaturityDate == null
                    ? null
                    : _fmtDate(_invMaturityDate!),
                placeholder: l10n.t('selectADate'),
                leading: Icons.event_available_rounded,
                trailing: Icons.calendar_today_rounded,
                onClear: _invMaturityDate == null
                    ? null
                    : () => setState(() => _invMaturityDate = null),
                onTap: () async {
                  final d = await _pickCalendarDate(
                    initial: _invMaturityDate,
                    firstDate: DateTime.now(),
                  );
                  if (d != null && mounted) {
                    setState(() => _invMaturityDate = d);
                  }
                },
              ),
            ),
          OcrField(
            label: l10n.t('nominee'),
            optional: true,
            child: OcrTextField(
              controller: _invNominee,
              hint: l10n.t('nominee'),
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _CardSection(
        title: l10n.t('notes'),
        icon: Icons.sticky_note_2_rounded,
        children: [
          OcrField(
            label: l10n.t('notes'),
            optional: true,
            child: OcrTextField(
              controller: _notes,
              hint: l10n.t('investmentNotesHint'),
              maxLines: 3,
              textCapitalization: TextCapitalization.sentences,
            ),
          ),
        ],
      ),
    ];
  }

  // ---- 7. Banking Wallet (Account / Statement / Card) ----------------------

  List<Widget> _buildBankingSections(AppLocalizations l10n) {
    final palette = AppPalette.of(context);
    return [
      _CardSection(
        title: 'Banking Record Type',
        icon: Icons.account_balance_rounded,
        delay: const Duration(milliseconds: 50),
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final textScale =
                  MediaQuery.textScalerOf(context).scale(14) / 14.0;
              final wrapChips = constraints.maxWidth < 310.0 * textScale;
              if (wrapChips) {
                return Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final kind in BankingRecordKind.values)
                      _SegmentChip(
                        label: kind.label,
                        selected: _bankingKind == kind,
                        onTap: () {
                          HapticFeedback.selectionClick();
                          setState(() => _bankingKind = kind);
                        },
                      ),
                  ],
                );
              }
              return Row(
                children: [
                  for (var i = 0; i < BankingRecordKind.values.length; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(
                      child: _SegmentChip(
                        label: BankingRecordKind.values[i].label,
                        selected: _bankingKind == BankingRecordKind.values[i],
                        onTap: () {
                          HapticFeedback.selectionClick();
                          setState(
                            () => _bankingKind = BankingRecordKind.values[i],
                          );
                        },
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      if (_bankingKind == BankingRecordKind.card) ...[
        _CardSection(
          title: l10n.t('cardDetails'),
          icon: Icons.credit_card_rounded,
          delay: const Duration(milliseconds: 90),
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: AppColors.primaryGreen.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(AppRadius.chip),
                border: Border.all(
                  color: AppColors.primaryGreen.withValues(alpha: 0.28),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.verified_user_rounded,
                    size: 17,
                    color: AppColors.primaryGreen,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Last 4 digits only. No full card number, CVV, PIN, or card image will be stored.',
                      style: AppText.caption.copyWith(
                        color: palette.textSecondary,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            OcrField(
              label: l10n.t('cardName'),
              child: OcrTextField(
                controller: _name,
                hint: l10n.t('cardNameHint'),
                validator: (v) =>
                    (v ?? '').trim().isEmpty ? l10n.t('nameThisCard') : null,
              ),
            ),
            OcrField(
              label: l10n.t('bankName'),
              child: OcrTextField(
                controller: _cardBank,
                hint: l10n.t('bankNameHint'),
                validator: (v) =>
                    (v ?? '').trim().isEmpty ? l10n.t('enterTheBank') : null,
              ),
            ),
            OcrField(
              label: l10n.t('cardHolderName'),
              child: OcrTextField(
                controller: _cardHolder,
                hint: l10n.t('asPrintedOnCard'),
                validator: (v) => (v ?? '').trim().isEmpty
                    ? l10n.t('enterTheHolderName')
                    : null,
              ),
            ),
            _ResponsiveFieldRow(
              first: OcrField(
                label: l10n.t('cardType'),
                child: OcrSelector(
                  value: _cardKind.localizedLabel(l10n),
                  placeholder: l10n.t('cardType'),
                  leading: Icons.style_rounded,
                  onTap: () async {
                    final picked = await _showOptions(
                      title: l10n.t('cardType'),
                      options: [
                        for (final k in CardKind.values)
                          (k.name, Icons.style_rounded),
                      ],
                      selected: _cardKind.name,
                      labelBuilder: (v) =>
                          CardKindX.fromName(v).localizedLabel(l10n),
                    );
                    if (picked != null && mounted) {
                      setState(() => _cardKind = CardKindX.fromName(picked));
                    }
                  },
                ),
              ),
              second: OcrField(
                label: l10n.t('network'),
                child: OcrSelector(
                  value: _cardNetwork.label,
                  placeholder: l10n.t('network'),
                  leading: Icons.hub_rounded,
                  onTap: () async {
                    final picked = await _showOptions(
                      title: l10n.t('cardNetwork'),
                      options: [
                        for (final n in CardNetwork.values)
                          (n.name, Icons.hub_rounded),
                      ],
                      selected: _cardNetwork.name,
                      labelBuilder: (v) => CardNetworkX.fromName(v).label,
                    );
                    if (picked != null && mounted) {
                      setState(
                        () => _cardNetwork = CardNetworkX.fromName(picked),
                      );
                    }
                  },
                ),
              ),
            ),
            _ResponsiveFieldRow(
              first: OcrField(
                label: l10n.t('last4Digits'),
                child: _Last4TextField(
                  controller: _cardLast4,
                  validator: (v) => (v ?? '').trim().length == 4
                      ? null
                      : l10n.t('enterLast4Digits'),
                ),
              ),
              second: OcrField(
                label: l10n.t('expiry'),
                optional: true,
                child: _ClearableSelector(
                  value: _cardExpiryMonth == null || _cardExpiryYear == null
                      ? null
                      : '${_cardExpiryMonth.toString().padLeft(2, '0')} / $_cardExpiryYear',
                  placeholder: 'MM / YYYY',
                  leading: Icons.event_rounded,
                  trailing: Icons.calendar_today_rounded,
                  onClear: _cardExpiryMonth == null
                      ? null
                      : () => setState(() {
                            _cardExpiryMonth = null;
                            _cardExpiryYear = null;
                          }),
                  onTap: _pickCardExpiry,
                ),
              ),
            ),
            OcrField(
              label: l10n.t('cardColour'),
              child: Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (final skin in kCardSkins)
                    GestureDetector(
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => _cardThemeKey = skin.key);
                      },
                      child: Container(
                        width: 48,
                        height: 34,
                        decoration: BoxDecoration(
                          gradient: skin.gradient,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: skin.key == _cardThemeKey
                                ? palette.textPrimary
                                : Colors.transparent,
                            width: 2,
                          ),
                        ),
                        child: skin.key == _cardThemeKey
                            ? const Icon(
                                Icons.check_rounded,
                                color: Colors.white,
                                size: 17,
                              )
                            : null,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        _CardSection(
          title: l10n.t('notes'),
          icon: Icons.sticky_note_2_rounded,
          children: [
            OcrField(
              label: l10n.t('notes'),
              optional: true,
              child: OcrTextField(
                controller: _notes,
                hint: l10n.t('cardNotesHint'),
                maxLines: 3,
                textCapitalization: TextCapitalization.sentences,
              ),
            ),
          ],
        ),
      ] else ...[
        _CardSection(
          title: _bankingKind == BankingRecordKind.account
              ? 'Bank Account Details'
              : 'Bank Statement Details',
          icon: Icons.account_balance_rounded,
          delay: const Duration(milliseconds: 90),
          children: [
            OcrField(
              label: _bankingKind == BankingRecordKind.account
                  ? 'Account Title'
                  : 'Statement Title',
              optional: true,
              child: OcrTextField(
                controller: _name,
                hint: _bankingKind == BankingRecordKind.account
                    ? 'e.g. HDFC Salary Account'
                    : 'e.g. March 2026 Statement',
              ),
            ),
            OcrField(
              label: l10n.t('bankName'),
              optional: true,
              child: OcrTextField(
                controller: _bankName,
                hint: l10n.t('bankNameHint'),
              ),
            ),
            OcrField(
              label: 'Account Holder',
              optional: true,
              child: OcrTextField(
                controller: _accountHolder,
                hint: l10n.t('hintFullName'),
              ),
            ),
            OcrField(
              label: 'Account Number',
              optional: true,
              child: OcrTextField(
                controller: _accountNumber,
                hint: 'Account number',
                textCapitalization: TextCapitalization.characters,
              ),
            ),
            if (_bankingKind == BankingRecordKind.account)
              OcrField(
                label: 'Account Type',
                optional: true,
                child: _ClearableSelector(
                  value: _accountType?.label,
                  placeholder: 'Savings / Current / Salary',
                  leading: Icons.account_balance_wallet_rounded,
                  onClear: _accountType == null
                      ? null
                      : () => setState(() => _accountType = null),
                  onTap: () async {
                    final picked = await _showOptions(
                      title: 'Account Type',
                      options: [
                        for (final t in BankAccountType.values)
                          (t.dbValue, Icons.account_balance_rounded),
                      ],
                      selected: _accountType?.dbValue,
                      labelBuilder: (v) => BankAccountType.values
                          .firstWhere((e) => e.dbValue == v)
                          .label,
                    );
                    if (picked != null && mounted) {
                      setState(() {
                        _accountType = BankAccountType.values
                            .firstWhere((e) => e.dbValue == picked);
                      });
                    }
                  },
                ),
              ),
            OcrField(
              label: 'IFSC Code',
              optional: true,
              child: OcrTextField(
                controller: _ifscCode,
                hint: 'e.g. HDFC0001234',
                textCapitalization: TextCapitalization.characters,
              ),
            ),
            if (_bankingKind == BankingRecordKind.account) ...[
              OcrField(
                label: 'Branch Name',
                optional: true,
                child: OcrTextField(
                  controller: _branchName,
                  hint: 'Branch name',
                ),
              ),
              OcrField(
                label: 'Customer ID',
                optional: true,
                child: OcrTextField(
                  controller: _customerId,
                  hint: 'Customer ID',
                  textCapitalization: TextCapitalization.characters,
                ),
              ),
              OcrField(
                label: 'UPI ID',
                optional: true,
                child: OcrTextField(
                  controller: _upiId,
                  hint: 'name@bank',
                  textCapitalization: TextCapitalization.none,
                ),
              ),
            ],
            OcrField(
              label: _bankingKind == BankingRecordKind.account
                  ? 'Opened On'
                  : 'Statement Date',
              optional: true,
              child: _ClearableSelector(
                value: _bankDate == null ? null : _fmtDate(_bankDate!),
                placeholder: l10n.t('selectADate'),
                leading: Icons.event_rounded,
                trailing: Icons.calendar_today_rounded,
                onClear: _bankDate == null
                    ? null
                    : () => setState(() => _bankDate = null),
                onTap: () async {
                  final d = await _pickCalendarDate(initial: _bankDate);
                  if (d != null && mounted) setState(() => _bankDate = d);
                },
              ),
            ),
            if (_bankingKind == BankingRecordKind.account)
              OcrField(
                label: l10n.t('nominee'),
                optional: true,
                child: OcrTextField(
                  controller: _bankNominee,
                  hint: l10n.t('nominee'),
                ),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        _buildFilingCard(l10n, showBiometric: true),
      ],
    ];
  }

  // ---- 8. User-created custom wallets (existing generic form) --------------

  List<Widget> _buildCustomWalletSections(AppLocalizations l10n) {
    return [
      _CardSection(
        title: l10n.t('document'),
        icon: Icons.description_rounded,
        delay: const Duration(milliseconds: 60),
        children: [
          OcrField(
            label: l10n.t('category'),
            child: OcrSelector(
              value: _category,
              placeholder: l10n.t('chooseCategory'),
              leading: Icons.label_rounded,
              onTap: _pickCategory,
            ),
          ),
          OcrField(
            label: l10n.t('documentName'),
            optional: true,
            child: OcrTextField(
              controller: _name,
              hint: l10n.t('hintDocumentName'),
            ),
          ),
          OcrField(
            label: l10n.t('documentNumber'),
            optional: true,
            child: OcrTextField(
              controller: _docNumber,
              hint: l10n.t('hintDocumentNumber'),
              textCapitalization: TextCapitalization.characters,
            ),
          ),
          OcrField(
            label: l10n.t('expiryDate'),
            optional: true,
            child: _ClearableSelector(
              value: _docExpiryDate == null ? null : _fmtDate(_docExpiryDate!),
              placeholder: l10n.t('noExpiry'),
              leading: Icons.event_busy_rounded,
              trailing: Icons.calendar_today_rounded,
              onClear: _docExpiryDate == null
                  ? null
                  : () => setState(() => _docExpiryDate = null),
              onTap: () async {
                final d = await _pickCalendarDate(initial: _docExpiryDate);
                if (d != null && mounted) setState(() => _docExpiryDate = d);
              },
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      _buildFilingCard(l10n, showBiometric: true),
    ];
  }

  // ---- Shared Filing + Biometric card --------------------------------------

  Widget _buildFilingCard(AppLocalizations l10n, {required bool showBiometric}) {
    return Column(
      children: [
        _CardSection(
          title: l10n.t('filing'),
          icon: Icons.folder_rounded,
          delay: const Duration(milliseconds: 160),
          children: [
            OcrField(
              label: l10n.t('tags'),
              optional: true,
              child: OcrTextField(
                controller: _tags,
                hint: l10n.t('hintTags'),
                textCapitalization: TextCapitalization.none,
              ),
            ),
            OcrField(
              label: l10n.t('notes'),
              optional: true,
              child: OcrTextField(
                controller: _notes,
                hint: l10n.t('hintNotes'),
                maxLines: 3,
                textCapitalization: TextCapitalization.sentences,
              ),
            ),
          ],
        ),
        if (showBiometric && widget.onSaveDraft != null) ...[
          const SizedBox(height: AppSpacing.md),
          _BiometricToggle(
            value: _protect,
            onChanged: (v) => setState(() => _protect = v),
          ),
        ],
      ],
    );
  }

  Future<String?> _showOptions({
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
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.large),
        ),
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
            Text(
              title,
              style: AppText.title.copyWith(color: palette.textPrimary),
            ),
            const SizedBox(height: AppSpacing.xs),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.md,
                  AppSpacing.xs,
                  AppSpacing.md,
                  AppSpacing.md,
                ),
                children: [
                  for (final o in options)
                    Material(
                      color: Colors.transparent,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(AppRadius.chip),
                        onTap: () => Navigator.of(context).pop(o.$1),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.xs,
                            vertical: AppSpacing.sm,
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: AppSizes.iconContainerSm,
                                height: AppSizes.iconContainerSm,
                                decoration: BoxDecoration(
                                  color: AppColors.primaryGreen.withValues(
                                    alpha: 0.10,
                                  ),
                                  borderRadius: BorderRadius.circular(
                                    AppRadius.chip,
                                  ),
                                ),
                                child: Icon(
                                  o.$2,
                                  color: AppColors.primaryGreen,
                                  size: 21,
                                ),
                              ),
                              const SizedBox(width: AppSpacing.sm),
                              Expanded(
                                child: Text(
                                  labelBuilder != null
                                      ? labelBuilder(o.$1)
                                      : o.$1,
                                  style: AppText.subtitle.copyWith(
                                    color: palette.textPrimary,
                                    fontWeight: o.$1 == selected
                                        ? FontWeight.w700
                                        : FontWeight.w600,
                                  ),
                                ),
                              ),
                              if (o.$1 == selected)
                                Icon(
                                  Icons.check_circle_rounded,
                                  color: AppColors.primaryGreen,
                                  size: 22,
                                ),
                            ],
                          ),
                        ),
                      ),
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
// Private UI helpers scoped strictly to Confirm Details
// ---------------------------------------------------------------------------

class _Header extends StatelessWidget {
  const _Header({
    required this.onBack,
    required this.walletLabel,
    this.onChangeWallet,
  });

  final VoidCallback onBack;
  final String walletLabel;
  final VoidCallback? onChangeWallet;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final titleBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.t('confirmDetails'),
          style: AppText.headline.copyWith(
            color: palette.textPrimary,
            fontSize: 21,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          l10n.t('confirmDetailsSubtitle'),
          style: AppText.caption.copyWith(color: palette.textSecondary),
        ),
      ],
    );
    final changeButton = onChangeWallet == null
        ? null
        : TextButton(
            onPressed: onChangeWallet,
            style: TextButton.styleFrom(
              foregroundColor: AppColors.primaryGreen,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            ),
            child: const Text(
              'Change',
              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
            ),
          );

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.sm,
        AppSpacing.md,
        AppSpacing.md,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final textScale = MediaQuery.textScalerOf(context).scale(14) / 14.0;
          final stackHeader = constraints.maxWidth < 340.0 * textScale;
          if (stackHeader) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    InoBackButton(onTap: onBack, size: 42),
                    const Spacer(),
                    ?changeButton,
                  ],
                ),
                const SizedBox(height: AppSpacing.xs),
                titleBlock,
              ],
            );
          }
          return Row(
            children: [
              InoBackButton(onTap: onBack, size: 42),
              const SizedBox(width: AppSpacing.sm),
              Expanded(child: titleBlock),
              ?changeButton,
            ],
          );
        },
      ),
    );
  }
}

class _CardSection extends StatelessWidget {
  const _CardSection({
    required this.title,
    required this.children,
    this.icon,
    this.delay = Duration.zero,
  });

  final String title;
  final List<Widget> children;
  final IconData? icon;
  final Duration delay;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return FadeSlideIn(
      delay: delay,
      child: InoCard(
        radius: AppRadius.card,
        padding: const EdgeInsets.all(AppSpacing.internal),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (icon != null) ...[
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: AppColors.primaryGreen.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(AppRadius.chip - 4),
                    ),
                    child: Icon(icon, size: 16, color: AppColors.primaryGreen),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                ],
                Expanded(
                  child: Text(
                    title.toUpperCase(),
                    style: AppText.label.copyWith(
                      color: palette.textFaint,
                      letterSpacing: 1.4,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) const SizedBox(height: AppSpacing.md),
              children[i],
            ],
          ],
        ),
      ),
    );
  }
}

class _CollapsibleSection extends StatelessWidget {
  const _CollapsibleSection({
    required this.title,
    required this.icon,
    required this.expanded,
    required this.onToggle,
    required this.children,
  });

  final String title;
  final IconData icon;
  final bool expanded;
  final VoidCallback onToggle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    return InoCard(
      radius: AppRadius.card,
      padding: const EdgeInsets.all(AppSpacing.internal),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(AppRadius.chip),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: AppColors.primaryGreen.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(AppRadius.chip - 4),
                    ),
                    child: Icon(icon, size: 16, color: AppColors.primaryGreen),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          title.toUpperCase(),
                          style: AppText.label.copyWith(
                            color: palette.textFaint,
                            letterSpacing: 1.4,
                          ),
                        ),
                        Text(
                          l10n.t('optional'),
                          style: AppText.caption.copyWith(
                            color: palette.textFaint,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    color: palette.textSecondary,
                    size: 20,
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            const SizedBox(height: AppSpacing.md),
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) const SizedBox(height: AppSpacing.md),
              children[i],
            ],
          ],
        ],
      ),
    );
  }
}

/// Shared two-column field layout for Confirm Details.
///
/// Stacks [first] and [second] vertically whenever the available width cannot
/// comfortably fit two full labels + "Optional" hints + input controls at the
/// active system text scale, preventing horizontal overflow or clipping on
/// 320 px screens, large font sizes, and longer translations.
class _ResponsiveFieldRow extends StatelessWidget {
  const _ResponsiveFieldRow({
    required this.first,
    required this.second,
  });

  final Widget first;
  final Widget second;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScale = MediaQuery.textScalerOf(context).scale(14) / 14.0;
        final minTwoColWidth = 368.0 * textScale;
        if (constraints.maxWidth < minTwoColWidth) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              first,
              const SizedBox(height: AppSpacing.md),
              second,
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: first),
            const SizedBox(width: AppSpacing.sm),
            Expanded(child: second),
          ],
        );
      },
    );
  }
}

class _NumberTextField extends StatelessWidget {
  const _NumberTextField({
    required this.controller,
    required this.hint,
    this.prefixText,
    this.isPhone = false,
  });

  final TextEditingController controller;
  final String hint;
  final String? prefixText;
  final bool isPhone;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.chip),
          borderSide: BorderSide(color: c, width: w),
        );
    return TextFormField(
      controller: controller,
      keyboardType: isPhone
          ? TextInputType.phone
          : const TextInputType.numberWithOptions(decimal: true),
      style: AppText.body.copyWith(color: palette.textPrimary),
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: AppText.body.copyWith(color: palette.textFaint),
        prefixText: prefixText,
        prefixStyle: AppText.body.copyWith(color: palette.textSecondary),
        filled: true,
        fillColor: palette.surfaceVariant,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        border: border(palette.border),
        enabledBorder: border(palette.border),
        focusedBorder: border(AppColors.primaryGreen, 1.6),
        errorBorder: border(AppColors.critical),
        focusedErrorBorder: border(AppColors.critical, 1.6),
      ),
    );
  }
}

class _Last4TextField extends StatelessWidget {
  const _Last4TextField({
    required this.controller,
    required this.validator,
  });

  final TextEditingController controller;
  final String? Function(String?) validator;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.chip),
          borderSide: BorderSide(color: c, width: w),
        );
    return TextFormField(
      controller: controller,
      keyboardType: TextInputType.number,
      inputFormatters: [
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(4),
      ],
      validator: validator,
      style: AppText.body.copyWith(color: palette.textPrimary),
      decoration: InputDecoration(
        hintText: '1234',
        hintStyle: AppText.body.copyWith(color: palette.textFaint),
        filled: true,
        fillColor: palette.surfaceVariant,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        border: border(palette.border),
        enabledBorder: border(palette.border),
        focusedBorder: border(AppColors.primaryGreen, 1.6),
        errorBorder: border(AppColors.critical),
        focusedErrorBorder: border(AppColors.critical, 1.6),
      ),
    );
  }
}

class _ClearableSelector extends StatelessWidget {
  const _ClearableSelector({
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
    final hasValue = value != null && value!.isNotEmpty;
    return PressableScale(
      pressedScale: 0.98,
      child: Material(
        color: palette.surfaceVariant,
        borderRadius: BorderRadius.circular(AppRadius.chip),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 50),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.chip),
              border: Border.all(color: palette.border),
            ),
            child: Row(
              children: [
                Icon(leading, size: 19, color: AppColors.primaryGreen),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    hasValue ? value! : placeholder,
                    softWrap: true,
                    style: AppText.body.copyWith(
                      color: hasValue ? palette.textPrimary : palette.textFaint,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                if (hasValue && onClear != null)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onClear,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: palette.textSecondary,
                      ),
                    ),
                  )
                else
                  Icon(trailing, size: 20, color: palette.textFaint),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SegmentChip extends StatelessWidget {
  const _SegmentChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Material(
      color: selected
          ? AppColors.primaryGreen
          : palette.surfaceVariant,
      borderRadius: BorderRadius.circular(AppRadius.pill),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 40),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.pill),
            border: Border.all(
              color: selected ? Colors.transparent : palette.border,
            ),
          ),
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: AppText.label.copyWith(
              color: selected ? Colors.white : palette.textPrimary,
              fontWeight: FontWeight.w700,
              fontSize: 12.5,
            ),
          ),
        ),
      ),
    );
  }
}

class _BiometricToggle extends StatelessWidget {
  const _BiometricToggle({
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    final color = value ? AppColors.primaryGreen : palette.textSecondary;
    return InoCard(
      radius: AppRadius.card,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xs,
      ),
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
                  l10n.t('protectWithBiometrics'),
                  style: AppText.subtitle.copyWith(
                    color: palette.textPrimary,
                    fontSize: 13.5,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  l10n.t('protectBiometricsSubtitle'),
                  style: AppText.caption.copyWith(color: palette.textSecondary),
                ),
              ],
            ),
          ),
          Switch.adaptive(
            value: value,
            activeTrackColor: AppColors.primaryGreen,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

class _CardExpiryPickerSheet extends StatefulWidget {
  const _CardExpiryPickerSheet({
    required this.initialMonth,
    required this.initialYear,
    required this.years,
  });

  final int? initialMonth;
  final int? initialYear;
  final List<int> years;

  @override
  State<_CardExpiryPickerSheet> createState() => _CardExpiryPickerSheetState();
}

class _CardExpiryPickerSheetState extends State<_CardExpiryPickerSheet> {
  late int _month = widget.initialMonth ?? DateTime.now().month;
  late int _year = widget.initialYear ?? widget.years.first;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    return SafeArea(
      child: SizedBox(
        height: 360,
        child: Column(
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
            Text(
              l10n.t('cardExpiry'),
              style: AppText.title.copyWith(color: palette.textPrimary),
            ),
            const SizedBox(height: AppSpacing.xs),
            Expanded(
              child: Row(
                children: [
                  Expanded(
                    child: ListView.builder(
                      itemCount: 12,
                      itemBuilder: (context, i) {
                        final m = i + 1;
                        return ListTile(
                          dense: true,
                          title: Text(
                            '${m.toString().padLeft(2, '0')} · ${_months[i]}',
                            style: AppText.body.copyWith(
                              color: palette.textPrimary,
                              fontWeight: m == _month
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                          trailing: m == _month
                              ? Icon(
                                  Icons.check_rounded,
                                  color: AppColors.primaryGreen,
                                  size: 18,
                                )
                              : null,
                          onTap: () => setState(() => _month = m),
                        );
                      },
                    ),
                  ),
                  VerticalDivider(width: 1, color: palette.border),
                  Expanded(
                    child: ListView.builder(
                      itemCount: widget.years.length,
                      itemBuilder: (context, i) {
                        final y = widget.years[i];
                        return ListTile(
                          dense: true,
                          title: Text(
                            '$y',
                            style: AppText.body.copyWith(
                              color: palette.textPrimary,
                              fontWeight: y == _year
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                          trailing: y == _year
                              ? Icon(
                                  Icons.check_rounded,
                                  color: AppColors.primaryGreen,
                                  size: 18,
                                )
                              : null,
                          onTap: () => setState(() => _year = y),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: SizedBox(
                width: double.infinity,
                height: 48,
                child: FilledButton(
                  onPressed: () => Navigator.of(context).pop((_month, _year)),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primaryGreen,
                    foregroundColor: Colors.white,
                  ),
                  child: Text(
                    '${l10n.t('done')} · '
                    '${_month.toString().padLeft(2, '0')}/$_year',
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionBar extends StatelessWidget {
  const _ActionBar({
    required this.label,
    required this.saving,
    required this.onSubmit,
    required this.onRetake,
  });

  final String label;
  final bool saving;
  final VoidCallback onSubmit;
  final VoidCallback onRetake;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    return Container(
      decoration: BoxDecoration(
        color: palette.bg,
        border: Border(top: BorderSide(color: palette.border)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.screen,
            AppSpacing.sm,
            AppSpacing.screen,
            AppSpacing.sm,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final textScale =
                  MediaQuery.textScalerOf(context).scale(14) / 14.0;
              final stackButtons = constraints.maxWidth < 300.0 * textScale;

              final retakeBtn = PressableScale(
                child: Material(
                  color: palette.surface,
                  clipBehavior: Clip.antiAlias,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    side: BorderSide(color: palette.border),
                  ),
                  child: InkWell(
                    onTap: saving ? null : onRetake,
                    child: Container(
                      constraints: const BoxConstraints(
                        minHeight: AppSizes.button,
                        minWidth: 96,
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        l10n.t('retake'),
                        textAlign: TextAlign.center,
                        style: AppText.subtitle.copyWith(
                          color: palette.textSecondary,
                        ),
                      ),
                    ),
                  ),
                ),
              );

              final submitBtn = PressableScale(
                child: Container(
                  constraints: const BoxConstraints(minHeight: AppSizes.button),
                  decoration: BoxDecoration(
                    gradient: AppColors.brandGradient,
                    borderRadius: BorderRadius.circular(AppRadius.pill),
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
                      onTap: saving ? null : onSubmit,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                        child: Center(
                          child: saving
                              ? const InoLoader(
                                  size: 22,
                                  color: Colors.white,
                                )
                              : Row(
                                  mainAxisSize: MainAxisSize.min,
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        label,
                                        textAlign: TextAlign.center,
                                        style: AppText.subtitle.copyWith(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    const Icon(
                                      Icons.arrow_forward_rounded,
                                      color: Colors.white,
                                      size: 20,
                                    ),
                                  ],
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              );

              if (stackButtons) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    submitBtn,
                    const SizedBox(height: AppSpacing.xs),
                    retakeBtn,
                  ],
                );
              }

              return Row(
                children: [
                  retakeBtn,
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(child: submitBtn),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
