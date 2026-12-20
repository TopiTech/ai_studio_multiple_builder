import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/image_platform_actions.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helpers.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('LibraryRepository deep review fixes', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('aistudio_deep_repo_');
    });

    tearDown(() async {
      await deleteTempDirWithRetry(tempDir);
    });

    test(
      'getLatestSession skips more than five concurrently emptied sessions and still finds older images',
      () async {
        final dbPath = p.join(tempDir.path, 'latest_many.db');
        final storageDir = Directory(p.join(tempDir.path, 'latest_many_imgs'));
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

        final newerIds = <String>[];
        for (var i = 0; i < 6; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 3));
          final newer = await repo.createSession(
            prompt: 'newer raced session $i',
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
          newerIds.add(newer.id);
        }

        var hookCalls = 0;
        final racingRepo = LibraryRepository(
          databasePathOverride: dbPath,
          storageDirOverride: storageDir,
          databaseFactoryOverride: InterceptingDbFactory(
            databaseFactory,
            triggerOnEverySessionsQuery: true,
            onAfterSessionsQuery: (db) async {
              if (hookCalls < newerIds.length) {
                final idToEmpty = newerIds[newerIds.length - 1 - hookCalls];
                hookCalls++;
                await db.delete(
                  'images',
                  where: 'session_id = ?',
                  whereArgs: [idToEmpty],
                );
              }
            },
          ),
        );
        addTearDown(racingRepo.close);

        final latest = await racingRepo.getLatestSession(onlyWithImages: true);
        expect(latest, isNotNull);
        expect(latest!.id, older.id);
        expect(latest.images, isNotEmpty);
        expect(hookCalls, newerIds.length);
      },
    );

    test(
      'getApiCostSummary bounds today/month upper limits for both local and UTC calendars',
      () async {
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'cost_bounds.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'cost_bounds_imgs')),
        );
        addTearDown(repo.close);

        final localNow = DateTime(2026, 5, 15, 12, 0);
        await repo.recordApiCostLog(
          modelId: AppSettings.defaultApiModelId,
          resolution: '1K',
          imageCount: 1,
          estimatedUsd: 0.1,
          createdAt: DateTime(2026, 5, 15, 10, 0),
        );
        await repo.recordApiCostLog(
          modelId: AppSettings.defaultApiModelId,
          resolution: '1K',
          imageCount: 2,
          estimatedUsd: 0.2,
          createdAt: DateTime(2026, 5, 16, 10, 0),
        );
        await repo.recordApiCostLog(
          modelId: AppSettings.defaultApiModelId,
          resolution: '1K',
          imageCount: 4,
          estimatedUsd: 0.4,
          createdAt: DateTime(2026, 6, 1),
        );

        final localSummary = await repo.getApiCostSummary(now: localNow);
        expect(localSummary.todayImages, 1);
        expect(localSummary.todayUsd, closeTo(0.1, 1e-9));
        expect(localSummary.monthImages, 3);
        expect(localSummary.monthUsd, closeTo(0.3, 1e-9));
        expect(localSummary.totalImages, 7);
        expect(localSummary.totalUsd, closeTo(0.7, 1e-9));

        await repo.clearApiCostLogs();
        await repo.recordApiCostLog(
          modelId: AppSettings.defaultApiModelId,
          resolution: '1K',
          imageCount: 1,
          estimatedUsd: 0.05,
          createdAt: DateTime.utc(2026, 5, 10, 0, 10),
        );
        await repo.recordApiCostLog(
          modelId: AppSettings.defaultApiModelId,
          resolution: '1K',
          imageCount: 2,
          estimatedUsd: 0.1,
          createdAt: DateTime.utc(2026, 5, 11, 0, 10),
        );
        await repo.recordApiCostLog(
          modelId: AppSettings.defaultApiModelId,
          resolution: '1K',
          imageCount: 3,
          estimatedUsd: 0.2,
          createdAt: DateTime.utc(2026, 6, 1),
        );

        final utcSummary = await repo.getApiCostSummary(
          now: DateTime.utc(2026, 5, 10, 12, 0),
        );
        expect(utcSummary.todayImages, 1);
        expect(utcSummary.todayUsd, closeTo(0.05, 1e-9));
        expect(utcSummary.monthImages, 3);
        expect(utcSummary.monthUsd, closeTo(0.15, 1e-9));
        expect(utcSummary.totalImages, 6);
        expect(utcSummary.totalUsd, closeTo(0.35, 1e-9));
      },
    );

    test(
      'single-session exports hash the full session id so sanitized characters cannot collide',
      () async {
        final storageDir = Directory(p.join(tempDir.path, 'tag_export_imgs'));
        await storageDir.create(recursive: true);
        final source = File(p.join(storageDir.path, 'source.png'));
        await source.writeAsBytes(valid1x1Png);
        final exportDir = Directory(p.join(tempDir.path, 'tag_exports'));
        await exportDir.create();
        final repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'tag_export.db'),
          storageDirOverride: storageDir,
        );
        addTearDown(repo.close);

        final createdAt = DateTime.fromMillisecondsSinceEpoch(1234567890);
        GenerationSession makeSession(String id) {
          final record = GeneratedImageRecord(
            id: 'img_${id.hashCode}',
            sessionId: id,
            paneIndex: 0,
            filePath: source.path,
            mimeType: 'image/png',
            status: ReviewStatus.unreviewed,
            isFavorite: false,
            note: '',
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
            createdAt: createdAt,
          );
          return GenerationSession(
            id: id,
            prompt: 'tag collision check',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
            aspectRatio: '1:1',
            createdAt: createdAt,
            images: [record],
          );
        }

        for (final pair in const [
          ['abc def', 'abcdef'],
          ['@@', '##'],
        ]) {
          await deleteTempDirWithRetry(exportDir);
          await exportDir.create();
          await repo.exportSessionImages(
            session: makeSession(pair[0]),
            targetDirectoryPath: exportDir.path,
            pickedOnly: false,
          );
          await repo.exportSessionImages(
            session: makeSession(pair[1]),
            targetDirectoryPath: exportDir.path,
            pickedOnly: false,
          );
          final exportedNames =
              exportDir
                  .listSync()
                  .whereType<File>()
                  .map((f) => p.basename(f.path))
                  .toList()
                ..sort();
          expect(exportedNames, hasLength(4), reason: 'pair=$pair');
          expect(
            exportedNames.toSet(),
            hasLength(4),
            reason: 'exports must not overwrite each other: $exportedNames',
          );
        }
      },
    );
  });

  group('ImagePlatformActions.sanitizeFileName', () {
    test('handles Windows reserved names, trailing dots/spaces, and long extensions', () {
      expect(
        ImagePlatformActions.sanitizeFileName(r'../../evil\sub:name*?.png'),
        'sub_name__.png',
      );
      expect(ImagePlatformActions.sanitizeFileName('..'), 'image.png');
      expect(ImagePlatformActions.sanitizeFileName('CON.png'), '_CON.png');
      expect(ImagePlatformActions.sanitizeFileName(r'nested\aux.txt'), '_aux.txt');
      expect(ImagePlatformActions.sanitizeFileName('COM1'), '_COM1');
      expect(ImagePlatformActions.sanitizeFileName('lpt9.tar.gz'), '_lpt9.tar.gz');
      expect(ImagePlatformActions.sanitizeFileName('console.png'), 'console.png');
      expect(ImagePlatformActions.sanitizeFileName('image.png...'), 'image.png');
      expect(ImagePlatformActions.sanitizeFileName('trailing. . '), 'trailing');
      expect(ImagePlatformActions.sanitizeFileName('    ...'), 'image.png');

      final longName = '${'a' * 240}.png';
      final sanitizedLong = ImagePlatformActions.sanitizeFileName(longName);
      expect(sanitizedLong.length, 200);
      expect(sanitizedLong.endsWith('.png'), isTrue);
      expect(sanitizedLong.substring(0, 196), 'a' * 196);
    });

    test('rejects sharing an existing empty image file', () async {
      final dir = Directory.systemTemp.createTempSync('aistudio_share_empty_');
      addTearDown(() => deleteTempDirWithRetry(dir));
      final emptyFile = File(p.join(dir.path, 'empty.png'));
      await emptyFile.writeAsBytes(const []);
      var shareCalls = 0;
      final actions = ImagePlatformActions(
        shareFileLauncher: ({
          required filePath,
          required mimeType,
          String? text,
        }) async {
          shareCalls++;
        },
      );
      await expectLater(
        actions.shareImageFile(emptyFile.path, mimeType: 'image/png'),
        throwsA(isA<StateError>()),
      );
      expect(shareCalls, 0);
    });
  });

  group('GeminiApiService reference MIME validation', () {
    test(
      'rejects non-image and unsupported raw MIME types before HTTP',
      () async {
        final apiTempDir = Directory.systemTemp.createTempSync(
          'aistudio_deep_api_',
        );
        addTearDown(() => deleteTempDirWithRetry(apiTempDir));
        final source = File(p.join(apiTempDir.path, 'payload.bin'));
        await source.writeAsBytes(Uint8List.fromList([1, 2, 3, 4]));
        var httpCalls = 0;
        final service = GeminiApiService(
          httpClient: MockClient((request) async {
            httpCalls++;
            return http.Response('{}', 200);
          }),
          maxRetries: 0,
        );
        addTearDown(service.dispose);

        for (final mimeType in const [
          'text/plain',
          'application/pdf',
          'image/bmp',
        ]) {
          final result = await service.generateSingleImage(
            paneIndex: 0,
            apiKey: 'AIzaTestKey',
            modelId: 'gemini-nano-banana-2.1',
            prompt: 'unsupported mime test',
            referenceImages: [
              ReferenceImageItem(
                filePath: source.path,
                fileName: 'payload.bin',
                mimeType: mimeType,
              ),
            ],
            aspectRatio: '1:1',
          );
          expect(result.isSuccess, isFalse, reason: 'mime=$mimeType');
          expect(
            result.errorMessage,
            anyOf(contains('未対応の参照画像形式'), contains('未対応の形式')),
            reason: 'mime=$mimeType',
          );
        }
        expect(httpCalls, 0);
      },
    );
  });
}
