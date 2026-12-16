import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/models/property_models.dart';
import 'package:inoapp/screens/property/property_form_screen.dart';
import 'package:inoapp/theme/app_theme.dart';

Widget _wrap(Widget child) => MaterialApp(
      theme: AppTheme.light,
      localizationsDelegates: const [AppLocalizations.delegate],
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PropertyFormScreen top Documents section replacement', () {
    testWidgets(
      'replaces Add a property photo card with single Documents section above Basic Information without overflow',
      (tester) async {
        // Test on a compact 360x740 mobile viewport to guard against overflow.
        tester.view.physicalSize = const Size(360, 740);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(_wrap(const PropertyFormScreen()));
        await tester.pump(const Duration(milliseconds: 600));

        // 1. Add a property photo card is completely removed.
        expect(find.text('Add a property photo'), findsNothing);
        expect(find.text('Optional, but it makes the card yours'), findsNothing);
        expect(find.byIcon(Icons.add_a_photo_rounded), findsNothing);

        // 2. Documents section appears at the top, above Basic information.
        final documentsFinder = find.text('Documents');
        final basicsFinder = find.text('Basic information');
        expect(documentsFinder, findsOneWidget);
        expect(basicsFinder, findsOneWidget);
        expect(find.byIcon(Icons.folder_copy_rounded), findsOneWidget);
        expect(find.byIcon(Icons.add_rounded), findsOneWidget);
        expect(find.text('Nothing attached yet.'), findsOneWidget);

        final documentsTop = tester.getTopLeft(documentsFinder).dy;
        final basicsTop = tester.getTopLeft(basicsFinder).dy;
        expect(
          documentsTop,
          lessThan(basicsTop),
          reason: 'Documents section must replace the top photo card above Basic information',
        );

        // 3. Plus (+) button opens the existing document attachment flow.
        await tester.tap(find.byIcon(Icons.add_rounded));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Attach document'), findsOneWidget);
        expect(
          find.text('Add deeds, tax receipts, building plans, or agreements'),
          findsOneWidget,
        );

        // Dismiss attachment sheet.
        Navigator.of(tester.element(find.text('Attach document'))).pop();
        await tester.pump(const Duration(milliseconds: 400));

        // 4. Scroll through the entire form to verify no second Documents
        //    section exists and Reminder, Notes, and Add Property remain intact.
        final scrollable = find.byType(Scrollable).first;

        await tester.scrollUntilVisible(
          find.text('Financial information'),
          300,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Financial information'), findsOneWidget);

        await tester.scrollUntilVisible(
          find.text('Reminder (Optional)'),
          300,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Reminder (Optional)'), findsOneWidget);
        // Old Documents section between Financial and Reminder must be gone.
        expect(find.text('Documents'), findsNothing);
        expect(find.byIcon(Icons.folder_copy_rounded), findsNothing);

        await tester.scrollUntilVisible(
          find.text('Notes'),
          300,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('Notes'), findsOneWidget);

        // Both the header and sticky save button display "Add Property".
        expect(find.text('Add Property'), findsNWidgets(2));
        await tester.pump(const Duration(milliseconds: 300));
      },
    );

    testWidgets(
      'edit mode renders existing attachments in the top Documents section and supports removal',
      (tester) async {
        final existing = Property(
          id: 'prop_existing_1',
          name: 'Greenview Villa',
          type: PropertyType.villa,
          status: PropertyStatus.owned,
          createdAt: DateTime(2026, 1, 1),
          updatedAt: DateTime(2026, 1, 2),
          imagePath: 'storage/existing_photo.jpg',
          attachments: [
            PropertyAttachment(
              id: 'att_1',
              kind: PropertyDocKind.saleDeed,
              name: 'Sale Deed.pdf',
              path: 'storage/sale_deed.pdf',
              fileSize: 1024 * 500,
            ),
          ],
        );

        await tester.pumpWidget(_wrap(PropertyFormScreen(existing: existing)));
        await tester.pump(const Duration(milliseconds: 600));

        // Top card is Documents showing the existing attachment (no photo card).
        expect(find.text('Add a property photo'), findsNothing);
        expect(find.text('Documents'), findsOneWidget);
        expect(find.text('Sale Deed.pdf'), findsOneWidget);
        expect(find.text('Nothing attached yet.'), findsNothing);
        expect(find.text('Save Changes'), findsOneWidget);

        // Removing the attachment returns the Documents section to its empty state.
        await tester.tap(find.byIcon(Icons.close_rounded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Sale Deed.pdf'), findsNothing);
        expect(find.text('Nothing attached yet.'), findsOneWidget);
      },
    );
  });
}
