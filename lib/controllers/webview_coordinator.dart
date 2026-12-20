import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../services/ai_studio_js_bridge.dart';
import '../services/webview_profile_manager.dart';
import '../widgets/ui_helpers.dart';
import 'headless_batch_controller.dart';
import 'library_controller.dart';

String _encodeJsonPayload(List<Map<String, String>> payloads) =>
    jsonEncode(payloads);

({String base64Data, String? mimeType})? _stripAndValidateDataUriInIsolate(
  ({String raw, String? declaredMime}) input,
) {
  return ImageMediaUtils.tryStripDataUriAndValidate(
    input.raw,
    declaredMime: input.declaredMime,
  );
}

enum PaneOriginRejectionReason {
  invalidPane,
  loading,
  loginPage,
  disallowedOrigin,
}

extension _PaneOriginRejectionReasonText on PaneOriginRejectionReason {
  String get broadcastMessage => switch (this) {
    PaneOriginRejectionReason.invalidPane => '無効な画面番号のためスキップ',
    PaneOriginRejectionReason.loading => 'ページ読み込み待ちのためスキップ',
    PaneOriginRejectionReason.loginPage => 'ログイン画面のため送信スキップ',
    PaneOriginRejectionReason.disallowedOrigin => 'AI Studio 以外のページのためスキップ',
  };

  String get manualCaptureMessage => switch (this) {
    PaneOriginRejectionReason.invalidPane => '無効な画面番号のため画像回収できません',
    PaneOriginRejectionReason.loading => 'ページ読み込み中のため画像回収できません',
    PaneOriginRejectionReason.loginPage => 'ログイン画面では画像回収できません',
    PaneOriginRejectionReason.disallowedOrigin => 'AI Studio 以外のページでは画像回収できません',
  };
}

class CapturedImageEvent {
  const CapturedImageEvent({
    required this.seq,
    required this.sessionId,
    required this.record,
    required this.isAutoCapture,
    required this.capturedAt,
  });

  final int seq;
  final String sessionId;
  final GeneratedImageRecord record;
  final bool isAutoCapture;
  final DateTime capturedAt;
}

class PaneRuntimeState {
  const PaneRuntimeState({
    required this.index,
    this.isWebLoading = false,
    this.currentUrl = '',
    this.isApiGenerating = false,
    this.latestRecord,
    this.apiError,
    this.lastStatusMessage,
  });

  final int index;
  final bool isWebLoading;
  final String currentUrl;
  final bool isApiGenerating;
  final GeneratedImageRecord? latestRecord;
  final String? apiError;
  final String? lastStatusMessage;

  PaneRuntimeState copyWith({
    bool? isWebLoading,
    String? currentUrl,
    bool? isApiGenerating,
    GeneratedImageRecord? latestRecord,
    bool clearLatestRecord = false,
    String? apiError,
    bool clearApiError = false,
    String? lastStatusMessage,
    bool clearLastStatusMessage = false,
  }) {
    return PaneRuntimeState(
      index: index,
      isWebLoading: isWebLoading ?? this.isWebLoading,
      currentUrl: currentUrl ?? this.currentUrl,
      isApiGenerating: isApiGenerating ?? this.isApiGenerating,
      latestRecord: clearLatestRecord
          ? null
          : (latestRecord ?? this.latestRecord),
      apiError: clearApiError ? null : (apiError ?? this.apiError),
      lastStatusMessage: clearLastStatusMessage
          ? null
          : (lastStatusMessage ?? this.lastStatusMessage),
    );
  }
}

class _PendingWebviewSession {
  const _PendingWebviewSession({
    required this.prompt,
    required this.referenceImagePaths,
    required this.aspectRatio,
  });

  final String prompt;
  final List<String> referenceImagePaths;
  final String aspectRatio;
}

class WebViewCoordinator extends ChangeNotifier {
  WebViewCoordinator({
    required WebViewProfileManager profileManager,
    required LibraryController libraryController,
    required HeadlessBatchController headlessBatchController,
    required AppSettings Function() settings,
    required WorkspaceMode Function() mode,
    required WebViewContentMode Function() webViewContentMode,
    required int Function() activePaneCount,
    required String Function() activeAiStudioUrl,
    required bool Function() effectiveAutoCaptureWebviewImages,
    required GeminiImageModelPreset Function() selectedImageModelPreset,
    required List<ReferenceImageItem> Function() referenceImages,
    required bool Function() isBroadcasting,
    required bool Function(String actionLabel) rejectIfBroadcasting,
    required void Function(String? notice, {bool notify}) setGlobalNotice,
    required Future<bool> Function(int delayMs) delayCancellable,
  }) : this._(
         profileManager,
         libraryController,
         headlessBatchController,
         settings,
         mode,
         webViewContentMode,
         activePaneCount,
         activeAiStudioUrl,
         effectiveAutoCaptureWebviewImages,
         selectedImageModelPreset,
         referenceImages,
         isBroadcasting,
         rejectIfBroadcasting,
         setGlobalNotice,
         delayCancellable,
       );

  WebViewCoordinator._(
    this._profileManager,
    this._library,
    this._headlessBatch,
    this._settings,
    this._mode,
    this._webViewContentMode,
    this._activePaneCount,
    this._activeAiStudioUrl,
    this._effectiveAutoCapture,
    this._selectedImageModelPreset,
    this._referenceImages,
    this._isBroadcasting,
    this._rejectIfBroadcasting,
    this._setGlobalNotice,
    this._delayCancellable,
  );

  static const int _computeBase64ThresholdLength = 1024 * 1024;
  static const int _computeNormalizeThresholdLength = 512 * 1024;
  static const int _maxCapturedImageBytes = 50 * 1024 * 1024;
  static const int _maxSingleWebviewRefBytes = 15 * 1024 * 1024;
  static const int _maxTotalWebviewRefBytes = 30 * 1024 * 1024;
  static const Duration _webviewCommandTimeout = Duration(seconds: 15);
  static const Duration _webviewUrlTimeout = Duration(seconds: 5);
  static const int _applyRunSettingsReadyTimeoutMs = 4000;

  final WebViewProfileManager _profileManager;
  final LibraryController _library;
  final HeadlessBatchController _headlessBatch;
  final AppSettings Function() _settings;
  final WorkspaceMode Function() _mode;
  final WebViewContentMode Function() _webViewContentMode;
  final int Function() _activePaneCount;
  final String Function() _activeAiStudioUrl;
  final bool Function() _effectiveAutoCapture;
  final GeminiImageModelPreset Function() _selectedImageModelPreset;
  final List<ReferenceImageItem> Function() _referenceImages;
  final bool Function() _isBroadcasting;
  final bool Function(String actionLabel) _rejectIfBroadcasting;
  final void Function(String? notice, {bool notify}) _setGlobalNotice;
  final Future<bool> Function(int delayMs) _delayCancellable;

  final List<InAppWebViewController?> _webControllers = List.filled(4, null);
  final List<bool> _paneWasOnLoginPage = List.filled(4, false);
  final List<PaneRuntimeState> _paneStates = List.generate(
    4,
    (index) => PaneRuntimeState(index: index),
  );

  List<PaneRuntimeState> get paneStates => List.unmodifiable(_paneStates);

  InAppWebViewController? controllerForPane(int paneIndex) =>
      isValidPaneIndex(paneIndex) ? _webControllers[paneIndex] : null;

  bool _isSyncingSettings = false;
  bool get isSyncingSettings => _isSyncingSettings;

  final List<int> _settingsSyncSeq = List.filled(4, 0);
  final List<bool> _pendingRunSettingsSyncOnLoad = List.filled(4, false);
  final List<Future<void>?> _paneRunSettingsQueues = List.filled(4, null);
  final List<String?> _paneCaptureNonces = List.filled(4, null);
  final List<int> _paneResetGen = List.filled(4, 0);
  int _settingsBatchSeq = 0;
  int _navigationSeq = 0;
  int _broadcastSubmitEpoch = 0;
  final List<int> _paneNavigationSeq = List.filled(4, 0);

  int nextSubmitEpoch() => ++_broadcastSubmitEpoch;

  String? captureNonceForPane(int paneIndex) =>
      isValidPaneIndex(paneIndex) ? _paneCaptureNonces[paneIndex] : null;

  String? _activeSessionId;
  String? get activeSessionId => _activeSessionId;
  Future<String>? _pendingSessionFuture;
  int _pendingSessionEpoch = -1;
  int _sessionEpoch = 0;
  _PendingWebviewSession? _pendingSession;

  CapturedImageEvent? _latestCapturedImage;
  CapturedImageEvent? get latestCapturedImage => _latestCapturedImage;
  int _captureEventSeq = 0;

  bool _isDisposed = false;

  bool get _isWebViewImageMode =>
      _mode() == WorkspaceMode.webview &&
      _webViewContentMode() == WebViewContentMode.image;

  bool get _isHeadlessBusy =>
      _headlessBatch.isRunning ||
      _headlessBatch.isStarting ||
      _headlessBatch.isCleaningUp;

  static bool isValidPaneIndex(int paneIndex) => paneIndex >= 0 && paneIndex < 4;

