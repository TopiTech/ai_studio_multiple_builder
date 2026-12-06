import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
}
