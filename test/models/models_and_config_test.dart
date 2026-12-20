import 'dart:async';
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
import 'package:ai_studio_multiple_builder/utils/reference_image_compressor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helpers.dart';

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
      await deleteTempDirWithRetry(tempDir);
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
          bytes: valid1x1Png,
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
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-2.1',
        ),
        throwsA(isA<DatabaseException>()),
      );
      // Pre-existing session directory must NOT be deleted by rollback, and orphan file must be cleaned up.
      expect(await session2Dir.exists(), isTrue);
      expect(session2Dir.listSync(), isEmpty);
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
      await deleteTempDirWithRetry(tempDir);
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
      await deleteTempDirWithRetry(tempDir);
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
      await deleteTempDirWithRetry(tempDir);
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
          bytes: valid1x1Png,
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
        databaseFactoryOverride: InterceptingDbFactory(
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
          bytes: valid1x1Png,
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
        bytes: valid1x1Png,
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
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
      );

      final racingRepo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
        databaseFactoryOverride: InterceptingDbFactory(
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

  group('Full-codebase review fixes: Unit 1 models & JS bridge', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('review_unit1_');
    });

    tearDown(() async {
      await deleteTempDirWithRetry(tempDir);
    });

    test('ReferenceImageItem falls back to path/fileName extension MIME when mimeType is blank', () async {
      final jpgFile = File(p.join(tempDir.path, 'sample.jpg'))
        ..writeAsBytesSync(valid1x1JpegBytes);
      final extlessPathFile = File(p.join(tempDir.path, 'blob_without_ext'))
        ..writeAsBytesSync(valid1x1WebpBytes);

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
        'const preRateLimit =',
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

    test('Model fromMap factories handle numeric doubles and invalid estimatedUsd safely', () {
      final costEntry = ApiCostLogEntry.fromMap({
        'id': 'c1',
        'model_id': 'gemini-nano-banana-3',
        'resolution': '2K',
        'image_count': 3.0,
        'estimated_usd': double.nan,
        'created_at': 1700000000000.0,
      });
      expect(costEntry.imageCount, 3);
      expect(costEntry.estimatedUsd, 0.0);
      expect(costEntry.createdAt.millisecondsSinceEpoch, 1700000000000);

      final negCostEntry = ApiCostLogEntry.fromMap({
        'id': 'c2',
        'model_id': 'gemini-nano-banana-3',
        'resolution': '1K',
        'image_count': 1,
        'estimated_usd': -0.5,
        'created_at': 1700000000001,
      });
      expect(negCostEntry.estimatedUsd, 0.0);

      final tpl = PromptTemplate.fromMap({
        'id': 't1',
        'title': 'Title',
        'content': 'Content',
        'category': 'Cat',
        'updated_at': 1700000000002.0,
      });
      expect(tpl.updatedAt.millisecondsSinceEpoch, 1700000000002);

      final hist = PromptHistoryEntry.fromMap({
        'id': 'h1',
        'prompt': 'Prompt',
        'used_at': 1700000000003.0,
      });
      expect(hist.usedAt.millisecondsSinceEpoch, 1700000000003);
    });

    test('AppSettings validates model query params in aiStudioImageUrlForModel and imageModelIdFromUrl', () {
      const base = 'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-2.1';
      expect(
        AppSettings.aiStudioImageUrlForModel(base, 'models/gemini-3-pro-image'),
        'https://aistudio.google.com/prompts/new_chat?model=gemini-3-pro-image',
      );
      expect(
        AppSettings.aiStudioImageUrlForModel(base, '../evil'),
        base,
      );
      expect(
        AppSettings.aiStudioImageUrlForModel(base, 'bad model'),
        base,
      );
      expect(
        AppSettings.aiStudioImageUrlForModel('https://aistudio.google.com/prompts/new_chat', '..'),
        'https://aistudio.google.com/prompts/new_chat',
      );

      expect(
        AppSettings.imageModelIdFromUrl('https://aistudio.google.com/prompts/new_chat?model=models/gemini-3-pro-image'),
        'gemini-3-pro-image',
      );
      expect(
        AppSettings.imageModelIdFromUrl('https://aistudio.google.com/prompts/new_chat?model=..'),
        isNull,
      );
      expect(
        AppSettings.imageModelIdFromUrl('https://aistudio.google.com/prompts/new_chat?model=bad/path'),
        isNull,
      );
    });

    test('JS observer enforces strict turn scope, bounded auto-retries, and reset hooks', () async {
      AiStudioJsBridge.clearAssetCacheForTesting();
      await AiStudioJsBridge.preloadAssets();

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
        requirePostSubmit: true,
        resetPostSubmit: true,
      );
      expect(observer, contains('const MAX_AUTO_RETRIES = 4;'));
      expect(observer, contains('const scopes = turn ? [turn] : [document];'));
      expect(observer, isNot(contains('[turn, document]')));
      expect(observer, contains("if (sourceLabel === 'auto' && isRetryExhausted(img)) continue;"));
      expect(observer, contains('if (isRetryExhausted(img)) return false;'));
      expect(observer, contains('window.__aiStudioMultiRetryCounts = new Map();'));

      final broadcast = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'retry reset check',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(
        broadcast,
        contains('window.__aiStudioMultiRetryCounts.clear();'),
      );
      expect(observer, contains('async function waitForStableFinalOutput(expectedSubmitAt)'));
      expect(observer, contains('const finals = await waitForStableFinalOutput(submitAtAtStart);'));
      expect(observer, contains('if (resolvedMime.toLowerCase().includes(\'svg\')) {'));
    });

    test('ImageResolution.tryFromApiValue, ThinkingLevel.tryFromApiValue, PaneGenerationOverride.fromMap, and ApiCostLogEntry.fromMap validate corrupted inputs', () {
      expect(ImageResolution.tryFromApiValue('2k'), ImageResolution.twoK);
      expect(ImageResolution.tryFromApiValue('corrupt'), isNull);
      expect(ImageResolution.tryFromApiValue(''), isNull);
      expect(ImageResolution.tryFromApiValue(null), isNull);

      expect(ThinkingLevel.tryFromApiValue('HIGH'), ThinkingLevel.high);
      expect(ThinkingLevel.tryFromApiValue('corrupt'), isNull);
      expect(ThinkingLevel.tryFromApiValue(''), isNull);
      expect(ThinkingLevel.tryFromApiValue(null), isNull);

      expect(
        PaneGenerationOverride.fromMap({
          'imageResolution': 'corrupt',
          'thinkingLevel': '99-unknown',
        }),
        isNull,
      );
      final partialValid = PaneGenerationOverride.fromMap({
        'modelId': 'gemini-3-pro-image',
        'imageResolution': 'corrupt',
        'thinkingLevel': 'high',
      });
      expect(partialValid?.modelId, 'gemini-3-pro-image');
      expect(partialValid?.imageResolution, isNull);
      expect(partialValid?.thinkingLevel, ThinkingLevel.high);

      final invalidNumsCost = ApiCostLogEntry.fromMap({
        'id': 'c-bad',
        'model_id': 'gemini-nano-banana-3',
        'resolution': '1K',
        'image_count': -3,
        'estimated_usd': double.nan,
        'created_at': double.infinity,
      });
      expect(invalidNumsCost.imageCount, 0);
      expect(invalidNumsCost.estimatedUsd, 0.0);
      expect(invalidNumsCost.createdAt.millisecondsSinceEpoch, 0);

      final nanCountCost = ApiCostLogEntry.fromMap({
        'id': 'c-nan',
        'model_id': 'gemini-nano-banana-3',
        'resolution': '1K',
        'image_count': double.nan,
        'estimated_usd': double.infinity,
        'created_at': double.negativeInfinity,
      });
      expect(nanCountCost.imageCount, 0);
      expect(nanCountCost.estimatedUsd, 0.0);
      expect(nanCountCost.createdAt.millisecondsSinceEpoch, 0);
    });

    test('GenerationSession.latestImageByCreatedAt selects newest createdAt regardless of paneIndex order', () {
      final emptySession = GenerationSession(
        id: 'empty',
        prompt: 'p',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
        createdAt: DateTime(2026, 1, 1),
      );
      expect(emptySession.latestImageByCreatedAt, isNull);

      final newerPane0 = GeneratedImageRecord(
        id: 'img0',
        sessionId: 's1',
        paneIndex: 0,
        filePath: '/tmp/pane0.png',
        mimeType: 'image/png',
        status: ReviewStatus.unreviewed,
        isFavorite: false,
        note: '',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        createdAt: DateTime(2026, 1, 1, 12, 10),
      );
      final olderPane3 = GeneratedImageRecord(
        id: 'img3',
        sessionId: 's1',
        paneIndex: 3,
        filePath: '/tmp/pane3.png',
        mimeType: 'image/png',
        status: ReviewStatus.unreviewed,
        isFavorite: false,
        note: '',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        createdAt: DateTime(2026, 1, 1, 12, 5),
      );
      final orderedByPane = emptySession.copyWith(images: [newerPane0, olderPane3]);
      expect(orderedByPane.latestImageByCreatedAt?.id, 'img0');
    });

    test('ReferenceImageCompressor rejects extreme header dimensions before pixel decode and always resizes oversized transparent images', () async {
      // 20000x20000 PNG IHDR (400 MP > 100 MP cap) with valid CRC and empty IEND.
      final hugeHeaderPng = Uint8List.fromList([
        137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0,
        78, 32, 0, 0, 78, 32, 8, 6, 0, 0, 0, 227, 112, 70, 57, 0, 0, 0, 0, 73,
        69, 78, 68, 174, 66, 96, 130,
      ]);
      final hugeRes = await ReferenceImageCompressor.maybeCompress(
        bytes: hugeHeaderPng,
        mimeType: 'image/png',
      );
      expect(hugeRes.wasModified, isFalse);
      expect(hugeRes.bytes, same(hugeHeaderPng));

      // Create an oversized (64x64) transparent WebP (tightly compressed so a
      // resized 48x48 level-6 PNG can be larger in bytes) to verify resizing
      // is never skipped for transparent images exceeding maxDimension.
      final transparentImg = img.Image(width: 64, height: 64, numChannels: 4);
      for (var y = 0; y < 64; y++) {
        for (var x = 0; x < 64; x++) {
          transparentImg.setPixelRgba(x, y, (x * 4) % 256, (y * 4) % 256, 128, y < 32 ? 0 : 200);
        }
      }
      final originalTransparentWebp = Uint8List.fromList(
        img.encodeWebP(transparentImg, lossless: true),
      );
      final resizedRes = await ReferenceImageCompressor.maybeCompress(
        bytes: originalTransparentWebp,
        mimeType: 'image/webp',
        maxDimension: 48,
      );
      expect(resizedRes.wasModified, isTrue);
      expect(resizedRes.mimeType, 'image/png');
      final decodedResized = img.decodePng(resizedRes.bytes)!;
      expect(decodedResized.width, 48);
      expect(decodedResized.height, 48);
    });

    test('AppSettings.effectiveApiModelId and effectiveModelIdForPane reject invalid model IDs', () {
      const invalidCustom = AppSettings(
        apiModelId: 'gemini-3-pro-image',
        customApiModelId: '../evil',
      );
      expect(invalidCustom.effectiveApiModelId, 'gemini-3-pro-image');

      const bothInvalid = AppSettings(
        apiModelId: 'bad model',
        customApiModelId: 'bad/path',
      );
      expect(bothInvalid.effectiveApiModelId, AppSettings.defaultApiModelId);

      expect(
        bothInvalid.effectiveModelIdForPane(0, baseModelId: '../traversal'),
        AppSettings.defaultApiModelId,
      );
      expect(
        invalidCustom.effectiveModelIdForPane(0, baseModelId: 'models/gemini-2.5-flash-image'),
        'gemini-2.5-flash-image',
      );
    });

    test('Model fromMap/fromDbMap handle out-of-range timestamps, NaN, and null strings safely', () {
      final farFutureCost = ApiCostLogEntry.fromMap({
        'id': null,
        'model_id': null,
        'resolution': null,
        'image_count': double.infinity,
        'estimated_usd': -1.0,
        'created_at': 999999999999999999,
      });
      expect(farFutureCost.createdAt.millisecondsSinceEpoch, ModelParseUtils.maxEpochMs);
      expect(farFutureCost.imageCount, 0);
      expect(farFutureCost.estimatedUsd, 0.0);

      final corruptImage = GeneratedImageRecord.fromDbMap({
        'id': null,
        'session_id': null,
        'pane_index': double.nan,
        'file_path': null,
        'is_favorite': double.infinity,
        'created_at': -999999999999999999,
        'duration_ms': double.nan,
      });
      expect(corruptImage.id, '');
      expect(corruptImage.sessionId, '');
      expect(corruptImage.filePath, '');
      expect(corruptImage.paneIndex, 0);
      expect(corruptImage.isFavorite, isFalse);
      expect(corruptImage.durationMs, isNull);
      expect(corruptImage.createdAt.millisecondsSinceEpoch, ModelParseUtils.minEpochMs);

      final corruptSession = GenerationSession.fromDbMap({
        'id': null,
        'created_at': double.nan,
      });
      expect(corruptSession.id, '');
      expect(corruptSession.createdAt.millisecondsSinceEpoch, 0);

      final corruptTemplate = PromptTemplate.fromMap({'updated_at': 1e30});
      expect(corruptTemplate.updatedAt.millisecondsSinceEpoch, ModelParseUtils.maxEpochMs);

      final corruptHistory = PromptHistoryEntry.fromMap({'used_at': -1e30});
      expect(corruptHistory.usedAt.millisecondsSinceEpoch, ModelParseUtils.minEpochMs);
    });

    test('Batch 2 regressions: URL percent-encoding/dot-segments, immutable lists, BMP/ftyp bounds, variation syntax, compressor', () async {
      // B2-01 & B2-02: malformed percent-encoding and unencoded dot segments.
      expect(AppSettings.isValidAiStudioUrl('https://aistudio.google.com/%FF'), isFalse);
      expect(AppSettings.isValidAiStudioUrl('https://aistudio.google.com/%ZZ'), isFalse);
      expect(AppSettings.isValidAiStudioUrl('https://aistudio.google.com/prompts/new_chat?a=%FF'), isFalse);
      expect(AppSettings.isValidAiStudioUrl('https://aistudio.google.com/prompts/../evil'), isFalse);
      expect(AppSettings.isValidAiStudioUrl('https://aistudio.google.com/./prompts'), isFalse);
      expect(AppSettings.imageModelIdFromUrl('https://aistudio.google.com/prompts/new_chat?a=%FF'), isNull);
      expect(
        AppSettings.aiStudioImageUrlForModel(
          'https://aistudio.google.com/prompts/new_chat?a=%FF',
          'gemini-nano-banana-3',
        ),
        AppSettings.defaultAiStudioImageUrl,
      );

      final nearMaxBase = 'https://aistudio.google.com/prompts/${'a' * 2005}';
      expect(AppSettings.isValidAiStudioUrl(nearMaxBase), isTrue);
      expect(
        AppSettings.aiStudioImageUrlForModel(nearMaxBase, 'gemini-nano-banana-3'),
        nearMaxBase,
      );

      // B2-03: PaneGenerationOverride normalization & apiSystemInstruction cap.
      expect(
        const PaneGenerationOverride(modelId: 'models/gemini-nano-banana-3'),
        const PaneGenerationOverride(modelId: 'gemini-nano-banana-3'),
      );
      expect(
        const PaneGenerationOverride(modelId: 'models/gemini-nano-banana-3').toMap()['modelId'],
        'gemini-nano-banana-3',
      );
      final normalizedOverrides = AppSettings.normalizePaneGenerationOverrides(const [
        PaneGenerationOverride(modelId: '../invalid'),
      ]);
      expect(normalizedOverrides.first, isNull);
      final overlongInst = 'a' * (AppSettings.maxApiSystemInstructionLength + 50);
      expect(
        const AppSettings().copyWith(apiSystemInstruction: overlongInst).apiSystemInstruction.length,
        AppSettings.maxApiSystemInstructionLength,
      );

      // B2-04: Unmodifiable lists on models.
      final parsedSelector = SelectorConfig.fromJson(const {
        'promptInputSelectors': ['textarea'],
      });
      expect(() => parsedSelector.promptInputSelectors[0] = 'x', throwsUnsupportedError);
      final decodedOverrides = AppSettings.decodePaneGenerationOverrides('[null]');
      expect(
        () => decodedOverrides[0] = const PaneGenerationOverride(modelId: 'x'),
        throwsUnsupportedError,
      );
      final sourceImages = <GeneratedImageRecord>[];
      final session = GenerationSession.fromDbMap(
        {
          'id': 's1',
          'prompt': 'p',
          'reference_image_paths': '["a.png"]',
          'source_mode': 'api',
          'model_id': AppSettings.defaultApiModelId,
          'aspect_ratio': '1:1',
          'created_at': 1000,
        },
        images: sourceImages,
      );
      expect(() => session.referenceImagePaths[0] = 'b.png', throwsUnsupportedError);
      expect(() => session.images.add(
        GeneratedImageRecord(
          id: 'i1',
          sessionId: 's1',
          paneIndex: 0,
          filePath: 'a.png',
          mimeType: 'image/png',
          status: ReviewStatus.unreviewed,
          isFavorite: false,
          note: '',
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
          createdAt: DateTime.fromMillisecondsSinceEpoch(1000),
        ),
      ), throwsUnsupportedError);
      expect(session.copyWith(images: sourceImages).images, isEmpty);

      // B2-05: Truncated BMP & small ftyp box.
      final truncatedBmp = Uint8List.fromList([
        0x42, 0x4D, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      ]);
      expect(ImageMediaUtils.detectImageMimeFromBytes(truncatedBmp), isNull);
      final shortFtyp = Uint8List.fromList([
        0x00, 0x00, 0x00, 0x0C, // boxSize = 12 (< 16)
        0x66, 0x74, 0x79, 0x70, // 'ftyp'
        0x6D, 0x69, 0x66, 0x31, // 'mif1'
        0x00, 0x00, 0x00, 0x00, // bytes 12..15
        0x68, 0x65, 0x69, 0x63, // 'heic' belongs to next box
      ]);
      expect(ImageMediaUtils.detectImageMimeFromBytes(shortFtyp), 'image/heif');

      // B2-06: PromptVariationUtils.containsVariationSyntax deduplicates after trim.
      expect(PromptVariationUtils.containsVariationSyntax('{a |a|b}'), isTrue);
      expect(PromptVariationUtils.containsVariationSyntax('{a|b}{ |  }'), isTrue);
      expect(PromptVariationUtils.containsVariationSyntax('{a |a| a}'), isFalse);

      // B2-07 & B2-08: Extreme aspect ratio compression & killable timeout path.
      final strip = img.Image(width: 4000, height: 1);
      final stripPng = Uint8List.fromList(img.encodePng(strip));
      final compressed = await ReferenceImageCompressor.maybeCompress(
        bytes: stripPng,
        mimeType: 'image/png',
        maxDimension: 100,
      );
      expect(compressed.wasModified, isTrue);
      final decodedStrip = img.decodeImage(compressed.bytes);
      expect(decodedStrip, isNotNull);
      expect(decodedStrip!.width, 100);
      expect(decodedStrip.height, greaterThanOrEqualTo(1));

      final timedOut = await ReferenceImageCompressor.maybeCompress(
        bytes: stripPng,
        mimeType: 'image/png',
        maxDimension: 100,
        timeoutOverride: Duration.zero,
      );
      expect(timedOut.wasModified, isFalse);
      expect(timedOut.bytes, same(stripPng));
    });
  });
}
