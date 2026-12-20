import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/main.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/screens/home_screen.dart';
import 'package:ai_studio_multiple_builder/screens/library_screen.dart';
import 'package:ai_studio_multiple_builder/screens/settings_screen.dart';
import 'package:ai_studio_multiple_builder/screens/workspace_screen.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/api_pane_grid.dart';
import 'package:ai_studio_multiple_builder/widgets/generation_settings_bar.dart';
import 'package:ai_studio_multiple_builder/widgets/master_prompt_bar.dart';
import 'package:ai_studio_multiple_builder/widgets/safe_file_image.dart';
import 'package:ai_studio_multiple_builder/widgets/synchronized_compare_view.dart';
import 'package:ai_studio_multiple_builder/widgets/ui_helpers.dart';
import 'package:desktop_drop/desktop_drop.dart';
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
  group('Hardening & regression suite', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_hardening_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('SelectorConfig handles NaN and Infinity safely without throwing', () {
      final parsed = SelectorConfig.fromJson({
        'minImageDimension': double.nan,
        'submitDelayMs': double.infinity,
      });
      expect(parsed.minImageDimension, SelectorConfig.defaults.minImageDimension);
      expect(parsed.submitDelayMs, SelectorConfig.defaults.submitDelayMs);

      final negInf = SelectorConfig.fromJson({
        'minImageDimension': double.negativeInfinity,
      });
      expect(negInf.minImageDimension, SelectorConfig.defaults.minImageDimension);
    });

    test('LibraryRepository validates paneIndex, cleans empty dir on error, pushes SQL filters, and closes safely during open', () async {
      final bytes = Uint8List.fromList(List.filled(1024, 9));

      await expectLater(
        repo.saveImageBytes(
          sessionId: 'some-id',
          paneIndex: -1,
          bytes: bytes,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'm',
        ),
        throwsRangeError,
      );

      await expectLater(
        repo.saveImageBytes(
          sessionId: 'missing-session',
          paneIndex: 0,
          bytes: bytes,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'm',
        ),
        throwsA(isA<StateError>()),
      );
      expect(
        Directory(p.join(tempDir.path, 'images', 'missing-session')).existsSync(),
        isFalse,
      );

      final s1 = await repo.createSession(
        prompt: 'Picked only',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
      );
      final r1 = await repo.saveImageBytes(
        sessionId: s1.id,
        paneIndex: 0,
        bytes: bytes,
        mimeType: 'image/jpeg',
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
      );
      await repo.updateImageReview(imageId: r1.id, status: ReviewStatus.picked);

      final s2 = await repo.createSession(
        prompt: 'Picked and favorite',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
      );
      final r2 = await repo.saveImageBytes(
        sessionId: s2.id,
        paneIndex: 0,
        bytes: bytes,
        mimeType: 'image/jpeg',
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
      );
      await repo.updateImageReview(
        imageId: r2.id,
        status: ReviewStatus.picked,
        isFavorite: true,
      );

      final filtered = await repo.listSessions(
        statusFilter: ReviewStatus.picked,
        favoritesOnly: true,
      );
      expect(filtered.length, 1);
      expect(filtered.first.id, s2.id);

      // Export MIME fallback when source filePath lacks extension.
      final noExtDir = Directory(p.join(tempDir.path, 'images'));
      await noExtDir.create(recursive: true);
      final noExtPath = p.join(noExtDir.path, 'no_ext_source');
      await File(noExtPath).writeAsBytes(bytes);
      final syntheticSession = GenerationSession(
        id: 'syn',
        prompt: 'No ext export',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
        createdAt: DateTime(2026, 1, 1),
        images: [
          GeneratedImageRecord(
            id: 'img-noext',
            sessionId: 'syn',
            paneIndex: 0,
            filePath: noExtPath,
            mimeType: 'image/jpeg',
            status: ReviewStatus.picked,
            isFavorite: false,
            note: '',
            sourceMode: WorkspaceMode.api,
            modelId: 'm',
            createdAt: DateTime(2026, 1, 1),
          ),
        ],
      );
      final exportDir = Directory(p.join(tempDir.path, 'export_noext'));
      final exported = await repo.exportSessionImages(
        session: syntheticSession,
        targetDirectoryPath: exportDir.path,
        pickedOnly: true,
      );
      expect(exported, 1);
      expect(
        exportDir.listSync().any((f) => f.path.endsWith('.jpg')),
        isTrue,
      );

      // Concurrent _getDb() + close() race.
      final raceRepo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'race.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'race_images')),
      );
      final createResultFuture = raceRepo
          .createSession(
            prompt: 'race',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: 'm',
            aspectRatio: '1:1',
          )
          .then<Object?>((s) => s, onError: (Object e) => e);
      await raceRepo.close();
      final raceOutcome = await createResultFuture;
      expect(
        raceOutcome is GenerationSession || raceOutcome is StateError,
        isTrue,
      );
      await raceRepo.close(); // Idempotent second close.
    });

    test('GeminiApiService rejects malformed 200 JSON and empty decoded base64 image', () async {
      final mockClient = MockClient((request) async {
        if (request.url.path.contains('bad-json')) {
          return http.Response('<html>Not JSON</html>', 200);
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
                        'data': '',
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
      final service = GeminiApiService(httpClient: mockClient);

      final badJson = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'bad-json',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(badJson.isSuccess, isFalse);
      expect(badJson.errorMessage, contains('JSON'));

      final emptyImg = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'empty-img',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(emptyImg.isSuccess, isFalse);
      expect(emptyImg.errorMessage, contains('空'));
    });

    test('AiStudioJsBridge includes visibility, hashKey, autoCaptureEnabled, and ok verification', () {
      final body = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'hi',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(body, contains('function isVisible'));
      expect(body, contains('aria-disabled'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
        autoCaptureEnabled: false,
      );
      expect(observer, contains('__aiStudioImageSrcKey'));
      expect(observer, contains('"autoCaptureEnabled":false'));
      expect(observer, contains(';base64'));
      expect(observer, contains("source: sourceLabel"));
      expect(observer, contains('res && res.ok === true'));
      expect(
        observer,
        contains('!window.__aiStudioMultiObserverInstalled && document.body'),
      );
    });

    test('WebViewProfileManager disposes in-flight environment if disposed concurrently', () async {
      final completer = Completer<WebViewEnvironment?>();
      final fakePlatform = FakePlatformWebViewEnvironment('inflight');
      final fakeEnv = WebViewEnvironment.fromPlatform(platform: fakePlatform);

      final manager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        environmentFactoryOverride: (_) => completer.future,
      );

      final ensureFuture = manager.ensureEnvironment(1);
      await manager.dispose();
      completer.complete(fakeEnv);

      expect(await ensureFuture, isNull);
      expect(fakePlatform.disposed, isTrue);
      expect(await manager.ensureEnvironment(1), isNull);
      expect(await manager.clearAccountCookies(1), isFalse);
    });

    test('WorkspaceController handles dual fallback on initialize, allowed origins, capture guards, and notice clearing', () async {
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
      await controller.initialize();
      expect(controller.settings.webViewAccountMode, WebViewAccountMode.single);
      expect(controller.lastGlobalNotice, isNotNull);

      controller.clearGlobalNotice();
      expect(controller.lastGlobalNotice, isNull);

      expect(
        controller.isAllowedAiStudioOrigin(
          'https://aistudio.google.com/prompts/new_chat',
        ),
        isTrue,
      );
      expect(
        controller.isAllowedAiStudioOrigin('https://accounts.google.com/signin'),
        isFalse,
      );
      expect(
        controller.isAllowedAiStudioOrigin('https://evil.example.com/'),
        isFalse,
      );
      expect(controller.isAllowedAiStudioOrigin('javascript:alert(1)'), isFalse);

      await controller.updateSettings(
        controller.settings.copyWith(autoCaptureWebviewImages: false),
      );
      final validB64 = base64Encode(Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png));

      // Auto-capture is skipped when disabled.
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

      // ISSUE-17/27: Unsafe non-raster MIME (text/html) is rejected permanently even on manual capture.
      final rejected = await controller.handleWebviewCapturedImageDetailed(
        paneIndex: 0,
        base64Data: validB64,
        mimeType: 'text/html',
        isAutoCapture: false,
      );
      expect(rejected.ok, isFalse);
      expect(rejected.permanent, isTrue);
      expect(controller.sessions, isEmpty);

      // Valid raster manual capture succeeds even when auto-capture is off.
      expect(
        await controller.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: validB64,
          mimeType: 'image/png',
          isAutoCapture: false,
        ),
        isTrue,
      );
      expect(controller.sessions.length, 1);
      expect(controller.sessions.first.images.first.mimeType, 'image/png');

      // Oversized payload > 50MB is rejected safely.
      final hugeB64 = 'A' * 70000000;
      expect(
        await controller.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: hugeB64,
          mimeType: 'image/png',
        ),
        isFalse,
      );
      expect(controller.paneStates[0].lastStatusMessage, contains('50MB'));
      controller.dispose();
    });

    test('WorkspaceController prevents WebView session epoch race, API concurrency race, and bounds cache', () async {
      final slowRepo = SlowCreateSessionRepository(
        databasePathOverride: p.join(tempDir.path, 'slow.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'slow_images')),
      );
      final firstGate = Completer<void>();
      slowRepo.firstCreateSessionGate = firstGate;

      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: slowRepo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      final fakeWebCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (_) async => CallAsyncJavaScriptResult(
            value: jsonEncode({'ok': true}),
          ),
        ),
      );
      controller.registerWebController(0, fakeWebCtrl);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);

      final imgB64 = base64Encode(
        Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png),
      );

      await controller.broadcastPromptAndImages(prompt: 'Run 1');
      final run1Capture = controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: imgB64,
        mimeType: 'image/png',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Start Run 2 before Run 1's session creation completes.
      await controller.broadcastPromptAndImages(prompt: 'Run 2');
      final run2Ok = await controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: imgB64,
        mimeType: 'image/png',
      );
      expect(run2Ok, isTrue);
      final run2SessionId = controller.activeWebviewSessionId;
      expect(run2SessionId, isNotNull);

      firstGate.complete();
      expect(await run1Capture, isTrue);

      // Run 1 completing late must NOT clobber Run 2's active session ID.
      expect(controller.activeWebviewSessionId, run2SessionId);
      expect(controller.sessions.length, 2);
      controller.dispose();
      await slowRepo.close();

      // API concurrency guard test.
      final apiGate = Completer<void>();
      var apiRequestCount = 0;
      final pngB64 = base64Encode(Uint8List.fromList(List.filled(2048, 8)));
      final gatedClient = MockClient((request) async {
        apiRequestCount++;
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
      final apiCtrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(httpClient: gatedClient),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await apiCtrl.initialize();
      apiCtrl.setMode(WorkspaceMode.api);
      await apiCtrl.updateSettings(
        apiCtrl.settings.copyWith(geminiApiKey: 'test-key'),
      );

      final singleFuture = apiCtrl.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'Pane 0 only',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(apiRequestCount, 1);

      // Batch broadcast targeting pane 0 must be blocked while pane 0 is generating.
      await apiCtrl.broadcastPromptAndImages(prompt: 'Batch blocked');
      expect(apiRequestCount, 1);
      expect(apiCtrl.lastGlobalNotice, contains('生成中'));

      apiGate.complete();
      await singleFuture;
      expect(apiCtrl.paneStates[0].isApiGenerating, isFalse);

      // Cache bounding test: > 205 sessions loaded into _sessionsById prunes oldest.
      final createdIds = <String>[];
      for (var i = 0; i < 205; i++) {
        final s = await repo.createSession(
          prompt: 'Hidden $i',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'm',
          aspectRatio: '1:1',
        );
        createdIds.add(s.id);
      }
      await apiCtrl.setLibraryFilters(searchQuery: 'never-matches');
      for (final id in createdIds) {
        await apiCtrl.loadSessionById(id);
      }
      expect(apiCtrl.findSessionById(createdIds.first), isNull);
      expect(apiCtrl.findSessionById(createdIds.last), isNotNull);
      apiCtrl.dispose();
    });

    testWidgets('SynchronizedCompareView shows loading spinner, edits note safely, and renders cleanly on mobile width', (tester) async {
      final slowRepo = SlowCreateSessionRepository(
        databasePathOverride: p.join(tempDir.path, 'compare.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'compare_images')),
      );
      final loadingGate = Completer<void>();
      slowRepo.getByIdGate = loadingGate;

      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: slowRepo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(() async {
        controller.dispose();
        await slowRepo.close();
      });
      await tester.runAsync(() => controller.initialize());

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: 'missing-id',
            controller: controller,
          ),
        ),
      );
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      loadingGate.complete();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
      expect(find.text('セッションが見つかりません。'), findsOneWidget);

      late GenerationSession session;
      await tester.runAsync(() async {
        session = await slowRepo.createSession(
          prompt: 'Narrow mobile compare',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
          aspectRatio: '1:1',
        );
        await slowRepo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        );
        await controller.refreshLibrary();
      });

      final originalOnError = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      FlutterError.onError = errors.add;
      try {
        await tester.binding.setSurfaceSize(const Size(360, 740));
        await tester.pumpWidget(
          MaterialApp(
            home: SynchronizedCompareView(
              sessionId: session.id,
              controller: controller,
            ),
          ),
        );
        await tester.pump();

        // Open note dialog, enter text, save.
        await tester.tap(find.byTooltip('メモ'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'Good composition');
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          final current = controller.findSessionById(session.id);
          if (current != null &&
              current.images.isNotEmpty &&
              current.images.first.note == 'Good composition' &&
              !controller.isRefreshingLibrary) {
            break;
          }
        }
        expect(
          controller.findSessionById(session.id)?.images.first.note,
          'Good composition',
        );
        expect(find.text('Good composition'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.binding.setSurfaceSize(null);
        FlutterError.onError = originalOnError;
      }
      expect(errors, isEmpty);
    });

    testWidgets('LibraryScreen, WorkspaceScreen, SettingsScreen, and HomeScreen handle narrow screens, errors, and badges', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: ThrowingTestGeminiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      late GenerationSession createdSession;
      late GeneratedImageRecord createdImage;
      await tester.runAsync(() async {
        await controller.initialize();
        createdSession = await repo.createSession(
          prompt: 'Very long prompt title for narrow layout verification test',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1-ultra-long-model-name',
          aspectRatio: '1:1',
        );
        createdImage = await repo.saveImageBytes(
          sessionId: createdSession.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1-ultra-long-model-name',
        );
        await repo.updateImageReview(
          imageId: createdImage.id,
          status: ReviewStatus.picked,
        );
        await controller.refreshLibrary();
        controller.setMode(WorkspaceMode.api);
      });

      final originalOnError = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      FlutterError.onError = errors.add;
      try {
        await tester.binding.setSurfaceSize(const Size(360, 740));

        // 1. LibraryScreen on narrow viewport has no overflow.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: LibraryScreen(controller: controller)),
          ),
        );
        await tester.pump();
        expect(find.text('精査比較'), findsOneWidget);

        // 2. WorkspaceScreen global notice can be dismissed.
        await tester.runAsync(
          () => controller.broadcastPromptAndImages(prompt: ''),
        );
        expect(controller.lastGlobalNotice, isNotNull);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(
                controller: controller,
                onOpenSettings: () {},
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.byTooltip('閉じる'));
        await tester.pump();
        expect(controller.lastGlobalNotice, isNull);

        // 3. SettingsScreen testConnection exception resets spinner via try/finally.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SettingsScreen(controller: controller)),
          ),
        );
        await tester.pump();
                  await tester.scrollUntilVisible(
            find.text('API 接続テスト'),
            200,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('API 接続テスト'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        expect(find.textContaining('接続エラー'), findsOneWidget);

        // 4. HomeScreen keeps Badge on selected Library icon.
        await tester.pumpWidget(
          MaterialApp(home: HomeScreen(controller: controller)),
        );
        await tester.pump();
        await tester.tap(find.text('画像ライブラリ'));
        await tester.pump();
        final selectedIconFinder = find.byIcon(Icons.photo_library);
        expect(selectedIconFinder, findsOneWidget);
        expect(
          find.ancestor(of: selectedIconFinder, matching: find.byType(Badge)),
          findsOneWidget,
        );

        // 5. Deleting a rendered session succeeds on Windows without file-lock errors.
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await controller.deleteSession(createdSession.id);
        });
        await tester.pump();
        expect(errors, isEmpty);
        expect(Directory(p.dirname(createdImage.filePath)).existsSync(), isFalse);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.binding.setSurfaceSize(null);
        FlutterError.onError = originalOnError;
      }
    });
  });

  group('Comprehensive audit & regression tests', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_audit_test_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('ImageMediaUtils, SelectorConfig strict parser, AppSettings validation, and SettingsService resilience', () async {
      expect(ImageMediaUtils.sanitizeMimeType('image/jpg'), 'image/jpeg');
      expect(
        ImageMediaUtils.sanitizeMimeType('IMAGE/WEBP; charset=utf-8'),
        'image/webp',
      );
      expect(ImageMediaUtils.sanitizeMimeType('text/javascript'), 'image/png');
      expect(ImageMediaUtils.extensionForMime('image/heic'), '.heic');
      expect(ImageMediaUtils.extensionForMime('image/avif'), '.avif');
      expect(ImageMediaUtils.inferMimeTypeFromPath('photo.HEIC'), 'image/heic');

      expect(
        AppSettings.isValidAiStudioUrl('https://user:pass@aistudio.google.com'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl('https://aistudio.google.com\n/evil'),
        isFalse,
      );
      expect(
        AppSettings.normalizeModelId('models/gemini-3.1-flash-image'),
        'gemini-3.1-flash-image',
      );
      expect(
        const AppSettings(
          customApiModelId: 'models/gemini-3-pro-image',
        ).effectiveApiModelId,
        'gemini-3-pro-image',
      );

      final strictOk = SelectorConfig.tryParseStrictJson(
        SelectorConfig.defaults.toPrettyJson(),
      );
      expect(strictOk, equals(SelectorConfig.defaults));

      expect(
        () => SelectorConfig.tryParseStrictJson('{"unknownKey": []}'),
        throwsFormatException,
      );
      expect(
        () => SelectorConfig.tryParseStrictJson('{"promptInputSelectors": []}'),
        throwsFormatException,
      );
      final badTypeJson = SelectorConfig.defaults.toJson()
        ..['minImageDimension'] = '200';
      expect(
        () => SelectorConfig.tryParseStrictJson(jsonEncode(badTypeJson)),
        throwsFormatException,
      );
      final outOfRangeJson = SelectorConfig.defaults.toJson()
        ..['submitDelayMs'] = 99999;
      expect(
        () => SelectorConfig.tryParseStrictJson(jsonEncode(outOfRangeJson)),
        throwsFormatException,
      );

      // Corrupted SharedPreferences value types fall back cleanly instead of throwing.
      SharedPreferences.setMockInitialValues({
        'auto_capture_webview_images': 'not-a-bool',
        'broadcast_stagger_interval_ms': 'not-an-int',
        'aspect_ratio': '999:1',
        'api_model_id': 'models/gemini-3.1-flash-image',
      });
      final loaded = await SettingsService().load();
      expect(loaded.autoCaptureWebviewImages, isTrue);
      expect(
        loaded.broadcastStaggerIntervalMs,
        AppSettings.defaultBroadcastStaggerIntervalMs,
      );
      expect(loaded.aspectRatio, '1:1');
      expect(loaded.apiModelId, 'gemini-3.1-flash-image');
    });

    test('LibraryRepository rejects post-close access, empty bytes, supports SAF export, and deterministic ordering', () async {
      final session = await repo.createSession(
        prompt: 'SAF test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '16:9',
      );

      await expectLater(
        repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: Uint8List(0),
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        ),
        throwsArgumentError,
      );

      final saved = await repo.saveImageBytes(
        sessionId: session.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/webp; charset=utf-8',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );
      expect(saved.filePath, endsWith('.webp'));
      expect(saved.mimeType, 'image/webp');

      await repo.updateImageReview(imageId: saved.id, status: ReviewStatus.picked);
      final loadedSession = await repo.getSessionById(session.id);
      expect(loadedSession, isNotNull);

      final writtenSafFiles = <String, (String mimeType, Uint8List bytes)>{};
      final safCount = await repo.exportSessionImagesToSaf(
        session: loadedSession!,
        treeUri: Uri.parse('content://com.android.externalstorage.documents/tree/primary%3ADownload'),
        pickedOnly: true,
        safWriter: ({
          required Uri treeUri,
          required String fileName,
          required String mimeType,
          required Uint8List bytes,
        }) async {
          writtenSafFiles[fileName] = (mimeType, bytes);
        },
      );
      expect(safCount, 1);
      expect(writtenSafFiles.length, 2);
      expect(
        writtenSafFiles.keys.any((name) => name.endsWith('.webp')),
        isTrue,
      );
      expect(
        writtenSafFiles.keys.any((name) => name.endsWith('_metadata.json')),
        isTrue,
      );

      final secondSession = await repo.createSession(
        prompt: 'Second session',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: secondSession.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );
      final limited = await repo.listSessions(limit: 1);
      expect(limited.length, 1);
      expect(limited.first.id, secondSession.id);

      await repo.close();
      await expectLater(repo.listSessions(), throwsStateError);
    });

    test('GeminiApiService ignores thinking draft parts, normalizes model prefix, sanitizes MIME, and cancels stagger on dispose', () async {
      final draftBytes = Uint8List.fromList([1, 2, 3, 4]);
      final finalBytes = Uint8List.fromList(valid1x1JpegBytes);
      var requestCount = 0;

      final mockClient = MockClient((request) async {
        requestCount++;
        expect(
          request.url.path,
          endsWith('/v1beta/models/gemini-3-pro-image:generateContent'),
        );
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'thought': true, 'text': 'Internal thinking draft...'},
                    {
                      'thought': true,
                      'inlineData': {
                        'mimeType': 'image/png',
                        'data': base64Encode(draftBytes),
                      },
                    },
                    {'text': 'Final answer caption'},
                    {
                      'inlineData': {
                        'mimeType': 'IMAGE/JPEG; charset=utf-8',
                        'data': base64Encode(finalBytes),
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

      final service = GeminiApiService(httpClient: mockClient);
      final res = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'models/gemini-3-pro-image',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(res.isSuccess, isTrue);
      expect(res.imageBytes, finalBytes);
      expect(res.mimeType, 'image/jpeg');
      expect(res.captionText, 'Final answer caption');

      // Missing API key does NOT wait for staggerIntervalMs.
      final sw = Stopwatch()..start();
      final fastErr = await service.generateParallel(
        paneIndices: [0, 1, 2, 3],
        apiKey: '',
        modelId: 'gemini-3-pro-image',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
        staggerIntervalMs: 5000,
      );
      sw.stop();
      expect(fastErr.length, 4);
      expect(fastErr.every((r) => !r.isSuccess), isTrue);
      expect(sw.elapsedMilliseconds, lessThan(500));

      // Disposing cancels long stagger timers immediately without sending requests.
      requestCount = 0;
      final cancelFuture = service.generateParallel(
        paneIndices: [0, 1],
        apiKey: 'k',
        modelId: 'gemini-3-pro-image',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
        staggerIntervalMs: 10000,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      service.dispose();
      final cancelResults = await cancelFuture;
      expect(requestCount, 1);
      expect(cancelResults[1].isSuccess, isFalse);
      expect(cancelResults[1].errorMessage, contains('キャンセル'));
    });

    test('AiStudioJsBridge serializes scans, filters broken images, scopes fileInput, and checks beforeStopCount', () {
      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('window.__aiStudioMultiScanQueue'));
      expect(observer, contains('window.__aiStudioMultiPendingLoads'));
      expect(observer, contains('rememberCapturedKey'));
      expect(observer, contains('const w = img.naturalWidth || 0;'));
      expect(observer, isNot(contains('img.naturalWidth || img.width')));

      final body = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'line1\nline2',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(body, contains('function findFileInput'));
      expect(body, contains('normalizeTextForCompare'));
      expect(body, contains('beforeStopCount'));
    });

    test('WorkspaceController enforces strict origins, serializes settings, syncs delete failures, and limits ref images', () async {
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
        controller.isAllowedAiStudioOrigin('http://aistudio.google.com/'),
        isFalse,
      );
      expect(
        controller.isAllowedAiStudioOrigin('https://aistudio.google.com/'),
        isTrue,
      );
      await controller.updateSettings(
        controller.settings.copyWith(aiStudioUrl: 'http://localhost:8080'),
      );
      expect(
        controller.isAllowedAiStudioOrigin('http://localhost:8080/app'),
        isTrue,
      );
      expect(
        controller.isAllowedAiStudioOrigin('http://localhost:9090/app'),
        isFalse,
      );

      // Concurrent settings mutations serialize in order without clobbering.
      await Future.wait([
        controller.updateSettings(
          controller.settings.copyWith(customApiModelId: 'first-model'),
        ),
        controller.updateSettings(
          controller.settings.copyWith(customApiModelId: 'second-model'),
        ),
      ]);
      expect(controller.settings.customApiModelId, 'second-model');

      // Reference image 14-item cap returns exact added count.
      final refs = List.generate(
        16,
        (i) => ReferenceImageItem(
          filePath: p.join(tempDir.path, 'ref_$i.png'),
          fileName: 'ref_$i.png',
          mimeType: 'image/png',
        ),
      );
      expect(controller.addReferenceImages(refs), 14);
      expect(controller.referenceImages.length, 14);
      expect(controller.addReferenceImages([refs[15]]), 0);

      // WebView capture normalizes data URL prefix + whitespace.
      final imgB64 = base64Encode(
        Uint8List(1500)..setRange(0, valid1x1Png.length, valid1x1Png),
      );
      final ok = await controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: 'data:image/png;base64,\n$imgB64 ',
        mimeType: 'image/png',
      );
      expect(ok, isTrue);
      expect(controller.sessions.length, 1);

      // openUrlInPane blocks unsafe schemes.
      await controller.openUrlInPane(0, 'javascript:alert(1)');
      expect(controller.paneStates[0].lastStatusMessage, contains('ブロック'));

      controller.dispose();

      // deleteSession keeps controller cache synchronized even if file deletion throws.
      final throwingRepo = ThrowingDeleteDirectoryRepo(
        databasePathOverride: p.join(tempDir.path, 'throw_del.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'throw_del_images')),
      );
      final ctrl2 = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: throwingRepo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await ctrl2.initialize();
      final s = await throwingRepo.createSession(
        prompt: 'Delete sync check',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
      );
      await throwingRepo.saveImageBytes(
        sessionId: s.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
      );
      await ctrl2.refreshLibrary();
      expect(ctrl2.sessions.length, 1);

      await expectLater(ctrl2.deleteSession(s.id), throwsA(isA<FileSystemException>()));
      expect(ctrl2.sessions, isEmpty);
      expect(ctrl2.findSessionById(s.id), isNull);
      ctrl2.dispose();
      await throwingRepo.close();
    });

    testWidgets('LibraryScreen filter reset, SettingsScreen strict validation, SafeFileImage thumbnail, and CompareView shortcuts', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);

      late GenerationSession s1;
      late GenerationSession s2;
      await tester.runAsync(() async {
        await controller.initialize();
        s1 = await repo.createSession(
          prompt: 'First cat',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
          aspectRatio: '1:1',
        );
        await repo.saveImageBytes(
          sessionId: s1.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        );
        s2 = await repo.createSession(
          prompt: 'Second dog',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
          aspectRatio: '1:1',
        );
        await repo.saveImageBytes(
          sessionId: s2.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        );
        await controller.setLibraryFilters(searchQuery: 'no-such-match');
      });

      final thumbProvider = SafeFileImage.thumbnail(
        File(p.join(tempDir.path, 'dummy.png')),
        cacheWidth: 256,
      );
      expect(thumbProvider, isA<ResizeImage>());

      try {
        // 1. LibraryScreen empty filter state shows reset button and restores sessions.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: LibraryScreen(controller: controller)),
          ),
        );
        await tester.pump();
        expect(find.text('フィルタをすべて解除'), findsOneWidget);
        await tester.tap(find.text('フィルタをすべて解除'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        expect(controller.sessions.length, 2);

        // 2. SettingsScreen rejects invalid strict selector JSON on save.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SettingsScreen(controller: controller)),
          ),
        );
        await tester.pump();
        await tester.scrollUntilVisible(
          find.text('AI Studio DOM セレクタ定義 (JSON)'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        final selectorField = find.byType(TextField).last;
        await tester.enterText(selectorField, '{"unknownKey": [1]}');
        await tester.tap(find.text('設定を保存'));
        await tester.pump();
        expect(find.textContaining('不明なキー'), findsOneWidget);

        // 3. SynchronizedCompareView didUpdateWidget switches session and [1] toggles pick.
        await tester.pumpWidget(
          MaterialApp(
            home: SynchronizedCompareView(
              sessionId: s1.id,
              controller: controller,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('First cat'), findsOneWidget);

        await tester.pumpWidget(
          MaterialApp(
            home: SynchronizedCompareView(
              sessionId: s2.id,
              controller: controller,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Second dog'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (controller.findSessionById(s2.id)?.images.first.status ==
                  ReviewStatus.picked &&
              !controller.isRefreshingLibrary) {
            break;
          }
        }
        expect(
          controller.findSessionById(s2.id)?.images.first.status,
          ReviewStatus.picked,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  });

  group('Unit 3 UI and lifecycle hardening', () {
    late Directory tempDir;
    late SessionLoadRaceRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit3_');
      repo = SessionLoadRaceRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('SynchronizedCompareView guards stale async session loads and surfaces load errors cleanly', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() => controller.initialize());

      final oldLoad = Completer<GenerationSession?>();
      final newLoad = Completer<GenerationSession?>();
      repo.pendingLoads['old-session'] = oldLoad;
      repo.pendingLoads['new-session'] = newLoad;

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: 'old-session',
            controller: controller,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      // Switch to new-session before old-session finishes loading.
      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: 'new-session',
            controller: controller,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      // Old load fails late: must NOT clear loading indicator for new-session or show stale error.
      oldLoad.completeError(StateError('Old session error'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.textContaining('Old session error'), findsNothing);

      // New load fails: must stop spinner and surface SnackBar.
      newLoad.completeError(StateError('New session error'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('New session error'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('SettingsScreen prevents double save while saving and trims fields after save', (tester) async {
      final slowSettings = SlowSettingsService();
      final saveGate = Completer<void>();
      slowSettings.saveGate = saveGate;

      final controller = WorkspaceController(
        settingsService: slowSettings,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() => controller.initialize());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: controller)),
        ),
      );
      await tester.pump();

      // Enter API key with surrounding whitespace.
      await tester.enterText(find.byType(TextField).first, '  AIzaTestKey  ');
      await tester.pumpAndSettle();

      await tester.tap(find.text('設定を保存'));
      await tester.pump();
      // Second tap while save is in flight is ignored.
      await tester.tap(find.text('設定を保存'), warnIfMissed: false);
      await tester.pump();

      expect(slowSettings.saveCalls, 1);

      saveGate.complete();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();

      expect(controller.settings.geminiApiKey, 'AIzaTestKey');
      expect(find.text('設定を保存しました。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('LibraryScreen syncs search field on controller swap in didUpdateWidget', (tester) async {
      final ctrl1 = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      final ctrl2 = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(() {
        ctrl1.dispose();
        ctrl2.dispose();
      });
      await tester.runAsync(() async {
        await ctrl1.initialize();
        await ctrl2.initialize();
        await ctrl2.setLibraryFilters(searchQuery: 'cyberpunk');
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LibraryScreen(controller: ctrl1)),
        ),
      );
      await tester.pump();
      expect(find.text('cyberpunk'), findsNothing);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LibraryScreen(controller: ctrl2)),
        ),
      );
      await tester.pump();
      expect(find.text('cyberpunk'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Advanced mode persists and gates advanced workspace controls', (tester) async {
      final service = SettingsService();
      final initial = await tester.runAsync(() => service.load());
      expect(initial!.advancedMode, isFalse);

      await tester.runAsync(
        () => service.save(initial.copyWith(advancedMode: true)),
      );
      final reloaded = await tester.runAsync(() => service.load());
      expect(reloaded!.advancedMode, isTrue);

      await tester.runAsync(
        () => service.save(initial.copyWith(advancedMode: false)),
      );

      final controller = WorkspaceController(
        settingsService: service,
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
        MaterialApp(
          home: Scaffold(
            body: WorkspaceScreen(
              controller: controller,
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      // Default mode hides 最新バッチを精査, but the image model picker is
      // always available in the generation settings bar.
      expect(find.text('最新バッチを精査'), findsNothing);
      expect(find.textContaining('Nano Banana 3'), findsOneWidget);

      // Toggle Advanced Mode ON via SettingsScreen.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: controller)),
        ),
      );
      await tester.pump();
      expect(find.text('アドバンスモード'), findsOneWidget);
      await tester.tap(find.text('アドバンスモード'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      expect(controller.isAdvancedMode, isTrue);

      // WorkspaceScreen now displays 最新バッチを精査 and keeps the model
      // picker visible.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WorkspaceScreen(
              controller: controller,
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('最新バッチを精査'), findsOneWidget);
      expect(find.textContaining('Nano Banana 3'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('API and compare headers stay inside narrow panes', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);

      final paddedPng = Uint8List.fromList([
        ...valid1x1Png,
        ...List.filled(2048, 0),
      ]);
      late GenerationSession session;
      await tester.runAsync(() async {
        await controller.initialize();
        session = await repo.createSession(
          prompt: 'Four narrow images',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
          aspectRatio: '1:1',
        );
        for (var i = 0; i < 4; i++) {
          await repo.saveImageBytes(
            sessionId: session.id,
            paneIndex: i,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-2.1',
            durationMs: 1200,
          );
        }
        await controller.refreshLibrary();

        for (var i = 0; i < 4; i++) {
          final saved = await controller.handleWebviewCapturedImage(
            paneIndex: i,
            base64Data: base64Encode(paddedPng),
            mimeType: 'image/png',
          );
          expect(saved, isTrue);
        }
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.quad);
      });

      final originalOnError = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      FlutterError.onError = errors.add;
      final promptCtrl = TextEditingController();
      try {
        await tester.binding.setSurfaceSize(const Size(360, 740));

        await tester.pumpWidget(
          MaterialApp(
            home: SynchronizedCompareView(
              sessionId: session.id,
              controller: controller,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpWidget(const SizedBox.shrink());

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ApiPaneGrid(
                controller: controller,
                promptController: promptCtrl,
                onInspectSession: (_) {},
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
      } finally {
        promptCtrl.dispose();
        FlutterError.onError = originalOnError;
        await tester.binding.setSurfaceSize(null);
        await tester.pumpWidget(const SizedBox.shrink());
      }

      expect(errors, isEmpty);
    });
  });

  group('Comprehensive audit round 2 hardening', () {
    late Directory tempDir;
    late SessionLoadRaceRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_round2_');
      repo = SessionLoadRaceRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('ImageMediaUtils.sanitizeMimeType blocks SVG and preserves long parameterized MIME', () {
      expect(ImageMediaUtils.sanitizeMimeType('image/svg+xml'), 'image/png');
      expect(ImageMediaUtils.sanitizeMimeType('IMAGE/SVG+XML'), 'image/png');
      const longMime =
          'image/webp; boundary=very-long-parameter-value-exceeding-sixty-four-characters';
      expect(ImageMediaUtils.sanitizeMimeType(longMime), 'image/webp');
      expect(ImageMediaUtils.sanitizeMimeType('image/jpg; q=0.9'), 'image/jpeg');
    });

    test('GeminiApiService trims aspectRatio and omits imageConfig for whitespace auto', () async {
      final samplePng = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      final seenBodies = <Map<String, dynamic>>[];

      final mockClient = MockClient((request) async {
        seenBodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {
                        'mimeType': 'image/png',
                        'data': base64Encode(samplePng),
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

      final service = GeminiApiService(httpClient: mockClient);
      await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'test-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: ' auto ',
      );
      await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'test-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: ' 16:9 ',
      );

      expect(seenBodies.length, 2);
      final configAuto = seenBodies[0]['generationConfig'] as Map<String, dynamic>;
      expect(configAuto.containsKey('imageConfig'), isFalse);
      final configRatio = seenBodies[1]['generationConfig'] as Map<String, dynamic>;
      expect(configRatio['imageConfig'], {'aspectRatio': '16:9'});
    });

    test('AiStudioJsBridge observer adds fetch AbortController timeout and cleans pending loads', () {
      final script = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(script, contains('AbortController'));
      expect(script, contains('abortCtrl.abort()'));
      expect(script, contains('15000'));
      expect(script, contains('window.__aiStudioMultiPendingLoads.delete(img)'));
      expect(script, contains('onPendingError'));
    });

    test('LibraryRepository saveImageBytes rolls back cleanly if directory creation fails', () async {
      final session = await repo.createSession(
        prompt: 'Rollback test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      final imagesRoot = Directory(p.join(tempDir.path, 'images'));
      await imagesRoot.create(recursive: true);
      // Create a regular file at the session directory path to force create(recursive: true) to fail.
      final blockerFile = File(p.join(imagesRoot.path, session.id));
      await blockerFile.writeAsString('blocker');

      await expectLater(
        repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        ),
        throwsA(isA<FileSystemException>()),
      );

      final loaded = await repo.getSessionById(session.id);
      expect(loaded!.images, isEmpty);
    });

    test('WorkspaceController mutateSettings preserves concurrent updates, normalizes modelId, and rolls back on save error', () async {
      final slowSettings = SlowSettingsService();
      final saveGate = Completer<void>();
      slowSettings.saveGate = saveGate;

      final controller = WorkspaceController(
        settingsService: slowSettings,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      // Queue two concurrent mutations before the first finishes saving.
      final f1 = controller.setBroadcastStagger(enabled: true);
      final f2 = controller.setBroadcastStagger(intervalMs: 5000);
      final f3 = controller.mutateSettings(
        (current) => current.copyWith(
          apiModelId: 'models/gemini-3-pro-image',
          customApiModelId: ' models/custom-img ',
        ),
      );

      saveGate.complete();
      await Future.wait([f1, f2, f3]);

      expect(controller.settings.broadcastStaggerEnabled, isTrue);
      expect(controller.settings.broadcastStaggerIntervalMs, 5000);
      expect(controller.settings.apiModelId, 'gemini-3-pro-image');
      expect(controller.settings.customApiModelId, 'custom-img');

      // When save fails, in-memory settings must remain untouched.
      final snapshotBeforeFail = controller.settings;
      slowSettings.failNextSave = true;
      await expectLater(
        controller.mutateSettings(
          (current) => current.copyWith(aspectRatio: '16:9'),
        ),
        throwsStateError,
      );
      expect(controller.settings, snapshotBeforeFail);
      expect(controller.settings.aspectRatio, '1:1');
    });

    test('WorkspaceController loadSessionById does not resurrect a session deleted while loading', () async {
      final session = await repo.createSession(
        prompt: 'Delete race test',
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

      // Prepare a slow getSessionById load that returns the pre-delete snapshot.
      final preDeleteSnapshot = await repo.getSessionById(session.id);
      final slowLoad = Completer<GenerationSession?>();
      repo.pendingLoads[session.id] = slowLoad;

      final loadFuture = controller.loadSessionById(session.id);
      await controller.deleteSession(session.id);

      // Complete stale load after deleteSession finished.
      slowLoad.complete(preDeleteSnapshot);
      final result = await loadFuture;

      expect(result, isNull);
      expect(controller.findSessionById(session.id), isNull);
    });

    testWidgets('ApiPaneGrid disables single-pane regenerate while broadcasting', (tester) async {
      final apiGate = Completer<void>();
      final mockClient = MockClient((request) async {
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
      });

      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(httpClient: mockClient),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'test-key'),
        );
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.dual);
        // Disable pane 1 so pane 1 stays idle while pane 0 is broadcasting.
        controller.toggleTargetPane(1);
      });

      final promptCtrl = TextEditingController(text: 'Sunset');
      addTearDown(promptCtrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: controller,
              builder: (context, _) => ApiPaneGrid(
                controller: controller,
                promptController: promptCtrl,
                onInspectSession: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Initially enabled on both panes.
      final refreshButtonsBefore = tester
          .widgetList<IconButton>(
            find.widgetWithIcon(IconButton, Icons.refresh),
          )
          .toList();
      expect(refreshButtonsBefore.length, 2);
      expect(refreshButtonsBefore[0].onPressed, isNotNull);
      expect(refreshButtonsBefore[1].onPressed, isNotNull);

      // Start broadcast in real async zone (uses sqflite FFI / File I/O);
      // pane 1 has isApiGenerating=false, yet its regenerate button must be disabled while isBroadcasting is true.
      late Future<void> broadcastFuture;
      await tester.runAsync(() async {
        broadcastFuture = controller.broadcastPromptAndImages(
          prompt: 'Sunset',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();

      expect(controller.isBroadcasting, isTrue);
      expect(controller.paneStates[1].isApiGenerating, isFalse);
      final refreshButtonsDuring = tester
          .widgetList<IconButton>(
            find.widgetWithIcon(IconButton, Icons.refresh),
          )
          .toList();
      expect(refreshButtonsDuring[0].onPressed, isNull);
      expect(refreshButtonsDuring[1].onPressed, isNull);

      await tester.runAsync(() async {
        apiGate.complete();
        await broadcastFuture.timeout(const Duration(seconds: 5));
      });
      await tester.pump();
      await tester.pump();

      expect(controller.isBroadcasting, isFalse);
      final refreshButtonsAfter = tester
          .widgetList<IconButton>(
            find.widgetWithIcon(IconButton, Icons.refresh),
          )
          .toList();
      expect(refreshButtonsAfter[0].onPressed, isNotNull);
      expect(refreshButtonsAfter[1].onPressed, isNotNull);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('SettingsScreen consecutive instant setting updates do not clobber each other', (tester) async {
      final slowSettings = SlowSettingsService();
      final saveGate = Completer<void>();
      slowSettings.saveGate = saveGate;

      final controller = WorkspaceController(
        settingsService: slowSettings,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() => controller.initialize());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: controller)),
        ),
      );
      await tester.pump();

      // Scroll to auto-capture switch and toggle it while saveGate holds the first save.
      await tester.scrollUntilVisible(
        find.text('WebView 内の生成画像を自動キャプチャ'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('WebView 内の生成画像を自動キャプチャ'));
      await tester.pump();

      // Immediately also change default WebView content mode before first save finishes.
      await tester.scrollUntilVisible(
        find.text('WebView 起動時のデフォルトモード'),
        -300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('画像生成'));
      await tester.pump();

      saveGate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pumpAndSettle();

      expect(controller.settings.autoCaptureWebviewImages, isFalse);
      expect(
        controller.settings.defaultWebViewContentMode,
        WebViewContentMode.image,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('Unit 4 UI lifecycle, validation, and settings consistency', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit4_rev_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('HomeScreen preserves WorkspaceScreen prompt text across 820px breakpoint resize', (tester) async {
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
        await tester.binding.setSurfaceSize(const Size(1000, 740));
        await tester.pumpWidget(
          MaterialApp(home: HomeScreen(controller: controller)),
        );
        await tester.pump();

        final promptField = find.byType(TextField).first;
        await tester.enterText(promptField, 'Keep prompt across resize');
        await tester.pump();
        expect(find.text('Keep prompt across resize'), findsOneWidget);

        // Shrink below 820px (switches NavigationRail -> NavigationBar).
        await tester.binding.setSurfaceSize(const Size(600, 740));
        await tester.pumpAndSettle();
        expect(find.text('Keep prompt across resize'), findsOneWidget);

        // Expand back above 820px.
        await tester.binding.setSurfaceSize(const Size(1000, 740));
        await tester.pumpAndSettle();
        expect(find.text('Keep prompt across resize'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        await tester.binding.setSurfaceSize(null);
      }
    });

    testWidgets('GenerationSettingsBar displays custom model and model-default badges for non-preset API models', (tester) async {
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
        await controller.updateSettings(
          controller.settings.copyWith(customApiModelId: 'my-custom-img-model'),
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GenerationSettingsBar(controller: controller),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('カスタム: my-custom-img-model'), findsOneWidget);
      expect(find.text('解像度 モデル既定'), findsOneWidget);
      expect(find.text('思考 モデル既定'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('SettingsScreen validates API key control chars and invalid custom model IDs', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() => controller.initialize());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: controller)),
        ),
      );
      await tester.pump();

      // 1. Invalid API key containing control character (\t is not stripped by singleLineFormatter).
      await tester.enterText(find.byType(TextField).at(0), 'AIza\tBadKey');
      await tester.pumpAndSettle();
      await tester.tap(find.text('設定を保存'));
      await tester.pump();

      tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.textContaining('API キーに無効な制御文字'));
      await tester.pump();
      expect(find.textContaining('API キーに無効な制御文字'), findsOneWidget);
      expect(controller.settings.geminiApiKey, isEmpty);

      // 2. Fix API key, enter invalid custom model ID ('..').
      await tester.enterText(find.byType(TextField).at(0), 'AIzaGoodKey');
      await tester.enterText(find.byType(TextField).at(1), '..');
      await tester.pumpAndSettle();
      await tester.tap(find.text('設定を保存'));
      await tester.pump();

      tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.textContaining('モデル ID は半角英数字'));
      await tester.pump();
      expect(find.textContaining('モデル ID は半角英数字'), findsOneWidget);
      expect(controller.settings.customApiModelId, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('SynchronizedCompareView handles numpad1 shortcut', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);

      late GenerationSession session;
      await tester.runAsync(() async {
        await controller.initialize();
        session = await repo.createSession(
          prompt: 'Numpad test',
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
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: session.id,
            controller: controller,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.numpad1);
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (controller.findSessionById(session.id)?.images.first.status ==
                ReviewStatus.picked &&
            !controller.isRefreshingLibrary) {
          break;
        }
      }
      expect(
        controller.findSessionById(session.id)?.images.first.status,
        ReviewStatus.picked,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'Compact HomeScreen hides redundant AppBar and Headless chip, supports Focus mode and collapsible targets',
      (tester) async {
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
        await tester.runAsync(() async {
          await controller.initialize();
          controller.setMode(WorkspaceMode.api);
        });

        final originalOnError = FlutterError.onError;
        final errors = <FlutterErrorDetails>[];
        FlutterError.onError = errors.add;
        tester.view.physicalSize = const Size(360, 740);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        try {
          await tester.pumpWidget(
            MaterialApp(home: HomeScreen(controller: controller)),
          );
          await tester.pump();

          final mediaSize = MediaQuery.sizeOf(
            tester.element(find.byType(MasterPromptBar)),
          );
          expect(mediaSize.width, 360);
          expect(controller.isAdvancedMode, isFalse);
          expect(controller.settings.broadcastStaggerEnabled, isFalse);

          // Compact workspace tab omits the top AppBar to maximize viewport.
          expect(find.byType(AppBar), findsNothing);
          // Redundant headless toggle is not shown on compact screens.
          expect(find.text('ヘッドレス'), findsNothing);
          // Compact bottom navigation bar is visible.
          expect(find.byType(NavigationBar), findsOneWidget);
          // MasterPromptBar collapses target chips behind the inline 4/4 pill.
          expect(find.text('送信対象'), findsNothing);
          expect(find.text('4/4'), findsOneWidget);

          // Tapping 4/4 expands target chips and allows toggling a pane.
          await tester.tap(find.text('4/4'));
          await tester.pump();
          expect(find.text('送信対象'), findsOneWidget);
          await tester.tap(find.text('画面4'));
          await tester.pump();
          expect(find.text('3/4'), findsOneWidget);

          // Open compact workspace controls bottom sheet.
          await tester.tap(find.byTooltip('表示・アカウント設定'));
          await tester.pumpAndSettle();
          expect(find.text('ワークスペース設定'), findsOneWidget);
          Navigator.of(tester.element(find.text('ワークスペース設定'))).pop();
          await tester.pumpAndSettle();

          // Enter Focus Mode: hides NavigationBar and MasterPromptBar.
          await tester.tap(find.byTooltip('集中表示（全画面拡大）'));
          await tester.pump();
          expect(find.byType(NavigationBar), findsNothing);
          expect(find.byType(MasterPromptBar), findsNothing);
          expect(find.text('集中表示中'), findsOneWidget);

          // Exit Focus Mode restores NavigationBar and MasterPromptBar.
          await tester.tap(find.text('戻る'));
          await tester.pump();
          expect(find.byType(NavigationBar), findsOneWidget);
          expect(find.byType(MasterPromptBar), findsOneWidget);

          // Switching to Library tab restores the AppBar.
          await tester.tap(find.text('画像ライブラリ'));
          await tester.pump();
          expect(find.byType(AppBar), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
        } finally {
          FlutterError.onError = originalOnError;
        }
        expect(errors, isEmpty);
      },
    );
  });

  group('Comprehensive audit round 3 fixes & regression tests', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_round3_');
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('ImageMediaUtils, AppSettings HTTPS guard, and LibraryRepository sessionId hardening', () async {
      final b64 = base64Encode(valid1x1Png);
      expect(
        ImageMediaUtils.normalizeBase64Data('  data:image/png;base64, \n$b64\r\n '),
        b64,
      );

      expect(
        AppSettings.isValidAiStudioUrl('http://aistudio.google.com/prompts/new_chat'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl('https://aistudio.google.com:8443/prompts/new_chat'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl('http://accounts.google.com/signin'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl('https://aistudio.google.com/prompts/new_chat'),
        isTrue,
      );
      expect(
        AppSettings.isValidAiStudioUrl('http://localhost:8080/prompts/new_chat'),
        isTrue,
      );

      for (final badId in ['bad:id', 'bad\nid', 'trailing.', ' leadspace']) {
        await expectLater(
          repo.deleteSession(badId),
          throwsArgumentError,
        );
      }

      // Missing reference file triggers clean FormatException before reading bytes.
      final missingRef = ReferenceImageItem(
        filePath: p.join(tempDir.path, 'does_not_exist.png'),
        fileName: 'does_not_exist.png',
        mimeType: 'image/png',
      );
      await expectLater(
        ReferenceImageItem.validateMetadataList(
          [missingRef],
          maxSingleBytes: 1024 * 1024,
          maxTotalBytes: 2 * 1024 * 1024,
          singleLimitLabel: '1MB',
          totalLimitLabel: '2MB',
        ),
        throwsFormatException,
      );
    });

    test('GeminiApiService maps mid-flight client exceptions after dispose to cancellation', () async {
      final clientClosedGate = Completer<void>();
      final throwingOnDisposeClient = MockClient((request) async {
        await clientClosedGate.future;
        throw http.ClientException('Connection closed while receiving data');
      });
      final service = GeminiApiService(httpClient: throwingOnDisposeClient);

      final genFuture = service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'valid-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      final testConnFuture = service.testConnection(
        apiKey: 'valid-key',
        modelId: 'gemini-nano-banana-2.1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));

      service.dispose();
      clientClosedGate.complete();

      final genRes = await genFuture;
      final (ok, msg) = await testConnFuture;
      expect(genRes.isSuccess, isFalse);
      expect(genRes.errorMessage, contains('キャンセル'));
      expect(ok, isFalse);
      expect(msg, contains('キャンセル'));
    });

    test('AiStudioJsBridge fixes hidden toggle fallback, Japanese matchScore boundaries, and observer timeout', () {
      final runSettingsBody = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
        thinkingLevel: 'high',
        aspectRatio: '16:9',
      );
      expect(runSettingsBody, contains('const isAsciiWord ='));
      expect(runSettingsBody, isNot(contains('let fallback = null;\n  if (!Array.isArray(list))')));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('setTimeout(finish, 350)'));

      final broadcastBody = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'hello',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: false,
      );
      expect(
        broadcastBody,
        contains("inputEl.dispatchEvent(new Event('change', { bubbles: true, composed: true }));"),
      );
    });

    test('WorkspaceController preserves WebView 4K/high settings despite restricted API preset, isolates reset sessions, updates latestSession optimistically, and blocks external URLs', () async {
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

      // 1. Restricted API model (gemini-2.5-flash-image, 1K only) while WebView image URL uses Nano Banana 2.1.
      await controller.updateSettings(
        controller.settings.copyWith(
          apiModelId: 'gemini-2.5-flash-image',
          aiStudioImageUrl: AppSettings.defaultAiStudioImageUrl,
        ),
      );
      await controller.setWebViewContentMode(WebViewContentMode.image);
      await controller.setImageResolution(ImageResolution.fourK);
      await controller.setThinkingLevel(ThinkingLevel.high);
      expect(controller.settings.imageResolution, ImageResolution.fourK);
      expect(controller.settings.thinkingLevel, ThinkingLevel.high);

      // 2. openUrlInPane blocks untrusted external destinations.
      await controller.openUrlInPane(0, 'https://evil.example.com/phish');
      expect(controller.paneStates[0].lastStatusMessage, contains('ブロック'));

      // 3. Optimistic _latestSession update on WebView capture before refreshLibrary finishes,
      // and session isolation after openAllPanesToAiStudio.
      final fakeWebCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          initialUrl: WebUri(controller.activeAiStudioUrl),
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (_) async => CallAsyncJavaScriptResult(
            value: jsonEncode({'ok': true}),
          ),
        ),
      );
      controller.registerWebController(0, fakeWebCtrl);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);
      await controller.broadcastPromptAndImages(prompt: 'Session One');
      final listGate = Completer<void>();
      repo.listSessionsGate = listGate;

      final imgB64 = base64Encode(valid1x1Png.followedBy(List.filled(2048, 1)).toList());
      final captureFuture = controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: imgB64,
        mimeType: 'image/png',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.latestSession, isNotNull);
      expect(controller.latestSession!.prompt, 'Session One');
      final firstSessionId = controller.latestSession!.id;

      listGate.complete();
      repo.listSessionsGate = null;
      await captureFuture;

      // Resetting all panes clears active WebView session context so new captures do not mix in.
      await controller.openAllPanesToAiStudio();
      expect(controller.activeWebviewSessionId, isNull);
      await controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: imgB64,
        mimeType: 'image/png',
      );
      expect(controller.latestSession!.id, isNot(firstSessionId));
      expect(controller.sessions.length, 2);

      // 4. WebView broadcast checks missing reference files gracefully.
      controller.addReferenceImages([
        ReferenceImageItem(
          filePath: p.join(tempDir.path, 'missing_wv_ref.png'),
          fileName: 'missing_wv_ref.png',
          mimeType: 'image/png',
        ),
      ]);
      await controller.broadcastPromptAndImages(prompt: 'with missing ref');
      expect(controller.lastGlobalNotice, contains('参照画像'));
      expect(controller.isBroadcasting, isFalse);
    });

    test('WorkspaceController handles SPA visited URL transitions and skips premature observer on mode loadUrl', () async {
      final loadedUrls = <String>[];
      final evalScripts = <String>[];

      final fakePlatform = RecordingPlatformInAppWebViewController(
        onLoadUrl: (url) => loadedUrls.add(url),
        onEvaluateJavascript: (src) => evalScripts.add(src),
      );
      final fakeCtrl = InAppWebViewController.fromPlatform(platform: fakePlatform);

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
      controller.registerWebController(0, fakeCtrl);

      // Switching content mode queues loadUrl and does not evaluate observer on the old pre-load page.
      await controller.setWebViewContentMode(WebViewContentMode.image);
      expect(loadedUrls, [AppSettings.defaultAiStudioImageUrl]);
      expect(evalScripts, isEmpty);

      // Simulate login flow via SPA URL updates (onUpdateVisitedHistory).
      loadedUrls.clear();
      controller.updateWebPaneLoading(
        0,
        false,
        url: 'https://accounts.google.com/v3/signin',
      );
      controller.updateWebPaneVisitedUrl(
        0,
        'https://aistudio.google.com/prompts/new_chat',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        controller.paneStates[0].currentUrl,
        'https://aistudio.google.com/prompts/new_chat',
      );
      expect(loadedUrls, [AppSettings.defaultAiStudioImageUrl]);
    });

    testWidgets('ApiPaneGrid disables regenerate button while pending settings queue in regenerateSingleApiPane', (tester) async {
      final slowSettings = SlowSettingsService();
      final saveGate = Completer<void>();
      final mockClient = MockClient((_) async {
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
        settingsService: slowSettings,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(httpClient: mockClient),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
        await controller.updateSettings(
          controller.settings.copyWith(geminiApiKey: 'valid-key'),
        );
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.single);
      });

      final promptCtrl = TextEditingController(text: 'Busy check');
      addTearDown(promptCtrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => ApiPaneGrid(
                controller: controller,
                promptController: promptCtrl,
                onInspectSession: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      slowSettings.saveGate = saveGate;
      late Future<void> settingsFuture;
      late Future<void> regenFuture;
      await tester.runAsync(() async {
        settingsFuture = controller.setBroadcastStagger(enabled: true);
        regenFuture = controller.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'Busy check',
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
      });
      await tester.pump();

      expect(controller.isPaneApiBusy(0), isTrue);
      final btnDuring = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.refresh),
      );
      expect(btnDuring.onPressed, isNull);

      await tester.runAsync(() async {
        saveGate.complete();
        await Future.wait([settingsFuture, regenFuture]);
      });
      await tester.pump();

      expect(controller.isPaneApiBusy(0), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('SettingsScreen validates custom User-Agent when custom preset is active', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() => controller.initialize());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: controller)),
        ),
      );
      await tester.pump();

      // Switch preset to custom, verify control-char UA fails before mutating settings.
      await tester.scrollUntilVisible(
        find.text('User-Agent プリセット（Google ログイン・権限エラー対策）'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      // Switch preset to custom before entering invalid control character in custom UA.
      await controller.updateSettings(
        controller.settings.copyWith(userAgentPreset: UserAgentPreset.custom),
      );
      await tester.pump();
      await tester.scrollUntilVisible(
        find.text('カスタム User-Agent'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      final customUaField = find.widgetWithText(TextField, 'カスタム User-Agent');
      await tester.enterText(customUaField, 'Mozilla/5.0\tBadUA');
      await tester.pump();

      await tester.pumpAndSettle();
      await tester.tap(find.text('設定を保存'));
      await tester.pump();

      await tester.scrollUntilVisible(
        find.textContaining('カスタム User-Agent は 1024 文字以内で'),
        -300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.textContaining('カスタム User-Agent は 1024 文字以内で'),
        findsOneWidget,
      );
      expect(controller.settings.customUserAgent, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('AiStudioMultipleBuilderApp disposes controller and invokes onDispose callback on unmount', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await tester.runAsync(() async {
        await controller.initialize();
        controller.setMode(WorkspaceMode.api);
      });
      var onDisposeCalled = false;

      await tester.pumpWidget(
        AiStudioMultipleBuilderApp(
          controller: controller,
          onDispose: () => onDisposeCalled = true,
        ),
      );
      await tester.pump();

      await tester.pumpWidget(const SizedBox.shrink());
      expect(onDisposeCalled, isTrue);
      // Calling a controller method after dispose safely no-ops instead of throwing.
      await controller.refreshLibrary();
    });
  });

  group('Comprehensive review fixes: Unit 4 UI consistency & input handling', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit4_fix_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'unit4.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('MasterPromptBar consumes Ctrl+Enter KeyRepeatEvent without duplicate sends', (tester) async {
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
          controller.settings.copyWith(geminiApiKey: 'AIzaTestKey123'),
        );
      });

      final promptCtrl = TextEditingController(text: 'repeat guard');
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

      await tester.runAsync(() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      expect(apiCalls, 1);
      expect(promptCtrl.text, 'repeat guard');
    });

    testWidgets('SettingsScreen displays UA error when non-custom preset is active and shows rejection notice on busy logout', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
        await controller.updateSettings(
          controller.settings.copyWith(
            userAgentPreset: UserAgentPreset.custom,
            customUserAgent: 'Bad\nUA',
          ),
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: controller)),
        ),
      );
      await tester.pump();

      // Switch preset back to systemDefault via controller while invalid text remains in field.
      await tester.runAsync(() async {
        await controller.mutateSettings(
          (s) => s.copyWith(userAgentPreset: UserAgentPreset.systemDefault),
        );
      });
      await tester.pump();

      // ISSUE-66: Hidden invalid custom UA must NOT deadlock saving unrelated settings when systemDefault is selected.
      await tester.pumpAndSettle();
      await tester.tap(find.text('設定を保存'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('カスタム User-Agent は 1024 文字以内で'),
        findsNothing,
      );

      // Start headless auto-batch and attempt logout from SettingsScreen -> shows rejection notice, not cookie failure.
      final jsCallGate = Completer<void>();
      await tester.runAsync(() async {
        await controller.setWebViewContentMode(WebViewContentMode.image);
        await controller.setHeadlessMode(true);
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
              await jsCallGate.future;
              return CallAsyncJavaScriptResult(
                value: jsonEncode({'isGenerating': true, 'rateLimited': false}),
              );
            },
          ),
        );
        controller.registerWebController(0, fakeCtrl);
        controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);
      });

      late Future<void> batchFuture;
      await tester.runAsync(() async {
        batchFuture = controller.startHeadlessAutoBatch(
          prompt: 'busy logout check',
          targetCount: 1,
          pollIntervalMs: 50,
          roundTimeoutMs: 1000,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();

      await tester.scrollUntilVisible(
        find.textContaining('ログアウト'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.textContaining('ログアウト').first);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('ログアウト').first);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('Cookie 削除に失敗しました'), findsNothing);
      expect(
        find.textContaining('ヘッドレス自動生成中'),
        findsWidgets,
        reason: 'notice=${controller.lastGlobalNotice} running=${controller.isHeadlessAutoBatchRunning} snack=${find.byType(SnackBar).evaluate().length}',
      );

      controller.stopHeadlessAutoBatch();
      if (!jsCallGate.isCompleted) jsCallGate.complete();
      await tester.runAsync(() => batchFuture);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('WorkspaceScreen disables account menu button during headless auto-batch', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
      addTearDown(() => restoreInAppWebViewPlatform(previousPlatform));

      final jsCallGate = Completer<void>();
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
        await controller.setWebViewContentMode(WebViewContentMode.image);
        await controller.setHeadlessMode(true);
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (_) async {
              await jsCallGate.future;
              return CallAsyncJavaScriptResult(
                value: jsonEncode({'isGenerating': true, 'rateLimited': false}),
              );
            },
          ),
        );
        controller.registerWebController(0, fakeCtrl);
        controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WorkspaceScreen(
              controller: controller,
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      late Future<void> batchFuture;
      await tester.runAsync(() async {
        batchFuture = controller.startHeadlessAutoBatch(
          prompt: 'menu disabled check',
          targetCount: 1,
          pollIntervalMs: 50,
          roundTimeoutMs: 1000,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();

      final menuBtnFinder = find.ancestor(
        of: find.text('アカウント'),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      );
      expect(menuBtnFinder, findsOneWidget);
      final menuBtn = tester.widget<ButtonStyleButton>(menuBtnFinder);
      expect(menuBtn.onPressed, isNull);

      controller.stopHeadlessAutoBatch();
      if (!jsCallGate.isCompleted) jsCallGate.complete();
      await tester.runAsync(() => batchFuture);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('Audit Unit 4: UI widgets, WebView lifecycle, and app exit', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('audit_unit4_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'audit_unit4.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('SettingsScreen validates multiple fields simultaneously, pretty-prints minified selector JSON, and shows busy rejection SnackBar', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: controller)),
        ),
      );
      await tester.pump();

      // Enter invalid API key AND invalid AI Studio URL simultaneously.
      await tester.enterText(
        find.widgetWithText(TextField, 'Gemini API キー'),
        'bad key with space',
      );
      await tester.scrollUntilVisible(
        find.widgetWithText(TextField, 'AI Studio テキストモード URL'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'AI Studio テキストモード URL'),
        'ftp://invalid.example.com',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('設定を保存'));
      await tester.pump();

      // Both error messages must be present simultaneously.
      final listScrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).first,
      );
      listScrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.textContaining('API キーに無効な制御文字'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.textContaining('http:// または https:// で始まる有効な URL'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('http:// または https:// で始まる有効な URL'),
        findsOneWidget,
      );

      // Fix both fields and enter valid minified selector JSON.
      listScrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Gemini API キー'),
        'AIzaValidKey123',
      );
      await tester.scrollUntilVisible(
        find.widgetWithText(TextField, 'AI Studio テキストモード URL'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'AI Studio テキストモード URL'),
        AppSettings.defaultAiStudioUrl,
      );
      final minifiedJson = jsonEncode(SelectorConfig.defaults.toJson());
      await tester.pumpAndSettle();
      final selectorFieldFinder = find.byWidgetPredicate(
        (w) => w is TextField && w.maxLines == 12,
      );
      await tester.scrollUntilVisible(
        selectorFieldFinder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(selectorFieldFinder);
      await tester.pumpAndSettle();
      await tester.enterText(selectorFieldFinder, minifiedJson);
      await tester.tap(find.text('設定を保存'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();

      final selectorTextField = tester.widget<TextField>(selectorFieldFinder);
      expect(
        selectorTextField.controller!.text,
        SelectorConfig.defaults.toPrettyJson(),
      );
      expect(find.text('設定を保存しました。'), findsOneWidget);
      ScaffoldMessenger.of(
        tester.element(find.byType(SettingsScreen)),
      ).clearSnackBars();
      await tester.pumpAndSettle();

      // Start headless auto-batch and verify switching headless toggle shows busy SnackBar.
      final jsGate = Completer<void>();
      await tester.runAsync(() async {
        await controller.setWebViewContentMode(WebViewContentMode.image);
        await controller.setHeadlessMode(true);
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(controller.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (_) async {
              await jsGate.future;
              return CallAsyncJavaScriptResult(
                value: jsonEncode({'isGenerating': true, 'rateLimited': false}),
              );
            },
          ),
        );
        controller.registerWebController(0, fakeCtrl);
        controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);
      });

      late Future<void> batchFuture;
      await tester.runAsync(() async {
        batchFuture = controller.startHeadlessAutoBatch(
          prompt: 'busy settings snackbar',
          targetCount: 1,
          pollIntervalMs: 50,
          roundTimeoutMs: 1000,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();

      listScrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      // Toggles are disabled during active headless auto-batch.
      final headlessTile = tester.widget<SwitchListTile>(
        find.widgetWithText(SwitchListTile, 'ヘッドレスモード'),
      );
      expect(headlessTile.onChanged, isNull);
      final advancedTile = tester.widget<SwitchListTile>(
        find.widgetWithText(SwitchListTile, 'アドバンスモード'),
      );
      expect(advancedTile.onChanged, isNull);

      controller.stopHeadlessAutoBatch();
      if (!jsGate.isCompleted) jsGate.complete();
      await tester.runAsync(() => batchFuture);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('ApiPaneGrid shows loading indicator while pane is waiting on pending settings before isApiGenerating flips', (tester) async {
      final slowSettings = SlowSettingsService();
      final controller = WorkspaceController(
        settingsService: slowSettings,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
        await controller.updateSettings(
          controller.settings.copyWith(
            defaultLayout: PaneLayout.single,
            geminiApiKey: 'AIzaValidKey',
          ),
        );
        controller.setMode(WorkspaceMode.api);
        controller.setLayout(PaneLayout.single);
      });

      final promptCtrl = TextEditingController(text: 'regenerate busy spinner');
      addTearDown(promptCtrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => ApiPaneGrid(
                controller: controller,
                promptController: promptCtrl,
                onInspectSession: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      slowSettings.saveGate = Completer<void>();
      late Future<void> pendingSettingsFuture;
      late Future<void> regenFuture;
      await tester.runAsync(() async {
        pendingSettingsFuture = controller.setAspectRatio('16:9');
        regenFuture = controller.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'regenerate busy spinner',
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
      });
      await tester.pump();

      expect(controller.paneStates[0].isApiGenerating, isFalse);
      expect(controller.isPaneApiBusy(0), isTrue);
      expect(find.text('Gemini API で生成中...'), findsOneWidget);

      slowSettings.saveGate!.complete();
      await tester.runAsync(() => Future.wait([pendingSettingsFuture, regenFuture]));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('LibraryScreen skips redundant DB queries when tapping the already-selected mode chip', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LibraryScreen(controller: controller)),
        ),
      );
      await tester.pump();

      final initialCalls = repo.listSessionsCalls;
      await tester.tap(find.text('全モード'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      expect(repo.listSessionsCalls, initialCalls);

      await tester.tap(find.text('有料 API'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      expect(repo.listSessionsCalls, initialCalls + 1);

      await tester.tap(find.text('有料 API'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      expect(repo.listSessionsCalls, initialCalls + 1);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('runGuardedUiAction does not throw when no ScaffoldMessenger exists', (tester) async {
      late BuildContext capturedContext;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (context) {
              capturedContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      await runGuardedUiAction(
        capturedContext,
        () async => throw StateError('boom without scaffold'),
        errorPrefix: 'エラー',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('AiStudioMultipleBuilderApp invokes onDispose only once across exit request and widget dispose', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      await tester.runAsync(() async {
        await controller.initialize();
      });

      var disposeCalls = 0;
      await tester.pumpWidget(
        AiStudioMultipleBuilderApp(
          controller: controller,
          onDispose: () async {
            disposeCalls++;
          },
        ),
      );
      await tester.pump();

      final exitResult = await tester.runAsync(
        () => ServicesBinding.instance.handleRequestAppExit(),
      );
      expect(exitResult, isNotNull);
      expect(disposeCalls, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      expect(disposeCalls, 1);
    });
  });

  group('Full-codebase review fixes: Unit 3 UI state & boundary handling', () {
    late Directory tempDir;
    late Unit2AuditRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('review_unit3_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      repo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'review_unit3.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('SettingsScreen resets DropdownButtonFormField value back to persisted settings when rejected', (tester) async {
      SharedPreferences.setMockInitialValues({
        'user_agent_preset': UserAgentPreset.systemDefault.name,
      });
      final slowSettings = SlowSettingsService();
      final controller = WorkspaceController(
        settingsService: slowSettings,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await controller.initialize();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: controller)),
        ),
      );
      await tester.pump();

      // 1. Trigger a failed User-Agent preset save: dropdown must snap back to systemDefault.
      final uaDropdown = find.byType(DropdownButtonFormField<UserAgentPreset>);
      await tester.scrollUntilVisible(
        uaDropdown,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      slowSettings.failNextSave = true;
      await tester.tap(uaDropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Desktop Chrome (ログイン回避試行)').last);
      await tester.pumpAndSettle();

      expect(controller.settings.userAgentPreset, UserAgentPreset.systemDefault);
      expect(
        tester.state<FormFieldState<UserAgentPreset>>(uaDropdown).value,
        UserAgentPreset.systemDefault,
      );

      // 2. Trigger a failed apiModelId preset save: dropdown must snap back to default preset.
      final modelDropdown = find.byType(DropdownButtonFormField<String>);
      await tester.scrollUntilVisible(
        modelDropdown,
        -300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      slowSettings.failNextSave = true;
      await tester.tap(modelDropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Nano Banana 2.1').last);
      await tester.pumpAndSettle();

      expect(
        controller.settings.apiModelId,
        GeminiImageModelPreset.presets.first.id,
      );
      expect(
        tester.state<FormFieldState<String>>(modelDropdown).value,
        GeminiImageModelPreset.presets.first.id,
      );
    });

    testWidgets('SynchronizedCompareView rejects pickedOnly export before opening folder picker when pickedCount is 0', (tester) async {
      late GenerationSession session;
      await tester.runAsync(() async {
        session = await repo.createSession(
          prompt: 'Zero picked session',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
        );
        await repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: Uint8List.fromList(List.filled(2048, 9)),
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
        );
      });

      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() => controller.initialize());

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: session.id,
            controller: controller,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('エクスポート'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('採用画像のみ書き出し (0枚)'));
      await tester.pump();

      expect(find.text('採用ステータスの画像がありません。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Comprehensive code review: UI guards & state fixes', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
      addTearDown(() => restoreInAppWebViewPlatform(previousPlatform));
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('aistudio_ui_fixes_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'ui_fixes.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets(
      'MasterPromptBar disables reference remove, clear, add, drop, and Ctrl+V paste while busy',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final reqGate = Completer<void>();
        var clipboardReadCalls = 0;
        late File refFile;
        late File extraDropFile;
        late WorkspaceController controller;

        await tester.runAsync(() async {
          refFile = File(p.join(tempDir.path, 'ref_one.png'));
          await refFile.writeAsBytes(valid1x1Png);
          extraDropFile = File(p.join(tempDir.path, 'ref_drop.png'));
          await extraDropFile.writeAsBytes(valid1x1Png);

          final settingsService = SettingsService();
          await settingsService.save(
            const AppSettings(
              defaultMode: WorkspaceMode.api,
              defaultLayout: PaneLayout.single,
              geminiApiKey: 'AIzaUiBusyKey',
            ),
          );
          controller = WorkspaceController(
            settingsService: settingsService,
            libraryRepository: repo,
            geminiApiService: GeminiApiService(
              maxRetries: 0,
              transientClientFactory: () => MockClient((_) async {
                await reqGate.future;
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
            imagePlatformActions: ImagePlatformActions(
              clipboardFilesReader: () async => const [],
              clipboardImageReader: () async {
                clipboardReadCalls++;
                return valid1x1Png;
              },
            ),
            tempDirectoryProvider: () => Directory(p.join(tempDir.path, 'clip')),
          );
          await controller.initialize();
          controller.attachReferencePaths([refFile.path]);
        });
        addTearDown(() async {
          if (!reqGate.isCompleted) reqGate.complete();
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(
                controller: controller,
                onOpenSettings: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Start in-flight generation so controller.isAnyBatchOrBroadcastRunning becomes true.
        await tester.enterText(find.byType(TextField).first, 'busy ref guard');
        await tester.pump();
        await tester.tap(find.text('並列生成'));
        await tester.pump();
        expect(controller.isBroadcasting, isTrue);

        // 1) "全解除" button is disabled.
        await tester.tap(find.text('全解除'), warnIfMissed: false);
        await tester.pump();
        expect(controller.referenceImages, hasLength(1));

        // 2) Single-chip close icon InkWell is disabled.
        await tester.tap(find.byIcon(Icons.close).first, warnIfMissed: false);
        await tester.pump();
        expect(controller.referenceImages, hasLength(1));

        // 3) Add reference photo button is disabled.
        final addBtn = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.add_photo_alternate_outlined),
        );
        expect(addBtn.onPressed, isNull);

        // 4) Ctrl+V paste in prompt field (and outside prompt field) is ignored while busy.
        await tester.tap(find.byType(TextField).first);
        await tester.pump();
        await tester.runAsync(() async {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump();
        await tester.runAsync(() async {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
        await tester.pump();
        expect(clipboardReadCalls, 0);
        expect(controller.referenceImages, hasLength(1));

        // 5) DropTarget ignores file drop while busy.
        final dropTarget = tester.widget<DropTarget>(find.byType(DropTarget));
        dropTarget.onDragDone?.call(
          DropDoneDetails(
            files: [DropItemFile(extraDropFile.path)],
            localPosition: Offset.zero,
            globalPosition: Offset.zero,
          ),
        );
        await tester.pump();
        expect(controller.referenceImages, hasLength(1));

        // Finish generation -> reference remove/clear/add re-enable.
        reqGate.complete();
        for (var i = 0; i < 40 && controller.isBroadcasting; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(controller.isBroadcasting, isFalse);
        await tester.tap(find.text('全解除'));
        await tester.pump();
        expect(controller.referenceImages, isEmpty);
      },
    );

    testWidgets(
      'SynchronizedCompareView releases flicker Space hold on focus loss and KeyUpEvent under a modal route',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late GenerationSession session;
        late WorkspaceController controller;

        await tester.runAsync(() async {
          session = await repo.createSession(
            prompt: 'Flicker safety session',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
            aspectRatio: '1:1',
          );
          for (var i = 0; i < 2; i++) {
            await repo.saveImageBytes(
              sessionId: session.id,
              paneIndex: i,
              bytes: Uint8List.fromList(valid1x1Png),
              mimeType: 'image/png',
              sourceMode: WorkspaceMode.api,
              modelId: 'gemini-nano-banana-3',
            );
          }
          controller = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await controller.initialize();
          await controller.refreshLibrary();
        });
        addTearDown(controller.dispose);

        final externalFocus = FocusNode();
        addTearDown(externalFocus.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  TextField(
                    key: const ValueKey('external_focus_field'),
                    focusNode: externalFocus,
                  ),
                  Expanded(
                    child: SynchronizedCompareView(
                      sessionId: session.id,
                      controller: controller,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Switch to A/B comparison -> Flicker sub-mode.
        await tester.tap(find.text('A/B'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('フリッカー'));
        await tester.pumpAndSettle();
        expect(find.text('表示中: A (画面 1)'), findsOneWidget);

        // Hold Space -> shows B, then steal focus -> resets to A cleanly.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(find.text('表示中: B (画面 2)'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('external_focus_field')));
        await tester.pump();
        expect(find.text('表示中: A (画面 1)'), findsOneWidget);

        await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await tester.pump();

        // Return focus to SynchronizedCompareView's KeyboardListener node.
        Focus.of(
          tester.element(find.byKey(const ValueKey('flicker_tap_surface'))),
        ).requestFocus();
        await tester.pump();
        expect(find.text('表示中: A (画面 1)'), findsOneWidget);

        // Hold Space -> open modal route (e.g. export or restore dialog) -> release Space -> close modal -> must stay on A.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(find.text('表示中: B (画面 2)'), findsOneWidget);

        unawaited(
          showDialog<void>(
            context: tester.element(find.byType(SynchronizedCompareView)),
            builder: (ctx) => const AlertDialog(title: Text('Blocking modal')),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Blocking modal'), findsOneWidget);

        await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await tester.pump();

        Navigator.of(
          tester.element(find.text('Blocking modal')),
        ).pop();
        await tester.pumpAndSettle();

        expect(find.text('表示中: A (画面 1)'), findsOneWidget);
      },
    );

    testWidgets(
      'Prompt library sheet resets selectedCategory when deleting the last template in that category',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late WorkspaceController controller;
        await tester.runAsync(() async {
          controller = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await controller.initialize();
          await controller.savePromptTemplate(
            title: 'Anime Tpl',
            content: 'anime prompt body',
            category: 'Anime',
          );
          await controller.savePromptTemplate(
            title: 'Photo Tpl',
            content: 'photo prompt body',
            category: 'Photo',
          );
        });
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(
                controller: controller,
                onOpenSettings: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('prompt_templates_button')));
        await tester.pumpAndSettle();

        // Filter by category 'Anime' (both chip and tile badge might contain 'Anime', tap the ChoiceChip).
        await tester.tap(find.widgetWithText(ChoiceChip, 'Anime'));
        await tester.pumpAndSettle();
        expect(find.text('Anime Tpl'), findsOneWidget);
        expect(find.text('Photo Tpl'), findsNothing);

        // Delete the only 'Anime' template via its delete icon inside the sheet.
        await tester.tap(find.byTooltip('削除').first);
        for (var i = 0; i < 40 && controller.promptTemplates.length > 1; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        // Category 'Anime' vanished; selectedCategory must auto-reset to '' so 'Photo Tpl' is shown instead of an empty locked state.
        expect(find.widgetWithText(ChoiceChip, 'Anime'), findsNothing);
        expect(find.text('Photo Tpl'), findsOneWidget);
      },
    );

    testWidgets(
      'ApiAdvancedParamsDialog shows confirmation SnackBar after pop without deactivated-ancestor error',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late WorkspaceController controller;
        await tester.runAsync(() async {
          final settingsService = SettingsService();
          await settingsService.save(
            const AppSettings(
              defaultMode: WorkspaceMode.api,
              defaultLayout: PaneLayout.single,
              geminiApiKey: 'AIzaDialogKey',
              advancedMode: true,
            ),
          );
          controller = WorkspaceController(
            settingsService: settingsService,
            libraryRepository: repo,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await controller.initialize();
        });
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(
                controller: controller,
                onOpenSettings: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey('api_advanced_params_button')),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const ValueKey('api_system_instruction_field')),
          'Keep crisp lines',
        );
        await tester.tap(
          find.byKey(const ValueKey('api_advanced_params_save_button')),
        );
        for (var i = 0;
            i < 40 && controller.settings.apiSystemInstruction != 'Keep crisp lines';
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(find.text('Gemini API 詳細パラメータを更新しました。'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'LibraryScreen forwards pickDirectoryOverride and safWriterOverride to SynchronizedCompareView',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late WorkspaceController controller;
        late Directory exportDir;
        var pickedCount = 0;

        await tester.runAsync(() async {
          exportDir = Directory(p.join(tempDir.path, 'library_compare_export'));
          controller = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await controller.initialize();
          final session = await repo.createSession(
            prompt: 'library forward override test',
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
          await controller.refreshLibrary();
        });
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LibraryScreen(
                controller: controller,
                pickDirectoryOverride: ({String? dialogTitle}) async {
                  pickedCount++;
                  return Uri.directory(exportDir.path);
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('精査比較'));
        await tester.pumpAndSettle();
        expect(find.byType(SynchronizedCompareView), findsOneWidget);

        await tester.tap(find.byTooltip('エクスポート'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('バッチ全画像を書き出し (1枚)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.textContaining('書き出しました').evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();

        expect(pickedCount, 1);
        late List<FileSystemEntity> files;
        await tester.runAsync(() async {
          expect(await exportDir.exists(), isTrue);
          files = await exportDir.list().toList();
        });
        expect(files.where((e) => e.path.endsWith('.png')), hasLength(1));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'Compact workspace sheet disables layout changes while single-pane API regeneration is active',
      (tester) async {
        tester.view.physicalSize = const Size(360, 740);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final requestStarted = Completer<void>();
        final reqGate = Completer<void>();
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => MockClient((_) async {
            if (!requestStarted.isCompleted) requestStarted.complete();
            await reqGate.future;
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
        final controller = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: service,
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(() async {
          if (!reqGate.isCompleted) reqGate.complete();
          controller.dispose();
          service.dispose();
        });

        await tester.runAsync(() async {
          await controller.initialize();
          await controller.updateSettings(
            controller.settings.copyWith(geminiApiKey: 'AIzaCompactGuardKey'),
          );
          controller.setMode(WorkspaceMode.api);
        });

        await tester.pumpWidget(
          MaterialApp(home: HomeScreen(controller: controller)),
        );
        await tester.pumpAndSettle();

        final regenFuture = controller.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'compact layout lock check',
        );
        await tester.runAsync(() => requestStarted.future);
        await tester.pump();

        expect(controller.hasActiveApiGeneration, isTrue);
        expect(controller.isAnyBatchOrBroadcastRunning, isFalse);

        await tester.tap(find.byTooltip('表示・アカウント設定'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('ワークスペース設定'), findsOneWidget);

        final layoutButton = tester.widget<SegmentedButton<PaneLayout>>(
          find.byType(SegmentedButton<PaneLayout>),
        );
        expect(layoutButton.onSelectionChanged, isNull);

        Navigator.of(tester.element(find.text('ワークスペース設定'))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        reqGate.complete();
        for (var i = 0; i < 40 && controller.hasActiveApiGeneration; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await regenFuture;
        await tester.pumpAndSettle();
        expect(controller.hasActiveApiGeneration, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'SettingsScreen shows fallback SnackBar on non-busy setWebViewAccountMode failure and LibraryScreen prunes deleted selections',
      (tester) async {
        final ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: true,
            environmentFactoryOverride: (_) async => null,
          ),
        );
        addTearDown(ctrl.dispose);

        late GenerationSession s1;
        await tester.runAsync(() async {
          await ctrl.initialize();
          s1 = await repo.createSession(
            prompt: 'prune deleted selection',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
            aspectRatio: '1:1',
          );
          await repo.saveImageBytes(
            sessionId: s1.id,
            paneIndex: 0,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
          );
          await ctrl.refreshLibrary();
        });

        // 1. SettingsScreen displays failure notice SnackBar even when not busy.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SettingsScreen(controller: ctrl)),
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('2アカウント'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('2アカウント'));
        for (var i = 0; i < 40 && ctrl.lastGlobalNotice == null; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(ctrl.lastGlobalNotice, isNotNull);
        expect(find.byType(SnackBar), findsOneWidget);

        // 2. LibraryScreen prunes deleted session ID from _selectedSessionIds.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: LibraryScreen(controller: ctrl)),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('複数選択モード'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('表示中をすべて選択'));
        await tester.pumpAndSettle();
        expect(find.text('選択中: 1件'), findsOneWidget);

        await tester.runAsync(() => ctrl.deleteSession(s1.id));
        await tester.pumpAndSettle();

        expect(find.text('選択中: 0件'), findsOneWidget);
        final clearSelBtn = tester.widget<TextButton>(
          find.widgetWithText(TextButton, '選択解除'),
        );
        expect(clearSelBtn.onPressed, isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'ISSUE-007/008/009: SafeFileImage offloads >=256KB files without handle lock, LibraryScreen prunes selections outside build, SettingsScreen hides Account 2 in single mode, and WorkspaceScreen syncs controller swap',
      (tester) async {
        // 1. SafeFileImage reads >=256KB files via worker isolate and leaves zero Windows lock.
        const width = 300;
        const height = 300;
        const rowStride = width * 3;
        const pixelBytes = rowStride * height;
        const fileSize = 54 + pixelBytes; // 270,054 bytes (> 256 KB threshold)
        expect(fileSize, greaterThanOrEqualTo(SafeFileImage.offThreadReadThresholdBytes));
        final bmpBytes = Uint8List(fileSize);
        final header = ByteData.sublistView(bmpBytes);
        bmpBytes[0] = 0x42; // 'B'
        bmpBytes[1] = 0x4D; // 'M'
        header.setUint32(2, fileSize, Endian.little);
        header.setUint32(10, 54, Endian.little);
        header.setUint32(14, 40, Endian.little);
        header.setInt32(18, width, Endian.little);
        header.setInt32(22, height, Endian.little);
        header.setUint16(26, 1, Endian.little);
        header.setUint16(28, 24, Endian.little);

        late File largeBmp;
        await tester.runAsync(() async {
          largeBmp = File(p.join(tempDir.path, 'large_off_thread_300x300.bmp'));
          await largeBmp.writeAsBytes(bmpBytes, flush: true);

          final completer = Completer<ImageInfo>();
          final provider = SafeFileImage(largeBmp);
          final stream = provider.resolve(ImageConfiguration.empty);
          late ImageStreamListener listener;
          listener = ImageStreamListener(
            (info, _) {
              stream.removeListener(listener);
              completer.complete(info);
            },
            onError: (e, st) {
              stream.removeListener(listener);
              if (!completer.isCompleted) completer.completeError(e, st);
            },
          );
          stream.addListener(listener);
          final decoded = await completer.future;
          expect(decoded.image.width, width);
          expect(decoded.image.height, height);
          decoded.dispose();

          // Must delete cleanly on Windows right after load.
          largeBmp.deleteSync();
          expect(largeBmp.existsSync(), isFalse);
        });

        // 2. SettingsScreen hides Account 2 logout button when webViewAccountMode is single even if supportsMultiAccount is true.
        final multiCapableCtrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: true,
          ),
        );
        addTearDown(multiCapableCtrl.dispose);

        late GenerationSession apiSession;
        late GenerationSession webSession;
        await tester.runAsync(() async {
          await multiCapableCtrl.initialize();
          apiSession = await repo.createSession(
            prompt: 'issue008 api session',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
            aspectRatio: '1:1',
          );
          await repo.saveImageBytes(
            sessionId: apiSession.id,
            paneIndex: 0,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
          );
          webSession = await repo.createSession(
            prompt: 'issue008 web session',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.webview,
            modelId: AppSettings.defaultApiModelId,
            aspectRatio: '1:1',
          );
          await repo.saveImageBytes(
            sessionId: webSession.id,
            paneIndex: 0,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.webview,
            modelId: AppSettings.defaultApiModelId,
          );
          await multiCapableCtrl.refreshLibrary();
        });

        expect(
          multiCapableCtrl.settings.webViewAccountMode,
          WebViewAccountMode.single,
        );
        await tester.pumpWidget(
          MaterialApp(home: SettingsScreen(controller: multiCapableCtrl)),
        );
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('アカウント1 をログアウト'),
          250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.text('アカウント1 をログアウト'), findsOneWidget);
        expect(find.text('アカウント2 をログアウト'), findsNothing);

        // 3. LibraryScreen updates selections via controller listener cleanly without build() mutation errors.
        await tester.binding.setSurfaceSize(const Size(1280, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LibraryScreen(controller: multiCapableCtrl),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('複数選択モード'));
        await tester.pumpAndSettle();

        final checkboxes = find.byType(Checkbox);
        expect(checkboxes, findsNWidgets(2));
        await tester.tap(checkboxes.at(0));
        await tester.pump();
        await tester.tap(checkboxes.at(1));
        await tester.pump();
        expect(find.text('選択中: 2件'), findsOneWidget);
        expect(
          tester.widget<TextButton>(find.widgetWithText(TextButton, '選択解除')).onPressed,
          isNotNull,
        );

        await tester.tap(find.widgetWithText(ChoiceChip, '有料 API'));
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();
        expect(find.text('選択中: 1件'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.runAsync(() async {
          await multiCapableCtrl.deleteSession(apiSession.id);
        });
        await tester.pumpAndSettle();
        expect(find.text('選択中: 0件'), findsOneWidget);
        expect(
          tester.widget<TextButton>(find.widgetWithText(TextButton, '選択解除')).onPressed,
          isNull,
        );

        // 4. WorkspaceScreen syncs _promptController when widget.controller changes in didUpdateWidget.
        final ctrlB = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        addTearDown(ctrlB.dispose);
        await tester.runAsync(() async {
          await ctrlB.initialize();
          final restoredSession = GenerationSession(
            id: 'ws_swap_restore_s1',
            prompt: 'swapped controller restored prompt',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
            aspectRatio: '1:1',
            createdAt: DateTime.now(),
          );
          await ctrlB.restoreSessionToWorkspace(restoredSession);
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(
                controller: multiCapableCtrl,
                onOpenSettings: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('swapped controller restored prompt'), findsNothing);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(
                controller: ctrlB,
                onOpenSettings: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('swapped controller restored prompt'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('Autonomous fix cycle regressions', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('autofix_ui_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'library.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      SharedPreferences.setMockInitialValues({});
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('ISSUE-02: handleRequestAppExit runs prepareForExit before onDispose', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(secureStorage: InMemorySecureStorage()),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
        imagePlatformActions: ImagePlatformActions(
          clipboardFilesReader: () async => const [],
          clipboardImageReader: () async => valid1x1Png,
        ),
        tempDirectoryProvider: () => tempDir,
      );
      late String tempRefPath;
      await tester.runAsync(() async {
        await controller.initialize();
        final paste = await controller.pasteReferenceImagesFromClipboard();
        expect(paste.addedCount, 1);
        tempRefPath = controller.referenceImages.single.filePath;
        expect(File(tempRefPath).existsSync(), isTrue);
      });

      bool? tempExistsDuringOnDispose;
      await tester.pumpWidget(
        AiStudioMultipleBuilderApp(
          controller: controller,
          onDispose: () async {
            tempExistsDuringOnDispose = File(tempRefPath).existsSync();
          },
        ),
      );
      await tester.pump();

      await tester.runAsync(() => ServicesBinding.instance.handleRequestAppExit());
      expect(tempExistsDuringOnDispose, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('ISSUE-05: MasterPromptBar and WorkspaceScreen wide header disable during single-pane API regen while cancel stays enabled', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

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
        maxRetries: 0,
        transientClientFactory: () => MockClient((request) async {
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

      await tester.runAsync(() async {
        await ctrl.initialize();
        await ctrl.updateSettings(
          ctrl.settings.copyWith(
            geminiApiKey: 'AIzaUiIssue05Key',
            autoResizeReferenceImages: false,
          ),
        );
        final refFile = File(p.join(tempDir.path, 'ref.png'));
        refFile.writeAsBytesSync(valid1x1Png);
        final added = ctrl.addReferenceImages([
          _MemoryBackedReferenceImage(
            filePath: refFile.path,
            fileName: 'ref.png',
            mimeType: 'image/png',
            bytes: valid1x1Png,
          ),
        ]);
        expect(added, 1);
        ctrl.setMode(WorkspaceMode.api);
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WorkspaceScreen(
              controller: ctrl,
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      final regenFuture = ctrl.regenerateSingleApiPane(
        paneIndex: 0,
        prompt: 'single regen ui test',
      );
      await tester.runAsync(() async {
        try {
          await requestStarted.future.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          fail(
            'requestStarted timed out; notice=${ctrl.lastGlobalNotice} '
            'status=${ctrl.paneStates[0].lastStatusMessage} '
            'err=${ctrl.paneStates[0].apiError}',
          );
        }
      });
      await tester.pump();

      expect(ctrl.isAnyBatchOrBroadcastRunning, isFalse);
      expect(ctrl.hasActiveApiGeneration, isTrue);

      // Cancel button remains enabled while send/clear controls are disabled.
      final cancelBtn = tester.widget<ButtonStyleButton>(
        find.byKey(const ValueKey('api_cancel_button')),
      );
      expect(cancelBtn.onPressed, isNotNull);

      final clearBtn = tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text('全解除'),
          matching: find.bySubtype<ButtonStyleButton>(),
        ),
      );
      expect(clearBtn.onPressed, isNull);

      // Wide header mode and layout selectors are disabled during single-pane API regen.
      final modeSelector = tester.widget<SegmentedButton<WorkspaceMode>>(
        find.byType(SegmentedButton<WorkspaceMode>),
      );
      expect(modeSelector.onSelectionChanged, isNull);
      final layoutSelector = tester.widget<SegmentedButton<PaneLayout>>(
        find.byType(SegmentedButton<PaneLayout>),
      );
      expect(layoutSelector.onSelectionChanged, isNull);

      apiGate.complete();
      for (var i = 0; i < 40 && ctrl.hasActiveApiGeneration; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await regenFuture;
      await tester.pumpAndSettle();
      expect(ctrl.hasActiveApiGeneration, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('ISSUE-07: SafeFileImage loads small files asynchronously and handles empty/missing files', (tester) async {
      await tester.runAsync(() async {
        final smallFile = File(p.join(tempDir.path, 'small.png'));
        await smallFile.writeAsBytes(valid1x1Png, flush: true);
        expect(
          await smallFile.length(),
          lessThan(SafeFileImage.offThreadReadThresholdBytes),
        );

        final completer = Completer<ImageInfo>();
        final stream = SafeFileImage(smallFile).resolve(ImageConfiguration.empty);
        late ImageStreamListener listener;
        listener = ImageStreamListener(
          (info, _) {
            stream.removeListener(listener);
            completer.complete(info);
          },
          onError: (e, st) {
            stream.removeListener(listener);
            if (!completer.isCompleted) completer.completeError(e, st);
          },
        );
        stream.addListener(listener);
        final info = await completer.future;
        expect(info.image.width, 1);
        expect(info.image.height, 1);
        info.dispose();

        // Empty file rejects cleanly.
        final emptyFile = File(p.join(tempDir.path, 'empty.png'));
        await emptyFile.writeAsBytes(const <int>[], flush: true);
        final emptyErr = Completer<Object>();
        final emptyStream =
            SafeFileImage(emptyFile).resolve(ImageConfiguration.empty);
        late ImageStreamListener emptyListener;
        emptyListener = ImageStreamListener(
          (info, _) {
            info.dispose();
            emptyStream.removeListener(emptyListener);
          },
          onError: (e, _) {
            emptyStream.removeListener(emptyListener);
            if (!emptyErr.isCompleted) emptyErr.complete(e);
          },
        );
        emptyStream.addListener(emptyListener);
        expect(await emptyErr.future, isA<StateError>());

        // Missing file rejects cleanly.
        final missingFile = File(p.join(tempDir.path, 'missing.png'));
        final missingErr = Completer<Object>();
        final missingStream =
            SafeFileImage(missingFile).resolve(ImageConfiguration.empty);
        late ImageStreamListener missingListener;
        missingListener = ImageStreamListener(
          (info, _) {
            info.dispose();
            missingStream.removeListener(missingListener);
          },
          onError: (e, _) {
            missingStream.removeListener(missingListener);
            if (!missingErr.isCompleted) missingErr.complete(e);
          },
        );
        missingStream.addListener(missingListener);
        expect(await missingErr.future, isA<PathNotFoundException>());
      });
    });
  });
}

class _MemoryBackedReferenceImage extends ReferenceImageItem {
  const _MemoryBackedReferenceImage({
    required super.filePath,
    required super.fileName,
    required super.mimeType,
    required this.bytes,
  });

  final Uint8List bytes;

  @override
  Future<int> length() async => bytes.length;

  @override
  Future<Uint8List> readBytes() async => bytes;
}
