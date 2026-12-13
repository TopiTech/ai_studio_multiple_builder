import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/services/ai_studio_js_bridge.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 2: JS asset bundle preload and fine-grained sub-controllers', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('phase2_test_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'phase2.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('AiStudioJsBridge.preloadAssets loads all 4 external JS assets via rootBundle', () async {
      AiStudioJsBridge.clearAssetCacheForTesting();
      await AiStudioJsBridge.preloadAssets();

      final broadcast = AiStudioJsBridge.buildBroadcastScript(
        prompt: 'asset bundle test',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(broadcast, contains('aiStudioBroadcast'));
      expect(broadcast, contains('asset bundle test'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 1,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('aiStudioInstallImageObserver'));

      final runSettings = AiStudioJsBridge.buildApplyRunSettingsScript(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
      );
      expect(runSettings, contains('aiStudioApplyRunSettings'));

      final statusCheck = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: SelectorConfig.defaults,
      );
      expect(statusCheck, contains('aiStudioCheckPaneStatus'));
    });

    test('JS bridge assets enforce visibility, disabled, mime, and post-submit reset guards', () async {
      AiStudioJsBridge.clearAssetCacheForTesting();
      await AiStudioJsBridge.preloadAssets();

      final broadcast = AiStudioJsBridge.buildBroadcastFunctionBody(
        prompt: 'guard check',
        referenceFiles: const [],
        selectors: SelectorConfig.defaults,
        autoSubmit: true,
      );
      expect(broadcast, contains('if (!el || !el.isConnected) return false;'));
      expect(broadcast, contains('if (!report.submitted) {\n        window.__aiStudioMultiLastSubmitAt = null;\n      }'));
      expect(broadcast, contains('const safePayload = payload && typeof payload === \'object\' ? payload : {};'));

      final observer = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: 0,
        selectors: SelectorConfig.defaults,
      );
      expect(observer, contains('blob.size === 0 || blob.size > 50 * 1024 * 1024'));
      expect(observer, contains('b64.length > 68 * 1024 * 1024'));
      expect(observer, contains('prunePendingLoads()'));
      expect(observer, contains('window.__aiStudioMultiPendingLoads.delete(img);'));

      final runSettings = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: SelectorConfig.defaults,
        resolution: '2K',
      );
      expect(
        runSettings,
        contains("if (tag === 'MAT-BUTTON-TOGGLE-GROUP' || role === 'radiogroup') {\n      if (isControlDisabled(ctrl)) return { status: 'disabled' };"),
      );
      expect(
        runSettings,
        contains('const visiblePanel = findFirstVisible('),
      );
      expect(
        runSettings,
        contains('const isNumericAlias = /^\\d+\$/.test(a);'),
      );
    });

    test('LibraryController, HeadlessBatchController, and WebViewCoordinator fire isolated notifications', () async {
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

      var libraryTicks = 0;
      var headlessTicks = 0;
      var webViewTicks = 0;
      var workspaceTicks = 0;

      controller.library.addListener(() => libraryTicks++);
      controller.headlessBatch.addListener(() => headlessTicks++);
      controller.webView.addListener(() => webViewTicks++);
      controller.addListener(() => workspaceTicks++);

      controller.setHeadlessAutoBatchTargetCount(16);
      expect(headlessTicks, 1);
      expect(libraryTicks, 0);
      expect(webViewTicks, 0);
      expect(workspaceTicks, 1);

      controller.updateWebPaneLoading(0, true, url: 'https://aistudio.google.com/prompts/new_chat');
      expect(webViewTicks, 1);
      expect(headlessTicks, 1);
      expect(libraryTicks, 0);
      expect(workspaceTicks, 2);

      await controller.setLibraryFilters(searchQuery: 'cyberpunk');
      expect(libraryTicks, greaterThanOrEqualTo(1));
      expect(headlessTicks, 1);
      expect(webViewTicks, 1);
    });

    test('LibraryController.loadSessionById retries past stale cache when a concurrent mutation commits during DB read', () async {
      final spyRepo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'lib_retry.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'lib_retry_imgs')),
      );
      addTearDown(spyRepo.close);

      final library = LibraryController(repository: spyRepo);
      addTearDown(library.dispose);

      // Seed session with 0 images into both DB and LibraryController's in-memory cache.
      final session = await library.createSession(
        prompt: 'stale cache race',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      expect(library.findSessionById(session.id)?.images, isEmpty);

      // Intercept first getSessionById so a concurrent persistImageBytes bumps _libraryMutationSeq mid-flight.
      final gate = Completer<void>();
      spyRepo.getSessionByIdGate = gate;

      final loadFuture = library.loadSessionById(session.id);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Commit an image while loadSessionById is waiting inside attempt 0, bumping _libraryMutationSeq.
      await library.persistImageBytes(
        sessionId: session.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      spyRepo.getSessionByIdGate = null;
      gate.complete();

      final loaded = await loadFuture;
      expect(loaded, isNotNull);
      expect(loaded!.images, hasLength(1));
      expect(library.findSessionById(session.id)?.images, hasLength(1));
    });

    test('LibraryController.loadMoreSessions discards stale results when refreshLibrary runs mid-load', () async {
      final spyRepo = Unit2AuditRepository(
        databasePathOverride: p.join(tempDir.path, 'lib_load_more.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'lib_load_more_imgs')),
      );
      addTearDown(spyRepo.close);

      final library = LibraryController(repository: spyRepo, pageSize: 1);
      addTearDown(library.dispose);

      // Create 3 sessions (1 image each) with distinct timestamps so ordering is deterministic.
      final sessionIds = <String>[];
      for (var i = 0; i < 3; i++) {
        final s = await library.createSession(
          prompt: 'session_$i',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
        );
        await library.persistImageBytes(
          sessionId: s.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
        );
        sessionIds.add(s.id);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      await library.refreshLibrary();
      expect(library.sessions, hasLength(1));
      expect(library.hasMoreSessions, isTrue);

      // Hold the page-2 listSessions query inside loadMoreSessions, then trigger refreshLibrary.
      final gate = Completer<void>();
      spyRepo.listSessionsGate = gate;
      final loadMoreFuture = library.loadMoreSessions();
      await Future<void>.delayed(const Duration(milliseconds: 10));

      spyRepo.listSessionsGate = null;
      // Delete the 2nd session before refreshing so the refreshed list changes.
      await library.deleteSession(sessionIds[1]);
      gate.complete();
      await loadMoreFuture;

      // Refresh kept only remaining sessions (session 2 and 0); stale loadMore must not append session_1 back.
      expect(library.sessions.any((s) => s.id == sessionIds[1]), isFalse);
      expect(library.sessions, hasLength(1));
      expect(library.isLoadingMore, isFalse);
    });

    test('LibraryController blocks loadSessionById, recordSavedImage, and loadMoreSessions while session is mid-deletion', () async {
      final gatedRepo = _MidDeletionRepo(
        databasePathOverride: p.join(tempDir.path, 'mid_del.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'mid_del_imgs')),
      );
      addTearDown(gatedRepo.close);

      final library = LibraryController(repository: gatedRepo, pageSize: 1);
      addTearDown(library.dispose);

      final s1 = await library.createSession(
        prompt: 'first',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      final rec1 = await library.persistImageBytes(
        sessionId: s1.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final s2 = await library.createSession(
        prompt: 'second',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      await library.persistImageBytes(
        sessionId: s2.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );

      await library.refreshLibrary();
      expect(library.sessions.map((s) => s.id), [s2.id]);
      expect(library.hasMoreSessions, isTrue);

      gatedRepo.listSessionsGate = Completer<void>();
      final loadMoreFuture = library.loadMoreSessions();
      await Future<void>.delayed(const Duration(milliseconds: 10));

      gatedRepo.deleteGate = Completer<void>();
      final deleteFuture = library.deleteSession(s1.id);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Mid-deletion guards: loadSessionById and recordSavedImage must ignore s1.
      expect(await library.loadSessionById(s1.id), isNull);
      library.recordSavedImage(s1.id, rec1);
      expect(library.findSessionById(s1.id)?.images, isEmpty);

      // Even if loadMoreSessions completes (before mutationSeq mismatch or if racing),
      // mid-deletion guard skips adding s1.
      gatedRepo.listSessionsGate!.complete();
      await loadMoreFuture;
      expect(library.sessions.any((s) => s.id == s1.id), isFalse);

      gatedRepo.deleteGate!.complete();
      await deleteFuture;
    });

    test('LibraryController.deleteSession keeps session intact when DB delete fails before removal', () async {
      final dbFailRepo = _DbFailDeleteRepo(
        databasePathOverride: p.join(tempDir.path, 'dbfail.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'dbfail_imgs')),
      );
      addTearDown(dbFailRepo.close);
      final library = LibraryController(repository: dbFailRepo);
      addTearDown(library.dispose);

      final s1 = await library.createSession(
        prompt: 'keep me',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      await library.persistImageBytes(
        sessionId: s1.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      await library.refreshLibrary();
      expect(library.sessions.map((s) => s.id), [s1.id]);

      await expectLater(
        library.deleteSession(s1.id),
        throwsA(isA<StateError>()),
      );
      // Session was NOT deleted in DB, so it must remain visible and un-blacklisted.
      expect(library.isSessionDeleted(s1.id), isFalse);
      expect(library.sessions.map((s) => s.id), [s1.id]);
      expect(library.findSessionById(s1.id), isNotNull);
    });

    test('LibraryRepository SAF export streams from file path and rolls back on mid-batch error', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel(
        'com.topitech.ai_studio_multiple_builder/saf_export',
      );
      final writtenFiles = <String>[];
      final deletedUris = <String>[];
      var writeCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
            if (call.method == 'writeFileToTree') {
              writeCalls++;
              final args = Map<Object?, Object?>.from(call.arguments as Map);
              final fileName = args['fileName'] as String;
              final srcPath = args['sourceFilePath'] as String;
              expect(File(srcPath).existsSync(), isTrue);
              if (writeCalls == 2) {
                throw PlatformException(code: 'DISK_FULL', message: 'No space');
              }
              writtenFiles.add(fileName);
              return 'content://tree/doc/$writeCalls';
            }
            if (call.method == 'deleteDocument') {
              final args = Map<Object?, Object?>.from(call.arguments as Map);
              deletedUris.add(args['documentUri'] as String);
              return true;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final safRepo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'saf_rollback.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'saf_rollback_imgs')),
      );
      addTearDown(safRepo.close);

      final s = await safRepo.createSession(
        prompt: 'saf rollback',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );
      await safRepo.saveImageBytes(
        sessionId: s.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      await safRepo.saveImageBytes(
        sessionId: s.id,
        paneIndex: 1,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
      );
      final loaded = (await safRepo.getSessionById(s.id))!;

      await expectLater(
        safRepo.exportSessionImagesToSaf(
          session: loaded,
          treeUri: Uri.parse('content://com.android.externalstorage.documents/tree/primary%3ADownload'),
          pickedOnly: false,
        ),
        throwsA(isA<PlatformException>()),
      );
      expect(writtenFiles.length, 1);
      expect(deletedUris, ['content://tree/doc/1']);
    });

    test('Batch4: LibraryController.deleteSession deduplicates concurrent calls for the same sessionId', () async {
      final gatedRepo = _MidDeletionRepo(
        databasePathOverride: p.join(tempDir.path, 'dedup_del.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'dedup_del_imgs')),
      );
      addTearDown(gatedRepo.close);

      final library = LibraryController(repository: gatedRepo);
      addTearDown(library.dispose);

      final s = await library.createSession(
        prompt: 'dedup delete',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-nano-banana-3',
        aspectRatio: '1:1',
      );

      final gate = Completer<void>();
      gatedRepo.deleteGate = gate;

      final f1 = library.deleteSession(s.id);
      final f2 = library.deleteSession(s.id);
      expect(identical(f1, f2), isTrue);
      expect(library.isSessionDeleted(s.id), isTrue);

      gate.complete();
      await Future.wait([f1, f2]);
      expect(library.isSessionDeleted(s.id), isTrue);
    });

    test('Batch4: WebViewCoordinator notifies on broadcast early return, syncs latestCapturedImage on review/purge, and defers notify when unregisterWebController notify=false', () async {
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

      // 1. broadcastToWebviews early return notifies WebViewCoordinator listeners.
      var webViewTicks = 0;
      controller.webView.addListener(() => webViewTicks++);
      await controller.broadcastPromptAndImages(prompt: 'uninitialized panes');
      expect(webViewTicks, greaterThanOrEqualTo(1));
      expect(controller.paneStates[0].lastStatusMessage, 'WebView 未初期化');

      // 2. updateImageReview updates latestCapturedImage and purgeRejectedLibraryImages clears it.
      final largeBytes = Uint8List(2048)
        ..setRange(0, valid1x1Png.length, valid1x1Png);
      await controller.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: base64Encode(largeBytes),
        mimeType: 'image/png',
      );
      final capturedId = controller.latestCapturedImage!.record.id;
      await controller.updateImageReview(
        imageId: capturedId,
        status: ReviewStatus.rejected,
        isFavorite: true,
        note: 'updated note',
      );
      expect(controller.latestCapturedImage?.record.status, ReviewStatus.rejected);
      expect(controller.latestCapturedImage?.record.isFavorite, isTrue);
      expect(controller.latestCapturedImage?.record.note, 'updated note');

      await controller.purgeRejectedLibraryImages();
      expect(controller.latestCapturedImage, isNull);

      // 3. unregisterWebController(notify: false) does not notify synchronously.
      final fakeCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
        ),
      );
      controller.registerWebController(0, fakeCtrl);
      controller.updateWebPaneLoading(0, true, url: 'https://aistudio.google.com/prompts/new_chat');
      final ticksBefore = webViewTicks;
      controller.unregisterWebController(0, fakeCtrl, notify: false);
      expect(controller.paneStates[0].isWebLoading, isFalse);
      expect(webViewTicks, ticksBefore);
      await Future<void>.delayed(Duration.zero);
      expect(webViewTicks, ticksBefore + 1);
    });
  });
}

class _DbFailDeleteRepo extends LibraryRepository {
  _DbFailDeleteRepo({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  @override
  Future<void> deleteSession(String sessionId) async {
    throw StateError('Simulated DB lock before delete');
  }
}

class _MidDeletionRepo extends Unit2AuditRepository {
  _MidDeletionRepo({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? deleteGate;

  @override
  Future<void> deleteSession(String sessionId) async {
    final gate = deleteGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    await super.deleteSession(sessionId);
  }
}
