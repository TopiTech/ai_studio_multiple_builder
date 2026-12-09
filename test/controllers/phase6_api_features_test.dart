import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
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

http.Response _okImageResponse([List<int>? pngBytes]) {
  return http.Response(
    jsonEncode({
      'candidates': [
        {
          'content': {
            'parts': [
              {
                'inlineData': {
                  'mimeType': 'image/png',
                  'data': base64Encode(pngBytes ?? valid1x1Png),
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

Uint8List _buildLargePhotoGradientPng({
  required int width,
  required int height,
}) {
  final image = img.Image(width: width, height: height, numChannels: 3);
  for (var y = 0; y < height; y++) {
    final g = (y * 255 ~/ height) & 0xFF;
    for (var x = 0; x < width; x++) {
      final r = (x * 255 ~/ width) & 0xFF;
      final b = ((x + y) * 127 ~/ (width + height)) & 0xFF;
      image.setPixelRgb(x, y, r, g, b);
    }
  }
  return Uint8List.fromList(img.encodePng(image, level: 0));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  LibraryRepository.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Phase 6.1: Gemini API cancellation & per-pane abort', () {
    test(
      'GeminiCancelToken aborts an in-flight hanging request immediately',
      () async {
        final reqStarted = Completer<void>();
        final hangForever = Completer<http.Response>();
        var closedCount = 0;

        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => _ClosingMockClient(
            onPost: (request) async {
              if (!reqStarted.isCompleted) reqStarted.complete();
              return hangForever.future;
            },
            onClose: () {
              closedCount++;
            },
          ),
        );
        addTearDown(service.dispose);

        final token = GeminiCancelToken();
        final future = service.generateParallel(
          paneIndices: const [0],
          apiKey: 'AIzaTestKey',
          modelId: 'gemini-nano-banana-3',
          prompt: 'hang cancel test',
          referenceImages: const [],
          aspectRatio: '1:1',
          cancelToken: token,
        );

        await reqStarted.future;
        final sw = Stopwatch()..start();
        token.cancel();
        final results = await future.timeout(const Duration(seconds: 2));
        sw.stop();

        expect(results, hasLength(1));
        expect(results.first.isCancelled, isTrue);
        expect(results.first.errorMessage, contains('キャンセル'));
        expect(closedCount, greaterThanOrEqualTo(1));
        expect(sw.elapsedMilliseconds, lessThan(1500));
      },
    );

    test(
      'GeminiCancelToken interrupts 429 Retry-After backoff sleep immediately',
      () async {
        var calls = 0;
        final retrySleeping = Completer<void>();
        final service = GeminiApiService(
          maxRetries: 2,
          baseRetryDelayMs: 5000,
          transientClientFactory: () => MockClient((request) async {
            calls++;
            if (!retrySleeping.isCompleted) {
              retrySleeping.complete();
            }
            return http.Response(
              '{"error":{"message":"quota"}}',
              429,
              headers: const {'retry-after': '30'},
            );
          }),
        );
        addTearDown(service.dispose);

        final token = GeminiCancelToken();
        final sw = Stopwatch()..start();
        final future = service.generateParallel(
          paneIndices: const [0],
          apiKey: 'AIzaTestKey',
          modelId: 'gemini-nano-banana-3',
          prompt: 'backoff abort',
          referenceImages: const [],
          aspectRatio: '1:1',
          cancelToken: token,
        );

        await retrySleeping.future;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        token.cancel();

        final results = await future.timeout(const Duration(seconds: 2));
        sw.stop();

        expect(calls, 1);
        expect(results.first.isCancelled, isTrue);
        expect(sw.elapsedMilliseconds, lessThan(1500));
      },
    );

    test(
      'WorkspaceController.cancelSingleApiPane aborts only the targeted pane',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('p6_single_cancel_');
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'repo.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        final settingsService = SettingsService();
        await settingsService.save(
          const AppSettings(
            defaultMode: WorkspaceMode.api,
            defaultLayout: PaneLayout.dual,
            geminiApiKey: 'AIzaTestKey',
          ),
        );

        final pane0Started = Completer<void>();
        final pane1Done = Completer<void>();
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => MockClient((request) async {
            final decoded = jsonDecode(request.body) as Map<String, dynamic>;
            final contents = decoded['contents'] as List<dynamic>;
            final parts = (contents.first as Map<String, dynamic>)['parts']
                as List<dynamic>;
            final text = (parts.first as Map<String, dynamic>)['text'] as String;
            if (text.contains('p0')) {
              if (!pane0Started.isCompleted) pane0Started.complete();
              await Completer<void>().future;
            }
            if (!pane1Done.isCompleted) pane1Done.complete();
            return _okImageResponse();
          }),
        );

        final controller = WorkspaceController(
          settingsService: settingsService,
          libraryRepository: repo,
          geminiApiService: service,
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
        controller.setPromptVariationMode(true);

        final broadcastFuture = controller.broadcastPromptAndImages(
          prompt: '{p0|p1}',
        );
        await Future.wait([pane0Started.future, pane1Done.future]);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        controller.cancelSingleApiPane(0);
        await broadcastFuture.timeout(const Duration(seconds: 3));

        expect(controller.paneStates[0].apiError, isNull);
        expect(controller.paneStates[0].lastStatusMessage, '中止済み');
        expect(controller.paneStates[0].latestRecord, isNull);
        expect(controller.paneStates[1].latestRecord, isNotNull);
        expect(controller.lastGlobalNotice, contains('2 枚中 1 枚'));
      },
    );
  });

  group('Phase 6.2: Per-resolution pricing & SQLite cost tracking', () {
    test(
      'AppSettings estimates mixed per-pane resolution costs and flags unknown custom models',
      () {
        final preset = GeminiImageModelPreset.findByModelId(
          'gemini-nano-banana-3',
        )!;
        expect(preset.approxUsdForResolution(ImageResolution.oneK), 0.0336);
        expect(preset.approxUsdForResolution(ImageResolution.twoK), 0.0504);
        expect(preset.approxUsdForResolution(ImageResolution.fourK), 0.075);
        expect(preset.approxUsdForResolution(ImageResolution.eightK), 0.134);

        const settings = AppSettings(
          apiModelId: 'gemini-nano-banana-3',
          imageResolution: ImageResolution.oneK,
          paneGenerationOverrides: [
            null,
            PaneGenerationOverride(
              modelId: 'gemini-3-pro-image',
              imageResolution: ImageResolution.fourK,
            ),
            PaneGenerationOverride(modelId: 'my-custom-image-model'),
            null,
          ],
        );

        final est = settings.estimateBatchCost([0, 1, 2]);
        expect(est.paneCount, 3);
        expect(est.hasUnknownCustomModel, isTrue);
        expect(est.totalUsd, closeTo(0.0336 + 0.240, 1e-9));
      },
    );

    test(
      'upgrades v2 DB to v3 creating api_cost_logs and summarizes today/month/total',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('p6_cost_db_');
        final dbPath = p.join(tempDir.path, 'v2.db');
        final legacyDb = await databaseFactoryFfi.openDatabase(
          dbPath,
          options: OpenDatabaseOptions(
            version: 2,
            onCreate: (db, version) async {
              await db.execute('''
                CREATE TABLE sessions (
                  id TEXT PRIMARY KEY,
                  prompt TEXT NOT NULL,
                  reference_image_paths TEXT NOT NULL,
                  source_mode TEXT NOT NULL,
                  model_id TEXT NOT NULL,
                  aspect_ratio TEXT NOT NULL,
                  created_at INTEGER NOT NULL
                )
              ''');
              await db.execute('''
                CREATE TABLE images (
                  id TEXT PRIMARY KEY,
                  session_id TEXT NOT NULL,
                  pane_index INTEGER NOT NULL,
                  file_path TEXT NOT NULL,
                  mime_type TEXT NOT NULL,
                  status TEXT NOT NULL,
                  is_favorite INTEGER NOT NULL DEFAULT 0,
                  note TEXT NOT NULL DEFAULT '',
                  source_mode TEXT NOT NULL,
                  model_id TEXT NOT NULL,
                  created_at INTEGER NOT NULL,
                  duration_ms INTEGER,
                  caption_text TEXT,
                  FOREIGN KEY (session_id) REFERENCES sessions (id) ON DELETE CASCADE
                )
              ''');
              await db.execute('''
                CREATE TABLE prompt_templates (
                  id TEXT PRIMARY KEY,
                  title TEXT NOT NULL,
                  content TEXT NOT NULL,
                  category TEXT NOT NULL DEFAULT '',
                  updated_at INTEGER NOT NULL
                )
              ''');
              await db.execute('''
                CREATE TABLE prompt_history (
                  id TEXT PRIMARY KEY,
                  prompt TEXT NOT NULL UNIQUE,
                  created_at INTEGER NOT NULL
                )
              ''');
            },
          ),
        );
        await legacyDb.insert('sessions', {
          'id': 's-v2',
          'prompt': 'v2 prompt',
          'reference_image_paths': '[]',
          'source_mode': 'api',
          'model_id': 'gemini-nano-banana-3',
          'aspect_ratio': '1:1',
          'created_at': 1000,
        });
        await legacyDb.close();

        final repo = LibraryRepository(
          databasePathOverride: dbPath,
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        addTearDown(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });

        final sessions = await repo.listSessions();
        expect(sessions.map((s) => s.id), ['s-v2']);

        final now = DateTime(2026, 5, 15, 14, 30);
        await repo.recordApiCostLog(
          modelId: 'gemini-nano-banana-3',
          resolution: '1K',
          imageCount: 2,
          estimatedUsd: 0.068,
          createdAt: DateTime(2026, 5, 15, 9, 0),
        );
        await repo.recordApiCostLog(
          modelId: 'gemini-nano-banana-3',
          resolution: '2K',
          imageCount: 3,
          estimatedUsd: 0.201,
          createdAt: DateTime(2026, 5, 2, 18, 0),
        );
        await repo.recordApiCostLog(
          modelId: 'gemini-3-pro-image',
          resolution: '4K',
          imageCount: 1,
          estimatedUsd: 0.240,
          createdAt: DateTime(2026, 4, 28, 10, 0),
        );

        final summary = await repo.getApiCostSummary(now: now);
        expect(summary.todayImages, 2);
        expect(summary.todayUsd, closeTo(0.068, 1e-9));
        expect(summary.monthImages, 5);
        expect(summary.monthUsd, closeTo(0.269, 1e-9));
        expect(summary.totalImages, 6);
        expect(summary.totalUsd, closeTo(0.509, 1e-9));

        await repo.clearApiCostLogs();
        final cleared = await repo.getApiCostSummary(now: now);
        expect(cleared.totalImages, 0);
        expect(cleared.totalUsd, 0.0);
      },
    );
  });

  group('Phase 6.3: Image auto-resize & Gemini Files API 14MB fallback', () {
    test(
      'ReferenceImageCompressor shrinks >2048px PNGs to <=2048px JPEG and keeps tiny/corrupt payloads safe',
      () async {
        final largePng = _buildLargePhotoGradientPng(width: 2400, height: 1200);
        expect(largePng.length, greaterThan(32 * 1024));

        final compressed = await ReferenceImageCompressor.maybeCompress(
          bytes: largePng,
          mimeType: 'image/png',
        );
        expect(compressed.wasModified, isTrue);
        expect(compressed.mimeType, 'image/jpeg');
        expect(compressed.bytes.length, lessThan(largePng.length));
        final decoded = img.decodeImage(compressed.bytes);
        expect(decoded, isNotNull);
        expect(decoded!.width, lessThanOrEqualTo(2048));
        expect(decoded.height, lessThanOrEqualTo(2048));

        final tiny = await ReferenceImageCompressor.maybeCompress(
          bytes: Uint8List.fromList(valid1x1Png),
          mimeType: 'image/png',
        );
        expect(tiny.wasModified, isFalse);

        final unknownBytes = Uint8List.fromList(List<int>.filled(40000, 7));
        final passthrough = await ReferenceImageCompressor.maybeCompress(
          bytes: unknownBytes,
          mimeType: 'image/heic',
        );
        expect(passthrough.wasModified, isFalse);
        expect(passthrough.mimeType, 'image/heic');
      },
    );

    test(
      'auto-uploads >14MB reference to Gemini Files API, sends fileData, and always cleans up',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('p6_files_api_');
        addTearDown(() async {
          if (tempDir.existsSync()) {
            await tempDir.delete(recursive: true);
          }
        });
        final bigFile = File(p.join(tempDir.path, 'huge_ref.png'));
        await bigFile.writeAsBytes(Uint8List(15 * 1024 * 1024));

        final deletedUrls = <String>[];
        final uploadCommands = <String>[];
        Map<String, dynamic>? generateBody;
        var shouldFailGenerate = false;

        final client = _FullMethodMockClient(
          onRequest: (request) async {
            final url = request.url.toString();
            if (request.method == 'DELETE') {
              deletedUrls.add(url);
              return http.Response('{}', 200);
            }
            if (url ==
                'https://generativelanguage.googleapis.com/upload/v1beta/files') {
              uploadCommands.add(request.headers['X-Goog-Upload-Command'] ?? '');
              return http.Response(
                '{}',
                200,
                headers: const {
                  'x-goog-upload-url':
                      'https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=abc',
                },
              );
            }
            if (url.contains('upload_id=abc')) {
              uploadCommands.add(request.headers['X-Goog-Upload-Command'] ?? '');
              expect(request.bodyBytes.length, 15 * 1024 * 1024);
              return http.Response(
                jsonEncode({
                  'file': {
                    'name': 'files/ref-123',
                    'uri':
                        'https://generativelanguage.googleapis.com/v1beta/files/ref-123',
                    'mimeType': 'image/png',
                  },
                }),
                200,
              );
            }
            generateBody = jsonDecode(request.body) as Map<String, dynamic>;
            if (shouldFailGenerate) {
              return http.Response('{"error":{"message":"server err"}}', 500);
            }
            return _okImageResponse();
          },
        );

        final service = GeminiApiService(httpClient: client, maxRetries: 0);
        addTearDown(service.dispose);

        final ref = ReferenceImageItem(
          filePath: bigFile.path,
          fileName: 'huge_ref.png',
          mimeType: 'image/png',
        );

        final successResults = await service.generateParallel(
          paneIndices: const [0],
          apiKey: 'AIzaTestKey',
          modelId: 'gemini-nano-banana-3',
          prompt: 'use uploaded ref',
          referenceImages: [ref],
          aspectRatio: '1:1',
          autoResizeReferenceImages: false,
          useFilesApiFallback: true,
        );

        expect(successResults.single.isSuccess, isTrue);
        expect(uploadCommands, ['start', 'upload, finalize']);
        expect(deletedUrls, [
          'https://generativelanguage.googleapis.com/v1beta/files/ref-123',
        ]);
        final contents = generateBody!['contents'] as List<dynamic>;
        final parts =
            (contents.first as Map<String, dynamic>)['parts'] as List<dynamic>;
        expect(parts, hasLength(2));
        final fileDataPart = parts[1] as Map<String, dynamic>;
        expect(fileDataPart.containsKey('inlineData'), isFalse);
        expect(
          (fileDataPart['fileData'] as Map<String, dynamic>)['fileUri'],
          'https://generativelanguage.googleapis.com/v1beta/files/ref-123',
        );

        // Also ensure DELETE cleanup happens even if generateContent fails.
        deletedUrls.clear();
        shouldFailGenerate = true;
        final failResults = await service.generateParallel(
          paneIndices: const [0],
          apiKey: 'AIzaTestKey',
          modelId: 'gemini-nano-banana-3',
          prompt: 'fail cleanup',
          referenceImages: [ref],
          aspectRatio: '1:1',
          autoResizeReferenceImages: false,
          useFilesApiFallback: true,
        );
        expect(failResults.single.isSuccess, isFalse);
        expect(deletedUrls, [
          'https://generativelanguage.googleapis.com/v1beta/files/ref-123',
        ]);
      },
    );
  });

  group('Phase 6.4: API batch controller, budget guard, and advanced params', () {
    test(
      'WorkspaceController.startApiAutoBatch slices last round and respects maxCostUsd guard',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('p6_batch_');
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'repo.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        final settingsService = SettingsService();
        await settingsService.save(
          const AppSettings(
            defaultMode: WorkspaceMode.api,
            defaultLayout: PaneLayout.dual,
            geminiApiKey: 'AIzaTestKey',
            apiModelId: 'gemini-nano-banana-3',
            imageResolution: ImageResolution.oneK,
          ),
        );

        var apiCalls = 0;
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => MockClient((request) async {
            apiCalls++;
            return _okImageResponse();
          }),
        );

        final controller = WorkspaceController(
          settingsService: settingsService,
          libraryRepository: repo,
          geminiApiService: service,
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

        // 1) Target count 3 across 2 panes -> Round 1 (2 panes), Round 2 (1 pane).
        await controller.startApiAutoBatch(prompt: 'batch cat', targetCount: 3);
        expect(apiCalls, 3);
        expect(controller.apiAutoBatchGeneratedCount, 3);
        expect(controller.apiAutoBatchSpentUsd, closeTo(3 * 0.0336, 1e-9));

        final summaryAfterBatch = await controller.getApiCostSummary();
        expect(summaryAfterBatch.totalImages, 3);
        expect(summaryAfterBatch.totalUsd, closeTo(3 * 0.0336, 1e-9));

        // 2) Budget guard: 0.08 USD allows at most 2 images ($0.0672), stopping cleanly before 3rd.
        apiCalls = 0;
        await controller.startApiAutoBatch(
          prompt: 'budget cat',
          targetCount: 6,
          maxCostUsd: 0.08,
        );
        expect(apiCalls, 2);
        expect(controller.apiAutoBatchGeneratedCount, 2);
        expect(controller.lastGlobalNotice, contains('コスト上限'));
      },
    );

    test(
      'systemInstruction and temperature are sent only when advancedMode is enabled',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('p6_adv_params_');
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'repo.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        final settingsService = SettingsService();
        await settingsService.save(
          const AppSettings(
            defaultMode: WorkspaceMode.api,
            defaultLayout: PaneLayout.single,
            geminiApiKey: 'AIzaTestKey',
            advancedMode: false,
            apiSystemInstruction: 'Strict watercolor style',
            apiTemperature: 0.4,
          ),
        );

        final capturedBodies = <Map<String, dynamic>>[];
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => MockClient((request) async {
            capturedBodies.add(
              jsonDecode(request.body) as Map<String, dynamic>,
            );
            return _okImageResponse();
          }),
        );
        final controller = WorkspaceController(
          settingsService: settingsService,
          libraryRepository: repo,
          geminiApiService: service,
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

        await controller.broadcastPromptAndImages(prompt: 'fox');
        expect(capturedBodies.last.containsKey('systemInstruction'), isFalse);
        final basicConfig =
            capturedBodies.last['generationConfig'] as Map<String, dynamic>;
        expect(basicConfig.containsKey('temperature'), isFalse);

        await controller.setAdvancedMode(true);
        await controller.broadcastPromptAndImages(prompt: 'fox advanced');
        final advBody = capturedBodies.last;
        expect(
          ((advBody['systemInstruction'] as Map<String, dynamic>)['parts']
              as List<dynamic>)[0],
          {'text': 'Strict watercolor style'},
        );
        final advConfig = advBody['generationConfig'] as Map<String, dynamic>;
        expect(advConfig['temperature'], 0.4);
      },
    );

    test('ApiBatchController ignores invalid cost limits and reports presets', () {
      final batch = ApiBatchController();
      addTearDown(batch.dispose);

      batch.setTargetCount(999);
      expect(batch.targetCount, ApiBatchController.maxTargetCount);
      batch.setMaxCostUsd(-1.0);
      expect(batch.maxCostUsd, isNull);
      batch.setMaxCostUsd(double.infinity);
      expect(batch.maxCostUsd, isNull);
      batch.setMaxCostUsd(2.5);
      expect(batch.maxCostUsd, 2.5);
    });
  });
}

class _ClosingMockClient extends http.BaseClient {
  _ClosingMockClient({
    required this.onPost,
    this.onClose,
  });

  final Future<http.Response> Function(http.Request request) onPost;
  final void Function()? onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final req = request as http.Request;
    final resp = await onPost(req);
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

class _FullMethodMockClient extends http.BaseClient {
  _FullMethodMockClient({required this.onRequest});

  final Future<http.Response> Function(http.Request request) onRequest;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bodyBytes = await request.finalize().toBytes();
    final full = http.Request(request.method, request.url)
      ..headers.addAll(request.headers)
      ..bodyBytes = bodyBytes;
    final resp = await onRequest(full);
    return http.StreamedResponse(
      Stream<List<int>>.value(resp.bodyBytes),
      resp.statusCode,
      headers: resp.headers,
      request: request,
    );
  }
}
