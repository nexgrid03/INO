import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inoapp/data/wallet_detail_repository.dart';
import 'package:inoapp/models/card_models.dart';
import 'package:inoapp/models/document.dart';
import 'package:inoapp/models/document_extraction.dart';
import 'package:inoapp/models/investment_models.dart';
import 'package:inoapp/models/ocr_result_model.dart';
import 'package:inoapp/models/property_models.dart';
import 'package:inoapp/models/reminder_models.dart';
import 'package:inoapp/models/scan_confirm_draft.dart';
import 'package:inoapp/models/scan_models.dart';
import 'package:inoapp/models/wallet_models.dart';
import 'package:inoapp/screens/scan/ocr_result_screen.dart';
import 'package:inoapp/services/card_store.dart';
import 'package:inoapp/services/investment_store.dart';
import 'package:inoapp/services/ocr_service.dart';
import 'package:inoapp/services/property_store.dart';
import 'package:inoapp/services/scan_save_service.dart';
import 'package:inoapp/theme/app_theme.dart';
import 'package:inoapp/utils/identifier_masker.dart';
import 'package:inoapp/widgets/scan/ocr_field_tile.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    ScanSaveService.instance.resetOverridesForTest();
    ScanSessionCleanup.tempDirResolver = null;
    PropertyStore.instance.clear();
    InvestmentStore.instance.clear();
    CardStore.instance.clear();
  });

  tearDown(() {
    ScanSaveService.instance.resetOverridesForTest();
    ScanSessionCleanup.tempDirResolver = null;
  });

  Widget wrapScreen(Widget child) => MaterialApp(
        theme: AppTheme.light,
        home: child,
      );

  void configureTallViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(1440, 4200);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  }

  // -------------------------------------------------------------------------
  // 1. Wallet-specific fields & sub-types on Confirm Details
  // -------------------------------------------------------------------------

  group('Confirm Details shows wallet-specific fields only', () {
    testWidgets('Identity Wallet adapts fields per ID sub-type and prefills OCR',
        (tester) async {
      configureTallViewport(tester);

      ScanConfirmDraft? saved;
      const panOcr = OcrResult(
        documentName: 'Asha PAN',
        documentNumber: 'ABCDE1234F',
        detectedType: 'PAN Card',
        suggestedWallet: 'Identity Wallet',
        category: 'Identity',
        confidence: DetectionConfidence.high,
        fullName: 'Asha Rao',
        dob: '15/08/1995',
        fatherName: 'Ravi Rao',
        tags: ['identity', 'pan'],
      );

      await tester.pumpWidget(wrapScreen(
        OcrResultScreen(
          result: panOcr,
          destinationWallet: 'Identity Wallet',
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (d) => saved = d,
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('ID Type'), findsOneWidget);
      expect(find.text('PAN Card'), findsWidgets);
      expect(find.text('PAN Number'), findsOneWidget);
      expect(find.widgetWithText(TextFormField, 'ABCDE1234F'), findsOneWidget);
      expect(find.widgetWithText(TextFormField, 'Asha Rao'), findsOneWidget);
      expect(find.widgetWithText(TextFormField, 'Ravi Rao'), findsOneWidget);
      expect(find.text('Vehicle Class'), findsNothing);
      expect(find.text('Nationality'), findsNothing);
      // Must never show unrelated wallet fields
      expect(find.text('Insurer'), findsNothing);
      expect(find.text('Last 4 digits'), findsNothing);

      // Switch sub-type from PAN to Driving License
      await tester.tap(find.text('PAN Card').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Driving License'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('License Number'), findsOneWidget);
      expect(find.text('Vehicle Class'), findsOneWidget);
      expect(find.text('Place of Issue'), findsOneWidget);
      expect(find.text('Valid Till'), findsOneWidget);

      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(saved, isNotNull);
      expect(saved!.wallet, 'Identity Wallet');
      expect(saved!.identity!.idType, IdentitySubType.licence);
    });

    testWidgets('Document Wallet shows document-specific fields', (tester) async {
      configureTallViewport(tester);

      await tester.pumpWidget(wrapScreen(
        OcrResultScreen(
          result: const OcrResult(
            documentName: '',
            detectedType: 'Document',
            suggestedWallet: 'Document Wallet',
            category: 'Other',
            confidence: DetectionConfidence.low,
          ),
          destinationWallet: 'Document Wallet',
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (_) {},
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Category'), findsOneWidget);
      expect(find.text('Document Type'), findsOneWidget);
      expect(find.text('Issued By'), findsOneWidget);
      expect(find.text('Issue Date'), findsOneWidget);
      expect(find.text('Expiry Date'), findsOneWidget);
      expect(find.text('ID Type'), findsNothing);
      expect(find.text('Doctor Name'), findsNothing);
    });

    testWidgets('Property Wallet requires Property Name and has property fields',
        (tester) async {
      configureTallViewport(tester);

      ScanConfirmDraft? saved;
      await tester.pumpWidget(wrapScreen(
        OcrResultScreen(
          result: const OcrResult(
            documentName: '',
            detectedType: 'Document',
            suggestedWallet: 'Property Wallet',
            category: 'Property',
            confidence: DetectionConfidence.low,
          ),
          destinationWallet: 'Property Wallet',
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (d) => saved = d,
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Property name'), findsOneWidget);
      expect(find.text('Property type'), findsOneWidget);
      expect(find.text('Purchase Price'), findsOneWidget);
      expect(find.text('Current value'), findsOneWidget);
      expect(find.text('LOCATION'), findsOneWidget);
      expect(find.text('OWNERSHIP'), findsOneWidget);
      expect(find.text('LEGAL DETAILS'), findsOneWidget);
      expect(find.text('FINANCIAL INFORMATION'), findsOneWidget);
      expect(find.text('REMINDER'), findsOneWidget);

      // Required validation blocks save with clear message
      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(saved, isNull);
      expect(find.text('Enter a property name'), findsOneWidget);

      await tester.enterText(
        find.byType(TextFormField).first,
        'Jubilee Hills Villa',
      );
      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(saved, isNotNull);
      expect(saved!.wallet, 'Property Wallet');
      expect(saved!.name, 'Jubilee Hills Villa');
      expect(saved!.property, isNotNull);
    });

    testWidgets('Insurance Wallet adapts fields for Health vs Vehicle policy',
        (tester) async {
      configureTallViewport(tester);

      await tester.pumpWidget(wrapScreen(
        OcrResultScreen(
          result: const OcrResult(
            documentName: '',
            detectedType: 'Document',
            suggestedWallet: 'Insurance Wallet',
            category: 'Other',
            confidence: DetectionConfidence.low,
          ),
          destinationWallet: 'Insurance Wallet',
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (_) {},
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Policy Type'), findsOneWidget);
      expect(find.text('Insurer'), findsOneWidget);
      expect(find.text('Policy Number'), findsOneWidget);
      expect(find.text('Sum Assured'), findsOneWidget);
      expect(find.text('Premium Amount'), findsOneWidget);
      expect(find.text('Nominee'), findsWidgets);

      // Switch to Vehicle Insurance -> Nominee hidden
      await tester.tap(find.text('Health Insurance'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Vehicle Insurance'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Nominee'), findsNothing);
      expect(find.text('Renewal Date'), findsOneWidget);
    });

    testWidgets('Health Wallet requires Document Type and shows Doctor Name',
        (tester) async {
      configureTallViewport(tester);

      ScanConfirmDraft? saved;
      await tester.pumpWidget(wrapScreen(
        OcrResultScreen(
          result: const OcrResult(
            documentName: '',
            detectedType: 'Document',
            suggestedWallet: 'Health Wallet',
            category: 'Medical',
            confidence: DetectionConfidence.low,
          ),
          destinationWallet: 'Health Wallet',
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (d) => saved = d,
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Document Type'), findsOneWidget);
      expect(find.text('Hospital Name'), findsOneWidget);
      expect(find.text('Doctor Name'), findsOneWidget);
      expect(find.text('Next Appointment Date'), findsOneWidget);

      // Required validation
      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(saved, isNull);
      expect(find.text('Please choose document type'), findsOneWidget);

      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Lab Report').last);
      await tester.pump(const Duration(milliseconds: 400));

      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(saved, isNotNull);
      expect(saved!.health!.documentType, 'Lab Report');
    });

    testWidgets(
        'Investment Wallet shows Units for Stocks and Maturity Date for FD',
        (tester) async {
      configureTallViewport(tester);

      ScanConfirmDraft? saved;
      await tester.pumpWidget(wrapScreen(
        OcrResultScreen(
          result: const OcrResult(
            documentName: '',
            detectedType: 'Document',
            suggestedWallet: 'Investment Wallet',
            category: 'Financial',
            confidence: DetectionConfidence.low,
          ),
          destinationWallet: 'Investment Wallet',
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (d) => saved = d,
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Investment type'), findsOneWidget);
      expect(find.text('Investment name'), findsOneWidget);
      expect(find.text('Units'), findsOneWidget);
      expect(find.text('Maturity date'), findsNothing);

      // Required name check
      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(saved, isNull);
      expect(find.text('Enter a name'), findsOneWidget);

      // Switch to Fixed Deposits -> Units hidden, Maturity Date visible
      await tester.tap(find.text('Stocks'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Fixed Deposits'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Units'), findsNothing);
      expect(find.text('Maturity date'), findsOneWidget);
    });

    testWidgets(
        'Banking Wallet supports Account, Statement, and Card (no CVV/PIN)',
        (tester) async {
      configureTallViewport(tester);

      ScanConfirmDraft? saved;
      await tester.pumpWidget(wrapScreen(
        OcrResultScreen(
          result: const OcrResult(
            documentName: '',
            detectedType: 'Document',
            suggestedWallet: 'Banking Wallet',
            category: 'Financial',
            confidence: DetectionConfidence.low,
          ),
          destinationWallet: 'Banking Wallet',
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (d) => saved = d,
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));

      // Account sub-type default
      expect(find.text('Account Type'), findsOneWidget);
      expect(find.text('IFSC Code'), findsOneWidget);
      expect(find.text('UPI ID'), findsOneWidget);

      // Switch to Statement
      await tester.tap(find.text('Statement'));
      await tester.pump();
      expect(find.text('Statement Date'), findsOneWidget);
      expect(find.text('UPI ID'), findsNothing);
      expect(find.text('Branch Name'), findsNothing);

      // Switch to Card
      await tester.tap(find.text('Card'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Card name'), findsOneWidget);
      expect(find.text('Bank name'), findsOneWidget);
      expect(find.text('Card holder name'), findsOneWidget);
      expect(find.text('Last 4 digits'), findsOneWidget);
      expect(find.textContaining('CVV'), findsOneWidget); // security note ONLY
      // Must never have CVV or PIN input fields
      expect(find.widgetWithText(OcrField, 'CVV'), findsNothing);
      expect(find.widgetWithText(OcrField, 'PIN'), findsNothing);

      // Required validation on Card
      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(saved, isNull);
      expect(find.text('Name this card'), findsOneWidget);
      expect(find.text('Enter the bank'), findsOneWidget);
      expect(find.text('Enter the holder name'), findsOneWidget);
      expect(find.text('Enter the last 4 digits'), findsOneWidget);

      // Fill Card fields; typing >4 digits into Last 4 is capped at 4
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'Travel Card');
      await tester.enterText(fields.at(1), 'HDFC Bank');
      await tester.enterText(fields.at(2), 'Asha Rao');
      await tester.enterText(fields.at(3), '4111222233339876');
      await tester.tap(find.text('Save'));
      await tester.pump();

      expect(saved, isNotNull);
      expect(saved!.isCard, isTrue);
      expect(saved!.bankingCard!.last4, '4111'); // capped strictly to 4 digits
    });

    testWidgets('User-created custom wallet keeps the generic document form',
        (tester) async {
      configureTallViewport(tester);

      await tester.pumpWidget(wrapScreen(
        OcrResultScreen(
          result: const OcrResult(
            documentName: '',
            detectedType: 'Document',
            suggestedWallet: 'My Pets',
            category: 'Other',
            confidence: DetectionConfidence.low,
          ),
          destinationWallet: 'My Pets',
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (_) {},
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Category'), findsOneWidget);
      expect(find.text('Document Name'), findsOneWidget);
      expect(find.text('Document Number'), findsOneWidget);
      expect(find.text('Expiry Date'), findsOneWidget);
      expect(find.text('Issued By'), findsNothing);
      expect(find.text('Policy Type'), findsNothing);
    });
  });

  // -------------------------------------------------------------------------
  // 2. Switching wallet updates form, keeps shared values, never leaks fields
  // -------------------------------------------------------------------------

  testWidgets(
      'Switching wallet keeps shared values and clears unrelated fields',
      (tester) async {
    configureTallViewport(tester);

    String wallet = 'Identity Wallet';
    late StateSetter outerSetState;
    ScanConfirmDraft? saved;

    const ocr = OcrResult(
      documentName: 'Shared Title',
      documentNumber: 'ABCDE1234F',
      detectedType: 'PAN Card',
      suggestedWallet: 'Identity Wallet',
      category: 'Identity',
      confidence: DetectionConfidence.high,
      fullName: 'Asha Rao',
      dob: '15/08/1995',
      fatherName: 'Ravi Rao',
      tags: ['important'],
      notes: 'Keep safe',
    );

    await tester.pumpWidget(wrapScreen(
      StatefulBuilder(
        builder: (context, setState) {
          outerSetState = setState;
          return OcrResultScreen(
            result: ocr,
            destinationWallet: wallet,
            onClose: () {},
            onRetake: () {},
            onContinue: (_) {},
            onSaveDraft: (d) => saved = d,
          );
        },
      ),
    ));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.widgetWithText(TextFormField, 'ABCDE1234F'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, 'Asha Rao'), findsOneWidget);

    // Switch to Insurance Wallet
    outerSetState(() => wallet = 'Insurance Wallet');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    // Shared values preserved
    expect(find.widgetWithText(TextFormField, 'Shared Title'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, 'important'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, 'Keep safe'), findsOneWidget);
    // Unrelated Identity fields MUST NOT leak into Insurance fields
    expect(find.widgetWithText(TextFormField, 'ABCDE1234F'), findsNothing);
    expect(find.widgetWithText(TextFormField, 'Asha Rao'), findsNothing);
    expect(find.widgetWithText(TextFormField, 'Ravi Rao'), findsNothing);

    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(saved, isNotNull);
    expect(saved!.wallet, 'Insurance Wallet');
    expect(saved!.name, 'Shared Title');
    expect(saved!.tags, ['important']);
    expect(saved!.notes, 'Keep safe');
    expect(saved!.insurance!.policyNumber, isNull);
    expect(saved!.insurance!.policyHolder, isNull);
    expect(saved!.identity, isNull);
  });

  // -------------------------------------------------------------------------
  // 3. Direct Save Service: every wallet, visibility, protection, reminders
  // -------------------------------------------------------------------------

  group('ScanSaveService saves correctly and makes records visible', () {
    test('Identity Wallet saves columns + masked extraction + biometric + reminder',
        () async {
      final service = ScanSaveService.instance;
      Map<String, dynamic>? capturedExtra;
      String? capturedNotes;
      String? capturedRecordNumber;
      String? protectedDocId;
      Reminder? addedReminder;

      service.uploadFileOverride = (_) async => 'uid/identity.jpg';
      service.createDocumentOverride = ({
        required String wallet,
        required String name,
        String? category,
        String? recordNumber,
        List<String> tags = const [],
        String? notes,
        DateTime? expiresAt,
        String? filePath,
        String? doctorName,
        Map<String, dynamic>? extraColumns,
      }) async {
        capturedExtra = extraColumns;
        capturedNotes = notes;
        capturedRecordNumber = recordNumber;
        return Document(
          id: 'doc-id-1',
          wallet: wallet,
          name: name,
          category: category,
          recordNumber: recordNumber,
          tags: tags,
          notes: notes,
          expiresAt: expiresAt,
          filePath: filePath,
          createdAt: DateTime(2026, 1, 1),
          updatedAt: DateTime(2026, 1, 1),
        );
      };
      service.setProtectedOverride = (id, _) async => protectedDocId = id;
      service.addReminderOverride = (r) async => addedReminder = r;

      final outcome = await service.save(
        draft: ScanConfirmDraft(
          wallet: 'Identity Wallet',
          name: 'Asha Passport',
          tags: const ['identity'],
          notes: 'Renew early',
          protectWithBiometrics: true,
          identity: IdentityConfirmData(
            idType: IdentitySubType.passport,
            documentNumber: 'P1234567',
            holderName: 'Asha Rao',
            dob: '15/08/1995',
            nationality: 'Indian',
            issuingAuthority: 'RPO Hyderabad',
            placeOfIssue: 'Hyderabad',
            issueDate: DateTime(2020, 1, 10),
            expiryDate: DateTime(2030, 1, 9),
          ),
        ),
        imagePath: '/tmp/passport.jpg',
      );

      expect(outcome.recordId, 'doc-id-1');
      expect(outcome.encrypted, isTrue);
      expect(protectedDocId, 'doc-id-1');
      expect(addedReminder, isNotNull);
      expect(capturedRecordNumber, 'P1234567');
      expect(capturedExtra?['id_type'], 'passport');
      expect(capturedExtra?['holder_name'], 'Asha Rao');
      expect(capturedExtra?['date_of_birth'], '1995-08-15');
      expect(capturedExtra?['nationality'], 'Indian');
      expect(capturedExtra?['issuing_authority'], 'RPO Hyderabad');
      expect(capturedExtra?['place_of_issue'], 'Hyderabad');
      expect(capturedExtra?['issue_date'], '2020-01-10');

      // Government ID protection matches existing IdentifierMasker model
      final decoded = DocumentExtraction.decode(capturedNotes);
      final displayed = decoded.displayFieldsDetailed();
      final numRow = displayed.firstWhere((r) => r.label == 'Passport Number');
      expect(numRow.isSensitive, isTrue);
      expect(numRow.value, IdentifierMasker.mask('P1234567', docType: 'passport'));
      expect(numRow.rawValue, 'P1234567');

      // Visible in WalletDetailRepository
      final detail = await WalletDetailRepository.instance.load(
        const WalletCategory(
          name: 'Identity Wallet',
          icon: Icons.badge_rounded,
          contents: [],
          metric: '0',
          metricLabel: 'documents',
          gradient: [Colors.blue, Colors.teal],
        ),
      );
      expect(detail.records.any((r) => r.id == 'doc-id-1'), isTrue);
    });

    test('Document Wallet assembles multi-page PDF and saves page_count',
        () async {
      final service = ScanSaveService.instance;
      var builtPdf = false;
      Map<String, dynamic>? capturedExtra;
      String? capturedFilePath;

      service.buildPdfOverride = (pages) async {
        builtPdf = true;
        expect(pages.length, 2);
        return '/tmp/assembled.pdf';
      };
      service.uploadFileOverride = (p) async {
        expect(p, '/tmp/assembled.pdf');
        return 'uid/assembled.pdf';
      };
      service.createDocumentOverride = ({
        required String wallet,
        required String name,
        String? category,
        String? recordNumber,
        List<String> tags = const [],
        String? notes,
        DateTime? expiresAt,
        String? filePath,
        String? doctorName,
        Map<String, dynamic>? extraColumns,
      }) async {
        capturedExtra = extraColumns;
        capturedFilePath = filePath;
        return Document(
          id: 'doc-multi-1',
          wallet: wallet,
          name: name,
          category: category,
          filePath: filePath,
          createdAt: DateTime(2026, 1, 1),
          updatedAt: DateTime(2026, 1, 1),
        );
      };

      await service.save(
        draft: const ScanConfirmDraft(
          wallet: 'Document Wallet',
          name: 'Degree Certificate',
          document: DocumentConfirmData(
            category: 'Personal',
            docType: 'Certificate',
            issuedBy: 'IIT',
          ),
        ),
        pages: const ['/tmp/p1.jpg', '/tmp/p2.jpg'],
      );

      expect(builtPdf, isTrue);
      expect(capturedFilePath, 'uid/assembled.pdf');
      expect(capturedExtra?['doc_type'], 'Certificate');
      expect(capturedExtra?['issued_by'], 'IIT');
      expect(capturedExtra?['page_count'], 2);
    });

    test('Property Wallet attaches scan and appears in PropertyStore', () async {
      final service = ScanSaveService.instance;
      Reminder? reminder;
      service.uploadFileOverride = (_) async => 'uid/deed.jpg';
      service.addReminderOverride = (r) async => reminder = r;

      final outcome = await service.save(
        draft: ScanConfirmDraft(
          wallet: 'Property Wallet',
          name: 'Banjara Flat',
          notes: 'Corner unit',
          protectWithBiometrics: true,
          property: PropertyConfirmData(
            propertyType: PropertyType.apartment,
            status: PropertyStatus.owned,
            docKind: PropertyDocKind.saleDeed,
            city: 'Hyderabad',
            purchasePrice: 8500000,
            reminderNote: 'Pay property tax',
            reminderDate: DateTime(2027, 3, 15),
          ),
        ),
        imagePath: '/tmp/deed.jpg',
      );

      expect(outcome.walletName, 'Property Wallet');
      expect(PropertyStore.instance.count, 1);
      final savedProp = PropertyStore.instance.items.first;
      expect(savedProp.name, 'Banjara Flat');
      expect(savedProp.type, PropertyType.apartment);
      expect(savedProp.city, 'Hyderabad');
      expect(savedProp.attachments.length, 1);
      expect(savedProp.attachments.first.path, 'uid/deed.jpg');
      expect(savedProp.attachments.first.isBiometricProtected, isTrue);
      expect(reminder?.category, ReminderCategory.property);
    });

    test('Investment Wallet attaches scan and appears in InvestmentStore',
        () async {
      final service = ScanSaveService.instance;
      service.uploadFileOverride = (_) async => 'uid/statement.jpg';

      await service.save(
        draft: const ScanConfirmDraft(
          wallet: 'Investment Wallet',
          name: 'Nifty 50 Index',
          investment: InvestmentConfirmData(
            type: InvestmentType.mutualFunds,
            institution: 'Zerodha',
            units: 120.5,
            purchasePrice: 200,
            currentValue: 26000,
          ),
        ),
        imagePath: '/tmp/statement.jpg',
      );

      expect(InvestmentStore.instance.count, 1);
      final inv = InvestmentStore.instance.items.first;
      expect(inv.name, 'Nifty 50 Index');
      expect(inv.institution, 'Zerodha');
      expect(inv.units, 120.5);
      expect(inv.attachments.single.path, 'uid/statement.jpg');
    });

    test('Insurance, Health, Banking Account, and Custom Wallets save properly',
        () async {
      final service = ScanSaveService.instance;
      final recorded = <String, Map<String, dynamic>?>{};
      String? recordedDoctor;
      service.uploadFileOverride = (p) async => 'uid/${p.split('/').last}';
      service.createDocumentOverride = ({
        required String wallet,
        required String name,
        String? category,
        String? recordNumber,
        List<String> tags = const [],
        String? notes,
        DateTime? expiresAt,
        String? filePath,
        String? doctorName,
        Map<String, dynamic>? extraColumns,
      }) async {
        recorded[wallet] = extraColumns;
        if (wallet == 'Health Wallet') recordedDoctor = doctorName;
        return Document(
          id: 'doc-$wallet',
          wallet: wallet,
          name: name,
          category: category,
          recordNumber: recordNumber,
          filePath: filePath,
          doctorName: doctorName,
          createdAt: DateTime(2026, 1, 1),
          updatedAt: DateTime(2026, 1, 1),
        );
      };

      // Insurance
      await service.save(
        draft: const ScanConfirmDraft(
          wallet: 'Insurance Wallet',
          name: 'Car Policy',
          insurance: InsuranceConfirmData(
            policyType: InsurancePolicyType.motor,
            insurer: 'ICICI Lombard',
            policyNumber: 'POL9988',
            premiumAmount: 12000,
          ),
        ),
        imagePath: '/tmp/ins.jpg',
      );
      expect(recorded['Insurance Wallet']?['policy_type'], 'motor');
      expect(recorded['Insurance Wallet']?['insurer'], 'ICICI Lombard');
      expect(recorded['Insurance Wallet']?['premium_amount'], 12000);

      // Health
      await service.save(
        draft: const ScanConfirmDraft(
          wallet: 'Health Wallet',
          name: 'Apollo Hospital',
          health: HealthConfirmData(
            documentType: 'Prescription',
            doctorName: 'Dr. Mehta',
          ),
        ),
        imagePath: '/tmp/rx.jpg',
      );
      expect(recordedDoctor, 'Dr. Mehta');

      // Banking Account
      await service.save(
        draft: const ScanConfirmDraft(
          wallet: 'Banking Wallet',
          name: 'HDFC Salary',
          bankingAccount: BankingAccountConfirmData(
            kind: BankingRecordKind.account,
            bankName: 'HDFC Bank',
            accountNumber: '1234567890',
            accountType: BankAccountType.salary,
            ifscCode: 'HDFC0000123',
          ),
        ),
        imagePath: '/tmp/passbook.jpg',
      );
      expect(recorded['Banking Wallet']?['bank_name'], 'HDFC Bank');
      expect(recorded['Banking Wallet']?['account_type'], 'salary');
      expect(recorded['Banking Wallet']?['ifsc_code'], 'HDFC0000123');

      // User-created custom wallet -> same columns as today (extraColumns null)
      await service.save(
        draft: const ScanConfirmDraft(
          wallet: 'My Pets',
          name: 'Vaccination Card',
          custom: CustomWalletConfirmData(category: 'Personal'),
        ),
        imagePath: '/tmp/pet.jpg',
      );
      expect(recorded['My Pets'], isNull);
    });
  });

  // -------------------------------------------------------------------------
  // 4. Card privacy, temp cleanup, failed save rollback, and OCR logging
  // -------------------------------------------------------------------------

  group('Card image non-storage, temp cleanup, rollback & OCR privacy', () {
    test(
        'Successful Card save never uploads image, deletes ONLY session temp '
        'files, evicts OCR cache, and preserves outside files', () async {
      final rootDir = await Directory.systemTemp.createTemp('ino_card_test_');
      final fakeTempDir = await Directory('${rootDir.path}/temp').create();
      final fakeGalleryDir = await Directory('${rootDir.path}/gallery').create();
      addTearDown(() async {
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });

      ScanSessionCleanup.tempDirResolver = () async => fakeTempDir;

      final sessionCardImg = File('${fakeTempDir.path}/scan_card_1.jpg')
        ..writeAsStringSync('fake-jpeg');
      final galleryOriginal = File('${fakeGalleryDir.path}/photo_original.jpg')
        ..writeAsStringSync('gallery-jpeg');

      OcrService.instance.putCacheEntryForTest(
        sessionCardImg.path,
        const OcrExtraction(
          type: IdDocumentType.unknown,
          typeConfidence: 0,
          fields: {},
          rawText: '4111 2222 3333 9876 CVV 123',
        ),
      );
      expect(
        OcrService.instance.hasCachedPathForTest(sessionCardImg.path),
        isTrue,
      );

      var uploadCalled = false;
      var docCreateCalled = false;
      ScanSaveService.instance.uploadFileOverride = (_) async {
        uploadCalled = true;
        return 'should-never-happen';
      };
      ScanSaveService.instance.createDocumentOverride = ({
        required String wallet,
        required String name,
        String? category,
        String? recordNumber,
        List<String> tags = const [],
        String? notes,
        DateTime? expiresAt,
        String? filePath,
        String? doctorName,
        Map<String, dynamic>? extraColumns,
      }) async {
        docCreateCalled = true;
        throw StateError('Card must never write to DocumentRepository');
      };

      final outcome = await ScanSaveService.instance.save(
        draft: const ScanConfirmDraft(
          wallet: 'Banking Wallet',
          name: 'Salary Debit',
          bankingCard: BankingCardConfirmData(
            bank: 'HDFC Bank',
            holderName: 'Asha Rao',
            kind: CardKind.debit,
            network: CardNetwork.visa,
            last4: '9876',
            expiryMonth: 11,
            expiryYear: 2029,
          ),
        ),
        imagePath: sessionCardImg.path,
        pages: [sessionCardImg.path],
        sessionTempPaths: [sessionCardImg.path, galleryOriginal.path],
      );

      expect(outcome.isCard, isTrue);
      expect(uploadCalled, isFalse);
      expect(docCreateCalled, isFalse);
      expect(CardStore.instance.count, 1);
      expect(CardStore.instance.items.single.last4, '9876');

      // Session temp image deleted, OCR cache evicted, gallery original intact!
      expect(await sessionCardImg.exists(), isFalse);
      expect(
        OcrService.instance.hasCachedPathForTest(sessionCardImg.path),
        isFalse,
      );
      expect(await galleryOriginal.exists(), isTrue);
    });

    test('Failed Card save keeps temp files, keeps OCR cache, leaves no card',
        () async {
      final rootDir = await Directory.systemTemp.createTemp('ino_card_fail_');
      final fakeTempDir = await Directory('${rootDir.path}/temp').create();
      addTearDown(() async {
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });
      ScanSessionCleanup.tempDirResolver = () async => fakeTempDir;

      final sessionCardImg = File('${fakeTempDir.path}/scan_card_fail.jpg')
        ..writeAsStringSync('fake-jpeg');
      OcrService.instance.putCacheEntryForTest(
        sessionCardImg.path,
        const OcrExtraction(
          type: IdDocumentType.unknown,
          typeConfidence: 0,
          fields: {},
          rawText: 'card text',
        ),
      );

      // Invalid last4 triggers ScanSaveException before CardStore.add
      await expectLater(
        ScanSaveService.instance.save(
          draft: const ScanConfirmDraft(
            wallet: 'Banking Wallet',
            name: 'Salary Debit',
            bankingCard: BankingCardConfirmData(
              bank: 'HDFC Bank',
              holderName: 'Asha Rao',
              kind: CardKind.debit,
              network: CardNetwork.visa,
              last4: '12', // invalid
            ),
          ),
          imagePath: sessionCardImg.path,
          sessionTempPaths: [sessionCardImg.path],
        ),
        throwsA(isA<ScanSaveException>()),
      );

      expect(CardStore.instance.count, 0);
      expect(await sessionCardImg.exists(), isTrue);
      expect(
        OcrService.instance.hasCachedPathForTest(sessionCardImg.path),
        isTrue,
      );
    });

    test('Failed document save rolls back uploaded Storage object (no orphan)',
        () async {
      final removedObjects = <String>[];
      ScanSaveService.instance.uploadFileOverride = (_) async => 'uid/orphan.jpg';
      ScanSaveService.instance.removeObjectsOverride = (paths) async {
        removedObjects.addAll(paths);
      };
      ScanSaveService.instance.createDocumentOverride = ({
        required String wallet,
        required String name,
        String? category,
        String? recordNumber,
        List<String> tags = const [],
        String? notes,
        DateTime? expiresAt,
        String? filePath,
        String? doctorName,
        Map<String, dynamic>? extraColumns,
      }) async {
        throw Exception('DB insert failed');
      };

      await expectLater(
        ScanSaveService.instance.save(
          draft: const ScanConfirmDraft(
            wallet: 'Document Wallet',
            name: 'Contract',
            document: DocumentConfirmData(category: 'Legal'),
          ),
          imagePath: '/tmp/contract.jpg',
        ),
        throwsException,
      );

      expect(removedObjects, ['uid/orphan.jpg']);
    });

    test('Abandoned scan cleanup removes only session temp files & OCR cache',
        () async {
      final rootDir = await Directory.systemTemp.createTemp('ino_abandon_');
      final fakeTempDir = await Directory('${rootDir.path}/temp').create();
      final savedDir = await Directory('${rootDir.path}/saved').create();
      addTearDown(() async {
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
      });
      ScanSessionCleanup.tempDirResolver = () async => fakeTempDir;

      final temp1 = File('${fakeTempDir.path}/page_1.jpg')
        ..writeAsStringSync('p1');
      final earlierSaved = File('${savedDir.path}/earlier.jpg')
        ..writeAsStringSync('keep');

      OcrService.instance.putCacheEntryForTest(
        temp1.path,
        const OcrExtraction(
          type: IdDocumentType.unknown,
          typeConfidence: 0,
          fields: {},
          rawText: 'secret text',
        ),
      );

      final deleted =
          await ScanSessionCleanup.cleanup([temp1.path, earlierSaved.path]);
      expect(deleted, 1);
      expect(await temp1.exists(), isFalse);
      expect(await earlierSaved.exists(), isTrue);
      expect(OcrService.instance.hasCachedPathForTest(temp1.path), isFalse);
    });

    test('OCR service and Aadhaar parser do not log recognised text or fields',
        () {
      final ocrSrc = File('lib/services/ocr_service.dart').readAsStringSync();
      final aadhaarSrc =
          File('lib/services/aadhaar_parser.dart').readAsStringSync();

      expect(ocrSrc.contains(r'${p.text}'), isFalse);
      expect(ocrSrc.contains('WORD CONFIDENCE'), isFalse);
      expect(ocrSrc.contains(r'fields=${best.fields}'), isFalse);

      expect(aadhaarSrc.contains(r'Raw OCR Text:\n$rawText'), isFalse);
      expect(aadhaarSrc.contains(r'aadhaar=$number'), isFalse);
      expect(aadhaarSrc.contains(r'name=$finalName'), isFalse);
    });
  });
}
