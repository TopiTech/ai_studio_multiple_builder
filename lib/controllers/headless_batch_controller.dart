import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../services/ai_studio_js_bridge.dart';

class HeadlessBatchWebViewAdapter {
  const HeadlessBatchWebViewAdapter({
    required this.controllerForPane,
    required this.isPaneWebLoading,
    required this.setPaneStatusMessage,
    required this.checkPaneOriginRejection,
    required this.installObserverOnPane,
    required this.applyRunSettingsForBatch,
    required this.inspectPaneGenerationStatus,
    required this.triggerPaneAutoScanQuietly,
    required this.parseJsReport,
    required this.prepareBatchSession,
    required this.computeBroadcastDelays,
    required this.computeWebviewExtraSubmitDelays,
    required this.accountIndexForPane,
    required this.targetUrlForPane,
  });

  final InAppWebViewController? Function(int paneIndex) controllerForPane;
  final bool Function(int paneIndex) isPaneWebLoading;
  final void Function(int paneIndex, String message, {bool notify})
  setPaneStatusMessage;
  final Future<String?> Function(
    int paneIndex,
    InAppWebViewController controller,
  )
  checkPaneOriginRejection;
  final Future<void> Function(
    int paneIndex, {
    bool forceConfigUpdate,
    bool resetPostSubmit,
  })
  installObserverOnPane;
  final Future<bool> Function(int paneIndex) applyRunSettingsForBatch;
  final Future<Map<String, dynamic>?> Function(int paneIndex)
  inspectPaneGenerationStatus;
  final Future<void> Function(int paneIndex, {bool installObserver})
  triggerPaneAutoScanQuietly;
  final Map<String, dynamic>? Function(dynamic rawValue) parseJsReport;
  final void Function({
    required String prompt,
    required List<String> referenceImagePaths,
    required String aspectRatio,
  })
  prepareBatchSession;
  final Map<int, int> Function({
    required List<int> targets,
    required bool staggerEnabled,
    required int intervalMs,
  })
  computeBroadcastDelays;
  final Map<int, int> Function({
    required List<int> targets,
    required int Function(int paneIndex) accountForPane,
  })
  computeWebviewExtraSubmitDelays;
  final int Function(int paneIndex) accountIndexForPane;
  final String Function(int paneIndex) targetUrlForPane;
}

class HeadlessBatchController extends ChangeNotifier {
  static const int minTargetCount = 1;
  static const int maxTargetCount = 200;
  static const List<int> presets = [4, 8, 12, 16, 24, 32, 50];

  static const int _maxSingleWebviewRefBytes = 15 * 1024 * 1024;
  static const int _maxTotalWebviewRefBytes = 30 * 1024 * 1024;
  static const int _computeBase64ThresholdLength = 1024 * 1024;

  bool _isRunning = false;
  bool get isRunning => _isRunning;

  bool _isStarting = false;
  bool get isStarting => _isStarting;

  bool _stopRequested = false;
  bool get stopRequested => _stopRequested;

  int _targetCount = 8;
  int get targetCount => _targetCount;

  int _generatedCount = 0;
  int get generatedCount => _generatedCount;

  int _round = 0;
  int get round => _round;

  int _runSeq = 0;
  int get runSeq => _runSeq;

  final Set<int> _roundCapturedPanes = {};
  final Set<int> _roundCapturedAnyPanes = {};
  final Set<int> _roundActivePanes = {};
  final Map<int, int> _inFlightSaveCounts = {};
  Completer<void>? _captureWakeup;
  final Set<void Function()> _cancelWaiters = {};
  final Set<Timer> _activeTimers = {};
  bool _isCleaningUp = false;
  bool get isCleaningUp => _isCleaningUp;

  bool _isDisposed = false;

  bool hasInFlightSaveForPane(int paneIndex) =>
      (_inFlightSaveCounts[paneIndex] ?? 0) > 0;

  bool get hasAnyInFlightSave =>
      _inFlightSaveCounts.values.any((count) => count > 0);

