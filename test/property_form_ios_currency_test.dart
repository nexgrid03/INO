import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/screens/property/property_form_screen.dart';
import 'package:inoapp/services/app_settings.dart';
import 'package:inoapp/theme/app_theme.dart';
import 'package:inoapp/widgets/wallet_modules/module_kit.dart';

Widget _wrap(Widget child) => MaterialApp(
      theme: AppTheme.light,
      localizationsDelegates: const [AppLocalizations.delegate],
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    );

ModuleField _findFieldByLabel(WidgetTester tester, String label) {
  final matches = tester
      .widgetList<ModuleField>(find.byType(ModuleField))
      .where((f) => f.label == label)
      .toList();
  expect(matches, hasLength(1), reason: 'Expected one ModuleField "$label"');
  return matches.single;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late String originalCurrency;

  setUp(() {
    originalCurrency = AppSettings.instance.currency.value;
  });

  tearDown(() {
    AppSettings.instance.currency.value = originalCurrency;
  });

  group('PropertyFormScreen Purchase Price & Current Value currency symbol', () {
    testWidgets(
      'iOS displays ₹ for Purchase Price and Current Value even when device currency is USD',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        AppSettings.instance.currency.value = 'USD';

        await tester.pumpWidget(_wrap(const PropertyFormScreen()));
        await tester.pump(const Duration(milliseconds: 600));

        final purchasePrice = _findFieldByLabel(tester, 'Purchase Price');
        final currentValue = _findFieldByLabel(tester, 'Current value');

        expect(purchasePrice.prefixText, equals('₹ '));
        expect(currentValue.prefixText, equals('₹ '));
        await tester.pump(const Duration(milliseconds: 300));
      },
    );

    testWidgets(
      'iOS displays ₹ for Purchase Price and Current Value under default INR currency',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        AppSettings.instance.currency.value = 'INR';

        await tester.pumpWidget(_wrap(const PropertyFormScreen()));
        await tester.pump(const Duration(milliseconds: 600));

        final purchasePrice = _findFieldByLabel(tester, 'Purchase Price');
        final currentValue = _findFieldByLabel(tester, 'Current value');

        expect(purchasePrice.prefixText, equals('₹ '));
        expect(currentValue.prefixText, equals('₹ '));
        await tester.pump(const Duration(milliseconds: 300));
      },
    );

    testWidgets(
      'Android preserves existing currency behavior (₹ for INR, dynamic for selected currency)',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        AppSettings.instance.currency.value = 'INR';

        await tester.pumpWidget(_wrap(const PropertyFormScreen()));
        await tester.pump(const Duration(milliseconds: 600));

        expect(_findFieldByLabel(tester, 'Purchase Price').prefixText, equals('₹ '));
        expect(_findFieldByLabel(tester, 'Current value').prefixText, equals('₹ '));

        // Verify Android still respects user-selected currency unchanged.
        AppSettings.instance.currency.value = 'USD';
        await tester.pumpWidget(_wrap(const PropertyFormScreen()));
        await tester.pump(const Duration(milliseconds: 600));

        expect(_findFieldByLabel(tester, 'Purchase Price').prefixText, equals(r'$ '));
        expect(_findFieldByLabel(tester, 'Current value').prefixText, equals(r'$ '));
        await tester.pump(const Duration(milliseconds: 300));
      },
    );
  });
}
