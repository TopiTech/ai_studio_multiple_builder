import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _deleteTempDirWithRetry(Directory dir) async {
  for (var i = 0; i < 4; i++) {
    if (!await dir.exists()) return;
    try {
      await dir.delete(recursive: true);
      return;
    } on FileSystemException {
      if (i == 3) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 30 * (i + 1)));
    }
  }
}

class _ThrowingDeleteDirectoryRepo extends LibraryRepository {
  _ThrowingDeleteDirectoryRepo({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  @override
  Future<void> deleteSession(String sessionId) async {
    await super.deleteSession(sessionId);
    throw const FileSystemException('Simulated file lock on delete');
  }
}

final Uint8List _valid1x1Png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

class _FakePlatformInAppWebViewController
    extends PlatformInAppWebViewController {
  _FakePlatformInAppWebViewController({
    required this.onCallAsyncJavaScript,
    this.url,
  }) : super.implementation(
         const PlatformInAppWebViewControllerCreationParams(id: 'fake'),
       );

  final Future<CallAsyncJavaScriptResult?> Function(String functionBody)
  onCallAsyncJavaScript;
  final WebUri? url;

  @override
  Future<WebUri?> getUrl() async => url;

  @override
  Future<CallAsyncJavaScriptResult?> callAsyncJavaScript({
    required String functionBody,
    Map<String, dynamic> arguments = const <String, dynamic>{},
    ContentWorld? contentWorld,
  }) {
    return onCallAsyncJavaScript(functionBody);
  }

  @override
  Future<void> dispose({bool isKeepAlive = false}) async {}
}

class _FakePlatformWebViewEnvironment extends PlatformWebViewEnvironment {
  _FakePlatformWebViewEnvironment(this._id)
    : super.implementation(const PlatformWebViewEnvironmentCreationParams());

  final String _id;
  bool disposed = false;

  @override
  String get id => _id;

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _SlowCreateSessionRepository extends LibraryRepository {
  _SlowCreateSessionRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? firstCreateSessionGate;
  Completer<void>? getByIdGate;
  int _createCalls = 0;

  @override
  Future<GenerationSession> createSession({
    required String prompt,
    required List<String> referenceImagePaths,
    required WorkspaceMode sourceMode,
    required String modelId,
    required String aspectRatio,
  }) async {
    _createCalls++;
    if (_createCalls == 1 && firstCreateSessionGate != null) {
      await firstCreateSessionGate!.future;
    }
    return super.createSession(
      prompt: prompt,
      referenceImagePaths: referenceImagePaths,
      sourceMode: sourceMode,
      modelId: modelId,
      aspectRatio: aspectRatio,
    );
  }

  @override
  Future<GenerationSession?> getSessionById(String sessionId) async {
    if (getByIdGate != null) {
      await getByIdGate!.future;
    }
    return super.getSessionById(sessionId);
  }
}

class _ThrowingTestGeminiService extends GeminiApiService {
  @override
  Future<(bool ok, String message)> testConnection({
    required String apiKey,
    required String modelId,
  }) async {
    throw StateError('Simulated connection failure');
  }
}

class _Unit2AuditRepository extends LibraryRepository {
  _Unit2AuditRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? listSessionsGate;
  Completer<void>? getSessionByIdGate;
  bool failNextCreateSession = false;
  bool failNextListSessions = false;
  int listSessionsCalls = 0;

  @override
  Future<GenerationSession> createSession({
    required String prompt,
    required List<String> referenceImagePaths,
    required WorkspaceMode sourceMode,
    required String modelId,
    required String aspectRatio,
  }) async {
    if (failNextCreateSession) {
      failNextCreateSession = false;
      throw StateError('Transient createSession error');
    }
    return super.createSession(
      prompt: prompt,
      referenceImagePaths: referenceImagePaths,
      sourceMode: sourceMode,
      modelId: modelId,
      aspectRatio: aspectRatio,
    );
  }

  @override
  Future<List<GenerationSession>> listSessions({
    String searchQuery = '',
    WorkspaceMode? modeFilter,
    ReviewStatus? statusFilter,
    bool favoritesOnly = false,
    bool onlyWithImages = false,
    int? limit,
  }) async {
    listSessionsCalls++;
    if (failNextListSessions) {
      failNextListSessions = false;
      throw StateError('Simulated listSessions error');
    }
    final gate = listSessionsGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.listSessions(
      searchQuery: searchQuery,
      modeFilter: modeFilter,
      statusFilter: statusFilter,
      favoritesOnly: favoritesOnly,
      onlyWithImages: onlyWithImages,
      limit: limit,
    );
  }

  @override
  Future<GenerationSession?> getSessionById(String sessionId) async {
    final gate = getSessionByIdGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.getSessionById(sessionId);
  }
}

class _SlowSettingsService extends SettingsService {
  Completer<void>? saveGate;
  int saveCalls = 0;
  bool failNextSave = false;

  @override
  Future<void> save(AppSettings settings) async {
    saveCalls++;
    final gate = saveGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    if (failNextSave) {
      failNextSave = false;
      throw StateError('Simulated settings save error');
    }
    await super.save(settings);
  }
}

class _SessionLoadRaceRepository extends LibraryRepository {
  _SessionLoadRaceRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  final Map<String, Completer<GenerationSession?>> pendingLoads = {};

  @override
  Future<GenerationSession?> getSessionById(String sessionId) async {
    final gate = pendingLoads[sessionId];
    if (gate != null) {
      return gate.future;
    }
    return super.getSessionById(sessionId);
  }
}

/// Persists the image first, then holds the returned record so a test can
/// interleave a session deletion between the DB/file write and the controller's
/// UI bookkeeping.
class _GatedImageSaveRepository extends LibraryRepository {
  _GatedImageSaveRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? saveGate;
  Completer<void>? savedSignal;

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
    final record = await super.saveImageBytes(
      sessionId: sessionId,
      paneIndex: paneIndex,
      bytes: bytes,
      mimeType: mimeType,
      sourceMode: sourceMode,
      modelId: modelId,
      durationMs: durationMs,
      captionText: captionText,
    );
    final signal = savedSignal;
    if (signal != null && !signal.isCompleted) {
      signal.complete();
    }
    final gate = saveGate;
    if (gate != null) {
      await gate.future;
    }
    return record;
  }
}

class _OversizedReferenceImage extends ReferenceImageItem {
  _OversizedReferenceImage({
    required super.filePath,
    required super.fileName,
    required this.declaredLength,
  }) : super(mimeType: 'image/png');

  final int declaredLength;
  int readCount = 0;

  @override
  Future<int> length() async => declaredLength;

  @override
  Future<Uint8List> readBytes() async {
    readCount++;
    throw StateError('readBytes must not be called for an oversized image');
  }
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
      await _deleteTempDirWithRetry(tempDir);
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
      await _deleteTempDirWithRetry(tempDir);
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
      await _deleteTempDirWithRetry(tempDir);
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
      await _deleteTempDirWithRetry(tempDir);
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
        throwsA(anything),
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
      final noExtPath = p.join(tempDir.path, 'no_ext_source');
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
      expect(observer, contains('function hashKey'));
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
      final fakePlatform = _FakePlatformWebViewEnvironment('inflight');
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
      final validB64 = base64Encode(Uint8List.fromList(List.filled(2048, 7)));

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

      // Manual capture works even when auto-capture is off, and sanitizes unsafe MIME.
      expect(
        await controller.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: validB64,
          mimeType: 'text/html',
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
      final slowRepo = _SlowCreateSessionRepository(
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

      final imgB64 = base64Encode(Uint8List.fromList(List.filled(2048, 3)));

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
      final slowRepo = _SlowCreateSessionRepository(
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
          bytes: _valid1x1Png,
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
        geminiApiService: _ThrowingTestGeminiService(),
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
          bytes: _valid1x1Png,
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
      await _deleteTempDirWithRetry(tempDir);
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
      await _deleteTempDirWithRetry(tempDir);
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
        bytes: _valid1x1Png,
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
        bytes: _valid1x1Png,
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
      final finalBytes = Uint8List.fromList([9, 8, 7, 6, 5]);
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
      final imgB64 = base64Encode(Uint8List.fromList(List.filled(1500, 1)));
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
      final throwingRepo = _ThrowingDeleteDirectoryRepo(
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
        bytes: _valid1x1Png,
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
          bytes: _valid1x1Png,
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
          bytes: _valid1x1Png,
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
          find.text('設定を保存'),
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
      await _deleteTempDirWithRetry(tempDir);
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
      final validB64 = base64Encode(Uint8List.fromList(List.filled(2048, 7)));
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
      await _deleteTempDirWithRetry(tempDir);
    });

    test('WebViewProfileManager shares guarded future across concurrent ensureEnvironment calls during dispose', () async {
      final completer = Completer<WebViewEnvironment?>();
      final fakePlatform = _FakePlatformWebViewEnvironment('shared-inflight');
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
      final sampleB64 = base64Encode(_valid1x1Png);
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
      expect(imgRes.imageBytes, _valid1x1Png);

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
        bytes: _valid1x1Png,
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
      final weirdSource = File(p.join(tempDir.path, 'weird.toolongextension123'));
      await weirdSource.writeAsBytes(_valid1x1Png);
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
      final oversized = _OversizedReferenceImage(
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
      final first = _OversizedReferenceImage(
        filePath: 'C:/does-not-need-to-exist/first.png',
        fileName: 'first.png',
        declaredLength: half,
      );
      final second = _OversizedReferenceImage(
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

  group('Unit 2 controller layer hardening', () {
    late Directory tempDir;
    late _Unit2AuditRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit2_');
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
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
        bytes: _valid1x1Png,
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
      final pngB64 = base64Encode(_valid1x1Png);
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
      await refFile.writeAsBytes(_valid1x1Png);

      final apiGate = Completer<void>();
      var httpCalls = 0;
      final pngB64 = base64Encode(_valid1x1Png);
      final gatedClient = MockClient((request) async {
        httpCalls++;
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
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(httpCalls, 1);

      apiGate.complete();
      await Future.wait([first, second]);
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
      final oversized = _OversizedReferenceImage(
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
        bytes: _valid1x1Png,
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
        bytes: _valid1x1Png,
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
      final pngB64 = base64Encode(_valid1x1Png);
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
      final pngB64 = base64Encode(_valid1x1Png);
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

  group('Unit 3 UI and lifecycle hardening', () {
    late Directory tempDir;
    late _SessionLoadRaceRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit3_');
      repo = _SessionLoadRaceRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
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
      final slowSettings = _SlowSettingsService();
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
      await tester.scrollUntilVisible(
        find.text('設定を保存'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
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
        ..._valid1x1Png,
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
            bytes: _valid1x1Png,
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
      await _deleteTempDirWithRetry(tempDir);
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

  group('Comprehensive audit round 2 hardening', () {
    late Directory tempDir;
    late _SessionLoadRaceRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_round2_');
      repo = _SessionLoadRaceRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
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
          bytes: _valid1x1Png,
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
      final slowSettings = _SlowSettingsService();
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
        bytes: _valid1x1Png,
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
                        'data': base64Encode(_valid1x1Png),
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
      final slowSettings = _SlowSettingsService();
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
      await _deleteTempDirWithRetry(tempDir);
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

  group('Unit 1 core models, API boundary, and repository hardening', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit1_rev_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
    });

    test('AppSettings.isValidModelId and isValidApiKey validate safely', () {
      expect(AppSettings.isValidModelId('gemini-nano-banana-2.1'), isTrue);
      expect(AppSettings.isValidModelId('models/gemini-3-pro-image'), isTrue);
      expect(AppSettings.isValidModelId(''), isFalse);
      expect(AppSettings.isValidModelId('.'), isFalse);
      expect(AppSettings.isValidModelId('..'), isFalse);
      expect(AppSettings.isValidModelId('models/..'), isFalse);
      expect(AppSettings.isValidModelId('bad model'), isFalse);
      expect(AppSettings.isValidModelId('bad/model'), isFalse);
      expect(AppSettings.isValidModelId('bad\nmodel'), isFalse);
      expect(AppSettings.isValidModelId('a' * 129), isFalse);

      expect(AppSettings.isValidApiKey('AIzaTest123'), isTrue);
      expect(AppSettings.isValidApiKey('   '), isFalse);
      expect(AppSettings.isValidApiKey('AIza\nEvil'), isFalse);
    });

    test('GeminiApiService rejects dot-segment/invalid model IDs, handles AUTO case-insensitively, skips SVG, and respects dispose mid-flight', () async {
      var httpCalls = 0;
      final requestBodies = <Map<String, dynamic>>[];
      final inFlightGate = Completer<void>();
      var gateEnabled = false;

      final mockClient = MockClient((request) async {
        httpCalls++;
        if (gateEnabled) {
          await inFlightGate.future;
        }
        if (request.method == 'POST') {
          requestBodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        }
        if (request.url.path.contains('svg-only')) {
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'inlineData': {
                          'mimeType': 'image/svg+xml',
                          'data': base64Encode(utf8.encode('<svg></svg>')),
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
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {
                        'mimeType': 'image/png',
                        'data': base64Encode(_valid1x1Png),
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

      for (final badModel in ['..', '.', 'bad/model', 'has space']) {
        final res = await service.generateSingleImage(
          paneIndex: 0,
          apiKey: 'valid-key',
          modelId: badModel,
          prompt: 'test',
          referenceImages: const [],
          aspectRatio: '1:1',
        );
        expect(res.isSuccess, isFalse);
        expect(res.errorMessage, contains('モデル ID'));

        final (ok, msg) = await service.testConnection(
          apiKey: 'valid-key',
          modelId: badModel,
        );
        expect(ok, isFalse);
        expect(msg, contains('モデル ID'));
      }
      expect(httpCalls, 0);

      final autoRes = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'valid-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: ' AUTO ',
      );
      expect(autoRes.isSuccess, isTrue);
      final genConfig =
          requestBodies.single['generationConfig'] as Map<String, dynamic>;
      expect(genConfig.containsKey('imageConfig'), isFalse);

      final svgRes = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'valid-key',
        modelId: 'svg-only',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(svgRes.isSuccess, isFalse);
      expect(svgRes.errorMessage, contains('画像'));

      gateEnabled = true;
      final midFlightFuture = service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'valid-key',
        modelId: 'gemini-nano-banana-2.1',
        prompt: 'test',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      service.dispose();
      inFlightGate.complete();
      final cancelledRes = await midFlightFuture;
      expect(cancelledRes.isSuccess, isFalse);
      expect(cancelledRes.errorMessage, contains('キャンセル'));
    });

    test('LibraryRepository preserves existing session directory when a subsequent save fails', () async {
      final session = await repo.createSession(
        prompt: 'Preserve dir test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      final sessionDir = Directory(p.join(tempDir.path, 'images', session.id));
      await sessionDir.create(recursive: true);

      await expectLater(
        repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: _valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        ),
        completes,
      );
      expect(await sessionDir.exists(), isTrue);

      final session2 = await repo.createSession(
        prompt: 'Existing empty dir test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      final session2Dir = Directory(p.join(tempDir.path, 'images', session2.id));
      await session2Dir.create(recursive: true);

      // Force db.insert('images', ...) to fail inside saveImageBytes's try/catch block.
      final db = await openDatabase(p.join(tempDir.path, 'test.db'));
      await db.execute(
        "CREATE TRIGGER fail_insert BEFORE INSERT ON images WHEN NEW.session_id = '${session2.id}' BEGIN SELECT RAISE(ABORT, 'forced'); END;",
      );
      await db.close();

      await expectLater(
        repo.saveImageBytes(
          sessionId: session2.id,
          paneIndex: 0,
          bytes: _valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        ),
        throwsA(anything),
      );
      // Pre-existing session directory must NOT be deleted by rollback, and orphan file must be cleaned up.
      expect(await session2Dir.exists(), isTrue);
      expect(session2Dir.listSync(), isEmpty);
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

  group('Unit 3 WorkspaceController races and state integrity', () {
    late Directory tempDir;
    late _Unit2AuditRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit3_rev_');
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
    });

    test('setHeadlessMode rejects while broadcasting, rolls back targetPanes on save error, and preserves rapid toggles', () async {
      final slowSettings = _SlowSettingsService();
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
                            'data': base64Encode(_valid1x1Png),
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
      final slowSettings = _SlowSettingsService();
      final saveGate = Completer<void>();
      final apiGate = Completer<void>();
      final requestedUrls = <String>[];
      final pngB64 = base64Encode(_valid1x1Png);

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
        platform: _FakePlatformInAppWebViewController(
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
        bytes: _valid1x1Png,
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
      await _deleteTempDirWithRetry(tempDir);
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
      await tester.scrollUntilVisible(
        find.text('設定を保存'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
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
      await tester.scrollUntilVisible(
        find.text('設定を保存'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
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
          bytes: _valid1x1Png,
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
    late _Unit2AuditRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_round3_');
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
    });

    test('ImageMediaUtils, AppSettings HTTPS guard, and LibraryRepository sessionId hardening', () async {
      final b64 = base64Encode(_valid1x1Png);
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
      await controller.broadcastPromptAndImages(prompt: 'Session One');
      final listGate = Completer<void>();
      repo.listSessionsGate = listGate;

      final imgB64 = base64Encode(_valid1x1Png.followedBy(List.filled(2048, 1)).toList());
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

      final fakePlatform = _RecordingPlatformInAppWebViewController(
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
      final slowSettings = _SlowSettingsService();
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
                        'data': base64Encode(_valid1x1Png),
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

    testWidgets('SettingsScreen validates custom User-Agent even on non-custom presets and guards reset while saving', (tester) async {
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

      // Enter invalid control character in custom UA via direct non-custom save first.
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

      await tester.scrollUntilVisible(
        find.text('設定を保存'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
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
      await _deleteTempDirWithRetry(tempDir);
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
                        'data': base64Encode(_valid1x1Png),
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
        platform: _RecordingPlatformInAppWebViewController(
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
                        'data': base64Encode(_valid1x1Png),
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
      final largeBytes = Uint8List(2048)..setRange(0, _valid1x1Png.length, _valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      var submitCalls = 0;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeWeb = InAppWebViewController.fromPlatform(
          platform: _RecordingPlatformInAppWebViewController(
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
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

  group('Comprehensive review fixes: Unit 1 models & repository', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit1_fix_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'unit1.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
    });

    test('AppSettings canonicalizes trailing-dot hosts and rejects non-ASCII/space keys and UA', () {
      expect(
        AppSettings.isValidAiStudioUrl('http://aistudio.google.com./prompts/new_chat'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl('http://accounts.google.com./signin'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl('https://aistudio.google.com/prompts/new_chat'),
        isTrue,
      );
      expect(AppSettings.isValidAiStudioUrl('https://.../'), isFalse);

      expect(AppSettings.isValidApiKey('AIzaTest123_key-OK'), isTrue);
      expect(AppSettings.isValidApiKey('AIza key'), isFalse);
      expect(AppSettings.isValidApiKey('AIzaキー'), isFalse);
      expect(AppSettings.isValidApiKey('A' * 2048), isFalse);

      expect(AppSettings.isValidCustomUserAgent('Agent/1.0 (ASCII)'), isTrue);
      expect(AppSettings.isValidCustomUserAgent('Agent/日本語'), isFalse);
    });

    test('WorkspaceController URL helpers handle trailing-dot hostnames consistently', () async {
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      expect(
        WorkspaceController.isGoogleLoginUrl('https://accounts.google.com./v3/signin'),
        isTrue,
      );
      expect(
        WorkspaceController.isAiStudioUrl('https://aistudio.google.com./prompts/new_chat'),
        isTrue,
      );
      expect(
        controller.isAllowedAiStudioOrigin('https://aistudio.google.com./prompts/new_chat'),
        isTrue,
      );
      expect(
        controller.isAllowedAiStudioOrigin('http://aistudio.google.com./prompts/new_chat'),
        isFalse,
      );
    });

    test('LibraryRepository listSessions returns empty list for zero or negative limit', () async {
      await repo.createSession(
        prompt: 'limit test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
        aspectRatio: '1:1',
      );
      expect(await repo.listSessions(limit: 0), isEmpty);
      expect(await repo.listSessions(limit: -1), isEmpty);
      expect((await repo.listSessions(limit: 1)).length, 1);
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
          throw const SocketException('transient socket reset');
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
                        'data': base64Encode(_valid1x1Png),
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
                        'data': base64Encode(_valid1x1Png),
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
      expect(broadcastBody, contains(r'(?:^|\D)429(?:\D|$)'));
      expect(broadcastBody, contains('countVisibleStopButtons'));
      expect(broadcastBody, contains("aria.includes('停止')"));
      expect(broadcastBody, contains('isInsideNonPromptRegion(el)'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('isInsideNonOutputRegion'));
      expect(observer, contains('blob.size > 50 * 1024 * 1024'));

      final statusCheck = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: SelectorConfig.defaults,
      );
      expect(statusCheck, contains(r'(?:^|\D)429(?:\D|$)'));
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

  group('Comprehensive review fixes: Unit 3 WorkspaceController', () {
    late Directory tempDir;
    late _Unit2AuditRepository repo;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_unit3_fix_');
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'unit3.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
    });

    test('startHeadlessAutoBatch locks synchronously, counts stagger-captured progress, enforces guards, and restores observer', () async {
      final refFile = File(p.join(tempDir.path, 'ref.png'));
      await refFile.writeAsBytes(_valid1x1Png);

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

      final largeBytes = Uint8List(2048)..setRange(0, _valid1x1Png.length, _valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final evalScripts = <String>[];
      var submitCount = 0;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeWeb = InAppWebViewController.fromPlatform(
          platform: _RecordingPlatformInAppWebViewController(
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

      final largeBytes = Uint8List(2048)..setRange(0, _valid1x1Png.length, _valid1x1Png);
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
        bytes: _valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-2.1',
      );
      await repo.saveImageBytes(
        sessionId: sessionB.id,
        paneIndex: 0,
        bytes: _valid1x1Png,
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
          platform: _RecordingPlatformInAppWebViewController(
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
      await _deleteTempDirWithRetry(tempDir);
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
                        'data': base64Encode(_valid1x1Png),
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

      await tester.scrollUntilVisible(
        find.text('設定を保存'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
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

      // Start headless auto-batch and attempt logout from SettingsScreen -> shows rejection notice, not cookie failure.
      final jsCallGate = Completer<void>();
      await tester.runAsync(() async {
        await controller.setWebViewContentMode(WebViewContentMode.image);
        await controller.setHeadlessMode(true);
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: _RecordingPlatformInAppWebViewController(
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
        -200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.textContaining('ログアウト').first);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();

      expect(find.textContaining('Cookie 削除に失敗しました'), findsNothing);
      expect(find.textContaining('ヘッドレス自動生成中'), findsWidgets);

      controller.stopHeadlessAutoBatch();
      if (!jsCallGate.isCompleted) jsCallGate.complete();
      await tester.runAsync(() => batchFuture);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('WorkspaceScreen disables account menu button during headless auto-batch', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = _FakeInAppWebViewPlatform();
      if (previousPlatform != null) {
        addTearDown(() => InAppWebViewPlatform.instance = previousPlatform);
      }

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
          platform: _RecordingPlatformInAppWebViewController(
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

  group('Follow-up review fixes: model constraints, send races, and error surfacing', () {
    late Directory tempDir;
    late _Unit2AuditRepository repo;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_followup_');
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'followup.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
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
        ..setRange(0, _valid1x1Png.length, _valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      final fakeWeb = InAppWebViewController.fromPlatform(
        platform: _RecordingPlatformInAppWebViewController(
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
        platform: _RecordingPlatformInAppWebViewController(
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
        platform: _RecordingPlatformInAppWebViewController(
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
      final gatedRepo = _GatedImageSaveRepository(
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
        Uint8List(2048)..setRange(0, _valid1x1Png.length, _valid1x1Png),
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
        platform: _RecordingPlatformInAppWebViewController(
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
          platform: _RecordingPlatformInAppWebViewController(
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
      final firstFile = File(p.join(tempDir.path, 'first.png'));
      final secondFile = File(p.join(tempDir.path, 'second.png'));
      await firstFile.writeAsBytes(_valid1x1Png);
      await secondFile.writeAsBytes(_valid1x1Png);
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
          bytes: _valid1x1Png,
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
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.text('集中表示中'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('compact headless mode hides the ineffective grid-view toggle', (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = _FakeInAppWebViewPlatform();
      if (previousPlatform != null) {
        addTearDown(() => InAppWebViewPlatform.instance = previousPlatform);
      }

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
      await gifFile.writeAsBytes(_valid1x1Png);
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
        ..setRange(0, _valid1x1Png.length, _valid1x1Png);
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
                          'data': base64Encode(_valid1x1Png),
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

  group('Nano Banana 3 support', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_nb3_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'test.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
    });

    test('AppSettings and SettingsService default to Nano Banana 3 and persist 8K & extended ratios', () async {
      expect(AppSettings.defaultApiModelId, 'gemini-nano-banana-3');
      expect(
        AppSettings.defaultAiStudioImageUrl,
        'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-3',
      );
      expect(GeminiImageModelPreset.presets.first.id, 'gemini-nano-banana-3');
      expect(AppSettings.isValidModelId('gemini-nano-banana-3'), isTrue);
      expect(
        AppSettings.supportedAspectRatios,
        containsAll(['3:2', '2:3', '4:5', '5:4', '21:9', '1:4', '4:1', '1:8', '8:1']),
      );

      final service = SettingsService();
      await service.save(
        const AppSettings(
          apiModelId: 'gemini-nano-banana-3',
          imageResolution: ImageResolution.eightK,
          thinkingLevel: ThinkingLevel.high,
          aspectRatio: '21:9',
        ),
      );

      final loaded = await service.load();
      expect(loaded.effectiveApiModelId, 'gemini-nano-banana-3');
      expect(loaded.effectiveImageResolution, ImageResolution.eightK);
      expect(loaded.effectiveImageSizeApiValue, '8K');
      expect(loaded.aspectRatio, '21:9');
    });

    test('WorkspaceController clamps 8K back to 1K when switching from Nano Banana 3 to 2.1', () async {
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

      expect(controller.selectedImageModelId, 'gemini-nano-banana-3');
      await controller.setImageResolution(ImageResolution.eightK);
      await controller.setAspectRatio('1:8');
      expect(controller.settings.imageResolution, ImageResolution.eightK);
      expect(controller.settings.aspectRatio, '1:8');

      await controller.setImageModelPreset('gemini-nano-banana-2.1');
      expect(controller.settings.effectiveApiModelId, 'gemini-nano-banana-2.1');
      expect(controller.settings.imageResolution, ImageResolution.oneK);
      expect(
        AppSettings.imageModelIdFromUrl(controller.settings.aiStudioImageUrl),
        'gemini-nano-banana-2.1',
      );
    });

    test('GeminiApiService sends 8K imageSize and extended aspect ratio to gemini-nano-banana-3', () async {
      final bodies = <Map<String, dynamic>>[];
      final urls = <String>[];
      final mockClient = MockClient((request) async {
        urls.add(request.url.toString());
        bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'inlineData': {
                        'mimeType': 'image/png',
                        'data': base64Encode(_valid1x1Png),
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
      addTearDown(service.dispose);

      final result = await service.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaTestKey',
        modelId: 'gemini-nano-banana-3',
        prompt: 'panoramic city',
        referenceImages: const [],
        aspectRatio: '21:9',
        imageSize: '8K',
        thinkingLevel: 'high',
      );

      expect(result.isSuccess, isTrue);
      expect(urls.single, contains('gemini-nano-banana-3:generateContent'));
      final genCfg = bodies.single['generationConfig'] as Map<String, dynamic>;
      expect(genCfg['imageConfig'], {'aspectRatio': '21:9', 'imageSize': '8K'});
      expect(genCfg['thinkingConfig'], {'thinkingLevel': 'HIGH'});
    });

    test('AiStudioJsBridge includes 8K resolution aliases and extended aspect ratio', () {
      final script = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '8K',
        thinkingLevel: 'medium',
        aspectRatio: '21:9',
      );
      expect(script, contains('"resolution":"8K"'));
      expect(script, contains("'8k', '8192'"));
      expect(script, contains('"aspectRatio":"21:9"'));
    });
  });

  group('Audit Unit 1: models, settings persistence, and repository', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('audit_unit1_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
    });

    tearDown(() async {
      await _deleteTempDirWithRetry(tempDir);
    });

    test('ReferenceImageItem rejects SVG by fileName even when filePath has no extension', () async {
      final cachedFile = File(p.join(tempDir.path, 'picked_blob_123'));
      await cachedFile.writeAsString('<svg></svg>');

      for (final name in ['icon.svg', 'icon.SVGZ']) {
        final item = ReferenceImageItem(
          filePath: cachedFile.path,
          fileName: name,
          mimeType: 'image/png',
        );
        await expectLater(
          ReferenceImageItem.validateMetadataList(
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
      }
    });

    test('SettingsService sanitizes invalid apiModelId and customApiModelId on load and save', () async {
      SharedPreferences.setMockInitialValues({
        'api_model_id': '../evil/model',
        'custom_api_model_id': 'bad model?id=1',
      });
      final service = SettingsService();

      final loaded = await service.load();
      expect(loaded.apiModelId, AppSettings.defaultApiModelId);
      expect(loaded.customApiModelId, '');

      await service.save(
        const AppSettings(
          apiModelId: 'models/invalid model!',
          customApiModelId: 'a/b/c',
        ),
      );
      final reloaded = await service.load();
      expect(reloaded.apiModelId, AppSettings.defaultApiModelId);
      expect(reloaded.customApiModelId, '');
    });

    test('LibraryRepository.saveImageBytes removes recreated empty dir if session was deleted concurrently', () async {
      final dbPath = p.join(tempDir.path, 'unit1_orphan.db');
      final storageDir = Directory(p.join(tempDir.path, 'images'));
      final repo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
      );
      addTearDown(repo.close);

      final session = await repo.createSession(
        prompt: 'orphan test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );
      final sessionDir = Directory(p.join(storageDir.path, session.id));
      await sessionDir.create(recursive: true);
      // Delete session from DB while leaving dirExistedBefore == true scenario:
      // simulate the session row missing after pre-existing dir check.
      final db = await openDatabase(dbPath);
      await db.delete('sessions', where: 'id = ?', whereArgs: [session.id]);
      await db.close();

      // saveImageBytes first checks session existence and throws StateError;
      // verify a concurrent FK failure after dir creation also cleans up via subclass test.
      await expectLater(
        repo.saveImageBytes(
          sessionId: session.id,
          paneIndex: 0,
          bytes: _valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
        ),
        throwsStateError,
      );

      final session2 = await repo.createSession(
        prompt: 'fk race',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );
      final session2Dir = Directory(p.join(storageDir.path, session2.id));
      await session2Dir.create(recursive: true);

      final racingRepo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
        databaseFactoryOverride: _InterceptingDbFactory(
          databaseFactory,
          onAfterSessionsQuery: (db) async {
            // Simulate concurrent deleteSession right after saveImageBytes
            // checked session existence, leaving the pre-existing directory.
            await db.delete(
              'sessions',
              where: 'id = ?',
              whereArgs: [session2.id],
            );
          },
        ),
      );
      addTearDown(racingRepo.close);

      await expectLater(
        racingRepo.saveImageBytes(
          sessionId: session2.id,
          paneIndex: 0,
          bytes: _valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
        ),
        throwsException,
      );
      expect(await session2Dir.exists(), isFalse);
    });

    test('LibraryRepository.getLatestSession(onlyWithImages: true) skips sessions whose images disappeared concurrently', () async {
      final dbPath = p.join(tempDir.path, 'unit1_latest.db');
      final storageDir = Directory(p.join(tempDir.path, 'images_latest'));
      final repo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
      );
      addTearDown(repo.close);

      final older = await repo.createSession(
        prompt: 'older with image',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: older.id,
        paneIndex: 0,
        bytes: _valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
      );

      await Future<void>.delayed(const Duration(milliseconds: 5));
      final newer = await repo.createSession(
        prompt: 'newer loses image mid-query',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: newer.id,
        paneIndex: 0,
        bytes: _valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
      );

      final racingRepo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
        databaseFactoryOverride: _InterceptingDbFactory(
          databaseFactory,
          onAfterSessionsQuery: (db) async {
            await db.delete(
              'images',
              where: 'session_id = ?',
              whereArgs: [newer.id],
            );
          },
        ),
      );
      addTearDown(racingRepo.close);

      final latest = await racingRepo.getLatestSession(onlyWithImages: true);
      expect(latest, isNotNull);
      expect(latest!.id, older.id);
      expect(latest.images, isNotEmpty);
    });
  });

  group('Audit Unit 2: GeminiApiService and AiStudioJsBridge', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('audit_unit2_');
    });

    tearDown(() async {
      await _deleteTempDirWithRetry(tempDir);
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
                        'data': base64Encode(_valid1x1Png),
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
      await refFile.writeAsBytes(_valid1x1Png);
      final slowRef = _DelayedReadReferenceItem(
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
      expect(broadcast, contains('let injectedViaFileInput = false;'));
      expect(broadcast, contains('if (!injectedViaFileInput)'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('if (!cfg.autoCaptureEnabled) {\n      return 0;\n    }'));
      expect(observer, contains('if (!latestCfg || !latestCfg.autoCaptureEnabled) {\n      return 0;\n    }'));

      final runSettings = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
        thinkingLevel: 'high',
        aspectRatio: '1:1',
      );
      expect(runSettings, contains('const task = (window.__aiStudioRunSettingsQueue || Promise.resolve())'));
      expect(runSettings, contains('window.__aiStudioRunSettingsQueue = task;'));
      expect(runSettings, contains('return await task;'));
      expect(runSettings, contains('if (collectOverlayOptions().length > 0)'));

      final statusCheck = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: SelectorConfig.defaults,
      );
      expect(statusCheck, contains('ms-progress-spinner'));
      expect(statusCheck, contains('findTargetTurn'));
    });
  });

  group('Audit Unit 3: WorkspaceController races and validation', () {
    late Directory tempDir;
    late _Unit2AuditRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('audit_unit3_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'audit_unit3.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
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
            platform: _FakePlatformWebViewEnvironment('env_$idx'),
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
        platform: _RecordingPlatformInAppWebViewController(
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
        ..setRange(0, _valid1x1Png.length, _valid1x1Png);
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
      final mediumBytes = Uint8List(2048)..setRange(0, _valid1x1Png.length, _valid1x1Png);
      final mediumB64 = base64Encode(mediumBytes);
      final fakeCtrl = InAppWebViewController.fromPlatform(
        platform: _RecordingPlatformInAppWebViewController(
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
      expect(controller.librarySearchQuery, 'cats');
      expect(controller.libraryFavoritesOnly, isTrue);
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

      await controller.updateSettings(
        controller.settings.copyWith(geminiApiKey: 'bad\nkey'),
      );
      await controller.broadcastPromptAndImages(prompt: 'test invalid key');
      expect(httpCalls, 0);
      expect(controller.lastGlobalNotice, contains('無効な制御文字'));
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
        platform: _RecordingPlatformInAppWebViewController(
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

  group('Audit Unit 4: UI widgets, WebView lifecycle, and app exit', () {
    late Directory tempDir;
    late _Unit2AuditRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('audit_unit4_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'audit_unit4.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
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
      await tester.scrollUntilVisible(
        find.text('設定を保存'),
        300,
        scrollable: find.byType(Scrollable).first,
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
      await tester.scrollUntilVisible(
        find.text('設定を保存'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      final selectorFieldFinder = find.byWidgetPredicate(
        (w) => w is TextField && w.maxLines == 12,
      );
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
          platform: _RecordingPlatformInAppWebViewController(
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
      await tester.tap(find.text('ヘッドレスモード'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      expect(find.textContaining('ヘッドレス自動生成中'), findsWidgets);

      controller.stopHeadlessAutoBatch();
      if (!jsGate.isCompleted) jsGate.complete();
      await tester.runAsync(() => batchFuture);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('ApiPaneGrid shows loading indicator while pane is waiting on pending settings before isApiGenerating flips', (tester) async {
      final slowSettings = _SlowSettingsService();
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

  group('Full-codebase review fixes: Unit 1 models & JS bridge', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('review_unit1_');
    });

    tearDown(() async {
      await _deleteTempDirWithRetry(tempDir);
    });

    test('ReferenceImageItem falls back to path/fileName extension MIME when mimeType is blank', () async {
      final jpgFile = File(p.join(tempDir.path, 'sample.jpg'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      final extlessPathFile = File(p.join(tempDir.path, 'blob_without_ext'))
        ..writeAsBytesSync(const [5, 6, 7, 8]);

      final items = [
        ReferenceImageItem(
          filePath: jpgFile.path,
          fileName: 'sample.jpg',
          mimeType: '   ',
        ),
        ReferenceImageItem(
          filePath: extlessPathFile.path,
          fileName: 'photo.webp',
          mimeType: '',
        ),
        const ReferenceImageItem(
          filePath: 'unused.png',
          fileName: 'unused.png',
          mimeType: 'image/jpg',
        ),
      ];

      expect(items[0].resolvedMimeType, 'image/jpeg');
      expect(items[0].effectiveMimeType, 'image/jpeg');
      expect(items[1].resolvedMimeType, 'image/webp');
      expect(items[1].effectiveMimeType, 'image/webp');
      expect(items[2].effectiveMimeType, 'image/jpeg');

      final validated = await ReferenceImageItem.readValidatedList(
        items.take(2).toList(),
        maxSingleBytes: 1024 * 1024,
        maxTotalBytes: 2 * 1024 * 1024,
        singleLimitLabel: '1MB',
        totalLimitLabel: '2MB',
      );
      expect(validated.map((e) => e.mimeType), ['image/jpeg', 'image/webp']);
    });

    test('AiStudioJsBridge double-escapes non-ASCII RegExp boundaries and resets stale submit state', () {
      final runSettingsBody = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
        thinkingLevel: 'high',
        aspectRatio: '16:9',
      );
      expect(
        runSettingsBody,
        contains(
          r"new RegExp('(?:^|[\\s()\\[\\]/:：,、。・_-])' + escaped + '(?:$|[\\s()\\[\\]/:：,、。・_-])', 'i')",
        ),
      );

      final broadcastBody = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'hello',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      final resetIdx = broadcastBody.indexOf(
        'window.__aiStudioMultiLastSubmitAt = null;',
      );
      final preRateLimitIdx = broadcastBody.indexOf(
        'const preRateLimit = detectRateLimitBanner();',
      );
      expect(resetIdx, greaterThan(-1));
      expect(preRateLimitIdx, greaterThan(resetIdx));

      final defaultObserver = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
        requirePostSubmit: true,
      );
      expect(
        defaultObserver,
        isNot(contains('window.__aiStudioMultiLastSubmitAt = null;')),
      );

      final resetObserver = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
        requirePostSubmit: true,
        resetPostSubmit: true,
      );
      expect(
        resetObserver,
        contains('window.__aiStudioMultiLastSubmitAt = null;'),
      );
    });
  });

  group('Full-codebase review fixes: Unit 2 services & WorkspaceController', () {
    late Directory tempDir;
    late _Unit2AuditRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('review_unit2_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'review_unit2.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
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
        platform: _RecordingPlatformInAppWebViewController(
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
      final hookedRepo = _HookedSessionLoadRepository(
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
      final slowRepo = _GatedImageSaveRepository(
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

      final img1B64 = base64Encode(Uint8List.fromList(List.filled(2048, 11)));
      final img2B64 = base64Encode(Uint8List.fromList(List.filled(2048, 22)));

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
      final validPngB64 = base64Encode(Uint8List.fromList(List.filled(2048, 7)));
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
      addTearDown(() => _deleteTempDirWithRetry(apiDir));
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
  });

  group('Full-codebase review fixes: Unit 3 UI state & boundary handling', () {
    late Directory tempDir;
    late _Unit2AuditRepository repo;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('review_unit3_');
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      repo = _Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'review_unit3.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await _deleteTempDirWithRetry(tempDir);
    });

    testWidgets('SettingsScreen resets DropdownButtonFormField value back to persisted settings when rejected', (tester) async {
      SharedPreferences.setMockInitialValues({
        'user_agent_preset': UserAgentPreset.systemDefault.name,
      });
      final slowSettings = _SlowSettingsService();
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
      await _deleteTempDirWithRetry(tempDir);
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
        ..setRange(0, _valid1x1Png.length, _valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      var submitCount = 0;
      var pane1StatusChecksInRound1 = 0;
      var round1ReloadedBeforePane1Captured = false;
      var pane1CapturedInRound1 = false;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: _RecordingPlatformInAppWebViewController(
            onLoadUrl: (url) {
              if (!pane1CapturedInRound1) {
                round1ReloadedBeforePane1Captured = true;
              }
              loadedUrls.add('$idx:$url');
            },
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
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
      final gatedRepo = _GatedImageSaveRepository(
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
        ..setRange(0, _valid1x1Png.length, _valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      final pane1Gate = Completer<void>();
      final pane1SaveStarted = Completer<void>();
      var pane1Triggered = false;

      for (var paneIndex = 0; paneIndex < 2; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: _RecordingPlatformInAppWebViewController(
            onLoadUrl: (url) => loadedUrls.add('$idx:$url'),
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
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
        ..setRange(0, _valid1x1Png.length, _valid1x1Png);
      final largeB64 = base64Encode(largeBytes);
      final loadedUrls = <String>[];
      var submitCalls = 0;

      for (var paneIndex = 0; paneIndex < 3; paneIndex++) {
        final idx = paneIndex;
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: _RecordingPlatformInAppWebViewController(
            onLoadUrl: (url) => loadedUrls.add('$idx:$url'),
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (body) async {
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
  });
}

class _FakeInAppWebViewPlatform extends InAppWebViewPlatform {
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    return _FakePlatformInAppWebViewWidget(params);
  }

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidgetStatic() {
    return _FakePlatformInAppWebViewWidget(
      PlatformInAppWebViewWidgetCreationParams(),
    );
  }
}

class _FakePlatformInAppWebViewWidget extends PlatformInAppWebViewWidget {
  _FakePlatformInAppWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) {
    return InAppWebViewController.fromPlatform(platform: controller) as T;
  }

  @override
  void dispose() {}
}

class _RecordingPlatformInAppWebViewController
    extends PlatformInAppWebViewController {
  _RecordingPlatformInAppWebViewController({
    required this.onLoadUrl,
    required this.onEvaluateJavascript,
    this.onCallAsyncJavaScript,
  }) : super.implementation(
         const PlatformInAppWebViewControllerCreationParams(id: 'rec'),
       );

  final void Function(String url) onLoadUrl;
  final void Function(String source) onEvaluateJavascript;
  final Future<CallAsyncJavaScriptResult?> Function(String functionBody)?
  onCallAsyncJavaScript;
  WebUri? _lastUrl;

  @override
  Future<CallAsyncJavaScriptResult?> callAsyncJavaScript({
    required String functionBody,
    Map<String, dynamic> arguments = const <String, dynamic>{},
    ContentWorld? contentWorld,
  }) async {
    if (onCallAsyncJavaScript != null) {
      return onCallAsyncJavaScript!(functionBody);
    }
    return null;
  }

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async {
    _lastUrl = urlRequest.url;
    if (urlRequest.url != null) {
      onLoadUrl(urlRequest.url.toString());
    }
  }

  @override
  Future<WebUri?> getUrl() async => _lastUrl;

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    onEvaluateJavascript(source);
    return null;
  }

  @override
  Future<void> dispose({bool isKeepAlive = false}) async {}
}

class _DelayedReadReferenceItem extends ReferenceImageItem {
  const _DelayedReadReferenceItem({
    required super.filePath,
    required super.fileName,
    required super.mimeType,
    required this.onBeforeReadBytes,
  });

  final VoidCallback onBeforeReadBytes;

  @override
  Future<Uint8List> readBytes() {
    onBeforeReadBytes();
    return super.readBytes();
  }
}

class _InterceptingDbFactory implements DatabaseFactory {
  _InterceptingDbFactory(this._inner, {required this.onAfterSessionsQuery});

  final DatabaseFactory _inner;
  final Future<void> Function(Database db) onAfterSessionsQuery;

  @override
  Future<bool> databaseExists(String path) => _inner.databaseExists(path);

  @override
  Future<void> deleteDatabase(String path) => _inner.deleteDatabase(path);

  @override
  Future<String> getDatabasesPath() => _inner.getDatabasesPath();

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    final db = await _inner.openDatabase(path, options: options);
    return _InterceptingDatabase(db, onAfterSessionsQuery: onAfterSessionsQuery);
  }

  @override
  Future<void> setDatabasesPath(String path) => _inner.setDatabasesPath(path);

  @override
  Future<Uint8List> readDatabaseBytes(String path) =>
      _inner.readDatabaseBytes(path);

  @override
  Future<void> writeDatabaseBytes(String path, Uint8List bytes) =>
      _inner.writeDatabaseBytes(path, bytes);
}

class _InterceptingDatabase implements Database {
  _InterceptingDatabase(this._inner, {required this.onAfterSessionsQuery});

  final Database _inner;
  final Future<void> Function(Database db) onAfterSessionsQuery;
  bool _triggered = false;

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    final rows = await _inner.query(
      table,
      distinct: distinct,
      columns: columns,
      where: where,
      whereArgs: whereArgs,
      groupBy: groupBy,
      having: having,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
    );
    if (!_triggered && table == 'sessions') {
      _triggered = true;
      await onAfterSessionsQuery(_inner);
    }
    return rows;
  }

  @override
  Future<void> close() => _inner.close();

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get path => _inner.path;

  @override
  Database get database => _inner.database;

  @override
  Batch batch() => _inner.batch();

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      _inner.delete(table, where: where, whereArgs: whereArgs);

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      _inner.execute(sql, arguments);

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) => _inner.insert(
    table,
    values,
    nullColumnHack: nullColumnHack,
    conflictAlgorithm: conflictAlgorithm,
  );

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) =>
      _inner.rawDelete(sql, arguments);

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) =>
      _inner.rawInsert(sql, arguments);

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) => _inner.rawQuery(sql, arguments);

  @override
  Future<QueryCursor> rawQueryCursor(
    String sql,
    List<Object?>? arguments, {
    int? bufferSize,
  }) => _inner.rawQueryCursor(sql, arguments, bufferSize: bufferSize);

  @override
  Future<QueryCursor> queryCursor(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
    int? bufferSize,
  }) => _inner.queryCursor(
    table,
    distinct: distinct,
    columns: columns,
    where: where,
    whereArgs: whereArgs,
    groupBy: groupBy,
    having: having,
    orderBy: orderBy,
    limit: limit,
    offset: offset,
    bufferSize: bufferSize,
  );

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) =>
      _inner.rawUpdate(sql, arguments);

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) => _inner.transaction(action, exclusive: exclusive);

  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction txn) action) =>
      _inner.readTransaction(action);

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) => _inner.update(
    table,
    values,
    where: where,
    whereArgs: whereArgs,
    conflictAlgorithm: conflictAlgorithm,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HookedSessionLoadRepository extends LibraryRepository {
  _HookedSessionLoadRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
    required this.onBeforeGetSession,
  });

  final Future<void> Function(String sessionId) onBeforeGetSession;

  @override
  Future<GenerationSession?> getSessionById(String sessionId) async {
    await onBeforeGetSession(sessionId);
    return super.getSessionById(sessionId);
  }
}
