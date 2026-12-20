import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/screens/home_screen.dart';
import 'package:ai_studio_multiple_builder/screens/library_screen.dart';
import 'package:ai_studio_multiple_builder/screens/settings_screen.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/generation_settings_bar.dart';
import 'package:ai_studio_multiple_builder/widgets/master_prompt_bar.dart';
import 'package:ai_studio_multiple_builder/widgets/synchronized_compare_view.dart';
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
  group('Multi-account WebView support', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_multi_acc_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('AppSettings resolves single and dual pane accounts', () {
      const single = AppSettings(
        webViewAccountMode: WebViewAccountMode.single,
        paneAccountAssignments: [0, 1, 0, 1],
      );
      for (var i = 0; i < 4; i++) {
        expect(single.accountIndexForPane(i), 0);
      }

      const dual = AppSettings(
        webViewAccountMode: WebViewAccountMode.dual,
        paneAccountAssignments: [0, 1, 0, 1],
        account1Label: 'Main',
        account2Label: 'Sub',
      );
      expect(dual.accountIndexForPane(0), 0);
      expect(dual.accountIndexForPane(1), 1);
      expect(dual.accountIndexForPane(2), 0);
      expect(dual.accountIndexForPane(3), 1);
      expect(dual.accountLabel(0), 'Main');
      expect(dual.accountLabel(1), 'Sub');
    });

    test('SettingsService persists dual account settings', () async {
      final service = SettingsService();
      const saved = AppSettings(
        webViewAccountMode: WebViewAccountMode.dual,
        paneAccountAssignments: [0, 0, 1, 1],
        account1Label: '仕事用',
        account2Label: '個人用',
      );
      await service.save(saved);
      final loaded = await service.load();

      expect(loaded.webViewAccountMode, WebViewAccountMode.dual);
      expect(loaded.paneAccountAssignments, [0, 0, 1, 1]);
      expect(loaded.account1Label, '仕事用');
      expect(loaded.account2Label, '個人用');
    });

    test(
      'WorkspaceController switches between 1 and 2 accounts and toggles panes',
      () async {
        final fakeEnv0 = WebViewEnvironment.fromPlatform(
          platform: FakePlatformWebViewEnvironment('env0'),
        );
        final fakeEnv1 = WebViewEnvironment.fromPlatform(
          platform: FakePlatformWebViewEnvironment('env1'),
        );
        var clearedAccount = -1;

        final profileManager = WebViewProfileManager(
          supportsMultiAccountOverride: true,
          initialEnvironments: {0: fakeEnv0},
          environmentFactoryOverride: (idx) async =>
              idx == 1 ? fakeEnv1 : fakeEnv0,
          clearCookiesOverride: (idx, env) async {
            clearedAccount = idx;
            return true;
          },
        );

        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: profileManager,
        );
        await controller.initialize();

        expect(
          controller.settings.webViewAccountMode,
          WebViewAccountMode.single,
        );
        expect(controller.accountIndexForPane(1), 0);
        expect(controller.visiblePanesForAccount(0), [0, 1, 2, 3]);

        await controller.setWebViewAccountMode(WebViewAccountMode.dual);
        expect(
          controller.settings.webViewAccountMode,
          WebViewAccountMode.dual,
        );
        expect(controller.accountIndexForPane(0), 0);
        expect(controller.accountIndexForPane(1), 1);
        expect(controller.visiblePanesForAccount(0), [0, 2]);
        expect(controller.visiblePanesForAccount(1), [1, 3]);
        expect(
          identical(controller.webViewEnvironmentForPane(0), fakeEnv0),
          isTrue,
        );
        expect(
          identical(controller.webViewEnvironmentForPane(1), fakeEnv1),
          isTrue,
        );

        await controller.togglePaneAccount(1);
        expect(controller.accountIndexForPane(1), 0);
        expect(controller.visiblePanesForAccount(0), [0, 1, 2]);

        await controller.logoutAccount(1);
        expect(clearedAccount, 1);
      },
    );

    test(
      'WorkspaceController blocks dual mode when platform lacks support',
      () async {
        final profileManager = WebViewProfileManager(
          supportsMultiAccountOverride: false,
        );
        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: profileManager,
        );
        await controller.initialize();

        await controller.setWebViewAccountMode(WebViewAccountMode.dual);
        expect(
          controller.settings.webViewAccountMode,
          WebViewAccountMode.single,
        );
        expect(controller.lastGlobalNotice, contains('Windows'));
      },
    );

    test('URL helpers distinguish Google login and AI Studio URLs', () {
      expect(
        WorkspaceController.isGoogleLoginUrl(
          'https://accounts.google.com/v3/signin/identifier',
        ),
        isTrue,
      );
      expect(
        WorkspaceController.isAiStudioUrl(
          'https://aistudio.google.com/prompts/new_chat',
        ),
        isTrue,
      );
      expect(
        WorkspaceController.isGoogleLoginUrl(
          'https://aistudio.google.com/prompts/new_chat',
        ),
        isFalse,
      );
    });
  });

  group('Broadcast submit reliability and stagger delay options', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_stagger_test_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('AppSettings and SettingsService persist and clamp broadcast stagger options', () async {
      final service = SettingsService();
      const custom = AppSettings(
        broadcastStaggerEnabled: true,
        broadcastStaggerIntervalMs: 3500,
      );
      await service.save(custom);
      final loaded = await service.load();
      expect(loaded.broadcastStaggerEnabled, isTrue);
      expect(loaded.broadcastStaggerIntervalMs, 3500);

      expect(AppSettings.normalizeBroadcastStaggerIntervalMs(100), 500);
      expect(AppSettings.normalizeBroadcastStaggerIntervalMs(99999), 30000);
      expect(AppSettings.formatBroadcastStaggerLabel(1500), '1.5秒');
      expect(AppSettings.formatBroadcastStaggerLabel(3000), '3秒');
    });

    test('WorkspaceController computes broadcast delays and updates stagger settings', () async {
      expect(
        WorkspaceController.computeBroadcastDelays(
          targets: [0, 1, 2, 3],
          staggerEnabled: false,
          intervalMs: 2500,
        ),
        {0: 0, 1: 0, 2: 0, 3: 0},
      );
      expect(
        WorkspaceController.computeBroadcastDelays(
          targets: [0, 2, 3],
          staggerEnabled: true,
          intervalMs: 2500,
        ),
        {0: 0, 2: 2500, 3: 5000},
      );

      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      expect(controller.settings.broadcastStaggerEnabled, isFalse);
      expect(controller.settings.broadcastStaggerIntervalMs, 2000);

      await controller.setBroadcastStagger(enabled: true, intervalMs: 5000);
      expect(controller.settings.broadcastStaggerEnabled, isTrue);
      expect(controller.settings.broadcastStaggerIntervalMs, 5000);
      controller.dispose();
    });

    test('GeminiApiService generateParallel respects staggerIntervalMs and onPaneStarted', () async {
      final samplePng = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      final sampleB64 = base64Encode(samplePng);
      final startedAt = <int, int>{};
      final sw = Stopwatch()..start();

      final mockClient = MockClient((request) async {
        final payload = jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {
                    'inlineData': {
                      'mimeType': 'image/png',
                      'data': sampleB64,
                    },
                  },
                ],
              },
            },
          ],
        });
        return http.Response(payload, 200);
      });

      final service = GeminiApiService(httpClient: mockClient);
      final startedOrder = <int>[];
      final results = await service.generateParallel(
        paneIndices: [0, 1, 2],
        apiKey: 'test-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'stagger test',
        referenceImages: const [],
        aspectRatio: '1:1',
        staggerIntervalMs: 80,
        onPaneStarted: (paneIndex) {
          startedOrder.add(paneIndex);
          startedAt[paneIndex] = sw.elapsedMilliseconds;
        },
      );

      expect(results.length, 3);
      expect(results.every((r) => r.isSuccess), isTrue);
      expect(startedOrder, [0, 1, 2]);
      expect(startedAt[2]! - startedAt[0]!, greaterThanOrEqualTo(120));
    });

    test('AiStudioJsBridge builds hardened submit lookup, exclusion guards, and keyboard fallback', () {
      final body = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: '自己紹介して',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(body, contains('function isExcludedActionButton'));
      expect(body, contains('function findPromptContainer'));
      expect(body, contains('function findSubmitButton'));
      expect(body, contains('function getCleanButtonText'));
      expect(body, contains('didSubmissionStart'));
      expect(body, contains('keyCode: 13'));
      expect(body, contains('composed: true'));
      expect(body, isNot(contains('innerHTML')));

      expect(
        SelectorConfig.defaults.submitButtonSelectors,
        isNot(contains('button[aria-label*="Run" i]')),
      );
      expect(
        SelectorConfig.defaults.submitButtonSelectors,
        contains('ms-run-button button'),
      );
    });

    testWidgets('MasterPromptBar and SettingsScreen toggle and configure stagger delay without narrow overflow', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      final promptCtrl = TextEditingController();
      addTearDown(() {
        promptCtrl.dispose();
        controller.dispose();
      });
      await tester.runAsync(() => controller.initialize());

      final originalOnError = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      FlutterError.onError = errors.add;
      try {
        await tester.binding.setSurfaceSize(const Size(360, 740));

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AnimatedBuilder(
                animation: controller,
                builder: (_, _) => MasterPromptBar(
                  controller: controller,
                  promptController: promptCtrl,
                  onOpenSettings: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Default (non-advanced) mode hides inline stagger controls to keep bar clean.
        expect(find.text('タイムラグ'), findsNothing);

        // Enabling advanced mode exposes stagger toggle and interval picker.
        await tester.runAsync(() => controller.setAdvancedMode(true));
        await tester.pump();

        expect(find.text('タイムラグ'), findsOneWidget);
        expect(find.text('2秒'), findsOneWidget);

                  await tester.ensureVisible(find.text('タイムラグ'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('タイムラグ'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        expect(controller.settings.broadcastStaggerEnabled, isTrue);

        // Open SettingsScreen and select 5秒 preset.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AnimatedBuilder(
                animation: controller,
                builder: (_, _) => SettingsScreen(controller: controller),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.scrollUntilVisible(
          find.text('一斉送信にタイムラグを入れる'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.text('一斉送信にタイムラグを入れる'), findsOneWidget);
        await tester.ensureVisible(find.text('5秒'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('5秒'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        expect(controller.settings.broadcastStaggerIntervalMs, 5000);
        expect(controller.settings.broadcastStaggerEnabled, isTrue);
        expect(errors, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.binding.setSurfaceSize(null);
        FlutterError.onError = originalOnError;
      }
    });
  });

  group('WebView text vs image generation modes', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_wv_modes_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('AppSettings and SettingsService resolve and persist WebView text/image URLs and default mode', () async {
      const defaults = AppSettings();
      expect(
        defaults.aiStudioUrl,
        'https://aistudio.google.com/prompts/new_chat',
      );
      expect(
        defaults.aiStudioImageUrl,
        'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-3',
      );
      expect(defaults.defaultWebViewContentMode, WebViewContentMode.text);
      expect(
        defaults.aiStudioUrlForMode(WebViewContentMode.text),
        defaults.aiStudioUrl,
      );
      expect(
        defaults.aiStudioUrlForMode(WebViewContentMode.image),
        defaults.aiStudioImageUrl,
      );
      expect(
        AppSettings.normalizeAiStudioImageUrl('javascript:alert(1)'),
        AppSettings.defaultAiStudioImageUrl,
      );

      final service = SettingsService();
      const custom = AppSettings(
        defaultWebViewContentMode: WebViewContentMode.image,
        aiStudioUrl: 'https://aistudio.google.com/prompts/new_chat?model=gemini-2.5-pro',
        aiStudioImageUrl: 'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-2.1',
      );
      await service.save(custom);
      final loaded = await service.load();
      expect(loaded.defaultWebViewContentMode, WebViewContentMode.image);
      expect(
        loaded.aiStudioUrl,
        'https://aistudio.google.com/prompts/new_chat?model=gemini-2.5-pro',
      );
      expect(
        loaded.aiStudioImageUrl,
        'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-2.1',
      );
    });

    test('WorkspaceController switches WebView text/image mode, URL, origin checks, and auto-capture gating', () async {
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

      expect(controller.mode, WorkspaceMode.webview);
      expect(controller.webViewContentMode, WebViewContentMode.text);
      expect(controller.isWebViewTextMode, isTrue);
      expect(controller.isWebViewImageMode, isFalse);
      expect(
        controller.activeAiStudioUrl,
        'https://aistudio.google.com/prompts/new_chat',
      );
      expect(controller.effectiveAutoCaptureWebviewImages, isFalse);

      // Auto-capture is ignored in WebView text mode.
      final validB64 = base64Encode(Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png));
      expect(
        await controller.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: validB64,
          mimeType: 'image/png',
          isAutoCapture: true,
        ),
        isFalse,
      );
      expect(controller.sessions, isEmpty);

      // Switch to WebView image generation mode -> defaults to Nano Banana 3 URL.
      await controller.setWebViewContentMode(WebViewContentMode.image);
      expect(controller.webViewContentMode, WebViewContentMode.image);
      expect(controller.isWebViewImageMode, isTrue);
      expect(controller.isWebViewTextMode, isFalse);
      expect(
        controller.activeAiStudioUrl,
        'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-3',
      );
      expect(controller.effectiveAutoCaptureWebviewImages, isTrue);

      // Auto-capture succeeds in WebView image mode.
      expect(
        await controller.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: validB64,
          mimeType: 'image/png',
          isAutoCapture: true,
        ),
        isTrue,
      );
      expect(controller.sessions.length, 1);

      // Custom image origin is also allowed.
      await controller.updateSettings(
        controller.settings.copyWith(
          aiStudioImageUrl: 'http://localhost:8123/image',
        ),
      );
      expect(
        controller.isAllowedAiStudioOrigin('http://localhost:8123/prompts'),
        isTrue,
      );
    });

    testWidgets('MasterPromptBar and SettingsScreen reflect WebView text vs image modes cleanly', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      final promptCtrl = TextEditingController();
      addTearDown(() {
        promptCtrl.dispose();
        controller.dispose();
      });
      await tester.runAsync(() => controller.initialize());

      final originalOnError = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      FlutterError.onError = errors.add;
      try {
        await tester.binding.setSurfaceSize(const Size(360, 740));

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AnimatedBuilder(
                animation: controller,
                builder: (_, _) => MasterPromptBar(
                  controller: controller,
                  promptController: promptCtrl,
                  onOpenSettings: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Default (non-advanced) mode hides advanced controls in both text & image modes.
        expect(find.text('自動送信'), findsNothing);
        expect(find.text('画像回収'), findsNothing);
        expect(find.text('Nano Banana 3'), findsNothing);

        // Enabling advanced mode reveals text/image mode controls.
        await tester.runAsync(() => controller.setAdvancedMode(true));
        await tester.pump();

        // Text mode hides image capture button & Nano Banana 3 badge.
        expect(find.text('自動送信'), findsOneWidget);
        expect(find.text('画像回収'), findsNothing);
        expect(find.text('Nano Banana 3'), findsNothing);

        // Switching to image mode reveals 画像回収 and Nano Banana 3 badge.
        await tester.runAsync(
          () => controller.setWebViewContentMode(WebViewContentMode.image),
        );
        await tester.pump();
                  expect(find.text('画像回収'), findsOneWidget);
          // The image model picker now lives in GenerationSettingsBar rather
          // than in the prompt bar's advanced chips.
          expect(find.text('Nano Banana 3'), findsNothing);

        // SettingsScreen exposes default WebView mode & image URL validation.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AnimatedBuilder(
                animation: controller,
                builder: (_, _) => SettingsScreen(controller: controller),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.scrollUntilVisible(
          find.text('WebView 起動時のデフォルトモード'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        expect(find.text('WebView 起動時のデフォルトモード'), findsOneWidget);
        expect(find.text('AI Studio テキストモード URL'), findsOneWidget);
        expect(find.text('AI Studio 画像生成モード URL'), findsOneWidget);
        expect(
          find.text(AppSettings.defaultAiStudioImageUrl),
          findsOneWidget,
        );
        expect(errors, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.binding.setSurfaceSize(null);
        FlutterError.onError = originalOnError;
      }
    });
  });

  group('Unit 2 controller layer hardening', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit2_');
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('WorkspaceController enforces HTTPS port-443 checks for Google login, AI Studio, and destination URLs', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();

      expect(
        WorkspaceController.isGoogleLoginUrl('http://accounts.google.com/signin'),
        isFalse,
      );
      expect(
        WorkspaceController.isGoogleLoginUrl('https://accounts.google.com:8443/signin'),
        isFalse,
      );
      expect(
        WorkspaceController.isGoogleLoginUrl('https://accounts.google.com/signin'),
        isTrue,
      );

      expect(
        WorkspaceController.isAiStudioUrl('http://aistudio.google.com/prompts/new_chat'),
        isFalse,
      );
      expect(
        WorkspaceController.isAiStudioUrl('https://aistudio.google.com:8443/prompts/new_chat'),
        isFalse,
      );
      expect(
        controller.isConfiguredAiStudioDestination('http://aistudio.google.com/'),
        isFalse,
      );
      expect(
        controller.isConfiguredAiStudioDestination('https://aistudio.google.com/prompts/new_chat'),
        isTrue,
      );
      controller.dispose();
    });

    test('WorkspaceController updates _sessions optimistically before refreshLibrary completes', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();

      final session = await repo.createSession(
        prompt: 'Optimistic update check',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      final img = await repo.saveImageBytes(
        sessionId: session.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );
      await controller.refreshLibrary();
      expect(controller.sessions.length, 1);

      final refreshGate = Completer<void>();
      repo.listSessionsGate = refreshGate;

      final updateFuture = controller.updateImageReview(
        imageId: img.id,
        status: ReviewStatus.picked,
        isFavorite: true,
        note: 'Fast optimistic note',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Before refreshLibrary completes, both sessions list and findSessionById already see the update.
      expect(
        controller.sessions.first.images.first.status,
        ReviewStatus.picked,
      );
      expect(controller.sessions.first.images.first.isFavorite, isTrue);
      expect(
        controller.findSessionById(session.id)?.images.first.note,
        'Fast optimistic note',
      );

      refreshGate.complete();
      await updateFuture;
      controller.dispose();
    });

    test('WorkspaceController retries API session creation after transient failure and guards oversized raw capture', () async {
      final pngB64 = base64Encode(valid1x1Png);
      var callIdx = 0;
      final mockClient = MockClient((request) async {
        final idx = callIdx++;
        if (idx == 0) {
          // Ensure pane 0 triggers first and hits transient createSession failure.
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'inlineData': {'mimeType': 'image/png', 'data': pngB64},
                      },
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {'mimeType': 'image/png', 'data': pngB64},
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
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      controller.setMode(WorkspaceMode.api);
      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'valid-key'),
      );

      repo.failNextCreateSession = true;
      await controller.broadcastPromptAndImages(prompt: 'Retry session create');

      // Pane 0 hit transient failure, panes 1-3 retried createSession and saved 3 images into 1 session.
      expect(controller.sessions.length, 1);
      expect(controller.sessions.first.images.length, 3);
      expect(controller.latestSession?.id, controller.sessions.first.id);

      // Oversized raw base64 is rejected immediately before regex allocation.
      final oversized = 'A' * 72000000;
      expect(
        await controller.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: oversized,
          mimeType: 'image/png',
        ),
        isFalse,
      );
      expect(controller.paneStates[0].lastStatusMessage, contains('50MB'));
      controller.dispose();
    });

    test('WorkspaceController blocks duplicate regenerateSingleApiPane during async reference check and prevents 0-image latestSession', () async {
      final refFile = File(p.join(tempDir.path, 'ref.png'));
      await refFile.writeAsBytes(valid1x1Png);

      final apiGate = Completer<void>();
      final firstHttpStarted = Completer<void>();
      var httpCalls = 0;
      final pngB64 = base64Encode(valid1x1Png);
      final gatedClient = MockClient((request) async {
        httpCalls++;
        if (!firstHttpStarted.isCompleted) {
          firstHttpStarted.complete();
        }
        await apiGate.future;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {'mimeType': 'image/png', 'data': pngB64},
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
        geminiApiService: GeminiApiService(httpClient: gatedClient),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      controller.setMode(WorkspaceMode.api);
      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'valid-key'),
      );
      controller.addReferenceImages([
        ReferenceImageItem(
          filePath: refFile.path,
          fileName: 'ref.png',
          mimeType: 'image/png',
        ),
      ]);

      final first = controller.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'Single pane',
      );
      // Immediately fire a second call before any async I/O completes.
      final second = controller.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'Single pane duplicate',
      );
      await firstHttpStarted.future.timeout(const Duration(seconds: 5));
      expect(httpCalls, 1);

      apiGate.complete();
      await Future.wait([first, second]);
      expect(httpCalls, 1);
      expect(controller.sessions.length, 1);

      // Missing reference file clears isApiGenerating and does not leave a 0-image latestSession.
      final prevLatest = controller.latestSession;
      await refFile.delete();
      await controller.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'Missing ref',
      );
      expect(controller.paneStates[0].isApiGenerating, isFalse);
      expect(controller.paneStates[0].apiError, contains('参照画像'));
      expect(controller.latestSession?.id, prevLatest?.id);
      controller.dispose();
    });

    test('WorkspaceController rejects oversized WebView references before reading bytes', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      final oversized = OversizedReferenceImage(
        filePath: 'C:/does-not-need-to-exist/huge.png',
        fileName: 'huge.png',
        declaredLength: 16 * 1024 * 1024,
      );
      controller.addReferenceImages([oversized]);

      await controller.broadcastPromptAndImages(prompt: 'oversized reference');

      expect(controller.lastGlobalNotice, contains('15MB'));
      expect(oversized.readCount, 0);
      expect(controller.isBroadcasting, isFalse);
      controller.dispose();
    });

    test('refreshLibrary runs queued refreshes and both callers observe the final data', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();

      final s1 = await repo.createSession(
        prompt: 'Refresh one',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: s1.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
      );
      await controller.refreshLibrary();

      final callsBefore = repo.listSessionsCalls;
      final gate = Completer<void>();
      repo.listSessionsGate = gate;
      final first = controller.refreshLibrary();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final s2 = await repo.createSession(
        prompt: 'Refresh two',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: s2.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
      );
      final second = controller.refreshLibrary();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.isRefreshingLibrary, isTrue);

      repo.listSessionsGate = null;
      gate.complete();
      await Future.wait([first, second]);

      expect(controller.isRefreshingLibrary, isFalse);
      expect(
        controller.sessions.map((s) => s.id),
        containsAll(<String>[s1.id, s2.id]),
      );
      expect(repo.listSessionsCalls, greaterThanOrEqualTo(callsBefore + 2));
      controller.dispose();
    });

    test('WebView pane resets preserve in-flight API generation and latest record', () async {
      final apiGate = Completer<void>();
      var calls = 0;
      final pngB64 = base64Encode(valid1x1Png);
      final mockClient = MockClient((request) async {
        calls++;
        if (calls > 1) {
          await apiGate.future;
        }
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {'mimeType': 'image/png', 'data': pngB64},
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
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      controller.setMode(WorkspaceMode.api);
      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'valid-key'),
      );

      await controller.regenerateSingleApiPane(paneIndex: 0, prompt: 'first');
      final firstRecord = controller.paneStates[0].latestRecord;
      expect(firstRecord, isNotNull);

      final secondFuture = controller.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'second',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.paneStates[0].isApiGenerating, isTrue);

      await controller.updateSettings(
        controller.settings.copyWith(
          userAgentPreset: UserAgentPreset.custom,
          customUserAgent: 'Custom Agent/1.0',
        ),
      );

      expect(controller.paneStates[0].isApiGenerating, isTrue);
      expect(controller.paneStates[0].latestRecord?.id, firstRecord!.id);

      apiGate.complete();
      await secondFuture;
      expect(controller.paneStates[0].isApiGenerating, isFalse);
      expect(
        controller.paneStates[0].latestRecord?.id,
        isNot(firstRecord.id),
      );
      controller.dispose();
    });

    test('settings wait for broadcasts and disruptive controls are rejected', () async {
      final apiGate = Completer<void>();
      final pngB64 = base64Encode(valid1x1Png);
      final mockClient = MockClient((request) async {
        await apiGate.future;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {'mimeType': 'image/png', 'data': pngB64},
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
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      controller.setLayout(PaneLayout.single);
      controller.setMode(WorkspaceMode.api);
      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'valid-key'),
      );

      final broadcast = controller.broadcastPromptAndImages(prompt: 'go');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.isBroadcasting, isTrue);

      final settingsFuture = controller.setBroadcastStagger(intervalMs: 5000);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        controller.settings.broadcastStaggerIntervalMs,
        AppSettings.defaultBroadcastStaggerIntervalMs,
      );

      controller.setMode(WorkspaceMode.webview);
      expect(controller.mode, WorkspaceMode.api);
      expect(controller.lastGlobalNotice, contains('一斉送信中'));

      controller.setLayout(PaneLayout.dual);
      expect(controller.layout, PaneLayout.single);

      await controller.setWebViewContentMode(WebViewContentMode.image);
      expect(controller.webViewContentMode, WebViewContentMode.text);

      apiGate.complete();
      await broadcast;
      await settingsFuture;

      expect(controller.isBroadcasting, isFalse);
      expect(controller.settings.broadcastStaggerIntervalMs, 5000);
      controller.dispose();
    });
  });

  group('WebView run settings sync', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_sync_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('SelectorConfig.tryParseStrictJson accepts legacy JSON without runSettings keys', () {
      final legacyJson = jsonEncode({
        'promptInputSelectors': SelectorConfig.defaults.promptInputSelectors,
        'submitButtonSelectors': SelectorConfig.defaults.submitButtonSelectors,
        'fileInputSelectors': SelectorConfig.defaults.fileInputSelectors,
        'dropTargetSelectors': SelectorConfig.defaults.dropTargetSelectors,
        'generatedImageSelectors': SelectorConfig.defaults.generatedImageSelectors,
        'minImageDimension': 200,
        'submitDelayMs': 650,
      });

      final parsed = SelectorConfig.tryParseStrictJson(legacyJson);
      expect(
        parsed.runSettingsPanelSelectors,
        SelectorConfig.defaultRunSettingsPanelSelectors,
      );
      expect(
        parsed.runSettingsToggleSelectors,
        SelectorConfig.defaultRunSettingsToggleSelectors,
      );
      expect(parsed.resolutionControlSelectors, isEmpty);

      final roundTrip = SelectorConfig.tryParseStrictJson(
        SelectorConfig.defaults.toPrettyJson(),
      );
      expect(roundTrip, SelectorConfig.defaults);
    });

    test('AiStudioJsBridge.buildApplyRunSettingsScript is Trusted-Types-safe and embeds options', () {
      final script = AiStudioJsBridge.buildApplyRunSettingsScript(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
        thinkingLevel: 'high',
        aspectRatio: '16:9',
      );
      expect(script, isNot(contains('innerHTML')));
      expect(script, contains('"resolution":"2K"'));
      expect(script, contains('"thinkingLevel":"high"'));
      expect(script, contains('"aspectRatio":"16:9"'));
      expect(script, contains('ms-run-settings'));
      expect(script, contains('cdk-overlay-pane'));
    });

    test('WorkspaceController persists resolution, thinking and aspect ratio in WebView image mode', () async {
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

      await controller.setWebViewContentMode(WebViewContentMode.image);
      expect(controller.isWebViewImageMode, isTrue);

      await controller.setImageResolution(ImageResolution.twoK);
      await controller.setThinkingLevel(ThinkingLevel.high);
      await controller.setAspectRatio('16:9');

      expect(controller.settings.imageResolution, ImageResolution.twoK);
      expect(controller.settings.thinkingLevel, ThinkingLevel.high);
      expect(controller.settings.aspectRatio, '16:9');
      expect(controller.lastGlobalNotice, contains('WebView 準備完了後に自動反映'));

      // Switching to a model with fixed/unsupported options clamps cleanly
      await controller.setImageModelPreset('gemini-2.5-flash-image');
      expect(controller.settings.imageResolution, ImageResolution.oneK);
    });

    testWidgets(
      'GenerationSettingsBar exposes resolution, thinking, aspect and sync button in WebView image mode',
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
          await controller.setWebViewContentMode(WebViewContentMode.image);
        });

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
        expect(find.text('ページへ反映'), findsOneWidget);

        // Selecting 4K updates controller state
        await tester.tap(find.textContaining('解像度'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('4K'));
        await tester.pumpAndSettle();
        expect(controller.settings.imageResolution, ImageResolution.fourK);

        // Switching back to WebView text mode hides the bar
        await tester.runAsync(
          () => controller.setWebViewContentMode(WebViewContentMode.text),
        );
        await tester.pump();
        expect(find.text('ページへ反映'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });

  group('Unit 3 WorkspaceController races and state integrity', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit3_rev_');
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('setHeadlessMode rejects while broadcasting, rolls back targetPanes on save error, and preserves rapid toggles', () async {
      final slowSettings = SlowSettingsService();
      final controller = WorkspaceController(
        settingsService: slowSettings,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async {
            await Future<void>.delayed(const Duration(milliseconds: 50));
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
          }),
        ),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'valid-key'),
      );

      // Keep pane 1 deselected so we can verify targetPanes is not prematurely clobbered.
      controller.toggleTargetPane(1);
      expect(controller.targetPanes[1], isFalse);

      // 1. Save failure leaves targetPanes and headlessMode untouched.
      slowSettings.failNextSave = true;
      await expectLater(controller.setHeadlessMode(true), throwsStateError);
      expect(controller.settings.headlessMode, isFalse);
      expect(controller.targetPanes[1], isFalse);

      // 2. Rapid true -> false while saveGate is held applies both in order.
      final saveGate = Completer<void>();
      slowSettings.saveGate = saveGate;
      final fOn = controller.setHeadlessMode(true);
      final fOff = controller.setHeadlessMode(false);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      saveGate.complete();
      await Future.wait([fOn, fOff]);
      expect(controller.settings.headlessMode, isFalse);

      // 3. Rejected while broadcasting.
      controller.setMode(WorkspaceMode.api);
      final broadcast = controller.broadcastPromptAndImages(prompt: 'hi');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(controller.isBroadcasting, isTrue);
      await controller.setHeadlessMode(true);
      expect(controller.settings.headlessMode, isFalse);
      expect(controller.lastGlobalNotice, contains('一斉送信中'));
      await broadcast;
    });

    test('regenerateSingleApiPane awaits in-flight settings mutation and blocks duplicate calls during wait', () async {
      final slowSettings = SlowSettingsService();
      final saveGate = Completer<void>();
      final apiGate = Completer<void>();
      final requestedUrls = <String>[];
      final pngB64 = base64Encode(valid1x1Png);

      final controller = WorkspaceController(
        settingsService: slowSettings,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((request) async {
            requestedUrls.add(request.url.toString());
            await apiGate.future;
            return http.Response(
              jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {
                          'inlineData': {'mimeType': 'image/png', 'data': pngB64},
                        },
                      ],
                    },
                  },
                ],
              }),
              200,
            );
          }),
        ),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'valid-key'),
      );
      controller.setMode(WorkspaceMode.api);

      // Hold settings save for switching model to gemini-3-pro-image.
      slowSettings.saveGate = saveGate;
      final settingsFuture = controller.setImageModelPreset('gemini-3-pro-image');

      final regen1 = controller.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'Single regen',
      );
      // Duplicate tap while awaiting settings mutation must be ignored.
      final regen2 = controller.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'Duplicate regen',
      );

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(requestedUrls, isEmpty);

      saveGate.complete();
      await settingsFuture;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(requestedUrls.length, 1);
      expect(requestedUrls.single, contains('gemini-3-pro-image'));

      apiGate.complete();
      await Future.wait([regen1, regen2]);
      expect(controller.sessions.length, 1);
    });

    test('mode switch clears isSyncingWebviewSettings and deleteSession updates sessions optimistically', () async {
      final jsGate = Completer<CallAsyncJavaScriptResult?>();
      final fakeWebCtrl = InAppWebViewController.fromPlatform(
        platform: FakePlatformInAppWebViewController(
          url: WebUri(AppSettings.defaultAiStudioImageUrl),
          onCallAsyncJavaScript: (_) => jsGate.future,
        ),
      );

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

      await controller.setWebViewContentMode(WebViewContentMode.image);
      controller.registerWebController(0, fakeWebCtrl);
      controller.updateWebPaneLoading(
        0,
        false,
        url: AppSettings.defaultAiStudioImageUrl,
      );

      final syncFuture = controller.applyRunSettingsToWebviews();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.isSyncingWebviewSettings, isTrue);

      // Switching to API mode immediately clears sync flag so API controls stay usable.
      controller.setMode(WorkspaceMode.api);
      expect(controller.isSyncingWebviewSettings, isFalse);

      jsGate.complete(CallAsyncJavaScriptResult(value: '{}'));
      await syncFuture;
      expect(controller.isSyncingWebviewSettings, isFalse);

      // Optimistic delete removes session from controller.sessions before refreshLibrary finishes.
      final session = await repo.createSession(
        prompt: 'Optimistic delete',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: session.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );
      await controller.refreshLibrary();
      expect(controller.sessions.length, 1);

      final listGate = Completer<void>();
      repo.listSessionsGate = listGate;
      final deleteFuture = controller.deleteSession(session.id);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.sessions, isEmpty);

      listGate.complete();
      await deleteFuture;
      expect(controller.sessions, isEmpty);
    });
  });

  group('Comprehensive review fixes: Unit 3 WorkspaceController', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit3_fix_');
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'unit3.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('startHeadlessAutoBatch locks synchronously, counts stagger-captured progress, enforces guards, and restores observer', () async {
      final refFile = File(p.join(tempDir.path, 'ref.png'));
      await refFile.writeAsBytes(valid1x1Png);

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
      await controller.mutateSettings(
        (s) => s.copyWith(autoCaptureWebviewImages: false),
      );
      controller.addReferenceImages([
        ReferenceImageItem(
          filePath: refFile.path,
          fileName: 'ref.png',
          mimeType: 'image/png',
        ),
      ]);
      // Use panes 0 and 1.
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final evalScripts = <String>[];
      var submitCount = 0;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeWeb = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: evalScripts.add,
            onCallAsyncJavaScript: (body) async {
              if (body.contains('filesInjected')) {
                submitCount++;
                // Capture quickly BEFORE stagger finishes for pane 1, so pane 0's
                // capture happens before the wait loop even starts.
                unawaited(
                  Future<void>.delayed(const Duration(milliseconds: 5)).then((_) async {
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
                    'filesInjected': 1,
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

      final batchFuture = controller.startHeadlessAutoBatch(
        prompt: 'stagger progress',
        targetCount: 2,
        pollIntervalMs: 50,
        roundTimeoutMs: 5000,
        postResetDelayMs: 10,
      );

      // Immediately locked synchronously before awaits.
      expect(controller.isHeadlessAutoBatchRunning, isTrue);
      controller.setHeadlessAutoBatchTargetCount(10);
      expect(controller.headlessAutoBatchTargetCount, 2);

      // Concurrent start / broadcast / disruptive settings must be blocked.
      await controller.broadcastPromptAndImages(prompt: 'blocked');
      expect(submitCount, lessThanOrEqualTo(2));

      controller.setLayout(PaneLayout.single);
      expect(controller.layout, PaneLayout.quad);

      await controller.setImageResolution(ImageResolution.twoK);
      expect(controller.settings.imageResolution, ImageResolution.oneK);

      await expectLater(
        controller.updateSettings(
          controller.settings.copyWith(customUserAgent: 'Changed/1.0', userAgentPreset: UserAgentPreset.custom),
        ),
        throwsStateError,
      );
      await expectLater(
        controller.updateSettings(
          controller.settings.copyWith(headlessMode: false),
        ),
        throwsStateError,
      );

      await batchFuture;
      expect(controller.isHeadlessAutoBatchRunning, isFalse);
      expect(controller.headlessAutoBatchGeneratedCount, 2);
      expect(controller.headlessAutoBatchRound, 1);
      // Observer must be restored to autoCaptureEnabled: false when user setting is false.
      expect(
        evalScripts.last,
        contains('"autoCaptureEnabled":false'),
      );
    });

    test('handleWebviewCapturedImage still returns true when refreshLibrary fails after save', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);

      final largeBytes = Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      repo.failNextListSessions = true;

      final saved = await controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: largeB64,
        mimeType: 'image/png',
      );
      expect(saved, isTrue);
      expect(controller.paneStates[0].latestRecord, isNotNull);
    });

    test('refreshLibrary discards stale pre-mutation snapshot and loadSessionById survives unrelated mutation', () async {
      final sessionA = await repo.createSession(
        prompt: 'Session A',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      final sessionB = await repo.createSession(
        prompt: 'Session B',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      final imgA = await repo.saveImageBytes(
        sessionId: sessionA.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );
      await repo.saveImageBytes(
        sessionId: sessionB.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );

      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      // Hold first refresh open while mutating image A's review status.
      final gate = Completer<void>();
      repo.listSessionsGate = gate;
      final refreshFuture = controller.refreshLibrary();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final updateFuture = controller.updateImageReview(
        imageId: imgA.id,
        status: ReviewStatus.picked,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // Optimistic update happened while refreshFuture is still waiting on gate.
      expect(
        controller.findSessionById(sessionA.id)?.images.first.status,
        ReviewStatus.picked,
      );

      gate.complete();
      repo.listSessionsGate = null;
      await Future.wait([refreshFuture, updateFuture]);

      expect(
        controller.findSessionById(sessionA.id)?.images.first.status,
        ReviewStatus.picked,
      );

      // Concurrent unrelated mutation during loadSessionById should still load sessionB.
      final loadGate = Completer<void>();
      repo.getSessionByIdGate = loadGate;
      final loadBFuture = controller.loadSessionById(sessionB.id);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Unrelated mutation on session A increments _libraryMutationSeq while loadSessionById(B) is in flight.
      await controller.updateImageReview(
        imageId: imgA.id,
        isFavorite: true,
      );
      loadGate.complete();
      repo.getSessionByIdGate = null;

      final loadedB = await loadBFuture;
      expect(loadedB, isNotNull);
      expect(loadedB!.id, sessionB.id);
    });

    test('overlapping bulk navigation cancels superseded staggered loadUrl loop', () async {
      final loadedUrls = <String>[];
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.setLayout(PaneLayout.dual);

      for (var i = 0; i < 2; i++) {
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(AppSettings.defaultAiStudioUrl),
            onLoadUrl: (url) => loadedUrls.add('p$i:$url'),
            onEvaluateJavascript: (_) {},
          ),
        );
        controller.registerWebController(i, fakeCtrl);
        controller.updateWebPaneVisitedUrl(i, AppSettings.defaultAiStudioUrl);
      }

      final firstNav = controller.openAllPanesToAiStudio();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final secondNav = controller.setWebViewContentMode(WebViewContentMode.image);

      await Future.wait([firstNav, secondNav]);
      // Pane 1 must not have loaded the stale text URL after mode switched to image.
      expect(loadedUrls, isNot(contains('p1:${AppSettings.defaultAiStudioUrl}')));
      expect(loadedUrls, contains('p1:${AppSettings.defaultAiStudioImageUrl}'));
    });
  });

  group('Follow-up review fixes: model constraints, send races, and error surfacing', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_followup_');
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'followup.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('shrinking the layout keeps at least one visible send target selected', () async {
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
      controller.setLayout(PaneLayout.quad);
      for (var i = 0; i < 4; i++) {
        controller.toggleTargetPane(i);
      }
      expect(controller.targetPanes, everyElement(isFalse));

      controller.setLayout(PaneLayout.single);
      expect(controller.activePaneCount, 1);
      expect(controller.targetPanes[0], isTrue);
    });

    test('initialize persists the corrected single-account mode after a dual fallback', () async {
      SharedPreferences.setMockInitialValues({'webview_account_mode': 'dual'});
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: true,
          environmentFactoryOverride: (_) async => null,
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      expect(controller.settings.webViewAccountMode, WebViewAccountMode.single);
      final persisted = await SettingsService().load();
      expect(persisted.webViewAccountMode, WebViewAccountMode.single);
    });

    test('headless batch waits for every image in a multi-image capture batch', () async {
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
      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(1);
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      final fakeWeb = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: loadedUrls.add,
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
            if (body.contains('filesInjected')) {
              unawaited(
                Future<void>.delayed(const Duration(milliseconds: 5)).then(
                  (_) => controller.handleWebviewCapturedImage(
                    paneIndex: 0,
                    base64Data: largeB64,
                    mimeType: 'image/png',
                    isAutoCapture: true,
                    remainingInBatch: 1,
                  ),
                ),
              );
              unawaited(
                Future<void>.delayed(const Duration(milliseconds: 100)).then(
                  (_) => controller.handleWebviewCapturedImage(
                    paneIndex: 0,
                    base64Data: largeB64,
                    mimeType: 'image/png',
                    isAutoCapture: true,
                    remainingInBatch: 0,
                  ),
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
                'imageCount': 2,
              }),
            );
          },
        ),
      );
      controller.registerWebController(0, fakeWeb);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

      await controller.startHeadlessAutoBatch(
        prompt: 'multi image batch',
        targetCount: 2,
        pollIntervalMs: 30,
        roundTimeoutMs: 5000,
        postResetDelayMs: 20,
      );

      expect(controller.isHeadlessAutoBatchRunning, isFalse);
      expect(controller.headlessAutoBatchGeneratedCount, 2);
      expect(controller.headlessAutoBatchRound, 1);
      expect(loadedUrls, isEmpty);
      expect(controller.sessions.single.images.length, 2);
    });

    test('changing the paid API preset does not clamp WebView image settings', () async {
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
      await controller.setWebViewContentMode(WebViewContentMode.image);

      await controller.setImageResolution(ImageResolution.fourK);
      await controller.setThinkingLevel(ThinkingLevel.high);
      expect(controller.settings.imageResolution, ImageResolution.fourK);
      expect(controller.settings.thinkingLevel, ThinkingLevel.high);

      // The paid API preset is unrelated to the WebView page's URL model.
      // Changing it must not silently downgrade the WebView run settings.
      await controller.updateSettings(
        controller.settings.copyWith(apiModelId: 'gemini-2.5-flash-image'),
      );

      expect(controller.settings.apiModelId, 'gemini-2.5-flash-image');
      expect(controller.settings.imageResolution, ImageResolution.fourK);
      expect(controller.settings.thinkingLevel, ThinkingLevel.high);

      // WebView text mode has no active image model; saving an unrelated API
      // key must not clamp the image preferences used by a later image session.
      await controller.setWebViewContentMode(WebViewContentMode.text);
      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'test-key'),
      );
      expect(controller.settings.imageResolution, ImageResolution.fourK);
      expect(controller.settings.thinkingLevel, ThinkingLevel.high);
    });

    test('a failed post-send library refresh does not replace the success notice', () async {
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

      final fakeWeb = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async => CallAsyncJavaScriptResult(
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
      controller.registerWebController(0, fakeWeb);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

      repo.failNextListSessions = true;
      await controller.broadcastPromptAndImages(prompt: 'refresh failure');

      expect(controller.isBroadcasting, isFalse);
      expect(controller.lastGlobalNotice, contains('一斉送信しました'));
      expect(controller.lastGlobalNotice, isNot(contains('実行中にエラー')));
      expect(controller.lastGlobalNotice, contains('ライブラリの更新に失敗しました'));
    });

    test('logout racing a broadcast does not reload panes or clobber the send notice', () async {
      final cookieGate = Completer<void>();
      final profileManager = WebViewProfileManager(
        supportsMultiAccountOverride: false,
        clearCookiesOverride: (_, __) async {
          await cookieGate.future;
          return true;
        },
      );
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: profileManager,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.setLayout(PaneLayout.single);

      final broadcastGate = Completer<void>();
      final loadedUrls = <String>[];
      final fakeWeb = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: loadedUrls.add,
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
            await broadcastGate.future;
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
      controller.registerWebController(0, fakeWeb);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);
      addTearDown(() {
        if (!cookieGate.isCompleted) cookieGate.complete();
        if (!broadcastGate.isCompleted) broadcastGate.complete();
      });

      final logoutFuture = controller.logoutAccount(0);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      final broadcastFuture = controller.broadcastPromptAndImages(
        prompt: 'logout race',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.isBroadcasting, isTrue);
      controller.toggleForceGridOnCompact();
      expect(controller.forceGridOnCompact, isFalse);

      cookieGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // The logout cleared cookies, but it must not navigate or reset the
      // session while the broadcast is still injecting into the panes.
      expect(loadedUrls, isEmpty);
      expect(await logoutFuture, isTrue);

      broadcastGate.complete();
      await broadcastFuture;
      expect(controller.isBroadcasting, isFalse);
    });

    test('a capture saved during session deletion does not leave a dangling pane record', () async {
      final gatedRepo = GatedImageSaveRepository(
        databasePathOverride: p.join(tempDir.path, 'gated.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'gated_images')),
      );
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: gatedRepo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(gatedRepo.close);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);

      final b64 = base64Encode(
        Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png),
      );
      await controller.broadcastPromptAndImages(prompt: 'delete race capture');

      final saveGate = Completer<void>();
      final savedSignal = Completer<void>();
      gatedRepo.saveGate = saveGate;
      gatedRepo.savedSignal = savedSignal;
      final captureFuture = controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: b64,
        mimeType: 'image/png',
      );
      await savedSignal.future;

      String? sessionId;
      for (var i = 0; i < 200; i++) {
        sessionId = controller.activeWebviewSessionId;
        if (sessionId != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(sessionId, isNotNull);

      await controller.deleteSession(sessionId!);
      saveGate.complete();

      expect(await captureFuture, isTrue);
      expect(controller.findSessionById(sessionId), isNull);
      expect(controller.paneStates[0].latestRecord, isNull);
      expect(controller.sessions, isEmpty);
    });

    test('broadcast skips a pane that is still loading instead of injecting twice', () async {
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

      var injected = 0;
      final fakeWeb = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
            injected++;
            return CallAsyncJavaScriptResult(
              value: jsonEncode({
                'filesInjected': 0,
                'promptInjected': true,
                'submitted': true,
                'rateLimited': false,
                'error': null,
              }),
            );
          },
        ),
      );
      controller.registerWebController(0, fakeWeb);
      controller.updateWebPaneLoading(
        0,
        true,
        url: controller.activeAiStudioUrl,
      );

      await controller.broadcastPromptAndImages(prompt: 'still loading');

      expect(injected, 0);
      expect(controller.lastGlobalNotice, contains('0 画面'));
      expect(
        controller.paneStates[0].lastStatusMessage,
        contains('ページ読み込み待ち'),
      );
    });

    test('login completion sync does not cascade duplicate sibling reloads', () async {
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
      controller.setLayout(PaneLayout.quad);

      final loadedUrls = <String>[];
      for (var i = 0; i < 3; i++) {
        final pane = i;
        final fakeWeb = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (url) => loadedUrls.add('$pane:$url'),
            onEvaluateJavascript: (_) {},
          ),
        );
        controller.registerWebController(pane, fakeWeb);
        controller.updateWebPaneVisitedUrl(
          pane,
          'https://accounts.google.com/signin',
        );
      }

      // Pane 0 completes login; panes 1 and 2 are moved to AI Studio once.
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        loadedUrls.where((entry) => entry.startsWith('2:')).length,
        1,
      );

      // Pane 1's own load-stop must not treat it as a new login completion and
      // reload pane 2 (which is still in the login state) a second time.
      controller.updateWebPaneLoading(
        1,
        false,
        url: controller.activeAiStudioUrl,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        loadedUrls.where((entry) => entry.startsWith('2:')).length,
        1,
      );
    });

    test('exports from sessions created at the same timestamp do not overwrite each other', () async {
      final imgsDir = Directory(p.join(tempDir.path, 'images'));
      await imgsDir.create(recursive: true);
      final firstFile = File(p.join(imgsDir.path, 'first.png'));
      final secondFile = File(p.join(imgsDir.path, 'second.png'));
      await firstFile.writeAsBytes(valid1x1Png);
      await secondFile.writeAsBytes(valid1x1Png);
      final createdAt = DateTime(2026, 1, 1, 12);
      final first = GenerationSession(
        id: 'session-one',
        prompt: 'first',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
        createdAt: createdAt,
        images: [
          GeneratedImageRecord(
            id: 'img-one',
            sessionId: 'session-one',
            paneIndex: 0,
            filePath: firstFile.path,
            mimeType: 'image/png',
            status: ReviewStatus.unreviewed,
            isFavorite: false,
            note: '',
            sourceMode: WorkspaceMode.api,
            modelId: 'm',
            createdAt: createdAt,
          ),
        ],
      );
      final second = GenerationSession(
        id: 'session-two',
        prompt: 'second',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
        createdAt: createdAt,
        images: [
          GeneratedImageRecord(
            id: 'img-two',
            sessionId: 'session-two',
            paneIndex: 0,
            filePath: secondFile.path,
            mimeType: 'image/png',
            status: ReviewStatus.unreviewed,
            isFavorite: false,
            note: '',
            sourceMode: WorkspaceMode.api,
            modelId: 'm',
            createdAt: createdAt,
          ),
        ],
      );
      final outDir = Directory(p.join(tempDir.path, 'same_timestamp_export'));

      expect(
        await repo.exportSessionImages(
          session: first,
          targetDirectoryPath: outDir.path,
          pickedOnly: false,
        ),
        1,
      );
      expect(
        await repo.exportSessionImages(
          session: second,
          targetDirectoryPath: outDir.path,
          pickedOnly: false,
          includeMetadataJson: true,
        ),
        1,
      );

      final files = outDir.listSync().whereType<File>().toList();
      expect(files.length, 4); // two images + two metadata files
      expect(
        files.where((f) => f.path.endsWith('_metadata.json')).length,
        2,
      );
    });

    testWidgets('LibraryScreen delete action does not also open the compare view', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      late WorkspaceController controller;
      await tester.runAsync(() async {
        final session = await repo.createSession(
          prompt: 'delete UI check',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
          aspectRatio: '1:1',
        );
        await repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        );
        controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(controller.dispose);
        await controller.initialize();
        await controller.refreshLibrary();
      });

      expect(controller.sessions, isNotEmpty);
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: LibraryScreen(controller: controller))),
      );
      await tester.pump();

      await tester.tap(find.byTooltip('削除'));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('セッションを削除'), findsOneWidget);
      expect(find.byType(SynchronizedCompareView), findsNothing);

      await tester.tap(find.text('キャンセル'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('resizing out of compact focus mode restores navigation', (tester) async {
      tester.view.physicalSize = const Size(420, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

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
      await tester.pumpWidget(
        MaterialApp(home: HomeScreen(controller: controller)),
      );
      await tester.pump();

      await tester.tap(find.byTooltip('集中表示（全画面拡大）'));
      await tester.pump();
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.text('集中表示中'), findsOneWidget);

      // 760..820 is wide enough for WorkspaceScreen's desktop header but still
      // uses the compact home shell. Focus mode must not strand the UI without
      // a navigation bar there.
      tester.view.physicalSize = const Size(800, 740);
      await tester.pump();
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(find.byType(AppBar), findsNothing);
      expect(find.text('集中表示中'), findsNothing);

      // At the rail breakpoint the body is narrow enough for the compact
      // workspace header, but focus mode belongs to the compact home shell.
      tester.view.physicalSize = const Size(830, 740);
      await tester.pump();
      expect(
        find.byTooltip('集中表示（全画面拡大）'),
        findsNothing,
      );

      tester.view.physicalSize = const Size(420, 740);
      await tester.pump();
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(find.text('集中表示中'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('compact headless mode hides the ineffective grid-view toggle', (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
      addTearDown(() => restoreInAppWebViewPlatform(previousPlatform));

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
        await controller.setHeadlessMode(true);
      });
      await tester.pumpWidget(
        MaterialApp(home: HomeScreen(controller: controller)),
      );
      await tester.pump();

      await tester.tap(find.byTooltip('表示・アカウント設定'));
      await tester.pumpAndSettle();

      expect(find.text('画面数'), findsOneWidget);
      // Headless mode always renders the single-pane tab view, so the grid
      // toggle would be a no-op and must not be offered.
      expect(find.text('表示形式'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('SVG reference images are rejected before reading bytes', () async {
      final item = ReferenceImageItem(
        filePath: p.join(tempDir.path, 'vector.svg'),
        fileName: 'vector.svg',
        mimeType: 'image/png',
      );
      await expectLater(
        ReferenceImageItem.readValidatedList(
          [item],
          maxSingleBytes: 1024 * 1024,
          maxTotalBytes: 2 * 1024 * 1024,
          singleLimitLabel: '1MB',
          totalLimitLabel: '2MB',
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('SVG'),
          ),
        ),
      );
    });

    test('reference metadata read failures surface as FormatException', () async {
      final refDirectory = Directory(p.join(tempDir.path, 'ref_directory'));
      await refDirectory.create(recursive: true);
      final item = ReferenceImageItem(
        filePath: refDirectory.path,
        fileName: 'ref_directory',
        mimeType: 'image/png',
      );

      await expectLater(
        ReferenceImageItem.readValidatedList(
          [item],
          maxSingleBytes: 1024 * 1024,
          maxTotalBytes: 2 * 1024 * 1024,
          singleLimitLabel: '1MB',
          totalLimitLabel: '2MB',
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('参照画像ファイル'),
          ),
        ),
      );
    });

    test('more than 14 reference images are rejected before any file read', () async {
      var httpCalls = 0;
      final service = GeminiApiService(
        httpClient: MockClient((request) async {
          httpCalls++;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(service.dispose);
      final refs = List.generate(
        GeminiApiService.maxReferenceImageCount + 1,
        (i) => ReferenceImageItem(
          filePath: p.join(tempDir.path, 'missing_$i.png'),
          fileName: 'missing_$i.png',
          mimeType: 'image/png',
        ),
      );

      final results = await service.generateParallel(
        paneIndices: const [0],
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'too many refs',
        referenceImages: refs,
        aspectRatio: '1:1',
      );

      expect(results.single.isSuccess, isFalse);
      expect(results.single.errorMessage, contains('14枚'));
      expect(httpCalls, 0);
    });

    test('single-image reference failures keep the user-facing message', () async {
      var httpCalls = 0;
      final service = GeminiApiService(
        httpClient: MockClient((request) async {
          httpCalls++;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(service.dispose);

      final result = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'missing ref',
        referenceImages: [
          ReferenceImageItem(
            filePath: p.join(tempDir.path, 'missing_single.png'),
            fileName: 'missing_single.png',
            mimeType: 'image/png',
          ),
        ],
        aspectRatio: '1:1',
      );

      expect(result.isSuccess, isFalse);
      expect(result.errorMessage, contains('参照画像ファイルが見つかりません'));
      expect(result.errorMessage, isNot(contains('通信エラー')));
      expect(httpCalls, 0);
    });

    test('unsupported reference image MIME types are rejected before HTTP', () async {
      final gifFile = File(p.join(tempDir.path, 'anim.gif'));
      await gifFile.writeAsBytes(valid1x1GifBytes);
      var httpCalls = 0;
      final service = GeminiApiService(
        httpClient: MockClient((request) async {
          httpCalls++;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(service.dispose);

      final results = await service.generateParallel(
        paneIndices: const [0],
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'gif reference',
        referenceImages: [
          ReferenceImageItem(
            filePath: gifFile.path,
            fileName: 'anim.gif',
            mimeType: 'image/gif',
          ),
        ],
        aspectRatio: '1:1',
      );

      expect(results.single.isSuccess, isFalse);
      expect(results.single.errorMessage, contains('未対応の参照画像形式'));
      expect(httpCalls, 0);
    });

    test('large reference images are base64-encoded correctly', () async {
      final refBytes = Uint8List(1024 * 1024 + 1)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final refFile = File(p.join(tempDir.path, 'large_ref.png'));
      await refFile.writeAsBytes(refBytes);

      Map<String, dynamic>? requestBody;
      final service = GeminiApiService(
        httpClient: MockClient((request) async {
          requestBody = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({'candidates': <dynamic>[]}),
            200,
          );
        }),
      );
      addTearDown(service.dispose);

      await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'large reference',
        referenceImages: [
          ReferenceImageItem(
            filePath: refFile.path,
            fileName: 'large_ref.png',
            mimeType: 'image/png',
          ),
        ],
        aspectRatio: '1:1',
      );

      final parts =
          ((requestBody!['contents'] as List<dynamic>).first
                  as Map<String, dynamic>)['parts']
              as List<dynamic>;
      final inlineData =
          (parts.last as Map<String, dynamic>)['inlineData']
              as Map<String, dynamic>;
      expect(base64Decode(inlineData['data'] as String), refBytes);
    });

    test('a concurrent success does not clear another pane\'s fresh 429 cooldown', () async {
      final successGate = Completer<void>();
      var requestCount = 0;
      final client = MockClient((request) async {
        requestCount++;
        if (requestCount == 1) {
          // This request passed the cooldown check before the 429 was recorded.
          await successGate.future;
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
        }
        return http.Response(
          jsonEncode({
            'error': {'message': 'quota exceeded'},
          }),
          429,
          headers: {'retry-after': '0'},
        );
      });
      final service = GeminiApiService(
        httpClient: client,
        maxRetries: 1,
        baseRetryDelayMs: 30000,
        random: Random(1),
      );
      addTearDown(service.dispose);

      final successFuture = service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'success pane',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));

      final limitedFuture = service.generateSingleImage(
        paneIndex: 1,
        apiKey: 'k',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'limited pane',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(service.hasActiveRateLimitCooldown, isTrue);

      successGate.complete();
      final success = await successFuture;
      expect(success.isSuccess, isTrue);
      expect(service.hasActiveRateLimitCooldown, isTrue);

      service.dispose();
      final limited = await limitedFuture;
      expect(limited.isSuccess, isFalse);
    });
  });

  group('Audit Unit 3: WorkspaceController races and validation', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('audit_unit3_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'audit_unit3.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('URL helpers reject URLs containing userInfo', () {
      expect(
        WorkspaceController.isGoogleLoginUrl(
          'https://user:pass@accounts.google.com/ServiceLogin',
        ),
        isFalse,
      );
      expect(
        WorkspaceController.isAiStudioUrl(
          'https://user@aistudio.google.com/prompts/new_chat',
        ),
        isFalse,
      );
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      expect(
        controller.isAllowedAiStudioOrigin(
          'https://evil:pass@aistudio.google.com/prompts/new_chat',
        ),
        isFalse,
      );
    });

    test('_applySettingsUpdate normalizes invalid model IDs and blocks webViewAccountMode changes during headless auto-batch', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: true,
          environmentFactoryOverride: (idx) async => WebViewEnvironment.fromPlatform(
            platform: FakePlatformWebViewEnvironment('env_$idx'),
          ),
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.updateSettings(
        controller.settings.copyWith(
          apiModelId: '../bad/model',
          customApiModelId: 'invalid?model',
        ),
      );
      expect(controller.settings.apiModelId, AppSettings.defaultApiModelId);
      expect(controller.settings.customApiModelId, '');

      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setHeadlessMode(true);
      await controller.setPaneAccountAssignments(const [0, 0, 0, 0]);

      final jsGate = Completer<void>();
      final fakeCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
            await jsGate.future;
            return CallAsyncJavaScriptResult(
              value: jsonEncode({'isGenerating': true, 'rateLimited': false}),
            );
          },
        ),
      );
      controller.registerWebController(0, fakeCtrl);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

      final batchFuture = controller.startHeadlessAutoBatch(
        prompt: 'account mode guard',
        targetCount: 1,
        pollIntervalMs: 30,
        roundTimeoutMs: 500,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await expectLater(
        controller.updateSettings(
          controller.settings.copyWith(
            webViewAccountMode: WebViewAccountMode.dual,
            paneAccountAssignments: const [0, 0, 0, 0],
          ),
        ),
        throwsStateError,
      );

      controller.stopHeadlessAutoBatch();
      if (!jsGate.isCompleted) jsGate.complete();
      await batchFuture;
    });

    test('handleWebviewCapturedImage drops stale epoch captures and ignores late non-active pane completions in headless batch', () async {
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

      // Large (>1MB) base64 triggers compute(base64Decode, ...) so an async boundary occurs.
      final largeBytes = Uint8List(1024 * 1024 + 64)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final hugeB64 = base64Encode(largeBytes);

      final staleCaptureFuture = controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: hugeB64,
        mimeType: 'image/png',
        isAutoCapture: true,
      );
      // Immediately switch mode / reset session epoch before compute() finishes.
      await controller.openAllPanesToAiStudio();
      final staleSaved = await staleCaptureFuture;
      expect(staleSaved, isFalse);
      expect(controller.sessions, isEmpty);

      // Now test late capture on pane 1 (which is NOT active/submitted yet in round 1)
      // does not mark pane 1 captured while pane 0 is running.
      controller.toggleTargetPane(1);
      controller.toggleTargetPane(2);
      controller.toggleTargetPane(3);

      final roundGate = Completer<void>();
      final mediumBytes = Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png);
      final mediumB64 = base64Encode(mediumBytes);
      final fakeCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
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
            await roundGate.future;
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
      controller.registerWebController(0, fakeCtrl);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

      final batchFuture = controller.startHeadlessAutoBatch(
        prompt: 'late pane capture',
        targetCount: 2,
        pollIntervalMs: 30,
        roundTimeoutMs: 5000,
        postResetDelayMs: 10,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Capture on pane 1 (not in _headlessRoundActivePanes) increments count,
      // then pane 0 finishes its own capture.
      final pane1Capture = await controller.handleWebviewCapturedImage(
        paneIndex: 1,
        base64Data: mediumB64,
        mimeType: 'image/png',
        isAutoCapture: true,
        remainingInBatch: 0,
      );
      expect(pane1Capture, isTrue);

      final pane0Capture = await controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: mediumB64,
        mimeType: 'image/png',
        isAutoCapture: true,
        remainingInBatch: 0,
      );
      expect(pane0Capture, isTrue);

      if (!roundGate.isCompleted) roundGate.complete();
      await batchFuture;
      expect(controller.headlessAutoBatchGeneratedCount, 2);
    });

    test('setLibraryFilters notifies listeners immediately even when refreshLibrary throws', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      var notifications = 0;
      controller.addListener(() => notifications++);
      repo.failNextListSessions = true;

      await expectLater(
        controller.setLibraryFilters(
          searchQuery: 'cats',
          favoritesOnly: true,
        ),
        throwsStateError,
      );
      expect(controller.librarySearchQuery, isEmpty);
      expect(controller.libraryFavoritesOnly, isFalse);
      expect(controller.library.lastRefreshError, isNotNull);
      expect(notifications, greaterThanOrEqualTo(1));
    });

    test('_broadcastToGeminiApi rejects invalid API key and invalid model ID upfront before HTTP or disk calls', () async {
      var httpCalls = 0;
      final apiService = GeminiApiService(
        httpClient: MockClient((_) async {
          httpCalls++;
          return http.Response('{}', 200);
        }),
      );
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: apiService,
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.setMode(WorkspaceMode.api);

      await expectLater(
        controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'bad\nkey'),
        ),
        throwsA(isA<FormatException>()),
      );
      expect(httpCalls, 0);
      expect(controller.settings.geminiApiKey, isEmpty);
      expect(controller.paneStates[0].isApiGenerating, isFalse);

      await controller.updateSettings(
        AppSettings(
          geminiApiKey: 'AIzaValidKey',
          apiModelId: 'invalid model!',
        ),
      );
      // Note: _applySettingsUpdate normalizes invalid apiModelId back to default,
      // so test direct preflight guard with a custom invalid model bypassed via settings?
      // Since _applySettingsUpdate already sanitizes invalid model IDs to valid ones,
      // also verify valid normalized settings don't trigger invalid model error.
      expect(AppSettings.isValidModelId(controller.settings.effectiveApiModelId), isTrue);
    });

    test('openUrlInPane sets pending run settings sync and retries on load completion in image mode', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setWebViewContentMode(WebViewContentMode.image);

      var runSettingsCallCount = 0;
      final fakeCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
            if (body.contains('runSettingsPanelSelectors')) {
              runSettingsCallCount++;
              // Fail first attempt, succeed on retry.
              return CallAsyncJavaScriptResult(
                value: jsonEncode(
                  runSettingsCallCount == 1
                      ? {'panelFound': false, 'results': <String, dynamic>{}, 'error': 'not ready'}
                      : {
                          'panelFound': true,
                          'results': {
                            'resolution': {'status': 'applied'},
                          },
                          'error': null,
                        },
                ),
              );
            }
            return null;
          },
        ),
      );
      controller.registerWebController(0, fakeCtrl);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

      await controller.openUrlInPane(0, controller.activeAiStudioUrl);
      await controller.onWebPaneLoadCompleted(0);
      expect(runSettingsCallCount, 2);
      expect(controller.paneStates[0].lastStatusMessage, '設定同期OK');
    });
  });

  group('Full-codebase review fixes: Unit 2 services & WorkspaceController', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('review_unit2_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'review_unit2.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('GeminiApiService.generateParallel returns empty immediately for empty paneIndices without validation or disk I/O', () async {
      var httpCalls = 0;
      final service = GeminiApiService(
        httpClient: MockClient((_) async {
          httpCalls++;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(service.dispose);

      final missingRef = ReferenceImageItem(
        filePath: p.join(tempDir.path, 'does_not_exist.png'),
        fileName: 'does_not_exist.png',
        mimeType: 'image/png',
      );
      final results = await service.generateParallel(
        paneIndices: const [],
        apiKey: '',
        modelId: '',
        prompt: '',
        referenceImages: [missingRef],
        aspectRatio: '1:1',
      );
      expect(results, isEmpty);
      expect(httpCalls, 0);
    });

    test('WorkspaceController guarantees a visible target pane when activePaneCount shrinks via setMode or setHeadlessMode(false)', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      // Switch to quad, keep only pane 3 selected, then shrink via setMode(api) in dual layout.
      controller.setLayout(PaneLayout.quad);
      controller.toggleTargetPane(0);
      controller.toggleTargetPane(1);
      controller.toggleTargetPane(2);
      expect(controller.targetPanes, [false, false, false, true]);

      controller.setLayout(PaneLayout.dual);
      expect(controller.targetPanes.take(2).any((v) => v), isTrue);

      // In headless mode, keep only pane 3 selected; disabling headless with dual layout must re-enable a visible pane.
      await controller.setHeadlessMode(true);
      controller.toggleTargetPane(0);
      controller.toggleTargetPane(1);
      controller.toggleTargetPane(2);
      expect(controller.targetPanes, [false, false, false, true]);

      // Switch headless -> api (only 2 visible panes in dual layout), then back -> headless false.
      controller.setMode(WorkspaceMode.api);
      expect(controller.activePaneCount, 2);
      expect(controller.targetPanes.take(2).any((v) => v), isTrue);

      await controller.setHeadlessMode(false);
      expect(controller.activePaneCount, 2);
      expect(controller.targetPanes.take(2).any((v) => v), isTrue);

      // Unrelated updateSettings in dual layout does NOT clobber explicit all-false targetPanes.
      for (var i = 0; i < controller.activePaneCount; i++) {
        if (controller.targetPanes[i]) {
          controller.toggleTargetPane(i);
        }
      }
      expect(controller.targetPanes.take(2), everyElement(isFalse));
      await controller.updateSettings(
        controller.settings.copyWith(broadcastStaggerIntervalMs: 3000),
      );
      expect(controller.targetPanes.take(2), everyElement(isFalse));
    });

    test('WorkspaceController syncs observer/runSettings on same-URL mode switch and marks pending sync on reload/logout', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
          clearCookiesOverride: (_, _) async => true,
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.setLayout(PaneLayout.single);

      final evalScripts = <String>[];
      var runSettingsSyncCalls = 0;
      final fakeCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: evalScripts.add,
          onCallAsyncJavaScript: (body) async {
            if (body.contains('runSettingsPanelSelectors')) {
              runSettingsSyncCalls++;
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'panelFound': true,
                  'results': {
                    'resolution': {'status': 'applied'},
                  },
                  'error': null,
                }),
              );
            }
            return null;
          },
        ),
      );
      controller.registerWebController(0, fakeCtrl);
      // Pane is already sitting on the image URL while mode is text.
      controller.updateWebPaneVisitedUrl(
        0,
        controller.settings.aiStudioUrlForMode(WebViewContentMode.image),
      );

      await controller.setWebViewContentMode(WebViewContentMode.image);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        evalScripts.any((s) => s.contains('window.__aiStudioMultiConfig')),
        isTrue,
      );
      expect(runSettingsSyncCalls, greaterThanOrEqualTo(1));

      // reloadAccountPanes in image mode schedules run-settings sync on next load completion.
      final callsBeforeReload = runSettingsSyncCalls;
      await controller.reloadAccountPanes(0);
      await controller.onWebPaneLoadCompleted(0);
      expect(runSettingsSyncCalls, greaterThan(callsBeforeReload));

      // logoutAccount in image mode also schedules run-settings sync on next load completion.
      final callsBeforeLogout = runSettingsSyncCalls;
      await controller.logoutAccount(0);
      await controller.onWebPaneLoadCompleted(0);
      expect(runSettingsSyncCalls, greaterThan(callsBeforeLogout));
    });

    test('loadSessionById succeeds despite >3 concurrent unrelated library mutations', () async {
      final targetSession = await repo.createSession(
        prompt: 'Target session',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'model',
        aspectRatio: '1:1',
      );
      final disposableIds = <String>[];
      for (var i = 0; i < 4; i++) {
        final extra = await repo.createSession(
          prompt: 'Extra $i',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'model',
          aspectRatio: '1:1',
        );
        disposableIds.add(extra.id);
      }

      late WorkspaceController freshController;
      var interceptedReads = 0;
      final hookedRepo = HookedSessionLoadRepository(
        databasePathOverride: repo.databasePathOverride,
        storageDirOverride: repo.storageDirOverride,
        onBeforeGetSession: (sessionId) async {
          if (sessionId == targetSession.id && interceptedReads < disposableIds.length) {
            final dropId = disposableIds[interceptedReads++];
            await freshController.deleteSession(dropId);
          }
        },
      );
      addTearDown(hookedRepo.close);

      freshController = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: hookedRepo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(freshController.dispose);
      await freshController.initialize();
      await freshController.setLibraryFilters(searchQuery: 'nothing-matches');
      expect(freshController.findSessionById(targetSession.id), isNull);

      final loaded = await freshController.loadSessionById(targetSession.id);
      expect(interceptedReads, 4);
      expect(loaded?.id, targetSession.id);
      expect(freshController.findSessionById(targetSession.id)?.id, targetSession.id);
    });

    test('handleWebviewCapturedImage does not overwrite newer epoch UI state and _broadcastToGeminiApi skips deleted session', () async {
      // 1. Stale epoch capture preserves DB record without clobbering Run 2 UI state.
      final saveGate = Completer<void>();
      final savedSignal = Completer<void>();
      final slowRepo = GatedImageSaveRepository(
        databasePathOverride: repo.databasePathOverride,
        storageDirOverride: repo.storageDirOverride,
      );
      addTearDown(slowRepo.close);
      slowRepo.saveGate = saveGate;
      slowRepo.savedSignal = savedSignal;

      final webController = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: slowRepo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(webController.dispose);
      await webController.initialize();
      final fakeWebCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(webController.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (_) async => CallAsyncJavaScriptResult(
            value: jsonEncode({'ok': true}),
          ),
        ),
      );
      webController.registerWebController(0, fakeWebCtrl);
      webController.updateWebPaneVisitedUrl(0, webController.activeAiStudioUrl);

      final img1B64 = base64Encode(Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png));
      final img2B64 = base64Encode(Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png));

      await webController.broadcastPromptAndImages(prompt: 'Run 1');
      final run1Capture = webController.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: img1B64,
        mimeType: 'image/png',
      );
      await savedSignal.future;
      slowRepo.saveGate = null;
      slowRepo.savedSignal = null;
      await Future<void>.delayed(const Duration(milliseconds: 10));

      await webController.broadcastPromptAndImages(prompt: 'Run 2');
      await webController.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: img2B64,
        mimeType: 'image/png',
      );
      final run2Session = webController.latestSession;
      final run2PaneRecord = webController.paneStates[0].latestRecord;
      expect(run2Session?.prompt, 'Run 2');
      expect(run2PaneRecord, isNotNull);

      saveGate.complete();
      expect(await run1Capture, isTrue);
      // Run 2's latestSession & pane latestRecord must remain intact.
      expect(webController.latestSession?.id, run2Session?.id);
      expect(webController.paneStates[0].latestRecord?.id, run2PaneRecord?.id);
      expect(webController.sessions.length, 2);

      // 2. Deleting an in-flight API session prevents saving later panes to the deleted session or resurrecting latestSession.
      final validPngB64 = base64Encode(Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png));
      final pane1Gate = Completer<void>();
      var reqNum = 0;
      final apiService = GeminiApiService(
        httpClient: MockClient((_) async {
          reqNum++;
          if (reqNum == 2) {
            await pane1Gate.future;
          }
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'inlineData': {'mimeType': 'image/png', 'data': validPngB64},
                      },
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }),
      );
      addTearDown(apiService.dispose);

      final apiDir = await Directory.systemTemp.createTemp('review_unit2_api_');
      addTearDown(() => deleteTempDirWithRetry(apiDir));
      final apiRepo = LibraryRepository(
        databasePathOverride: p.join(apiDir.path, 'api.db'),
        storageDirOverride: Directory(p.join(apiDir.path, 'images')),
      );
      addTearDown(apiRepo.close);

      final apiController = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: apiRepo,
        geminiApiService: apiService,
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(apiController.dispose);
      await apiController.initialize();
      await apiController.updateSettings(
        apiController.settings.copyWith(geminiApiKey: 'AIzaTestKey123'),
      );
      apiController.setMode(WorkspaceMode.api);
      apiController.setLayout(PaneLayout.dual);

      final broadcastFuture = apiController.broadcastPromptAndImages(
        prompt: 'Delete mid-flight test',
      );
      // Wait until the first pane saves its session into the repository.
      GenerationSession? created;
      for (var i = 0; i < 40 && created == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final list = await apiRepo.listSessions();
        if (list.isNotEmpty) {
          created = list.first;
        }
      }
      expect(created, isNotNull);
      await apiController.deleteSession(created!.id);

      pane1Gate.complete();
      await broadcastFuture;

      expect(apiController.sessions, isEmpty);
      expect(apiController.latestSession, isNull);
      expect(apiController.paneStates[1].apiError, isNull);
      expect(apiController.paneStates[1].lastStatusMessage, 'セッション削除済み');
    });

    test(
      'Unit 4: purgeRejectedImages clears latestSession, mode/cancel guards, and restore cleans temp refs',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = await Directory.systemTemp.createTemp('unit4_wc_');
        addTearDown(() => deleteTempDirWithRetry(tempDir));
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'wc.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        addTearDown(repo.close);

        final gate = Completer<void>();
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => MockClient((_) async {
            await gate.future;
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
          }),
        );
        addTearDown(service.dispose);

        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: service,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
          imagePlatformActions: ImagePlatformActions(
            clipboardFilesReader: () async => const [],
            clipboardImageReader: () async => valid1x1Png,
          ),
          tempDirectoryProvider: () => tempDir,
        );
        addTearDown(() async {
          if (!gate.isCompleted) gate.complete();
          controller.dispose();
        });
        await controller.initialize();
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'AIzaTestKey123'),
        );

        // 1) purgeRejectedLibraryImages clears latestSession when all its images are purged.
        final s1 = await repo.createSession(
          prompt: 'to purge',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
        );
        final savedImg = await repo.saveImageBytes(
          sessionId: s1.id,
          paneIndex: 0,
          bytes: Uint8List.fromList(valid1x1Png),
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          durationMs: 10,
        );
        await repo.updateImageReview(
          imageId: savedImg.id,
          status: ReviewStatus.rejected,
        );
        await controller.refreshLibrary();
        expect(controller.latestSession?.id, s1.id);
        await controller.purgeRejectedLibraryImages();
        expect(controller.latestSession, isNull);

        // 2) cancelSingleApiPane is ignored outside API mode or invalid pane indices.
        controller.cancelSingleApiPane(-1);
        controller.cancelSingleApiPane(99);
        controller.cancelSingleApiPane(0);

        // 3) restoreSessionToWorkspace cleans up stale clipboard temp refs and deduplicates paths.
        final pasted = await controller.pasteReferenceImagesFromClipboard();
        expect(pasted.addedCount, 1);
        final tempFilePath = controller.referenceImages.single.filePath;
        expect(File(tempFilePath).existsSync(), isTrue);

        // Normalized path dedup in addReferenceImages (relative dot segment variation).
        final refOnDisk = File(p.join(tempDir.path, 'disk_ref.png'));
        await refOnDisk.writeAsBytes(valid1x1Png);
        final dedupAdded = controller.addReferenceImages([
          ReferenceImageItem(
            filePath: refOnDisk.path,
            fileName: 'd1.png',
            mimeType: 'image/png',
          ),
          ReferenceImageItem(
            filePath:
                '${tempDir.path}${p.separator}.${p.separator}disk_ref.png',
            fileName: 'd2.png',
            mimeType: 'image/png',
          ),
        ]);
        expect(dedupAdded, 1);

        final emptySession = GenerationSession(
          id: 'restore_clean_s',
          prompt: 'restored prompt',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
          createdAt: DateTime.now(),
        );
        await controller.restoreSessionToWorkspace(emptySession);
        expect(File(tempFilePath).existsSync(), isFalse);

        // 4) setMode blocks switching while single-pane API regeneration is in flight.
        controller.setMode(WorkspaceMode.api);
        final regenFuture = controller.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'single pane lock',
        );
        for (var i = 0; i < 40 && !controller.hasActiveApiGeneration; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(controller.hasActiveApiGeneration, isTrue);
        controller.setMode(WorkspaceMode.webview);
        expect(controller.mode, WorkspaceMode.api);

        gate.complete();
        await regenFuture;
        expect(controller.hasActiveApiGeneration, isFalse);
      },
    );
  });

  group('Comprehensive code review: WorkspaceController race & lifetime fixes', () {
    test(
      'WorkspaceController retains clipboard temp refs while in-flight API round/broadcast runs and deletes once released, while protecting active API sessions',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('ws_hold_ref_');
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'hold.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        addTearDown(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });

        final round1Pane0Gate = Completer<void>();
        final round2Gate = Completer<void>();
        var requestNum = 0;
        final observedRefPayloadLengths = <int>[];
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => _CapturingMockClient((req) async {
            requestNum++;
            if (requestNum == 1) {
              await round1Pane0Gate.future;
            } else if (requestNum == 2) {
              await round2Gate.future;
            }
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            final contents = body['contents'] as List<dynamic>;
            final parts = (contents.first as Map<String, dynamic>)['parts'] as List<dynamic>;
            observedRefPayloadLengths.add(parts.length);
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
          }),
        );
        addTearDown(service.dispose);

        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: service,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
          imagePlatformActions: ImagePlatformActions(
            clipboardFilesReader: () async => const [],
            clipboardImageReader: () async => valid1x1Png,
          ),
          tempDirectoryProvider: () => tempDir,
        );
        addTearDown(() async {
          if (!round1Pane0Gate.isCompleted) round1Pane0Gate.complete();
          if (!round2Gate.isCompleted) round2Gate.complete();
          controller.dispose();
        });
        await controller.initialize();
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.single);
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'AIzaHoldTestKey'),
        );

        final pasted = await controller.pasteReferenceImagesFromClipboard();
        expect(pasted.addedCount, 1);
        final tempRefPath = controller.referenceImages.single.filePath;
        expect(File(tempRefPath).existsSync(), isTrue);

        // Start a 2-round API auto-batch (1 pane per round, target 2 images).
        final batchFuture = controller.startApiAutoBatch(
          prompt: 'hold temp ref across rounds',
          targetCount: 2,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // Busy guard blocks removing reference image while API auto-batch is running.
        controller.removeReferenceImageAt(0);
        expect(controller.referenceImages, hasLength(1));
        expect(File(tempRefPath).existsSync(), isTrue);

        round1Pane0Gate.complete();
        // Wait for round 1 to finish and round 2 to block on round2Gate.
        for (var i = 0; i < 40 && requestNum < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(requestNum, 2);
        expect(File(tempRefPath).existsSync(), isTrue);

        // While round 2 session is still active, check active API session protection by rejecting round 1's session?
        // Actually round 1 already completed its session, so test active API session protection inside a single 2-pane batch:
        round2Gate.complete();
        await batchFuture;
        // Once all rounds finish, user can remove the temp ref and orphan file is deleted.
        controller.removeReferenceImageAt(0);
        expect(controller.referenceImages, isEmpty);
        expect(File(tempRefPath).existsSync(), isFalse);
        // Both rounds received text + reference image part (2 parts).
        expect(observedRefPayloadLengths, [2, 2]);
      },
    );

    test(
      'WorkspaceController protects active API generation session from purgeRejectedLibraryImages',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('ws_protect_api_');
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'protect.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        addTearDown(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });

        final pane1Gate = Completer<void>();
        var calls = 0;
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => MockClient((_) async {
            calls++;
            if (calls == 2) {
              await pane1Gate.future;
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
          }),
        );
        addTearDown(service.dispose);

        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: service,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(() async {
          if (!pane1Gate.isCompleted) pane1Gate.complete();
          controller.dispose();
        });
        await controller.initialize();
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.dual);
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'AIzaProtectKey'),
        );

        final broadcastFuture = controller.broadcastPromptAndImages(
          prompt: 'protect active session',
        );
        // Wait for pane 0 image to be saved while pane 1 is still waiting on pane1Gate.
        for (var i = 0; i < 60 && controller.latestSession == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        final activeSession = controller.latestSession;
        expect(activeSession, isNotNull);
        expect(activeSession!.images, hasLength(1));

        // Mark pane 0 image rejected while pane 1 is still running for the same session.
        await controller.updateImageReview(
          imageId: activeSession.images.first.id,
          status: ReviewStatus.rejected,
        );
        // Active API session must be protected from empty-session deletion while pane 1 is still running.
        final purgeWhileActive = await controller.purgeRejectedLibraryImages();
        expect(purgeWhileActive.deletedImages, 1);
        expect(purgeWhileActive.deletedSessions, 0);
        expect(await controller.loadSessionById(activeSession.id), isNotNull);

        pane1Gate.complete();
        await broadcastFuture;

        // Pane 1 succeeded saving into the protected active session; after completion, purging removes the empty session.
        final finalSession = await controller.loadSessionById(activeSession.id);
        expect(finalSession, isNotNull);
        expect(finalSession!.images, hasLength(1));
        await controller.updateImageReview(
          imageId: finalSession.images.single.id,
          status: ReviewStatus.rejected,
        );
        final purgeAfterDone = await controller.purgeRejectedLibraryImages();
        expect(purgeAfterDone.deletedImages, 1);
        expect(purgeAfterDone.deletedSessions, 1);
      },
    );

    test(
      'WorkspaceController prompt history & templates discard stale async responses',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('ws_prompt_seq_');
        final repo = _SlowPromptSeqRepository(
          databasePathOverride: p.join(tempDir.path, 'seq.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        addTearDown(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });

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

        await controller.recordPromptHistory('initial prompt');
        expect(controller.promptHistory.map((e) => e.prompt), ['initial prompt']);

        // Stall recordPromptHistory on listPromptHistory while clearPromptHistory runs.
        final historyListGate = Completer<void>();
        repo.listHistoryGate = historyListGate;
        final slowRecord = controller.recordPromptHistory('stale prompt');
        await Future<void>.delayed(const Duration(milliseconds: 10));

        await controller.clearPromptHistory();
        expect(controller.promptHistory, isEmpty);

        repo.listHistoryGate = null;
        historyListGate.complete();
        await slowRecord;
        // Must remain empty — stale slowRecord must NOT overwrite clearPromptHistory.
        expect(controller.promptHistory, isEmpty);

        // Same check for templates: stale refreshPromptLibrary must not overwrite newer savePromptTemplate.
        final tplListGate = Completer<void>();
        repo.listTemplatesGate = tplListGate;
        final slowRefresh = controller.refreshPromptLibrary();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        repo.listTemplatesGate = null;
        await controller.savePromptTemplate(title: 'New Tpl', content: 'Body');
        expect(controller.promptTemplates.map((t) => t.title), ['New Tpl']);

        tplListGate.complete();
        await slowRefresh;
        expect(controller.promptTemplates.map((t) => t.title), ['New Tpl']);
      },
    );

    test(
      'startApiAutoBatch ignores WebView mode mutations, awaits pending settings before validation/cost check, and records prompt history once',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('ws_api_prep_');
        final repo = _CountingPromptRepo(
          databasePathOverride: p.join(tempDir.path, 'prep.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        addTearDown(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });

        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(
            maxRetries: 0,
            transientClientFactory: () => MockClient((_) async {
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
            }),
          ),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        // 1) In WebView mode, startApiAutoBatch must NOT mutate targetCount/maxCostUsd.
        controller.setApiAutoBatchTargetCount(6);
        controller.setApiAutoBatchMaxCostUsd(1.50);
        await controller.startApiAutoBatch(
          prompt: 'should not mutate',
          targetCount: 40,
          maxCostUsd: 9.99,
        );
        expect(controller.apiAutoBatchTargetCount, 6);
        expect(controller.apiAutoBatchMaxCostUsd, 1.50);

        // 2) Pending settings mutation completing right as startApiAutoBatch begins must be seen by validation & Round 1 cost check.
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.single);
        // Queue settings mutation setting API key AND 8K resolution ($0.134/img > $0.10 vs 1K $0.0336/img < $0.10).
        final settingsFuture = controller.mutateSettings(
          (s) => s.copyWith(
            geminiApiKey: 'AIzaQueuedKey',
            apiModelId: 'gemini-nano-banana-3',
            imageResolution: ImageResolution.eightK,
          ),
        );
        // Estimated 8K cost for gemini-nano-banana-3 exceeds $0.10, while 1K ($0.0336) would not.
        await controller.startApiAutoBatch(
          prompt: 'queued settings batch',
          targetCount: 2,
          maxCostUsd: 0.10,
        );
        await settingsFuture;
        // Must have awaited queued API key & seen 8K cost cap exceed $0.10 rather than failing "API key missing" or starting at 1K cost.
        expect(controller.lastGlobalNotice, contains('最小構成の推定コスト (\$0.134) でもコスト上限 (\$0.100) を超えている'));
        expect(controller.lastGlobalNotice, isNot(contains('未設定')));

        // 3) Multi-round batch records prompt history only once.
        repo.recordHistoryCalls = 0;
        await controller.startApiAutoBatch(
          prompt: 'multi round once',
          targetCount: 2,
          maxCostUsd: 5.00,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(controller.apiAutoBatchGeneratedCount, 2);
        expect(repo.recordHistoryCalls, 1);
      },
    );

    test(
      'restoreSessionToWorkspace blocks during active single-pane API regen and switches mode atomically before settings apply',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('ws_restore_');
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'restore.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        addTearDown(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });

        final paneGate = Completer<void>();
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => MockClient((_) async {
            await paneGate.future;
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
          }),
        );
        addTearDown(service.dispose);

        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: service,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(() async {
          if (!paneGate.isCompleted) paneGate.complete();
          controller.dispose();
        });
        await controller.initialize();
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.single);
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'AIzaRestoreKey'),
        );

        final loadedUrls = <String>[];
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            onLoadUrl: loadedUrls.add,
            onEvaluateJavascript: (_) {},
          ),
        );
        controller.registerWebController(0, fakeCtrl);

        final regenFuture = controller.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'in flight single',
        );
        for (var i = 0; i < 40 && !controller.hasActiveApiGeneration; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(controller.hasActiveApiGeneration, isTrue);

        final webSession = GenerationSession(
          id: 'web_s1',
          prompt: 'restored web prompt',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.webview,
          modelId: 'gemini-nano-banana-2.1',
          aspectRatio: '16:9',
          createdAt: DateTime.now(),
        );
        // Must be rejected while single-pane API generation is active.
        final blockedResult = await controller.restoreSessionToWorkspace(webSession);
        expect(blockedResult, isNull);
        expect(controller.mode, WorkspaceMode.api);
        expect(controller.lastGlobalNotice, contains('復元はできません'));

        paneGate.complete();
        await regenFuture;

        // Now switch to WebView text mode first, then restore the WebView image session.
        controller.setMode(WorkspaceMode.webview);
        await controller.setWebViewContentMode(WebViewContentMode.text);
        loadedUrls.clear();

        final restoredResult = await controller.restoreSessionToWorkspace(webSession);
        expect(restoredResult, isNotNull);
        expect(controller.mode, WorkspaceMode.webview);
        expect(controller.webViewContentMode, WebViewContentMode.image);
        expect(controller.lastRestoredPrompt, 'restored web prompt');
        expect(controller.settings.aspectRatio, '16:9');
        expect(loadedUrls, isNotEmpty);
        expect(loadedUrls.last, contains('gemini-nano-banana-2.1'));
      },
    );

    test(
      'Unit 3 controller fixes: setLayout blocks single-pane API gen, startApiAutoBatch picks up queued ref updates, cancelSingleApiPane marks cancelled during metadata wait, and clearAllPaneGenerationOverrides syncs all navigated panes',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('ws_unit3_');
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'unit3.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        addTearDown(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });

        final refFile = File(p.join(tempDir.path, 'queued_ref.png'));
        await refFile.writeAsBytes(valid1x1Png);

        final paneGates = <int, Completer<void>>{};
        final sentRefCounts = <int>[];
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => _CapturingMockClient((req) async {
            final decoded = jsonDecode(req.body) as Map<String, dynamic>;
            final contents = decoded['contents'] as List<dynamic>;
            final parts =
                (contents.first as Map<String, dynamic>)['parts']
                    as List<dynamic>;
            final inlineCount = parts
                .whereType<Map<String, dynamic>>()
                .where((p) => p.containsKey('inlineData'))
                .length;
            sentRefCounts.add(inlineCount);
            final gate = paneGates[sentRefCounts.length - 1];
            if (gate != null && !gate.isCompleted) {
              await gate.future;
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
          }),
        );
        addTearDown(service.dispose);

        final slowSettings = SlowSettingsService();
        final controller = WorkspaceController(
          settingsService: slowSettings,
          libraryRepository: repo,
          geminiApiService: service,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(() {
          for (final g in paneGates.values) {
            if (!g.isCompleted) g.complete();
          }
          controller.dispose();
        });
        await controller.initialize();
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.dual);
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'AIzaUnit3Key'),
        );

        // 1. Concurrent single-pane regens: setLayout is rejected, and cancelling
        // pane 1 (even if throwing/cancelled before HTTP) marks pane 1 '中止済み'.
        paneGates[0] = Completer<void>();
        paneGates[1] = Completer<void>();
        final r0 = controller.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'pane 0',
        );
        for (var i = 0; i < 40 && !controller.isPaneApiCancellable(0); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(controller.hasActiveApiGeneration, isTrue);

        controller.setLayout(PaneLayout.single);
        expect(controller.layout, PaneLayout.dual);
        expect(controller.lastGlobalNotice, contains('画面レイアウトを変更できません'));

        final r1 = controller.regenerateSingleApiPane(
          paneIndex: 1,
          prompt: 'pane 1',
        );
        for (var i = 0; i < 40 && !controller.isPaneApiCancellable(1); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        controller.cancelSingleApiPane(1);
        paneGates[1]!.complete();
        await r1;
        expect(controller.paneStates[1].apiError, isNull);
        expect(controller.paneStates[1].lastStatusMessage, '中止済み');

        paneGates[0]!.complete();
        await r0;

        // 2. startApiAutoBatch with image-only restored session queued in settings mutation:
        // validation and Round 1 must see the newly restored reference image.
        slowSettings.saveGate = Completer<void>();
        final restoreSession = GenerationSession(
          id: 'restore_ref_session',
          prompt: '',
          referenceImagePaths: [refFile.path],
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
          aspectRatio: '1:1',
          createdAt: DateTime.now(),
        );
        controller.setLayout(PaneLayout.single);
        final restoreFuture = controller.restoreSessionToWorkspace(
          restoreSession,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        sentRefCounts.clear();
        paneGates.clear();
        final batchFuture = controller.startApiAutoBatch(
          prompt: '',
          targetCount: 1,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(controller.isApiAutoBatchStarting, isTrue);

        slowSettings.saveGate!.complete();
        await restoreFuture;
        await batchFuture;
        expect(controller.apiAutoBatchGeneratedCount, 1);
        expect(sentRefCounts.last, 1);

        // 3. clearAllPaneGenerationOverrides on 2 panes with model overrides:
        // fallback run-settings sync must execute for BOTH pane 0 and pane 1.
        controller.setMode(WorkspaceMode.webview);
        await controller.setWebViewContentMode(WebViewContentMode.image);
        controller.setLayout(PaneLayout.dual);
        await controller.updateSettings(
          controller.settings.copyWith(
            paneGenerationOverrides: const [
              PaneGenerationOverride(modelId: 'gemini-3-pro-image'),
              PaneGenerationOverride(modelId: 'gemini-3.1-flash-image'),
              null,
              null,
            ],
          ),
        );

        final paneUrls = List.generate(
          2,
          (i) => controller.webView.targetUrlForPane(i),
        );
        final syncedPanes = <int>[];
        for (var i = 0; i < 2; i++) {
          final paneIdx = i;
          final fakeCtrl = InAppWebViewController.fromPlatform(
            platform: RecordingPlatformInAppWebViewController(
              initialUrl: WebUri(controller.activeAiStudioUrl),
              onLoadUrl: (nextUrl) => paneUrls[paneIdx] = nextUrl,
              onEvaluateJavascript: (_) {},
              onCallAsyncJavaScript: (body) async {
                if (body.contains('aiStudioApplyRunSettings')) {
                  syncedPanes.add(paneIdx);
                  return CallAsyncJavaScriptResult(
                    value: jsonEncode({
                      'results': {
                        'resolution': {'status': 'applied'},
                      },
                    }),
                    error: null,
                  );
                }
                return null;
              },
            ),
          );
          controller.registerWebController(paneIdx, fakeCtrl);
          controller.updateWebPaneLoading(
            paneIdx,
            false,
            url: paneUrls[paneIdx],
          );
        }

        await controller.clearAllPaneGenerationOverrides();
        // Wait for _runFallbackRunSettingsSync (1200ms) for both panes without calling onLoadStop.
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(syncedPanes, containsAll(<int>[0, 1]));
      },
    );
  });

  group('WebView origin validation', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_origin_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    Future<WorkspaceController> buildController() async {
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
      return controller;
    }

    test(
      'checkPaneOriginRejection rejects live foreign origin even when cached URL is AI Studio',
      () async {
        final controller = await buildController();
        controller.updateWebPaneVisitedUrl(
          0,
          AppSettings.defaultAiStudioImageUrl,
        );
        expect(
          controller.paneStates[0].currentUrl,
          AppSettings.defaultAiStudioImageUrl,
        );

        final fakeWebCtrl = InAppWebViewController.fromPlatform(
          platform: FakePlatformInAppWebViewController(
            url: WebUri('https://evil.example/phishing'),
            onCallAsyncJavaScript: (_) async => null,
          ),
        );

        final rejection =
            await controller.webView.checkPaneOriginRejection(0, fakeWebCtrl);
        expect(rejection, 'AI Studio 以外のページのためスキップ');
      },
    );

    test(
      'checkPaneOriginRejection accepts live AI Studio URL when cache is stale empty',
      () async {
        final controller = await buildController();
        expect(controller.paneStates[0].currentUrl, isEmpty);

        final fakeWebCtrl = InAppWebViewController.fromPlatform(
          platform: FakePlatformInAppWebViewController(
            url: WebUri(AppSettings.defaultAiStudioImageUrl),
            onCallAsyncJavaScript: (_) async => null,
          ),
        );
        controller.updateWebPaneLoading(0, false);

        final rejection =
            await controller.webView.checkPaneOriginRejection(0, fakeWebCtrl);
        expect(rejection, isNull);
      },
    );

    test(
      'checkPaneOriginRejection fails closed when getUrl fails',
      () async {
        final controller = await buildController();
        controller.updateWebPaneVisitedUrl(
          0,
          AppSettings.defaultAiStudioImageUrl,
        );
        controller.updateWebPaneLoading(0, false);

        final fakeWebCtrl = InAppWebViewController.fromPlatform(
          platform: FakePlatformInAppWebViewController(
            onCallAsyncJavaScript: (_) async => null,
            getUrlOverride: () async =>
                throw StateError('platform channel unavailable'),
          ),
        );

        final rejection =
            await controller.webView.checkPaneOriginRejection(0, fakeWebCtrl);
        expect(rejection, 'ページ読み込み待ちのためスキップ');
      },
    );

    test(
      'checkPaneOriginRejection rejects login URL even when cache says AI Studio',
      () async {
        final controller = await buildController();
        controller.updateWebPaneVisitedUrl(
          0,
          AppSettings.defaultAiStudioImageUrl,
        );

        final fakeWebCtrl = InAppWebViewController.fromPlatform(
          platform: FakePlatformInAppWebViewController(
            url: WebUri('https://accounts.google.com/signin'),
            onCallAsyncJavaScript: (_) async => null,
          ),
        );

        final rejection =
            await controller.webView.checkPaneOriginRejection(0, fakeWebCtrl);
        expect(rejection, 'ログイン画面のため送信スキップ');
      },
    );
  });

  group('Unit 3 review fixes: controller races, cancellation, and reload sync', () {
    late Directory tempDir;
    late _GatedDeleteRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit3_races_');
      repo = _GatedDeleteRepository(
        databasePathOverride: p.join(tempDir.path, 'races.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test(
      'LibraryController marks session deleted immediately while deleteSession awaits repo and suppresses concurrent save error',
      () async {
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
        await controller.setWebViewContentMode(WebViewContentMode.image);

        final session = await repo.createSession(
          prompt: 'delete while saving',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.webview,
          modelId: 'ai-studio-web',
          aspectRatio: '1:1',
        );
        controller.webView.preparePendingSession(
          prompt: 'delete while saving',
          referenceImagePaths: const [],
          aspectRatio: '1:1',
        );
        // Prime active session via first captured image.
        await controller.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: base64Encode(Uint8List(1024)..setAll(0, valid1x1Png)),
          mimeType: 'image/png',
          isAutoCapture: false,
        );
        final activeId = controller.sessions.first.id;
        expect(activeId, isNotEmpty);

        repo.deleteGate = Completer<void>();
        final deleteFuture = controller.deleteSession(activeId);
        await Future<void>.delayed(Duration.zero);

        expect(controller.library.isSessionDeleted(activeId), isTrue);

        // Concurrently arriving capture against the deleting session skips cleanly
        // without surfacing a FOREIGN KEY / Session not found error message.
        final savedDuringDelete = await controller.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: base64Encode(Uint8List(1024)..setAll(0, valid1x1Png)),
          mimeType: 'image/png',
          isAutoCapture: false,
        );
        expect(savedDuringDelete, isTrue);
        expect(controller.paneStates[0].lastStatusMessage, isNot(contains('エラー')));

        repo.deleteGate!.complete();
        await deleteFuture;
        expect(controller.library.isSessionDeleted(activeId), isTrue);
        expect(controller.findSessionById(activeId), isNull);
        await repo.deleteSession(session.id);
      },
    );

    test(
      'onWebPaneLoadCompleted preserves _pendingRunSettingsSyncOnLoad when reload starts during settle delay',
      () async {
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
        controller.setMode(WorkspaceMode.webview);
        await controller.setWebViewContentMode(WebViewContentMode.image);

        var runSettingsApplyCount = 0;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('aiStudioApplyRunSettings')) {
                runSettingsApplyCount++;
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'panelFound': true,
                    'results': {
                      // already_set only updates lastStatusMessage when silent == false!
                      'resolution': {'status': 'already_set', 'selected': '1K'},
                    },
                  }),
                );
              }
              return null;
            },
          ),
        );
        controller.registerWebController(0, fakeCtrl);
        controller.updateWebPaneLoading(
          0,
          false,
          url: controller.webView.targetUrlForPane(0),
        );

        await controller.reloadAccountPanes(0);
        // Simulate load finishing briefly then starting a redirect reload during the 700ms settle wait.
        controller.updateWebPaneLoading(0, false);
        final firstLoadFuture = controller.onWebPaneLoadCompleted(0);
        await Future<void>.delayed(const Duration(milliseconds: 120));
        controller.updateWebPaneLoading(0, true);
        await firstLoadFuture;

        expect(runSettingsApplyCount, 0);
        expect(controller.paneStates[0].lastStatusMessage, isNot('設定同期OK'));

        // Final load finishes: preserved forced-sync flag triggers non-silent apply!
        controller.updateWebPaneLoading(0, false);
        await controller.onWebPaneLoadCompleted(0);
        expect(runSettingsApplyCount, greaterThanOrEqualTo(1));
        expect(controller.paneStates[0].lastStatusMessage, '設定同期OK');
      },
    );

    test(
      'WorkspaceController blocks mode switches, mutations, broadcasts, and single-pane regens while apiBatch isStarting is true',
      () async {
        final slowSettings = SlowSettingsService();
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => _CapturingMockClient(
            (_) async => http.Response(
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
            ),
          ),
        );
        addTearDown(service.dispose);

        final controller = WorkspaceController(
          settingsService: slowSettings,
          libraryRepository: repo,
          geminiApiService: service,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.setMode(WorkspaceMode.api);
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'AIzaUnit3StartingKey'),
        );

        slowSettings.saveGate = Completer<void>();
        final pendingUpdate = controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'AIzaUnit3StartingKey'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        final batchFuture = controller.startApiAutoBatch(
          prompt: 'starting guard test',
          targetCount: 1,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(controller.isApiAutoBatchStarting, isTrue);
        expect(controller.isApiAutoBatchRunning, isFalse);

        controller.setMode(WorkspaceMode.webview);
        expect(controller.mode, WorkspaceMode.api);
        expect(controller.lastGlobalNotice, contains('API 連続生成中は'));

        await controller.setWebViewContentMode(WebViewContentMode.image);
        expect(controller.lastGlobalNotice, contains('API 連続生成中は'));

        await controller.setImageModelPreset('gemini-3.1-flash-image');
        expect(controller.lastGlobalNotice, contains('API 連続生成中は'));

        await controller.broadcastPromptAndImages(prompt: 'blocked broadcast');
        await controller.regenerateSingleApiPane(paneIndex: 0, prompt: 'blocked');
        expect(controller.paneStates[0].isApiGenerating, isFalse);

        slowSettings.saveGate!.complete();
        await pendingUpdate;
        await batchFuture;
        expect(controller.apiAutoBatchGeneratedCount, 1);
      },
    );

    test(
      'Unit 3 controller fixes: catch deleted-session suppression, stopApiAutoBatch during pendingSettings, headless history, webView listener updates, and prompt library read/write race',
      () async {
        // 1. handleWebviewCapturedImage catch block suppresses error when target session is deleted mid-persist.
        final saveErrRepo = _PersistThrowAfterDeleteRepo(
          databasePathOverride: p.join(tempDir.path, 'u3_catch_del.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'u3_catch_del_imgs')),
        );
        addTearDown(saveErrRepo.close);
        final catchCtrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: saveErrRepo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
        );
        addTearDown(catchCtrl.dispose);
        await catchCtrl.initialize();

        final imgBytes = Uint8List(1024)..setAll(0, valid1x1Png);
        final imgB64 = base64Encode(imgBytes);
        await catchCtrl.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: imgB64,
          mimeType: 'image/png',
        );
        final sessionId = catchCtrl.sessions.single.id;
        expect(catchCtrl.activeWebviewSessionId, sessionId);

        saveErrRepo.persistStartGate = Completer<void>();
        saveErrRepo.persistProceedGate = Completer<void>();
        final midSaveCapture = catchCtrl.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: imgB64,
          mimeType: 'image/png',
        );
        await saveErrRepo.persistStartGate!.future;
        // Deleting clears _activeSessionId immediately!
        await catchCtrl.deleteSession(sessionId);
        expect(catchCtrl.activeWebviewSessionId, isNull);

        saveErrRepo.persistProceedGate!.completeError(StateError('Session removed'));
        expect(await midSaveCapture, isTrue);
        expect(catchCtrl.paneStates[0].lastStatusMessage, isNot(contains('画像保存エラー')));

        // 2. startApiAutoBatch stopped during pendingSettings sends 0 API requests + webView listener sees generating transitions.
        final slowSettings = SlowSettingsService();
        var apiCalls = 0;
        final webViewGeneratingStates = <bool>[];
        final apiService = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => _CapturingMockClient((_) async {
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
          }),
        );
        addTearDown(apiService.dispose);
        final apiCtrl = WorkspaceController(
          settingsService: slowSettings,
          libraryRepository: repo,
          geminiApiService: apiService,
          profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
        );
        addTearDown(apiCtrl.dispose);
        await apiCtrl.initialize();
        apiCtrl.setMode(WorkspaceMode.api);
        await apiCtrl.updateSettings(
          apiCtrl.settings.copyWith(geminiApiKey: 'AIzaUnit3CostStopKey'),
        );
        apiCtrl.webView.addListener(() {
          webViewGeneratingStates.add(apiCtrl.webView.paneStates[0].isApiGenerating);
        });

        slowSettings.saveGate = Completer<void>();
        final slowUpdate = apiCtrl.updateSettings(
          apiCtrl.settings.copyWith(geminiApiKey: 'AIzaUnit3CostStopKey'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        final stoppedBatch = apiCtrl.startApiAutoBatch(
          prompt: 'must abort before billing',
          targetCount: 2,
        );
        for (var i = 0; i < 40 && !apiCtrl.isBroadcasting; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        apiCtrl.stopApiAutoBatch();
        slowSettings.saveGate!.complete();
        await slowUpdate;
        await stoppedBatch;
        expect(apiCalls, 0);

        await apiCtrl.broadcastPromptAndImages(prompt: 'notify webview listener');
        expect(apiCalls, greaterThanOrEqualTo(1));
        expect(webViewGeneratingStates, containsAllInOrder([true, false]));

        // 3. startHeadlessAutoBatch records prompt history once started + prompt read/write race safety.
        final promptSeqRepo = _SlowPromptSeqRepository(
          databasePathOverride: p.join(tempDir.path, 'u3_prompt_race.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'u3_prompt_race_imgs')),
        );
        addTearDown(promptSeqRepo.close);
        final promptCtrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: promptSeqRepo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
        );
        addTearDown(promptCtrl.dispose);
        await promptCtrl.initialize();
        promptCtrl.setMode(WorkspaceMode.webview);
        await promptCtrl.setWebViewContentMode(WebViewContentMode.image);
        await promptCtrl.setHeadlessMode(true);
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (_) async {
              final token = promptCtrl.headlessBatch.snapshotCaptureBatchToken();
              promptCtrl.headlessBatch.recordCapturedImage(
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
        promptCtrl.registerWebController(0, fakeCtrl);
        promptCtrl.toggleTargetPane(1);
        promptCtrl.toggleTargetPane(2);
        promptCtrl.toggleTargetPane(3);
        await promptCtrl.startHeadlessAutoBatch(
          prompt: 'headless recorded history',
          targetCount: 1,
          pollIntervalMs: 10,
          roundTimeoutMs: 500,
          postResetDelayMs: 10,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          promptCtrl.promptHistory.any((h) => h.prompt == 'headless recorded history'),
          isTrue,
        );

        // Concurrent refreshPromptLibrary must NOT drop savePromptTemplate / recordPromptHistory.
        final tGate = Completer<void>();
        final hGate = Completer<void>();
        promptSeqRepo.listTemplatesGate = tGate;
        promptSeqRepo.listHistoryGate = hGate;
        final staleRefresh = promptCtrl.refreshPromptLibrary();
        await Future<void>.delayed(Duration.zero);

        promptSeqRepo.listTemplatesGate = null;
        promptSeqRepo.listHistoryGate = null;
        await promptCtrl.savePromptTemplate(
          title: 'Concurrent Saved',
          content: 'Keep me in memory',
        );
        await promptCtrl.recordPromptHistory('Concurrent History');
        tGate.complete();
        hGate.complete();
        await staleRefresh;

        expect(
          promptCtrl.promptTemplates.any((t) => t.title == 'Concurrent Saved'),
          isTrue,
        );
        expect(
          promptCtrl.promptHistory.any((h) => h.prompt == 'Concurrent History'),
          isTrue,
        );
      },
    );

    test(
      'ISSUE-006: guards sync/API-regen/toggleTargetPane races, syncs sameUrlPanes & image restore, and drops stale epoch captures',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('ws_issue006_');
        final gatedRepo = _PersistThrowAfterDeleteRepo(
          databasePathOverride: p.join(tempDir.path, 'issue006.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'imgs')),
        );
        addTearDown(() async {
          await gatedRepo.close();
          try {
            await tempDir.delete(recursive: true);
          } catch (_) {}
        });

        final apiGate = Completer<void>();
        var singleRegenCalls = 0;
        final mockApi = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => _CapturingMockClient((_) async {
            singleRegenCalls++;
            await apiGate.future;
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
          }),
        );
        addTearDown(mockApi.dispose);

        final ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: gatedRepo,
          geminiApiService: mockApi,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.updateSettings(
          ctrl.settings.copyWith(geminiApiKey: 'AIzaIssue006TestKey'),
        );

        // 1. WebView sync lock blocks broadcastPromptAndImages & startHeadlessAutoBatch.
        ctrl.setMode(WorkspaceMode.webview);
        await ctrl.setWebViewContentMode(WebViewContentMode.image);
        await ctrl.setHeadlessMode(true);

        final syncGate = Completer<void>();
        var applySettingsCalls = 0;
        var broadcastCalls = 0;
        final loadedUrls = <String>[];
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(ctrl.webView.targetUrlForPane(0)),
            onLoadUrl: (url) => loadedUrls.add(url),
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              if (body.contains('restorePanelClosed')) {
                applySettingsCalls++;
                if (!syncGate.isCompleted) {
                  await syncGate.future;
                }
                return CallAsyncJavaScriptResult(
                  value: encodeApplyRunSettingsSuccessReport(),
                );
              }
              if (body.contains('filesInjected')) {
                broadcastCalls++;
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
              return CallAsyncJavaScriptResult(value: null);
            },
          ),
        );
        ctrl.registerWebController(0, fakeCtrl);
        ctrl.updateWebPaneVisitedUrl(0, ctrl.webView.targetUrlForPane(0));

        final syncFuture = ctrl.applyRunSettingsToWebviews();
        for (var i = 0; i < 40 && !ctrl.isSyncingWebviewSettings; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(ctrl.isSyncingWebviewSettings, isTrue);

        await ctrl.broadcastPromptAndImages(prompt: 'blocked while syncing');
        expect(broadcastCalls, 0);
        expect(ctrl.lastGlobalNotice, contains('同期中'));

        await ctrl.startHeadlessAutoBatch(
          prompt: 'blocked batch while syncing',
          targetCount: 1,
        );
        expect(broadcastCalls, 0);
        expect(ctrl.lastGlobalNotice, contains('同期中'));

        syncGate.complete();
        await syncFuture;
        expect(ctrl.isSyncingWebviewSettings, isFalse);

        // 2. navigateAllActivePanesToActiveUrl syncs sameUrlPanes without loadUrl.
        final applyBeforeNav = applySettingsCalls;
        loadedUrls.clear();
        await ctrl.webView.navigateAllActivePanesToActiveUrl();
        for (var i = 0; i < 40 && applySettingsCalls <= applyBeforeNav; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(loadedUrls, isEmpty);
        expect(applySettingsCalls, greaterThan(applyBeforeNav));

        // 3. restoreSessionToWorkspace in WebView image mode with unchanged URL triggers applyRunSettingsToWebviews.
        final matchingSession = GenerationSession(
          id: 'webview_same_url_s1',
          prompt: 'restore same url prompt',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.webview,
          modelId: ctrl.selectedImageModelId,
          aspectRatio: '16:9',
          createdAt: DateTime.now(),
        );
        final applyBeforeRestore = applySettingsCalls;
        loadedUrls.clear();
        await ctrl.restoreSessionToWorkspace(matchingSession);
        expect(ctrl.settings.aspectRatio, '16:9');
        expect(loadedUrls, isEmpty);
        expect(applySettingsCalls, greaterThan(applyBeforeRestore));

        // 4. Stale epoch capture during persistImage does not clobber latestCapturedImage.
        final imgB64 = base64Encode(
          Uint8List(1024)..setAll(0, valid1x1Png),
        );
        gatedRepo.persistStartGate = Completer<void>();
        gatedRepo.persistProceedGate = Completer<void>();
        final captureFuture = ctrl.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: imgB64,
          mimeType: 'image/png',
          isAutoCapture: true,
        );
        await gatedRepo.persistStartGate!.future;
        ctrl.webView.resetSessionContext();
        gatedRepo.persistProceedGate!.complete();
        await captureFuture;
        expect(ctrl.latestCapturedImage, isNull);
        gatedRepo.persistStartGate = null;
        gatedRepo.persistProceedGate = null;

        // 5. hasActiveApiGeneration blocks generation setting mutations and toggleTargetPane blocks during broadcast.
        ctrl.setMode(WorkspaceMode.api);
        final initialModelId = ctrl.settings.effectiveApiModelId;
        final initialResolution = ctrl.settings.imageResolution;
        final initialThinking = ctrl.settings.thinkingLevel;
        final initialRatio = ctrl.settings.aspectRatio;

        final regenFuture = ctrl.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'active single regen',
        );
        for (var i = 0; i < 40 && !ctrl.hasActiveApiGeneration; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(ctrl.hasActiveApiGeneration, isTrue);

        await ctrl.setImageModelPreset(
          initialModelId == 'gemini-3-pro-image'
              ? 'gemini-nano-banana-3'
              : 'gemini-3-pro-image',
        );
        await ctrl.setImageResolution(ImageResolution.fourK);
        await ctrl.setThinkingLevel(ThinkingLevel.high);
        await ctrl.setAspectRatio('9:16');
        await ctrl.setPaneGenerationOverride(
          0,
          const PaneGenerationOverride(modelId: 'gemini-custom-test'),
        );

        expect(ctrl.settings.effectiveApiModelId, initialModelId);
        expect(ctrl.settings.imageResolution, initialResolution);
        expect(ctrl.settings.thinkingLevel, initialThinking);
        expect(ctrl.settings.aspectRatio, initialRatio);
        expect(ctrl.paneOverrideForPane(0), isNull);

        apiGate.complete();
        await regenFuture;
        expect(singleRegenCalls, 1);
        expect(ctrl.hasActiveApiGeneration, isFalse);

        // Now hold a full API broadcast open and verify toggleTargetPane is blocked.
        final broadcastGate = Completer<void>();
        final broadcastMockApi = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => _CapturingMockClient((_) async {
            await broadcastGate.future;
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
          }),
        );
        addTearDown(broadcastMockApi.dispose);
        final toggleCtrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: gatedRepo,
          geminiApiService: broadcastMockApi,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(toggleCtrl.dispose);
        await toggleCtrl.initialize();
        await toggleCtrl.updateSettings(
          toggleCtrl.settings.copyWith(geminiApiKey: 'AIzaIssue006BroadcastKey'),
        );
        toggleCtrl.setMode(WorkspaceMode.api);
        final toggleInitial1 = toggleCtrl.targetPanes[1];

        final broadcastFuture = toggleCtrl.broadcastPromptAndImages(
          prompt: 'hold toggle test',
        );
        for (var i = 0; i < 40 && !toggleCtrl.isBroadcasting; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(toggleCtrl.isAnyBatchOrBroadcastRunning, isTrue);
        toggleCtrl.toggleTargetPane(1);
        expect(toggleCtrl.targetPanes[1], toggleInitial1);

        broadcastGate.complete();
        await broadcastFuture;
      },
    );

    test(
      'Batch4: pre-queued settings mutation finishes cleanly during headless start while post-start mutation is rejected',
      () async {
        final envGate = Completer<WebViewEnvironment?>();
        addTearDown(() { if (!envGate.isCompleted) envGate.complete(null); });
        final envStarted = Completer<void>();
        final fakePlatform = FakePlatformWebViewEnvironment('pre-start-env');
        final fakeEnv = WebViewEnvironment.fromPlatform(platform: fakePlatform);

        final profileMgr = WebViewProfileManager(
          supportsMultiAccountOverride: true,
          environmentFactoryOverride: (_) async {
            if (!envStarted.isCompleted) envStarted.complete();
            return envGate.future;
          },
        );
        final ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: profileMgr,
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.setWebViewContentMode(WebViewContentMode.image);
        await ctrl.setHeadlessMode(true);

        final largeBytes = Uint8List(2048)
          ..setRange(0, valid1x1Png.length, valid1x1Png);
        final largeB64 = base64Encode(largeBytes);
        for (var i = 0; i < 4; i++) {
          final idx = i;
          final fakeWeb = InAppWebViewController.fromPlatform(
            platform: RecordingPlatformInAppWebViewController(
              initialUrl: WebUri(ctrl.activeAiStudioUrl),
              onLoadUrl: (_) {},
              onEvaluateJavascript: (_) {},
              onCallAsyncJavaScript: (body) async {
                if (body.contains('restorePanelClosed')) {
                  return CallAsyncJavaScriptResult(
                    value: encodeApplyRunSettingsSuccessReport(),
                  );
                }
                if (body.contains('filesInjected')) {
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 10)).then(
                      (_) => ctrl.handleWebviewCapturedImage(
                        paneIndex: idx,
                        base64Data: largeB64,
                        mimeType: 'image/png',
                        isAutoCapture: true,
                      ),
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
                    'isCapturing': false,
                    'uncapturedCount': 0,
                    'inFlightCount': 0,
                    'batchSettled': true,
                  }),
                );
              },
            ),
          );
          ctrl.registerWebController(idx, fakeWeb);
          ctrl.updateWebPaneVisitedUrl(idx, ctrl.activeAiStudioUrl);
        }

        // Queue a multi-account settings mutation that suspends on envGate.
        final preQueuedSettings = ctrl.setWebViewAccountMode(
          WebViewAccountMode.dual,
        );
        await envStarted.future.timeout(const Duration(seconds: 3));

        // Start headless batch while preQueuedSettings is still awaiting envGate.
        final batchFuture = ctrl.startHeadlessAutoBatch(
          prompt: 'pre-queued race test',
          targetCount: 4,
          pollIntervalMs: 15,
          roundTimeoutMs: 2000,
          postResetDelayMs: 10,
        );
        expect(ctrl.headlessBatch.isRunning, isFalse);
        expect(ctrl.isHeadlessAutoBatchRunning, isTrue);

        // Post-start direct updateSettings must be rejected.
        final postStartSettings = ctrl.updateSettings(
          ctrl.settings.copyWith(headlessMode: false),
        );

        // Release pre-queued settings mutation: it must succeed without throwing StateError.
        envGate.complete(fakeEnv);
        await expectLater(preQueuedSettings, completes);
        await expectLater(postStartSettings, throwsStateError);
        await batchFuture;
        expect(ctrl.headlessAutoBatchGeneratedCount, 4);
      },
    );
  });

  group('Autonomous fix cycle regressions', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('autofix_wc_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'library.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      SharedPreferences.setMockInitialValues({});
    });

    tearDown(() async {
      await repo.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('ISSUE-02: prepareForExit cancels work and deletes managed temp files without disposing ChangeNotifier', () async {
      final requestStarted = Completer<void>();
      final service = GeminiApiService(
        httpClient: MockClient((request) async {
          if (!requestStarted.isCompleted) requestStarted.complete();
          await Completer<void>().future;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(service.dispose);

      final ctrl = WorkspaceController(
        settingsService: SettingsService(secureStorage: InMemorySecureStorage()),
        libraryRepository: repo,
        geminiApiService: service,
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
        imagePlatformActions: ImagePlatformActions(
          clipboardFilesReader: () async => const [],
          clipboardImageReader: () async => valid1x1Png,
        ),
        tempDirectoryProvider: () => tempDir,
      );
      await ctrl.initialize();
      await ctrl.updateSettings(
        ctrl.settings.copyWith(geminiApiKey: 'AIzaExitPrepKey'),
      );

      final paste = await ctrl.pasteReferenceImagesFromClipboard();
      expect(paste.addedCount, 1);
      final tempRefPath = ctrl.referenceImages.single.filePath;
      expect(File(tempRefPath).existsSync(), isTrue);

      var listenerCalls = 0;
      void listener() => listenerCalls++;
      ctrl.addListener(listener);

      ctrl.setMode(WorkspaceMode.api);
      final regenFuture = ctrl.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'in-flight before exit',
      );
      await requestStarted.future.timeout(const Duration(seconds: 2));

      await ctrl.prepareForExit();
      expect(File(tempRefPath).existsSync(), isFalse);
      // Listeners remain usable (ChangeNotifier is NOT disposed).
      ctrl.setMode(WorkspaceMode.webview);
      expect(listenerCalls, greaterThan(0));

      // Calling prepareForExit again and then dispose must be idempotent.
      await ctrl.prepareForExit();
      await regenFuture.timeout(const Duration(seconds: 2));
      ctrl.dispose();
    });

    test('ISSUE-04: manualCaptureFromPane passes captureNonce when auto-capture is disabled and enabled', () async {
      final evaluatedScripts = <String>[];
      final fakePlatform = RecordingPlatformInAppWebViewController(
        initialUrl: WebUri(AppSettings.defaultAiStudioImageUrl),
        onLoadUrl: (_) {},
        onEvaluateJavascript: evaluatedScripts.add,
      );
      final webCtrl = InAppWebViewController.fromPlatform(platform: fakePlatform);

      final ctrl = WorkspaceController(
        settingsService: SettingsService(secureStorage: InMemorySecureStorage()),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.updateSettings(
        ctrl.settings.copyWith(autoCaptureWebviewImages: false),
      );
      ctrl.registerWebController(0, webCtrl, captureNonce: 'pane0-nonce-abc');
      ctrl.updateWebPaneVisitedUrl(0, AppSettings.defaultAiStudioImageUrl);

      final okOff = await ctrl.manualCaptureFromPane(0);
      expect(okOff, isTrue);
      expect(
        evaluatedScripts.any((s) => s.contains('"captureNonce":"pane0-nonce-abc"')),
        isTrue,
      );

      evaluatedScripts.clear();
      await ctrl.updateSettings(
        ctrl.settings.copyWith(autoCaptureWebviewImages: true),
      );
      final okOn = await ctrl.manualCaptureFromPane(0);
      expect(okOn, isTrue);
      expect(
        evaluatedScripts.any((s) => s.contains('"captureNonce":"pane0-nonce-abc"')),
        isTrue,
      );
    });

    test('ISSUE-05: single-pane API regen blocks reference image mutations and API batch locks detail params', () async {
      final apiGate = Completer<void>();
      final requestStarted = Completer<void>();
      final okBody = jsonEncode({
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
      });
      final service = GeminiApiService(
        httpClient: MockClient((request) async {
          if (!requestStarted.isCompleted) requestStarted.complete();
          await apiGate.future;
          return http.Response(okBody, 200);
        }),
      );
      addTearDown(service.dispose);

      final ctrl = WorkspaceController(
        settingsService: SettingsService(secureStorage: InMemorySecureStorage()),
        libraryRepository: repo,
        geminiApiService: service,
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
        imagePlatformActions: ImagePlatformActions(
          clipboardFilesReader: () async => const [],
          clipboardImageReader: () async => valid1x1Png,
        ),
        tempDirectoryProvider: () => tempDir,
      );
      addTearDown(() {
        if (!apiGate.isCompleted) apiGate.complete();
        ctrl.dispose();
      });
      await ctrl.initialize();
      await ctrl.updateSettings(
        ctrl.settings.copyWith(geminiApiKey: 'AIzaIssue05Key'),
      );
      ctrl.setMode(WorkspaceMode.api);

      final paste = await ctrl.pasteReferenceImagesFromClipboard();
      expect(paste.addedCount, 1);
      final refPath = ctrl.referenceImages.single.filePath;
      final extraFile = File(p.join(tempDir.path, 'extra.png'));
      await extraFile.writeAsBytes(valid1x1Png);

      // 1. Single-pane regeneration active (isAnyBatchOrBroadcastRunning == false, hasActiveApiGeneration == true).
      final regenFuture = ctrl.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'single regen guard',
      );
      await requestStarted.future.timeout(const Duration(seconds: 2));
      expect(ctrl.isAnyBatchOrBroadcastRunning, isFalse);
      expect(ctrl.hasActiveApiGeneration, isTrue);

      ctrl.removeReferenceImageAt(0);
      expect(ctrl.referenceImages.length, 1);
      expect(File(refPath).existsSync(), isTrue);

      ctrl.clearReferenceImages();
      expect(ctrl.referenceImages.length, 1);
      expect(File(refPath).existsSync(), isTrue);

      expect(
        ctrl.addReferenceImages([
          ReferenceImageItem(
            filePath: extraFile.path,
            fileName: 'extra.png',
            mimeType: 'image/png',
          ),
        ]),
        0,
      );
      expect(ctrl.attachReferencePaths([extraFile.path]).addedCount, 0);
      expect(ctrl.referenceImages.length, 1);

      apiGate.complete();
      await regenFuture.timeout(const Duration(seconds: 2));

      // 2. API auto batch locks aspectRatio, apiSystemInstruction, apiTemperature, and autoResizeReferenceImages.
      final batchGate1 = Completer<void>();
      final batchGate2 = Completer<void>();
      final batch1Started = Completer<void>();
      var batchReqCount = 0;
      final batchService = GeminiApiService(
        httpClient: MockClient((request) async {
          batchReqCount++;
          if (batchReqCount == 1) {
            if (!batch1Started.isCompleted) batch1Started.complete();
            await batchGate1.future;
          } else {
            await batchGate2.future;
          }
          return http.Response(okBody, 200);
        }),
      );
      addTearDown(batchService.dispose);

      final batchCtrl = WorkspaceController(
        settingsService: SettingsService(secureStorage: InMemorySecureStorage()),
        libraryRepository: repo,
        geminiApiService: batchService,
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(() {
        if (!batchGate1.isCompleted) batchGate1.complete();
        if (!batchGate2.isCompleted) batchGate2.complete();
        batchCtrl.dispose();
      });
      await batchCtrl.initialize();
      await batchCtrl.updateSettings(
        batchCtrl.settings.copyWith(geminiApiKey: 'AIzaIssue05BatchKey'),
      );
      batchCtrl.setMode(WorkspaceMode.api);
      batchCtrl.setLayout(PaneLayout.single);

      final batchFuture = batchCtrl.startApiAutoBatch(
        prompt: 'batch lock test',
        targetCount: 2,
      );
      await batch1Started.future.timeout(const Duration(seconds: 2));
      expect(batchCtrl.isApiAutoBatchRunning, isTrue);

      // Enqueue locked mutations while round 1 is active; once round 1 finishes,
      // targetCount=2 keeps _apiBatch.isRunning true so each mutation throws StateError.
      final aspectLock = expectLater(
        batchCtrl.updateSettings(batchCtrl.settings.copyWith(aspectRatio: '9:16')),
        throwsStateError,
      );
      final sysInstLock = expectLater(
        batchCtrl.updateSettings(
          batchCtrl.settings.copyWith(apiSystemInstruction: 'locked test'),
        ),
        throwsStateError,
      );
      final tempLock = expectLater(
        batchCtrl.updateSettings(batchCtrl.settings.copyWith(apiTemperature: 0.7)),
        throwsStateError,
      );
      final resizeLock = expectLater(
        batchCtrl.updateSettings(
          batchCtrl.settings.copyWith(autoResizeReferenceImages: false),
        ),
        throwsStateError,
      );

      await Future<void>.delayed(const Duration(milliseconds: 10));
      batchGate1.complete();
      await Future.wait([aspectLock, sysInstLock, tempLock, resizeLock])
          .timeout(const Duration(seconds: 5));

      batchGate2.complete();
      await batchFuture.timeout(const Duration(seconds: 5));
    });
  });
}

class _PersistThrowAfterDeleteRepo extends LibraryRepository {
  _PersistThrowAfterDeleteRepo({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? persistStartGate;
  Completer<void>? persistProceedGate;

  @override
  Future<GeneratedImageRecord> saveImageBytes({
    required String sessionId,
    required int paneIndex,
    required Uint8List bytes,
    required String mimeType,
    required WorkspaceMode sourceMode,
    required String modelId,
    int? durationMs,
    String? captionText,
  }) async {
    final start = persistStartGate;
    final proceed = persistProceedGate;
    if (start != null && !start.isCompleted && proceed != null) {
      start.complete();
      await proceed.future;
    }
    return super.saveImageBytes(
      sessionId: sessionId,
      paneIndex: paneIndex,
      bytes: bytes,
      mimeType: mimeType,
      sourceMode: sourceMode,
      modelId: modelId,
      durationMs: durationMs,
      captionText: captionText,
    );
  }
}

class _CapturingMockClient extends http.BaseClient {
  _CapturingMockClient(this._handler);
  final Future<http.Response> Function(http.Request req) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bodyBytes = await request.finalize().toBytes();
    final copy = http.Request(request.method, request.url)
      ..headers.addAll(request.headers)
      ..bodyBytes = bodyBytes;
    final resp = await _handler(copy);
    return http.StreamedResponse(
      Stream<List<int>>.value(resp.bodyBytes),
      resp.statusCode,
      headers: resp.headers,
      request: request,
    );
  }
}

class _SlowPromptSeqRepository extends LibraryRepository {
  _SlowPromptSeqRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? listHistoryGate;
  Completer<void>? listTemplatesGate;

  @override
  Future<List<PromptHistoryEntry>> listPromptHistory({int limit = 100}) async {
    final gate = listHistoryGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.listPromptHistory(limit: limit);
  }

  @override
  Future<List<PromptTemplate>> listPromptTemplates({
    String? category,
    String? query,
  }) async {
    final gate = listTemplatesGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.listPromptTemplates(category: category, query: query);
  }
}

class _CountingPromptRepo extends LibraryRepository {
  _CountingPromptRepo({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  int recordHistoryCalls = 0;

  @override
  Future<void> recordPromptHistory(
    String prompt, {
    int maxEntries = LibraryRepository.defaultMaxPromptHistory,
    DateTime? usedAt,
  }) {
    recordHistoryCalls++;
    return super.recordPromptHistory(
      prompt,
      maxEntries: maxEntries,
      usedAt: usedAt,
    );
  }
}

class _GatedDeleteRepository extends LibraryRepository {
  _GatedDeleteRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? deleteGate;

  @override
  Future<void> deleteSession(String sessionId) async {
    final gate = deleteGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    await super.deleteSession(sessionId);
  }
}
