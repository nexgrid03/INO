import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/models/scan_models.dart';
import 'package:inoapp/models/wallet_detail_models.dart';
import 'package:inoapp/screens/scan/ocr_result_screen.dart';
import 'package:inoapp/screens/wallet/document_viewer_screen.dart';
import 'package:inoapp/theme/app_theme.dart';

/// Valid 1x1 transparent PNG bytes so [DocumentViewerScreen] resolves a real
/// local image file and enters its black-background image-view mode.
final _kOnePixelPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // -------------------------------------------------------------------------
  // 1. Confirm Details: 320 px + large text + all wallets + all languages
  // -------------------------------------------------------------------------

  group('Confirm Details responsive layout & zero overflow', () {
    Widget buildConfirmApp({
      required String wallet,
      required double textScale,
      Locale locale = const Locale('en'),
      ThemeData? theme,
      OcrResult? ocr,
    }) {
      final result = ocr ??
          OcrResult(
            documentName: 'Sample Document',
            detectedType: 'Insurance Policy',
            suggestedWallet: wallet,
            category: 'General',
            confidence: DetectionConfidence.high,
          );

      return MaterialApp(
        theme: theme ?? AppTheme.light,
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: child!,
        ),
        home: OcrResultScreen(
          result: result,
          destinationWallet: wallet,
          onClose: () {},
          onRetake: () {},
          onContinue: (_) {},
          onSaveDraft: (_) {},
          onChangeWallet: () {},
        ),
      );
    }

    Future<void> pumpAtSize(
      WidgetTester tester,
      Widget widget, {
      required Size logicalSize,
    }) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = logicalSize;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(widget);
      await tester.pump(const Duration(milliseconds: 500));
    }

    testWidgets(
      'Insurance Wallet: Premium Amount and Optional do not overflow or clip at 320px with large text',
      (tester) async {
        await pumpAtSize(
          tester,
          buildConfirmApp(
            wallet: 'Insurance Wallet',
            textScale: 1.8,
          ),
          logicalSize: const Size(320, 900),
        );

        final scrollable = find.byType(Scrollable).first;
        await tester.scrollUntilVisible(
          find.text('Premium Amount'),
          250,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);

        final sumAssured = find.text('Sum Assured');
        final premiumAmount = find.text('Premium Amount');
        expect(sumAssured, findsOneWidget);
        expect(premiumAmount, findsOneWidget);

        final sumRect = tester.getRect(sumAssured);
        final premRect = tester.getRect(premiumAmount);

        // Stacked vertically on 320px width and strictly within viewport bounds.
        expect(premRect.top, greaterThan(sumRect.bottom));
        expect(premRect.right, lessThanOrEqualTo(320.0));
        expect(sumRect.right, lessThanOrEqualTo(320.0));

        // Optional hint next to Premium Amount is fully within 320px bounds.
        final optionalWidgets = tester.widgetList<Text>(find.text('Optional'));
        expect(optionalWidgets, isNotEmpty);
        for (final el in find.text('Optional').evaluate()) {
          final box = el.renderObject! as RenderBox;
          final rightEdge = box.localToGlobal(Offset(box.size.width, 0)).dx;
          expect(rightEdge, lessThanOrEqualTo(320.0));
        }
      },
    );

    testWidgets(
      'Investment Wallet: Invested Amount and Optional do not overflow or clip at 320px with large text',
      (tester) async {
        await pumpAtSize(
          tester,
          buildConfirmApp(
            wallet: 'Investment Wallet',
            textScale: 1.8,
            ocr: const OcrResult(
              documentName: 'Nifty 50 ETF',
              detectedType: 'Investment Statement',
              suggestedWallet: 'Investment Wallet',
              category: 'Investment',
              confidence: DetectionConfidence.medium,
            ),
          ),
          logicalSize: const Size(320, 900),
        );

        final scrollable = find.byType(Scrollable).first;
        await tester.scrollUntilVisible(
          find.text('Current value'),
          250,
          scrollable: scrollable,
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);

        final invested = find.text('Invested Amount');
        final currentVal = find.text('Current value');
        expect(invested, findsOneWidget);
        expect(currentVal, findsOneWidget);

        final investedRect = tester.getRect(invested);
        final currentRect = tester.getRect(currentVal);

        // Stacked vertically on 320px width and strictly within viewport bounds.
        expect(currentRect.top, greaterThan(investedRect.bottom));
        expect(investedRect.right, lessThanOrEqualTo(320.0));
        expect(currentRect.right, lessThanOrEqualTo(320.0));

        for (final el in find.text('Optional').evaluate()) {
          final box = el.renderObject! as RenderBox;
          final rightEdge = box.localToGlobal(Offset(box.size.width, 0)).dx;
          expect(rightEdge, lessThanOrEqualTo(320.0));
        }
      },
    );

    testWidgets(
      'All wallets and Banking sub-types have zero overflow at 320px with 1.8x text scale',
      (tester) async {
        const wallets = [
          'Identity Wallet',
          'Document Wallet',
          'Property Wallet',
          'Insurance Wallet',
          'Health Wallet',
          'Investment Wallet',
          'Banking Wallet',
          'Travel Wallet', // Custom wallet
        ];

        for (final wallet in wallets) {
          await pumpAtSize(
            tester,
            buildConfirmApp(wallet: wallet, textScale: 1.8),
            logicalSize: const Size(320, 900),
          );

          final scrollable = find.byType(Scrollable).first;
          // Scroll down through the form so lazy ListView children all build.
          for (var step = 0; step < 6; step++) {
            await tester.drag(scrollable, const Offset(0, -400));
            await tester.pump(const Duration(milliseconds: 100));
            expect(tester.takeException(), isNull);
          }

          // For Property Wallet, also expand Location to exercise State/City row.
          if (wallet == 'Property Wallet') {
            await tester.scrollUntilVisible(
              find.text('LOCATION'),
              -250,
              scrollable: scrollable,
            );
            await tester.tap(find.text('LOCATION'));
            await tester.pump(const Duration(milliseconds: 300));
            expect(tester.takeException(), isNull);
          }

          // For Banking Wallet, test Statement and Card sub-types too.
          if (wallet == 'Banking Wallet') {
            tester.state<ScrollableState>(scrollable).position.jumpTo(0);
            await tester.pump(const Duration(milliseconds: 200));
            await tester.ensureVisible(find.text('Statement'));
            await tester.pump(const Duration(milliseconds: 200));
            await tester.tap(find.text('Statement'));
            await tester.pump(const Duration(milliseconds: 250));
            expect(tester.takeException(), isNull);
            expect(find.text('BANK STATEMENT DETAILS'), findsOneWidget);

            await tester.ensureVisible(find.text('Card'));
            await tester.pump(const Duration(milliseconds: 200));
            await tester.tap(find.text('Card'));
            await tester.pump(const Duration(milliseconds: 250));
            expect(tester.takeException(), isNull);
            expect(find.text('CARD DETAILS'), findsOneWidget);
            for (var step = 0; step < 5; step++) {
              await tester.drag(scrollable, const Offset(0, -350));
              await tester.pump(const Duration(milliseconds: 100));
              expect(tester.takeException(), isNull);
            }
          }
        }
      },
    );

    testWidgets(
      'All supported app languages (en, hi, te) have zero overflow at 320px with large text',
      (tester) async {
        const walletsToCheck = [
          'Property Wallet',
          'Insurance Wallet',
          'Investment Wallet',
          'Banking Wallet',
        ];

        for (final locale in AppLocalizations.supportedLocales) {
          for (final wallet in walletsToCheck) {
            await pumpAtSize(
              tester,
              buildConfirmApp(
                wallet: wallet,
                textScale: 1.6,
                locale: locale,
              ),
              logicalSize: const Size(320, 3200),
            );
          }
        }
      },
    );

    testWidgets(
      'Wide layout (900px, 1.0x text) keeps two-column pairs side by side',
      (tester) async {
        await pumpAtSize(
          tester,
          buildConfirmApp(
            wallet: 'Insurance Wallet',
            textScale: 1.0,
          ),
          logicalSize: const Size(900, 1800),
        );

        final sumRect = tester.getRect(find.text('Sum Assured'));
        final premRect = tester.getRect(find.text('Premium Amount'));
        expect((sumRect.top - premRect.top).abs(), lessThan(4.0));
        expect(premRect.left, greaterThan(sumRect.right));
      },
    );
  });

  // -------------------------------------------------------------------------
  // 2. DocumentViewerScreen: top bar contrast, tooltips, 48x48, overflow menu
  // -------------------------------------------------------------------------

  group('DocumentViewerScreen top bar visibility, accessibility, and actions',
      () {
    late Directory tempDir;
    late File pngFile;
    late File txtFile;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('ino_viewer_test_');
      pngFile = File('${tempDir.path}/sample_scan.png')
        ..writeAsBytesSync(_kOnePixelPngBytes);
      txtFile = File('${tempDir.path}/notes.txt')
        ..writeAsStringSync('Sample document text content');
    });

    tearDown(() {
      try {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      } catch (_) {
        // Windows may hold decoded image file handles briefly after dispose.
      }
    });

    DocumentRecord makeRecord({
      required String filePath,
      bool isFavorite = false,
      String name = 'Passport Front Scan',
    }) {
      final now = DateTime(2026, 6, 15);
      return DocumentRecord(
        id: 'doc-viewer-test-1',
        name: name,
        category: 'Identity',
        icon: Icons.badge_rounded,
        uploadedAt: now,
        updatedAt: now,
        status: DocumentStatus.active,
        isFavorite: isFavorite,
        filePath: filePath,
      );
    }

    Widget buildViewerApp({
      required DocumentRecord record,
      required ThemeData theme,
      bool protected = false,
    }) {
      return MaterialApp(
        theme: theme,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: DocumentViewerScreen(
          record: record,
          walletName: 'Identity Wallet',
          accent: const [Color(0xFF098F90), Color(0xFF0E7490)],
          protected: protected,
        ),
      );
    }

    void assertHighContrastImageBar(WidgetTester tester) {
      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
      expect(scaffold.backgroundColor, equals(Colors.black));

      final appBar = tester.widget<AppBar>(find.byType(AppBar));
      expect(appBar.foregroundColor, equals(Colors.white));
      expect(appBar.iconTheme?.color, equals(Colors.white));
      expect(appBar.actionsIconTheme?.color, equals(Colors.white));
      // Strong dark scrim behind white icons over bright scanned images.
      expect(appBar.backgroundColor!.a, greaterThanOrEqualTo(0.7));

      final titleText = tester.widget<Text>(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Passport Front Scan'),
        ),
      );
      expect(titleText.style?.color, equals(Colors.white));

      // Every top-bar IconButton must have white foreground, visible disabled
      // colour, a non-empty tooltip, and at least a 48x48 touch target.
      final appBarButtons = find.descendant(
        of: find.byType(AppBar),
        matching: find.byType(IconButton),
      );
      expect(appBarButtons, findsWidgets);

      for (final element in appBarButtons.evaluate()) {
        final btn = element.widget as IconButton;
        expect(
          btn.tooltip,
          isNotNull,
          reason: 'Every viewer top-bar button must have a tooltip',
        );
        expect(btn.tooltip!.trim(), isNotEmpty);

        final box = element.renderObject! as RenderBox;
        expect(box.size.width, greaterThanOrEqualTo(48.0));
        expect(box.size.height, greaterThanOrEqualTo(48.0));

        // Disabled colour must be visible (not transparent or dark-on-black).
        final disabledColor =
            btn.style?.foregroundColor?.resolve({WidgetState.disabled});
        expect(disabledColor, isNotNull);
        expect(disabledColor!.a, greaterThanOrEqualTo(0.35));
        expect(disabledColor.a, lessThan(0.85));
        expect(disabledColor.r, greaterThan(0.9));
        expect(disabledColor.g, greaterThan(0.9));
        expect(disabledColor.b, greaterThan(0.9));
      }

      // Verify explicit icon colours inside AppBar are white (not dark ink).
      final expectedWhiteIcons = [
        Icons.arrow_back_rounded,
        Icons.star_outline_rounded,
        Icons.download_for_offline_outlined,
        Icons.family_restroom_rounded,
        Icons.ios_share_rounded,
        Icons.download_rounded,
        Icons.more_vert_rounded,
      ];
      for (final iconData in expectedWhiteIcons) {
        final iconFinder = find.descendant(
          of: find.byType(AppBar),
          matching: find.byIcon(iconData),
        );
        expect(iconFinder, findsOneWidget, reason: 'Expected $iconData in wide bar');
        final iconWidget = tester.widget<Icon>(iconFinder);
        expect(iconWidget.color, equals(Colors.white));
      }
    }

    testWidgets(
      'Image view top bar icons and title are white in Light theme (wide bar)',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(640, 900);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          buildViewerApp(
            record: makeRecord(filePath: pngFile.path),
            theme: AppTheme.light,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        assertHighContrastImageBar(tester);
      },
    );

    testWidgets(
      'Image view top bar icons and title are white in Dark theme (wide bar)',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(640, 900);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          buildViewerApp(
            record: makeRecord(filePath: pngFile.path),
            theme: AppTheme.dark,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        assertHighContrastImageBar(tester);
      },
    );

    testWidgets(
      'Non-image view uses high-contrast theme ink in both Light and Dark themes',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(640, 900);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        for (final theme in [AppTheme.light, AppTheme.dark]) {
          await tester.pumpWidget(
            buildViewerApp(
              record: makeRecord(filePath: txtFile.path, name: 'Policy Notes'),
              theme: theme,
            ),
          );
          await tester.pump(const Duration(milliseconds: 300));

          final appBar = tester.widget<AppBar>(find.byType(AppBar));
          final expectedFg = theme.brightness == Brightness.dark
              ? AppPalette.dark.textPrimary
              : AppPalette.light.textPrimary;

          expect(appBar.foregroundColor, equals(expectedFg));
          expect(appBar.iconTheme?.color, equals(expectedFg));
          expect(appBar.actionsIconTheme?.color, equals(expectedFg));

          final backIcon = tester.widget<Icon>(
            find.descendant(
              of: find.byType(AppBar),
              matching: find.byIcon(Icons.arrow_back_rounded),
            ),
          );
          expect(backIcon.color, equals(expectedFg));
        }
      },
    );

    testWidgets(
      'Compact 320px screen moves less-used actions into 3-dot menu with icon and text, preserving actions',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(320, 720);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        DocumentViewerResult? poppedResult;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light,
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      poppedResult = await Navigator.of(context)
                          .push<DocumentViewerResult>(
                        MaterialPageRoute(
                          builder: (_) => DocumentViewerScreen(
                            record: makeRecord(filePath: pngFile.path),
                            walletName: 'Identity Wallet',
                            accent: const [
                              Color(0xFF098F90),
                              Color(0xFF0E7490),
                            ],
                            protected: true,
                          ),
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        expect(tester.takeException(), isNull);

        // On 320px, Back + Share + Download + More are in the AppBar, while
        // Favorite and Family Vault moved into the 3-dot menu.
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byIcon(Icons.arrow_back_rounded),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byIcon(Icons.ios_share_rounded),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byIcon(Icons.download_rounded),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byIcon(Icons.more_vert_rounded),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byIcon(Icons.star_outline_rounded),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byIcon(Icons.family_restroom_rounded),
          ),
          findsNothing,
        );

        // Open 3-dot menu and verify every item has both an Icon and Text.
        await tester.tap(find.byIcon(Icons.more_vert_rounded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final menuItems = find.byType(PopupMenuItem<String>);
        expect(menuItems, findsAtLeastNWidgets(9));
        for (final el in menuItems.evaluate()) {
          final itemFinder = find.byWidget(el.widget);
          expect(
            find.descendant(of: itemFinder, matching: find.byType(Icon)),
            findsOneWidget,
            reason: 'Every overflow menu item must include an icon',
          );
          expect(
            find.descendant(of: itemFinder, matching: find.byType(Text)),
            findsOneWidget,
            reason: 'Every overflow menu item must include text',
          );
        }

        // Protected document still exposes Remove Protection action.
        expect(find.byIcon(Icons.lock_open_rounded), findsOneWidget);
        expect(find.byIcon(Icons.family_restroom_rounded), findsOneWidget);
        expect(find.byIcon(Icons.star_outline_rounded), findsOneWidget);

        // Tapping Favorite in the menu toggles favorite state cleanly.
        await tester.tap(find.byIcon(Icons.star_outline_rounded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        // Open Document Information from menu to confirm actions still work.
        await tester.tap(find.byIcon(Icons.more_vert_rounded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.byIcon(Icons.info_outline_rounded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Passport Front Scan'), findsWidgets);

        // Dismiss info sheet and tap Back -> returns updated favorite record.
        Navigator.of(tester.element(find.byType(DocumentViewerScreen))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        await tester.tap(find.byIcon(Icons.arrow_back_rounded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(poppedResult, isNotNull);
        expect(poppedResult!.updated?.isFavorite, isTrue);
      },
    );
  });
}
