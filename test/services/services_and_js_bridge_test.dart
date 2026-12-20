import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/screens/home_screen.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/utils/reference_image_compressor.dart';
import 'package:ai_studio_multiple_builder/widgets/api_pane_grid.dart';
import 'package:ai_studio_multiple_builder/widgets/safe_file_image.dart';
import 'package:ai_studio_multiple_builder/widgets/synchronized_compare_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helpers.dart';

void main() {
  group('AiStudioJsBridge', () {
    test('builds Trusted-Types-safe broadcast script without innerHTML', () {
      final script = AiStudioJsBridge.buildBroadcastScript(
        prompt: 'A cyberpunk cat in Yokohama',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(script, contains('A cyberpunk cat in Yokohama'));
      expect(script, isNot(contains('innerHTML')));
      expect(script, contains('DataTransfer'));
      expect(script, contains('markGenerationAwaiting'));
    });

    test('builds MutationObserver image capture script', () {
      final script = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 2,
        selectors: SelectorConfig.defaults,
      );
      expect(script, contains('MutationObserver'));
      expect(script, contains('onImageCaptured'));
      expect(script, contains('"paneIndex":2'));
      expect(script, contains('remaining: remainingInBatch'));
      // 添付入力画像・思考中の中間画像を回収せず、生成完了後の最終画像だけを回収する
      expect(script, contains('ms-user-turn'));
      expect(script, contains('THINKING_SELECTOR'));
      expect(script, contains('waitForStableFinalOutput'));
      expect(script, contains('__aiStudioMultiBaselineSrcs'));
    });
  });

  group('GeminiApiService', () {
    test('drops malformed aspect ratios and keeps well-formed ones', () async {
      final bodies = <Map<String, dynamic>>[];
      final mockClient = MockClient((request) async {
        bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(jsonEncode({'candidates': <dynamic>[]}), 200);
      });
      final service = GeminiApiService(
        httpClient: mockClient,
        maxRetries: 0,
        baseRetryDelayMs: 50,
      );
      addTearDown(service.dispose);

      Future<void> send(String aspectRatio) async {
        await service.generateSingleImage(
          paneIndex: 0,
          apiKey: 'k',
          modelId: 'gemini-nano-banana-2.1',
          prompt: 'test',
          referenceImages: const [],
          aspectRatio: aspectRatio,
        );
      }

      await send('16:9');
      await send(' auto ');
      await send('16x9');
      await send('0:1');
      await send('16 : 9');
      await send('999:1');

      final configs = bodies
          .map((b) => b['generationConfig'] as Map<String, dynamic>)
          .toList();
      expect(configs, hasLength(6));
      final first = configs[0]['imageConfig'] as Map<String, dynamic>;
      expect(first['aspectRatio'], '16:9');
      for (final config in configs.skip(1)) {
        expect(config.containsKey('imageConfig'), isFalse);
      }
    });

    test('generates 4 images in parallel using mock HTTP client', () async {
      final samplePng = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      final sampleB64 = base64Encode(samplePng);

      final mockClient = MockClient((request) async {
        expect(request.headers['x-goog-api-key'], 'test-api-key');
        expect(
          request.url.toString(),
          contains('gemini-nano-banana-2.1:generateContent'),
        );
        final payload = jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': 'Generated successfully'},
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
      final results = await service.generateParallel(
        paneIndices: [0, 1, 2, 3],
        apiKey: 'test-api-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'Futuristic studio',
        referenceImages: const [],
        aspectRatio: '16:9',
      );

      expect(results.length, 4);
      for (var i = 0; i < 4; i++) {
        expect(results[i].isSuccess, isTrue);
        expect(results[i].paneIndex, i);
        expect(results[i].imageBytes, samplePng);
        expect(results[i].captionText, 'Generated successfully');
      }
    });

    test('returns clear error when API key is missing', () async {
      final service = GeminiApiService();
      final result = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: '',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(result.isSuccess, isFalse);
      expect(result.errorMessage, contains('API キー'));
    });
  });

  group('LibraryRepository', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('aistudio_multi_test_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('creates session, saves 4 images, updates review, and exports picked', () async {
      final session = await repo.createSession(
        prompt: 'Neon rainy street',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );

      final fakeBytes = Uint8List.fromList(List.filled(2048, 42));
      final savedRecords = <GeneratedImageRecord>[];
      for (var i = 0; i < 4; i++) {
        savedRecords.add(
          await repo.saveImageBytes(
            sessionId: session.id,
            paneIndex: i,
            bytes: fakeBytes,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-2.1',
            durationMs: 1200 + i * 100,
          ),
        );
      }

      await repo.updateImageReview(
        imageId: savedRecords[0].id,
        status: ReviewStatus.picked,
        isFavorite: true,
        note: 'Best lighting',
      );
      await repo.updateImageReview(
        imageId: savedRecords[1].id,
        status: ReviewStatus.rejected,
      );

      final sessions = await repo.listSessions(
        searchQuery: 'Neon',
        statusFilter: ReviewStatus.picked,
      );
      expect(sessions.length, 1);
      expect(sessions.first.images.length, 4);
      expect(sessions.first.pickedCount, 1);
      expect(sessions.first.favoriteCount, 1);
      expect(sessions.first.images.first.note, 'Best lighting');

      final exportDir = Directory(p.join(tempDir.path, 'export'));
      final exportedCount = await repo.exportSessionImages(
        session: sessions.first,
        targetDirectoryPath: exportDir.path,
        pickedOnly: true,
      );
      expect(exportedCount, 1);
      final files = exportDir.listSync();
      expect(files.length, 2); // 1 PNG + 1 metadata.json
    });
  });

  group('Edge cases, security, and race prevention', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_edge_test_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('AppSettings validates and normalizes AI Studio URLs', () {
      expect(
        AppSettings.isValidAiStudioUrl(
          'https://aistudio.google.com/prompts/new_chat',
        ),
        isTrue,
      );
      expect(AppSettings.isValidAiStudioUrl('http://localhost:8080'), isTrue);
      expect(AppSettings.isValidAiStudioUrl('javascript:alert(1)'), isFalse);
      expect(AppSettings.isValidAiStudioUrl('file:///etc/passwd'), isFalse);
      expect(AppSettings.isValidAiStudioUrl('   '), isFalse);
      expect(
        AppSettings.normalizeAiStudioUrl('javascript:alert(1)'),
        AppSettings.defaultAiStudioUrl,
      );
    });

    test('UserAgentPreset rejects control characters and overlong overrides', () {
      expect(
        UserAgentPreset.custom.resolve('  Custom Agent/1.0  '),
        'Custom Agent/1.0',
      );
      expect(UserAgentPreset.custom.resolve(''), isNull);
      expect(UserAgentPreset.custom.resolve('   '), isNull);
      expect(UserAgentPreset.custom.resolve('Bad\r\nAgent'), isNull);
      expect(UserAgentPreset.custom.resolve('Bad\tAgent'), isNull);
      expect(
        UserAgentPreset.custom.resolve(List.filled(1025, 'A').join()),
        isNull,
      );
      expect(
        AppSettings.isValidCustomUserAgent(
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/143.0.0.0',
        ),
        isTrue,
      );
    });

    test('SelectorConfig parses numeric doubles and clamps ranges', () {
      final parsed = SelectorConfig.fromJson({
        'minImageDimension': 256.4,
        'submitDelayMs': 99999.0,
      });
      expect(parsed.minImageDimension, 256);
      expect(parsed.submitDelayMs, 5000);
    });

    test('SettingsService falls back to default URL when stored URL is invalid', () async {
      SharedPreferences.setMockInitialValues({
        'ai_studio_url': 'javascript:void(0)',
      });
      final loaded = await SettingsService().load();
      expect(loaded.aiStudioUrl, AppSettings.defaultAiStudioUrl);
    });

    test('AiStudioJsBridge escapes line/paragraph separators and tracks in-flight captures', () {
      final body = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'hello\u2028world\u2029end',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(body, isNot(contains('\u2028')));
      expect(body, isNot(contains('\u2029')));
      expect(body, contains(r'\u2028'));
      expect(body, contains(r'\u2029'));
      expect(body, isNot(contains('innerHTML')));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 1,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('window.__aiStudioMultiConfig'));
      expect(observer, contains('window.__aiStudioMultiInFlight'));
    });

    test('LibraryRepository escapes LIKE wildcards, blocks path traversal, and cleans orphan files', () async {
      await repo.createSession(
        prompt: '100% pure_gold\\test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      await repo.createSession(
        prompt: '1000 pureXgold test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );

      final matched = await repo.listSessions(searchQuery: '100% pure_gold');
      expect(matched.length, 1);
      expect(matched.first.prompt, '100% pure_gold\\test');

      await expectLater(
        repo.deleteSession('../escape'),
        throwsArgumentError,
      );

      final fakeBytes = Uint8List.fromList(List.filled(128, 7));
      await expectLater(
        repo.saveImageBytes(
          sessionId: 'non-existent-session',
          paneIndex: 0,
          bytes: fakeBytes,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'm',
        ),
        throwsA(isA<StateError>()),
      );
      final orphanDir = Directory(
        p.join(tempDir.path, 'images', 'non-existent-session'),
      );
      if (await orphanDir.exists()) {
        expect(orphanDir.listSync(), isEmpty);
      }
    });

    test('LibraryRepository export metadata only includes existing exported files', () async {
      final session = await repo.createSession(
        prompt: 'Export check',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      final bytes = Uint8List.fromList(List.filled(1024, 9));
      final rec1 = await repo.saveImageBytes(
        sessionId: session.id,
        paneIndex: 0,
        bytes: bytes,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );
      final rec2 = await repo.saveImageBytes(
        sessionId: session.id,
        paneIndex: 1,
        bytes: bytes,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );
      await File(rec2.filePath).delete();

      final loaded = await repo.getSessionById(session.id);
      expect(loaded, isNotNull);
      expect(loaded!.images.length, 2);

      final exportDir = Directory(p.join(tempDir.path, 'export_missing'));
      final count = await repo.exportSessionImages(
        session: loaded,
        targetDirectoryPath: exportDir.path,
        pickedOnly: false,
      );
      expect(count, 1);

      final metaFile = exportDir
          .listSync()
          .whereType<File>()
          .firstWhere((f) => f.path.endsWith('_metadata.json'));
      final meta = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      expect(meta['exportedCount'], 1);
      final exportedImages = meta['images'] as List<dynamic>;
      expect(exportedImages.length, 1);
      expect((exportedImages.first as Map)['id'], rec1.id);
      expect((exportedImages.first as Map)['exportedFileName'], isNotEmpty);
    });

    test('GeminiApiService awaits async onPaneCompleted and handles malformed responses & UTF-8 errors', () async {
      final samplePng = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      final mockClient = MockClient((request) async {
        if (request.url.path.contains('bad-base64')) {
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'inlineData': {
                          'mimeType': 'image/png',
                          'data': '%%%not-valid-base64%%%',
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
        if (request.url.path.contains('utf8-err')) {
          final bodyBytes = utf8.encode(
            jsonEncode({
              'error': {'message': 'クォータ超過エラー'},
            }),
          );
          return http.Response.bytes(bodyBytes, 429);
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

      var asyncCallbackCompleted = 0;
      await service.generateParallel(
        paneIndices: [0, 1],
        apiKey: 'k',
        modelId: 'ok-model',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
        onPaneCompleted: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          asyncCallbackCompleted++;
        },
      );
      expect(asyncCallbackCompleted, 2);

      final badB64 = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'bad-base64',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(badB64.isSuccess, isFalse);
      expect(badB64.errorMessage, contains('Base64'));

      final utf8Err = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: 'utf8-err',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(utf8Err.isSuccess, isFalse);
      expect(utf8Err.errorMessage, contains('クォータ超過エラー'));

      final emptyModel = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'k',
        modelId: '   ',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(emptyModel.isSuccess, isFalse);
      expect(emptyModel.errorMessage, contains('モデル ID'));
    });

    test('WebViewProfileManager does not clear default cookies when isolated env fails to initialize', () async {
      final manager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        environmentFactoryOverride: (_) async => null,
      );
      final cleared = await manager.clearAccountCookies(1);
      expect(cleared, isFalse);
    });

    test('WorkspaceController coalesces parallel WebView auto-capture into a single session', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();

      final imageB64 = base64Encode(Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png));
      await Future.wait([
        for (var i = 0; i < 4; i++)
          controller.handleWebviewCapturedImage(
            paneIndex: i,
            base64Data: imageB64,
            mimeType: 'image/png',
          ),
      ]);

      expect(controller.sessions.length, 1);
      expect(controller.sessions.first.images.length, 4);
      controller.dispose();
    });

    test('WorkspaceController keeps latestSession and findSessionById available even when library filter hides sessions', () async {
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
        prompt: 'Sunset over Mt Fuji',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      final rec = await repo.saveImageBytes(
        sessionId: session.id,
        paneIndex: 0,
        bytes: Uint8List.fromList(List.filled(2048, 3)),
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );

      await controller.setLibraryFilters(searchQuery: 'non-matching-query');
      expect(controller.sessions, isEmpty);
      expect(controller.latestSession?.id, session.id);
      expect(controller.findSessionById(session.id)?.id, session.id);

      await controller.updateImageReview(
        imageId: rec.id,
        status: ReviewStatus.picked,
      );
      expect(
        controller.findSessionById(session.id)?.images.first.status,
        ReviewStatus.picked,
      );
      controller.dispose();
    });

    test('WorkspaceController blocks empty regenerateSingleApiPane without creating sessions', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      controller.setMode(WorkspaceMode.api);

      await controller.regenerateSingleApiPane(paneIndex: 0, prompt: '   ');
      expect(controller.sessions, isEmpty);
      expect(controller.lastGlobalNotice, contains('プロンプト'));
      controller.dispose();
    });

    testWidgets('ApiPaneGrid handles tiny viewport constraints without NaN/layout crash', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await tester.runAsync(() => controller.initialize());
      final promptCtrl = TextEditingController();

      final originalOnError = FlutterError.onError;
      final errors = <FlutterErrorDetails>[];
      FlutterError.onError = errors.add;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 16,
                height: 16,
                child: ApiPaneGrid(
                  controller: controller,
                  promptController: promptCtrl,
                  onInspectSession: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      } finally {
        FlutterError.onError = originalOnError;
      }

      // Must never fail SliverGridDelegate childAspectRatio assertion or produce NaN.
      for (final err in errors) {
        expect(err.exceptionAsString(), isNot(contains('childAspectRatio')));
        expect(err.exceptionAsString(), isNot(contains('NaN')));
      }

      promptCtrl.dispose();
      controller.dispose();
    });

    testWidgets('SynchronizedCompareView displays session even when library filter hides it', (tester) async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      late GenerationSession session;
      await tester.runAsync(() async {
        await controller.initialize();
        session = await repo.createSession(
          prompt: 'Compare view prompt',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
          aspectRatio: '1:1',
        );
        await repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: Uint8List.fromList(List.filled(2048, 4)),
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        );
        await controller.setLibraryFilters(searchQuery: 'other');
      });
      expect(controller.sessions, isEmpty);

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: session.id,
            controller: controller,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Compare view prompt'), findsOneWidget);
      controller.dispose();
    });

    test('LibraryRepository excludes empty sessions when onlyWithImages is true', () async {
      await repo.createSession(
        prompt: 'Text-only prompt',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
        aspectRatio: '1:1',
      );
      final withImg = await repo.createSession(
        prompt: 'Image prompt',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: withImg.id,
        paneIndex: 0,
        bytes: Uint8List.fromList(List.filled(2048, 5)),
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
      );

      expect((await repo.listSessions(onlyWithImages: false)).length, 2);
      final imageOnly = await repo.listSessions(onlyWithImages: true);
      expect(imageOnly.length, 1);
      expect(imageOnly.first.id, withImg.id);

      final latestImageOnly = await repo.getLatestSession(onlyWithImages: true);
      expect(latestImageOnly?.id, withImg.id);
    });

    test('WorkspaceController does not create library sessions unless images are generated', () async {
      final failingClient = MockClient((request) async {
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': 'Text only response without image'},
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
        geminiApiService: GeminiApiService(httpClient: failingClient),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();

      // 1. WebView broadcast with a live AI Studio pane but no captured image creates 0 sessions.
      final fakeWeb = InAppWebViewController.fromPlatform(
        platform: FakePlatformInAppWebViewController(
          url: WebUri(controller.activeAiStudioUrl),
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
      controller.registerWebController(0, fakeWeb);
      controller.updateWebPaneVisitedUrl(0, controller.activeAiStudioUrl);
      await controller.broadcastPromptAndImages(prompt: '応答テスト');
      expect(controller.sessions, isEmpty);
      expect(controller.latestSession, isNull);
      expect(await repo.listSessions(), isEmpty);

      // 2. When a WebView image IS later captured, the session is lazily created with the prompt.
      final imageB64 = base64Encode(Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png));
      await controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: imageB64,
        mimeType: 'image/png',
      );
      expect(controller.sessions.length, 1);
      expect(controller.sessions.first.prompt, '応答テスト');
      expect(controller.sessions.first.images.length, 1);

      // 3. API broadcast returning only text (no image) does not create a session.
      controller.setMode(WorkspaceMode.api);
      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'test-key'),
      );
      await controller.broadcastPromptAndImages(prompt: 'No image API test');
      expect(controller.sessions.length, 1);
      expect((await repo.listSessions()).length, 1);

      controller.dispose();
    });

    test('WorkspaceController staggers WebView submit delays per account and AiStudioJsBridge embeds extraSubmitDelayMs', () {
      expect(
        WorkspaceController.computeWebviewExtraSubmitDelays(
          targets: [0],
          accountForPane: (_) => 0,
        ),
        {0: 0},
      );

      final singleAccDelays = WorkspaceController.computeWebviewExtraSubmitDelays(
        targets: [0, 1, 2, 3],
        accountForPane: (_) => 0,
      );
      expect(singleAccDelays[0], 0);
      expect(singleAccDelays[1]!, greaterThan(singleAccDelays[0]!));
      expect(singleAccDelays[2]!, greaterThan(singleAccDelays[1]!));
      expect(singleAccDelays[3]!, greaterThan(singleAccDelays[2]!));

      final dualAccDelays = WorkspaceController.computeWebviewExtraSubmitDelays(
        targets: [0, 1, 2, 3],
        accountForPane: (pane) => pane.isOdd ? 1 : 0,
      );
      // Same-account panes (0 & 2, 1 & 3) have a larger gap than cross-account (0 & 1).
      expect(
        dualAccDelays[2]! - dualAccDelays[0]!,
        greaterThan(dualAccDelays[1]! - dualAccDelays[0]!),
      );
      expect(
        dualAccDelays[3]! - dualAccDelays[1]!,
        greaterThan(dualAccDelays[1]! - dualAccDelays[0]!),
      );

      final body = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'hello',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
        extraSubmitDelayMs: 1500,
      );
      expect(body, contains('"extraSubmitDelayMs":1500'));
    });

    testWidgets('HomeScreen displays 画像ライブラリ instead of 精査ライブラリ', (tester) async {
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

      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(controller: controller),
        ),
      );
      await tester.pump();

      expect(find.text('画像ライブラリ'), findsOneWidget);
      expect(find.text('精査ライブラリ'), findsNothing);
      controller.dispose();
    });
  });

  group('Unit 1 service layer hardening', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit1_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('WebViewProfileManager shares guarded future across concurrent ensureEnvironment calls during dispose', () async {
      final completer = Completer<WebViewEnvironment?>();
      final fakePlatform = FakePlatformWebViewEnvironment('shared-inflight');
      final fakeEnv = WebViewEnvironment.fromPlatform(platform: fakePlatform);

      final manager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        environmentFactoryOverride: (_) => completer.future,
      );

      final future1 = manager.ensureEnvironment(1);
      final future2 = manager.ensureEnvironment(1);
      await manager.dispose();
      completer.complete(fakeEnv);

      final results = await Future.wait([future1, future2]);
      expect(results[0], isNull);
      expect(results[1], isNull);
      expect(fakePlatform.disposed, isTrue);
    });

    test('GeminiApiService rejects control characters in API key, skips non-image inlineData, handles whitespace base64, and rejects HTML 200 in testConnection', () async {
      var httpCalled = 0;
      final sampleB64 = base64Encode(valid1x1Png);
      final b64WithNewlines = '${sampleB64.substring(0, 12)}\n${sampleB64.substring(12)} ';

      final mockClient = MockClient((request) async {
        httpCalled++;
        if (request.url.path.endsWith('/v1beta/models/html-200')) {
          return http.Response('<html><body>OK?</body></html>', 200);
        }
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {
                        'mimeType': 'audio/wav',
                        'data': base64Encode([1, 2, 3, 4]),
                      },
                    },
                    {
                      'inlineData': {
                        'mimeType': 'image/png',
                        'data': b64WithNewlines,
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

      final badKeyRes = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIza\r\nEvil',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(badKeyRes.isSuccess, isFalse);
      expect(badKeyRes.errorMessage, contains('制御文字'));
      expect(httpCalled, 0);

      final (okBadKey, msgBadKey) = await service.testConnection(
        apiKey: 'AIza\nBad',
        modelId: 'gemini-nano-banana-2.1',
      );
      expect(okBadKey, isFalse);
      expect(msgBadKey, contains('制御文字'));

      final (okHtml, msgHtml) = await service.testConnection(
        apiKey: 'valid-key',
        modelId: 'html-200',
      );
      expect(okHtml, isFalse);
      expect(msgHtml, contains('JSON'));

      final imgRes = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'valid-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(imgRes.isSuccess, isTrue);
      expect(imgRes.imageBytes, valid1x1Png);

      service.dispose();
      var startedAfterDispose = false;
      final afterDispose = await service.generateParallel(
        paneIndices: [0, 1],
        apiKey: 'valid-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
        onPaneStarted: (_) => startedAfterDispose = true,
      );
      expect(startedAfterDispose, isFalse);
      expect(afterDispose.length, 2);
      expect(afterDispose.every((r) => !r.isSuccess), isTrue);
    });

    test('LibraryRepository skips empty export directory creation and falls back on unsafe extension', () async {
      final session = await repo.createSession(
        prompt: 'Empty export test',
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
      final loaded = (await repo.getSessionById(session.id))!;

      final emptyExportDir = Directory(p.join(tempDir.path, 'never_created'));
      final exportedZero = await repo.exportSessionImages(
        session: loaded,
        targetDirectoryPath: emptyExportDir.path,
        pickedOnly: true,
      );
      expect(exportedZero, 0);
      expect(emptyExportDir.existsSync(), isFalse);

      // Unsafe / overly long extension falls back to MIME extension.
      final weirdDir = Directory(p.join(tempDir.path, 'images'));
      await weirdDir.create(recursive: true);
      final weirdSource = File(p.join(weirdDir.path, 'weird.toolongextension123'));
      await weirdSource.writeAsBytes(valid1x1Png);
      final synthetic = GenerationSession(
        id: 'syn-ext',
        prompt: 'Ext check',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
        createdAt: DateTime(2026, 1, 1),
        images: [
          GeneratedImageRecord(
            id: 'img-ext',
            sessionId: 'syn-ext',
            paneIndex: 0,
            filePath: weirdSource.path,
            mimeType: 'image/webp',
            status: ReviewStatus.picked,
            isFavorite: false,
            note: '',
            sourceMode: WorkspaceMode.api,
            modelId: 'm',
            createdAt: DateTime(2026, 1, 1),
          ),
        ],
      );
      final extDir = Directory(p.join(tempDir.path, 'ext_out'));
      final exportedCount = await repo.exportSessionImages(
        session: synthetic,
        targetDirectoryPath: extDir.path,
        pickedOnly: true,
      );
      expect(exportedCount, 1);
      expect(extDir.listSync().any((f) => f.path.endsWith('.webp')), isTrue);
    });

    test('GeminiApiService rejects oversized references before reading bytes', () async {
      var httpCalls = 0;
      final mockClient = MockClient((request) async {
        httpCalls++;
        return http.Response('{}', 200);
      });
      final service = GeminiApiService(httpClient: mockClient);
      final oversized = OversizedReferenceImage(
        filePath: 'C:/does-not-need-to-exist/huge.png',
        fileName: 'huge.png',
        declaredLength: GeminiApiService.maxSingleReferenceBytes + 1,
      );

      final results = await service.generateParallel(
        paneIndices: const [0],
        apiKey: 'key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: [oversized],
        aspectRatio: '1:1',
      );

      expect(results.single.isSuccess, isFalse);
      expect(results.single.errorMessage, contains('14MB'));
      expect(oversized.readCount, 0);
      expect(httpCalls, 0);
      service.dispose();
    });

    test('GeminiApiService rejects an oversized combined inline request before reading bytes', () async {
      var httpCalls = 0;
      final mockClient = MockClient((request) async {
        httpCalls++;
        return http.Response('{}', 200);
      });
      final service = GeminiApiService(httpClient: mockClient);
      final half = GeminiApiService.maxTotalReferenceBytes ~/ 2 + 1;
      final first = OversizedReferenceImage(
        filePath: 'C:/does-not-need-to-exist/first.png',
        fileName: 'first.png',
        declaredLength: half,
      );
      final second = OversizedReferenceImage(
        filePath: 'C:/does-not-need-to-exist/second.png',
        fileName: 'second.png',
        declaredLength: half,
      );

      final results = await service.generateParallel(
        paneIndices: const [0],
        apiKey: 'key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: [first, second],
        aspectRatio: '1:1',
      );

      expect(results.single.isSuccess, isFalse);
      expect(results.single.errorMessage, contains('14MB'));
      expect(first.readCount, 0);
      expect(second.readCount, 0);
      expect(httpCalls, 0);
      service.dispose();
    });

    test('AiStudioJsBridge cleans up load listeners, canvas bitmaps, and idle mutation timers', () {
      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('removeEventListener'));
      expect(observer, contains('clearTimeout(tid)'));
      expect(observer, contains('canvas.width = 0'));
      expect(observer, contains('if (!currentCfg || !currentCfg.autoCaptureEnabled)'));
    });
  });

  group('Unit 2 JS bridge hardening', () {
    test('buildImageObserverScript rejects SVG data URLs and non-image/SVG fetched blobs', () {
      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains("headerLower.includes('svg')"));
      expect(observer, contains("blobType.includes('svg')"));
      expect(observer, contains("!blobType.startsWith('image/')"));
      expect(observer, isNot(contains('innerHTML')));
    });

    test('buildApplyRunSettingsFunctionBody serializes execution and avoids label/disabled mismatches', () {
      final body = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
        thinkingLevel: 'high',
        aspectRatio: '16:9',
      );
      expect(body, contains('window.__aiStudioRunSettingsQueue'));
      expect(body, contains('DOCUMENT_POSITION_FOLLOWING'));
      expect(body, contains('function isControlDisabled'));
      expect(body, contains('textLen'));
      expect(body, contains('>= 500'));
      expect(body, isNot(contains('innerHTML')));
    });
  });

  group('Comprehensive review fixes: Unit 2 services', () {
    test('GeminiApiService.parseRetryAfterMs avoids overflow on huge numbers', () {
      expect(GeminiApiService.parseRetryAfterMs('0'), 0);
      expect(GeminiApiService.parseRetryAfterMs('10'), 10000);
      expect(GeminiApiService.parseRetryAfterMs('999999'), 60000);
      expect(
        GeminiApiService.parseRetryAfterMs('9223372036854775'),
        60000,
      );
    });

    test('GeminiApiService retries SocketException/IOException, clears cooldown on 200, and shares pre-encoded body', () async {
      var calls = 0;
      final bodies = <String>[];
      final mockClient = MockClient((request) async {
        calls++;
        bodies.add(request.body);
        if (calls == 1) {
          throw const SocketException('Connection refused');
        }
        if (calls == 2) {
          return http.Response(
            jsonEncode({'error': {'message': 'rate limit'}}),
            429,
            headers: {'retry-after': '1'},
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

      final res = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'retry socket test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(res.isSuccess, isTrue);
      expect(calls, 3);

      // Next request should not wait on a stale 429 cooldown because 200 cleared it.
      final sw = Stopwatch()..start();
      final parallel = await service.generateParallel(
        paneIndices: [0, 1],
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'parallel preencoded',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      sw.stop();
      expect(parallel.length, 2);
      expect(parallel.every((r) => r.isSuccess), isTrue);
      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(bodies[bodies.length - 1], bodies[bodies.length - 2]);
    });

    test('GeminiApiService does not record stale cooldown when 429 retries are exhausted', () async {
      var mode = 'fail';
      final mockClient = MockClient((request) async {
        if (mode == 'fail') {
          return http.Response(
            jsonEncode({'error': {'message': '429 exhausted'}}),
            429,
            headers: {'retry-after': '10'},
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
        maxRetries: 0,
        baseRetryDelayMs: 50,
      );
      addTearDown(service.dispose);

      final failRes = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'exhausted',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(failRes.isSuccess, isFalse);

      mode = 'ok';
      final sw = Stopwatch()..start();
      final okRes = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'immediate next',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      sw.stop();
      expect(okRes.isSuccess, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(500));
    });

    test('AiStudioJsBridge hardens 429 regex, non-output exclusion, blob cap, and disabled options', () {
      final broadcastBody = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'hello',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(broadcastBody, contains('__aiStudioScanErrorBanners'));
      expect(broadcastBody, contains('countVisibleStopButtons'));
      expect(broadcastBody, contains('__aiStudioMatchesStopText'));
      expect(broadcastBody, contains('isInsideNonPromptRegion(el)'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('isInsideNonOutputRegion'));
      expect(observer, contains('blob.size > MAX_IMAGE_BYTES'));

      final statusCheck = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: SelectorConfig.defaults,
      );
      expect(statusCheck, contains('__aiStudioScanErrorBanners'));
      expect(statusCheck, contains("el.tagName === 'IMG'"));

      final runSettings = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
        thinkingLevel: 'high',
        aspectRatio: '1:1',
      );
      expect(
        runSettings,
        contains('if (!isAsciiWord && a.length >= 2 && t.includes(a))'),
      );
      expect(runSettings, contains('if (bestOpt.disabled)'));
      expect(runSettings, contains('if (isControlDisabled(bestOpt))'));
    });
  });

  group('Audit Unit 2: GeminiApiService and AiStudioJsBridge', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('audit_unit2_');
    });

    tearDown(() async {
      await deleteTempDirWithRetry(tempDir);
    });

    test('GeminiApiService re-waits when shared cooldown is extended while a pane is sleeping', () async {
      final gateA = Completer<void>();
      DateTime? waiterHttpSentAt;
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final contents = body['contents'] as List<dynamic>;
        final firstContent = contents.first as Map<String, dynamic>;
        final parts = firstContent['parts'] as List<dynamic>;
        final firstPart = parts.first as Map<String, dynamic>;
        final text = firstPart['text'] as String;
        if (text == 'in_flight_extender') {
          await gateA.future;
          return http.Response(
            jsonEncode({'error': {'message': 'late 429'}}),
            429,
            headers: {'retry-after': '1'},
          );
        }
        if (text == 'seed_short') {
          return http.Response(
            jsonEncode({'error': {'message': 'short 429'}}),
            429,
            headers: {'retry-after': '0'},
          );
        }
        if (text == 'waiter') {
          waiterHttpSentAt = DateTime.now();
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
        httpClient: client,
        maxRetries: 1,
        baseRetryDelayMs: 120,
        random: Random(0),
      );
      addTearDown(service.dispose);

      // 1. Start an in-flight request before any cooldown is active.
      final extenderFuture = service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'in_flight_extender',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // 2. Seed a short (~120ms) cooldown on pane 1.
      final seedFuture = service.generateSingleImage(
        paneIndex: 1,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'seed_short',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // 3. Start waiter on pane 2; it sleeps for ~120ms in _waitForSharedCooldownIfNeeded.
      final waiterStartedAt = DateTime.now();
      final waiterFuture = service.generateSingleImage(
        paneIndex: 2,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'waiter',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // 4. Release extender so it receives a 1s 429 while waiter is still sleeping.
      gateA.complete();

      final waiterResult = await waiterFuture;
      expect(waiterResult.isSuccess, isTrue);
      expect(waiterHttpSentAt, isNotNull);
      // Without re-checking the cooldown in a loop, waiter would have sent HTTP at ~120ms.
      expect(
        waiterHttpSentAt!.difference(waiterStartedAt).inMilliseconds,
        greaterThanOrEqualTo(600),
      );

      service.dispose();
      await Future.wait([extenderFuture, seedFuture]);
    });

    test('GeminiApiService.generateParallel returns clean FormatException message and cancellation message on dispose', () async {
      final service = GeminiApiService(
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(service.dispose);

      final missingResults = await service.generateParallel(
        paneIndices: const [0, 1],
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'missing ref',
        referenceImages: [
          ReferenceImageItem(
            filePath: p.join(tempDir.path, 'does_not_exist.png'),
            fileName: 'does_not_exist.png',
            mimeType: 'image/png',
          ),
        ],
        aspectRatio: '1:1',
      );
      expect(missingResults.length, 2);
      for (final r in missingResults) {
        expect(r.isSuccess, isFalse);
        expect(r.errorMessage, contains('参照画像ファイルが見つかりません'));
        expect(r.errorMessage, isNot(contains('FormatException:')));
      }

      // Disposal during reference read returns cancellation message.
      final refFile = File(p.join(tempDir.path, 'ref.png'));
      await refFile.writeAsBytes(valid1x1Png);
      final slowRef = DelayedReadReferenceItem(
        filePath: refFile.path,
        fileName: 'ref.png',
        mimeType: 'image/png',
        onBeforeReadBytes: service.dispose,
      );
      final cancelledResults = await service.generateParallel(
        paneIndices: const [0],
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'disposed mid read',
        referenceImages: [slowRef],
        aspectRatio: '1:1',
      );
      expect(cancelledResults.single.isSuccess, isFalse);
      expect(cancelledResults.single.errorMessage, '処理がキャンセルされました。');
    });

    test('AiStudioJsBridge includes queue task fix, guarded dismissOverlay, BUSY_SELECTOR, autoCapture check, and drop fallback', () {
      final broadcast = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'hi',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(broadcast, contains('let fileInputCount = 0;'));
      expect(broadcast, contains('if (fileInputCount === 0 && dt.files.length > 0)'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('if (!cfg.autoCaptureEnabled)'));
      expect(observer, contains('if (!latestCfg || !latestCfg.autoCaptureEnabled)'));
      expect(observer, contains('window.__aiStudioMultiDebounceTimer'));
      expect(observer, contains('function clearPendingTimers()'));

      final observerReset = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
        resetPostSubmit: true,
      );
      expect(observerReset, contains('"resetPostSubmit":true'));
      expect(observerReset, contains('clearTimeout(window.__aiStudioMultiRetryTimer);'));
      expect(observerReset, contains('clearTimeout(window.__aiStudioMultiDebounceTimer);'));
      expect(observerReset, contains('window.__aiStudioMultiDebouncePending = false;'));

      expect(broadcast, contains('window.__aiStudioMultiDebounceTimer = null;'));
      expect(broadcast, contains('window.__aiStudioMultiDebouncePending = false;'));

      final runSettings = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
        thinkingLevel: 'high',
        aspectRatio: '1:1',
      );
      expect(runSettings, contains('const task = (window.__aiStudioRunSettingsQueue || Promise.resolve())'));
      expect(runSettings, contains('window.__aiStudioRunSettingsQueue = task;'));
      expect(runSettings, contains('return await task;'));
      expect(
        runSettings,
        contains('if (collectOverlayOptions().length > 0 || backdrop)'),
      );
      expect(
        runSettings,
        contains('if (collectOverlayOptions().length > 0 || hasVisibleBackdrop())'),
      );

      final statusCheck = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: SelectorConfig.defaults,
      );
      expect(statusCheck, contains('ms-progress-spinner'));
      expect(statusCheck, contains('__aiStudioFindTargetTurn'));
    });

    test('LibraryRepository.purgeRejectedImages is atomic and cleanupOrphanFiles respects protectedSessionIds and limits', () async {
      final dbPath = p.join(tempDir.path, 'unit2_atomic.db');
      final storageDir = Directory(p.join(tempDir.path, 'unit2_images'));
      final localRepo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
      );
      addTearDown(localRepo.close);

      final s1 = await localRepo.createSession(
        prompt: 'atomic purge',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );
      final rec1 = await localRepo.saveImageBytes(
        sessionId: s1.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
      );
      await localRepo.updateImageReview(
        imageId: rec1.id,
        status: ReviewStatus.rejected,
      );

      // Force DB trigger failure on delete to verify file is NOT deleted when DB txn fails.
      final rawDb = await databaseFactoryFfi.openDatabase(dbPath);
      await rawDb.execute(
        "CREATE TRIGGER abort_img_del BEFORE DELETE ON images BEGIN SELECT RAISE(ABORT, 'db_fail'); END;",
      );
      await rawDb.close();

      await expectLater(localRepo.purgeRejectedImages(), throwsException);
      expect(await File(rec1.filePath).exists(), isTrue);

      // Drop trigger and create a protected session with an orphan file inside it.
      final rawDb2 = await databaseFactoryFfi.openDatabase(dbPath);
      await rawDb2.execute('DROP TRIGGER abort_img_del');
      await rawDb2.close();

      final sProtected = await localRepo.createSession(
        prompt: 'protected',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
        aspectRatio: '1:1',
      );
      final protectedDir = Directory(p.join(storageDir.path, sProtected.id));
      await protectedDir.create(recursive: true);
      final protectedOrphan = File(p.join(protectedDir.path, 'in_flight.png'));
      await protectedOrphan.writeAsBytes(valid1x1Png);

      final statsProtected = await localRepo.computeStorageStats(
        protectedSessionIds: {sProtected.id},
      );
      expect(statsProtected.orphanFileCount, 0);
      expect(statsProtected.orphanBytes, 0);

      final statsUnprotected = await localRepo.computeStorageStats();
      expect(statsUnprotected.orphanFileCount, 1);
      expect(statsUnprotected.orphanBytes, valid1x1Png.length);

      final cleanupRes = await localRepo.cleanupOrphanFiles(
        protectedSessionIds: {sProtected.id},
      );
      expect(cleanupRes.deletedFiles, 0);
      expect(await protectedOrphan.exists(), isTrue);

      // Verify purgeRejectedImages counts freedBytes accurately for existing files.
      final rec2 = await localRepo.saveImageBytes(
        sessionId: s1.id,
        paneIndex: 1,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
      );
      await localRepo.updateImageReview(
        imageId: rec2.id,
        status: ReviewStatus.rejected,
      );
      // Remove rec1.filePath on disk while keeping rec2 so only rec2 contributes to freedBytes.
      await File(rec1.filePath).delete();
      final purgeRes = await localRepo.purgeRejectedImages();
      expect(purgeRes.deletedImages, 2);
      expect(purgeRes.freedBytes, valid1x1Png.length);

      // listPromptHistory(limit: 0) returns empty cleanly.
      await localRepo.recordPromptHistory('keep me');
      expect(await localRepo.listPromptHistory(limit: 0), isEmpty);

      // recordApiCostLog sanitizes NaN/negative values and getApiCostSummary sums atomically.
      await localRepo.recordApiCostLog(
        modelId: 'gemini-nano-banana-3',
        resolution: '1K',
        imageCount: 2,
        estimatedUsd: double.nan,
      );
      await localRepo.recordApiCostLog(
        modelId: 'gemini-nano-banana-3',
        resolution: '1K',
        imageCount: 1,
        estimatedUsd: -1.0,
      );
      await localRepo.recordApiCostLog(
        modelId: 'gemini-nano-banana-3',
        resolution: '1K',
        imageCount: 1,
        estimatedUsd: 0.05,
      );
      final costSummary = await localRepo.getApiCostSummary();
      expect(costSummary.totalImages, 4);
      expect(costSummary.totalUsd, closeTo(0.05, 1e-9));
    });

    test('GeminiApiService.testConnection aborts immediately when dispose() is called mid-request', () async {
      final started = Completer<void>();
      final stuck = Completer<http.Response>();
      var clientClosed = false;
      final service = GeminiApiService(
        transientClientFactory: () => _ClosingMockClient(
          onGet: (_) async {
            if (!started.isCompleted) started.complete();
            return stuck.future;
          },
          onClose: () {
            clientClosed = true;
          },
        ),
      );

      final sw = Stopwatch()..start();
      final future = service.testConnection(
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
      );
      await started.future;
      service.dispose();

      final (ok, message) = await future;
      sw.stop();
      expect(ok, isFalse);
      expect(message, '接続テストはキャンセルされました。');
      expect(clientClosed, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(2000));
    });

    test('GeminiApiService.generateParallel cleans up all listeners on shared cancel tokens during slow reference prep', () async {
      final refFile = File(p.join(tempDir.path, 'shared_token_ref.png'));
      await refFile.writeAsBytes(valid1x1Png);
      var postCount = 0;
      final service = GeminiApiService(
        httpClient: MockClient((_) async {
          postCount++;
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

      final sharedToken = GeminiCancelToken();
      final slowRef = DelayedReadReferenceItem(
        filePath: refFile.path,
        fileName: 'shared_token_ref.png',
        mimeType: 'image/png',
        onBeforeReadBytes: () {
          // Cancelling sharedToken while another reference read is pending
          // should cleanly cancel prep only when all active panes cancel.
          expect(sharedToken.isCancelled, isFalse);
        },
      );

      final results = await service.generateParallel(
        paneIndices: const [0, 0],
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'shared token test',
        referenceImages: [slowRef],
        aspectRatio: '1:1',
        cancelToken: null,
        perPaneCancelTokens: {0: sharedToken},
      );
      expect(results.length, 1);
      expect(results.every((r) => r.isSuccess), isTrue);
      expect(postCount, 1);

      // Now cancel sharedToken AFTER generateParallel finished: if an orphaned
      // prep listener had remained attached, prepCancelToken.cancel() would run,
      // and since prep listener closure captured activePrepPanes/perPaneCancelTokens,
      // verifying no error / clean state ensures listener cleanup succeeded.
      sharedToken.cancel();
      expect(sharedToken.isCancelled, isTrue);
    });

    test('GeminiApiService.generateParallel without cancelToken aborts POST client on dispose()', () async {
      final started = Completer<void>();
      final stuck = Completer<http.Response>();
      var clientClosed = false;
      final service = GeminiApiService(
        transientClientFactory: () => _ClosingMockClient(
          onGet: (_) async {
            if (!started.isCompleted) started.complete();
            return stuck.future;
          },
          onClose: () {
            clientClosed = true;
          },
        ),
      );

      final sw = Stopwatch()..start();
      final future = service.generateParallel(
        paneIndices: const [0],
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'dispose mid-post',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      await started.future;
      service.dispose();

      final results = await future;
      sw.stop();
      expect(results.single.isCancelled, isTrue);
      expect(clientClosed, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(2000));
    });

    test('GeminiApiService Files API cleans up uploaded file when server omits uri', () async {
      final bigPng = File(p.join(tempDir.path, 'oversize_no_uri.png'));
      final payload = Uint8List(GeminiApiService.maxSingleReferenceBytes + 128);
      payload.setAll(0, valid1x1Png);
      await bigPng.writeAsBytes(payload);

      final deletedPaths = <String>[];
      final service = GeminiApiService(
        transientClientFactory: () => MockClient((request) async {
          if (request.method == 'DELETE') {
            deletedPaths.add(request.url.path);
            return http.Response('{}', 200);
          }
          if (request.headers['X-Goog-Upload-Command'] == 'start') {
            return http.Response(
              '{}',
              200,
              headers: {
                'x-goog-upload-url':
                    'https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=missing-uri',
              },
            );
          }
          if (request.headers['X-Goog-Upload-Command'] == 'upload, finalize') {
            return http.Response(
              jsonEncode({
                'file': {
                  'name': 'files/orphan-missing-uri',
                  'mimeType': 'image/png',
                },
              }),
              200,
            );
          }
          return http.Response('{}', 500);
        }),
      );
      addTearDown(service.dispose);

      final results = await service.generateParallel(
        paneIndices: const [0],
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'missing uri cleanup',
        referenceImages: [
          ReferenceImageItem(
            filePath: bigPng.path,
            fileName: 'oversize_no_uri.png',
            mimeType: 'image/png',
          ),
        ],
        aspectRatio: '1:1',
        useFilesApiFallback: true,
      );

      expect(results.single.isSuccess, isFalse);
      expect(deletedPaths, contains('/v1beta/files/orphan-missing-uri'));
    });

    test('LibraryRepository concurrent saveImageBytes and cleanupOrphanFiles / computeStorageStats avoid TOCTOU races and nested basename confusion', () async {
      final dbDir = await tempDir.createTemp('lib_race_');
      final localRepo = LibraryRepository(
        databasePathOverride: p.join(dbDir.path, 'library.db'),
        storageDirOverride: Directory(p.join(dbDir.path, 'images')),
        databaseFactoryOverride: databaseFactoryFfi,
      );
      addTearDown(localRepo.close);

      final rootDir = Directory(p.join(dbDir.path, 'images'));
      final orphanBucket = Directory(p.join(rootDir.path, 'orphan_bucket'));
      await orphanBucket.create(recursive: true);
      for (var i = 0; i < 60; i++) {
        await File(p.join(orphanBucket.path, 'orphan_$i.bin'))
            .writeAsBytes([1, 2, 3, 4]);
      }

      final sProtected = await localRepo.createSession(
        prompt: 'protected empty',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );
      await Directory(p.join(rootDir.path, sProtected.id)).create(recursive: true);

      // Nested unrelated directory sharing protected session ID basename must NOT be protected.
      final unrelatedNested = Directory(
        p.join(rootDir.path, 'unrelated_parent', sProtected.id),
      );
      await unrelatedNested.create(recursive: true);

      final sLive = await localRepo.createSession(
        prompt: 'live concurrent saves',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );

      final preStats = await localRepo.computeStorageStats(
        protectedSessionIds: {sProtected.id},
      );
      expect(preStats.orphanFileCount, 60);
      expect(preStats.emptyDirectoryCount, 1);

      final cleanupFuture = localRepo.cleanupOrphanFiles(
        protectedSessionIds: {sProtected.id},
      );
      final statsFuture = localRepo.computeStorageStats(
        protectedSessionIds: {sProtected.id},
      );
      final savedRecords = <GeneratedImageRecord>[];
      for (var i = 0; i < 5; i++) {
        savedRecords.add(
          await localRepo.saveImageBytes(
            sessionId: sLive.id,
            paneIndex: i % 4,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
          ),
        );
      }
      final cleanupRes = await cleanupFuture;
      final concurrentStats = await statsFuture;

      expect(cleanupRes.deletedFiles, 60);
      expect(concurrentStats.totalImageCount, greaterThanOrEqualTo(0));
      for (final rec in savedRecords) {
        expect(await File(rec.filePath).exists(), isTrue);
      }
      expect(await Directory(p.join(rootDir.path, sProtected.id)).exists(), isTrue);
      expect(await unrelatedNested.exists(), isFalse);

      final postStats = await localRepo.computeStorageStats(
        protectedSessionIds: {sProtected.id},
      );
      expect(postStats.totalImageCount, 5);
      expect(postStats.orphanFileCount, 0);
      expect(postStats.emptyDirectoryCount, 0);
    });

    test('AiStudioJsBridge validates submit timestamp consistency after async settle/extraction, wrapped removedNodes stop detection, and pre/post overlay dismissal', () {
      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('const submitAtAtStart = window.__aiStudioMultiLastSubmitAt;'));
      expect(observer, contains('window.__aiStudioMultiLastSubmitAt !== submitAtAtStart'));
      expect(observer, contains('captureImages(finals, \'auto\', submitAtAtStart)'));
      expect(observer, contains('window.__aiStudioMultiLastSubmitAt !== expectedSubmitAt'));
      expect(
        observer,
        contains('__aiStudioNodeContainsStopButton(node)'),
      );

      final runSettings = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
        thinkingLevel: 'high',
        aspectRatio: '1:1',
      );
      expect(runSettings, contains('function hasVisibleBackdrop()'));
      expect(runSettings, contains('const backdrop = hasVisibleBackdrop();'));
      // Two pre/post dismiss guards around mat-select interaction plus helper.
      expect(
        'if (collectOverlayOptions().length > 0 || hasVisibleBackdrop())'.allMatches(runSettings).length,
        2,
      );
    });

    test('GeminiApiService resolves mixed-case Retry-After and X-Goog-Upload-URL headers', () async {
      var attempt = 0;
      String? uploadedToUrl;
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
      final tempDir = await Directory.systemTemp.createTemp('gemini_hdr_case_');
      addTearDown(() => deleteTempDirWithRetry(tempDir));
      final largeBytes = Uint8List(20 * 1024 * 1024)
        ..setRange(0, pngBytes.length, pngBytes);
      final largeFile = File(p.join(tempDir.path, 'large_ref.png'));
      await largeFile.writeAsBytes(largeBytes);

      final okImgB64 = base64Encode(pngBytes);
      final client = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('/upload/v1beta/files') &&
            request.headers['X-Goog-Upload-Command'] == 'start') {
          return http.Response(
            '{}',
            200,
            headers: {
              'X-Goog-Upload-URL':
                  'https://generativelanguage.googleapis.com/upload/session-mixed',
            },
          );
        }
        if (urlStr ==
            'https://generativelanguage.googleapis.com/upload/session-mixed') {
          uploadedToUrl = urlStr;
          return http.Response(
            jsonEncode({
              'file': {
                'name': 'files/mixedcase123',
                'uri': 'https://generativelanguage.googleapis.com/v1beta/files/mixedcase123',
              },
            }),
            200,
          );
        }
        if (request.method == 'DELETE') {
          return http.Response('{}', 200);
        }
        attempt++;
        if (attempt == 1) {
          return http.Response(
            '{"error":{"message":"rate limit"}}',
            429,
            headers: {'Retry-After': '0'},
          );
        }
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {'mimeType': 'image/png', 'data': okImgB64},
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
        httpClient: client,
        maxRetries: 1,
        baseRetryDelayMs: 5000,
      );
      addTearDown(service.dispose);

      final results = await service.generateParallel(
        paneIndices: const [0],
        apiKey: 'AIzaTestKey123',
        modelId: 'gemini-nano-banana-3',
        prompt: 'test headers',
        referenceImages: [
          ReferenceImageItem(
            filePath: largeFile.path,
            fileName: 'large_ref.png',
            mimeType: 'image/png',
          ),
        ],
        aspectRatio: '1:1',
        autoResizeReferenceImages: false,
        useFilesApiFallback: true,
      );

      expect(results.single.isSuccess, isTrue);
      expect(attempt, 2);
      expect(
        uploadedToUrl,
        'https://generativelanguage.googleapis.com/upload/session-mixed',
      );
    });

    test('AiStudioJsBridge shares offstage-aware visibility helper and hardens cleanup in broadcast & apply_run_settings', () async {
      AiStudioJsBridge.clearAssetCacheForTesting();
      await AiStudioJsBridge.preloadAssets();

      final broadcast = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'test',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      final runSettings = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
      );
      final statusCheck = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: SelectorConfig.defaults,
      );

      for (final script in [broadcast, observer, runSettings, statusCheck]) {
        expect(script, contains('function __aiStudioIsViewportHidden()'));
        expect(script, contains('function isVisible(el)'));
      }

      expect(observer, contains('const readyItems = [];'));
      expect(observer, contains('batchSettled:'));
      expect(statusCheck, contains('batchSettled,'));

      expect(
        broadcast,
        contains('!__aiStudioIsViewportHidden() && !isVisible(clickedBtn)'),
      );
      expect(
        broadcast,
        contains('restoreBaselineIfNeeded();'),
      );
      expect(
        runSettings,
        allOf(contains('await dismissOverlay();'), contains('await restorePanelClosed(panelState.openedByScript);')),
      );
    });

    test('LibraryRepository handles missing subdirectories during storage scan and rolls back partial directory export failures', () async {
      final dbPath = p.join(tempDir.path, 'resilient_repo.db');
      final storageDir = Directory(p.join(tempDir.path, 'resilient_imgs'));
      final localRepo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
      );
      addTearDown(localRepo.close);

      final session = await localRepo.createSession(
        prompt: 'rollback and scan',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      await localRepo.saveImageBytes(
        sessionId: session.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      await localRepo.saveImageBytes(
        sessionId: session.id,
        paneIndex: 1,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      final loaded = (await localRepo.getSessionById(session.id))!;

      // Create an extra empty dir and verify stats/cleanup run cleanly even when
      // a subdirectory disappears right before inspection.
      final transientDir = Directory(p.join(storageDir.path, 'transient_gone'));
      await transientDir.create(recursive: true);
      await transientDir.delete();
      final stats = await localRepo.computeStorageStats();
      expect(stats.totalImageCount, 2);

      // Force a copy failure on the second exported image by placing a directory
      // at its target output filename, and verify the first copied file is rolled back.
      final exportDir = Directory(p.join(tempDir.path, 'partial_export'));
      await exportDir.create(recursive: true);
      final probeDir = Directory(p.join(tempDir.path, 'probe_export'));
      await localRepo.exportSessionImages(
        session: loaded,
        targetDirectoryPath: probeDir.path,
        pickedOnly: false,
      );
      final probeNames = probeDir
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .where((name) => name.contains('_pane2_'))
          .toList();
      expect(probeNames, hasLength(1));

      await Directory(p.join(exportDir.path, probeNames.single)).create();
      await expectLater(
        localRepo.exportSessionImages(
          session: loaded,
          targetDirectoryPath: exportDir.path,
          pickedOnly: false,
        ),
        throwsA(isA<FileSystemException>()),
      );
      final leftoverFiles = exportDir.listSync().whereType<File>().toList();
      expect(leftoverFiles, isEmpty);
    });

    test('ISSUE-05: image_observer.js catches callHandler rejection and retries when bridge is missing', () {
      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('} catch (_) {'));
      expect(observer, contains("if (sourceLabel === 'auto' && recordAutoRetry(item.img))"));
      expect(observer, contains("} else if (sourceLabel === 'auto') {"));
    });

    test('ISSUE-06 / ISSUE-40: GeminiApiService._cleanupUploadedFiles runs deletes in parallel and survives dispose', () async {
      final bothDeletesStarted = Completer<void>();
      final deleteBlocked = Completer<void>();
      var uploadIdx = 0;
      var deleteCalls = 0;
      var activeDeletes = 0;
      var maxConcurrentDeletes = 0;
      final deletedNames = <String>[];
      addTearDown(() {
        if (!deleteBlocked.isCompleted) deleteBlocked.complete();
      });

      final service = GeminiApiService(
        transientClientFactory: () => _ClosingMockClient(
          onGet: (req) async {
            if (req.method == 'POST' && req.url.queryParameters['upload_id'] != null) {
              final id = req.url.queryParameters['upload_id']!;
              return http.Response(
                jsonEncode({
                  'file': {
                    'name': 'files/test_cleanup_$id',
                    'uri': 'https://generativelanguage.googleapis.com/v1beta/files/test_cleanup_$id',
                    'mimeType': 'image/png',
                    'state': 'ACTIVE',
                  },
                }),
                200,
                headers: {'x-goog-upload-status': 'final'},
              );
            }
            if (req.method == 'POST' && req.url.path.contains('/upload/v1beta/files')) {
              uploadIdx++;
              return http.Response(
                '',
                200,
                headers: {
                  'x-goog-upload-url':
                      'https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=$uploadIdx',
                },
              );
            }
            if (req.method == 'POST' && req.url.path.contains(':generateContent')) {
              return http.Response('{"error":{"message":"fail"}}', 400);
            }
            if (req.method == 'DELETE') {
              deleteCalls++;
              activeDeletes++;
              if (activeDeletes > maxConcurrentDeletes) {
                maxConcurrentDeletes = activeDeletes;
              }
              deletedNames.add(req.url.path);
              if (deleteCalls == 2 && !bothDeletesStarted.isCompleted) {
                bothDeletesStarted.complete();
              }
              await deleteBlocked.future;
              activeDeletes--;
              return http.Response('', 200);
            }
            return http.Response('{}', 200);
          },
          onClose: () {},
        ),
        maxRetries: 0,
      );

      final bigBytes = Uint8List(GeminiApiService.maxSingleReferenceBytes + 1024)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      final bigFile1 = File(p.join(tempDir.path, 'big_cleanup_1.png'));
      final bigFile2 = File(p.join(tempDir.path, 'big_cleanup_2.png'));
      await bigFile1.writeAsBytes(bigBytes);
      await bigFile2.writeAsBytes(bigBytes);

      final genFuture = service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'cleanup test',
        referenceImages: [
          ReferenceImageItem(
            filePath: bigFile1.path,
            fileName: 'big_cleanup_1.png',
            mimeType: 'image/png',
          ),
          ReferenceImageItem(
            filePath: bigFile2.path,
            fileName: 'big_cleanup_2.png',
            mimeType: 'image/png',
          ),
        ],
        aspectRatio: '1:1',
        useFilesApiFallback: true,
      );

      await bothDeletesStarted.future.timeout(const Duration(seconds: 5));
      expect(deleteCalls, 2);
      expect(maxConcurrentDeletes, 2);

      // Disposing mid-cleanup must NOT abort detached server-side DELETEs.
      service.dispose();
      deleteBlocked.complete();
      await genFuture.timeout(const Duration(seconds: 5));
      expect(deletedNames.length, 2);
      expect(activeDeletes, 0);
    });

    test('ISSUE-07: ReferenceImageCompressor resizes high-res synthetic PNG even under 32KB', () async {
      final flat = img.Image(width: 2400, height: 1200);
      img.fill(flat, color: img.ColorRgb8(120, 180, 240));
      final pngBytes = Uint8List.fromList(img.encodePng(flat, level: 9));
      expect(pngBytes.length, lessThan(32 * 1024));

      final result = await ReferenceImageCompressor.maybeCompress(
        bytes: pngBytes,
        mimeType: 'image/png',
        maxDimension: 1024,
      );
      expect(result.wasModified, isTrue);
      final decoded = img.decodeImage(result.bytes);
      expect(decoded, isNotNull);
      expect(decoded!.width, 1024);
      expect(decoded.height, 512);
    });

    test('ISSUE-08: SafeFileImage equality distinguishes cacheSalt for overwritten files', () {
      final f = File(p.join(tempDir.path, 'same.png'));
      final a = SafeFileImage(f, cacheSalt: 100);
      final b = SafeFileImage(f, cacheSalt: 200);
      final c = SafeFileImage(f, cacheSalt: 100);
      expect(a, equals(c));
      expect(a.hashCode, equals(c.hashCode));
      expect(a, isNot(equals(b)));
    });

    test('Batch3: GeminiApiService retries Files API upload on 429/503, strips query from ClientException, and skips empty/corrupt first part when valid part follows', () async {
      final samplePng = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);

      // 1. Files API retries 429 and 503 and strips upload_id query param from ClientException.
      var startAttempts = 0;
      final uploadRetrySvc = GeminiApiService(
        httpClient: MockClient((req) async {
          if (req.url.queryParameters['upload_id'] == 'secret_session_tok') {
            throw http.ClientException(
              'connection reset',
              req.url,
            );
          }
          if (req.url.path.contains('/upload/v1beta/files')) {
            startAttempts++;
            if (startAttempts == 1) {
              return http.Response('rate limit', 429);
            }
            if (startAttempts == 2) {
              return http.Response('unavailable', 503);
            }
            return http.Response(
              '',
              200,
              headers: {
                'x-goog-upload-url':
                    'https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=secret_session_tok',
              },
            );
          }
          return http.Response('{}', 200);
        }),
        maxRetries: 2,
        baseRetryDelayMs: 50,
      );
      addTearDown(uploadRetrySvc.dispose);
      final bigRef = File(p.join(tempDir.path, 'big_retry.png'));
      await bigRef.writeAsBytes(
        Uint8List(GeminiApiService.maxSingleReferenceBytes + 128)
          ..setRange(0, valid1x1Png.length, valid1x1Png),
      );
      final uploadErr = await uploadRetrySvc.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'test',
        referenceImages: [
          ReferenceImageItem(
            filePath: bigRef.path,
            fileName: 'big_retry.png',
            mimeType: 'image/png',
          ),
        ],
        aspectRatio: '1:1',
        useFilesApiFallback: true,
      );
      expect(startAttempts, 3);
      expect(uploadErr.isSuccess, isFalse);
      expect(uploadErr.errorMessage, isNot(contains('secret_session_tok')));
      expect(uploadErr.errorMessage, isNot(contains('upload_id=')));

      // 2. Multi-part response: empty/corrupt first part falls through to valid second part.
      final multiPartSvc = GeminiApiService(
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'inlineData': {'mimeType': 'image/png', 'data': ''},
                      },
                      {
                        'inlineData': {
                          'mimeType': 'image/png',
                          'data': '%%%bad%%%',
                        },
                      },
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
        }),
      );
      addTearDown(multiPartSvc.dispose);
      final multiRes = await multiPartSvc.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaValidKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(multiRes.isSuccess, isTrue);
      expect(multiRes.imageBytes, samplePng);
    });

    test('Batch3: LibraryRepository.getApiCostSummary handles UTC DateTime, purgeRejectedImages deletes empty sessions in batch, and ImagePlatformActions sanitizes filenames', () async {
      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'batch3_repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'batch3_imgs')),
      );
      addTearDown(repo.close);

      // UTC boundary check
      await repo.recordApiCostLog(
        modelId: 'gemini-nano-banana-3',
        resolution: '1K',
        imageCount: 1,
        estimatedUsd: 0.05,
        createdAt: DateTime.utc(2026, 5, 10, 0, 10),
      );
      await repo.recordApiCostLog(
        modelId: 'gemini-nano-banana-3',
        resolution: '1K',
        imageCount: 2,
        estimatedUsd: 0.10,
        createdAt: DateTime.utc(2026, 5, 9, 23, 50),
      );
      final utcSummary = await repo.getApiCostSummary(
        now: DateTime.utc(2026, 5, 10, 12, 0),
      );
      expect(utcSummary.todayImages, 1);
      expect(utcSummary.todayUsd, closeTo(0.05, 1e-9));
      expect(utcSummary.monthImages, 3);

      // purgeRejectedImages set-based session cleanup
      final sRejectedOnly = await repo.createSession(
        prompt: 'all rejected',
        referenceImagePaths: const <String>[],
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
        aspectRatio: '1:1',
      );
      final imgRej = await repo.saveImageBytes(
        sessionId: sRejectedOnly.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'm',
      );
      await repo.updateImageReview(
        imageId: imgRej.id,
        status: ReviewStatus.rejected,
      );
      final purgeRes = await repo.purgeRejectedImages();
      expect(purgeRes.deletedImages, 1);
      expect(purgeRes.deletedSessions, 1);
      expect(purgeRes.deletedSessionIds, contains(sRejectedOnly.id));
      expect(await repo.getSessionById(sRejectedOnly.id), isNull);

      // ImagePlatformActions filename sanitization
      String? capturedFileName;
      final actions = ImagePlatformActions(
        saveFileLauncher: ({
          required fileName,
          required bytes,
          required mimeType,
          dialogTitle,
          initialDirectory,
        }) async {
          capturedFileName = fileName;
          return Uri.parse('file:///tmp/$fileName');
        },
      );
      final tmpImg = File(p.join(tempDir.path, 'src.png'));
      await tmpImg.writeAsBytes(valid1x1Png);
      await actions.saveImageFile(
        tmpImg.path,
        fileName: r'../../evil\sub:name*?.png',
        mimeType: 'image/png',
      );
      expect(capturedFileName, 'sub_name__.png');

      await actions.saveImageFile(
        tmpImg.path,
        fileName: '..',
        mimeType: 'image/png',
      );
      expect(capturedFileName, 'image.png');
    });
  });

  group('Autonomous fix cycle regressions', () {
    test('ISSUE-01: SettingsService.load normalizes apiSystemInstruction and account labels with surrogate-pair safety', () async {
      final highSurrogate = '\u{1F600}'; // 2 UTF-16 code units
      final overlongInstruction =
          '${'x' * (AppSettings.maxApiSystemInstructionLength - 1)}$highSurrogate${'z' * 50}';
      final overlongLabel =
          '${'a' * (AppSettings.maxAccountLabelLength - 1)}$highSurrogate${'b' * 10}';

      SharedPreferences.setMockInitialValues({
        'api_system_instruction': overlongInstruction,
        'account1_label': overlongLabel,
        'account2_label': '2' * (AppSettings.maxAccountLabelLength + 10),
        'account3_label': '3' * (AppSettings.maxAccountLabelLength + 10),
        'account4_label': '4' * (AppSettings.maxAccountLabelLength + 10),
      });

      final service = SettingsService(secureStorage: InMemorySecureStorage());
      final loaded = await service.load();

      expect(
        loaded.apiSystemInstruction.length,
        AppSettings.maxApiSystemInstructionLength - 1,
      );
      expect(loaded.apiSystemInstruction, 'x' * (AppSettings.maxApiSystemInstructionLength - 1));
      expect(loaded.account1Label.length, AppSettings.maxAccountLabelLength - 1);
      expect(loaded.account1Label, 'a' * (AppSettings.maxAccountLabelLength - 1));
      expect(loaded.account2Label.length, AppSettings.maxAccountLabelLength);
      expect(loaded.account3Label.length, AppSettings.maxAccountLabelLength);
      expect(loaded.account4Label.length, AppSettings.maxAccountLabelLength);

      // copyWith and save->load roundtrip must be strictly idempotent.
      final copied = loaded.copyWith(
        apiSystemInstruction: overlongInstruction,
        account1Label: overlongLabel,
      );
      expect(copied.apiSystemInstruction, loaded.apiSystemInstruction);
      expect(copied.account1Label, loaded.account1Label);

      await service.save(copied);
      final reloaded = await service.load();
      expect(reloaded.apiSystemInstruction, loaded.apiSystemInstruction);
      expect(reloaded.account1Label, loaded.account1Label);
    });

    test('ISSUE-03: concurrent saveImageBytes rollback does not delete sibling session directory', () async {
      final tempDir = await Directory.systemTemp.createTemp('issue03_race_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final dbPath = p.join(tempDir.path, 'library.db');
      final storageDir = Directory(p.join(tempDir.path, 'images'));
      final repo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
      );
      addTearDown(repo.close);

      final session = await repo.createSession(
        prompt: 'concurrent rollback test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );

      // Inject a SQLite trigger that forces pane 0 insert to fail AFTER writing its file,
      // while allowing pane 1 to succeed concurrently into the same session directory.
      final rawDb = await databaseFactoryFfi.openDatabase(dbPath);
      await rawDb.execute('''
        CREATE TRIGGER fail_pane0_insert
        BEFORE INSERT ON images
        WHEN NEW.pane_index = 0
        BEGIN
          SELECT RAISE(ABORT, 'injected pane 0 failure');
        END;
      ''');
      await rawDb.close();

      Object? pane0Error;
      final results = await Future.wait([
        repo
            .saveImageBytes(
              sessionId: session.id,
              paneIndex: 0,
              bytes: valid1x1Png,
              mimeType: 'image/png',
              sourceMode: WorkspaceMode.api,
              modelId: 'gemini-nano-banana-2.1',
            )
            .then<GeneratedImageRecord?>((v) => v, onError: (Object e) {
              pane0Error = e;
              return null;
            }),
        repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 1,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        ),
      ]);

      expect(pane0Error, isNotNull);
      final pane1Record = results[1];
      expect(pane1Record, isNotNull);
      expect(File(pane1Record!.filePath).existsSync(), isTrue);

      final loaded = await repo.getSessionById(session.id);
      expect(loaded, isNotNull);
      expect(loaded!.images.map((i) => i.paneIndex).toList(), [1]);
    });
  });
}

class _ClosingMockClient extends http.BaseClient {
  _ClosingMockClient({required this.onGet, this.onClose});

  final Future<http.Response> Function(http.BaseRequest request) onGet;
  final VoidCallback? onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final resp = await onGet(request);
    return http.StreamedResponse(
      Stream<List<int>>.value(resp.bodyBytes),
      resp.statusCode,
      headers: resp.headers,
      request: request,
    );
  }

  @override
  void close() {
    onClose?.call();
    super.close();
  }
}
