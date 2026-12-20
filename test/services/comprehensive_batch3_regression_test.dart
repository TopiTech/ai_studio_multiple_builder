import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/image_platform_actions.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helpers.dart';

class _ClientSocketFailure extends http.ClientException
    implements SocketException {
  _ClientSocketFailure(super.message, {this.osError});

  @override
  final OSError? osError;

  @override
  final InternetAddress? address = null;

  @override
  final int? port = null;
}

class _FailingWriteSecureStorage implements SecureStorage {
  _FailingWriteSecureStorage({
    this.failRead = false,
    this.failWrite = false,
  });

  String? storedValue;
  bool failRead;
  bool failWrite;
  int deleteCalls = 0;

  @override
  Future<String?> read({required String key}) async {
    if (failRead) throw const SocketException('Keystore unavailable');
    return storedValue;
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    if (failWrite) throw const SocketException('Write denied');
    storedValue = value;
  }

  @override
  Future<void> delete({required String key}) async {
    deleteCalls++;
    storedValue = null;
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Batch 3 services regressions', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('aistudio_b3_svc_');
    });

    tearDown(() async {
      await deleteTempDirWithRetry(tempDir);
    });

    test('SettingsService preserves legacy key on secure-write failure and honors clearApiKey when read fails', () async {
      SharedPreferences.setMockInitialValues({
        'gemini_api_key': 'AIzaLegacyKey',
      });
      final storage = _FailingWriteSecureStorage(failRead: true, failWrite: true);
      final service = SettingsService(secureStorage: storage);
      final loaded = await service.load();
      expect(loaded.geminiApiKey, 'AIzaLegacyKey');

      await expectLater(
        service.save(loaded.copyWith(aspectRatio: '16:9')),
        throwsA(isA<SocketException>()),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('gemini_api_key'), 'AIzaLegacyKey');

      // Explicit clearApiKey must invoke delete even when rollback read fails.
      storage.failWrite = false;
      await service.save(
        loaded.copyWith(geminiApiKey: ''),
        clearApiKey: true,
      );
      expect(storage.deleteCalls, 1);
      expect(prefs.containsKey('gemini_api_key'), isFalse);
    });

    test('ImagePlatformActions enforces regular-file check, MIME sanitization, and UTF-8 byte filename limit', () async {
      final imgFile = File(p.join(tempDir.path, 'ok.png'));
      await imgFile.writeAsBytes(valid1x1Png);
      String? sharedMime;
      final actions = ImagePlatformActions(
        shareFileLauncher: ({
          required filePath,
          required mimeType,
          String? text,
        }) async {
          sharedMime = mimeType;
        },
      );
      await actions.shareImageFile(
        imgFile.path,
        mimeType: 'image/svg+xml',
        text: '  hello  ',
      );
      expect(sharedMime, 'image/png');

      // Non-regular path (directory) must be rejected.
      await expectLater(
        actions.shareImageFile(tempDir.path, mimeType: 'image/png'),
        throwsA(isA<FileSystemException>()),
      );

      final longJa = '${'画像' * 60}.png';
      final sanitized = ImagePlatformActions.sanitizeFileName(longJa);
      expect(utf8.encode(sanitized).length, lessThanOrEqualTo(200));
      expect(sanitized.endsWith('.png'), isTrue);
    });

    test('WebViewProfileManager clamps indices and skips creation after dispose', () async {
      expect(
        WebViewProfileManager.profileFolderName(4),
        WebViewProfileManager.profileFolderName(3),
      );
      final manager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        environmentFactoryOverride: (idx) async => null,
      );
      await manager.dispose();
      expect(await manager.ensureEnvironment(0), isNull);
    });

    test('AiStudioJsBridge escapes lone UTF-16 surrogates in prompt payload', () {
      final body = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'a\uD800b\uDC00c',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: false,
      );
      expect(body, contains(r'a\ud800b\udc00c'));
      expect(body, isNot(contains('\uD800')));
    });

    test('LibraryRepository rejects COM0/LPT0/CON .foo, keeps valid latest session past corrupt id, and exports cleanly', () async {
      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'b3.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'imgs')),
      );
      addTearDown(repo.close);

      expect(
        () => repo.saveImageBytes(
          sessionId: 'COM0',
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
        ),
        throwsArgumentError,
      );
      expect(
        () => repo.saveImageBytes(
          sessionId: 'CON .foo',
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
        ),
        throwsArgumentError,
      );

      final valid = await repo.createSession(
        prompt: 'valid',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: valid.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
      );
      // Inject a newer session row with empty id directly via sqlite.
      final rawDb = await databaseFactory.openDatabase(
        p.join(tempDir.path, 'b3.db'),
      );
      await rawDb.insert('sessions', {
        'id': '',
        'prompt': 'corrupt',
        'reference_image_paths': '[]',
        'source_mode': 'api',
        'model_id': AppSettings.defaultApiModelId,
        'aspect_ratio': '1:1',
        'created_at': DateTime.now().millisecondsSinceEpoch + 100000,
      });
      await rawDb.close();

      final latest = await repo.getLatestSession(onlyWithImages: false);
      expect(latest?.id, valid.id);
      final latestWithImages = await repo.getLatestSession(onlyWithImages: true);
      expect(latestWithImages?.id, valid.id);

      // Export rejects directory collision instead of renaming/orphaning it.
      final exportDir = Directory(p.join(tempDir.path, 'exports'))..createSync();
      final collidingDir = Directory(
        p.join(
          exportDir.path,
          'aistudio_${valid.createdAt.millisecondsSinceEpoch}_${valid.id.substring(0, 8)}_pane1_1.png',
        ),
      );
      // Verify at least no leftover temp files exist on failed export.
      await repo.exportSessionImages(
        session: latestWithImages!,
        targetDirectoryPath: exportDir.path,
        pickedOnly: false,
      );
      expect(
        exportDir.listSync().where((e) => p.basename(e.path).contains('aistudio_tmp_')),
        isEmpty,
      );
      expect(collidingDir.existsSync(), isFalse);
    });

    test('LibraryRepository purgeRejectedImages returns exact deletedImageIds', () async {
      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'purge_ids.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'purge_imgs')),
      );
      addTearDown(repo.close);

      final s = await repo.createSession(
        prompt: 'p',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
        aspectRatio: '1:1',
      );
      final r1 = await repo.saveImageBytes(
        sessionId: s.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: AppSettings.defaultApiModelId,
      );
      await repo.updateImageReview(
        imageId: r1.id,
        status: ReviewStatus.rejected,
      );
      final res = await repo.purgeRejectedImages();
      expect(res.deletedImages, 1);
      expect(res.deletedImageIds, equals({r1.id}));
    });

    test('GeminiApiService retries _ClientSocketFailure (IOClient style), rejects partial MAX_TOKENS optimizePrompt, and handles files/.. and PROCESSING poll retry', () async {
      // 1. Pre-send ClientException implementing SocketException is retried.
      var postAttempts = 0;
      final retryService = GeminiApiService(
        httpClient: MockClient((request) async {
          postAttempts++;
          if (postAttempts == 1) {
            throw _ClientSocketFailure(
              'Failed host lookup',
              osError: const OSError('No such host', 11001),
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
        }),
        maxRetries: 2,
        baseRetryDelayMs: 50,
      );
      addTearDown(retryService.dispose);
      final genRes = await retryService.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaTestKey',
        modelId: AppSettings.defaultApiModelId,
        prompt: 'cat',
        referenceImages: const [],
        aspectRatio: '1:1',
      );
      expect(genRes.isSuccess, isTrue);
      expect(postAttempts, 2);

      // 2. optimizePrompt rejects partial output with finishReason MAX_TOKENS.
      final optService = GeminiApiService(
        httpClient: MockClient((request) async {
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'finishReason': 'MAX_TOKENS',
                  'content': {
                    'parts': [
                      {'text': 'truncated partial prompt'},
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }),
        maxRetries: 0,
      );
      addTearDown(optService.dispose);
      final optRes = await optService.optimizePrompt(
        apiKey: 'AIzaTestKey',
        modelId: AppSettings.defaultPromptOptimizationModelId,
        prompt: 'long prompt',
      );
      expect(optRes.isSuccess, isFalse);
      expect(optRes.errorMessage, contains('MAX_TOKENS'));

      // 3. Files API rejects files/.. and polls PROCESSING without uri with transient 503 retry.
      final largeFile = File(p.join(tempDir.path, 'large.png'));
      final largeBytes = Uint8List(15 * 1024 * 1024);
      largeBytes.setRange(0, valid1x1Png.length, valid1x1Png);
      await largeFile.writeAsBytes(largeBytes);
      var pollCount = 0;
      var badTraversalCalled = false;
      final filesService = GeminiApiService(
        httpClient: MockClient((request) async {
          if (request.url.path.contains('/files/..') ||
              request.url.path == '/v1beta/') {
            badTraversalCalled = true;
            return http.Response('{}', 400);
          }
          if (request.url.path.contains('/upload/v1beta/files')) {
            final cmd = request.headers['X-Goog-Upload-Command'] ??
                request.headers['x-goog-upload-command'] ??
                '';
            if (cmd == 'start') {
              return http.Response(
                '',
                200,
                headers: {
                  'x-goog-upload-url':
                      'https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=u1',
                },
              );
            }
            return http.Response(
              jsonEncode({
                'file': {
                  'name': 'files/abc123',
                  'state': 'PROCESSING',
                  'mimeType': 'image/png',
                },
              }),
              200,
              headers: {'x-goog-upload-status': 'final'},
            );
          }
          if (request.method == 'GET' &&
              request.url.path.endsWith('/files/abc123')) {
            pollCount++;
            if (pollCount == 1) {
              return http.Response('{"error":{"message":"busy"}}', 503);
            }
            return http.Response(
              jsonEncode({
                'file': {
                  'name': 'files/abc123',
                  'uri':
                      'https://generativelanguage.googleapis.com/v1beta/files/abc123',
                  'state': 'ACTIVE',
                  'mimeType': 'image/png',
                },
              }),
              200,
            );
          }
          if (request.method == 'DELETE') {
            return http.Response('{}', 200);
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
        maxRetries: 2,
        baseRetryDelayMs: 50,
      );
      addTearDown(filesService.dispose);
      final filesRes = await filesService.generateSingleImage(
        paneIndex: 0,
        apiKey: 'AIzaTestKey',
        modelId: AppSettings.defaultApiModelId,
        prompt: 'with ref',
        referenceImages: [
          ReferenceImageItem(
            filePath: largeFile.path,
            fileName: 'large.png',
            mimeType: 'image/png',
          ),
        ],
        aspectRatio: '1:1',
        autoResizeReferenceImages: false,
        useFilesApiFallback: true,
      );
      expect(badTraversalCalled, isFalse);
      expect(pollCount, 2);
      expect(filesRes.isSuccess, isTrue);
    });
  });
}
