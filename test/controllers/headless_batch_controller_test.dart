import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/screens/home_screen.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/generation_settings_bar.dart';
import 'package:ai_studio_multiple_builder/widgets/master_prompt_bar.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helpers.dart';

void main() {
  group('Headless mode, global model, resolution and thinking settings', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_headless_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('persists resolution, thinking, and headless mode', () async {
      final service = SettingsService();
      await service.save(
        const AppSettings(
          imageResolution: ImageResolution.fourK,
          thinkingLevel: ThinkingLevel.high,
          headlessMode: true,
        ),
      );

      final loaded = await service.load();
      expect(loaded.imageResolution, ImageResolution.fourK);
      expect(loaded.thinkingLevel, ThinkingLevel.high);
      expect(loaded.headlessMode, isTrue);
    });

    test('model presets normalize resolution and thinking support', () {
      final nano3 = GeminiImageModelPreset.findByModelId(
        'gemini-nano-banana-3',
      );
      final nano = GeminiImageModelPreset.findByModelId(
        'gemini-nano-banana-2.1',
      );
      final pro = GeminiImageModelPreset.findByModelId('gemini-3-pro-image');
      final legacy = GeminiImageModelPreset.findByModelId(
        'gemini-2.5-flash-image',
      );

      expect(nano3, isNotNull);
      expect(nano, isNotNull);
      expect(pro, isNotNull);
      expect(legacy, isNotNull);
      expect(
        nano3!.normalizeResolution(ImageResolution.eightK),
        ImageResolution.eightK,
      );
      expect(
        nano!.normalizeResolution(ImageResolution.eightK),
        ImageResolution.oneK,
      );
      expect(
        nano.normalizeResolution(ImageResolution.fourK),
        ImageResolution.fourK,
      );
      expect(pro!.supportsThinking, isFalse);
      expect(pro.thinkingApiValue(ThinkingLevel.high), isNull);
      expect(
        legacy!.normalizeResolution(ImageResolution.fourK),
        ImageResolution.oneK,
      );
      expect(legacy.supportedThinkingLevels, isEmpty);
    });

    test('headless mode keeps four runtime panes in WebView mode only', () async {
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

      controller.setLayout(PaneLayout.single);
      expect(controller.activePaneCount, 1);

      await controller.setHeadlessMode(true);
      expect(controller.settings.headlessMode, isTrue);
      expect(controller.isHeadlessActive, isTrue);
      expect(controller.activePaneCount, 4);
      expect(controller.targetPanes, [true, true, true, true]);
      expect(controller.visiblePanesForAccount(0), <int>[0, 1, 2, 3]);
      controller.setFocusedPaneIndex(3);
      expect(controller.focusedPaneIndex, 3);

      // API mode still follows the visible grid layout.
      controller.setMode(WorkspaceMode.api);
      expect(controller.isHeadlessActive, isFalse);
      expect(controller.activePaneCount, 1);
      expect(controller.focusedPaneIndex, 0);

      await controller.setHeadlessMode(false);
      expect(controller.settings.headlessMode, isFalse);
    });

    test('disabling headless clamps focus to the active layout count', () async {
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

      controller.setLayout(PaneLayout.dual);
      await controller.setHeadlessMode(true);
      controller.setFocusedPaneIndex(3);
      expect(controller.focusedPaneIndex, 3);

      await controller.setHeadlessMode(false);
      expect(controller.isHeadlessActive, isFalse);
      expect(controller.activePaneCount, 2);
      expect(controller.focusedPaneIndex, 0);
    });

    test('setImageModelPreset updates the AI Studio URL and clamps settings', () async {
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

      await controller.setImageResolution(ImageResolution.fourK);
      await controller.setImageModelPreset('gemini-3-pro-image');

      expect(controller.settings.effectiveApiModelId, 'gemini-3-pro-image');
      expect(controller.settings.customApiModelId, isEmpty);
      expect(
        AppSettings.imageModelIdFromUrl(controller.settings.aiStudioImageUrl),
        'gemini-3-pro-image',
      );
      expect(controller.settings.effectiveThinkingLevel, ThinkingLevel.high);
      expect(controller.settings.effectiveThinkingLevelApiValue, isNull);

      await controller.setImageModelPreset('gemini-2.5-flash-image');
      expect(
        controller.settings.effectiveImageResolution,
        ImageResolution.oneK,
      );
      expect(controller.settings.effectiveImageSizeApiValue, '1K');
      expect(controller.settings.effectiveThinkingLevelApiValue, isNull);
    });

    test('GeminiApiService sends imageSize and thinkingLevel, omitting nulls', () async {
      final bodies = <Map<String, dynamic>>[];
      final MockClient mockClient = MockClient((request) async {
        bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(
          jsonEncode({'candidates': <dynamic>[]}),
          200,
        );
      });
      final service = GeminiApiService(httpClient: mockClient);

      await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '16:9',
        imageSize: '4K',
        thinkingLevel: 'high',
      );
      final config =
          bodies.single['generationConfig'] as Map<String, dynamic>;
      final imageConfig = config['imageConfig'] as Map<String, dynamic>;
      expect(imageConfig['aspectRatio'], '16:9');
      expect(imageConfig['imageSize'], '4K');
      final thinkingConfig = config['thinkingConfig'] as Map<String, dynamic>;
      expect(thinkingConfig['thinkingLevel'], 'HIGH');

      await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: 'auto',
      );
      final plainConfig =
          bodies.last['generationConfig'] as Map<String, dynamic>;
      expect(plainConfig.containsKey('imageConfig'), isFalse);
      expect(plainConfig.containsKey('thinkingConfig'), isFalse);

      await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
        imageSize: '2K',
        thinkingLevel: 'minimal',
      );
      final minimalConfig =
          bodies.last['generationConfig'] as Map<String, dynamic>;
      expect(
        (minimalConfig['thinkingConfig'] as Map<String, dynamic>)['thinkingLevel'],
        'MINIMAL',
      );
    });

    testWidgets(
      'GenerationSettingsBar exposes model, resolution, thinking, and aspect pickers',
      (tester) async {
        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(controller.dispose);
        await tester.runAsync(() async {
          await controller.initialize();
          controller.setMode(WorkspaceMode.api);
        });

        try {
          await tester.binding.setSurfaceSize(const Size(360, 740));
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: GenerationSettingsBar(controller: controller),
              ),
            ),
          );
          await tester.pump();

          expect(find.textContaining('Nano Banana 3'), findsOneWidget);
          expect(find.textContaining('解像度'), findsOneWidget);
          expect(find.textContaining('思考'), findsOneWidget);
          expect(find.textContaining('比率'), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
        } finally {
          await tester.binding.setSurfaceSize(null);
        }
      },
    );
  });

  group('Feature batch: reload prevention, rate-limit, reload sync, Ctrl+Enter, headless auto-batch', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_feat_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'feat.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('HomeScreen preserves WorkspaceScreen state across compact tab navigation without recreating tree', (tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
        controller.setMode(WorkspaceMode.api);
      });

      await tester.pumpWidget(
        MaterialApp(home: HomeScreen(controller: controller)),
      );
      await tester.pump();

      await tester.enterText(find.byType(TextField).first, 'keep-across-tabs');
      await tester.pump();

      // Switch to Library tab, then Settings tab, then back to Workspace tab.
      await tester.tap(find.text('画像ライブラリ'));
      await tester.pump();
      await tester.tap(find.text('設定'));
      await tester.pump();
      await tester.tap(find.text('ワークスペース'));
      await tester.pump();

      expect(find.text('keep-across-tabs'), findsOneWidget);
    });

    test('GeminiApiService retries HTTP 429 with backoff and reports status, does not retry 403', () async {
      var attempts = 0;
      final statuses = <String>[];
      final mockClient = MockClient((request) async {
        if (request.url.path.contains('forbidden-model')) {
          attempts++;
          return http.Response(
            jsonEncode({'error': {'message': 'API key not permitted'}}),
            403,
          );
        }
        attempts++;
        if (attempts == 1) {
          return http.Response(
            jsonEncode({'error': {'message': 'Rate limit exceeded'}}),
            429,
            headers: {'retry-after': '0'},
          );
        }
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {
                        'mimeType': 'image/png',
                        'data': base64Encode(valid1x1Png),
                      },
                    },
                  ],
                },
              },
            ],
          }),
          200,
        );
      });

      final service = GeminiApiService(
        httpClient: mockClient,
        maxRetries: 2,
        baseRetryDelayMs: 50,
      );
      addTearDown(service.dispose);

      final okRes = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'test-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'retry test',
        referenceImages: const [],
        aspectRatio: '1:1',
        onStatusUpdate: statuses.add,
      );
      expect(okRes.isSuccess, isTrue);
      expect(attempts, 2);
      expect(statuses.any((s) => s.contains('レート制限(429)')), isTrue);

      attempts = 0;
      final forbiddenRes = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'test-key',
        modelId: 'forbidden-model',
        prompt: 'forbidden test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(forbiddenRes.isSuccess, isFalse);
      expect(attempts, 1);
      expect(forbiddenRes.errorMessage, contains('アクセス制限/権限エラー (403)'));
    });

    testWidgets('GenerationSettingsBar places 全画面 画像生成 button below and openAllPanesToAiStudio auto-applies run settings', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
        controller.setLayout(PaneLayout.single);
        await controller.setWebViewContentMode(WebViewContentMode.image);
        await controller.updateSettings(
          controller.settings.copyWith(
            imageResolution: ImageResolution.twoK,
            thinkingLevel: ThinkingLevel.high,
            aspectRatio: '16:9',
          ),
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: GenerationSettingsBar(controller: controller)),
        ),
      );
      await tester.pump();
      expect(find.text('全画面 画像生成'), findsOneWidget);

      final loadedUrls = <String>[];
      final asyncBodies = <String>[];
      final fakeWeb = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: loadedUrls.add,
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
            asyncBodies.add(body);
            return CallAsyncJavaScriptResult(
              value: jsonEncode({
                'panelFound': true,
                'openedByScript': false,
                'results': {
                  'resolution': {'status': 'applied'},
                  'thinkingLevel': {'status': 'applied'},
                  'aspectRatio': {'status': 'applied'},
                },
                'error': null,
              }),
            );
          },
        ),
      );
      controller.registerWebController(0, fakeWeb);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

      await tester.runAsync(() async {
        await controller.openAllPanesToAiStudio();
        for (var i = 0; i < 60 && asyncBodies.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      });

      expect(loadedUrls, isNotEmpty);
      expect(
        asyncBodies.any(
          (b) => b.contains('"resolution":"2K"') &&
              b.contains('"thinkingLevel":"high"') &&
              b.contains('"aspectRatio":"16:9"'),
        ),
        isTrue,
      );
    });

    testWidgets('MasterPromptBar triggers broadcast on Ctrl+Enter and not on plain Enter', (tester) async {
      var apiCalls = 0;
      final mockClient = MockClient((request) async {
        apiCalls++;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {
                        'mimeType': 'image/png',
                        'data': base64Encode(valid1x1Png),
                      },
                    },
                  ],
                },
              },
            ],
          }),
          200,
        );
      });
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(httpClient: mockClient),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.single);
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'test-key'),
        );
      });

      final promptCtrl = TextEditingController(text: 'ctrl enter test');
      addTearDown(promptCtrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MasterPromptBar(
              controller: controller,
              promptController: promptCtrl,
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byType(TextField));
      await tester.pump();

      // Plain Enter should NOT broadcast.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(apiCalls, 0);

      // Ctrl+Enter SHOULD broadcast.
      await tester.runAsync(() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      expect(apiCalls, 1);
    });

    test('WorkspaceController headless auto-batch loops until target count and rejects non-headless', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);

      // Non-headless mode must reject.
      await controller.startHeadlessAutoBatch(
        prompt: 'auto batch prompt',
        targetCount: 3,
      );
      expect(controller.lastGlobalNotice, contains('ヘッドレスモード専用'));

      // Enable headless mode and register 2 panes (target panes 0,1 only).
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      // Build a valid >1KB PNG payload so handleWebviewCapturedImage accepts it.
      final largeBytes = Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      var submitCalls = 0;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeWeb = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                submitCalls++;
                unawaited(
                  Future<void>.delayed(const Duration(milliseconds: 20)).then(
                    (_) async {
                      await controller.handleWebviewCapturedImage(
                        paneIndex: idx,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      );
                    },
                  ),
                );
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': false,
                  'rateLimited': false,
                  'errorText': null,
                  'imageCount': 1,
                }),
              );
            },
          ),
        );
        controller.registerWebController(idx, fakeWeb);
        controller.updateWebPaneVisitedUrl(idx, controller.activeAiStudioUrl);
      }

      await controller.startHeadlessAutoBatch(
        prompt: 'same prompt every round',
        targetCount: 3,
        pollIntervalMs: 30,
        roundTimeoutMs: 5000,
        postResetDelayMs: 20,
      );

      expect(controller.isHeadlessAutoBatchRunning, isFalse);
      expect(controller.headlessAutoBatchGeneratedCount, 3);
      expect(controller.headlessAutoBatchRound, 2);
      expect(submitCalls, 3); // Round 1: 2 panes, Round 2: 1 pane (remaining=1)
      expect(controller.sessions.length, 1);
      expect(controller.sessions.first.images.length, 3);
    });
  });

  group('Headless auto-batch capture synchronization', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_headless_sync_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'sync_test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('AiStudioJsBridge exposes capture progress and status check fields', () {
      final broadcast = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'test',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(broadcast, contains('window.__aiStudioMultiCapturedSinceSubmit = 0;'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
        requirePostSubmit: true,
        resetPostSubmit: true,
      );
      expect(observer, contains('window.__aiStudioMultiGetCaptureStatus'));
      expect(observer, contains('window.__aiStudioMultiScanInProgress'));
      expect(observer, contains('window.__aiStudioMultiPendingLoadSet'));
      expect(observer, contains('window.__aiStudioMultiDebouncePending'));

      final statusCheck = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: SelectorConfig.defaults,
      );
      expect(statusCheck, contains('isCapturing'));
      expect(statusCheck, contains('uncapturedCount'));
      expect(statusCheck, contains('inFlightCount'));
      expect(statusCheck, contains('capturedSinceSubmit'));
    });

    test('waits for JS isCapturing and uncapturedCount on all panes before reloading for next turn', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      var submitCount = 0;
      var pane1StatusChecksInRound1 = 0;
      var round1ReloadedBeforePane1Captured = false;
      var pane1CapturedInRound1 = false;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (url) {
              if (!pane1CapturedInRound1) {
                round1ReloadedBeforePane1Captured = true;
              }
              loadedUrls.add('$idx:$url');
            },
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                submitCount++;
                final round = controller.headlessAutoBatchRound;
                if (idx == 0 || round > 1) {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 10)).then((_) async {
                      await controller.handleWebviewCapturedImage(
                        paneIndex: idx,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      );
                    }),
                  );
                }
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }

              if (idx == 1 && controller.headlessAutoBatchRound == 1 && !pane1CapturedInRound1) {
                pane1StatusChecksInRound1++;
                if (pane1StatusChecksInRound1 < 8) {
                  // Simulate generation stopped while JS observer is still settling/fetching.
                  return CallAsyncJavaScriptResult(
                    value: jsonEncode({
                      'isGenerating': false,
                      'isCapturing': pane1StatusChecksInRound1 <= 5,
                      'uncapturedCount': pane1StatusChecksInRound1 <= 7 ? 1 : 0,
                      'inFlightCount': pane1StatusChecksInRound1 == 5 ? 1 : 0,
                      'capturedSinceSubmit': 0,
                      'rateLimited': false,
                      'errorText': null,
                      'imageCount': 1,
                    }),
                  );
                }
                pane1CapturedInRound1 = true;
                unawaited(
                  controller.handleWebviewCapturedImage(
                    paneIndex: 1,
                    base64Data: largeB64,
                    mimeType: 'image/png',
                    isAutoCapture: true,
                  ),
                );
              }

              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': false,
                  'isCapturing': false,
                  'uncapturedCount': 0,
                  'inFlightCount': 0,
                  'capturedSinceSubmit': 1,
                  'rateLimited': false,
                  'errorText': null,
                  'imageCount': 1,
                }),
              );
            },
          ),
        );
        controller.registerWebController(idx, fakeCtrl);
        controller.updateWebPaneVisitedUrl(idx, controller.activeAiStudioUrl);
      }

      await controller.startHeadlessAutoBatch(
        prompt: 'wait for all captures',
        targetCount: 4,
        pollIntervalMs: 25,
        roundTimeoutMs: 5000,
        postResetDelayMs: 10,
      );

      expect(round1ReloadedBeforePane1Captured, isFalse);
      expect(pane1CapturedInRound1, isTrue);
      expect(pane1StatusChecksInRound1, greaterThanOrEqualTo(8));
      expect(controller.headlessAutoBatchGeneratedCount, 4);
      expect(controller.headlessAutoBatchRound, 2);
      expect(submitCount, 4);
      expect(loadedUrls.length, 2);
    });

    test('waits for in-flight Dart image save before reloading panes for next round', () async {
      final gatedRepo = GatedImageSaveRepository(
        databasePathOverride: p.join(tempDir.path, 'gated.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'gated_images')),
      );
      addTearDown(gatedRepo.close);

      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: gatedRepo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      final pane1Gate = Completer<void>();
      final pane1SaveStarted = Completer<void>();
      var pane1Triggered = false;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (url) => loadedUrls.add('$idx:$url'),
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                final round = controller.headlessAutoBatchRound;
                if (idx == 1 && round == 1 && !pane1Triggered) {
                  pane1Triggered = true;
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 10)).then((_) async {
                      gatedRepo.savedSignal = pane1SaveStarted;
                      gatedRepo.saveGate = pane1Gate;
                      await controller.handleWebviewCapturedImage(
                        paneIndex: 1,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      );
                    }),
                  );
                } else {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 10)).then((_) async {
                      await controller.handleWebviewCapturedImage(
                        paneIndex: idx,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      );
                    }),
                  );
                }
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': false,
                  'isCapturing': false,
                  'uncapturedCount': 0,
                  'inFlightCount': 0,
                  'rateLimited': false,
                  'errorText': null,
                  'imageCount': 1,
                }),
              );
            },
          ),
        );
        controller.registerWebController(idx, fakeCtrl);
        controller.updateWebPaneVisitedUrl(idx, controller.activeAiStudioUrl);
      }

      final batchFuture = controller.startHeadlessAutoBatch(
        prompt: 'gated save test',
        targetCount: 4,
        pollIntervalMs: 25,
        roundTimeoutMs: 5000,
        postResetDelayMs: 10,
      );

      await pane1SaveStarted.future;
      // Wait multiple poll cycles while Dart save is still gated.
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(loadedUrls, isEmpty);
      expect(controller.headlessAutoBatchRound, 1);

      gatedRepo.saveGate = null;
      gatedRepo.savedSignal = null;
      pane1Gate.complete();

      await batchFuture;
      expect(controller.headlessAutoBatchGeneratedCount, 4);
      expect(controller.headlessAutoBatchRound, 2);
      expect(loadedUrls.length, 2);
    });

    test('capture wakeup on pane 0 does not exhaust wall-clock idle window on slow pane 1', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      var submitCalls = 0;

      for (var paneIndex = 0; paneIndex < 3; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (url) => loadedUrls.add('$idx:$url'),
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                submitCalls++;
                final round = controller.headlessAutoBatchRound;
                final delayMs = (round == 1 && idx == 2)
                    ? 140
                    : (idx == 0 ? 15 : 35);
                unawaited(
                  Future<void>.delayed(Duration(milliseconds: delayMs)).then((_) async {
                    await controller.handleWebviewCapturedImage(
                      paneIndex: idx,
                      base64Data: largeB64,
                      mimeType: 'image/png',
                      isAutoCapture: true,
                    );
                  }),
                );
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': false,
                  'isCapturing': false,
                  'uncapturedCount': 0,
                  'inFlightCount': 0,
                  'rateLimited': false,
                  'errorText': null,
                  'imageCount': 0,
                }),
              );
            },
          ),
        );
        controller.registerWebController(idx, fakeCtrl);
        controller.updateWebPaneVisitedUrl(idx, controller.activeAiStudioUrl);
      }

      await controller.startHeadlessAutoBatch(
        prompt: 'wall clock idle check',
        targetCount: 6,
        pollIntervalMs: 40,
        roundTimeoutMs: 5000,
        postResetDelayMs: 10,
      );

      expect(controller.headlessAutoBatchGeneratedCount, 6);
      expect(controller.headlessAutoBatchRound, 2);
      expect(submitCalls, 6);
      expect(loadedUrls.length, 3);
    });

    test('waits for capture without resetting panes even after >10 idle status polls', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      var pane1StatusChecksInRound1 = 0;
      var pane1CapturedInRound1 = false;
      var reloadedBeforePane1Captured = false;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (url) {
              if (!pane1CapturedInRound1) {
                reloadedBeforePane1Captured = true;
              }
              loadedUrls.add('$idx:$url');
            },
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                final round = controller.headlessAutoBatchRound;
                if (idx == 0 || round > 1) {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 10)).then(
                      (_) => controller.handleWebviewCapturedImage(
                        paneIndex: idx,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      ),
                    ),
                  );
                } else {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 350)).then(
                      (_) async {
                        pane1CapturedInRound1 = true;
                        await controller.handleWebviewCapturedImage(
                          paneIndex: 1,
                          base64Data: largeB64,
                          mimeType: 'image/png',
                          isAutoCapture: true,
                        );
                      },
                    ),
                  );
                }
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }
              if (idx == 1 && controller.headlessAutoBatchRound == 1 && !pane1CapturedInRound1) {
                pane1StatusChecksInRound1++;
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': false,
                  'isCapturing': false,
                  'uncapturedCount': 0,
                  'inFlightCount': 0,
                  'rateLimited': false,
                  'errorText': null,
                  'imageCount': 0,
                }),
              );
            },
          ),
        );
        controller.registerWebController(idx, fakeCtrl);
        controller.updateWebPaneVisitedUrl(idx, controller.activeAiStudioUrl);
      }

      await controller.startHeadlessAutoBatch(
        prompt: 'wait beyond 10 idle polls',
        targetCount: 4,
        pollIntervalMs: 25,
        roundTimeoutMs: 2000,
        postResetDelayMs: 10,
      );

      expect(reloadedBeforePane1Captured, isFalse);
      expect(pane1CapturedInRound1, isTrue);
      expect(pane1StatusChecksInRound1, greaterThanOrEqualTo(10));
      expect(controller.headlessAutoBatchGeneratedCount, 4);
      expect(controller.headlessAutoBatchRound, 2);
      expect(loadedUrls.length, 2);
    });

    test('does not reset panes or advance round when round times out with uncaptured panes', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (url) => loadedUrls.add('$idx:$url'),
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                if (idx == 0) {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 10)).then(
                      (_) => controller.handleWebviewCapturedImage(
                        paneIndex: 0,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      ),
                    ),
                  );
                }
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': false,
                  'isCapturing': false,
                  'uncapturedCount': 0,
                  'inFlightCount': 0,
                  'rateLimited': false,
                  'errorText': null,
                  'imageCount': 0,
                }),
              );
            },
          ),
        );
        controller.registerWebController(idx, fakeCtrl);
        controller.updateWebPaneVisitedUrl(idx, controller.activeAiStudioUrl);
      }

      await controller.startHeadlessAutoBatch(
        prompt: 'timeout without reset',
        targetCount: 4,
        pollIntervalMs: 25,
        roundTimeoutMs: 250,
        postResetDelayMs: 10,
      );

      expect(loadedUrls, isEmpty);
      expect(controller.headlessAutoBatchRound, 1);
      expect(controller.headlessAutoBatchGeneratedCount, 1);
      expect(controller.lastGlobalNotice, contains('画面をリセットせず'));
    });

    test('extends round deadline while pane is actively generating or capturing', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      var pane1CapturedInRound1 = false;
      var reloadedBeforePane1Captured = false;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (url) {
              if (!pane1CapturedInRound1) {
                reloadedBeforePane1Captured = true;
              }
              loadedUrls.add('$idx:$url');
            },
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                final round = controller.headlessAutoBatchRound;
                if (idx == 0 || round > 1) {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 10)).then(
                      (_) => controller.handleWebviewCapturedImage(
                        paneIndex: idx,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      ),
                    ),
                  );
                } else {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 350)).then(
                      (_) async {
                        pane1CapturedInRound1 = true;
                        await controller.handleWebviewCapturedImage(
                          paneIndex: 1,
                          base64Data: largeB64,
                          mimeType: 'image/png',
                          isAutoCapture: true,
                        );
                      },
                    ),
                  );
                }
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': idx == 1 && controller.headlessAutoBatchRound == 1 && !pane1CapturedInRound1,
                  'isCapturing': false,
                  'uncapturedCount': 0,
                  'inFlightCount': 0,
                  'rateLimited': false,
                  'errorText': null,
                  'imageCount': 0,
                }),
              );
            },
          ),
        );
        controller.registerWebController(idx, fakeCtrl);
        controller.updateWebPaneVisitedUrl(idx, controller.activeAiStudioUrl);
      }

      await controller.startHeadlessAutoBatch(
        prompt: 'extend deadline while generating',
        targetCount: 4,
        pollIntervalMs: 25,
        roundTimeoutMs: 250,
        postResetDelayMs: 10,
      );

      expect(reloadedBeforePane1Captured, isFalse);
      expect(pane1CapturedInRound1, isTrue);
      expect(controller.headlessAutoBatchGeneratedCount, 4);
      expect(controller.headlessAutoBatchRound, 2);
      expect(loadedUrls.length, 2);
    });

    test('handles partial pane error without resetting pending healthy pane, and stops without reset when all panes error', () async {
      // Sub-case A: pane 0 errors, pane 1 captures after 180ms -> waits for pane 1 before Round 2.
      final controllerA = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controllerA.dispose);
      await controllerA.initialize();
      await controllerA.setWebViewContentMode(WebViewContentMode.image);
      await controllerA.setHeadlessMode(true);
      controllerA.toggleTargetPane(2);
      controllerA.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrlsA = <String>[];
      var pane1CapturedInRound1 = false;
      var reloadedBeforePane1Captured = false;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controllerA.activeAiStudioUrl),
            onLoadUrl: (url) {
              if (!pane1CapturedInRound1) {
                reloadedBeforePane1Captured = true;
              }
              loadedUrlsA.add('$idx:$url');
            },
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                final round = controllerA.headlessAutoBatchRound;
                if (round > 1) {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 10)).then(
                      (_) => controllerA.handleWebviewCapturedImage(
                        paneIndex: idx,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      ),
                    ),
                  );
                } else if (idx == 1) {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 180)).then(
                      (_) async {
                        pane1CapturedInRound1 = true;
                        await controllerA.handleWebviewCapturedImage(
                          paneIndex: 1,
                          base64Data: largeB64,
                          mimeType: 'image/png',
                          isAutoCapture: true,
                        );
                      },
                    ),
                  );
                }
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': false,
                  'isCapturing': false,
                  'uncapturedCount': 0,
                  'inFlightCount': 0,
                  'rateLimited': false,
                  'errorText': (idx == 0 && controllerA.headlessAutoBatchRound == 1)
                      ? 'Generation failed'
                      : null,
                  'imageCount': 0,
                }),
              );
            },
          ),
        );
        controllerA.registerWebController(idx, fakeCtrl);
        controllerA.updateWebPaneVisitedUrl(idx, controllerA.activeAiStudioUrl);
      }

      await controllerA.startHeadlessAutoBatch(
        prompt: 'partial error test',
        targetCount: 3,
        pollIntervalMs: 25,
        roundTimeoutMs: 2000,
        postResetDelayMs: 10,
      );

      expect(reloadedBeforePane1Captured, isFalse);
      expect(pane1CapturedInRound1, isTrue);
      expect(controllerA.headlessAutoBatchGeneratedCount, 3);
      expect(controllerA.headlessAutoBatchRound, 2);
      expect(loadedUrlsA.length, 2);

      // Sub-case B: all panes error with 0 captures -> stops without resetting panes.
      final controllerB = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controllerB.dispose);
      await controllerB.initialize();
      await controllerB.setWebViewContentMode(WebViewContentMode.image);
      await controllerB.setHeadlessMode(true);
      controllerB.toggleTargetPane(2);
      controllerB.toggleTargetPane(3);

      final loadedUrlsB = <String>[];
      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controllerB.activeAiStudioUrl),
            onLoadUrl: (url) => loadedUrlsB.add('$idx:$url'),
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'isGenerating': false,
                  'isCapturing': false,
                  'uncapturedCount': 0,
                  'inFlightCount': 0,
                  'rateLimited': false,
                  'errorText': 'Generation failed',
                  'imageCount': 0,
                }),
              );
            },
          ),
        );
        controllerB.registerWebController(idx, fakeCtrl);
        controllerB.updateWebPaneVisitedUrl(idx, controllerB.activeAiStudioUrl);
      }

      await controllerB.startHeadlessAutoBatch(
        prompt: 'all error test',
        targetCount: 4,
        pollIntervalMs: 25,
        roundTimeoutMs: 2000,
        postResetDelayMs: 10,
      );

      expect(loadedUrlsB, isEmpty);
      expect(controllerB.headlessAutoBatchRound, 1);
      expect(controllerB.headlessAutoBatchGeneratedCount, 0);
      expect(controllerB.lastGlobalNotice, contains('画面をリセットせず'));
    });

    test('HeadlessBatchController blocks concurrent restart while cleanup restores observers and notifies promptly', () async {
      final batch = HeadlessBatchController();
      addTearDown(batch.dispose);

      final observerRestoreGate = Completer<void>();
      var installObserverCalls = 0;
      var runCount = 0;
      var runningStatesObserved = <bool>[];
      batch.addListener(() {
        runningStatesObserved.add(batch.isRunning);
      });

      final fakeCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
            runCount++;
            // Simulate capture callback succeeding right during broadcast.
            final token = batch.snapshotCaptureBatchToken();
            batch.recordCapturedImage(
              paneIndex: 0,
              captureRunSeq: token.$1,
              captureRound: token.$2,
              remainingInBatch: 0,
            );
            return CallAsyncJavaScriptResult(
              value: jsonEncode({
                'filesInjected': 0,
                'promptInjected': true,
                'submitted': true,
                'submitMethod': 'button.click',
                'rateLimited': false,
                'error': null,
              }),
            );
          },
        ),
      );

      final adapter = HeadlessBatchWebViewAdapter(
        controllerForPane: (paneIndex) => paneIndex == 0 ? fakeCtrl : null,
        isPaneWebLoading: (_) => false,
        setPaneStatusMessage: (_, __, {notify = true}) {},
        checkPaneOriginRejection: (_, __) async => null,
        installObserverOnPane: (
          paneIndex, {
          bool forceConfigUpdate = false,
          bool resetPostSubmit = false,
        }) async {
          installObserverCalls++;
          // Trigger waiting restore gate on final observer restore (installObserverCalls == 2).
          if (installObserverCalls == 2) {
            await observerRestoreGate.future;
          }
        },
        applyRunSettingsForBatch: (_) async => true,
        inspectPaneGenerationStatus: (_) async => null,
        triggerPaneAutoScanQuietly: (_, {bool installObserver = true}) async {},
        parseJsReport: (raw) =>
            raw is String ? jsonDecode(raw) as Map<String, dynamic> : null,
        prepareBatchSession: ({
          required prompt,
          required referenceImagePaths,
          required aspectRatio,
        }) {},
        computeBroadcastDelays: ({
          required targets,
          required staggerEnabled,
          required intervalMs,
        }) => {for (final t in targets) t: 0},
        computeWebviewExtraSubmitDelays: ({
          required targets,
          required accountForPane,
        }) => {for (final t in targets) t: 0},
        accountIndexForPane: (_) => 0,
        targetUrlForPane: (_) => 'https://aistudio.google.com/prompts/new_chat',
      );

      Future<void> launchBatch() => batch.startAutoBatch(
            prompt: 'cleanup race check',
            targetCount: 1,
            pollIntervalMs: 10,
            roundTimeoutMs: 1000,
            postResetDelayMs: 10,
            isBroadcasting: () => false,
            isHeadlessActive: () => true,
            isWebViewImageMode: () => true,
            activeAiStudioUrl: () => AppSettings.defaultAiStudioImageUrl,
            currentSettings: () => const AppSettings(headlessMode: true),
            currentReferenceImages: () => const [],
            selectedVisiblePaneIndices: () => const [0],
            pendingSettingsMutation: () => null,
            setGlobalNotice: (_, {notify = true}) {},
            refreshLibrary: () async {},
            webAdapter: adapter,
          );

      final firstRun = launchBatch();
      for (var i = 0; i < 40 && installObserverCalls < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(installObserverCalls, 2);
      // Prompt listener update has already observed isRunning -> false before observerRestoreGate completes.
      expect(batch.isRunning, isFalse);
      expect(batch.isCleaningUp, isTrue);
      expect(runningStatesObserved, containsAllInOrder([true, false]));

      // Re-entering startAutoBatch while isCleaningUp is true must be blocked.
      await launchBatch();
      expect(runCount, 1);

      observerRestoreGate.complete();
      await firstRun;
      expect(batch.isCleaningUp, isFalse);
    });

    test('HeadlessBatchController rejects stale beginInFlightSave tokens, notifies on recordCapturedImage, and resets panes with per-pane target URLs', () async {
      final batch = HeadlessBatchController();
      addTearDown(batch.dispose);

      var listenerTicks = 0;
      batch.addListener(() => listenerTicks++);

      // Not running -> rejected without leaking counts.
      expect(
        batch.beginInFlightSave(
          paneIndex: 0,
          captureRunSeq: 1,
          captureRound: 1,
        ),
        isFalse,
      );
      expect(batch.hasAnyInFlightSave, isFalse);

      final loadedUrls = <int, List<String>>{0: [], 1: []};
      InAppWebViewController makeFakeController(int paneIndex) {
        return InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            onLoadUrl: (url) {
              loadedUrls[paneIndex]!.add(url);
            },
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              final token = batch.snapshotCaptureBatchToken();
              if (token.$2 == 1 && paneIndex == 0) {
                // Stale round/runSeq must NOT leak _inFlightSaveCounts.
                expect(
                  batch.beginInFlightSave(
                    paneIndex: 1,
                    captureRunSeq: (token.$1 ?? 0) + 99,
                    captureRound: 1,
                  ),
                  isFalse,
                );
                expect(batch.hasAnyInFlightSave, isFalse);

                final ticksBefore = listenerTicks;
                batch.recordCapturedImage(
                  paneIndex: 0,
                  captureRunSeq: token.$1,
                  captureRound: token.$2,
                  remainingInBatch: 0,
                );
                expect(listenerTicks, greaterThan(ticksBefore));
              } else if (token.$2 == 1 || token.$2 == 2) {
                batch.recordCapturedImage(
                  paneIndex: paneIndex,
                  captureRunSeq: token.$1,
                  captureRound: token.$2,
                  remainingInBatch: 0,
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'filesInjected': 0,
                  'promptInjected': true,
                  'submitted': true,
                  'submitMethod': 'button.click',
                  'rateLimited': false,
                  'error': null,
                }),
              );
            },
          ),
        );
      }

      final fakeControllers = <int, InAppWebViewController>{
        0: makeFakeController(0),
        1: makeFakeController(1),
      };

      HeadlessBatchWebViewAdapter makeAdapter() => HeadlessBatchWebViewAdapter(
        controllerForPane: (paneIndex) => fakeControllers[paneIndex],
        isPaneWebLoading: (_) => false,
        setPaneStatusMessage: (_, __, {notify = true}) {},
        checkPaneOriginRejection: (_, __) async => null,
        installObserverOnPane: (
          paneIndex, {
          bool forceConfigUpdate = false,
          bool resetPostSubmit = false,
        }) async {},
        applyRunSettingsForBatch: (_) async => true,
        inspectPaneGenerationStatus: (_) async => {'isGenerating': false, 'imageCount': 0},
        triggerPaneAutoScanQuietly: (_, {bool installObserver = true}) async {},
        parseJsReport: (raw) =>
            raw is String ? jsonDecode(raw) as Map<String, dynamic> : null,
        prepareBatchSession: ({
          required prompt,
          required referenceImagePaths,
          required aspectRatio,
        }) {},
        computeBroadcastDelays: ({
          required targets,
          required staggerEnabled,
          required intervalMs,
        }) => {for (final t in targets) t: 0},
        computeWebviewExtraSubmitDelays: ({
          required targets,
          required accountForPane,
        }) => {for (final t in targets) t: 0},
        accountIndexForPane: (_) => 0,
        targetUrlForPane: (paneIndex) => paneIndex == 1
            ? 'https://aistudio.google.com/prompts/new_chat?model=gemini-3-pro-image'
            : 'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-3',
      );

      await batch.startAutoBatch(
        prompt: 'per-pane reset url check',
        targetCount: 4,
        pollIntervalMs: 10,
        roundTimeoutMs: 500,
        postResetDelayMs: 10,
        isBroadcasting: () => false,
        isHeadlessActive: () => true,
        isWebViewImageMode: () => true,
        activeAiStudioUrl: () =>
            'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-3',
        currentSettings: () => const AppSettings(headlessMode: true),
        currentReferenceImages: () => const [],
        selectedVisiblePaneIndices: () => const [0, 1],
        pendingSettingsMutation: () => null,
        setGlobalNotice: (_, {notify = true}) {},
        refreshLibrary: () async {},
        webAdapter: makeAdapter(),
      );

      expect(batch.generatedCount, 4);
      expect(
        loadedUrls[0],
        contains('https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-3'),
      );
      expect(
        loadedUrls[1],
        contains('https://aistudio.google.com/prompts/new_chat?model=gemini-3-pro-image'),
      );
    });

    test(
      'ISSUE-005: completes round promptly after partial capture when batchSettled becomes true without waiting for round timeout',
      () async {
        final localTemp = await Directory.systemTemp.createTemp(
          'headless_batch_settled_',
        );
        final localRepo = LibraryRepository(
          databasePathOverride: p.join(localTemp.path, 'settled.db'),
          storageDirOverride: Directory(p.join(localTemp.path, 'imgs')),
        );
        addTearDown(() async {
          await localRepo.close();
          try {
            await localTemp.delete(recursive: true);
          } catch (_) {}
        });

        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: localRepo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(controller.dispose);
        await controller.initialize();
        await controller.setWebViewContentMode(WebViewContentMode.image);
        await controller.setHeadlessMode(true);
        controller.toggleTargetPane(2);
        controller.toggleTargetPane(3);

        final largeBytes = Uint8List(2048)
          ..setRange(0, valid1x1Png.length, valid1x1Png);
        final largeB64 = base64Encode(largeBytes);
        final pollCountByPane = <int, int>{0: 0, 1: 0};
        final loadedUrls = <String>[];
        var reloadedBeforeSettled = false;
        var batchSettledAllowed = false;

        for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
          final idx = paneIndex;
          final fakeCtrl = InAppWebViewController.fromPlatform(
            platform: RecordingPlatformInAppWebViewController(
              initialUrl: WebUri(controller.activeAiStudioUrl),
              onLoadUrl: (url) {
                if (controller.headlessAutoBatchRound == 1 &&
                    !batchSettledAllowed) {
                  reloadedBeforeSettled = true;
                }
                loadedUrls.add('$idx:$url');
              },
              onEvaluateJavascript: (_) {},
              onCallAsyncJavaScript: (body) async {
                if (body.contains('filesInjected')) {
                  final round = controller.headlessAutoBatchRound;
                  if (round == 1 && idx == 0) {
                    // Emit 1 capture with remainingInBatch: 1 (e.g. a sibling
                    // image candidate in the same batch later becomes rejected/gone).
                    unawaited(
                      Future<void>.delayed(
                        const Duration(milliseconds: 10),
                      ).then(
                        (_) => controller.handleWebviewCapturedImage(
                          paneIndex: 0,
                          base64Data: largeB64,
                          mimeType: 'image/png',
                          isAutoCapture: true,
                          remainingInBatch: 1,
                        ),
                      ),
                    );
                  } else {
                    unawaited(
                      Future<void>.delayed(
                        const Duration(milliseconds: 10),
                      ).then(
                        (_) => controller.handleWebviewCapturedImage(
                          paneIndex: idx,
                          base64Data: largeB64,
                          mimeType: 'image/png',
                          isAutoCapture: true,
                          remainingInBatch: 0,
                        ),
                      ),
                    );
                  }
                  return CallAsyncJavaScriptResult(
                    value: jsonEncode({
                      'filesInjected': 0,
                      'promptInjected': true,
                      'submitted': true,
                      'submitMethod': 'button.click',
                      'rateLimited': false,
                      'error': null,
                    }),
                  );
                }
                if (body.contains('restorePanelClosed')) {
                  return CallAsyncJavaScriptResult(
                    value: encodeApplyRunSettingsSuccessReport(),
                  );
                }
                if (!body.contains('batchSettled')) {
                  return CallAsyncJavaScriptResult(value: null);
                }
                pollCountByPane[idx] = (pollCountByPane[idx] ?? 0) + 1;
                if (controller.headlessAutoBatchRound == 1 &&
                    idx == 0 &&
                    (pollCountByPane[0] ?? 0) >= 3) {
                  batchSettledAllowed = true;
                }
                final settled =
                    controller.headlessAutoBatchRound != 1 ||
                    idx != 0 ||
                    batchSettledAllowed;
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'isGenerating': !settled,
                    'isCapturing': false,
                    'uncapturedCount': 0,
                    'inFlightCount': 0,
                    'rateLimited': false,
                    'errorText': null,
                    'batchSettled': settled,
                    'imageCount': 1,
                  }),
                );
              },
            ),
          );
          controller.registerWebController(idx, fakeCtrl);
          controller.updateWebPaneVisitedUrl(idx, controller.activeAiStudioUrl);
        }

        final stopwatch = Stopwatch()..start();
        await controller.startHeadlessAutoBatch(
          prompt: 'batch settled regression test',
          targetCount: 3,
          pollIntervalMs: 15,
          roundTimeoutMs: 6000,
          postResetDelayMs: 10,
        );
        stopwatch.stop();

        expect(reloadedBeforeSettled, isFalse);
        expect(batchSettledAllowed, isTrue);
        expect(stopwatch.elapsedMilliseconds, lessThan(2500));
        expect(controller.headlessAutoBatchRound, greaterThanOrEqualTo(2));
        expect(controller.headlessAutoBatchGeneratedCount, greaterThanOrEqualTo(3));
        expect(loadedUrls, isNotEmpty);
      },
    );

    test(
      'Batch4: HeadlessBatchController protects _inFlightSaveCounts across round resets and stops immediately after triggerPaneAutoScanQuietly',
      () async {
        final batch = HeadlessBatchController();
        addTearDown(batch.dispose);

        final scanStarted = Completer<void>();
        final scanGate = Completer<void>();
        final scanPanes = <int>[];
        final notices = <String?>[];
        var resetGateUsed = false;
        final resetGate = Completer<void>();
        final round2StartGate = Completer<void>();

        InAppWebViewController makeFakeController() =>
            InAppWebViewController.fromPlatform(
              platform: RecordingPlatformInAppWebViewController(
                onLoadUrl: (_) {},
                onEvaluateJavascript: (_) {},
                onCallAsyncJavaScript: (_) async => CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'filesInjected': 0,
                    'promptInjected': true,
                    'submitted': true,
                    'submitMethod': 'button.click',
                    'rateLimited': false,
                    'error': null,
                  }),
                ),
              ),
            );

        final ctrls = {
          0: makeFakeController(),
          1: makeFakeController(),
        };

        // 1. Stop responsiveness after triggerPaneAutoScanQuietly.
        final adapter1 = HeadlessBatchWebViewAdapter(
          controllerForPane: (paneIndex) => ctrls[paneIndex],
          isPaneWebLoading: (_) => false,
          setPaneStatusMessage: (_, __, {notify = true}) {},
          checkPaneOriginRejection: (_, __) async => null,
          installObserverOnPane: (
            _, {
            bool forceConfigUpdate = false,
            bool resetPostSubmit = false,
          }) async {},
          applyRunSettingsForBatch: (_) async => true,
          inspectPaneGenerationStatus: (_) async => {
            'isGenerating': false,
            'isCapturing': false,
            'uncapturedCount': 1,
            'inFlightCount': 0,
          },
          triggerPaneAutoScanQuietly: (paneIndex, {bool installObserver = true}) async {
            scanPanes.add(paneIndex);
            if (!scanStarted.isCompleted) scanStarted.complete();
            await scanGate.future;
          },
          parseJsReport: (raw) =>
              raw is String ? jsonDecode(raw) as Map<String, dynamic> : null,
          prepareBatchSession: ({
            required prompt,
            required referenceImagePaths,
            required aspectRatio,
          }) {},
          computeBroadcastDelays: ({
            required targets,
            required staggerEnabled,
            required intervalMs,
          }) => {for (final t in targets) t: 0},
          computeWebviewExtraSubmitDelays: ({
            required targets,
            required accountForPane,
          }) => {for (final t in targets) t: 0},
          accountIndexForPane: (_) => 0,
          targetUrlForPane: (_) => 'https://aistudio.google.com/prompts/new_chat',
        );

        final runFuture = batch.startAutoBatch(
          prompt: 'stop mid scan',
          targetCount: 4,
          pollIntervalMs: 10,
          roundTimeoutMs: 1000,
          postResetDelayMs: 10,
          isBroadcasting: () => false,
          isHeadlessActive: () => true,
          isWebViewImageMode: () => true,
          activeAiStudioUrl: () => AppSettings.defaultAiStudioImageUrl,
          currentSettings: () => const AppSettings(headlessMode: true),
          currentReferenceImages: () => const [],
          selectedVisiblePaneIndices: () => const [0, 1],
          pendingSettingsMutation: () => null,
          setGlobalNotice: (msg, {notify = true}) => notices.add(msg),
          refreshLibrary: () async {},
          webAdapter: adapter1,
        );

        await scanStarted.future.timeout(const Duration(seconds: 3));
        expect(
          batch.requestStop(onNotice: (n) => notices.add(n)),
          isTrue,
        );
        scanGate.complete();
        await runFuture;

        // Pane 1 must NOT have been scanned after stop was requested during pane 0 scan.
        expect(scanPanes, [0]);
        expect(notices.last, contains('停止しました'));

        // 2. Late Round 1 token captured before Round 2 starts must NOT decrement Round 2's in-flight save count.
        final batch2 = HeadlessBatchController();
        addTearDown(batch2.dispose);
        (int?, int?)? lateTokenFromRound1Reset;
        var round2Checked = false;
        final ctrl2 = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (_) async {
              final token = batch2.snapshotCaptureBatchToken();
              if (token.$2 == 1) {
                batch2.recordCapturedImage(
                  paneIndex: 0,
                  captureRunSeq: token.$1,
                  captureRound: token.$2,
                  remainingInBatch: 0,
                );
              } else if (token.$2 == 2) {
                // Start a legitimate Round 2 save.
                final trackedR2 = batch2.beginInFlightSave(
                  paneIndex: 0,
                  captureRunSeq: token.$1,
                  captureRound: token.$2,
                );
                expect(trackedR2, isTrue);
                expect(batch2.hasInFlightSaveForPane(0), isTrue);

                // Completing the earlier Round 1 token must NOT decrement Round 2!
                final trackedR1 = lateTokenFromRound1Reset != null;
                batch2.endInFlightSave(
                  tracked: trackedR1,
                  paneIndex: 0,
                  captureRunSeq: lateTokenFromRound1Reset?.$1,
                  captureRound: lateTokenFromRound1Reset?.$2,
                );
                expect(batch2.hasInFlightSaveForPane(0), isTrue);
                round2Checked = true;

                batch2.recordCapturedImage(
                  paneIndex: 0,
                  captureRunSeq: token.$1,
                  captureRound: token.$2,
                  remainingInBatch: 0,
                );
                batch2.endInFlightSave(
                  tracked: trackedR2,
                  paneIndex: 0,
                  captureRunSeq: token.$1,
                  captureRound: token.$2,
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'filesInjected': 0,
                  'promptInjected': true,
                  'submitted': true,
                  'submitMethod': 'button.click',
                  'rateLimited': false,
                  'error': null,
                }),
              );
            },
          ),
        );
        var originCalls = 0;
        final adapter2 = HeadlessBatchWebViewAdapter(
          controllerForPane: (paneIndex) => paneIndex == 0 ? ctrl2 : null,
          isPaneWebLoading: (_) => false,
          setPaneStatusMessage: (_, __, {notify = true}) {},
          checkPaneOriginRejection: (_, __) async {
            originCalls++;
            if (originCalls == 2 && !resetGateUsed) {
              resetGateUsed = true;
              // Snapshot token during Round 2 pre-submit reset/origin check.
              lateTokenFromRound1Reset = batch2.snapshotCaptureBatchToken();
              if (!round2StartGate.isCompleted) round2StartGate.complete();
              await resetGate.future;
            }
            return null;
          },
          installObserverOnPane: (
            _, {
            bool forceConfigUpdate = false,
            bool resetPostSubmit = false,
          }) async {},
          applyRunSettingsForBatch: (_) async => true,
          inspectPaneGenerationStatus: (_) async => {
            'isGenerating': false,
            'isCapturing': false,
            'uncapturedCount': 0,
            'inFlightCount': 0,
            'batchSettled': true,
          },
          triggerPaneAutoScanQuietly: (_, {bool installObserver = true}) async {},
          parseJsReport: (raw) =>
              raw is String ? jsonDecode(raw) as Map<String, dynamic> : null,
          prepareBatchSession: ({
            required prompt,
            required referenceImagePaths,
            required aspectRatio,
          }) {},
          computeBroadcastDelays: ({
            required targets,
            required staggerEnabled,
            required intervalMs,
          }) => {for (final t in targets) t: 0},
          computeWebviewExtraSubmitDelays: ({
            required targets,
            required accountForPane,
          }) => {for (final t in targets) t: 0},
          accountIndexForPane: (_) => 0,
          targetUrlForPane: (_) => 'https://aistudio.google.com/prompts/new_chat',
        );

        final batch2Future = batch2.startAutoBatch(
          prompt: 'round token isolation',
          targetCount: 2,
          pollIntervalMs: 10,
          roundTimeoutMs: 1000,
          postResetDelayMs: 10,
          isBroadcasting: () => false,
          isHeadlessActive: () => true,
          isWebViewImageMode: () => true,
          activeAiStudioUrl: () => AppSettings.defaultAiStudioImageUrl,
          currentSettings: () => const AppSettings(headlessMode: true),
          currentReferenceImages: () => const [],
          selectedVisiblePaneIndices: () => const [0],
          pendingSettingsMutation: () => null,
          setGlobalNotice: (_, {notify = true}) {},
          refreshLibrary: () async {},
          webAdapter: adapter2,
        );

        await round2StartGate.future.timeout(const Duration(seconds: 3));
        expect(lateTokenFromRound1Reset?.$2, 1);
        resetGate.complete();
        await batch2Future;
        expect(round2Checked, isTrue);
      },
    );
  });
}
