import 'area_unit.dart';
import 'card_models.dart';
import 'investment_models.dart';
import 'property_models.dart';

/// Identifies which wallet schema drives the post-scan Confirm Details form.
enum ScanWalletKind {
  identity,
  document,
  property,
  insurance,
  health,
  investment,
  banking,
  custom;

  static ScanWalletKind fromWalletName(String wallet) {
    switch (wallet) {
      case 'Identity Wallet':
        return ScanWalletKind.identity;
      case 'Document Wallet':
        return ScanWalletKind.document;
      case 'Property Wallet':
        return ScanWalletKind.property;
      case 'Insurance Wallet':
        return ScanWalletKind.insurance;
      case 'Health Wallet':
        return ScanWalletKind.health;
      case 'Investment Wallet':
        return ScanWalletKind.investment;
      case 'Banking Wallet':
        return ScanWalletKind.banking;
      default:
        return ScanWalletKind.custom;
    }
  }
}

/// Sub-types stored in `w_identity_wallet.id_type`.
enum IdentitySubType {
  aadhaar('aadhaar', 'Aadhaar Card', 'aadhaar', 'Aadhaar Number'),
  pan('pan', 'PAN Card', 'pan', 'PAN Number'),
  passport('passport', 'Passport', 'passport', 'Passport Number'),
  licence('licence', 'Driving License', 'drivingLicense', 'License Number'),
  voter('voter', 'Voter ID', 'voterId', 'EPIC Number'),
  other('other', 'Other ID', null, 'ID Number');

  const IdentitySubType(
    this.dbValue,
    this.label,
    this.docTypeKey,
    this.numberLabel,
  );

  final String dbValue;
  final String label;
  final String? docTypeKey;
  final String numberLabel;

  bool get showsGender => switch (this) {
        IdentitySubType.aadhaar ||
        IdentitySubType.voter ||
        IdentitySubType.passport ||
        IdentitySubType.other =>
          true,
        IdentitySubType.pan || IdentitySubType.licence => false,
      };

  bool get showsFatherName => this == IdentitySubType.pan;
  bool get showsNationality =>
      this == IdentitySubType.passport || this == IdentitySubType.other;
  bool get showsVehicleClass => this == IdentitySubType.licence;
  bool get showsPlaceOfIssue =>
      this == IdentitySubType.passport ||
      this == IdentitySubType.licence ||
      this == IdentitySubType.other;
  bool get showsExpiry =>
      this == IdentitySubType.passport ||
      this == IdentitySubType.licence ||
      this == IdentitySubType.other;

  static IdentitySubType fromDetectedType(String? detectedType) {
    final lower = (detectedType ?? '').toLowerCase();
    if (lower.contains('aadhaar') || lower.contains('aadhar')) {
      return IdentitySubType.aadhaar;
    }
    if (lower.contains('pan')) return IdentitySubType.pan;
    if (lower.contains('passport')) return IdentitySubType.passport;
    if (lower.contains('driving') || lower.contains('licen')) {
      return IdentitySubType.licence;
    }
    if (lower.contains('voter') || lower.contains('epic')) {
      return IdentitySubType.voter;
    }
    return IdentitySubType.other;
  }
}

/// Sub-types stored in `w_insurance_wallet.policy_type`.
enum InsurancePolicyType {
  health('health', 'Health Insurance', 'Health'),
  motor('motor', 'Vehicle Insurance', 'Vehicle'),
  life('life', 'Life Insurance', 'Life Insurance'),
  travel('travel', 'Travel Insurance', 'Travel'),
  home('home', 'Home Insurance', 'Home'),
  other('other', 'Other Insurance', 'Other');

  const InsurancePolicyType(this.dbValue, this.label, this.categoryValue);

  final String dbValue;
  final String label;
  final String categoryValue;

  bool get showsNominee => switch (this) {
        InsurancePolicyType.life ||
        InsurancePolicyType.health ||
        InsurancePolicyType.home ||
        InsurancePolicyType.other =>
          true,
        InsurancePolicyType.motor || InsurancePolicyType.travel => false,
      };

  bool get showsRenewal => this != InsurancePolicyType.travel;
}

/// Values stored in `w_insurance_wallet.premium_frequency`.
enum PremiumFrequency {
  monthly('monthly', 'Monthly'),
  quarterly('quarterly', 'Quarterly'),
  yearly('yearly', 'Yearly'),
  single('single', 'Single');

  const PremiumFrequency(this.dbValue, this.label);

