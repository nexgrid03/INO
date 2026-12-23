import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/models/area_unit.dart';
import 'package:inoapp/models/property_models.dart';
import 'package:inoapp/screens/property/property_form_screen.dart';
import 'package:inoapp/screens/scan/document_crop_editor.dart';
import 'package:inoapp/services/property_store.dart';
import 'package:inoapp/theme/app_theme.dart';
import 'package:inoapp/widgets/property/property_document_picker.dart';
import 'package:inoapp/widgets/wallet_modules/module_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrap(Widget child) => MaterialApp(
      theme: AppTheme.light,
      localizationsDelegates: const [AppLocalizations.delegate],
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    );

File _writeTempJpeg(Directory dir, String name) {
  final file = File('${dir.path}/$name');
  final image = img.Image(width: 120, height: 160);
  img.fill(image, color: img.ColorRgb8(230, 235, 240));
  file.writeAsBytesSync(img.encodeJpg(image, quality: 85));
  return file;
}

Finder _textFormFieldForLabel(String label) {
  final moduleField = find.byWidgetPredicate(
    (w) => w is ModuleField && w.label == label,
  );
  return find.descendant(
    of: moduleField,
    matching: find.byType(TextFormField),
  );
}

Future<void> _settleFrames(WidgetTester tester, {int count = 6}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _scrollToAndTap(
  WidgetTester tester,
  Finder target, {
  double delta = 220,
}) async {
  final scrollable = find.byType(Scrollable).first;
  await tester.scrollUntilVisible(target, delta, scrollable: scrollable);
  await tester.pump(const Duration(milliseconds: 200));
  await tester.ensureVisible(target);
  await tester.pump(const Duration(milliseconds: 200));
  await tester.tap(target);
  await _settleFrames(tester, count: 4);
}

Future<void> _enterInLabeledField(
  WidgetTester tester,
  String label,
  String text,
) async {
  final field = _textFormFieldForLabel(label);
  final scrollable = find.byType(Scrollable).first;
  await tester.scrollUntilVisible(field, 180, scrollable: scrollable);
  await tester.pump(const Duration(milliseconds: 150));
  await tester.ensureVisible(field);
  await tester.pump(const Duration(milliseconds: 150));
  await tester.enterText(field, text);
  await tester.pump(const Duration(milliseconds: 150));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = Directory.systemTemp.createTempSync('ino_prop_collapsible_test_');
    PropertyDocumentPickerHooks.reset();
    PropertyStore.instance.items.clear();
    PropertyStore.instance.lastSyncError.value = null;
  });

  tearDown(() {
    PropertyDocumentPickerHooks.reset();
    PropertyStore.instance.items.clear();
    PropertyStore.instance.lastSyncError.value = null;
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('PropertyFormScreen layout & collapsible optional sections', () {
    testWidgets(
      'keeps Documents always open at top, Basic information second and open, and 6 optional sections collapsed in exact order without counting defaults as filled',
      (tester) async {
        tester.view.physicalSize = const Size(430, 932);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(_wrap(const PropertyFormScreen()));
        await _settleFrames(tester);

        // 1. Documents is at the very top and always open (no chevron, no Optional).
        final docsTitle = find.text('Documents');
        final basicsTitle = find.text('Basic information');
        expect(docsTitle, findsOneWidget);
        expect(basicsTitle, findsOneWidget);
        expect(
          tester.getTopLeft(docsTitle).dy,
          lessThan(tester.getTopLeft(basicsTitle).dy),
        );
        expect(find.byIcon(Icons.add_rounded), findsOneWidget);
        expect(find.text('Nothing attached yet.'), findsOneWidget);

        final docsCard = find.ancestor(
          of: docsTitle,
          matching: find.byType(ModuleSection),
        );
        expect(docsCard, findsOneWidget);
        expect(
          find.descendant(
            of: docsCard,
            matching: find.byIcon(Icons.keyboard_arrow_down_rounded),
          ),
          findsNothing,
        );
        expect(
          find.descendant(of: docsCard, matching: find.text('Optional')),
          findsNothing,
        );

        // Tapping Documents title does not collapse it.
        await tester.tap(docsTitle);
        await _settleFrames(tester, count: 3);
        expect(find.text('Nothing attached yet.'), findsOneWidget);

        // 2. Basic information is second and always open (showing its default fields).
        expect(find.text('Property name'), findsOneWidget);
        expect(find.text('House'), findsOneWidget);
        expect(find.text('Owned'), findsOneWidget);
        expect(find.text('Sq.Ft'), findsOneWidget);

        // 3. None of the 6 collapsible sections are expanded initially.
        expect(find.text('Full address'), findsNothing);
        expect(find.text('Owner name'), findsNothing);
        expect(find.text('Nominee'), findsNothing);
        expect(find.text('EMI / month'), findsNothing);
        expect(find.text('Reminder Date'), findsNothing);
        expect(find.text('Custom notes'), findsNothing);

        // No section falsely claims "filled" for default values.
        expect(find.textContaining('filled'), findsNothing);

        // 4. Verify exact vertical order of all 8 sections.
        const expectedOrder = [
          'Documents',
          'Basic information',
          'Location',
          'Ownership',
          'Legal details',
          'Financial information',
          'Reminder',
          'Notes',
        ];
        final scrollable = find.byType(Scrollable).first;
        final positions = <String, double>{};
        double previousScrollOffset = 0;
        final scrollState = tester.state<ScrollableState>(scrollable);
        for (final heading in expectedOrder) {
          await tester.scrollUntilVisible(
            find.text(heading),
            200,
            scrollable: scrollable,
          );
          await tester.pump(const Duration(milliseconds: 200));
          expect(find.text(heading), findsOneWidget);
          positions[heading] = scrollState.position.pixels +
              tester.getTopLeft(find.text(heading)).dy;
          expect(
            scrollState.position.pixels,
            greaterThanOrEqualTo(previousScrollOffset),
          );
          previousScrollOffset = scrollState.position.pixels;
        }

        for (var i = 1; i < expectedOrder.length; i++) {
          final prev = expectedOrder[i - 1];
          final curr = expectedOrder[i];
          expect(
            positions[prev]!,
            lessThan(positions[curr]!),
            reason: '"$prev" must appear above "$curr"',
          );
        }

        // Still no false "filled" summaries anywhere after scrolling.
        expect(find.textContaining('filled'), findsNothing);
        expect(find.text('Optional'), findsWidgets);
        await _settleFrames(tester, count: 3);
      },
    );

    testWidgets(
      'always-open top Documents "+" button attaches files and keeps them visible immediately',
      (tester) async {
        tester.view.physicalSize = const Size(430, 932);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final f1 = _writeTempJpeg(tempDir, 'deed_first.jpg');
        final c1 = _writeTempJpeg(tempDir, 'crop_first.jpg');
        final f2 = _writeTempJpeg(tempDir, 'tax_second.jpg');
        final c2 = _writeTempJpeg(tempDir, 'crop_second.jpg');

        var callCount = 0;
        PropertyDocumentPickerHooks.pickGalleryImagesOverride =
            ({int? limit, int imageQuality = 85}) async {
          callCount++;
          return [callCount == 1 ? f1.path : f2.path];
        };
        PropertyDocumentPickerHooks.cropImageOverride =
            (context, path, {required int index, required int total}) async =>
                DocumentCropResult.applied(callCount == 1 ? c1.path : c2.path);

        await tester.pumpWidget(_wrap(const PropertyFormScreen()));
        await _settleFrames(tester);

        // Empty state is visible immediately at top without scrolling or expanding.
        expect(find.text('Nothing attached yet.'), findsOneWidget);

        // Attach first document.
        await tester.tap(find.byIcon(Icons.add_rounded));
        await _settleFrames(tester);
        await tester.tap(find.text('Gallery'));
        await _settleFrames(tester);
        await tester.tap(find.text('Attach to Property'));
        await _settleFrames(tester);

        expect(find.text('Nothing attached yet.'), findsNothing);
        expect(find.text('deed_first.jpg'), findsOneWidget);

        // Attach second document — both remain visible immediately.
        await tester.tap(find.byIcon(Icons.add_rounded));
        await _settleFrames(tester);
        await tester.tap(find.text('Gallery'));
        await _settleFrames(tester);
        await tester.tap(find.text('Attach to Property'));
        await _settleFrames(tester);

        expect(find.text('deed_first.jpg'), findsOneWidget);
        expect(find.text('tax_second.jpg'), findsOneWidget);
      },
    );

    testWidgets(
      'values survive collapse/expand, default 100% share is not counted as filled, and saved Property is identical while optional sections are collapsed',
      (tester) async {
        tester.view.physicalSize = const Size(430, 932);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        Property? savedResult;

        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      savedResult = await Navigator.of(context).push<Property>(
                        MaterialPageRoute(
                          builder: (_) => const PropertyFormScreen(),
                        ),
                      );
                    },
                    child: const Text('Open Form'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open Form'));
        await _settleFrames(tester, count: 8);

        // Fill Basic information (always open, second section).
        await _enterInLabeledField(tester, 'Property name', 'Maple Residency');
        await _enterInLabeledField(tester, 'Purchase Price', '8500000');
        await _enterInLabeledField(tester, 'Current value', '9800000');
        await _enterInLabeledField(tester, 'Area', '1850');

        // Expand Location -> fill 2 fields -> collapse -> verify "2 filled".
        await _scrollToAndTap(tester, find.text('Location'));
        await _enterInLabeledField(tester, 'City', 'Bengaluru');
        await _enterInLabeledField(tester, 'PIN code', '560001');
        await _scrollToAndTap(tester, find.text('Location'), delta: -200);
        expect(find.text('2 filled'), findsOneWidget);
        expect(find.text('City'), findsNothing);

        // Expand Ownership -> verify default 100% share is NOT counted as filled.
        await _scrollToAndTap(tester, find.text('Ownership'));
        await _enterInLabeledField(tester, 'Your share', '100');
        await _scrollToAndTap(tester, find.text('Ownership'), delta: -200);
        expect(
          find.text('1 filled'),
          findsNothing,
          reason: 'Default 100% share must not count as filled',
        );

        // Re-expand Ownership -> fill Owner name, non-default share 60, Reg no.,
        // and add a Co-Owner -> collapse -> verify "4 filled".
        await _scrollToAndTap(tester, find.text('Ownership'));
        await _enterInLabeledField(tester, 'Owner name', 'Aarav Rao');
        await _enterInLabeledField(tester, 'Your share', '60');
        await _enterInLabeledField(tester, 'Registration no.', 'REG-2026-88');
        await _scrollToAndTap(tester, find.text('Add'));
        await _settleFrames(tester, count: 4);
        await tester.enterText(_textFormFieldForLabel('Name'), 'Meera Rao');
        await tester.enterText(_textFormFieldForLabel('Relationship'), 'Spouse');
        await tester.enterText(_textFormFieldForLabel('Share'), '40');
        await tester.tap(find.text('Add co-owner').last);
        await _settleFrames(tester, count: 4);
        expect(find.text('Meera Rao · Spouse'), findsOneWidget);
        await _scrollToAndTap(tester, find.text('Ownership'), delta: -200);
        expect(find.text('4 filled'), findsOneWidget);

        // Expand Legal details -> fill nominee + toggle loan ON + lender/amount -> collapse.
        await _scrollToAndTap(tester, find.text('Legal details'));
        await _enterInLabeledField(tester, 'Nominee', 'Meera Rao');
        await _enterInLabeledField(tester, 'Property tax ID', 'TAX-991');
        final loanSwitch = find.byType(Switch);
        await _scrollToAndTap(tester, loanSwitch);
        await _enterInLabeledField(tester, 'Loan provider', 'HDFC Bank');
        await _enterInLabeledField(tester, 'Outstanding', '2500000');
        await _scrollToAndTap(tester, find.text('Legal details'), delta: -200);
        expect(find.text('5 filled'), findsOneWidget);

        // Expand Financial information -> fill EMI & Rental income -> collapse.
        await _scrollToAndTap(tester, find.text('Financial information'));
        await _enterInLabeledField(tester, 'EMI / month', '42000');
        await _enterInLabeledField(tester, 'Rental income / month', '35000');
        await _scrollToAndTap(
          tester,
          find.text('Financial information'),
          delta: -200,
        );

        // Expand Reminder -> add reminder note -> collapse -> verify "1 filled".
        await _scrollToAndTap(tester, find.text('Reminder'));
        await _enterInLabeledField(
          tester,
          'Important reminder',
          'Renew property insurance',
        );
        await _scrollToAndTap(tester, find.text('Reminder'), delta: -200);
        expect(find.text('1 filled'), findsOneWidget);

        // Expand Notes -> enter note -> collapse -> verify preview summary.
        await _scrollToAndTap(tester, find.text('Notes'));
        await _enterInLabeledField(
          tester,
          'Custom notes',
          'East facing corner plot',
        );
        await _scrollToAndTap(tester, find.text('Notes'), delta: -200);
        expect(find.text('East facing corner plot'), findsOneWidget);

        // Re-expand Location once to confirm values survived collapse/expand.
        await _scrollToAndTap(tester, find.text('Location'), delta: -250);
        expect(find.text('Bengaluru'), findsOneWidget);
        expect(find.text('560001'), findsOneWidget);
        await _scrollToAndTap(tester, find.text('Location'), delta: -200);

        // Save while ALL 6 optional sections are collapsed!
        await tester.tap(find.text('Add Property').last);
        await _settleFrames(tester, count: 5);
        await tester.tap(find.byIcon(Icons.check_rounded));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (savedResult != null) break;
        }

        expect(savedResult, isNotNull);
        final p = savedResult!;
        expect(p.name, 'Maple Residency');
        expect(p.purchasePrice, 8500000);
        expect(p.currentValue, 9800000);
        expect(p.area, 1850);
        expect(p.city, 'Bengaluru');
        expect(p.pinCode, '560001');
        expect(p.ownerName, 'Aarav Rao');
        expect(p.ownershipPercent, 60);
        expect(p.registrationNumber, 'REG-2026-88');
        expect(p.coOwners, hasLength(1));
        expect(p.coOwners.first.name, 'Meera Rao');
        expect(p.coOwners.first.relationship, 'Spouse');
        expect(p.coOwners.first.sharePercent, 40);
        expect(p.nomineeName, 'Meera Rao');
        expect(p.taxId, 'TAX-991');
        expect(p.hasLoan, isTrue);
        expect(p.loanProvider, 'HDFC Bank');
        expect(p.outstandingLoan, 2500000);
        expect(p.emi, 42000);
        expect(p.rentalIncome, 35000);
        expect(p.reminderNote, 'Renew property insurance');
        expect(p.notes, 'East facing corner plot');
      },
    );

    testWidgets(
      'edit mode shows existing attachments in always-open Documents, summarizes collapsed optional sections, and saves every field unchanged',
      (tester) async {
        tester.view.physicalSize = const Size(430, 932);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final existing = Property(
          id: 'prop_edit_42',
          name: 'Lakeview Apartment',
          type: PropertyType.apartment,
          status: PropertyStatus.rented,
          createdAt: DateTime(2025, 4, 1),
          updatedAt: DateTime(2025, 6, 1),
          imagePath: 'storage/lakeview.jpg',
          purchaseDate: DateTime(2023, 3, 15),
          purchasePrice: 6200000,
          currentValue: 7400000,
          area: 1420,
          areaUnit: AreaUnit.squareFeet,
          country: 'India',
          state: 'Karnataka',
          city: 'Mysuru',
          address: '42 Lake Road',
          pinCode: '570001',
          mapsUrl: 'https://maps.google.com/?q=Mysuru',
          ownerName: 'Priya Nair',
          ownershipPercent: 100, // default 100% share -> must NOT count as filled
          registrationNumber: 'KA-MYS-77',
          registrationDate: DateTime(2023, 3, 20),
          coOwners: const [
            CoOwner(name: 'Rohan Nair', relationship: 'Brother', sharePercent: 25),
          ],
          nomineeName: 'Rohan Nair',
          nomineeRelationship: 'Brother',
          legalHeirs: const ['Rohan Nair', 'Ananya Nair'],
          willDetails: 'Registered will #12',
          taxId: 'MYS-TAX-42',
          encumbrance: 'Nil',
          hasLoan: true,
          loanProvider: 'SBI',
          outstandingLoan: 1800000,
          emi: 28000,
          annualTax: 14000,
          maintenanceCharges: 36000,
          rentalIncome: 25000,
          otherExpenses: 5000,
          notes: 'Top floor unit with two parking bays',
          reminderNote: 'Collect annual rent renewal',
          attachments: [
            PropertyAttachment(
              id: 'att_edit_1',
              kind: PropertyDocKind.saleDeed,
              name: 'Lakeview Deed.pdf',
              path: 'https://example.com/storage/lakeview_deed.pdf',
              fileSize: 204800,
            ),
          ],
          isFavorite: true,
        );
        await tester.runAsync(() => PropertyStore.instance.add(existing));

        Property? updatedResult;
        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      updatedResult = await Navigator.of(context).push<Property>(
                        MaterialPageRoute(
                          builder: (_) => PropertyFormScreen(existing: existing),
                        ),
                      );
                    },
                    child: const Text('Edit Property'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Edit Property'));
        await _settleFrames(tester, count: 8);

        // Documents at top is always open and immediately displays Lakeview Deed.pdf.
        expect(find.text('Documents'), findsOneWidget);
        expect(find.text('Lakeview Deed.pdf'), findsOneWidget);
        // Basic information is second and open.
        expect(find.text('Lakeview Apartment'), findsWidgets);

        // Scroll to inspect collapsed summaries without opening any optional card.
        final scrollable = find.byType(Scrollable).first;
        await tester.scrollUntilVisible(
          find.text('Location'),
          200,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('6 filled'), findsOneWidget);

        await tester.scrollUntilVisible(
          find.text('Ownership'),
          200,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 200));
        // ownerName + registrationNumber + registrationDate + coOwners = 4
        // (ownershipPercent == 100 is default and excluded from filled count).
        expect(find.text('4 filled'), findsOneWidget);

        await tester.scrollUntilVisible(
          find.text('Notes'),
          250,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('Top floor unit with two parking bays'), findsOneWidget);

        // Save directly WITHOUT opening any optional section.
        await tester.tap(find.text('Save Changes'));
        await _settleFrames(tester, count: 5);
        await tester.tap(find.byIcon(Icons.check_rounded));
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          if (updatedResult != null) break;
        }

        expect(updatedResult, isNotNull);
        final u = updatedResult!;
        expect(u.id, existing.id);
        expect(u.name, existing.name);
        expect(u.type, existing.type);
        expect(u.status, existing.status);
        expect(u.imagePath, existing.imagePath);
        expect(u.purchaseDate, existing.purchaseDate);
        expect(u.purchasePrice, existing.purchasePrice);
        expect(u.currentValue, existing.currentValue);
        expect(u.area, existing.area);
        expect(u.areaUnit, existing.areaUnit);
        expect(u.country, existing.country);
        expect(u.state, existing.state);
        expect(u.city, existing.city);
        expect(u.address, existing.address);
        expect(u.pinCode, existing.pinCode);
        expect(u.mapsUrl, existing.mapsUrl);
        expect(u.ownerName, existing.ownerName);
        expect(u.ownershipPercent, existing.ownershipPercent);
        expect(u.registrationNumber, existing.registrationNumber);
        expect(u.registrationDate, existing.registrationDate);
        expect(u.coOwners.length, existing.coOwners.length);
        expect(u.coOwners.first.name, existing.coOwners.first.name);
        expect(u.nomineeName, existing.nomineeName);
        expect(u.nomineeRelationship, existing.nomineeRelationship);
        expect(u.legalHeirs, existing.legalHeirs);
        expect(u.willDetails, existing.willDetails);
        expect(u.taxId, existing.taxId);
        expect(u.encumbrance, existing.encumbrance);
        expect(u.hasLoan, existing.hasLoan);
        expect(u.loanProvider, existing.loanProvider);
        expect(u.outstandingLoan, existing.outstandingLoan);
        expect(u.emi, existing.emi);
        expect(u.annualTax, existing.annualTax);
        expect(u.maintenanceCharges, existing.maintenanceCharges);
        expect(u.rentalIncome, existing.rentalIncome);
        expect(u.otherExpenses, existing.otherExpenses);
        expect(u.notes, existing.notes);
        expect(u.reminderNote, existing.reminderNote);
        expect(u.attachments.length, existing.attachments.length);
        expect(u.attachments.first.name, existing.attachments.first.name);
        expect(u.isFavorite, existing.isFavorite);
      },
    );

    testWidgets(
      'validation error on required Property name blocks save and scrolls error into view when scrolled down',
      (tester) async {
        tester.view.physicalSize = const Size(360, 700);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(_wrap(const PropertyFormScreen()));
        await _settleFrames(tester);

        // Scroll down to Notes so Property name is off-screen.
        final scrollable = find.byType(Scrollable).first;
        await tester.scrollUntilVisible(
          find.text('Notes'),
          250,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 250));

        // Tap Add Property without entering a Property name.
        await tester.tap(find.text('Add Property').last);
        await _settleFrames(tester, count: 6);

        // Validation error is visible and consent sheet did not open.
        expect(find.text('Enter a property name'), findsOneWidget);
        expect(find.byIcon(Icons.check_rounded), findsNothing);
      },
    );
  });
}
