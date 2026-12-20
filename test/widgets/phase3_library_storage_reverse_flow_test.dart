import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/screens/home_screen.dart';
import 'package:ai_studio_multiple_builder/screens/library_screen.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/library_storage_card.dart';
import 'package:ai_studio_multiple_builder/widgets/synchronized_compare_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  group('Phase 3: Library pagination, storage cleanup, bulk export, and reverse flow', () {
    late Directory tempDir;
    late Directory storageDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('phase3_test_');
      storageDir = Directory(p.join(tempDir.path, 'generated_images'));
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'phase3.db'),
        storageDirOverride: storageDir,
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('LibraryRepository & LibraryController paginate sessions with limit and offset', () async {
      for (var i = 1; i <= 5; i++) {
        final s = await repo.createSession(
          prompt: 'Prompt #$i',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
        );
        await repo.saveImageBytes(
          sessionId: s.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
        );
      }

      final page1 = await repo.listSessions(
        onlyWithImages: true,
        limit: 2,
        offset: 0,
      );
      final page2 = await repo.listSessions(
        onlyWithImages: true,
        limit: 2,
        offset: 2,
      );
      final page3 = await repo.listSessions(
        onlyWithImages: true,
        limit: 2,
        offset: 4,
      );
      expect(page1.length, 2);
      expect(page2.length, 2);
      expect(page3.length, 1);
      expect(
        {...page1.map((s) => s.id), ...page2.map((s) => s.id), ...page3.map((s) => s.id)}.length,
        5,
      );

      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
        libraryPageSize: 2,
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      expect(ctrl.sessions.length, 2);
      expect(ctrl.hasMoreLibrarySessions, isTrue);

      await ctrl.loadMoreLibrarySessions();
      expect(ctrl.sessions.length, 4);
      expect(ctrl.hasMoreLibrarySessions, isTrue);

      await ctrl.loadMoreLibrarySessions();
      expect(ctrl.sessions.length, 5);
      expect(ctrl.hasMoreLibrarySessions, isFalse);
    });

    test('Storage stats, rejected image purge, and orphan file/folder cleanup work safely', () async {
      // Session A: 1 picked, 1 rejected -> session remains after purge
      final sA = await repo.createSession(
        prompt: 'Session A',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      final imgA1 = await repo.saveImageBytes(
        sessionId: sA.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      final imgA2 = await repo.saveImageBytes(
        sessionId: sA.id,
        paneIndex: 1,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      await repo.updateImageReview(imageId: imgA1.id, status: ReviewStatus.picked);
      await repo.updateImageReview(imageId: imgA2.id, status: ReviewStatus.rejected);

      // Session B: 1 rejected only -> session & directory removed after purge
      final sB = await repo.createSession(
        prompt: 'Session B',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      final imgB1 = await repo.saveImageBytes(
        sessionId: sB.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      await repo.updateImageReview(imageId: imgB1.id, status: ReviewStatus.rejected);

      // Orphan file & empty directory
      final orphanDir = Directory(p.join(storageDir.path, 'orphan_session'));
      await orphanDir.create(recursive: true);
      final orphanFile = File(p.join(orphanDir.path, 'stray.png'));
      await orphanFile.writeAsBytes(Uint8List(256));
      final emptyDir = Directory(p.join(storageDir.path, 'empty_dir'));
      await emptyDir.create(recursive: true);

      final beforeStats = await repo.computeStorageStats();
      expect(beforeStats.totalImageCount, 3);
      expect(beforeStats.rejectedImageCount, 2);
      expect(beforeStats.orphanFileCount, 1);
      expect(beforeStats.orphanBytes, 256);
      expect(beforeStats.emptyDirectoryCount, 1);

      final purgeRes = await repo.purgeRejectedImages();
      expect(purgeRes.deletedImages, 2);
      expect(purgeRes.deletedSessions, 1);
      expect(await repo.getSessionById(sB.id), isNull);
      final reloadedA = await repo.getSessionById(sA.id);
      expect(reloadedA?.images.map((e) => e.id).toList(), [imgA1.id]);

      final orphanRes = await repo.cleanupOrphanFiles();
      expect(orphanRes.deletedFiles, 1);
      expect(orphanRes.deletedDirectories, greaterThanOrEqualTo(2));
      expect(await orphanFile.exists(), isFalse);
      expect(await emptyDir.exists(), isFalse);

      final afterStats = await repo.computeStorageStats();
      expect(afterStats.totalImageCount, 1);
      expect(afterStats.rejectedImageCount, 0);
      expect(afterStats.orphanFileCount, 0);
      expect(afterStats.emptyDirectoryCount, 0);
    });

    test('Multi-session bulk export writes all picked images to folder and SAF', () async {
      final s1 = await repo.createSession(
        prompt: 'Batch 1',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      final rec1 = await repo.saveImageBytes(
        sessionId: s1.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      await repo.updateImageReview(imageId: rec1.id, status: ReviewStatus.picked);

      final s2 = await repo.createSession(
        prompt: 'Batch 2',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-3-pro-image',
        aspectRatio: '16:9',
      );
      final rec2 = await repo.saveImageBytes(
        sessionId: s2.id,
        paneIndex: 1,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-3-pro-image',
      );
      await repo.updateImageReview(imageId: rec2.id, status: ReviewStatus.picked);

      final loaded1 = (await repo.getSessionById(s1.id))!;
      final loaded2 = (await repo.getSessionById(s2.id))!;

      final exportDir = Directory(p.join(tempDir.path, 'bulk_out'));
      final count = await repo.exportMultipleSessionsImages(
        sessions: [loaded1, loaded2],
        targetDirectoryPath: exportDir.path,
        pickedOnly: true,
      );
      expect(count, 2);
      final exportedFiles = await exportDir.list().toList();
      // 2 images + 1 batch metadata json
      expect(exportedFiles.length, 3);

      final safFiles = <String>[];
      final safCount = await repo.exportMultipleSessionsImagesToSaf(
        sessions: [loaded1, loaded2],
        treeUri: Uri.parse('content://com.android.externalstorage/tree/primary%3AExport'),
        pickedOnly: true,
        safWriter: ({
          required treeUri,
          required fileName,
          required mimeType,
          required bytes,
        }) async {
          safFiles.add(fileName);
        },
      );
      expect(safCount, 2);
      expect(safFiles.length, 3);
    });

    test('Reverse-flow: addGeneratedImageToReferences enforces deduplication and 14-image cap, and copy/share delegates to platform service', () async {
      Uint8List? copiedBytes;
      String? sharedPath;

      final copyActions = ImagePlatformActions(
        actionKindOverride: ImagePlatformActionKind.copyToClipboard,
        clipboardImageWriter: (bytes) async {
          copiedBytes = bytes;
        },
      );
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
        imagePlatformActions: copyActions,
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final session = await repo.createSession(
        prompt: 'Ref test',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      final records = <GeneratedImageRecord>[];
      for (var i = 0; i < 15; i++) {
        records.add(
          await repo.saveImageBytes(
            sessionId: session.id,
            paneIndex: i % 4,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
          ),
        );
      }

      expect(
        ctrl.addGeneratedImageToReferences(records.first),
        AddToReferenceResult.added,
      );
      expect(
        ctrl.addGeneratedImageToReferences(records.first),
        AddToReferenceResult.duplicate,
      );
      for (var i = 1; i < 14; i++) {
        expect(
          ctrl.addGeneratedImageToReferences(records[i]),
          AddToReferenceResult.added,
        );
      }
      expect(ctrl.referenceImages.length, 14);
      expect(
        ctrl.addGeneratedImageToReferences(records[14]),
        AddToReferenceResult.limitReached,
      );

      await ctrl.copyOrShareGeneratedImage(records.first);
      expect(copiedBytes, isNotNull);
      expect(copiedBytes, equals(valid1x1Png));

      final shareCtrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
        imagePlatformActions: ImagePlatformActions(
          actionKindOverride: ImagePlatformActionKind.shareSheet,
          shareFileLauncher: ({
            required filePath,
            required mimeType,
            text,
          }) async {
            sharedPath = filePath;
          },
        ),
      );
      addTearDown(shareCtrl.dispose);
      await shareCtrl.initialize();
      await shareCtrl.copyOrShareGeneratedImage(records.first);
      expect(sharedPath, records.first.filePath);
    });

    testWidgets('Session restore populates workspace prompt, skips deleted references, and switches HomeScreen back to Workspace tab', (tester) async {
      late File existingRefFile;
      late String missingRefPath;
      late WorkspaceController ctrl;

      await tester.runAsync(() async {
        existingRefFile = File(p.join(tempDir.path, 'existing_ref.png'));
        await existingRefFile.writeAsBytes(valid1x1Png);
        missingRefPath = p.join(tempDir.path, 'deleted_ref.png');

        final savedSession = await repo.createSession(
          prompt: 'Restored Neon Shinjuku Street',
          referenceImagePaths: [existingRefFile.path, missingRefPath],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-3-pro-image',
          aspectRatio: '16:9',
        );
        await repo.saveImageBytes(
          sessionId: savedSession.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-3-pro-image',
        );

        ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        await ctrl.initialize();
        ctrl.setMode(WorkspaceMode.api);
      });
      addTearDown(ctrl.dispose);

      await tester.binding.setSurfaceSize(const Size(1200, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(MaterialApp(home: HomeScreen(controller: ctrl)));
      await tester.pumpAndSettle();

      // Navigate to Library tab (index 1 on NavigationRail)
      await tester.tap(find.text('画像ライブラリ'));
      await tester.pumpAndSettle();
      expect(find.text('Restored Neon Shinjuku Street'), findsOneWidget);

      // Tap 復元 button on the session card in LibraryScreen UI
      await tester.tap(find.text('復元'));
      await tester.pump();
      for (var i = 0; i < 60 && ctrl.workspaceNavigationSeq == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(
        ctrl.workspaceNavigationSeq,
        1,
        reason: 'notice=${ctrl.lastGlobalNotice} refLen=${ctrl.referenceImages.length} mode=${ctrl.mode}',
      );
      expect(
        find.byType(CircularProgressIndicator, skipOffstage: false),
        findsNothing,
      );
      await tester.pumpAndSettle();

      // Verify state restored & skipped missing reference reported
      expect(ctrl.mode, WorkspaceMode.api);
      expect(ctrl.settings.apiModelId, 'gemini-3-pro-image');
      expect(ctrl.settings.aspectRatio, '16:9');
      expect(ctrl.referenceImages.length, 1);
      expect(ctrl.referenceImages.first.filePath, existingRefFile.path);
      expect(ctrl.lastGlobalNotice, contains('移動・削除済みの参照画像 1 枚をスキップ'));

      // Verify HomeScreen switched back to Workspace tab and TextField holds restored prompt
      final promptFields = tester.widgetList<TextField>(find.byType(TextField));
      expect(
        promptFields.any((tf) => tf.controller?.text == 'Restored Neon Shinjuku Street'),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('LibraryScreen supports pagination button and SynchronizedCompareView exposes restore & add-to-reference', (tester) async {
      late WorkspaceController ctrl;
      await tester.runAsync(() async {
        for (var i = 1; i <= 3; i++) {
          final s = await repo.createSession(
            prompt: 'Paginated Batch $i',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
            aspectRatio: '1:1',
          );
          await repo.saveImageBytes(
            sessionId: s.id,
            paneIndex: 0,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
          );
        }

        ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
          libraryPageSize: 2,
        );
        await ctrl.initialize();
      });
      addTearDown(ctrl.dispose);

      await tester.binding.setSurfaceSize(const Size(1200, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LibraryScreen(controller: ctrl)),
        ),
      );
      await tester.pumpAndSettle();

      expect(ctrl.sessions.length, 2);
      expect(find.text('さらに読み込む'), findsOneWidget);

      await tester.tap(find.text('さらに読み込む'));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (ctrl.sessions.length == 3 && !ctrl.isLoadingMoreLibrarySessions) {
          break;
        }
      }
      await tester.pumpAndSettle();
      expect(ctrl.sessions.length, 3);
      expect(find.text('さらに読み込む'), findsNothing);

      // Test SynchronizedCompareView add-to-reference button
      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: ctrl.sessions.first.id,
            controller: ctrl,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('ワークスペースへ復元'), findsOneWidget);
      expect(find.byTooltip('参照画像に追加'), findsOneWidget);

      await tester.tap(find.byTooltip('参照画像に追加'));
      await tester.pumpAndSettle();
      expect(ctrl.referenceImages.length, 1);
    });

    testWidgets('LibraryScreen bulk selection export and storage cleanup dialog work end-to-end', (tester) async {
      late GenerationSession s1;
      late WorkspaceController ctrl;
      await tester.runAsync(() async {
        s1 = await repo.createSession(
          prompt: 'Export Session 1',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
        );
        final img1 = await repo.saveImageBytes(
          sessionId: s1.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
        );
        await repo.updateImageReview(imageId: img1.id, status: ReviewStatus.picked);

        final s2 = await repo.createSession(
          prompt: 'Rejected Session 2',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
        );
        final img2 = await repo.saveImageBytes(
          sessionId: s2.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
        );
        await repo.updateImageReview(imageId: img2.id, status: ReviewStatus.rejected);

        ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        await ctrl.initialize();
      });
      addTearDown(ctrl.dispose);

      final outDir = Directory(p.join(tempDir.path, 'ui_bulk_export'));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryScreen(
              controller: ctrl,
              pickDirectoryOverride: ({String? dialogTitle}) async =>
                  Uri.directory(outDir.path),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Enter selection mode, select all, and export picked images.
      await tester.tap(find.byTooltip('複数選択モード'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('表示中をすべて選択'));
      await tester.pumpAndSettle();
      expect(find.text('選択中: 2件'), findsOneWidget);

      await tester.tap(find.text('採用画像を書き出し'));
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

      late List<FileSystemEntity> exportedFiles;
      await tester.runAsync(() async {
        expect(await outDir.exists(), isTrue);
        exportedFiles = await outDir.list().toList();
      });
      expect(exportedFiles.length, 2); // 1 picked image + 1 metadata JSON

      // Open Storage Management dialog and purge rejected images.
      await tester.tap(find.byTooltip('ストレージ使用量と整理'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.textContaining('却下画像を一括削除 (1枚)').evaluate().isNotEmpty) {
          break;
        }
      }

      expect(find.textContaining('却下画像を一括削除 (1枚)'), findsOneWidget);
      await tester.tap(find.textContaining('却下画像を一括削除 (1枚)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('一括削除'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (ctrl.sessions.length == 1 && !ctrl.isRefreshingLibrary) {
          break;
        }
      }
      await tester.pumpAndSettle();

      expect(ctrl.sessions.length, 1);
      expect(ctrl.sessions.first.id, s1.id);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'LibraryStorageCard reloads and discards stale stats when controller changes',
      (tester) async {
        final gate1 = Completer<LibraryStorageStats>();
        late Directory d;
        late _StubStorageRepo repo1;
        late _StubStorageRepo repo2;
        late WorkspaceController c1;
        late WorkspaceController c2;

        await tester.runAsync(() async {
          d = await Directory.systemTemp.createTemp('p3_storage_swap_');
          repo1 = _StubStorageRepo(
            databasePathOverride: p.join(d.path, 'r1.db'),
            storageDirOverride: Directory(p.join(d.path, 'i1')),
            onComputeStats: () => gate1.future,
          );
          repo2 = _StubStorageRepo(
            databasePathOverride: p.join(d.path, 'r2.db'),
            storageDirOverride: Directory(p.join(d.path, 'i2')),
            onComputeStats: () async => const LibraryStorageStats(
              totalBytes: 3072,
              totalImageCount: 3,
              sessionCount: 1,
              rejectedImageCount: 0,
              rejectedBytes: 0,
              orphanFileCount: 0,
              orphanBytes: 0,
              emptyDirectoryCount: 0,
            ),
          );
          c1 = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo1,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          c2 = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo2,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await c1.initialize();
          await c2.initialize();
        });
        addTearDown(() async {
          if (!gate1.isCompleted) {
            gate1.complete(
              const LibraryStorageStats(
                totalBytes: 0,
                totalImageCount: 0,
                sessionCount: 0,
                rejectedImageCount: 0,
                rejectedBytes: 0,
                orphanFileCount: 0,
                orphanBytes: 0,
                emptyDirectoryCount: 0,
              ),
            );
          }
          c1.dispose();
          c2.dispose();
          await tester.runAsync(() async {
            await repo1.close();
            await repo2.close();
            await deleteTempDirWithRetry(d);
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: LibraryStorageCard(controller: c1)),
          ),
        );
        await tester.pump();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: LibraryStorageCard(controller: c2)),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.textContaining('3枚').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.textContaining('3枚'), findsWidgets);

        gate1.complete(
          const LibraryStorageStats(
            totalBytes: 88000,
            totalImageCount: 88,
            sessionCount: 10,
            rejectedImageCount: 5,
            rejectedBytes: 5000,
            orphanFileCount: 0,
            orphanBytes: 0,
            emptyDirectoryCount: 0,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('88枚'), findsNothing);
        expect(find.textContaining('3枚'), findsWidgets);
      },
    );
  });
}

class _StubStorageRepo extends LibraryRepository {
  _StubStorageRepo({
    required super.databasePathOverride,
    required super.storageDirOverride,
    required this.onComputeStats,
  });

  final Future<LibraryStorageStats> Function() onComputeStats;

  @override
  Future<LibraryStorageStats> computeStorageStats({
    Set<String> protectedSessionIds = const {},
  }) =>
      onComputeStats();
}
