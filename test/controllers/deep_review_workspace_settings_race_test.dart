import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';

import '../test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('broadcast waits for pending settings navigation before injecting', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp(
      'aistudio_pending_settings_nav_',
    );
    final repo = LibraryRepository(
      databasePathOverride: p.join(tempDir.path, 'test.db'),
      storageDirOverride: Directory(p.join(tempDir.path, 'images')),
    );
    final slowSettings = SlowSettingsService();
    final controller = WorkspaceController(
      settingsService: slowSettings,
      libraryRepository: repo,
      geminiApiService: GeminiApiService(),
      profileManager: WebViewProfileManager(
        supportsMultiAccountOverride: false,
      ),
    );
    addTearDown(() async {
      controller.dispose();
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });
    await controller.initialize();
    controller.setLayout(PaneLayout.single);
    await controller.setWebViewContentMode(WebViewContentMode.image);

    final events = <String>[];
    final loadedUrls = <String>[];
    final fakeWeb = InAppWebViewController.fromPlatform(
      platform: RecordingPlatformInAppWebViewController(
        onLoadUrl: (url) {
          loadedUrls.add(url);
          events.add('load');
        },
        onEvaluateJavascript: (_) {},
        onCallAsyncJavaScript: (body) async {
          if (body.contains('aiStudioBroadcast')) {
            events.add('broadcast');
            return CallAsyncJavaScriptResult(
              value: jsonEncode({
                'promptInjected': true,
                'filesInjected': 0,
                'submitted': false,
                'rateLimited': false,
                'error': null,
              }),
            );
          }
          return null;
        },
      ),
    );
    controller.registerWebController(0, fakeWeb);
    controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

    final saveGate = Completer<void>();
    slowSettings.saveGate = saveGate;

    final modelFuture = controller.setImageModelPreset('gemini-3-pro-image');
    final broadcastFuture = controller.broadcastPromptAndImages(
      prompt: 'pending settings broadcast',
      autoSubmitWebview: false,
    );
    expect(controller.isBroadcasting, isTrue);
    saveGate.complete();
    await Future.wait([modelFuture, broadcastFuture]);

    expect(slowSettings.saveCalls, 1);
    expect(loadedUrls, hasLength(1));
    expect(loadedUrls.single, contains('model=gemini-3-pro-image'));
    expect(
      events.indexOf('broadcast'),
      greaterThan(events.indexOf('load')),
    );
    expect(controller.settings.aiStudioImageUrl, loadedUrls.single);
  });

  test('broadcast waits for pending resolution apply before injecting', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp(
      'aistudio_pending_settings_res_',
    );
    final repo = LibraryRepository(
      databasePathOverride: p.join(tempDir.path, 'test.db'),
      storageDirOverride: Directory(p.join(tempDir.path, 'images')),
    );
    final slowSettings = SlowSettingsService();
    final controller = WorkspaceController(
      settingsService: slowSettings,
      libraryRepository: repo,
      geminiApiService: GeminiApiService(),
      profileManager: WebViewProfileManager(
        supportsMultiAccountOverride: false,
      ),
    );
    addTearDown(() async {
      controller.dispose();
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });
    await controller.initialize();
    controller.setLayout(PaneLayout.single);
    await controller.setWebViewContentMode(WebViewContentMode.image);

    final events = <String>[];
    final fakeWeb = InAppWebViewController.fromPlatform(
      platform: RecordingPlatformInAppWebViewController(
        initialUrl: WebUri(controller.activeAiStudioUrl),
        onLoadUrl: (_) {},
        onEvaluateJavascript: (_) {},
        onCallAsyncJavaScript: (body) async {
          if (body.contains('aiStudioApplyRunSettings')) {
            events.add('runSettings');
            return CallAsyncJavaScriptResult(
              value: jsonEncode({
                'results': {
                  'resolution': {'status': 'applied'},
                  'thinking': {'status': 'applied'},
                  'aspectRatio': {'status': 'applied'},
                },
              }),
            );
          }
          if (body.contains('aiStudioBroadcast')) {
            events.add('broadcast');
            return CallAsyncJavaScriptResult(
              value: jsonEncode({
                'promptInjected': true,
                'filesInjected': 0,
                'submitted': false,
                'rateLimited': false,
                'error': null,
              }),
            );
          }
          return null;
        },
      ),
    );
    controller.registerWebController(0, fakeWeb);
    controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

    final saveGate = Completer<void>();
    slowSettings.saveGate = saveGate;

    final resolutionFuture = controller.setImageResolution(ImageResolution.twoK);
    final broadcastFuture = controller.broadcastPromptAndImages(
      prompt: 'pending resolution broadcast',
      autoSubmitWebview: false,
    );
    expect(controller.isBroadcasting, isTrue);
    saveGate.complete();
    await Future.wait([resolutionFuture, broadcastFuture]);

    expect(events, ['runSettings', 'broadcast']);
    expect(controller.settings.imageResolution, ImageResolution.twoK);
  });

  test(
    'ApiBatchController keeps target and cost overrides when start validation fails',
    () async {
      final batch = ApiBatchController();
      addTearDown(batch.dispose);
      final initialTarget = batch.targetCount;
      expect(batch.maxCostUsd, isNull);

      Future<void> attempt({
        required String? Function() validate,
        required List<int> Function() targets,
      }) {
        return batch.startAutoBatch(
          targetCountOverride: 7,
          maxCostUsdOverride: 5.0,
          isBroadcasting: () => false,
          isApiMode: () => true,
          selectedTargets: targets,
          validateBeforeStart: validate,
          estimateRoundCostUsd: (_) => 0.1,
          setGlobalNotice: (_, {notify = true}) {},
          runRound: (_) async =>
              (successCount: 0, estimatedCostUsd: 0.0, cancelled: false),
        );
      }

      await attempt(validate: () => 'validation failed', targets: () => [0]);
      expect(batch.targetCount, initialTarget);
      expect(batch.maxCostUsd, isNull);

      await attempt(validate: () => null, targets: () => const []);
      expect(batch.targetCount, initialTarget);
      expect(batch.maxCostUsd, isNull);
    },
  );
}
