import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/screens/home_screen.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/api_pane_grid.dart';
import 'package:ai_studio_multiple_builder/widgets/synchronized_compare_view.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _FakePlatformWebViewEnvironment extends PlatformWebViewEnvironment {
  _FakePlatformWebViewEnvironment(this._id)
    : super.implementation(const PlatformWebViewEnvironmentCreationParams());

  final String _id;

  @override
  String get id => _id;

  @override
  Future<void> dispose() async {}
}

void main() {
  group('SelectorConfig JSON', () {
    test('serializes and parses default selectors', () {
      final jsonText = SelectorConfig.defaults.toPrettyJson();
      final parsed = SelectorConfig.tryParseJson(jsonText);
      expect(parsed.promptInputSelectors, isNotEmpty);
      expect(parsed.submitButtonSelectors, isNotEmpty);
      expect(parsed.minImageDimension, SelectorConfig.defaults.minImageDimension);
    });

    test('throws FormatException on invalid JSON', () {
      expect(
        () => SelectorConfig.tryParseJson('not-json'),
        throwsFormatException,
      );
    });
  });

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
    });

    test('builds MutationObserver image capture script', () {
      final script = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 2,
        selectors: SelectorConfig.defaults,
      );
      expect(script, contains('MutationObserver'));
      expect(script, contains('onImageCaptured'));
      expect(script, contains('"paneIndex":2'));
    });
  });

  group('GeminiApiService', () {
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
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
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
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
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
          platform: _FakePlatformWebViewEnvironment('env0'),
        );
        final fakeEnv1 = WebViewEnvironment.fromPlatform(
          platform: _FakePlatformWebViewEnvironment('env1'),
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
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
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
        throwsA(anything),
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

      final imageB64 = base64Encode(Uint8List.fromList(List.filled(2048, 11)));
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
                  onInspectLatestSession: () {},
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

      // 1. WebView broadcast without any captured image creates 0 sessions.
      await controller.broadcastPromptAndImages(prompt: '応答テスト');
      expect(controller.sessions, isEmpty);
      expect(controller.latestSession, isNull);
      expect(await repo.listSessions(), isEmpty);

      // 2. When a WebView image IS later captured, the session is lazily created with the prompt.
      final imageB64 = base64Encode(Uint8List.fromList(List.filled(2048, 22)));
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
}
