import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/screens/library_screen.dart';
import 'package:ai_studio_multiple_builder/screens/settings_screen.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/master_prompt_bar.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  testWidgets(
    'SettingsScreen ignores stale logout completion after controller swap',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final logoutStarted = Completer<void>();
      final logoutGate = Completer<void>();
      var clearCookieCalls = 0;

      late Directory tempDir;
      late LibraryRepository repoA;
      late LibraryRepository repoB;

      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        tempDir = await Directory.systemTemp.createTemp('aistudio_deep_logout_');
        repoA = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'a.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'a_imgs')),
        );
        repoB = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'b.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'b_imgs')),
        );
      });

      final profileA = WebViewProfileManager(
        supportsMultiAccountOverride: false,
        clearCookiesOverride: (accountIndex, env) async {
          clearCookieCalls++;
          if (!logoutStarted.isCompleted) logoutStarted.complete();
          await logoutGate.future;
          return true;
        },
      );
      final profileB = WebViewProfileManager(
        supportsMultiAccountOverride: false,
        clearCookiesOverride: (_, _) async => true,
      );
      final ctrlA = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repoA,
        geminiApiService: GeminiApiService(),
        profileManager: profileA,
      );
      final ctrlB = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repoB,
        geminiApiService: GeminiApiService(),
        profileManager: profileB,
      );
      await tester.runAsync(() async {
        await ctrlA.initialize();
        await ctrlB.initialize();
      });
      addTearDown(() async {
        if (!logoutGate.isCompleted) logoutGate.complete();
        ctrlA.dispose();
        ctrlB.dispose();
        await tester.runAsync(() async {
          await repoA.close();
          await repoB.close();
          await deleteTempDirWithRetry(tempDir);
        });
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: ctrlA)),
        ),
      );
      await tester.pumpAndSettle();

      final logoutFinder = find.text('アカウント1 をログアウト');
      await tester.ensureVisible(logoutFinder);
      await tester.pumpAndSettle();
      await tester.tap(logoutFinder);
      await tester.pump();
      await tester.runAsync(
        () => logoutStarted.future.timeout(const Duration(seconds: 3)),
      );
      expect(clearCookieCalls, 1);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: ctrlB)),
        ),
      );
      await tester.pump();
      logoutGate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('ログアウトしました'), findsNothing);
      expect(find.textContaining('ログアウトに失敗'), findsNothing);
      expect(find.textContaining('Cookie 削除に失敗'), findsNothing);
    },
  );

  testWidgets(
    'SettingsScreen surfaces the busy notice instead of cookie failure during single-pane API generation',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final apiGate = Completer<http.Response>();
      var clearCookieCalls = 0;
      late Directory tempDir;
      late LibraryRepository repo;

      final settingsService = SettingsService();
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        tempDir = await Directory.systemTemp.createTemp('aistudio_deep_busy_');
        repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'busy.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'busy_imgs')),
        );
        await settingsService.save(
          const AppSettings(
            defaultMode: WorkspaceMode.api,
            defaultLayout: PaneLayout.single,
            geminiApiKey: 'AIzaLogoutBusyKey',
          ),
        );
      });

      final ctrl = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          maxRetries: 0,
          httpClient: MockClient((_) => apiGate.future),
        ),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
          clearCookiesOverride: (_, _) async {
            clearCookieCalls++;
            return true;
          },
        ),
      );
      await tester.runAsync(() => ctrl.initialize());
      addTearDown(() async {
        if (!apiGate.isCompleted) {
          apiGate.complete(
            http.Response(jsonEncode({'candidates': <dynamic>[]}), 200),
          );
        }
        ctrl.dispose();
        await tester.runAsync(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });
      });

      final regenFuture = ctrl.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'logout during single pane regeneration',
      );
      var waitTicks = 0;
      while (!ctrl.hasActiveApiGeneration && waitTicks < 100) {
        waitTicks++;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(ctrl.hasActiveApiGeneration, isTrue);
      expect(ctrl.isAnyBatchOrBroadcastRunning, isFalse);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: ctrl)),
        ),
      );
      await tester.pumpAndSettle();
      final logoutFinder = find.text('アカウント1 をログアウト');
      await tester.ensureVisible(logoutFinder);
      await tester.pumpAndSettle();
      await tester.tap(logoutFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining('Gemini API 生成中はログアウト'), findsOneWidget);
      expect(find.textContaining('Cookie 削除に失敗'), findsNothing);
      expect(clearCookieCalls, 0);

      apiGate.complete(http.Response(jsonEncode({'candidates': <dynamic>[]}), 200));
      await tester.runAsync(() => regenFuture);
    },
  );

  testWidgets(
    'MasterPromptBar reports skipped missing files when dropped paths do not exist',
    (tester) async {
      late Directory tempDir;
      late LibraryRepository repo;
      late WorkspaceController ctrl;
      final promptController = TextEditingController();
      addTearDown(promptController.dispose);

      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        tempDir = await Directory.systemTemp.createTemp('aistudio_deep_drop_');
        repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'drop.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'drop_imgs')),
        );
        ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        await ctrl.initialize();
      });
      addTearDown(() async {
        ctrl.dispose();
        await tester.runAsync(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MasterPromptBar(
              controller: ctrl,
              promptController: promptController,
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final dropTarget = tester.widget<DropTarget>(find.byType(DropTarget));
      dropTarget.onDragDone?.call(
        DropDoneDetails(
          files: [DropItemFile(p.join(tempDir.path, 'missing_drop.png'))],
          localPosition: Offset.zero,
          globalPosition: Offset.zero,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(find.textContaining('見つからないファイル 1件スキップ'), findsOneWidget);
      expect(ctrl.referenceImages, isEmpty);
    },
  );

  testWidgets(
    'LibraryScreen ignores stale restore completion after controller swap',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final saveGate = Completer<void>();
      late Directory tempDir;
      late LibraryRepository repo;
      late WorkspaceController ctrlA;
      late WorkspaceController ctrlB;
      final slowSettings = SlowSettingsService();

      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        tempDir = await Directory.systemTemp.createTemp(
          'aistudio_deep_restore_',
        );
        repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'restore.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'restore_imgs')),
        );
        final session = await repo.createSession(
          prompt: 'restore target session',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
          aspectRatio: '1:1',
        );
        await repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
        );
        ctrlA = WorkspaceController(
          settingsService: slowSettings,
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        ctrlB = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        await ctrlA.initialize();
        await ctrlB.initialize();
      });
      addTearDown(() async {
        if (!saveGate.isCompleted) saveGate.complete();
        ctrlA.dispose();
        ctrlB.dispose();
        await tester.runAsync(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LibraryScreen(controller: ctrlA)),
        ),
      );
      await tester.pumpAndSettle();

      slowSettings.saveGate = saveGate;
      await tester.tap(find.text('復元'));
      await tester.pump();
      for (var i = 0; i < 100 && slowSettings.saveCalls == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
      expect(slowSettings.saveCalls, 1);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LibraryScreen(controller: ctrlB)),
        ),
      );
      await tester.pump();
      saveGate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('復元しました'), findsNothing);
      expect(ctrlB.lastRestoredPrompt, isEmpty);
      expect(ctrlA.lastRestoredPrompt, 'restore target session');
    },
  );
}
