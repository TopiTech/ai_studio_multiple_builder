import 'dart:async';
import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 2: JS asset bundle preload and fine-grained sub-controllers', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('phase2_test_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'phase2.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('AiStudioJsBridge.preloadAssets loads all 4 external JS assets via rootBundle', () async {
      AiStudioJsBridge.clearAssetCacheForTesting();
      await AiStudioJsBridge.preloadAssets();

      final broadcast = AiStudioJsBridge.buildBroadcastScript(
        prompt: 'asset bundle test',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(broadcast, contains('aiStudioBroadcast'));
      expect(broadcast, contains('asset bundle test'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 1,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('aiStudioInstallImageObserver'));

      final runSettings = AiStudioJsBridge.buildApplyRunSettingsScript(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
      );
      expect(runSettings, contains('aiStudioApplyRunSettings'));

      final statusCheck = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: SelectorConfig.defaults,
      );
      expect(statusCheck, contains('aiStudioCheckPaneStatus'));
    });

    test('JS bridge assets enforce visibility, disabled, mime, and post-submit reset guards', () async {
      AiStudioJsBridge.clearAssetCacheForTesting();
      await AiStudioJsBridge.preloadAssets();

      final broadcast = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'guard check',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(broadcast, contains('if (!el || !el.isConnected) return false;'));
      expect(broadcast, contains('if (!report.submitted) {\n        window.__aiStudioMultiLastSubmitAt = null;\n      }'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('blob.size === 0 || blob.size > 50 * 1024 * 1024'));
      expect(observer, contains('prunePendingLoads()'));

      final runSettings = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
      );
      expect(
        runSettings,
        contains("if (tag === 'MAT-BUTTON-TOGGLE-GROUP' || role === 'radiogroup') {\n      if (isControlDisabled(ctrl)) return { status: 'disabled' };"),
      );
    });

    test('LibraryController, HeadlessBatchController, and WebViewCoordinator fire isolated notifications', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      var libraryTicks = 0;
      var headlessTicks = 0;
      var webViewTicks = 0;
      var workspaceTicks = 0;

      controller.library.addListener(() => libraryTicks++);
      controller.headlessBatch.addListener(() => headlessTicks++);
      controller.webView.addListener(() => webViewTicks++);
      controller.addListener(() => workspaceTicks++);

      controller.setHeadlessAutoBatchTargetCount(16);
      expect(headlessTicks, 1);
      expect(libraryTicks, 0);
      expect(webViewTicks, 0);
      expect(workspaceTicks, 1);

      controller.updateWebPaneLoading(0, true, url: 'https://aistudio.google.com/prompts/new_chat');
      expect(webViewTicks, 1);
      expect(headlessTicks, 1);
      expect(libraryTicks, 0);
      expect(workspaceTicks, 2);

      await controller.setLibraryFilters(searchQuery: 'cyberpunk');
      expect(libraryTicks, greaterThanOrEqualTo(1));
      expect(headlessTicks, 1);
      expect(webViewTicks, 1);
    });

    test('LibraryController.loadSessionById retries past stale cache when a concurrent mutation commits during DB read', () async {
      final spyRepo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'lib_retry.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'lib_retry_imgs')),
      );
      addTearDown(spyRepo.close);

      final library = LibraryController(repository: spyRepo);
      addTearDown(library.dispose);

      // Seed session with 0 images into both DB and LibraryController's in-memory cache.
      final session = await library.createSession(
        prompt: 'stale cache race',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      expect(library.findSessionById(session.id)?.images, isEmpty);

      // Intercept first getSessionById so a concurrent persistImageBytes bumps _libraryMutationSeq mid-flight.
      final gate = Completer<void>();
      spyRepo.getSessionByIdGate = gate;

      final loadFuture = library.loadSessionById(session.id);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Commit an image while loadSessionById is waiting inside attempt 0, bumping _libraryMutationSeq.
      await library.persistImageBytes(
        sessionId: session.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      spyRepo.getSessionByIdGate = null;
      gate.complete();

      final loaded = await loadFuture;
      expect(loaded, isNotNull);
      expect(loaded!.images, hasLength(1));
      expect(library.findSessionById(session.id)?.images, hasLength(1));
    });
  });
}