  void _safeNotifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  void notifyPaneStatesChanged() => _safeNotifyListeners();

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _webControllers.fillRange(0, _webControllers.length, null);
    _paneRunSettingsQueues.fillRange(0, _paneRunSettingsQueues.length, null);
    _paneCaptureNonces.fillRange(0, _paneCaptureNonces.length, null);
    super.dispose();
  }

  int accountIndexForPane(int paneIndex) =>
      _settings().accountIndexForPane(paneIndex);

  String targetUrlForPane(int paneIndex) {
    final baseUrl = _activeAiStudioUrl();
    if (_webViewContentMode() != WebViewContentMode.image) {
      return baseUrl;
    }
    final overrideModel =
        _settings().paneOverrideForPane(paneIndex)?.modelId?.trim() ?? '';
    if (overrideModel.isEmpty) return baseUrl;
    return AppSettings.aiStudioImageUrlForModel(baseUrl, overrideModel);
  }

  static bool isGoogleLoginUrl(String? url) {
    if (url == null || url.trim().isEmpty) return false;
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.userInfo.isNotEmpty) return false;
    if (uri.scheme.toLowerCase() != 'https') return false;
    if (uri.hasPort && uri.port != 443) return false;
    final host = AppSettings.canonicalHost(uri.host);
    return host == 'accounts.google.com' ||
        host.endsWith('.accounts.google.com');
  }

  static bool isAiStudioUrl(String? url) {
    if (url == null || url.trim().isEmpty) return false;
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.userInfo.isNotEmpty) return false;
    if (uri.scheme.toLowerCase() != 'https') return false;
    if (uri.hasPort && uri.port != 443) return false;
    return AppSettings.canonicalHost(uri.host) == 'aistudio.google.com';
  }

  static bool isSameNormalizedUrl(String currentUrl, String targetUrl) {
    final cur = Uri.tryParse(currentUrl.trim());
    final tgt = Uri.tryParse(targetUrl.trim());
    if (cur == null || tgt == null) return false;
    return cur.scheme.toLowerCase() == tgt.scheme.toLowerCase() &&
        AppSettings.canonicalHost(cur.host) ==
            AppSettings.canonicalHost(tgt.host) &&
        cur.port == tgt.port &&
        cur.path == tgt.path &&
        cur.query == tgt.query;
  }

  static Map<int, int> computeBroadcastDelays({
    required List<int> targets,
    required bool staggerEnabled,
    required int intervalMs,
  }) {
    final result = <int, int>{};
    final safeInterval = staggerEnabled ? intervalMs.clamp(0, 60000) : 0;
    for (var order = 0; order < targets.length; order++) {
      result[targets[order]] = order * safeInterval;
    }
    return result;
  }

  static Map<int, int> computeWebviewExtraSubmitDelays({
    required List<int> targets,
    required int Function(int paneIndex) accountForPane,
    int sameAccountGapMs = 1500,
    int crossPaneGapMs = 350,
  }) {
    final result = <int, int>{};
    if (targets.length <= 1) {
      for (final pane in targets) {
        result[pane] = 0;
      }
      return result;
    }
    final accountUseCounts = <int, int>{};
    for (var order = 0; order < targets.length; order++) {
      final paneIndex = targets[order];
      final accountIndex = accountForPane(paneIndex);
      final sameAccountOrder = accountUseCounts[accountIndex] ?? 0;
      accountUseCounts[accountIndex] = sameAccountOrder + 1;
      result[paneIndex] =
          sameAccountOrder * sameAccountGapMs + order * crossPaneGapMs;
    }
    return result;
  }

  static Map<String, dynamic>? parseJsReport(dynamic rawValue) {
    if (rawValue is Map) {
      return Map<String, dynamic>.from(rawValue);
    }
    if (rawValue is String && rawValue.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawValue);
        if (decoded is Map) {
          return Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }
    return null;
  }

  bool isAllowedAiStudioOrigin(String? url) {
    if (url == null || url.trim().isEmpty) return false;
    if (isGoogleLoginUrl(url)) return false;
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.userInfo.isNotEmpty) return false;
    final host = AppSettings.canonicalHost(uri.host);
    if (host.isEmpty) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') return false;
    if (host == 'aistudio.google.com') {
      return scheme == 'https' && (!uri.hasPort || uri.port == 443);
    }
    bool matchesConfiguredOrigin(String rawConfigured) {
      final configured = Uri.tryParse(rawConfigured);
      if (configured == null) return false;
      final configuredHost = AppSettings.canonicalHost(configured.host);
      return configuredHost.isNotEmpty &&
          scheme == configured.scheme.toLowerCase() &&
          host == configuredHost &&
          uri.port == configured.port;
    }

    final current = _settings();
    return matchesConfiguredOrigin(current.aiStudioUrl) ||
        matchesConfiguredOrigin(current.aiStudioImageUrl);
  }

  bool isConfiguredAiStudioDestination(String? url) =>
      isAllowedAiStudioOrigin(url);

  void updatePaneState(
    int paneIndex,
    PaneRuntimeState Function(PaneRuntimeState current) transform, {
    bool notify = true,
  }) {
    if (!isValidPaneIndex(paneIndex)) return;
    _paneStates[paneIndex] = transform(_paneStates[paneIndex]);
    if (notify) {
      _safeNotifyListeners();
    }
  }

  void setPaneStatusMessage(
    int paneIndex,
    String message, {
    bool notify = true,
  }) {
    updatePaneState(
      paneIndex,
      (s) => s.copyWith(lastStatusMessage: message),
      notify: notify,
    );
  }

  void applyReviewToLatestRecords(
    String imageId, {
    ReviewStatus? status,
    bool? isFavorite,
    String? note,
  }) {
    var changed = false;
    final latestCaptured = _latestCapturedImage;
    if (latestCaptured != null && latestCaptured.record.id == imageId) {
      _latestCapturedImage = CapturedImageEvent(
        seq: latestCaptured.seq,
        sessionId: latestCaptured.sessionId,
        record: latestCaptured.record.copyWith(
          status: status,
          isFavorite: isFavorite,
          note: note,
        ),
        isAutoCapture: latestCaptured.isAutoCapture,
        capturedAt: latestCaptured.capturedAt,
      );
      changed = true;
    }
    for (var i = 0; i < _paneStates.length; i++) {
      final latest = _paneStates[i].latestRecord;
      if (latest != null && latest.id == imageId) {
        _paneStates[i] = _paneStates[i].copyWith(
          latestRecord: latest.copyWith(
            status: status,
            isFavorite: isFavorite,
            note: note,
          ),
        );
        changed = true;
      }
    }
    if (changed) {
      _safeNotifyListeners();
    }
  }

  void handleSessionDeleted(String sessionId) {
    if (_activeSessionId == sessionId) {
      _activeSessionId = null;
    }
    var changed = false;
    if (_latestCapturedImage?.sessionId == sessionId) {
      _latestCapturedImage = null;
      changed = true;
    }
    for (var i = 0; i < _paneStates.length; i++) {
      if (_paneStates[i].latestRecord?.sessionId == sessionId) {
        _paneStates[i] = _paneStates[i].copyWith(clearLatestRecord: true);
        changed = true;
      }
    }
    if (changed) {
      _safeNotifyListeners();
    }
  }

  void clearRejectedLatestRecords({Set<String>? deletedImageIds}) {
    var changed = false;
    bool isPurged(GeneratedImageRecord? rec) {
      if (rec == null) return false;
      if (deletedImageIds != null) return deletedImageIds.contains(rec.id);
      return rec.status == ReviewStatus.rejected;
    }

    if (isPurged(_latestCapturedImage?.record)) {
      _latestCapturedImage = null;
      changed = true;
    }
    for (var i = 0; i < _paneStates.length; i++) {
      if (isPurged(_paneStates[i].latestRecord)) {
        _paneStates[i] = _paneStates[i].copyWith(clearLatestRecord: true);
        changed = true;
      }
    }
    if (changed) {
      _safeNotifyListeners();
    }
  }

  void cancelPendingSettingsSync() {
    _settingsBatchSeq++;
    for (var i = 0; i < _settingsSyncSeq.length; i++) {
      _settingsSyncSeq[i]++;
    }
    _isSyncingSettings = false;
  }

  void resetSessionContext() {
    _sessionEpoch++;
    _activeSessionId = null;
    _pendingSession = null;
  }

  void preparePendingSession({
    required String prompt,
    required List<String> referenceImagePaths,
    required String aspectRatio,
  }) {
    _sessionEpoch++;
    _activeSessionId = null;
    _pendingSession = _PendingWebviewSession(
      prompt: prompt,
      referenceImagePaths: referenceImagePaths,
      aspectRatio: aspectRatio,
    );
  }

  void resetWebPaneRuntime(int paneIndex) {
    if (!isValidPaneIndex(paneIndex)) return;
    _paneResetGen[paneIndex]++;
    _webControllers[paneIndex] = null;
    _paneCaptureNonces[paneIndex] = null;
    _paneRunSettingsQueues[paneIndex] = null;
    _paneWasOnLoginPage[paneIndex] = false;
    _settingsSyncSeq[paneIndex]++;
    _pendingRunSettingsSyncOnLoad[paneIndex] = false;
    final state = _paneStates[paneIndex];
    _paneStates[paneIndex] = state.copyWith(
      isWebLoading: false,
      currentUrl: '',
      clearLastStatusMessage: !state.isApiGenerating,
    );
  }

  void resetAllWebPanes() {
    for (var i = 0; i < 4; i++) {
      resetWebPaneRuntime(i);
    }
  }

  void resetChangedAccountPanes(AppSettings previous, AppSettings next) {
    for (var i = 0; i < 4; i++) {
      if (previous.accountIndexForPane(i) != next.accountIndexForPane(i)) {
        resetWebPaneRuntime(i);
      }
    }
  }

  void _markPendingRunSettingsSync(int paneIndex) {
    if (_isWebViewImageMode && isValidPaneIndex(paneIndex)) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = true;
    }
  }

  Future<void> _runFallbackRunSettingsSync(
    List<int> navigatedPanes, {
    required int navSeq,
    Map<int, int>? paneNavSeqs,
    int? contentModeSeq,
    int Function()? currentContentModeSeq,
  }) async {
    if (_isDisposed ||
        navSeq != _navigationSeq ||
        (contentModeSeq != null &&
            currentContentModeSeq != null &&
            contentModeSeq != currentContentModeSeq()) ||
        !_isWebViewImageMode ||
        navigatedPanes.isEmpty) {
      return;
    }
    final ok = await _delayCancellable(1200);
    if (!ok ||
        _isDisposed ||
        navSeq != _navigationSeq ||
        (contentModeSeq != null &&
            currentContentModeSeq != null &&
            contentModeSeq != currentContentModeSeq()) ||
        _isBroadcasting() ||
        _isHeadlessBusy ||
        !_isWebViewImageMode) {
      return;
    }

    final remainingPanes = <int>[];
    for (final paneIndex in navigatedPanes) {
      if (paneNavSeqs != null &&
          paneNavSeqs[paneIndex] != _paneNavigationSeq[paneIndex]) {
        continue;
      }
      if (_pendingRunSettingsSyncOnLoad[paneIndex] &&
          !_paneStates[paneIndex].isWebLoading &&
          _webControllers[paneIndex] != null) {
        _pendingRunSettingsSyncOnLoad[paneIndex] = false;
        remainingPanes.add(paneIndex);
      }
    }
    if (remainingPanes.isNotEmpty) {
      await Future.wait(
        remainingPanes.map(
          (paneIndex) => applyRunSettingsToPane(paneIndex, silent: false),
        ),
      );
    }
  }

  Future<void> navigateForContentModeSwitch({
    required WebViewContentMode nextMode,
    required int contentModeSeq,
    required int Function() currentContentModeSeq,
  }) async {
    final navSeq = ++_navigationSeq;
    resetSessionContext();
    if (nextMode != WebViewContentMode.image) {
      cancelPendingSettingsSync();
    }
    _safeNotifyListeners();

    if (_mode() != WorkspaceMode.webview) return;

    final visibleCount = _activePaneCount();
    final navigatedPanes = <int>[];
    final sameUrlPanes = <int>[];
    var loadedOrder = 0;
    for (var i = 0; i < visibleCount; i++) {
      if (_isDisposed ||
          contentModeSeq != currentContentModeSeq() ||
          navSeq != _navigationSeq ||
          _isBroadcasting() ||
          _isHeadlessBusy ||
          _mode() != WorkspaceMode.webview) {
        return;
      }
      final controller = _webControllers[i];
      if (controller == null) continue;
      if (isGoogleLoginUrl(_paneStates[i].currentUrl)) {
        continue;
      }
      final targetUrl = targetUrlForPane(i);
      if (isSameNormalizedUrl(_paneStates[i].currentUrl, targetUrl)) {
        await installObserverOnPane(i, forceConfigUpdate: true);
        if (nextMode == WebViewContentMode.image) {
          sameUrlPanes.add(i);
        }
        continue;
      }
      if (loadedOrder > 0) {
        final ok = await _delayCancellable(200);
        if (!ok ||
            _isDisposed ||
            contentModeSeq != currentContentModeSeq() ||
            navSeq != _navigationSeq ||
            _isBroadcasting() ||
            _isHeadlessBusy ||
            _mode() != WorkspaceMode.webview) {
          return;
        }
      }
      if (!identical(_webControllers[i], controller)) continue;
      loadedOrder++;
      if (nextMode == WebViewContentMode.image) {
        _pendingRunSettingsSyncOnLoad[i] = true;
        navigatedPanes.add(i);
      }
      try {
        await controller
            .loadUrl(urlRequest: URLRequest(url: WebUri(targetUrl)))
            .timeout(_webviewCommandTimeout);
      } catch (_) {
        _pendingRunSettingsSyncOnLoad[i] = false;
        navigatedPanes.remove(i);
      }
    }
    if (sameUrlPanes.isNotEmpty &&
        !_isDisposed &&
        contentModeSeq == currentContentModeSeq() &&
        navSeq == _navigationSeq &&
        _isWebViewImageMode) {
      safeUnawaited(
        Future.wait(
          sameUrlPanes.map(
            (paneIndex) => applyRunSettingsToPane(paneIndex, silent: true),
          ),
        ),
      );
    }
    if (navigatedPanes.isNotEmpty) {
      safeUnawaited(
        _runFallbackRunSettingsSync(
          navigatedPanes,
          navSeq: navSeq,
          contentModeSeq: contentModeSeq,
          currentContentModeSeq: currentContentModeSeq,
        ),
      );
    }
  }

  Future<void> navigateAllActivePanesToActiveUrl() async {
    if (_isDisposed || _isHeadlessBusy) return;
    final navSeq = ++_navigationSeq;
    resetSessionContext();
    final count = _activePaneCount();
    final navigatedPanes = <int>[];
    final navigatedPaneSeqs = <int, int>{};
    final sameUrlPanes = <int>[];
    var loadedOrder = 0;
    for (var i = 0; i < count; i++) {
      if (_isDisposed ||
          navSeq != _navigationSeq ||
          _isBroadcasting() ||
          _isHeadlessBusy ||
          _mode() != WorkspaceMode.webview) {
        return;
      }
      final controller = _webControllers[i];
      if (controller == null) continue;
      if (isGoogleLoginUrl(_paneStates[i].currentUrl)) continue;
      final targetUrl = targetUrlForPane(i);
      if (isSameNormalizedUrl(_paneStates[i].currentUrl, targetUrl)) {
        await installObserverOnPane(i, forceConfigUpdate: true);
        if (_isWebViewImageMode) {
          sameUrlPanes.add(i);
        }
        continue;
      }
      if (loadedOrder > 0) {
        final ok = await _delayCancellable(200);
        if (!ok ||
            _isDisposed ||
            navSeq != _navigationSeq ||
            _isBroadcasting() ||
            _isHeadlessBusy ||
            _mode() != WorkspaceMode.webview) {
          return;
        }
      }
      if (!identical(_webControllers[i], controller)) continue;
      loadedOrder++;
      navigatedPaneSeqs[i] = ++_paneNavigationSeq[i];
      if (_isWebViewImageMode) {
        _pendingRunSettingsSyncOnLoad[i] = true;
        navigatedPanes.add(i);
      }
      try {
        await controller
            .loadUrl(urlRequest: URLRequest(url: WebUri(targetUrl)))
            .timeout(_webviewCommandTimeout);
      } catch (_) {
        _pendingRunSettingsSyncOnLoad[i] = false;
        navigatedPanes.remove(i);
        navigatedPaneSeqs.remove(i);
      }
    }
    if (sameUrlPanes.isNotEmpty &&
        !_isDisposed &&
        navSeq == _navigationSeq &&
        !_isBroadcasting() &&
        !_isHeadlessBusy &&
        _isWebViewImageMode) {
      safeUnawaited(
        Future.wait(
          sameUrlPanes.map(
            (paneIndex) => applyRunSettingsToPane(paneIndex, silent: true),
          ),
        ),
      );
    }
    if (navigatedPanes.isNotEmpty) {
      safeUnawaited(
        _runFallbackRunSettingsSync(
          navigatedPanes,
          navSeq: navSeq,
          paneNavSeqs: navigatedPaneSeqs,
        ),
      );
    }
  }

  Future<void> navigatePaneToTargetUrl(int paneIndex) async {
    if (_isDisposed ||
        !isValidPaneIndex(paneIndex) ||
        _isHeadlessBusy ||
        _isBroadcasting() ||
        _mode() != WorkspaceMode.webview) {
      return;
    }
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    if (isGoogleLoginUrl(_paneStates[paneIndex].currentUrl)) return;
    final targetUrl = targetUrlForPane(paneIndex);
    if (isSameNormalizedUrl(_paneStates[paneIndex].currentUrl, targetUrl)) {
      if (_isWebViewImageMode) {
        await applyRunSettingsToPane(paneIndex, silent: true);
      }
      return;
    }
    final globalNavSeq = _navigationSeq;
    final paneNavSeq = ++_paneNavigationSeq[paneIndex];
    final shouldSync = _isWebViewImageMode;
    if (shouldSync) {
      _markPendingRunSettingsSync(paneIndex);
    }
    var didLoad = false;
    try {
      await controller
          .loadUrl(urlRequest: URLRequest(url: WebUri(targetUrl)))
          .timeout(_webviewCommandTimeout);
      didLoad = true;
    } catch (_) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = false;
    }
    if (didLoad &&
        shouldSync &&
        !_isDisposed &&
        identical(_webControllers[paneIndex], controller)) {
      safeUnawaited(
        _runFallbackRunSettingsSync(
          [paneIndex],
          navSeq: globalNavSeq,
          paneNavSeqs: {paneIndex: paneNavSeq},
        ),
      );
    }
  }

  Future<void> reinstallObserversOnInitializedPanes() async {
    for (var i = 0; i < 4; i++) {
      if (_webControllers[i] != null) {
        await installObserverOnPane(i, forceConfigUpdate: true);
      }
    }
  }

  void registerWebController(
    int paneIndex,
    InAppWebViewController controller, {
    String? captureNonce,
  }) {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return;
    _webControllers[paneIndex] = controller;
    if (captureNonce != null && captureNonce.isNotEmpty) {
      _paneCaptureNonces[paneIndex] = captureNonce;
    } else {
      _paneCaptureNonces[paneIndex] = null;
    }
  }

  void unregisterWebController(
    int paneIndex,
    InAppWebViewController controller, {
    bool notify = true,
  }) {
    if (!isValidPaneIndex(paneIndex)) return;
    if (identical(_webControllers[paneIndex], controller)) {
      _paneResetGen[paneIndex]++;
      _settingsSyncSeq[paneIndex]++;
      _webControllers[paneIndex] = null;
      _paneCaptureNonces[paneIndex] = null;
      _paneRunSettingsQueues[paneIndex] = null;
      _paneWasOnLoginPage[paneIndex] = false;
      _pendingRunSettingsSyncOnLoad[paneIndex] = false;
      final current = _paneStates[paneIndex];
      final changed = current.isWebLoading || current.currentUrl.isNotEmpty;
      if (changed) {
        _paneStates[paneIndex] = current.copyWith(
          isWebLoading: false,
          currentUrl: '',
        );
        if (notify) {
          _safeNotifyListeners();
        } else {
          scheduleMicrotask(_safeNotifyListeners);
        }
      }
    }
  }

  void updateWebPaneLoading(int paneIndex, bool loading, {String? url}) {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) {
      return;
    }
    final previousUrl = _paneStates[paneIndex].currentUrl;
    final normalizedUrl = (url != null && url.trim().isNotEmpty)
        ? url.trim()
        : null;
    final effectiveUrl = normalizedUrl ?? previousUrl;
    if (normalizedUrl != null && isGoogleLoginUrl(normalizedUrl)) {
      _paneWasOnLoginPage[paneIndex] = true;
    }

    final current = _paneStates[paneIndex];
    final prevStatus = current.lastStatusMessage;
    final shouldClearStatus =
        !current.isApiGenerating &&
        ((loading && normalizedUrl != null && normalizedUrl != previousUrl) ||
            (!loading &&
                prevStatus != null &&
                prevStatus.startsWith('読み込みエラー:')));

    final nextLastStatus = shouldClearStatus ? null : prevStatus;
    final stateChanged =
        current.isWebLoading != loading ||
        current.currentUrl != effectiveUrl ||
        current.lastStatusMessage != nextLastStatus;
    if (stateChanged) {
      _paneStates[paneIndex] = current.copyWith(
        isWebLoading: loading,
        currentUrl: effectiveUrl,
        clearLastStatusMessage: shouldClearStatus,
      );
      _safeNotifyListeners();
    }

    if (!loading && _mode() == WorkspaceMode.webview) {
      _handleLoginTransitionIfNeeded(paneIndex, effectiveUrl);
    }
  }

  void updateWebPaneVisitedUrl(int paneIndex, String? url) {
    if (_isDisposed || !isValidPaneIndex(paneIndex) || url == null) return;
    final trimmedUrl = url.trim();
    if (trimmedUrl.isEmpty) return;
    if (isGoogleLoginUrl(trimmedUrl)) {
      _paneWasOnLoginPage[paneIndex] = true;
    }
    if (_paneStates[paneIndex].currentUrl != trimmedUrl) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        currentUrl: trimmedUrl,
      );
      _safeNotifyListeners();
    }
    if (!_paneStates[paneIndex].isWebLoading &&
        _mode() == WorkspaceMode.webview) {
      _handleLoginTransitionIfNeeded(paneIndex, trimmedUrl);
    }
  }

  void _handleLoginTransitionIfNeeded(int paneIndex, String effectiveUrl) {
    if (_isDisposed ||
        _mode() != WorkspaceMode.webview ||
        _isBroadcasting() ||
        _isHeadlessBusy) {
      return;
    }
    if (isConfiguredAiStudioDestination(effectiveUrl) &&
        _paneWasOnLoginPage[paneIndex]) {
      _paneWasOnLoginPage[paneIndex] = false;
      if (_needsImageModelRedirectAfterLogin(paneIndex, effectiveUrl)) {
        safeUnawaited(_navigatePaneToActiveUrl(paneIndex));
      }
      safeUnawaited(_syncSiblingLoginPanes(sourcePaneIndex: paneIndex));
    }
  }

  bool _needsImageModelRedirectAfterLogin(int paneIndex, String url) {
    if (_webViewContentMode() != WebViewContentMode.image) return false;
    final targetUri = Uri.tryParse(targetUrlForPane(paneIndex));
    final currentUri = Uri.tryParse(url);
    if (targetUri == null || currentUri == null) return false;
    final desiredModel = targetUri.queryParameters['model'];
    if (desiredModel == null || desiredModel.isEmpty) return false;
    final currentModel = currentUri.queryParameters['model'];
    if (currentModel != null && currentModel.isNotEmpty) return false;
    final path = currentUri.path;
    return path == '/prompts/new_chat' ||
        path == '/app/prompts/new_chat' ||
        path == '/' ||
        path.isEmpty;
  }

  Future<void> _navigatePaneToActiveUrl(int paneIndex) async {
    if (!isValidPaneIndex(paneIndex) ||
        _isDisposed ||
        _mode() != WorkspaceMode.webview ||
        _isBroadcasting() ||
        _isHeadlessBusy) {
      return;
    }
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    _markPendingRunSettingsSync(paneIndex);
    try {
      await controller
          .loadUrl(
            urlRequest: URLRequest(url: WebUri(targetUrlForPane(paneIndex))),
          )
          .timeout(_webviewCommandTimeout);
    } catch (_) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = false;
    }
  }

  void updateWebPaneError(int paneIndex, String description) {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) {
      return;
    }
    final current = _paneStates[paneIndex];
    final nextStatus = current.isApiGenerating
        ? current.lastStatusMessage
        : '読み込みエラー: $description';
    if (!current.isWebLoading && current.lastStatusMessage == nextStatus) {
      return;
    }
    _paneStates[paneIndex] = current.copyWith(
      isWebLoading: false,
      lastStatusMessage: nextStatus,
    );
    _safeNotifyListeners();
  }

  Future<void> _syncSiblingLoginPanes({required int sourcePaneIndex}) async {
    if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) return;
    final accountIndex = accountIndexForPane(sourcePaneIndex);
    final navSeq = _navigationSeq;
    var synced = 0;

    for (var i = 0; i < _activePaneCount(); i++) {
      if (_isDisposed ||
          _isBroadcasting() ||
          _isHeadlessBusy ||
          _mode() != WorkspaceMode.webview ||
          navSeq != _navigationSeq) {
        return;
      }
      if (i == sourcePaneIndex) continue;
      if (accountIndexForPane(i) != accountIndex) continue;
      if (!isGoogleLoginUrl(_paneStates[i].currentUrl)) continue;
      final controller = _webControllers[i];
      if (controller == null) continue;
      _paneWasOnLoginPage[i] = false;
      _markPendingRunSettingsSync(i);
      try {
        await controller
            .loadUrl(urlRequest: URLRequest(url: WebUri(targetUrlForPane(i))))
            .timeout(_webviewCommandTimeout);
        synced++;
      } catch (_) {
        _pendingRunSettingsSyncOnLoad[i] = false;
      }
    }

    if (_isDisposed ||
        _isBroadcasting() ||
        _isHeadlessBusy ||
        _mode() != WorkspaceMode.webview ||
        navSeq != _navigationSeq) {
      return;
    }
    if (synced > 0) {
      _setGlobalNotice(
        '${_settings().accountLabel(accountIndex)} のログイン完了を検知し、同じアカウントの他 $synced 画面を AI Studio へ更新しました。',
        notify: true,
      );
    }
  }

  List<int> visiblePanesForAccount(int accountIndex) {
    final result = <int>[];
    for (var i = 0; i < _activePaneCount(); i++) {
      if (accountIndexForPane(i) == accountIndex) {
        result.add(i);
      }
    }
    return result;
  }

  Future<void> openAccountLogin(int accountIndex) async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('ログイン画面を開く操作')) return;
    final targetPanes = visiblePanesForAccount(accountIndex);
    if (targetPanes.isEmpty) {
      _setGlobalNotice(
        '現在のレイアウト内に ${_settings().accountLabel(accountIndex)} が割り当てられた画面がありません。',
        notify: true,
      );
      return;
    }
    final targetPane = targetPanes.first;
    if (_webControllers[targetPane] == null) {
      _setGlobalNotice(
        '画面${targetPane + 1} が未初期化のため ${_settings().accountLabel(accountIndex)} のログイン画面を開けませんでした。',
        notify: true,
      );
      return;
    }
    final loginUrl =
        'https://accounts.google.com/AccountChooser?continue=${Uri.encodeComponent(targetUrlForPane(targetPane))}';
    final opened = await _openUrlInPaneInternal(targetPane, loginUrl);
    if (_isDisposed) return;
    if (_isBroadcasting() || _isHeadlessBusy) {
      return;
    }
    if (!opened) {
      _setGlobalNotice(
        '画面${targetPane + 1} で ${_settings().accountLabel(accountIndex)} のログイン画面を開けませんでした。',
        notify: true,
      );
      return;
    }
    _setGlobalNotice(
      '画面${targetPane + 1} で ${_settings().accountLabel(accountIndex)} のログイン画面を開きました。ログイン完了後、同じアカウントの他画面も自動更新されます。',
      notify: true,
    );
  }

  Future<void> reloadAccountPanes(int accountIndex) async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('画面を更新する操作')) return;
    if (_mode() != WorkspaceMode.webview) return;
    final navSeq = ++_navigationSeq;
    final targetPanes = visiblePanesForAccount(accountIndex);
    final navigatedPanes = <int>[];
    final navigatedPaneSeqs = <int, int>{};
    var loadedOrder = 0;
    var didResetSession = false;
    for (final paneIndex in targetPanes) {
      if (_isDisposed ||
          navSeq != _navigationSeq ||
          _isBroadcasting() ||
          _isHeadlessBusy ||
          _mode() != WorkspaceMode.webview) {
        return;
      }
      final controller = _webControllers[paneIndex];
      if (controller == null) continue;
      if (loadedOrder > 0) {
        final ok = await _delayCancellable(200);
        if (!ok ||
            _isDisposed ||
            navSeq != _navigationSeq ||
            _isBroadcasting() ||
            _isHeadlessBusy ||
            _mode() != WorkspaceMode.webview) {
          return;
        }
      }
      if (!identical(_webControllers[paneIndex], controller)) continue;
      if (!didResetSession) {
        resetSessionContext();
        didResetSession = true;
      }
      navigatedPaneSeqs[paneIndex] = ++_paneNavigationSeq[paneIndex];
      if (_isWebViewImageMode) {
        _markPendingRunSettingsSync(paneIndex);
        navigatedPanes.add(paneIndex);
      }
      try {
        await controller
            .loadUrl(
              urlRequest: URLRequest(url: WebUri(targetUrlForPane(paneIndex))),
            )
            .timeout(_webviewCommandTimeout);
        loadedOrder++;
      } catch (_) {
        _pendingRunSettingsSyncOnLoad[paneIndex] = false;
        navigatedPanes.remove(paneIndex);
        navigatedPaneSeqs.remove(paneIndex);
      }
    }
    if (_isDisposed ||
        navSeq != _navigationSeq ||
        _isBroadcasting() ||
        _isHeadlessBusy ||
        _mode() != WorkspaceMode.webview) {
      return;
    }
    if (navigatedPanes.isNotEmpty) {
      safeUnawaited(
        _runFallbackRunSettingsSync(
          navigatedPanes,
          navSeq: navSeq,
          paneNavSeqs: navigatedPaneSeqs,
        ),
      );
    }
    if (loadedOrder > 0) {
      _setGlobalNotice(
        '${_settings().accountLabel(accountIndex)} の $loadedOrder 画面を AI Studio へ更新しました。',
        notify: true,
      );
    } else if (targetPanes.isNotEmpty) {
      _setGlobalNotice(
        '${_settings().accountLabel(accountIndex)} の更新可能な画面がありませんでした。',
        notify: true,
      );
    }
  }

  Future<bool> logoutAccount(int accountIndex) async {
    if (_isDisposed) return false;
    if (_rejectIfBroadcasting('ログアウトする操作')) return false;
    final cleared = await _profileManager.clearAccountCookies(accountIndex);
    if (_isDisposed) return false;
    final label = _settings().accountLabel(accountIndex);
    if (_isBroadcasting() ||
        _isHeadlessBusy ||
        _mode() != WorkspaceMode.webview) {
      _setGlobalNotice(
        cleared
            ? (_mode() != WorkspaceMode.webview
                  ? '$label からログアウトしました（API モード中のため画面の再読み込みはスキップしました）。'
                  : '$label からログアウトしました（一斉送信中/自動生成中のため画面の再読み込みはスキップしました）。')
            : '$label の Cookie 削除に失敗しました。',
        notify: true,
      );
      return cleared;
    }
    final targetPanes = visiblePanesForAccount(accountIndex);
    String notice;
    if (cleared) {
      final navSeq = ++_navigationSeq;
      final navigatedPanes = <int>[];
      final navigatedPaneSeqs = <int, int>{};
      var loadedOrder = 0;
      var didResetSession = false;
      for (final paneIndex in targetPanes) {
        if (_isDisposed ||
            navSeq != _navigationSeq ||
            _isBroadcasting() ||
            _isHeadlessBusy ||
            _mode() != WorkspaceMode.webview) {
          return true;
        }
        final controller = _webControllers[paneIndex];
        if (controller == null) continue;
        if (loadedOrder > 0) {
          final ok = await _delayCancellable(200);
          if (!ok ||
              _isDisposed ||
              navSeq != _navigationSeq ||
              _isBroadcasting() ||
              _isHeadlessBusy ||
              _mode() != WorkspaceMode.webview) {
            return true;
          }
        }
        if (!identical(_webControllers[paneIndex], controller)) continue;
        if (!didResetSession) {
          resetSessionContext();
          didResetSession = true;
        }
        _paneWasOnLoginPage[paneIndex] = false;
        navigatedPaneSeqs[paneIndex] = ++_paneNavigationSeq[paneIndex];
        if (_isWebViewImageMode) {
          _markPendingRunSettingsSync(paneIndex);
          navigatedPanes.add(paneIndex);
        }
        try {
          await controller
              .loadUrl(
                urlRequest: URLRequest(url: WebUri(targetUrlForPane(paneIndex))),
              )
              .timeout(_webviewCommandTimeout);
          loadedOrder++;
        } catch (_) {
          _pendingRunSettingsSyncOnLoad[paneIndex] = false;
          navigatedPanes.remove(paneIndex);
          navigatedPaneSeqs.remove(paneIndex);
        }
      }
      if (_isDisposed ||
          navSeq != _navigationSeq ||
          _isBroadcasting() ||
          _isHeadlessBusy ||
          _mode() != WorkspaceMode.webview) {
        return true;
      }
      if (navigatedPanes.isNotEmpty) {
        safeUnawaited(
          _runFallbackRunSettingsSync(
            navigatedPanes,
            navSeq: navSeq,
            paneNavSeqs: navigatedPaneSeqs,
          ),
        );
      }
      notice = loadedOrder > 0
          ? '$label からログアウトしました（$loadedOrder 画面を再読み込み）。'
          : '$label からログアウトしました（対象画面は未初期化のため再読み込みをスキップしました）。';
    } else {
      notice = '$label の Cookie 削除に失敗しました。';
    }
    _setGlobalNotice(notice, notify: true);
    return cleared;
  }

  Future<void> reloadPane(int paneIndex) async {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return;
    if (_rejectIfBroadcasting('画面をリロードする操作')) return;
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    final globalNavSeq = _navigationSeq;
    final paneNavSeq = ++_paneNavigationSeq[paneIndex];
    final shouldSync = _isWebViewImageMode;
    if (shouldSync) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = true;
    }
    var didReload = false;
    try {
      await controller.reload().timeout(_webviewCommandTimeout);
      didReload = true;
    } catch (_) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = false;
    }
    if (didReload &&
        shouldSync &&
        !_isDisposed &&
        identical(_webControllers[paneIndex], controller)) {
      safeUnawaited(
        _runFallbackRunSettingsSync(
          [paneIndex],
          navSeq: globalNavSeq,
          paneNavSeqs: {paneIndex: paneNavSeq},
        ),
      );
    }
  }

  Future<void> openUrlInPane(int paneIndex, String url) async {
    await _openUrlInPaneInternal(paneIndex, url);
  }

  Future<bool> _openUrlInPaneInternal(int paneIndex, String url) async {
    if (!isValidPaneIndex(paneIndex) || _isDisposed) return false;
    if (_rejectIfBroadcasting('画面を移動する操作')) return false;
    if (!AppSettings.isValidAiStudioUrl(url) ||
        (!isConfiguredAiStudioDestination(url) && !isGoogleLoginUrl(url))) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '無効または許可されていない URL のため移動をブロックしました',
      );
      _safeNotifyListeners();
      return false;
    }
    final controller = _webControllers[paneIndex];
    if (controller == null) return false;
    final globalNavSeq = _navigationSeq;
    final paneNavSeq = ++_paneNavigationSeq[paneIndex];
    final shouldSync =
        _isWebViewImageMode && isConfiguredAiStudioDestination(url);
    _pendingRunSettingsSyncOnLoad[paneIndex] = shouldSync;
    var didLoad = false;
    try {
      await controller
          .loadUrl(urlRequest: URLRequest(url: WebUri(url.trim())))
          .timeout(_webviewCommandTimeout);
      didLoad = true;
    } catch (_) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = false;
      return false;
    }
    if (didLoad &&
        shouldSync &&
        !_isDisposed &&
        identical(_webControllers[paneIndex], controller)) {
      safeUnawaited(
        _runFallbackRunSettingsSync(
          [paneIndex],
          navSeq: globalNavSeq,
          paneNavSeqs: {paneIndex: paneNavSeq},
        ),
      );
    }
    return didLoad;
  }

  Future<void> openAllPanesToAiStudio() async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('全画面を移動する操作')) return;
    final navSeq = ++_navigationSeq;
    resetSessionContext();
    final shouldSyncRunSettings = _isWebViewImageMode;
    final count = _activePaneCount();
    final navigatedPanes = <int>[];
    final navigatedPaneSeqs = <int, int>{};

    for (var i = 0; i < count; i++) {
      if (_isDisposed ||
          navSeq != _navigationSeq ||
          _isBroadcasting() ||
          _isHeadlessBusy ||
          _mode() != WorkspaceMode.webview) {
        return;
      }
      final controller = _webControllers[i];
      if (controller == null) continue;
      if (navigatedPanes.isNotEmpty) {
        final ok = await _delayCancellable(200);
        if (!ok ||
            _isDisposed ||
            navSeq != _navigationSeq ||
            _isBroadcasting() ||
            _isHeadlessBusy ||
            _mode() != WorkspaceMode.webview) {
          return;
        }
      }
      if (!identical(_webControllers[i], controller)) continue;
      navigatedPaneSeqs[i] = ++_paneNavigationSeq[i];
      if (shouldSyncRunSettings) {
        _pendingRunSettingsSyncOnLoad[i] = true;
      }
      navigatedPanes.add(i);
      try {
        await controller
            .loadUrl(urlRequest: URLRequest(url: WebUri(targetUrlForPane(i))))
            .timeout(_webviewCommandTimeout);
      } catch (_) {
        _pendingRunSettingsSyncOnLoad[i] = false;
        navigatedPanes.remove(i);
        navigatedPaneSeqs.remove(i);
      }
    }

    if (navigatedPanes.isNotEmpty) {
      safeUnawaited(
        _runFallbackRunSettingsSync(
          navigatedPanes,
          navSeq: navSeq,
          paneNavSeqs: navigatedPaneSeqs,
        ),
      );
    }
  }

  Future<PaneOriginRejectionReason?> _checkPaneOriginRejectionReason(
    int paneIndex,
    InAppWebViewController controller,
  ) async {
    if (!isValidPaneIndex(paneIndex)) {
      return PaneOriginRejectionReason.invalidPane;
    }
    // 注入直前は必ず WebView の実 URL のみを検証し、取得失敗時はフェイルクローズする（TOCTOU 対策）。
    String currentUrl = '';
    try {
      currentUrl =
          (await controller.getUrl().timeout(_webviewUrlTimeout))
                  ?.toString()
                  .trim() ??
              '';
    } catch (_) {
      return PaneOriginRejectionReason.loading;
    }
    if (currentUrl.isEmpty) {
      return PaneOriginRejectionReason.loading;
    }
    if (isGoogleLoginUrl(currentUrl)) {
      return PaneOriginRejectionReason.loginPage;
    }
    if (_paneStates[paneIndex].isWebLoading) {
      return PaneOriginRejectionReason.loading;
    }
    if (!isAllowedAiStudioOrigin(currentUrl)) {
      return PaneOriginRejectionReason.disallowedOrigin;
    }
    return null;
  }

  Future<String?> checkPaneOriginRejection(
    int paneIndex,
    InAppWebViewController controller,
  ) async {
    final reason = await _checkPaneOriginRejectionReason(paneIndex, controller);
    return reason?.broadcastMessage;
  }

  Future<bool> installObserverOnPane(
    int paneIndex, {
    bool forceConfigUpdate = false,
    bool resetPostSubmit = false,
  }) async {
    if (_isDisposed) return false;
    if (!forceConfigUpdate && _mode() != WorkspaceMode.webview) return false;
    if (!forceConfigUpdate && !_effectiveAutoCapture()) return false;
    if (!isValidPaneIndex(paneIndex)) return false;
    final controller = _webControllers[paneIndex];
    if (controller == null) return false;
    final rejection = await checkPaneOriginRejection(paneIndex, controller);
    if (rejection != null ||
        _isDisposed ||
        (!forceConfigUpdate && _mode() != WorkspaceMode.webview) ||
        !identical(_webControllers[paneIndex], controller)) {
      return false;
    }
    final script = AiStudioJsBridge.buildImageObserverScript(
      paneIndex: paneIndex,
      selectors: _settings().selectorConfig,
      autoCaptureEnabled: _effectiveAutoCapture(),
      requirePostSubmit: _headlessBatch.isRunning,
      resetPostSubmit: resetPostSubmit,
      captureNonce: _paneCaptureNonces[paneIndex],
    );
    try {
      await controller
          .evaluateJavascript(source: script)
          .timeout(_webviewCommandTimeout);
      return true;
    } catch (e) {
      debugPrint(
        'installObserverOnPane($paneIndex) failed: ${e.runtimeType}',
      );
      return false;
    }
  }

  Future<Map<String, dynamic>?> inspectPaneGenerationStatus(
    int paneIndex,
  ) async {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return null;
    final controller = _webControllers[paneIndex];
    if (controller == null) return null;
    final rejection = await checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed ||
        rejection != null ||
        !identical(_webControllers[paneIndex], controller)) {
      return null;
    }
    try {
      final body = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: _settings().selectorConfig,
      );
      final res = await controller
          .callAsyncJavaScript(functionBody: body)
          .timeout(const Duration(seconds: 8));
      if (_isDisposed ||
          res?.error != null ||
          !identical(_webControllers[paneIndex], controller)) {
        return null;
      }
      return parseJsReport(res?.value);
    } catch (_) {
      return null;
    }
  }

  Future<bool> triggerPaneAutoScanQuietly(
    int paneIndex, {
    bool installObserver = false,
  }) async {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return false;
    final controller = _webControllers[paneIndex];
    if (controller == null) return false;
    try {
      var observerOk = true;
      if (installObserver) {
        observerOk = await installObserverOnPane(
          paneIndex,
          forceConfigUpdate: true,
        );
        if (_isDisposed || !identical(_webControllers[paneIndex], controller)) {
          return false;
        }
      }
      final rejection = await checkPaneOriginRejection(paneIndex, controller);
      if (_isDisposed ||
          rejection != null ||
          !identical(_webControllers[paneIndex], controller)) {
        return false;
      }
      await controller
          .evaluateJavascript(
            source:
                'window.__aiStudioMultiAutoScan && window.__aiStudioMultiAutoScan();',
          )
          .timeout(_webviewCommandTimeout);
      return observerOk;
    } catch (e) {
      debugPrint(
        'triggerPaneAutoScanQuietly($paneIndex) failed: ${e.runtimeType}',
      );
      return false;
    }
  }

  Future<bool> _installObserverAndManualScan(
    int paneIndex,
    InAppWebViewController controller,
  ) async {
    final script = AiStudioJsBridge.buildImageObserverScript(
      paneIndex: paneIndex,
      selectors: _settings().selectorConfig,
      autoCaptureEnabled: _effectiveAutoCapture(),
      captureNonce: _paneCaptureNonces[paneIndex],
    );
    await controller
        .evaluateJavascript(source: script)
        .timeout(_webviewCommandTimeout);
    if (_isDisposed ||
        _isBroadcasting() ||
        _isHeadlessBusy ||
        !identical(_webControllers[paneIndex], controller)) {
      return false;
    }
    await controller
        .evaluateJavascript(
          source:
              'window.__aiStudioMultiManualScan && window.__aiStudioMultiManualScan();',
        )
        .timeout(_webviewCommandTimeout);
    return !_isDisposed &&
        !_isBroadcasting() &&
        !_isHeadlessBusy &&
        identical(_webControllers[paneIndex], controller);
  }

  Future<bool> manualCaptureFromPane(int paneIndex) async {
    if (!isValidPaneIndex(paneIndex) || _isDisposed) return false;
    if (_rejectIfBroadcasting('画像を回収する操作')) return false;
    final controller = _webControllers[paneIndex];
    if (controller == null) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: 'WebView 未初期化',
      );
      _safeNotifyListeners();
      return false;
    }
    final rejection = await _checkPaneOriginRejectionReason(
      paneIndex,
      controller,
    );
    if (_isDisposed ||
        _isBroadcasting() ||
        _isHeadlessBusy ||
        !identical(_webControllers[paneIndex], controller)) {
      return false;
    }
    if (rejection != null) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: rejection.manualCaptureMessage,
      );
      _safeNotifyListeners();
      return false;
    }
    try {
      final completed = await _installObserverAndManualScan(
        paneIndex,
        controller,
      );
      if (!completed) {
        return false;
      }
      _setGlobalNotice('画面${paneIndex + 1} の画像スキャンを実行しました。', notify: true);
      return true;
    } catch (e) {
      if (!_isDisposed && identical(_webControllers[paneIndex], controller)) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: '画像スキャン失敗: $e',
        );
        _safeNotifyListeners();
      }
      return false;
    }
  }

  Future<int> manualCaptureFromVisiblePanes() async {
    if (_isDisposed) return 0;
    if (_rejectIfBroadcasting('画像を回収する操作')) return 0;
    var triggered = 0;
    var skippedCount = 0;
    var failedCount = 0;
    for (var i = 0; i < _activePaneCount(); i++) {
      if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
        break;
      }
      final controller = _webControllers[i];
      if (controller == null) {
        skippedCount++;
        continue;
      }
      final rejection = await _checkPaneOriginRejectionReason(i, controller);
      if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
        break;
      }
      if (!identical(_webControllers[i], controller)) {
        skippedCount++;
        continue;
      }
      if (rejection != null) {
        skippedCount++;
        continue;
      }
      try {
        final completed = await _installObserverAndManualScan(i, controller);
        if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
          break;
        }
        if (completed) {
          triggered++;
        } else {
          skippedCount++;
        }
      } catch (_) {
        failedCount++;
      }
    }
    if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
      return triggered;
    }
    final detail = (skippedCount > 0 || failedCount > 0)
        ? '（スキップ: $skippedCount / 失敗: $failedCount）'
        : '';
    _setGlobalNotice('$triggered 画面から画像スキャンを実行しました。$detail', notify: true);
    return triggered;
  }

  Future<String> _ensureWebviewSessionId() async {
    final epoch = _sessionEpoch;
    final current = _activeSessionId;
    if (current != null && !_library.isSessionDeleted(current)) {
      return current;
    }
    if (current != null) {
      _activeSessionId = null;
    }

    final pending = _pendingSessionFuture;
    if (pending != null && _pendingSessionEpoch == epoch) {
      return pending;
    }

    final pendingMeta = _pendingSession;
    final future = () async {
      final session = await _library.createSession(
        prompt: (pendingMeta != null && pendingMeta.prompt.isNotEmpty)
            ? pendingMeta.prompt
            : '(WebView 自動キャプチャ)',
        referenceImagePaths:
            pendingMeta?.referenceImagePaths ??
            _referenceImages().map((e) => e.filePath).toList(),
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
        aspectRatio: pendingMeta?.aspectRatio ?? _settings().aspectRatio,
      );
      if (_isDisposed) return session.id;
      if (epoch == _sessionEpoch && !_library.isSessionDeleted(session.id)) {
        _activeSessionId = session.id;
        _pendingSession = null;
      }
      _library.cacheSession(session);
      return session.id;
    }();
    _pendingSessionFuture = future;
    _pendingSessionEpoch = epoch;
    try {
      return await future;
    } finally {
      if (identical(_pendingSessionFuture, future)) {
        _pendingSessionFuture = null;
      }
    }
  }

  void _setPaneStatusIfCaptureCurrent(
    int paneIndex,
    int capturePaneResetGen,
    String message,
  ) {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return;
    if (_paneResetGen[paneIndex] != capturePaneResetGen) return;
    final current = _paneStates[paneIndex];
    if (current.isApiGenerating) return;
    _paneStates[paneIndex] = current.copyWith(lastStatusMessage: message);
    _safeNotifyListeners();
  }

  Future<bool> handleWebviewCapturedImage({
    required int paneIndex,
    required String base64Data,
    required String mimeType,
    bool isAutoCapture = false,
    int remainingInBatch = 0,
  }) async {
    final result = await handleWebviewCapturedImageDetailed(
      paneIndex: paneIndex,
      base64Data: base64Data,
      mimeType: mimeType,
      isAutoCapture: isAutoCapture,
      remainingInBatch: remainingInBatch,
    );
    return result.ok;
  }

  Future<({bool ok, bool permanent})> handleWebviewCapturedImageDetailed({
    required int paneIndex,
    required String base64Data,
    required String mimeType,
    bool isAutoCapture = false,
    int remainingInBatch = 0,
  }) async {
    if (_isDisposed) return (ok: false, permanent: false);
    if (!isValidPaneIndex(paneIndex)) return (ok: false, permanent: true);
    if (isAutoCapture &&
        (!_effectiveAutoCapture() || _mode() != WorkspaceMode.webview)) {
      return (ok: false, permanent: false);
    }
    final captureEpoch = _sessionEpoch;
    final capturePaneResetGen = _paneResetGen[paneIndex];
    final (captureBatchRunSeq, captureBatchRound) = _headlessBatch
        .snapshotCaptureBatchToken();

    const maxRawLength = ((_maxCapturedImageBytes * 4) ~/ 3) + 1024 * 1024;
    if (base64Data.length > maxRawLength) {
      _setPaneStatusIfCaptureCurrent(
        paneIndex,
        capturePaneResetGen,
        '画像サイズが上限 (50MB) を超えています',
      );
      return (ok: false, permanent: true);
    }

    final trimmedMime = mimeType.trim();
    if (trimmedMime.isEmpty) {
      _setPaneStatusIfCaptureCurrent(
        paneIndex,
        capturePaneResetGen,
        '未対応または不正な画像形式のため保存できませんでした',
      );
      return (ok: false, permanent: true);
    }

    final trackInFlightHeadlessSave = _headlessBatch.beginInFlightSave(
      paneIndex: paneIndex,
      captureRunSeq: captureBatchRunSeq,
      captureRound: captureBatchRound,
      isAutoCapture: isAutoCapture,
    );
    var releasedInFlightSave = false;
    void releaseInFlightSave() {
      if (releasedInFlightSave) return;
      releasedInFlightSave = true;
      _headlessBatch.endInFlightSave(
        tracked: trackInFlightHeadlessSave,
        paneIndex: paneIndex,
        captureRunSeq: captureBatchRunSeq,
        captureRound: captureBatchRound,
      );
    }
    String? targetSessionId;

    try {
      final validatedPayload =
          base64Data.length > _computeNormalizeThresholdLength
          ? await compute(_stripAndValidateDataUriInIsolate, (
              raw: base64Data,
              declaredMime: trimmedMime,
            ))
          : ImageMediaUtils.tryStripDataUriAndValidate(
              base64Data,
              declaredMime: trimmedMime,
            );
      if (_isDisposed) return (ok: false, permanent: false);
      if (isAutoCapture &&
          (!_effectiveAutoCapture() || _mode() != WorkspaceMode.webview)) {
        return (ok: false, permanent: false);
      }
      if (captureEpoch != _sessionEpoch) return (ok: false, permanent: true);
      if (validatedPayload == null ||
          validatedPayload.mimeType == null ||
          !ImageMediaUtils.allowedRasterMimeTypes.contains(
            validatedPayload.mimeType,
          )) {
        _setPaneStatusIfCaptureCurrent(
          paneIndex,
          capturePaneResetGen,
          '未対応または不正な画像形式のため保存できませんでした',
        );
        return (ok: false, permanent: true);
      }
      final cleanedBase64 = validatedPayload.base64Data;
      final declaredCanonicalMime = validatedPayload.mimeType!;
      if (cleanedBase64.isEmpty) return (ok: false, permanent: true);
      if (cleanedBase64.length > ((_maxCapturedImageBytes * 4) ~/ 3) + 8) {
        _setPaneStatusIfCaptureCurrent(
          paneIndex,
          capturePaneResetGen,
          '画像サイズが上限 (50MB) を超えています',
        );
        return (ok: false, permanent: true);
      }

      final Uint8List bytes;
      try {
        bytes = cleanedBase64.length >= _computeBase64ThresholdLength
            ? await compute(base64Decode, cleanedBase64)
            : base64Decode(cleanedBase64);
      } on FormatException {
        _setPaneStatusIfCaptureCurrent(
          paneIndex,
          capturePaneResetGen,
          '画像データのデコードに失敗しました',
        );
        return (ok: false, permanent: true);
      }
      if (_isDisposed) return (ok: false, permanent: false);
      if (isAutoCapture &&
          (!_effectiveAutoCapture() || _mode() != WorkspaceMode.webview)) {
        return (ok: false, permanent: false);
      }
      if (captureEpoch != _sessionEpoch) return (ok: false, permanent: true);
      if (bytes.length < 1024) return (ok: false, permanent: true);
      if (bytes.length > _maxCapturedImageBytes) {
        _setPaneStatusIfCaptureCurrent(
          paneIndex,
          capturePaneResetGen,
          '画像サイズが上限 (50MB) を超えています',
        );
        return (ok: false, permanent: true);
      }

      final detectedMime = ImageMediaUtils.detectImageMimeFromBytes(bytes);
      if (detectedMime == null ||
          !ImageMediaUtils.isMatchingRasterMime(declaredCanonicalMime, bytes)) {
        _setPaneStatusIfCaptureCurrent(
          paneIndex,
          capturePaneResetGen,
          '画像データの形式が一致しないため保存できませんでした',
        );
        return (ok: false, permanent: true);
      }

      final sessionId = await _ensureWebviewSessionId();
      targetSessionId = sessionId;
      if (_isDisposed) return (ok: false, permanent: false);
      if (isAutoCapture &&
          (!_effectiveAutoCapture() || _mode() != WorkspaceMode.webview)) {
        return (ok: false, permanent: false);
      }
      if (_library.isSessionDeleted(sessionId)) {
        return (ok: true, permanent: false);
      }

      final record = await _library.persistImageBytes(
        sessionId: sessionId,
        paneIndex: paneIndex,
        bytes: bytes,
        mimeType: detectedMime,
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
      );
      if (_isDisposed) return (ok: false, permanent: false);
      if (_library.isSessionDeleted(sessionId)) {
        return (ok: true, permanent: false);
      }

      final isCurrentEpoch = captureEpoch == _sessionEpoch;
      final isCurrentPaneGen = _paneResetGen[paneIndex] == capturePaneResetGen;
      _library.recordSavedImage(
        sessionId,
        record,
        promoteToLatest: isCurrentEpoch,
        notify: false,
      );
      if (isCurrentEpoch) {
        final currentPane = _paneStates[paneIndex];
        if (isCurrentPaneGen && !currentPane.isApiGenerating) {
          _paneStates[paneIndex] = currentPane.copyWith(
            latestRecord: record,
            lastStatusMessage: '画像をライブラリに保存しました',
          );
        }
        _latestCapturedImage = CapturedImageEvent(
          seq: ++_captureEventSeq,
          sessionId: sessionId,
          record: record,
          isAutoCapture: isAutoCapture,
          capturedAt: DateTime.now(),
        );
      }
      if (isCurrentEpoch && isAutoCapture && captureBatchRunSeq != null) {
        _headlessBatch.recordCapturedImage(
          paneIndex: paneIndex,
          captureRunSeq: captureBatchRunSeq,
          captureRound: captureBatchRound,
          remainingInBatch: remainingInBatch,
        );
      }
      releaseInFlightSave();
      _safeNotifyListeners();
      try {
        await _library.refreshLibrary();
      } catch (e) {
        debugPrint('refreshLibrary failed after capture: ${e.runtimeType}');
      }
      return (ok: true, permanent: false);
    } catch (e) {
      if (_isDisposed) return (ok: false, permanent: false);
      final checkSessionId = targetSessionId ?? _activeSessionId;
      if (checkSessionId != null &&
          _library.isSessionDeleted(checkSessionId)) {
        return (ok: true, permanent: false);
      }
      _setPaneStatusIfCaptureCurrent(
        paneIndex,
        capturePaneResetGen,
        '画像保存エラー: $e',
      );
      return (ok: false, permanent: false);
    } finally {
      releaseInFlightSave();
    }
  }

  Future<void> onWebPaneLoadCompleted(int paneIndex) async {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return;
    if (!_isWebViewImageMode || _isBroadcasting() || _isHeadlessBusy) {
      return;
    }
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    final rejection = await checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed || rejection != null) return;
    final shouldProceed = await _delayCancellable(700);
    if (!shouldProceed ||
        _isDisposed ||
        _isBroadcasting() ||
        _isHeadlessBusy ||
        !_isWebViewImageMode ||
        _paneStates[paneIndex].isWebLoading) {
      return;
    }
    if (!identical(_webControllers[paneIndex], controller)) return;
    final forcedByReload = _pendingRunSettingsSyncOnLoad[paneIndex];
    _pendingRunSettingsSyncOnLoad[paneIndex] = false;
    final seqBeforeApply = _settingsSyncSeq[paneIndex];
    final applied = await applyRunSettingsToPane(
      paneIndex,
      silent: !forcedByReload,
    );
    final wasSuperseded = _settingsSyncSeq[paneIndex] > seqBeforeApply + 1;
    if (!applied &&
        !wasSuperseded &&
        forcedByReload &&
        !_isDisposed &&
        !_isBroadcasting() &&
        !_isHeadlessBusy) {
      final retryOk = await _delayCancellable(1200);
      if (!retryOk ||
          _isDisposed ||
          _isBroadcasting() ||
          _isHeadlessBusy ||
          !_isWebViewImageMode ||
          _paneStates[paneIndex].isWebLoading) {
        return;
      }
      if (!identical(_webControllers[paneIndex], controller)) return;
      await applyRunSettingsToPane(paneIndex, silent: false);
    }
  }

  Future<bool> applyRunSettingsToPane(int paneIndex, {bool silent = false}) {
    if (_isDisposed ||
        _isBroadcasting() ||
        _isHeadlessBusy ||
        !isValidPaneIndex(paneIndex) ||
        !_isWebViewImageMode) {
      return Future<bool>.value(false);
    }
    return applyRunSettingsToPaneInternalQueued(
      paneIndex,
      silent: silent,
      allowDuringHeadlessAutoBatch: false,
    );
  }

  Future<bool> applyRunSettingsToPaneInternalQueued(
    int paneIndex, {
    required bool silent,
    required bool allowDuringHeadlessAutoBatch,
  }) {
    if (_isDisposed ||
        _isBroadcasting() ||
        (!allowDuringHeadlessAutoBatch && _isHeadlessBusy) ||
        !isValidPaneIndex(paneIndex) ||
        !_isWebViewImageMode) {
      return Future<bool>.value(false);
    }
    final seq = ++_settingsSyncSeq[paneIndex];
    final previous = _paneRunSettingsQueues[paneIndex];
    final future = () async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {}
      }
      return _applyRunSettingsToPaneInternal(
        paneIndex,
        seq: seq,
        silent: silent,
        allowDuringHeadlessAutoBatch: allowDuringHeadlessAutoBatch,
      );
    }();
    final tail = future.then((_) {}, onError: (_) {});
    _paneRunSettingsQueues[paneIndex] = tail;
    unawaited(
      tail.whenComplete(() {
        if (identical(_paneRunSettingsQueues[paneIndex], tail)) {
          _paneRunSettingsQueues[paneIndex] = null;
        }
      }),
    );
    return future;
  }

  Future<bool> _applyRunSettingsToPaneInternal(
    int paneIndex, {
    required int seq,
    required bool silent,
    required bool allowDuringHeadlessAutoBatch,
  }) async {
    if (_isDisposed ||
        _isBroadcasting() ||
        (!allowDuringHeadlessAutoBatch && _isHeadlessBusy) ||
        !isValidPaneIndex(paneIndex) ||
        !_isWebViewImageMode ||
        seq != _settingsSyncSeq[paneIndex]) {
      return false;
    }
    final controller = _webControllers[paneIndex];
    if (controller == null) {
      if (!silent) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: 'WebView 未初期化',
        );
        _safeNotifyListeners();
      }
      return false;
    }
    final rejection = await checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed ||
        _isBroadcasting() ||
        (!allowDuringHeadlessAutoBatch && _isHeadlessBusy) ||
        !_isWebViewImageMode ||
        seq != _settingsSyncSeq[paneIndex] ||
        !identical(_webControllers[paneIndex], controller)) {
      return false;
    }
    if (rejection != null) {
      if (!silent) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: rejection,
        );
        _safeNotifyListeners();
      }
      return false;
    }

    final current = _settings();
    final globalPreset = _selectedImageModelPreset();
    final paneModelId = current.effectiveModelIdForPane(
      paneIndex,
      baseModelId: globalPreset.id,
    );
    final preset =
        GeminiImageModelPreset.findByModelId(paneModelId) ?? globalPreset;
    final override = current.paneOverrideForPane(paneIndex);
    final resolutionValue = preset
        .normalizeResolution(override?.imageResolution ?? current.imageResolution)
        .apiValue;
    final thinkingValue = preset.thinkingApiValue(
      override?.thinkingLevel ?? current.thinkingLevel,
    );
    final aspectRatioValue = AppSettings.normalizeAspectRatio(
      current.aspectRatio,
    );

    try {
      final functionBody = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: current.selectorConfig,
        resolution: resolutionValue,
        thinkingLevel: thinkingValue,
        aspectRatio: aspectRatioValue,
        readyTimeoutMs: _applyRunSettingsReadyTimeoutMs,
      );
      final asyncResult = await controller
          .callAsyncJavaScript(functionBody: functionBody)
          .timeout(
            AiStudioJsBridge.recommendedApplyRunSettingsTimeout(
              _applyRunSettingsReadyTimeoutMs,
            ),
          );
      if (_isDisposed ||
          _isBroadcasting() ||
          (!allowDuringHeadlessAutoBatch && _isHeadlessBusy) ||
          !_isWebViewImageMode ||
          seq != _settingsSyncSeq[paneIndex] ||
          !identical(_webControllers[paneIndex], controller)) {
        return false;
      }

      if (asyncResult?.error != null) {
        if (!silent) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: '設定同期エラー: ${asyncResult!.error}',
          );
          _safeNotifyListeners();
        }
        return false;
      }

      final report = parseJsReport(asyncResult?.value);
      if (report == null) {
        if (!silent) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: '設定同期の結果を取得できませんでした',
          );
          _safeNotifyListeners();
        }
        return false;
      }

      if (report['error'] != null) {
        if (!silent) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: '設定同期エラー: ${report['error']}',
          );
          _safeNotifyListeners();
        }
        return false;
      }

      final resultsRaw = report['results'];
      final results = resultsRaw is Map
          ? Map<String, dynamic>.from(resultsRaw)
          : <String, dynamic>{};

      var appliedCount = 0;
      var okCount = 0;
      var failedCount = 0;
      for (final entry in results.values) {
        if (entry is! Map) continue;
        final status = entry['status']?.toString() ?? '';
        if (status == 'applied') {
          appliedCount++;
          okCount++;
        } else if (status == 'already_set') {
          okCount++;
        } else if (status != 'skipped' && status.isNotEmpty) {
          failedCount++;
        }
      }

      final success = okCount > 0 && failedCount == 0;
      if (!silent || appliedCount > 0) {
        final msg = failedCount > 0
            ? '設定一部未反映 (反映:$okCount / 未反映:$failedCount)'
            : (okCount > 0 ? '設定同期OK' : '設定を反映できませんでした');
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: msg,
        );
        _safeNotifyListeners();
      }
      return success;
    } catch (e) {
      if (_isDisposed ||
          _isBroadcasting() ||
          (!allowDuringHeadlessAutoBatch && _isHeadlessBusy) ||
          !_isWebViewImageMode ||
          seq != _settingsSyncSeq[paneIndex] ||
          !identical(_webControllers[paneIndex], controller) ||
          _paneStates[paneIndex].isApiGenerating) {
        return false;
      }
      if (!silent) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: '設定同期失敗: $e',
        );
        _safeNotifyListeners();
      }
      return false;
    }
  }

  Future<void> applyRunSettingsToWebviews({
    bool silent = false,
    String? actionLabel,
  }) async {
    if (_isDisposed ||
        _isBroadcasting() ||
        _isHeadlessBusy ||
        !_isWebViewImageMode) {
      return;
    }
    final count = _activePaneCount();
    final readyPanes = <int>[];
    for (var i = 0; i < count; i++) {
      if (_webControllers[i] != null) {
        readyPanes.add(i);
      }
    }
    if (readyPanes.isEmpty) {
      if (!silent && actionLabel != null) {
        _setGlobalNotice(
          '$actionLabel を保存しました（WebView 準備完了後に自動反映されます）。',
          notify: true,
        );
      }
      return;
    }

    final batchSeq = ++_settingsBatchSeq;
    _isSyncingSettings = true;
    _safeNotifyListeners();

    var successCount = 0;
    try {
      final results = await Future.wait(
        readyPanes.map(
          (paneIndex) => applyRunSettingsToPane(paneIndex, silent: silent),
        ),
      );
      for (final ok in results) {
        if (ok) successCount++;
      }
    } finally {
      if (!_isDisposed && batchSeq == _settingsBatchSeq) {
        _isSyncingSettings = false;
        if (!silent && _isWebViewImageMode) {
          final prefix = actionLabel != null ? '$actionLabel を' : 'WebView 設定を';
          final unapplied = readyPanes.length - successCount;
          _setGlobalNotice(
            unapplied == 0
                ? '$prefix全${readyPanes.length}画面へ反映しました。'
                : '$prefix ${readyPanes.length}画面中 $successCount画面へ反映しました（未反映 $unapplied画面: ページ上の項目名を確認してください）。',
            notify: false,
          );
        }
        _safeNotifyListeners();
      }
    }
  }

  Future<String?> _encodeReferenceFilesJson(
    List<ReferenceImageItem> refsSnapshot,
  ) async {
    final validated = await ReferenceImageItem.readValidatedList(
      refsSnapshot,
      maxSingleBytes: _maxSingleWebviewRefBytes,
      maxTotalBytes: _maxTotalWebviewRefBytes,
      singleLimitLabel: 'WebView 送信上限 (15MB)',
      totalLimitLabel: 'WebView 送信上限 (30MB)',
      isCancelled: () => _isDisposed,
    );
    if (_isDisposed || validated.isEmpty) return null;
    final refPayloads = <Map<String, String>>[];
    var totalRawBytes = 0;
    for (final entry in validated) {
      if (_isDisposed) return null;
      totalRawBytes += entry.bytes.length;
      final encoded = entry.bytes.length >= _computeBase64ThresholdLength
          ? await compute(base64Encode, entry.bytes)
          : base64Encode(entry.bytes);
      refPayloads.add({
        'name': entry.item.fileName,
        'mimeType': entry.mimeType,
        'base64': encoded,
      });
    }
    validated.clear();
    if (_isDisposed) return null;
    return totalRawBytes > _computeBase64ThresholdLength
        ? await compute(_encodeJsonPayload, refPayloads)
        : jsonEncode(refPayloads);
  }

  Future<void> broadcastToWebviews({
    required String prompt,
    required List<int> targets,
    required bool autoSubmit,
    required Future<void> Function() refreshLibraryAfterOperation,
    Map<int, String>? perPanePrompts,
  }) async {
    final seenTargets = <int>{};
    final validTargets = <int>[
      for (final paneIndex in targets)
        if (isValidPaneIndex(paneIndex) && seenTargets.add(paneIndex))
          paneIndex,
    ];
    final refsSnapshot = List<ReferenceImageItem>.of(_referenceImages());
    final String? preEncodedFilesJson;
    try {
      preEncodedFilesJson = await _encodeReferenceFilesJson(refsSnapshot);
      if (_isDisposed) return;
    } catch (e) {
      if (_isDisposed) return;
      _setGlobalNotice('参照画像の読み込みに失敗しました: $e', notify: true);
      return;
    }

    final activeTargets = <int>[];
    var skippedCount = 0;
    var paneStatusUpdated = false;
    for (final paneIndex in validTargets) {
      if (_isDisposed) return;
      final controller = _webControllers[paneIndex];
      if (controller == null) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: 'WebView 未初期化',
        );
        paneStatusUpdated = true;
        skippedCount++;
        continue;
      }
      final rejection = await checkPaneOriginRejection(paneIndex, controller);
      if (_isDisposed) return;
      if (!identical(_webControllers[paneIndex], controller)) {
        skippedCount++;
        continue;
      }
      if (rejection != null) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: rejection,
        );
        paneStatusUpdated = true;
        skippedCount++;
        continue;
      }
      activeTargets.add(paneIndex);
    }

    if (activeTargets.isEmpty) {
      if (paneStatusUpdated) {
        _safeNotifyListeners();
      }
      final skipNote = skippedCount > 0 ? '（スキップ: $skippedCount 画面）' : '';
      _setGlobalNotice(
        'WebView ${validTargets.length} 画面中 0 画面へ送信しました（送信可能な AI Studio 画面がありません）。$skipNote',
        notify: true,
      );
      return;
    }

    final current = _settings();
    preparePendingSession(
      prompt: prompt,
      referenceImagePaths: refsSnapshot.map((e) => e.filePath).toList(),
      aspectRatio: current.aspectRatio,
    );

    final userStaggerDelays = autoSubmit
        ? computeBroadcastDelays(
            targets: activeTargets,
            staggerEnabled: current.broadcastStaggerEnabled,
            intervalMs: current.broadcastStaggerIntervalMs,
          )
        : {for (final pane in activeTargets) pane: 0};
    final accountProtectionDelays = autoSubmit
        ? computeWebviewExtraSubmitDelays(
            targets: activeTargets,
            accountForPane: accountIndexForPane,
          )
        : {for (final pane in activeTargets) pane: 0};
    final staggerDelays = <int, int>{
      for (final pane in activeTargets)
        pane: max(
          userStaggerDelays[pane] ?? 0,
          accountProtectionDelays[pane] ?? 0,
        ),
    };

    final broadcastCallsByPrompt = <String, JsCallPayload>{};

    for (final paneIndex in activeTargets) {
      final delayMs = staggerDelays[paneIndex] ?? 0;
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: delayMs > 0
            ? '送信待機中 (${(delayMs / 1000).toStringAsFixed(1)}s後)...'
            : (autoSubmit ? '注入・送信中...' : 'プロンプト注入中...'),
      );
    }
    _safeNotifyListeners();

    var successCount = 0;
    var unsubmittedCount = 0;
    var failedCount = 0;
    var rateLimitedCount = 0;
    await Future.wait(
      activeTargets.map((paneIndex) async {
        final delayMs = staggerDelays[paneIndex] ?? 0;
        if (delayMs > 0) {
          final shouldProceed = await _delayCancellable(delayMs);
          if (!shouldProceed) {
            skippedCount++;
            return;
          }
        }
        if (_isDisposed) return;

        final controller = _webControllers[paneIndex];
        if (controller == null) {
          skippedCount++;
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: 'WebView 未初期化',
          );
          _safeNotifyListeners();
          return;
        }
        final rejection = await checkPaneOriginRejection(paneIndex, controller);
        if (_isDisposed) return;
        if (!identical(_webControllers[paneIndex], controller)) {
          skippedCount++;
          return;
        }
        if (rejection != null) {
          skippedCount++;
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: rejection,
          );
          _safeNotifyListeners();
          return;
        }

        if (delayMs > 0) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: autoSubmit ? '注入・送信中...' : 'プロンプト注入中...',
          );
          _safeNotifyListeners();
        }

        try {
          await installObserverOnPane(paneIndex);
          if (_isDisposed || !identical(_webControllers[paneIndex], controller)) {
            skippedCount++;
            return;
          }
          final postInstallRejection = await checkPaneOriginRejection(
            paneIndex,
            controller,
          );
          if (_isDisposed || !identical(_webControllers[paneIndex], controller)) {
            skippedCount++;
            return;
          }
          if (postInstallRejection != null) {
            skippedCount++;
            _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
              lastStatusMessage: postInstallRejection,
            );
            _safeNotifyListeners();
            return;
          }
          final panePrompt = perPanePrompts?[paneIndex] ?? prompt;
          final baseCall = broadcastCallsByPrompt.putIfAbsent(
            panePrompt,
            () => AiStudioJsBridge.buildBroadcastCall(
              prompt: panePrompt,
              preEncodedFilesJson: preEncodedFilesJson,
              selectors: current.selectorConfig,
              autoSubmit: autoSubmit,
              extraSubmitDelayMs: 0,
              isBatch: false,
            ),
          );
          final submitEpoch = nextSubmitEpoch();
          final basePayload =
              baseCall.arguments['payload'] as Map<String, dynamic>;
          final paneArguments = <String, dynamic>{
            'payload': <String, dynamic>{
              ...basePayload,
              'submitEpoch': submitEpoch,
            },
          };
          final CallAsyncJavaScriptResult? asyncResult;
          try {
            asyncResult = await controller
                .callAsyncJavaScript(
                  functionBody: baseCall.functionBody,
                  arguments: paneArguments,
                )
                .timeout(const Duration(seconds: 30));
          } on TimeoutException {
            unawaited(
              controller
                  .evaluateJavascript(
                    source:
                        'window.__aiStudioMultiAbortBroadcast?.($submitEpoch);',
                  )
                  .timeout(const Duration(seconds: 5))
                  .then((_) {}, onError: (_) {}),
            );
            rethrow;
          }
          if (_isDisposed || !identical(_webControllers[paneIndex], controller)) {
            skippedCount++;
            return;
          }
          if (asyncResult?.error != null) {
            failedCount++;
            _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
              lastStatusMessage: '注入エラー: ${asyncResult!.error}',
            );
            _safeNotifyListeners();
            return;
          }

          final parsed = parseJsReport(asyncResult?.value);

          String statusMsg = '送信完了';
          if (parsed != null) {
            final isRateLimited = parsed['rateLimited'] == true;
            if (isRateLimited) {
              rateLimitedCount++;
            }
            if (parsed['error'] != null) {
              failedCount++;
              statusMsg = '注入エラー: ${parsed['error']}';
            } else {
              final submitted = parsed['submitted'] == true;
              final filesInjected = parsed['filesInjected'] ?? 0;
              if (autoSubmit && !submitted) {
                unsubmittedCount++;
                final detail = parsed['submitDetail']?.toString();
                statusMsg = isRateLimited
                    ? 'レート制限検知 / 未送信'
                    : ((detail != null && detail.isNotEmpty)
                          ? '入力OK / 未送信 ($detail)'
                          : '入力OK / 未送信');
              } else {
                successCount++;
                statusMsg = isRateLimited
                    ? 'レート制限検知 (画像:$filesInjected / 送信:$submitted)'
                    : '注入OK (画像:$filesInjected / 送信:$submitted)';
              }
            }
          } else {
            if (autoSubmit) {
              unsubmittedCount++;
            } else {
              failedCount++;
            }
            statusMsg = '注入結果を取得できませんでした';
          }
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: statusMsg,
          );
          _safeNotifyListeners();
        } catch (e) {
          failedCount++;
          if (_isDisposed || !identical(_webControllers[paneIndex], controller)) {
            return;
          }
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: '実行失敗: $e',
          );
          _safeNotifyListeners();
        }
      }),
    );

    if (_isDisposed) return;
    final statusExtras = <String>[
      if (autoSubmit && unsubmittedCount > 0) '未送信: $unsubmittedCount 画面',
      if (failedCount > 0) '失敗: $failedCount 画面',
      if (skippedCount > 0) 'スキップ: $skippedCount 画面',
    ];
    final extraNote = statusExtras.isNotEmpty
        ? '（${statusExtras.join(' / ')}）'
        : '';
    final rateLimitNote = rateLimitedCount > 0
        ? ' ⚠️ $rateLimitedCount 画面でレート制限/アクセス制限を検知しました。タイムラグ間隔を広げるか少し待ってください。'
        : '';
    if (!autoSubmit) {
      _setGlobalNotice(
        'WebView ${validTargets.length} 画面中 $successCount 画面へプロンプトを注入しました$extraNote。$rateLimitNote',
        notify: false,
      );
    } else {
      _setGlobalNotice(
        'WebView ${validTargets.length} 画面中 $successCount 画面へ一斉送信しました$extraNote。$rateLimitNote',
        notify: false,
      );
    }
    await refreshLibraryAfterOperation();
  }

  HeadlessBatchWebViewAdapter createHeadlessBatchAdapter() {
    return HeadlessBatchWebViewAdapter(
      controllerForPane: controllerForPane,
      isPaneWebLoading: (p) => isValidPaneIndex(p) && _paneStates[p].isWebLoading,
      setPaneStatusMessage: setPaneStatusMessage,
      checkPaneOriginRejection: checkPaneOriginRejection,
      installObserverOnPane: installObserverOnPane,
      installObserverOnPaneResult: installObserverOnPane,
      applyRunSettingsForBatch: (paneIndex) =>
          applyRunSettingsToPaneInternalQueued(
            paneIndex,
            silent: true,
            allowDuringHeadlessAutoBatch: true,
          ),
      inspectPaneGenerationStatus: inspectPaneGenerationStatus,
      triggerPaneAutoScanQuietly: triggerPaneAutoScanQuietly,
      triggerPaneAutoScanQuietlyResult: triggerPaneAutoScanQuietly,
      parseJsReport: parseJsReport,
      prepareBatchSession: preparePendingSession,
      computeBroadcastDelays: computeBroadcastDelays,
      computeWebviewExtraSubmitDelays: computeWebviewExtraSubmitDelays,
      accountIndexForPane: accountIndexForPane,
      targetUrlForPane: targetUrlForPane,
      nextSubmitEpoch: nextSubmitEpoch,
    );
  }
}