  final String dbValue;
  final String label;
}

/// Sub-types inside Banking Wallet.
enum BankingRecordKind {
  account('Account', 'Accounts'),
  statement('Statement', 'Statements'),
  card('Card', 'Cards');

  const BankingRecordKind(this.label, this.categoryValue);

  final String label;
  final String categoryValue;
}

/// Values stored in `w_banking_wallet.account_type`.
enum BankAccountType {
  savings('savings', 'Savings'),
  current('current', 'Current'),
  salary('salary', 'Salary'),
  nre('nre', 'NRE'),
  nro('nro', 'NRO');

  const BankAccountType(this.dbValue, this.label);

  final String dbValue;
  final String label;
}

/// Document types offered for Health Wallet (`w_health_wallet.category`).
const List<String> kHealthDocumentTypes = [
  'X-Ray',
  'Prescription',
  'Lab Report',
  'Discharge Summary',
  'Vaccine Record',
  'Other',
];

class IdentityConfirmData {
  const IdentityConfirmData({
    required this.idType,
    this.documentNumber,
    this.holderName,
    this.dob,
    this.gender,
    this.fatherName,
    this.nationality,
    this.vehicleClass,
    this.issuingAuthority,
    this.placeOfIssue,
    this.issueDate,
    this.expiryDate,
  });

  final IdentitySubType idType;
  final String? documentNumber;
  final String? holderName;
  final String? dob;
  final String? gender;
  final String? fatherName;
  final String? nationality;
  final String? vehicleClass;
  final String? issuingAuthority;
  final String? placeOfIssue;
  final DateTime? issueDate;
  final DateTime? expiryDate;
}

class DocumentConfirmData {
  const DocumentConfirmData({
    required this.category,
    this.docType,
    this.documentNumber,
    this.issuedBy,
    this.issueDate,
    this.expiryDate,
  });

  final String category;
  final String? docType;
  final String? documentNumber;
  final String? issuedBy;
  final DateTime? issueDate;
  final DateTime? expiryDate;
}

class PropertyConfirmData {
  const PropertyConfirmData({
    required this.propertyType,
    required this.status,
    required this.docKind,
    this.purchaseDate,
    this.purchasePrice,
    this.currentValue,
    this.area,
    this.areaUnit = AreaUnit.squareFeet,
    this.country,
    this.state,
    this.city,
    this.address,
    this.pinCode,
    this.mapsUrl,
    this.ownerName,
    this.ownershipPercent,
    this.registrationNumber,
    this.registrationDate,
    this.willDetails,
    this.nomineeName,
    this.nomineeRelationship,
    this.legalHeirs = const [],
    this.taxId,
    this.encumbrance,
    this.hasLoan = false,
    this.loanProvider,
    this.outstandingLoan,
    this.emi,
    this.annualTax,
    this.maintenanceCharges,
    this.rentalIncome,
    this.otherExpenses,
    this.reminderNote,
    this.reminderDate,
  });

  final PropertyType propertyType;
  final PropertyStatus status;
  final PropertyDocKind docKind;
  final DateTime? purchaseDate;
  final double? purchasePrice;
  final double? currentValue;
  final double? area;
  final AreaUnit areaUnit;
  final String? country;
  final String? state;
  final String? city;
  final String? address;
  final String? pinCode;
  final String? mapsUrl;
  final String? ownerName;
  final double? ownershipPercent;
  final String? registrationNumber;
  final DateTime? registrationDate;
  final String? willDetails;
  final String? nomineeName;
  final String? nomineeRelationship;
  final List<String> legalHeirs;
  final String? taxId;
  final String? encumbrance;
  final bool hasLoan;
  final String? loanProvider;
  final double? outstandingLoan;
  final double? emi;
  final double? annualTax;
  final double? maintenanceCharges;
  final double? rentalIncome;
  final double? otherExpenses;
  final String? reminderNote;
  final DateTime? reminderDate;
}

class InsuranceConfirmData {
  const InsuranceConfirmData({
    required this.policyType,
    this.insurer,
    this.policyNumber,
    this.policyHolder,
    this.sumAssured,
    this.premiumAmount,
    this.premiumFrequency,
    this.startDate,
    this.renewalDate,
    this.expiryDate,
    this.nomineeName,
    this.agentName,
    this.agentPhone,
  });

