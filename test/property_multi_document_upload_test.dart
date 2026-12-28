import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:inoapp/l10n/app_localizations.dart';
import 'package:inoapp/models/property_models.dart';
import 'package:inoapp/screens/property/property_form_screen.dart';
import 'package:inoapp/screens/scan/document_crop_editor.dart';
import 'package:inoapp/services/document_crop_service.dart';
import 'package:inoapp/services/property_attachment_uploader.dart';
import 'package:inoapp/theme/app_theme.dart';
import 'package:inoapp/widgets/property/property_document_picker.dart';

Widget _wrap(Widget child) => MaterialApp(
      theme: AppTheme.light,
      localizationsDelegates: const [AppLocalizations.delegate],
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    );

void _setPhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _settleFrame(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
}

File _writeValidJpeg(
  Directory dir,
  String name, {
  int width = 120,
  int height = 160,
  int r = 200,
  int g = 180,
  int b = 150,
}) {
  final image = img.Image(width: width, height: height);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      image.setPixelRgb(x, y, r, g, b);
    }
  }
  final file = File('${dir.path}/$name');
  file.writeAsBytesSync(img.encodeJpg(image, quality: 90));
  return file;
}

File _writeCorruptFile(Directory dir, String name) {
  final file = File('${dir.path}/$name');
  file.writeAsBytesSync(const [0x01, 0x02, 0x03, 0xFF, 0x00, 0x42]);
  return file;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() {
    PropertyDocumentPickerHooks.reset();
    tempDir = Directory.systemTemp.createTempSync('ino_prop_multi_');
  });

  tearDown(() {
    PropertyDocumentPickerHooks.reset();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('1. Batch upload, partial failure retry & temp-file cleanup', () {
    test('uploads multiple documents sequentially and cleans up temp crops only on success', () async {
      final crop1 = _writeValidJpeg(tempDir, 'ino_crop_1001.jpg');
      final crop2 = _writeValidJpeg(tempDir, 'ino_crop_1002.jpg');
      final originalUserFile = _writeValidJpeg(tempDir, 'user_original.jpg');

      final uploadedOrder = <String>[];
      final progressEvents = <(int, int)>[];

      final result = await uploadPropertyAttachments(
        [
          PropertyAttachment(
            id: 'att_1',
            kind: PropertyDocKind.saleDeed,
            name: 'Sale Deed',
            path: crop1.path,
          ),
          PropertyAttachment(
            id: 'att_2',
            kind: PropertyDocKind.taxReceipt,
            name: 'Tax Receipt',
            path: crop2.path,
          ),
          PropertyAttachment(
            id: 'att_3',
            kind: PropertyDocKind.buildingPlan,
            name: 'Original Plan',
            path: originalUserFile.path,
          ),
        ],
        uploadFn: (p) async {
          uploadedOrder.add(p!);
          return '00000000-0000-0000-0000-000000000001/${uploadedOrder.length}.jpg';
        },
        onProgress: (done, total) => progressEvents.add((done, total)),
      );

      expect(result.hasFailures, isFalse);
      expect(result.succeeded, hasLength(3));
      expect(result.failed, isEmpty);
      expect(uploadedOrder, equals([crop1.path, crop2.path, originalUserFile.path]));
      expect(progressEvents, equals([(1, 3), (2, 3), (3, 3)]));

      // Temp crop files are cleaned up after successful upload; original user
      // gallery files are never deleted.
      expect(crop1.existsSync(), isFalse);
      expect(crop2.existsSync(), isFalse);
      expect(originalUserFile.existsSync(), isTrue);
    });

    test('partial upload failure keeps failed file for retry and never duplicates succeeded uploads', () async {
      final crop1 = _writeValidJpeg(tempDir, 'ino_crop_2001.jpg');
      final crop2 = _writeValidJpeg(tempDir, 'ino_crop_2002.jpg');
      final crop3 = _writeValidJpeg(tempDir, 'ino_crop_2003.jpg');

      final uploadCalls = <String>[];
      var failSecond = true;

      Future<String?> flakyUpload(String? p) async {
        uploadCalls.add(p!);
        if (p == crop2.path && failSecond) {
          // Simulate WalletMediaSync returning original local path on failure.
          return p;
        }
        return '11111111-1111-1111-1111-111111111111/doc_${uploadCalls.length}.jpg';
      }

      final firstPass = await uploadPropertyAttachments(
        [
          PropertyAttachment(id: 'att_1', kind: PropertyDocKind.saleDeed, name: 'Doc 1', path: crop1.path),
          PropertyAttachment(id: 'att_2', kind: PropertyDocKind.taxReceipt, name: 'Doc 2', path: crop2.path),
          PropertyAttachment(id: 'att_3', kind: PropertyDocKind.insurance, name: 'Doc 3', path: crop3.path),
        ],
        uploadFn: flakyUpload,
      );

      expect(firstPass.hasFailures, isTrue);
      expect(firstPass.succeeded.map((a) => a.id), equals(['att_1', 'att_3']));
      expect(firstPass.failed.map((a) => a.id), equals(['att_2']));
      // Failed file stays on disk so retry works; succeeded temp crops cleaned.
      expect(crop1.existsSync(), isFalse);
      expect(crop2.existsSync(), isTrue);
      expect(crop3.existsSync(), isFalse);

      // Retry using firstPass.allAttachments — ONLY att_2 should be uploaded!
      uploadCalls.clear();
      failSecond = false;
      final retryPass = await uploadPropertyAttachments(
        firstPass.allAttachments,
        uploadFn: flakyUpload,
      );

      expect(retryPass.hasFailures, isFalse);
      expect(retryPass.succeeded, hasLength(3));
      expect(uploadCalls, equals([crop2.path]),
          reason: 'Retry must only upload failed documents and never duplicate succeeded ones');
      expect(crop2.existsSync(), isFalse);
    });

    test('independent DocumentCropService.rectify produces distinct files per source image', () async {
      final imgA = _writeValidJpeg(tempDir, 'page_a.jpg', width: 200, height: 300, r: 240, g: 30, b: 30);
      final imgB = _writeValidJpeg(tempDir, 'page_b.jpg', width: 300, height: 200, r: 30, g: 30, b: 240);

      final croppedA = await DocumentCropService.rectify(
        imgA.path,
        const [Offset(0.1, 0.1), Offset(0.9, 0.1), Offset(0.9, 0.9), Offset(0.1, 0.9)],
      );
      final croppedB = await DocumentCropService.rectify(
        imgB.path,
        const [Offset(0.05, 0.2), Offset(0.85, 0.2), Offset(0.85, 0.8), Offset(0.05, 0.8)],
      );

      expect(croppedA, isNotNull);
      expect(croppedB, isNotNull);
      expect(croppedA, isNot(equals(croppedB)));
      expect(File(croppedA!).existsSync(), isTrue);
      expect(File(croppedB!).existsSync(), isTrue);

      cleanupTempCropFiles([croppedA, croppedB]);
      expect(File(croppedA).existsSync(), isFalse);
      expect(File(croppedB).existsSync(), isFalse);
    });
  });

  group('2. DocumentCropEditor corrupt-image & batch-mode safety', () {
    testWidgets('corrupt image file renders safe error UI without crashing and returns corrupt status', (tester) async {
      _setPhoneViewport(tester);
      final badFile = _writeCorruptFile(tempDir, 'corrupt_doc.jpg');
      DocumentCropResult? result;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppLocalizations.delegate],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await DocumentCropEditor.openForBatch(
                    context,
                    badFile.path,
                    index: 0,
                    total: 2,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await _settleFrame(tester);
      // Allow async ImmutableBuffer.fromFilePath / ImageDescriptor decode to complete.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await _settleFrame(tester);

      expect(find.text('Crop 1 of 2'), findsOneWidget);
      expect(find.text('Unable to open this image'), findsOneWidget);
      expect(find.text('Skip image'), findsOneWidget);

      await tester.tap(find.text('Skip image'));
      await _settleFrame(tester);

      expect(result?.status, equals(DocumentCropStatus.corrupt));
    });
  });

  group('3. Multi-document gallery picker, deselect, independent cropping & metadata', () {
    testWidgets('single-image gallery selection preserves existing single-document workflow', (tester) async {
      _setPhoneViewport(tester);
      final src = _writeValidJpeg(tempDir, 'single_deed.jpg');
      final cropped = _writeValidJpeg(tempDir, 'ino_crop_single.jpg');

      PropertyDocumentPickerHooks.pickGalleryImagesOverride =
          ({int? limit, int imageQuality = 85}) async => [src.path];
      PropertyDocumentPickerHooks.cropImageOverride =
          (context, path, {required int index, required int total}) async {
        expect(path, equals(src.path));
        expect(index, equals(0));
        expect(total, equals(1));
        return DocumentCropResult.applied(cropped.path);
      };

      List<PropertyAttachment>? attached;

      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  attached = await showPropertyAttachmentsPicker(context);
                },
                child: const Text('Pick'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Pick'));
      await _settleFrame(tester);

      // Verify all 4 existing source tiles remain intact.
      expect(find.text('Scan Document'), findsOneWidget);
      expect(find.text('Gallery'), findsOneWidget);
      expect(find.text('PDF & Files'), findsOneWidget);
      expect(find.text('From Vault'), findsOneWidget);

      await tester.tap(find.text('Gallery'));
      await _settleFrame(tester);

      // Single image skips batch review sheet and opens standard single Document Details.
      expect(find.text('Selected Documents'), findsNothing);
      expect(find.text('Document Details'), findsOneWidget);
      expect(find.text('Attach to Property'), findsOneWidget);

      await tester.tap(find.text('Attach to Property'));
      await _settleFrame(tester);

      expect(attached, hasLength(1));
      expect(attached!.single.path, equals(cropped.path));
      expect(attached!.single.name, equals('single_deed.jpg'));
    });

    testWidgets(
      'multiple selection displays count, allows deselecting, crops each independently, and keeps title/category/biometrics independent',
      (tester) async {
        _setPhoneViewport(tester);
        final f1 = _writeValidJpeg(tempDir, 'deed_front.jpg');
        final f2 = _writeValidJpeg(tempDir, 'unwanted_blur.jpg');
        final f3 = _writeValidJpeg(tempDir, 'tax_2026.jpg');
        final c1 = _writeValidJpeg(tempDir, 'ino_crop_first.jpg');
        final c3 = _writeValidJpeg(tempDir, 'ino_crop_third.jpg');

        final croppedSequence = <(String, int, int)>[];

        PropertyDocumentPickerHooks.pickGalleryImagesOverride =
            ({int? limit, int imageQuality = 85}) async {
          expect(limit, equals(kMaxPropertyGalleryBatchSize));
          return [f1.path, f2.path, f3.path];
        };

        PropertyDocumentPickerHooks.cropImageOverride =
            (context, path, {required int index, required int total}) async {
          croppedSequence.add((path, index, total));
          if (path == f1.path) return DocumentCropResult.applied(c1.path);
          if (path == f3.path) return DocumentCropResult.applied(c3.path);
          return const DocumentCropResult.corrupt();
        };

        List<PropertyAttachment>? attached;

        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    attached = await showPropertyAttachmentsPicker(context);
                  },
                  child: const Text('Pick'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Pick'));
        await _settleFrame(tester);

        await tester.tap(find.text('Gallery'));
        await _settleFrame(tester);

        // Batch selection review sheet displays count = 3.
        expect(find.text('Selected Documents'), findsOneWidget);
        expect(find.textContaining('3 selected'), findsOneWidget);
        expect(find.text('Crop 3 Documents'), findsOneWidget);

        // Deselect the 2nd image (unwanted_blur.jpg) before cropping.
        await tester.tap(find.byKey(const ValueKey('deselect_gallery_1')));
        await _settleFrame(tester);

        expect(find.textContaining('2 selected'), findsOneWidget);
        expect(find.text('Crop 2 Documents'), findsOneWidget);

        // Confirm to start sequential independent cropping.
        await tester.tap(find.text('Crop 2 Documents'));
        await _settleFrame(tester);

        // Both remaining images were cropped independently in order.
        expect(croppedSequence, equals([(f1.path, 0, 2), (f3.path, 1, 2)]));

        // Document Details opens for item 1 of 2.
        expect(find.text('Document Details'), findsOneWidget);
        expect(find.text('1 of 2'), findsOneWidget);

        // Edit Doc 1: Title = "Main Sale Deed", Category = Sale Deed, Biometric = ON.
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey('doc_title_field_0')),
            matching: find.byType(TextFormField),
          ),
          'Main Sale Deed',
        );
        await tester.tap(find.text('Sale Deed'));
        await tester.tap(find.byType(Switch));
        await _settleFrame(tester);

        // Advance to Doc 2 of 2.
        await tester.tap(find.text('Next (2 of 2)'));
        await _settleFrame(tester);

        expect(find.text('2 of 2'), findsOneWidget);

        // Edit Doc 2: Title = "Annual Tax 2026", Category = Tax Receipt, Biometric stays OFF.
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey('doc_title_field_1')),
            matching: find.byType(TextFormField),
          ),
          'Annual Tax 2026',
        );
        await tester.tap(find.text('Tax Receipt'));
        await _settleFrame(tester);

        // Attach both documents.
        await tester.tap(find.text('Attach 2 Documents'));
        await _settleFrame(tester);

        expect(attached, hasLength(2));
        expect(attached![0].name, equals('Main Sale Deed'));
        expect(attached![0].kind, equals(PropertyDocKind.saleDeed));
        expect(attached![0].path, equals(c1.path));
        expect(attached![0].isBiometricProtected, isTrue);

        expect(attached![1].name, equals('Annual Tax 2026'));
        expect(attached![1].kind, equals(PropertyDocKind.taxReceipt));
        expect(attached![1].path, equals(c3.path));
        expect(attached![1].isBiometricProtected, isFalse);
        expect(attached![0].id, isNot(equals(attached![1].id)));
      },
    );

    testWidgets('cancelling crop batch cleans up all already-created temp crop files', (tester) async {
      _setPhoneViewport(tester);
      final f1 = _writeValidJpeg(tempDir, 'img_1.jpg');
      final f2 = _writeValidJpeg(tempDir, 'img_2.jpg');
      final c1 = _writeValidJpeg(tempDir, 'ino_crop_temp_cleanup.jpg');

      PropertyDocumentPickerHooks.pickGalleryImagesOverride =
          ({int? limit, int imageQuality = 85}) async => [f1.path, f2.path];
      PropertyDocumentPickerHooks.cropImageOverride =
          (context, path, {required int index, required int total}) async {
        if (index == 0) return DocumentCropResult.applied(c1.path);
        return const DocumentCropResult.cancelBatch();
      };

      List<PropertyAttachment>? attached;

      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  attached = await showPropertyAttachmentsPicker(context);
                },
                child: const Text('Pick'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Pick'));
      await _settleFrame(tester);
      await tester.tap(find.text('Gallery'));
      await _settleFrame(tester);
      await tester.tap(find.text('Crop 2 Documents'));
      await _settleFrame(tester);

      // Dismiss picker sheet cleanly.
      if (find.text('Gallery').evaluate().isNotEmpty) {
        Navigator.of(tester.element(find.text('Gallery'))).pop();
        await _settleFrame(tester);
      }

      expect(attached, isEmpty);
      expect(c1.existsSync(), isFalse,
          reason: 'Cancelling the batch must delete temporary crop files');
      expect(f1.existsSync(), isTrue,
          reason: 'Original gallery images must never be deleted');
    });

    testWidgets('PropertyFormScreen attaches multiple cropped documents to the property form', (tester) async {
      _setPhoneViewport(tester);
      final f1 = _writeValidJpeg(tempDir, 'doc_one.jpg');
      final f2 = _writeValidJpeg(tempDir, 'doc_two.jpg');
      final c1 = _writeValidJpeg(tempDir, 'ino_crop_form_1.jpg');
      final c2 = _writeValidJpeg(tempDir, 'ino_crop_form_2.jpg');

      PropertyDocumentPickerHooks.pickGalleryImagesOverride =
          ({int? limit, int imageQuality = 85}) async => [f1.path, f2.path];
      PropertyDocumentPickerHooks.cropImageOverride =
          (context, path, {required int index, required int total}) async =>
              DocumentCropResult.applied(index == 0 ? c1.path : c2.path);

      await tester.pumpWidget(_wrap(const PropertyFormScreen()));
      await tester.pump(const Duration(milliseconds: 600));

      expect(find.text('Nothing attached yet.'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.add_rounded));
      await _settleFrame(tester);
      await tester.tap(find.text('Gallery'));
      await _settleFrame(tester);
      await tester.tap(find.text('Crop 2 Documents'));
      await _settleFrame(tester);
      await tester.tap(find.text('Next (2 of 2)'));
      await _settleFrame(tester);
      await tester.tap(find.text('Attach 2 Documents'));
      await _settleFrame(tester);

      expect(find.text('Nothing attached yet.'), findsNothing);
      expect(find.text('doc_one.jpg'), findsOneWidget);
      expect(find.text('doc_two.jpg'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
    });
  });
}
