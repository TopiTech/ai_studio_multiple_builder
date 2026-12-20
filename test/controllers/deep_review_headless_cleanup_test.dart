import 'dart:async';
import 'dart:convert';

import 'package:ai_studio_multiple_builder/controllers/headless_batch_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test_helpers.dart';

void main() {
  test(
    'HeadlessBatchController keeps isCleaningUp true through refreshLibrary and blocks restart',
    () async {
      final batch = HeadlessBatchController();
      addTearDown(batch.dispose);

      final refreshGate = Completer<void>();
      var refreshCalls = 0;
      var runCount = 0;
      var batchStartedCount = 0;
      var prepareSessionCount = 0;
      var listenerTicks = 0;
      batch.addListener(() => listenerTicks++);

      final fakeCtrl = InAppWebViewController.fromPlatform(
        platform: RecordingPlatformInAppWebViewController(
          onLoadUrl: (_) {},
          onEvaluateJavascript: (_) {},
          onCallAsyncJavaScript: (body) async {
            if (body.contains('filesInjected')) {
              runCount++;
              final token = batch.snapshotCaptureBatchToken();
              batch.recordCapturedImage(
                paneIndex: 0,
                captureRunSeq: token.$1,
                captureRound: token.$2,
                remainingInBatch: 0,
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
                'batchSettled': true,
              }),
            );
          },
        ),
      );

      final adapter = HeadlessBatchWebViewAdapter(
        controllerForPane: (paneIndex) => paneIndex == 0 ? fakeCtrl : null,
        isPaneWebLoading: (_) => false,
        setPaneStatusMessage: (_, __, {notify = true}) {},
        checkPaneOriginRejection: (_, __) async => null,
        installObserverOnPane: (
          paneIndex, {
          bool forceConfigUpdate = false,
          bool resetPostSubmit = false,
        }) async {},
        applyRunSettingsForBatch: (_) async => true,
        inspectPaneGenerationStatus: (_) async => null,
        triggerPaneAutoScanQuietly: (_, {bool installObserver = true}) async {},
        parseJsReport: (raw) =>
            raw is String ? jsonDecode(raw) as Map<String, dynamic> : null,
        prepareBatchSession: ({
          required prompt,
          required referenceImagePaths,
          required aspectRatio,
        }) {
          prepareSessionCount++;
        },
        computeBroadcastDelays: ({
          required targets,
          required staggerEnabled,
          required intervalMs,
        }) => {for (final t in targets) t: 0},
        computeWebviewExtraSubmitDelays: ({
          required targets,
          required accountForPane,
        }) => {for (final t in targets) t: 0},
        accountIndexForPane: (_) => 0,
        targetUrlForPane: (_) => 'https://aistudio.google.com/prompts/new_chat',
      );

      Future<void> launchBatch() => batch.startAutoBatch(
        prompt: 'cleanup refresh race check',
        targetCount: 1,
        pollIntervalMs: 10,
        roundTimeoutMs: 1000,
        postResetDelayMs: 0,
        isBroadcasting: () => false,
        isHeadlessActive: () => true,
        isWebViewImageMode: () => true,
        activeAiStudioUrl: () => AppSettings.defaultAiStudioImageUrl,
        currentSettings: () => const AppSettings(headlessMode: true),
        currentReferenceImages: () => const [],
        selectedVisiblePaneIndices: () => const [0],
        pendingSettingsMutation: () => null,
        setGlobalNotice: (_, {notify = true}) {},
        refreshLibrary: () async {
          refreshCalls++;
          await refreshGate.future;
        },
        webAdapter: adapter,
        onBatchStarted: (_) => batchStartedCount++,
      );

      addTearDown(() {
        if (!refreshGate.isCompleted) refreshGate.complete();
      });

      final firstRun = launchBatch();
      for (var i = 0; i < 200 && refreshCalls == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(refreshCalls, 1);
      expect(batchStartedCount, 1);
      expect(prepareSessionCount, 1);
      expect(batch.isRunning, isFalse);
      expect(batch.isCleaningUp, isTrue);
      expect(listenerTicks, greaterThan(0));

      // A restart while refreshLibrary() is still pending must be ignored.
      await launchBatch();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(runCount, 1);
      expect(batchStartedCount, 1);
      expect(prepareSessionCount, 1);
      expect(refreshCalls, 1);

      refreshGate.complete();
      await firstRun;
      expect(batch.isCleaningUp, isFalse);
      expect(refreshCalls, 1);
    },
  );
}