  final InsurancePolicyType policyType;
  final String? insurer;
  final String? policyNumber;
  final String? policyHolder;
  final double? sumAssured;
  final double? premiumAmount;
  final PremiumFrequency? premiumFrequency;
  final DateTime? startDate;
  final DateTime? renewalDate;
  final DateTime? expiryDate;
  final String? nomineeName;
  final String? agentName;
  final String? agentPhone;
}

class HealthConfirmData {
  const HealthConfirmData({
    required this.documentType,
    this.doctorName,
    this.nextAppointmentDate,
  });

  final String documentType;
  final String? doctorName;
  final DateTime? nextAppointmentDate;
}

class InvestmentConfirmData {
  const InvestmentConfirmData({
    required this.type,
    this.institution,
    this.accountNumber,
    this.units,
    this.purchasePrice,
    this.investedAmount,
    this.currentValue,
    this.purchaseDate,
    this.maturityDate,
    this.nominee,
  });

  final InvestmentType type;
  final String? institution;
  final String? accountNumber;
  final double? units;
  final double? purchasePrice;
  final double? investedAmount;
  final double? currentValue;
  final DateTime? purchaseDate;
  final DateTime? maturityDate;
  final String? nominee;
}

class BankingAccountConfirmData {
  const BankingAccountConfirmData({
    required this.kind,
    this.bankName,
    this.accountHolder,
    this.accountNumber,
    this.accountType,
    this.ifscCode,
    this.branchName,
    this.customerId,
    this.upiId,
    this.openedOn,
    this.nomineeName,
  }) : assert(kind != BankingRecordKind.card);

  final BankingRecordKind kind;
  final String? bankName;
  final String? accountHolder;
  final String? accountNumber;
  final BankAccountType? accountType;
  final String? ifscCode;
  final String? branchName;
  final String? customerId;
  final String? upiId;
  final DateTime? openedOn;
  final String? nomineeName;
}

/// Strictly mirrors [SavedCard] — ONLY last 4 digits, never full PAN / CVV / PIN.
class BankingCardConfirmData {
  const BankingCardConfirmData({
    required this.bank,
    required this.holderName,
    required this.kind,
    required this.network,
    required this.last4,
    this.expiryMonth,
    this.expiryYear,
    this.themeKey = 'ocean',
  });

  final String bank;
  final String holderName;
  final CardKind kind;
  final CardNetwork network;
  final String last4;
  final int? expiryMonth;
  final int? expiryYear;
  final String themeKey;
}

class CustomWalletConfirmData {
  const CustomWalletConfirmData({
    required this.category,
    this.documentNumber,
    this.expiryDate,
  });

  final String category;
  final String? documentNumber;
  final DateTime? expiryDate;
}

/// Complete, wallet-typed payload emitted by the post-scan Confirm Details step.
class ScanConfirmDraft {
  const ScanConfirmDraft({
    required this.wallet,
    required this.name,
    this.tags = const [],
    this.notes = '',
    this.protectWithBiometrics = false,
    this.identity,
    this.document,
    this.property,
    this.insurance,
    this.health,
    this.investment,
    this.bankingAccount,
    this.bankingCard,
    this.custom,
  });

  final String wallet;
  final String name;
  final List<String> tags;
  final String notes;
  final bool protectWithBiometrics;

  final IdentityConfirmData? identity;
  final DocumentConfirmData? document;
  final PropertyConfirmData? property;
  final InsuranceConfirmData? insurance;
  final HealthConfirmData? health;
  final InvestmentConfirmData? investment;
  final BankingAccountConfirmData? bankingAccount;
  final BankingCardConfirmData? bankingCard;
  final CustomWalletConfirmData? custom;

  ScanWalletKind get walletKind => ScanWalletKind.fromWalletName(wallet);

  bool get isCard =>
      walletKind == ScanWalletKind.banking && bankingCard != null;

  /// Human-readable title shown on the upload success screen and reminders.
  String get displayName {
    final trimmed = name.trim();
    if (trimmed.isNotEmpty) return trimmed;
    if (identity != null) return identity!.idType.label;
    if (insurance != null) return insurance!.policyType.label;
    if (health != null) return health!.documentType;
    if (bankingAccount != null) {
      final bank = bankingAccount!.bankName?.trim();
      if (bank != null && bank.isNotEmpty) return bank;
      return bankingAccount!.kind.label;
    }
    if (document != null && document!.category.trim().isNotEmpty) {
      return document!.category.trim();
    }
    if (custom != null && custom!.category.trim().isNotEmpty) {
      return custom!.category.trim();
    }
    return 'Document';
  }
}
