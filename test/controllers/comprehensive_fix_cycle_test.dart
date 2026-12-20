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
import 'package:ai_studio_multiple_builder/widgets/api_advanced_params_dialog.dart';
import 'package:ai_studio_multiple_builder/widgets/generation_settings_bar.dart';
import 'package:ai_studio_multiple_builder/widgets/image_export_actions.dart';
import 'package:ai_studio_multiple_builder/widgets/master_prompt_bar.dart';
import 'package:ai_studio_multiple_builder/widgets/pane_override_dialog.dart';
import 'package:ai_studio_multiple_builder/widgets/synchronized_compare_view.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

class _ThrowingLoadSettingsService extends SettingsService {
  @override
  Future<AppSettings> load() async {
    throw StateError('Simulated settings load failure');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Autonomous fix cycle regressions (ISSUE-09 .. ISSUE-16)', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await AiStudioJsBridge.preloadAssets();
      tempDir = await Directory.systemTemp.createTemp('fix_cycle_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'fix_cycle.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('ISSUE-09: PromptVariationUtils.assignPromptsToPanes honors startOffset across rounds', () {
      const template = '{v1|v2|v3|v4|v5|v6} cat';
      final round1 = PromptVariationUtils.assignPromptsToPanes(
        template: template,
        targets: const [0, 1, 2, 3],
        enabled: true,
        startOffset: 0,
      );
      final round2 = PromptVariationUtils.assignPromptsToPanes(
        template: template,
        targets: const [0, 1],
        enabled: true,
        startOffset: 4,
      );
      expect(round1, {0: 'v1 cat', 1: 'v2 cat', 2: 'v3 cat', 3: 'v4 cat'});
      expect(round2, {0: 'v5 cat', 1: 'v6 cat'});
    });

    test('ISSUE-09: startApiAutoBatch advances variation offset across rounds', () async {
      final seenPrompts = <String>[];
      final mockClient = MockClient((request) async {
        final decoded = jsonDecode(request.body) as Map<String, dynamic>;
        final contents = decoded['contents'] as List<dynamic>;
        final parts = (contents.first as Map<String, dynamic>)['parts'] as List<dynamic>;
        seenPrompts.add((parts.first as Map<String, dynamic>)['text'] as String);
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

      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(httpClient: mockClient, maxRetries: 0),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.updateSettings(
        ctrl.settings.copyWith(
          defaultMode: WorkspaceMode.api,
          defaultLayout: PaneLayout.dual,
          geminiApiKey: 'AIzaValidKey',
        ),
      );
      ctrl.setMode(WorkspaceMode.api);
      ctrl.setLayout(PaneLayout.dual);
      ctrl.setPromptVariationMode(true);

      await ctrl.startApiAutoBatch(
        prompt: '{one|two|three|four} bird',
        targetCount: 4,
      );

      expect(
        seenPrompts.toSet(),
        {'one bird', 'two bird', 'three bird', 'four bird'},
      );
    });

    test('ISSUE-09: startHeadlessAutoBatch expands prompt variations per pane', () async {
      final sentBodies = <int, List<String>>{0: [], 1: []};
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.setWebViewContentMode(WebViewContentMode.image);
      await ctrl.setHeadlessMode(true);
      // Select only panes 0 and 1.
      ctrl.toggleTargetPane(2);
      ctrl.toggleTargetPane(3);
      ctrl.setPromptVariationMode(true);

      for (var i = 0; i < 2; i++) {
        final paneIdx = i;
        final fakeWeb = InAppWebViewController.fromPlatform(
          platform: FakePlatformInAppWebViewController(
            url: WebUri(ctrl.webView.targetUrlForPane(paneIdx)),
            onCallAsyncJavaScriptWithArgs: (body, args, _) async {
              if (body.contains('aiStudioBroadcast(')) {
                sentBodies[paneIdx]!.add(jsonEncode(args));
                // Immediately report a captured image so the round completes.
                unawaited(
                  Future<void>.microtask(() async {
                    await ctrl.handleWebviewCapturedImage(
                      paneIndex: paneIdx,
                      base64Data: base64Encode(valid1x1Png),
                      mimeType: 'image/png',
                      isAutoCapture: true,
                      remainingInBatch: 0,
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
                  error: null,
                );
              }
              if (body.contains('aiStudioCheckPaneStatus(')) {
                return CallAsyncJavaScriptResult(
                  value: jsonEncode({
                    'isGenerating': false,
                    'isCapturing': false,
                    'uncapturedCount': 0,
                    'inFlightCount': 0,
                    'capturedSinceSubmit': 1,
                    'batchSettled': true,
                    'rateLimited': false,
                    'errorText': null,
                    'imageCount': 1,
                  }),
                  error: null,
                );
              }
              return CallAsyncJavaScriptResult(
                value: jsonEncode(<String, Object?>{
                  'panelFound': true,
                  'results': <String, Object?>{},
                }),
                error: null,
              );
            },
          ),
        );
        ctrl.registerWebController(paneIdx, fakeWeb);
        ctrl.updateWebPaneLoading(
          paneIdx,
          false,
          url: ctrl.webView.targetUrlForPane(paneIdx),
        );
      }

      await ctrl.startHeadlessAutoBatch(
        prompt: '{red|blue} apple',
        targetCount: 2,
        pollIntervalMs: 20,
        roundTimeoutMs: 2000,
        postResetDelayMs: 0,
      );

      expect(sentBodies[0], hasLength(1));
      expect(sentBodies[1], hasLength(1));
      expect(sentBodies[0]!.single, contains('"prompt":"red apple"'));
      expect(sentBodies[1]!.single, contains('"prompt":"blue apple"'));
    });

    test('ISSUE-10: pasteReferenceImagesFromClipboard guards re-entrancy and supports silentOnError', () async {
      final readGate = Completer<Uint8List?>();
      var imageReadCalls = 0;

      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
        imagePlatformActions: ImagePlatformActions(
          clipboardFilesReader: () async => const [],
          clipboardImageReader: () {
            imageReadCalls++;
            return readGate.future;
          },
        ),
        tempDirectoryProvider: () => tempDir,
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final f1 = ctrl.pasteReferenceImagesFromClipboard();
      final f2 = ctrl.pasteReferenceImagesFromClipboard();
      readGate.complete(valid1x1Png);
      final r1 = await f1;
      final r2 = await f2;
      expect(imageReadCalls, 1);
      expect(r1.addedCount, 1);
      expect(r2.addedCount, 0);
      expect(ctrl.referenceImages, hasLength(1));

      // Silent error mode should not set global notice.
      final errCtrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
        imagePlatformActions: ImagePlatformActions(
          clipboardFilesReader: () async => throw StateError('Clipboard locked'),
        ),
      );
      addTearDown(errCtrl.dispose);
      await errCtrl.initialize();
      errCtrl.clearGlobalNotice();

      final silentRes = await errCtrl.pasteReferenceImagesFromClipboard(
        silentOnError: true,
      );
      expect(silentRes.addedCount, 0);
      expect(silentRes.notice, isNull);
      expect(errCtrl.lastGlobalNotice, isNull);
    });

    test('ISSUE-11: WorkspaceController.initialize uses platform default UA on settings load error', () async {
      final ctrl = WorkspaceController(
        settingsService: _ThrowingLoadSettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      expect(
        ctrl.settings.userAgentPreset,
        AppSettings.defaultUserAgentPresetForPlatform(),
      );
    });

    test('ISSUE-12: startApiAutoBatch blocks unbounded run when custom model is combined with maxCostUsd', () async {
      var httpCalls = 0;
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async {
            httpCalls++;
            return http.Response('{}', 200);
          }),
          maxRetries: 0,
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.updateSettings(
        ctrl.settings.copyWith(
          defaultMode: WorkspaceMode.api,
          geminiApiKey: 'AIzaValidKey',
          customApiModelId: 'custom-unpriced-image-model',
        ),
      );
      ctrl.setMode(WorkspaceMode.api);

      await ctrl.startApiAutoBatch(
        prompt: 'cost guard test',
        targetCount: 4,
        maxCostUsd: 1.0,
      );

      expect(httpCalls, 0);
      expect(ctrl.lastGlobalNotice, contains('カスタムモデルは概算単価が不明'));
    });

    testWidgets('ISSUE-13: MasterPromptBar restores autoSubmit when Advanced Mode is disabled', (tester) async {
      final broadcastPayloads = <String>[];
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await tester.runAsync(() async {
        await ctrl.initialize();
        await ctrl.setAdvancedMode(true);
      });
      ctrl.setLayout(PaneLayout.single);
      final fakeWeb = InAppWebViewController.fromPlatform(
        platform: FakePlatformInAppWebViewController(
          url: WebUri(ctrl.activeAiStudioUrl),
          onCallAsyncJavaScriptWithArgs: (body, args, _) async {
            broadcastPayloads.add(jsonEncode(args));
            return CallAsyncJavaScriptResult(
              value: jsonEncode({
                'filesInjected': 0,
                'promptInjected': true,
                'submitted': true,
                'submitMethod': 'button.click',
                'rateLimited': false,
                'error': null,
              }),
              error: null,
            );
          },
        ),
      );
      ctrl.registerWebController(0, fakeWeb);
      ctrl.updateWebPaneLoading(0, false, url: ctrl.activeAiStudioUrl);

      final promptCtrl = TextEditingController(text: 'hello world');
      addTearDown(promptCtrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: ctrl,
              builder: (_, _) => MasterPromptBar(
                controller: ctrl,
                promptController: promptCtrl,
                onOpenSettings: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Turn OFF auto-submit in Advanced Mode.
      await tester.tap(find.text('自動送信'));
      await tester.pumpAndSettle();

      // Disable Advanced Mode: chip disappears, effective autoSubmit must revert to true.
      await tester.runAsync(() => ctrl.setAdvancedMode(false));
      await tester.pumpAndSettle();
      expect(find.text('自動送信'), findsNothing);

      await tester.tap(find.text('一斉送信'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();

      expect(broadcastPayloads, hasLength(1));
      expect(broadcastPayloads.single, contains('"autoSubmit":true'));
    });

    testWidgets('ISSUE-14: GenerationSettingsBar and ApiAdvancedParamsDialog guard against single-pane regeneration', (tester) async {
      final apiGate = Completer<http.Response>();
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) => apiGate.future),
          maxRetries: 0,
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(() {
        if (!apiGate.isCompleted) {
          apiGate.complete(http.Response('{}', 500));
        }
        ctrl.dispose();
      });
      await tester.runAsync(() async {
        await ctrl.initialize();
        await ctrl.updateSettings(
          ctrl.settings.copyWith(
            defaultMode: WorkspaceMode.api,
            advancedMode: true,
            geminiApiKey: 'AIzaValidKey',
          ),
        );
      });
      ctrl.setMode(WorkspaceMode.api);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                GenerationSettingsBar(controller: ctrl),
                Builder(
                  builder: (ctx) => TextButton(
                    onPressed: () => showApiAdvancedParamsDialog(
                      ctx,
                      controller: ctrl,
                    ),
                    child: const Text('open_adv_dialog'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open dialog before regeneration starts, then start single-pane regen.
      await tester.tap(find.text('open_adv_dialog'));
      await tester.pumpAndSettle();

      late Future<void> regenFuture;
      await tester.runAsync(() async {
        regenFuture = ctrl.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'in flight',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      expect(ctrl.hasActiveApiGeneration, isTrue);

      // Saving inside dialog while single-pane regen is active must be blocked.
      await tester.tap(find.byKey(const ValueKey('api_advanced_params_save_button')));
      await tester.pump();
      expect(find.textContaining('詳細パラメータを変更できません'), findsOneWidget);

      // Close dialog and verify GenerationSettingsBar button is disabled.
      await tester.tap(find.text('キャンセル'));
      await tester.pumpAndSettle();
      final advBtn = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('api_advanced_params_button')),
      );
      expect(advBtn.onPressed, isNull);

      ctrl.cancelApiGeneration();
      if (!apiGate.isCompleted) {
        apiGate.complete(http.Response('{}', 500));
      }
      await tester.runAsync(() => regenFuture);
    });

    testWidgets('ISSUE-15: PaneOverrideDialog shows custom API base model label and exportMultipleSessions reports accurate session count', (tester) async {
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await tester.runAsync(() async {
        await ctrl.initialize();
        await ctrl.updateSettings(
          ctrl.settings.copyWith(
            defaultMode: WorkspaceMode.api,
            customApiModelId: 'my-custom-img-v1',
          ),
        );
      });
      ctrl.setMode(WorkspaceMode.api);

      late GenerationSession sWithPicked;
      late GenerationSession sWithoutPicked;
      await tester.runAsync(() async {
        sWithPicked = await repo.createSession(
          prompt: 'picked',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'my-custom-img-v1',
          aspectRatio: '1:1',
        );
        final rec = await repo.saveImageBytes(
          sessionId: sWithPicked.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'my-custom-img-v1',
        );
        await repo.updateImageReview(
          imageId: rec.id,
          status: ReviewStatus.picked,
        );
        sWithoutPicked = await repo.createSession(
          prompt: 'unpicked',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'my-custom-img-v1',
          aspectRatio: '1:1',
        );
        await repo.saveImageBytes(
          sessionId: sWithoutPicked.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'my-custom-img-v1',
        );
        await ctrl.refreshLibrary();
      });

      final exportDir = Directory(p.join(tempDir.path, 'bulk_out'));
      late BuildContext capturedCtx;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                capturedCtx = ctx;
                return Column(
                  children: [
                    TextButton(
                      onPressed: () => showPaneOverrideDialog(
                        ctx,
                        controller: ctrl,
                        paneIndex: 0,
                      ),
                      child: const Text('open_override'),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('open_override'));
      await tester.pumpAndSettle();
      expect(find.text('共通設定 (カスタム: my-custom-img-v1)'), findsOneWidget);
      expect(find.text('共通設定 (モデル既定)'), findsNWidgets(2));
      await tester.tap(find.text('キャンセル'));
      await tester.pumpAndSettle();

      final exportedCount = await tester.runAsync(
        () => exportMultipleSessionsWithPicker(
          capturedCtx,
          ctrl,
          ctrl.sessions,
          pickedOnly: true,
          pickDirectoryOverride: ({String? dialogTitle}) async =>
              Uri.directory(exportDir.path),
        ),
      );
      await tester.pumpAndSettle();
      expect(exportedCount, 1);
      // Only 1 of the 2 sessions has picked images.
      expect(find.textContaining('1セッションから 1 枚の画像を書き出しました'), findsOneWidget);
    });

    testWidgets('ISSUE-16: SynchronizedCompareView disables download during export', (tester) async {
      final launcherStarted = Completer<void>();
      final saveGate = Completer<Uri?>();
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
        imagePlatformActions: ImagePlatformActions(
          downloadsDirectoryProvider: () async => null,
          saveFileLauncher: ({
            required String fileName,
            required Uint8List bytes,
            required String mimeType,
            String? dialogTitle,
            String? initialDirectory,
          }) {
            if (!launcherStarted.isCompleted) launcherStarted.complete();
            return saveGate.future;
          },
        ),
      );
      addTearDown(() {
        if (!saveGate.isCompleted) saveGate.complete(null);
        ctrl.dispose();
      });

      late String sessionId;
      await tester.runAsync(() async {
        await ctrl.initialize();
        final s = await repo.createSession(
          prompt: 'compare export disable',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
          aspectRatio: '1:1',
        );
        sessionId = s.id;
        await repo.saveImageBytes(
          sessionId: s.id,
          paneIndex: 0,
          bytes: valid1x1Png,
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
        );
        await ctrl.refreshLibrary();
      });

      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: sessionId,
            controller: ctrl,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final downloadFinder = find.byTooltip('画像をダウンロード');
      expect(downloadFinder, findsOneWidget);
      await tester.tap(downloadFinder);
      await tester.pump();
      for (var i = 0; i < 30 && !launcherStarted.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(launcherStarted.isCompleted, isTrue);

      // While save is in flight, tile download button is hidden/disabled.
      expect(find.byTooltip('画像をダウンロード'), findsNothing);

      saveGate.complete(null);
      await tester.pump();
      await tester.pump();
      expect(find.byTooltip('画像をダウンロード'), findsOneWidget);
    });
  });
}