  void _safeNotifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _stopRequested = true;
    _isStarting = false;
    _isRunning = false;
    _roundActivePanes.clear();
    _inFlightSaveCounts.clear();
    wakeWaiters();
    for (final timer in _activeTimers.toList()) {
      timer.cancel();
    }
    _activeTimers.clear();
    super.dispose();
  }

  void setTargetCount(int count) {
    if (_isRunning || _isStarting) return;
    final clamped = count.clamp(minTargetCount, maxTargetCount);
    if (_targetCount == clamped) return;
    _targetCount = clamped;
    _safeNotifyListeners();
  }

  void wakeWaiters() {
    final wakeup = _captureWakeup;
    if (wakeup != null && !wakeup.isCompleted) {
      wakeup.complete();
    }
    for (final cancel in _cancelWaiters.toList()) {
      cancel();
    }
    _cancelWaiters.clear();
  }

  bool requestStop({required void Function(String notice) onNotice}) {
    if (!_isRunning && !_isStarting) return false;
    _stopRequested = true;
    onNotice(
      'ヘッドレス自動生成の停止を要求しました（現在 $_generatedCount / $_targetCount 枚）。',
    );
    wakeWaiters();
    _safeNotifyListeners();
    return true;
  }

  (int? runSeq, int? round) snapshotCaptureBatchToken() {
    if (!_isRunning) return (null, null);
    return (_runSeq, _round);
  }

  bool beginInFlightSave({
    required int paneIndex,
    required int? captureRunSeq,
    required int? captureRound,
  }) {
    final shouldTrack =
        _isRunning &&
        captureRunSeq != null &&
        captureRound != null &&
        captureRound > 0 &&
        captureRunSeq == _runSeq &&
        captureRound == _round;
    if (shouldTrack) {
      _inFlightSaveCounts[paneIndex] =
          (_inFlightSaveCounts[paneIndex] ?? 0) + 1;
    }
    return shouldTrack;
  }

  void recordCapturedImage({
    required int paneIndex,
    required int? captureRunSeq,
    required int? captureRound,
    required int remainingInBatch,
  }) {
    if (captureRunSeq == null || !_isRunning || captureRunSeq != _runSeq) {
      return;
    }
    _generatedCount++;
    if (captureRound == _round && _roundActivePanes.contains(paneIndex)) {
      _roundCapturedAnyPanes.add(paneIndex);
      if (remainingInBatch <= 0) {
        _roundCapturedPanes.add(paneIndex);
      }
    }
    final wakeup = _captureWakeup;
    if (wakeup != null && !wakeup.isCompleted) {
      wakeup.complete();
    }
    _safeNotifyListeners();
  }

  void endInFlightSave({
    required bool tracked,
    required int paneIndex,
    required int? captureRunSeq,
    required int? captureRound,
  }) {
    if (!tracked || captureRunSeq != _runSeq || captureRound != _round) {
      return;
    }
    final nextCount = (_inFlightSaveCounts[paneIndex] ?? 1) - 1;
    if (nextCount <= 0) {
      _inFlightSaveCounts.remove(paneIndex);
    } else {
      _inFlightSaveCounts[paneIndex] = nextCount;
    }
    final wakeup = _captureWakeup;
    if (wakeup != null && !wakeup.isCompleted) {
      wakeup.complete();
    }
  }

  Future<bool> delay(int delayMs, {required int runSeq}) {
    if (_isDisposed || _stopRequested || runSeq != _runSeq) {
      return Future<bool>.value(false);
    }
    if (delayMs <= 0) return Future<bool>.value(true);
    final done = Completer<bool>();
    late final Timer timer;
    void cancelWaiter() {
      _cancelWaiters.remove(cancelWaiter);
      _activeTimers.remove(timer);
      timer.cancel();
      if (!done.isCompleted) done.complete(false);
    }

    timer = Timer(Duration(milliseconds: delayMs), () {
      _cancelWaiters.remove(cancelWaiter);
      _activeTimers.remove(timer);
      if (!done.isCompleted) {
        done.complete(!_isDisposed && !_stopRequested && runSeq == _runSeq);
      }
    });
    _activeTimers.add(timer);
    _cancelWaiters.add(cancelWaiter);
    return done.future;
  }

  Future<void> waitForCaptureOrPoll(int delayMs, {required int runSeq}) async {
    if (_isDisposed || _stopRequested || runSeq != _runSeq || delayMs <= 0) {
      return;
    }
    final wakeup = Completer<void>();
    _captureWakeup = wakeup;
    late final Timer timer;
    void finish() {
      _cancelWaiters.remove(finish);
      _activeTimers.remove(timer);
      timer.cancel();
      if (identical(_captureWakeup, wakeup)) {
        _captureWakeup = null;
      }
      if (!wakeup.isCompleted) wakeup.complete();
    }

    timer = Timer(Duration(milliseconds: delayMs), finish);
    _activeTimers.add(timer);
    _cancelWaiters.add(finish);
    try {
      await wakeup.future;
    } finally {
      finish();
    }
  }

  Future<void> _resetPanesForRound(
    List<int> panes, {
    required int runSeq,
    required int postResetDelayMs,
    required HeadlessBatchWebViewAdapter webAdapter,
  }) async {
    for (var idx = 0; idx < panes.length; idx++) {
      if (_isDisposed || _stopRequested || runSeq != _runSeq) {
        return;
      }
      final paneIndex = panes[idx];
      final controller = webAdapter.controllerForPane(paneIndex);
      if (controller == null) continue;
      if (idx > 0) {
        final ok = await delay(200, runSeq: runSeq);
        if (!ok) return;
      }
      final targetUri = WebUri(webAdapter.targetUrlForPane(paneIndex));
      try {
        await controller.loadUrl(urlRequest: URLRequest(url: targetUri));
      } catch (_) {}
    }

    final ok = await delay(postResetDelayMs, runSeq: runSeq);
    if (!ok) return;

    final waitDeadline = DateTime.now().add(const Duration(seconds: 30));
    while (!_isDisposed &&
        !_stopRequested &&
        runSeq == _runSeq &&
        DateTime.now().isBefore(waitDeadline)) {
      final anyLoading = panes.any(webAdapter.isPaneWebLoading);
      if (!anyLoading) break;
      final stepOk = await delay(300, runSeq: runSeq);
      if (!stepOk) return;
    }

    if (_isDisposed || _stopRequested || runSeq != _runSeq) {
      return;
    }

    await Future.wait(
      panes.map((paneIndex) async {
        await webAdapter.installObserverOnPane(
          paneIndex,
          forceConfigUpdate: true,
          resetPostSubmit: true,
        );
        if (_isDisposed || _stopRequested || runSeq != _runSeq) {
          return;
        }
        await webAdapter.applyRunSettingsForBatch(paneIndex);
      }),
    );
  }

  Future<void> startAutoBatch({
    required String prompt,
    int? targetCount,
    int pollIntervalMs = 2500,
    int roundTimeoutMs = 120000,
    int postResetDelayMs = 1200,
    required bool Function() isBroadcasting,
    required bool Function() isHeadlessActive,
    required bool Function() isWebViewImageMode,
    required String Function() activeAiStudioUrl,
    required AppSettings Function() currentSettings,
    required List<ReferenceImageItem> Function() currentReferenceImages,
    required List<int> Function() selectedVisiblePaneIndices,
    required Future<void>? Function() pendingSettingsMutation,
    required void Function(String? notice, {bool notify}) setGlobalNotice,
    required Future<void> Function() refreshLibrary,
    required HeadlessBatchWebViewAdapter webAdapter,
    Map<int, String> Function(List<int> roundTargets, int variationOffset)?
    resolveRoundPrompts,
    void Function(String trimmedPrompt)? onBatchStarted,
  }) async {
    if (_isDisposed) return;
    if (isBroadcasting() || _isStarting || _isRunning || _isCleaningUp) return;

    if (!isHeadlessActive()) {
      setGlobalNotice('指定枚数の自動連続生成はヘッドレスモード専用機能です。', notify: true);
      return;
    }
    if (!isWebViewImageMode()) {
      setGlobalNotice('指定枚数の自動連続生成は WebView 画像生成モードでのみ利用できます。', notify: true);
      return;
    }

    final trimmedPrompt = prompt.trim();
    final initialRefs = currentReferenceImages();
    if (trimmedPrompt.isEmpty && initialRefs.isEmpty) {
      setGlobalNotice('プロンプトまたは参照画像を入力してください。', notify: true);
      return;
    }

    final resolvedTarget = (targetCount ?? _targetCount).clamp(
      minTargetCount,
      maxTargetCount,
    );

    final initialTargets = selectedVisiblePaneIndices();
    if (initialTargets.isEmpty) {
      setGlobalNotice('送信対象の画面を1つ以上選択してください。', notify: true);
      return;
    }
    _targetCount = resolvedTarget;

    final safePollIntervalMs = pollIntervalMs.clamp(10, 60000);
    final safeRoundTimeoutMs = roundTimeoutMs.clamp(200, 600000);
    final safePostResetDelayMs = postResetDelayMs.clamp(0, 30000);

    final pendingSettings = pendingSettingsMutation();
    final currentRunSeq = ++_runSeq;
    _isStarting = pendingSettings != null;
    _isRunning = pendingSettings == null;
    _stopRequested = false;
    _generatedCount = 0;
    _round = 0;
    _roundCapturedPanes.clear();
    _roundCapturedAnyPanes.clear();
    _roundActivePanes.clear();
    _inFlightSaveCounts.clear();
    setGlobalNotice(
      'ヘッドレス自動生成を準備しています（目標: $resolvedTarget 枚）...',
      notify: false,
    );
    _safeNotifyListeners();

    var consecutiveNoProgressRounds = 0;
    var consecutiveRateLimitHits = 0;
    var variationOffset = 0;
    String? stopReason;
    var preserveCustomNotice = false;

    try {
      if (pendingSettings != null) {
        try {
          await pendingSettings;
        } catch (_) {}
      }
      if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
        return;
      }

      if (!isHeadlessActive() || !isWebViewImageMode()) {
        stopReason = 'モードが変更されたため自動生成を開始できませんでした。';
        return;
      }
      if (_isStarting || !_isRunning) {
        _isStarting = false;
        _isRunning = true;
        _safeNotifyListeners();
      }

      final refsSnapshot = List<ReferenceImageItem>.of(
        currentReferenceImages(),
      );
      final refPayloads = <Map<String, String>>[];
      try {
        final validated = await ReferenceImageItem.readValidatedList(
          refsSnapshot,
          maxSingleBytes: _maxSingleWebviewRefBytes,
          maxTotalBytes: _maxTotalWebviewRefBytes,
          singleLimitLabel: 'WebView 送信上限 (15MB)',
          totalLimitLabel: 'WebView 送信上限 (30MB)',
          isCancelled: () =>
              _isDisposed || _stopRequested || currentRunSeq != _runSeq,
        );
        if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
          return;
        }
        for (final entry in validated) {
          if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
            return;
          }
          final encoded = entry.bytes.length >= _computeBase64ThresholdLength
              ? await compute(base64Encode, entry.bytes)
              : base64Encode(entry.bytes);
          refPayloads.add({
            'name': entry.item.fileName,
            'mimeType': entry.mimeType,
            'base64': encoded,
          });
        }
      } catch (e) {
        if (!_isDisposed && currentRunSeq == _runSeq) {
          setGlobalNotice('参照画像の読み込みに失敗しました: $e', notify: false);
          preserveCustomNotice = true;
        }
        return;
      }

      final settingsAtStart = currentSettings();
      webAdapter.prepareBatchSession(
        prompt: trimmedPrompt,
        referenceImagePaths: refsSnapshot.map((e) => e.filePath).toList(),
        aspectRatio: settingsAtStart.aspectRatio,
      );
      onBatchStarted?.call(trimmedPrompt);

      setGlobalNotice(
        'ヘッドレス自動生成を開始しました（目標: $resolvedTarget 枚）。',
        notify: false,
      );
      _safeNotifyListeners();

      while (!_isDisposed &&
          !_stopRequested &&
          currentRunSeq == _runSeq &&
          _generatedCount < resolvedTarget) {
        final remaining = resolvedTarget - _generatedCount;
        final availableTargets = selectedVisiblePaneIndices();
        final roundCandidates = availableTargets
            .take(min(remaining, availableTargets.length))
            .toList();

        if (roundCandidates.isEmpty) {
          stopReason = '送信可能な画面がありません。';
          break;
        }

        final nextRoundNumber = _round + 1;
        setGlobalNotice(
          'ヘッドレス自動生成 実行中: $_generatedCount / $resolvedTarget 枚（周回 $nextRoundNumber・${roundCandidates.length}画面へ送信）',
          notify: false,
        );
        _safeNotifyListeners();

        if (nextRoundNumber > 1) {
          if (hasAnyInFlightSave) {
            stopReason = '画像の保存完了を確認できなかったため、画面をリセットせず自動生成を停止しました。';
            break;
          }
          await _resetPanesForRound(
            roundCandidates,
            runSeq: currentRunSeq,
            postResetDelayMs: safePostResetDelayMs,
            webAdapter: webAdapter,
          );
          if (_isDisposed ||
              _stopRequested ||
              currentRunSeq != _runSeq ||
              _generatedCount >= resolvedTarget) {
            break;
          }
        }

        final activeTargets = <int>[];
        for (final paneIndex in roundCandidates) {
          if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
            break;
          }
          final controller = webAdapter.controllerForPane(paneIndex);
          if (controller == null) continue;
          final rejection = await webAdapter.checkPaneOriginRejection(
            paneIndex,
            controller,
          );
          if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
            break;
          }
          if (rejection == null) {
            activeTargets.add(paneIndex);
          } else {
            webAdapter.setPaneStatusMessage(paneIndex, rejection, notify: false);
          }
        }
        if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
          break;
        }
        if (activeTargets.isEmpty) {
          stopReason = '送信可能な AI Studio 画面が見つかりませんでした。';
          break;
        }

        final settings = currentSettings();
        final userStaggerDelays = webAdapter.computeBroadcastDelays(
          targets: activeTargets,
          staggerEnabled: settings.broadcastStaggerEnabled,
          intervalMs: settings.broadcastStaggerIntervalMs,
        );
        final accountProtectionDelays =
            webAdapter.computeWebviewExtraSubmitDelays(
              targets: activeTargets,
              accountForPane: webAdapter.accountIndexForPane,
            );
        final sendDelays = <int, int>{
          for (final pane in activeTargets)
            pane: max(
              userStaggerDelays[pane] ?? 0,
              accountProtectionDelays[pane] ?? 0,
            ),
        };

        final countBeforeRound = _generatedCount;
        _roundCapturedPanes.clear();
        _roundCapturedAnyPanes.clear();
        _roundActivePanes.clear();
        _inFlightSaveCounts.clear();
        _round = nextRoundNumber;
        final roundNumber = _round;
        _safeNotifyListeners();
        final submittedPanes = <int>[];
        var roundRateLimited = false;
        final perPanePrompts = resolveRoundPrompts?.call(
          activeTargets,
          variationOffset,
        );
        String? sharedRoundBroadcastBody;

        await Future.wait(
          activeTargets.map((paneIndex) async {
            final delayMs = sendDelays[paneIndex] ?? 0;
            if (delayMs > 0) {
              webAdapter.setPaneStatusMessage(
                paneIndex,
                '自動生成 待機中 (${(delayMs / 1000).toStringAsFixed(1)}s)...',
                notify: true,
              );
              final ok = await delay(delayMs, runSeq: currentRunSeq);
              if (!ok || _generatedCount >= resolvedTarget) {
                return;
              }
            }

            if (_generatedCount >= resolvedTarget) return;
            final controller = webAdapter.controllerForPane(paneIndex);
            if (controller == null) return;
            final rejection = await webAdapter.checkPaneOriginRejection(
              paneIndex,
              controller,
            );
            if (rejection != null ||
                _isDisposed ||
                _stopRequested ||
                currentRunSeq != _runSeq ||
                _generatedCount >= resolvedTarget) {
              return;
            }

            webAdapter.setPaneStatusMessage(
              paneIndex,
              '自動生成 送信中 (周回$roundNumber)...',
              notify: true,
            );
            _roundActivePanes.add(paneIndex);

            try {
              await webAdapter.installObserverOnPane(
                paneIndex,
                forceConfigUpdate: true,
                resetPostSubmit: true,
              );
              if (_isDisposed ||
                  _stopRequested ||
                  currentRunSeq != _runSeq ||
                  !identical(webAdapter.controllerForPane(paneIndex), controller)) {
                _roundActivePanes.remove(paneIndex);
                return;
              }
              final panePrompt = perPanePrompts?[paneIndex] ?? trimmedPrompt;
              final paneBroadcastBody = panePrompt == trimmedPrompt
                  ? (sharedRoundBroadcastBody ??=
                        AiStudioJsBridge.buildBroadcastFunctionBody(
                          prompt: trimmedPrompt,
                          referenceFiles: refPayloads,
                          selectors: settings.selectorConfig,
                          autoSubmit: true,
                          extraSubmitDelayMs: 0,
                        ))
                  : AiStudioJsBridge.buildBroadcastFunctionBody(
                      prompt: panePrompt,
                      referenceFiles: refPayloads,
                      selectors: settings.selectorConfig,
                      autoSubmit: true,
                      extraSubmitDelayMs: 0,
                    );
              final asyncResult = await controller
                  .callAsyncJavaScript(functionBody: paneBroadcastBody)
                  .timeout(const Duration(seconds: 30));
              if (_isDisposed || currentRunSeq != _runSeq) {
                _roundActivePanes.remove(paneIndex);
                return;
              }

              final parsed = webAdapter.parseJsReport(asyncResult?.value);
              if (parsed != null && parsed['rateLimited'] == true) {
                roundRateLimited = true;
              }
              if (asyncResult?.error == null &&
                  parsed != null &&
                  parsed['error'] == null &&
                  parsed['submitted'] == true) {
                submittedPanes.add(paneIndex);
                webAdapter.setPaneStatusMessage(
                  paneIndex,
                  '自動生成中 (周回$roundNumber)...',
                  notify: true,
                );
              } else {
                _roundActivePanes.remove(paneIndex);
                webAdapter.setPaneStatusMessage(
                  paneIndex,
                  '自動生成 未送信 (周回$roundNumber)',
                  notify: true,
                );
              }
            } catch (e) {
              _roundActivePanes.remove(paneIndex);
              if (!_isDisposed) {
                webAdapter.setPaneStatusMessage(
                  paneIndex,
                  '自動生成 送信失敗: $e',
                  notify: true,
                );
              }
            }
          }),
        );

        if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
          break;
        }

        if (submittedPanes.isNotEmpty) {
          variationOffset += submittedPanes.length;
        }
        if (submittedPanes.isEmpty) {
          if (_generatedCount > countBeforeRound) {
            consecutiveNoProgressRounds = 0;
            consecutiveRateLimitHits = 0;
            continue;
          }
          if (roundRateLimited) {
            consecutiveRateLimitHits++;
            if (consecutiveRateLimitHits >= 3) {
              stopReason = 'レート制限が連続して検知されたため安全停止しました。';
              break;
            }
            final cooldownMs = 15000 * consecutiveRateLimitHits;
            setGlobalNotice(
              'レート制限を検知しました。${cooldownMs ~/ 1000}秒待機して再開します（$_generatedCount / $resolvedTarget 枚）...',
              notify: true,
            );
            final ok = await delay(cooldownMs, runSeq: currentRunSeq);
            if (!ok) break;
            continue;
          }
          consecutiveNoProgressRounds++;
          if (consecutiveNoProgressRounds >= 3) {
            stopReason = '連続して送信に失敗したため自動生成を停止しました。';
            break;
          }
          final ok = await delay(3000, runSeq: currentRunSeq);
          if (!ok) break;
          continue;
        }

        var roundDeadline = DateTime.now().add(
          Duration(milliseconds: safeRoundTimeoutMs),
        );
        final hardRoundDeadline = DateTime.now().add(
          Duration(milliseconds: safeRoundTimeoutMs * 3),
        );
        final sawActivity = <int>{};
        final failedPanes = <int>{};
        final idleSince = <int, DateTime>{};
        final idleChecks = <int, int>{};
        final observerTriggeredInRound = <int>{};
        final lastAutoScanAt = <int, DateTime>{};

        while (!_isDisposed &&
            !_stopRequested &&
            currentRunSeq == _runSeq &&
            (_generatedCount < resolvedTarget || hasAnyInFlightSave) &&
            DateTime.now().isBefore(roundDeadline)) {
          final allCaptured =
              !hasAnyInFlightSave &&
              submittedPanes.every(_roundCapturedPanes.contains);
          if (allCaptured) break;

          await waitForCaptureOrPoll(safePollIntervalMs, runSeq: currentRunSeq);

          if (_isDisposed ||
              _stopRequested ||
              currentRunSeq != _runSeq ||
              (_generatedCount >= resolvedTarget && !hasAnyInFlightSave)) {
            break;
          }

          final pendingPanes = submittedPanes
              .where(
                (p) =>
                    !_roundCapturedPanes.contains(p) ||
                    hasInFlightSaveForPane(p),
              )
              .toList();
          if (pendingPanes.isEmpty && !hasAnyInFlightSave) break;
          if (pendingPanes.isEmpty) continue;

          final statuses = await Future.wait(
            pendingPanes.map(webAdapter.inspectPaneGenerationStatus),
          );
          if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
            break;
          }

          var allPendingDone = !hasAnyInFlightSave;
          var anyActiveInPoll = hasAnyInFlightSave;
          for (var i = 0; i < pendingPanes.length; i++) {
            final paneIndex = pendingPanes[i];
            if (_roundCapturedPanes.contains(paneIndex) &&
                !hasInFlightSaveForPane(paneIndex)) {
              failedPanes.remove(paneIndex);
              continue;
            }
            if (hasInFlightSaveForPane(paneIndex)) {
              anyActiveInPoll = true;
              sawActivity.add(paneIndex);
              failedPanes.remove(paneIndex);
              idleSince.remove(paneIndex);
              idleChecks[paneIndex] = 0;
              allPendingDone = false;
              continue;
            }

            final status = statuses[i];
            if (status == null) {
              idleSince.remove(paneIndex);
              allPendingDone = false;
              continue;
            }

            final rateLimited = status['rateLimited'] == true;
            final rawErrorText = status['errorText']?.toString().trim() ?? '';
            final hasError = rawErrorText.isNotEmpty;
            if (rateLimited) {
              roundRateLimited = true;
              webAdapter.setPaneStatusMessage(
                paneIndex,
                'レート制限検知',
                notify: false,
              );
            }

            final isGenerating = status['isGenerating'] == true;
            final isCapturing = status['isCapturing'] == true;
            final inFlightCount =
                (status['inFlightCount'] as num?)?.toInt() ?? 0;
            final uncapturedCount =
                (status['uncapturedCount'] as num?)?.toInt() ?? 0;

            if (isGenerating ||
                isCapturing ||
                inFlightCount > 0 ||
                uncapturedCount > 0) {
              anyActiveInPoll = true;
              sawActivity.add(paneIndex);
              failedPanes.remove(paneIndex);
              idleSince.remove(paneIndex);
              idleChecks[paneIndex] = 0;
              allPendingDone = false;
              if (!isGenerating &&
                  !isCapturing &&
                  inFlightCount == 0 &&
                  uncapturedCount > 0) {
                final now = DateTime.now();
                final prevTrigger = lastAutoScanAt[paneIndex];
                if (prevTrigger == null ||
                    now.difference(prevTrigger).inMilliseconds >=
                        max(safePollIntervalMs, 1000)) {
                  lastAutoScanAt[paneIndex] = now;
                  final needInstall = !observerTriggeredInRound.contains(
                    paneIndex,
                  );
                  observerTriggeredInRound.add(paneIndex);
                  await webAdapter.triggerPaneAutoScanQuietly(
                    paneIndex,
                    installObserver: needInstall,
                  );
                  if (_isDisposed ||
                      _stopRequested ||
                      currentRunSeq != _runSeq) {
                    break;
                  }
                }
              }
              continue;
            }

            if (rateLimited || hasError) {
              final now = DateTime.now();
              final firstIdleAt = idleSince.putIfAbsent(paneIndex, () => now);
              final nextIdle = (idleChecks[paneIndex] ?? 0) + 1;
              idleChecks[paneIndex] = nextIdle;
              if (!rateLimited && hasError) {
                webAdapter.setPaneStatusMessage(
                  paneIndex,
                  'エラー検知: $rawErrorText',
                  notify: false,
                );
              }
              final requiredErrorIdleMs = min(safePollIntervalMs * 2, 3000);
              if (nextIdle < 2 ||
                  now.difference(firstIdleAt).inMilliseconds <
                      requiredErrorIdleMs) {
                allPendingDone = false;
              } else {
                failedPanes.add(paneIndex);
              }
              continue;
            }

            if (!rateLimited &&
                !hasError &&
                _roundCapturedAnyPanes.contains(paneIndex) &&
                status['batchSettled'] == true &&
                !hasInFlightSaveForPane(paneIndex)) {
              _roundCapturedPanes.add(paneIndex);
              failedPanes.remove(paneIndex);
              continue;
            }

            // 未回収かつ明示的エラーもない画面は、完了・保存確認が取れるまで
            // アイドル経過だけで待機を打ち切らない。
            final now = DateTime.now();
            idleSince.putIfAbsent(paneIndex, () => now);
            final nextIdle = (idleChecks[paneIndex] ?? 0) + 1;
            idleChecks[paneIndex] = nextIdle;

            final prevTrigger = lastAutoScanAt[paneIndex];
            if (nextIdle == 1 ||
                prevTrigger == null ||
                now.difference(prevTrigger).inMilliseconds >=
                    max(safePollIntervalMs, 1500)) {
              lastAutoScanAt[paneIndex] = now;
              final needInstall = !observerTriggeredInRound.contains(paneIndex);
              observerTriggeredInRound.add(paneIndex);
              await webAdapter.triggerPaneAutoScanQuietly(
                paneIndex,
                installObserver: needInstall,
              );
              if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
                break;
              }
            }

            allPendingDone = false;
          }

          if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
            break;
          }

          if (anyActiveInPoll) {
            final extended = DateTime.now().add(
              Duration(milliseconds: safeRoundTimeoutMs),
            );
            final capped = extended.isAfter(hardRoundDeadline)
                ? hardRoundDeadline
                : extended;
            if (capped.isAfter(roundDeadline)) {
              roundDeadline = capped;
            }
          }

          setGlobalNotice(
            'ヘッドレス自動生成 実行中: $_generatedCount / $resolvedTarget 枚（周回 $roundNumber）',
            notify: false,
          );
          _safeNotifyListeners();

          if (allPendingDone && !hasAnyInFlightSave) {
            break;
          }
        }

        if (hasAnyInFlightSave &&
            !_isDisposed &&
            !_stopRequested &&
            currentRunSeq == _runSeq) {
          final saveFlushDeadline = DateTime.now().add(
            const Duration(seconds: 15),
          );
          while (!_isDisposed &&
              !_stopRequested &&
              currentRunSeq == _runSeq &&
              hasAnyInFlightSave &&
              DateTime.now().isBefore(saveFlushDeadline)) {
            await waitForCaptureOrPoll(200, runSeq: currentRunSeq);
          }
        }

        if (_isDisposed || _stopRequested || currentRunSeq != _runSeq) {
          break;
        }
        if (_generatedCount >= resolvedTarget && !hasAnyInFlightSave) {
          break;
        }

        failedPanes.removeWhere(_roundCapturedPanes.contains);
        final capturedInRound = _generatedCount - countBeforeRound;
        final uncapturedNonFailedPanes = submittedPanes
            .where(
              (p) =>
                  !_roundCapturedPanes.contains(p) && !failedPanes.contains(p),
            )
            .toList();

        if (hasAnyInFlightSave) {
          stopReason = '画像の保存完了を確認できなかったため、画面をリセットせず自動生成を停止しました。';
          break;
        }
        if (uncapturedNonFailedPanes.isNotEmpty) {
          stopReason = 'すべての送信画面から画像を回収できなかったため、画面をリセットせず自動生成を停止しました。';
          break;
        }
        if (capturedInRound <= 0) {
          if (roundRateLimited) {
            stopReason = 'レート制限を検知し画像を回収できなかったため、画面をリセットせず安全停止しました。';
          } else {
            stopReason = '画像を回収できなかったため、画面をリセットせず自動生成を停止しました。';
          }
          break;
        }

        consecutiveNoProgressRounds = 0;
        consecutiveRateLimitHits = 0;
      }
    } catch (e) {
      stopReason = 'エラーが発生しました: $e';
    } finally {
      if (currentRunSeq == _runSeq) {
        _isCleaningUp = true;
        try {
          _isStarting = false;
          _isRunning = false;
          final wasStopped = _stopRequested;
          _stopRequested = false;
          _roundCapturedPanes.clear();
          _roundCapturedAnyPanes.clear();
          _roundActivePanes.clear();
          _inFlightSaveCounts.clear();
          wakeWaiters();
          if (!_isDisposed) {
            if (!preserveCustomNotice) {
              if (_generatedCount >= resolvedTarget) {
                setGlobalNotice(
                  'ヘッドレス自動生成が完了しました（$_generatedCount / $resolvedTarget 枚をライブラリに保存）。',
                  notify: false,
                );
              } else if (wasStopped) {
                setGlobalNotice(
                  'ヘッドレス自動生成を停止しました（$_generatedCount / $resolvedTarget 枚保存済み）。',
                  notify: false,
                );
              } else if (stopReason != null) {
                setGlobalNotice(
                  'ヘッドレス自動生成を終了しました（$_generatedCount / $resolvedTarget 枚）: $stopReason',
                  notify: false,
                );
              }
            }
            _safeNotifyListeners();
            try {
              await Future.wait([
                for (var i = 0; i < 4; i++)
                  if (webAdapter.controllerForPane(i) != null)
                    webAdapter.installObserverOnPane(i, forceConfigUpdate: true),
              ]);
            } catch (_) {}
          }
          if (!_isDisposed && currentRunSeq == _runSeq) {
            try {
              await refreshLibrary();
            } catch (_) {}
          }
        } finally {
          _isCleaningUp = false;
        }
        if (!_isDisposed && currentRunSeq == _runSeq) {
          _safeNotifyListeners();
        }
      }
    }
  }
}
