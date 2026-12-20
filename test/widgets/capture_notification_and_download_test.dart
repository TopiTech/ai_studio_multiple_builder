import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/screens/home_screen.dart';
import 'package:ai_studio_multiple_builder/screens/library_screen.dart';
import 'package:ai_studio_multiple_builder/screens/workspace_screen.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/api_pane_grid.dart';
import 'package:ai_studio_multiple_builder/widgets/synchronized_compare_view.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  group('Top-right capture notification & strengthened download flows', () {
    late Directory tempDir;
    late Directory storageDir;
    late LibraryRepository repo;
    late Uint8List paddedPng;

    setUp(() async {
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
      addTearDown(() => restoreInAppWebViewPlatform(previousPlatform));
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('capture_notif_test_');
      storageDir = Directory(p.join(tempDir.path, 'images'));
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'capture_notif.db'),
        storageDirOverride: storageDir,
      );
      paddedPng = Uint8List.fromList([
        ...valid1x1Png,
        ...List.filled(2048, 7),
      ]);
    });

    tearDown(() async {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await repo.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await deleteTempDirWithRetry(tempDir);
    });

    test(
      'ImagePlatformActions.saveImageFile & LibraryRepository.exportImageRecords work cleanly',
      () async {
        String? savedFileName;
        Uint8List? savedBytes;
        String? savedMime;
        String? initialDirUsed;

        final downloadsDir = Directory(p.join(tempDir.path, 'Downloads'));
        await downloadsDir.create(recursive: true);
        final outFile = File(p.join(downloadsDir.path, 'picked.png'));

        final actions = ImagePlatformActions(
          downloadsDirectoryProvider: () async => downloadsDir,
          saveFileLauncher: ({
            required fileName,
            required bytes,
            required mimeType,
            dialogTitle,
            initialDirectory,
          }) async {
            savedFileName = fileName;
            savedBytes = bytes;
            savedMime = mimeType;
            initialDirUsed = initialDirectory;
            await outFile.writeAsBytes(bytes);
            return Uri.file(outFile.path);
          },
        );

        final ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
          imagePlatformActions: actions,
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        final session = await repo.createSession(
          prompt: 'Save unit test',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.webview,
          modelId: 'ai-studio-web',
          aspectRatio: '1:1',
        );
        final rec1 = await repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: paddedPng,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.webview,
          modelId: 'ai-studio-web',
        );
        final rec2 = await repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 1,
          bytes: paddedPng,
          mimeType: 'image/jpeg',
          sourceMode: WorkspaceMode.webview,
          modelId: 'ai-studio-web',
        );
        final loadedSession = (await repo.getSessionById(session.id))!;

        final savedUri = await ctrl.saveGeneratedImage(rec1);
        expect(savedUri, Uri.file(outFile.path));
        expect(savedFileName, endsWith('_pane1.png'));
        expect(savedBytes, equals(paddedPng));
        expect(savedMime, 'image/png');
        expect(initialDirUsed, downloadsDir.path);
        expect(await outFile.exists(), isTrue);

        // Export subset of records to directory & SAF
        final batchOutDir = Directory(p.join(tempDir.path, 'records_out'));
        final count = await ctrl.exportImageRecords(
          session: loadedSession,
          records: [rec1, rec2],
          targetDirectoryPath: batchOutDir.path,
        );
        expect(count, 2);
        expect((await batchOutDir.list().toList()).length, 3);

        final safNames = <String>[];
        final safCount = await ctrl.exportImageRecordsToSaf(
          session: loadedSession,
          records: [rec2],
          treeUri: Uri.parse('content://com.android.externalstorage/tree/primary%3ADownload'),
          safWriter: ({
            required treeUri,
            required fileName,
            required mimeType,
            required bytes,
          }) async {
            safNames.add(fileName);
          },
        );
        expect(safCount, 1);
        expect(safNames.length, 2);
      },
    );

    testWidgets(
      'HomeScreen shows top-right popup on WebView capture, aggregates bursts, supports download & compare, and auto-dismisses cleanly',
      (tester) async {
        final savedCalls = <String>[];
        final outSingle = File(p.join(tempDir.path, 'single_dl.png'));
        final outBurstDir = Directory(p.join(tempDir.path, 'burst_dl'));

        final ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
          imagePlatformActions: ImagePlatformActions(
            downloadsDirectoryProvider: () async => null,
            saveFileLauncher: ({
              required fileName,
              required bytes,
              required mimeType,
              dialogTitle,
              initialDirectory,
            }) async {
              savedCalls.add(fileName);
              await outSingle.writeAsBytes(bytes);
              return Uri.file(outSingle.path);
            },
          ),
        );
        addTearDown(ctrl.dispose);
        await tester.runAsync(() async {
          await ctrl.initialize();
          await ctrl.setWebViewContentMode(WebViewContentMode.image);
        });

        await tester.binding.setSurfaceSize(const Size(1200, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            home: HomeScreen(
              controller: ctrl,
              captureNotificationDuration: const Duration(milliseconds: 500),
              pickDirectoryOverride: ({String? dialogTitle}) async =>
                  Uri.directory(outBurstDir.path),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('capture_notification_popup')),
          findsNothing,
        );

        // 1. Capture first image -> top-right popup appears
        await tester.runAsync(() async {
          final ok = await ctrl.handleWebviewCapturedImage(
            paneIndex: 0,
            base64Data: base64Encode(paddedPng),
            mimeType: 'image/png',
            isAutoCapture: true,
          );
          expect(ok, isTrue);
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final popupFinder = find.byKey(
          const ValueKey('capture_notification_popup'),
        );
        expect(popupFinder, findsOneWidget);
        expect(find.text('画像を回収しました'), findsOneWidget);
        expect(find.text('ダウンロード'), findsOneWidget);

        // Verify top-right placement on 1200x800 viewport.
        final rect = tester.getRect(popupFinder);
        expect(rect.right, greaterThan(1100));
        expect(rect.top, lessThan(120));

        // Download single image directly from popup.
        await tester.tap(
          find.byKey(const ValueKey('capture_notification_download')),
        );
        for (var i = 0; i < 40; i++) {
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (savedCalls.length == 1 &&
              find.textContaining('画像を保存しました').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(savedCalls.length, 1);
        expect(find.textContaining('画像を保存しました'), findsOneWidget);

        // 2. Capture second image in same session -> popup aggregates to 2 images
        await tester.runAsync(() async {
          final ok = await ctrl.handleWebviewCapturedImage(
            paneIndex: 1,
            base64Data: base64Encode(paddedPng),
            mimeType: 'image/png',
            isAutoCapture: false,
          );
          expect(ok, isTrue);
        });
        await tester.pump();
        expect(find.text('2枚の画像を回収しました'), findsOneWidget);
        expect(find.text('すべて保存 (2枚)'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('capture_notification_save_single')),
          findsOneWidget,
        );

        // Download burst all (2 images) to folder from popup.
        await tester.tap(
          find.byKey(const ValueKey('capture_notification_download')),
        );
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.textContaining('2 枚の回収画像').evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.runAsync(() async {
          expect(await outBurstDir.exists(), isTrue);
          // 2 images + 1 metadata json
          expect((await outBurstDir.list().toList()).length, 3);
        });

        // 3. Tapping 精査比較 navigates to SynchronizedCompareView & dismisses popup
        await tester.tap(
          find.byKey(const ValueKey('capture_notification_inspect')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SynchronizedCompareView), findsOneWidget);
        Navigator.of(
          tester.element(find.byType(SynchronizedCompareView)),
        ).pop();
        await tester.pumpAndSettle();
        expect(popupFinder, findsNothing);

        // 4. Another capture appears and auto-dismisses cleanly after duration
        await tester.runAsync(() async {
          await ctrl.handleWebviewCapturedImage(
            paneIndex: 2,
            base64Data: base64Encode(paddedPng),
            mimeType: 'image/png',
            isAutoCapture: true,
          );
        });
        await tester.pump(const Duration(milliseconds: 50));
        expect(popupFinder, findsOneWidget);

        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 600)),
        );
        await tester.pumpAndSettle();
        expect(popupFinder, findsNothing);

        // 5. Capture again and manually close via close button
        await tester.runAsync(() async {
          await ctrl.handleWebviewCapturedImage(
            paneIndex: 3,
            base64Data: base64Encode(paddedPng),
            mimeType: 'image/png',
            isAutoCapture: true,
          );
        });
        await tester.pump();
        expect(popupFinder, findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('capture_notification_close')),
        );
        await tester.pump();
        expect(popupFinder, findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'WorkspaceScreen, ApiPaneGrid, LibraryScreen, and SynchronizedCompareView expose download flows',
      (tester) async {
        final singleSavedFiles = <String>[];
        final dirExportTarget = Directory(p.join(tempDir.path, 'ui_dir_export'));
        late GenerationSession session;

        final ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
          imagePlatformActions: ImagePlatformActions(
            downloadsDirectoryProvider: () async => null,
            saveFileLauncher: ({
              required fileName,
              required bytes,
              required mimeType,
              dialogTitle,
              initialDirectory,
            }) async {
              final f = File(p.join(tempDir.path, fileName));
              await f.writeAsBytes(bytes);
              singleSavedFiles.add(fileName);
              return Uri.file(f.path);
            },
          ),
        );
        addTearDown(ctrl.dispose);

        Future<void> waitForSavedCount(int expectedCount) async {
          for (var i = 0; i < 40; i++) {
            await tester.pump();
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
            if (singleSavedFiles.length >= expectedCount) break;
          }
          expect(singleSavedFiles.length, expectedCount);
        }

        await tester.runAsync(() async {
          await ctrl.initialize();
          session = await repo.createSession(
            prompt: 'Download pathways test',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
            aspectRatio: '1:1',
          );
          final rec = await repo.saveImageBytes(
            sessionId: session.id,
            paneIndex: 0,
            bytes: paddedPng,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
          );
          ctrl.setMode(WorkspaceMode.api);
          ctrl.webView.updatePaneState(
            0,
            (s) => s.copyWith(latestRecord: rec),
          );
          await ctrl.refreshLibrary();
        });

        await tester.binding.setSurfaceSize(const Size(1200, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        // 1. WorkspaceScreen header download menu works even when advancedMode == false
        expect(ctrl.isAdvancedMode, isFalse);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(
                controller: ctrl,
                onOpenSettings: () {},
                pickDirectoryOverride: ({String? dialogTitle}) async =>
                    Uri.directory(dirExportTarget.path),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('workspace_latest_download_menu')),
          findsOneWidget,
        );
        expect(find.text('保存 (1)'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('workspace_latest_download_menu')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('最新の画像を保存 (1枚)'));
        await waitForSavedCount(1);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          if (find.textContaining('画像を保存しました').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.textContaining('画像を保存しました'), findsOneWidget);

        // 2. ApiPaneGrid exposes per-pane download button
        final promptCtrl = TextEditingController();
        addTearDown(promptCtrl.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ApiPaneGrid(
                controller: ctrl,
                promptController: promptCtrl,
                onInspectSession: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('画像をダウンロード').first);
        await waitForSavedCount(2);

        // 3. LibraryScreen session card exposes 保存 menu
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LibraryScreen(
                controller: ctrl,
                pickDirectoryOverride: ({String? dialogTitle}) async =>
                    Uri.directory(dirExportTarget.path),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('このセッションの画像をダウンロード'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('この画像をダウンロード (1枚)'));
        await waitForSavedCount(3);

        // 4. SynchronizedCompareView tile & AppBar expose single-image download
        await tester.pumpWidget(
          MaterialApp(
            home: SynchronizedCompareView(
              sessionId: session.id,
              controller: ctrl,
              pickDirectoryOverride: ({String? dialogTitle}) async =>
                  Uri.directory(dirExportTarget.path),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('画像をダウンロード').first);
        await waitForSavedCount(4);

        await tester.tap(find.byTooltip('エクスポート'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('この画像をダウンロード (1枚)'));
        await waitForSavedCount(5);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      },
    );

    testWidgets(
      'Compact viewport (360x740) shows top-right popup without overflow, folds download into overflow menu, and dismisses popup when session is deleted',
      (tester) async {
        final savedFiles = <String>[];
        final ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
          imagePlatformActions: ImagePlatformActions(
            downloadsDirectoryProvider: () async => null,
            saveFileLauncher: ({
              required fileName,
              required bytes,
              required mimeType,
              dialogTitle,
              initialDirectory,
            }) async {
              final f = File(p.join(tempDir.path, fileName));
              await f.writeAsBytes(bytes);
              savedFiles.add(fileName);
              return Uri.file(f.path);
            },
          ),
        );
        addTearDown(ctrl.dispose);
        await tester.runAsync(() async {
          await ctrl.initialize();
          await ctrl.setWebViewContentMode(WebViewContentMode.image);
        });

        final errors = <FlutterErrorDetails>[];
        final originalOnError = FlutterError.onError;
        FlutterError.onError = errors.add;
        await tester.binding.setSurfaceSize(const Size(360, 740));
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: HomeScreen(
                controller: ctrl,
                captureNotificationDuration: const Duration(seconds: 30),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await tester.runAsync(() async {
            await ctrl.handleWebviewCapturedImage(
              paneIndex: 0,
              base64Data: base64Encode(paddedPng),
              mimeType: 'image/png',
              isAutoCapture: true,
            );
          });
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final popupFinder = find.byKey(
            const ValueKey('capture_notification_popup'),
          );
          expect(popupFinder, findsOneWidget);
          final rect = tester.getRect(popupFinder);
          expect(rect.right, greaterThan(330));
          expect(rect.right, lessThanOrEqualTo(360));
          expect(rect.left, greaterThanOrEqualTo(0));

          // Compact WorkspaceScreen header shows latest download icon button.
          expect(
            find.byKey(const ValueKey('workspace_latest_download_menu')),
            findsOneWidget,
          );

          // Deleting the captured session dismisses the popup immediately.
          final capturedSessionId = ctrl.latestSession!.id;
          await tester.runAsync(() => ctrl.deleteSession(capturedSessionId));
          await tester.pump();
          expect(popupFinder, findsNothing);

          // Narrow ApiPaneGrid (2x2 on 360px -> <280px per tile) puts download in overflow menu.
          await tester.runAsync(() async {
            final s = await repo.createSession(
              prompt: 'Compact API',
              referenceImagePaths: const [],
              sourceMode: WorkspaceMode.api,
              modelId: 'gemini-nano-banana-3',
              aspectRatio: '1:1',
            );
            final rec = await repo.saveImageBytes(
              sessionId: s.id,
              paneIndex: 0,
              bytes: paddedPng,
              mimeType: 'image/png',
              sourceMode: WorkspaceMode.api,
              modelId: 'gemini-nano-banana-3',
            );
            ctrl.setMode(WorkspaceMode.api);
            ctrl.setLayout(PaneLayout.quad);
            ctrl.webView.updatePaneState(0, (st) => st.copyWith(latestRecord: rec));
            await ctrl.refreshLibrary();
          });
          await tester.pumpAndSettle();

          await tester.tap(find.byTooltip('画像の操作').first);
          await tester.pumpAndSettle();
          await tester.tap(find.text('画像をダウンロード'));
          for (var i = 0; i < 40; i++) {
            await tester.pump();
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
            if (savedFiles.isNotEmpty) break;
          }
          expect(savedFiles.length, 1);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        } finally {
          FlutterError.onError = originalOnError;
          await tester.binding.setSurfaceSize(null);
        }
        expect(errors, isEmpty);
      },
    );

    testWidgets(
      'WorkspaceScreen download menu guards concurrent export double-tap and CaptureNotificationOverlay tracks current route cleanly',
      (tester) async {
        final pickGate = Completer<Uri?>();
        var pickCount = 0;
        final exportOutDir = Directory(p.join(tempDir.path, 'ws_double_tap'));

        final ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(() async {
          if (!pickGate.isCompleted) pickGate.complete(null);
          ctrl.dispose();
        });

        await tester.runAsync(() async {
          await exportOutDir.create(recursive: true);
          await ctrl.initialize();
          ctrl.setMode(WorkspaceMode.api);
          final s = await repo.createSession(
            prompt: 'Double tap export guard',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
            aspectRatio: '1:1',
          );
          await repo.saveImageBytes(
            sessionId: s.id,
            paneIndex: 0,
            bytes: paddedPng,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
          );
          await ctrl.refreshLibrary();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: HomeScreen(
              controller: ctrl,
              captureNotificationDuration: const Duration(seconds: 30),
              pickDirectoryOverride: ({String? dialogTitle}) {
                pickCount++;
                return pickGate.future;
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        final menuFinder = find.byKey(
          const ValueKey('workspace_latest_download_menu'),
        );
        expect(menuFinder, findsOneWidget);

        await tester.tap(menuFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.text('フォルダへ書き出し (メタデータ付)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(pickCount, 1);

        // While export is awaiting directory picker, tapping menu again must NOT open it.
        await tester.tap(menuFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('フォルダへ書き出し (メタデータ付)'), findsNothing);
        expect(pickCount, 1);

        pickGate.complete(Uri.directory(exportOutDir.path));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.byIcon(Icons.download_outlined).evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();

        // Push a covering route -> CaptureNotificationOverlay must ignore captures while route is non-current.
        Navigator.of(tester.element(find.byType(HomeScreen))).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Covering Route')),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Covering Route'), findsOneWidget);

        await tester.runAsync(() async {
          ctrl.setMode(WorkspaceMode.webview);
          await ctrl.setWebViewContentMode(WebViewContentMode.image);
          await ctrl.handleWebviewCapturedImage(
            paneIndex: 0,
            base64Data: base64Encode(paddedPng),
            mimeType: 'image/png',
            isAutoCapture: true,
          );
        });
        await tester.pump();

        Navigator.of(tester.element(find.text('Covering Route'))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(
          find.byKey(const ValueKey('capture_notification_popup')),
          findsNothing,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      },
    );
  });
}
