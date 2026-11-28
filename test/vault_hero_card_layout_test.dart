import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inoapp/core/responsive/responsive.dart';
import 'package:inoapp/models/dashboard_models.dart';
import 'package:inoapp/theme/app_theme.dart';
import 'package:inoapp/theme/theme_controller.dart';
import 'package:inoapp/theme/theme_style.dart';
import 'package:inoapp/widgets/home/dashboard_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _heroModel = HomeHero(
  netWorth: '₹0',
  growthPercent: 0,
  growthAmount: '₹0',
  trend: [0, 0],
  assets: 0,
  documents: 12,
  pendingTasks: 0,
  protectedItems: 12,
);

Widget _buildHeroHarness({
  required double width,
  double textScale = 1.0,
  ThemeData? theme,
  ThemeStyle style = ThemeStyle.aqua,
  VoidCallback? onCta,
}) {
  return MaterialApp(
    theme: theme ?? AppTheme.light,
    home: MediaQuery(
      data: MediaQueryData(
        size: Size(width, 844),
        textScaler: TextScaler.linear(textScale),
      ),
      child: InoStyleScope(
        style: style,
        child: InoResponsiveInit(
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: width,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: DashboardCard(
                    hero: _heroModel,
                    showSummaryStrip: false,
                    onCta: onCta,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ThemeController.style.value = ThemeStyle.aqua;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  group('Vault Hero Card cross-platform image-left / text-right layout', () {
    testWidgets(
      'places 3D vault illustration on LEFT, text and buttons on RIGHT, and verified badge top-right',
      (tester) async {
        var ctaTapped = 0;

        await tester.pumpWidget(
          _buildHeroHarness(
            width: 390, // iPhone 14/15/16 width
            onCta: () => ctaTapped++,
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);

        // Existing illustration asset reused with BoxFit.contain.
        final imageFinder = find.byWidgetPredicate(
          (w) =>
              w is Image &&
              w.image is AssetImage &&
              (w.image as AssetImage).assetName ==
                  'assets/home/hero_vault_clay.png',
        );
        expect(imageFinder, findsOneWidget);
        final imageWidget = tester.widget<Image>(imageFinder);
        expect(imageWidget.fit, BoxFit.contain);

        final eyebrowFinder = find.text('YOUR VAULT');
        final titleFinder = find.text('Your Vault is 100% Protected');
        final descFinder =
            find.text('All your documents are safe and backed up');
        final ctaFinder = find.text('View Documents');
        final fingerprintFinder = find.byIcon(Icons.fingerprint_rounded);
        final badgeFinder = find.byIcon(Icons.verified_user_rounded);

        expect(eyebrowFinder, findsOneWidget);
        expect(titleFinder, findsOneWidget);
        expect(descFinder, findsOneWidget);
        expect(ctaFinder, findsOneWidget);
        expect(fingerprintFinder, findsOneWidget);
        expect(badgeFinder, findsOneWidget);

        final cardRect = tester.getRect(find.byType(DashboardCard));
        final imageRect = tester.getRect(imageFinder);
        final eyebrowRect = tester.getRect(eyebrowFinder);
        final titleRect = tester.getRect(titleFinder);
        final descRect = tester.getRect(descFinder);
        final ctaRect = tester.getRect(ctaFinder);
        final fpRect = tester.getRect(fingerprintFinder);
        final badgeRect = tester.getRect(badgeFinder);

        // 1. Illustration strictly to the LEFT of text and buttons (no overlap).
        expect(imageRect.right, lessThanOrEqualTo(eyebrowRect.left));
        expect(imageRect.right, lessThanOrEqualTo(titleRect.left));
        expect(imageRect.right, lessThanOrEqualTo(descRect.left));
        expect(imageRect.right, lessThanOrEqualTo(ctaRect.left));

        // 2. Vertical hierarchy on the right: heading -> title -> description -> buttons.
        expect(eyebrowRect.bottom, lessThanOrEqualTo(titleRect.top));
        expect(titleRect.bottom, lessThanOrEqualTo(descRect.top));
        expect(descRect.bottom, lessThanOrEqualTo(ctaRect.top));

        // 3. Fingerprint sits to the right of View Documents and inside card bounds.
        expect(fpRect.left, greaterThan(ctaRect.right));
        expect(fpRect.right, lessThanOrEqualTo(cardRect.right));

        // 4. Verified badge stays at the top-right corner of the card without overlapping eyebrow.
        expect(badgeRect.right, greaterThan(cardRect.right - 36));
        expect(badgeRect.top, lessThan(cardRect.top + 36));
        expect(eyebrowRect.right, lessThanOrEqualTo(badgeRect.left));

        // 5. Existing View Documents callback fires cleanly.
        await tester.tap(ctaFinder);
        await tester.pump();
        expect(ctaTapped, 1);
      },
    );

    testWidgets(
      'renders cleanly without overflow across Android & iOS widths, dark mode, and text scaling',
      (tester) async {
        final matrix = <({
          String label,
          TargetPlatform platform,
          double width,
          double textScale,
          bool dark,
          bool expectHorizontal,
        })>[
          (
            label: 'Small Android 320dp',
            platform: TargetPlatform.android,
            width: 320,
            textScale: 1.0,
            dark: false,
            expectHorizontal: true,
          ),
          (
            label: 'iPhone SE 375dp',
            platform: TargetPlatform.iOS,
            width: 375,
            textScale: 1.0,
            dark: false,
            expectHorizontal: true,
          ),
          (
            label: 'iPhone 15 390dp (1.3x text)',
            platform: TargetPlatform.iOS,
            width: 390,
            textScale: 1.3,
            dark: false,
            expectHorizontal: true,
          ),
          (
            label: 'Android Pixel 412dp (dark)',
            platform: TargetPlatform.android,
            width: 412,
            textScale: 1.0,
            dark: true,
            expectHorizontal: true,
          ),
          (
            label: 'iPhone Pro Max 430dp',
            platform: TargetPlatform.iOS,
            width: 430,
            textScale: 1.15,
            dark: false,
            expectHorizontal: true,
          ),
          (
            label: 'Tablet 768dp',
            platform: TargetPlatform.iOS,
            width: 768,
            textScale: 1.0,
            dark: false,
            expectHorizontal: true,
          ),
          (
            label: 'Extreme narrow accessibility fallback',
            platform: TargetPlatform.android,
            width: 320,
            textScale: 1.65,
            dark: false,
            expectHorizontal: false,
          ),
        ];

        for (final c in matrix) {
          debugDefaultTargetPlatformOverride = c.platform;
          tester.view.physicalSize = Size(c.width * 2, 1800);
          tester.view.devicePixelRatio = 2.0;

          await tester.pumpWidget(
            _buildHeroHarness(
              width: c.width,
              textScale: c.textScale,
              theme: c.dark ? AppTheme.dark : AppTheme.light,
            ),
          );
          await tester.pump();

          expect(tester.takeException(), isNull,
              reason: 'Overflow or exception on ${c.label}');

          final cardRect = tester.getRect(find.byType(DashboardCard));
          final imgRect = tester.getRect(find.byType(Image));
          final titleRect =
              tester.getRect(find.text('Your Vault is 100% Protected'));
          final fpRect =
              tester.getRect(find.byIcon(Icons.fingerprint_rounded));

          expect(fpRect.right, lessThanOrEqualTo(cardRect.right),
              reason: 'Fingerprint clipped on ${c.label}');
          if (c.expectHorizontal) {
            expect(imgRect.right, lessThanOrEqualTo(titleRect.left),
                reason: 'Expected image LEFT of title on ${c.label}');
          } else {
            expect(imgRect.bottom, lessThanOrEqualTo(titleRect.top),
                reason: 'Expected stacked fallback on ${c.label}');
          }
        }

        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      },
    );
  });
}
