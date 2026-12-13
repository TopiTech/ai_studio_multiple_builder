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
  static const int _maxCapturedImageBytes = 50 * 1024 * 1024;
  static const int _maxSingleWebviewRefBytes = 15 * 1024 * 1024;
  static const int _maxTotalWebviewRefBytes = 30 * 1024 * 1024;
  static const Duration _webviewCommandTimeout = Duration(seconds: 15);
  static const Duration _webviewUrlTimeout = Duration(seconds: 5);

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
  int _settingsBatchSeq = 0;
  int _navigationSeq = 0;
  final List<int> _paneNavigationSeq = List.filled(4, 0);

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
        cur.host.toLowerCase() == tgt.host.toLowerCase() &&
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

  void clearRejectedLatestRecords() {
    var changed = false;
    if (_latestCapturedImage?.record.status == ReviewStatus.rejected) {
      _latestCapturedImage = null;
      changed = true;
    }
    for (var i = 0; i < _paneStates.length; i++) {
      if (_paneStates[i].latestRecord?.status == ReviewStatus.rejected) {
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
    _webControllers[paneIndex] = null;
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
        await controller.loadUrl(urlRequest: URLRequest(url: WebUri(targetUrl)));
      } catch (_) {}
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
      if (_isWebViewImageMode) {
        _pendingRunSettingsSyncOnLoad[i] = true;
        navigatedPanes.add(i);
      }
      try {
        await controller.loadUrl(urlRequest: URLRequest(url: WebUri(targetUrl)));
      } catch (_) {}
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
      safeUnawaited(_runFallbackRunSettingsSync(navigatedPanes, navSeq: navSeq));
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
    _markPendingRunSettingsSync(paneIndex);
    try {
      await controller.loadUrl(urlRequest: URLRequest(url: WebUri(targetUrl)));
    } catch (_) {}
    if (_isWebViewImageMode) {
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

  void registerWebController(int paneIndex, InAppWebViewController controller) {
    if (!isValidPaneIndex(paneIndex)) return;
    _webControllers[paneIndex] = controller;
  }

  void unregisterWebController(
    int paneIndex,
    InAppWebViewController controller, {
    bool notify = true,
  }) {
    if (!isValidPaneIndex(paneIndex)) return;
    if (identical(_webControllers[paneIndex], controller)) {
      _webControllers[paneIndex] = null;
      if (_paneStates[paneIndex].isWebLoading) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          isWebLoading: false,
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
    if (!isValidPaneIndex(paneIndex)) return;
    final previousUrl = _paneStates[paneIndex].currentUrl;
    final effectiveUrl = url ?? previousUrl;
    if (url != null && isGoogleLoginUrl(url)) {
      _paneWasOnLoginPage[paneIndex] = true;
    }

    final prevStatus = _paneStates[paneIndex].lastStatusMessage;
    final shouldClearStatus =
        (loading && url != null && url != previousUrl) ||
        (!loading &&
            prevStatus != null &&
            prevStatus.startsWith('読み込みエラー:'));

    final current = _paneStates[paneIndex];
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

    if (!loading) {
      _handleLoginTransitionIfNeeded(paneIndex, effectiveUrl);
    }
  }

  void updateWebPaneVisitedUrl(int paneIndex, String? url) {
    if (!isValidPaneIndex(paneIndex) || url == null || url.isEmpty) return;
    if (isGoogleLoginUrl(url)) {
      _paneWasOnLoginPage[paneIndex] = true;
    }
    if (_paneStates[paneIndex].currentUrl != url) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(currentUrl: url);
      _safeNotifyListeners();
    }
    if (!_paneStates[paneIndex].isWebLoading) {
      _handleLoginTransitionIfNeeded(paneIndex, url);
    }
  }

  void _handleLoginTransitionIfNeeded(int paneIndex, String effectiveUrl) {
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
        _isBroadcasting() ||
        _isHeadlessBusy) {
      return;
    }
    _markPendingRunSettingsSync(paneIndex);
    try {
      await _webControllers[paneIndex]?.loadUrl(
        urlRequest: URLRequest(url: WebUri(targetUrlForPane(paneIndex))),
      );
    } catch (_) {}
  }

  void updateWebPaneError(int paneIndex, String description) {
    if (!isValidPaneIndex(paneIndex)) return;
    _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
      isWebLoading: false,
      lastStatusMessage: '読み込みエラー: $description',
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
        await controller.loadUrl(
          urlRequest: URLRequest(url: WebUri(targetUrlForPane(i))),
        );
        synced++;
      } catch (_) {}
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
    final loginUrl =
        'https://accounts.google.com/AccountChooser?continue=${Uri.encodeComponent(targetUrlForPane(targetPane))}';
    await openUrlInPane(targetPane, loginUrl);
    if (_isDisposed) return;
    if (_isBroadcasting() || _isHeadlessBusy) {
      return;
    }
    _setGlobalNotice(
      '画面${targetPanes.first + 1} で ${_settings().accountLabel(accountIndex)} のログイン画面を開きました。ログイン完了後、同じアカウントの他画面も自動更新されます。',
      notify: true,
    );
  }

  Future<void> reloadAccountPanes(int accountIndex) async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('画面を更新する操作')) return;
    final navSeq = ++_navigationSeq;
    final targetPanes = visiblePanesForAccount(accountIndex);
    if (targetPanes.isNotEmpty) {
      resetSessionContext();
    }
    final navigatedPanes = <int>[];
    var loadedOrder = 0;
    for (final paneIndex in targetPanes) {
      if (_isDisposed ||
          navSeq != _navigationSeq ||
          _isBroadcasting() ||
          _isHeadlessBusy) {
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
            _isHeadlessBusy) {
          return;
        }
      }
      if (!identical(_webControllers[paneIndex], controller)) continue;
      loadedOrder++;
      if (_isWebViewImageMode) {
        _markPendingRunSettingsSync(paneIndex);
        navigatedPanes.add(paneIndex);
      }
      try {
        await controller.loadUrl(
          urlRequest: URLRequest(url: WebUri(targetUrlForPane(paneIndex))),
        );
      } catch (_) {}
    }
    if (_isDisposed ||
        navSeq != _navigationSeq ||
        _isBroadcasting() ||
        _isHeadlessBusy) {
      return;
    }
    if (navigatedPanes.isNotEmpty) {
      safeUnawaited(_runFallbackRunSettingsSync(navigatedPanes, navSeq: navSeq));
    }
    if (targetPanes.isNotEmpty) {
      _setGlobalNotice(
        '${_settings().accountLabel(accountIndex)} の ${targetPanes.length} 画面を AI Studio へ更新しました。',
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
    if (_isBroadcasting() || _isHeadlessBusy) {
      _setGlobalNotice(
        cleared
            ? '$label からログアウトしました（一斉送信中/自動生成中のため画面の再読み込みはスキップしました）。'
            : '$label の Cookie 削除に失敗しました。',
        notify: true,
      );
      return cleared;
    }
    final targetPanes = visiblePanesForAccount(accountIndex);
    String notice;
    if (cleared) {
      final navSeq = ++_navigationSeq;
      resetSessionContext();
      final navigatedPanes = <int>[];
      for (final paneIndex in targetPanes) {
        if (_isDisposed ||
            navSeq != _navigationSeq ||
            _isBroadcasting() ||
            _isHeadlessBusy) {
          return true;
        }
        _paneWasOnLoginPage[paneIndex] = false;
        if (_isWebViewImageMode) {
          _markPendingRunSettingsSync(paneIndex);
          navigatedPanes.add(paneIndex);
        }
        try {
          await _webControllers[paneIndex]?.loadUrl(
            urlRequest: URLRequest(url: WebUri(targetUrlForPane(paneIndex))),
          );
        } catch (_) {}
      }
      if (_isDisposed ||
          navSeq != _navigationSeq ||
          _isBroadcasting() ||
          _isHeadlessBusy) {
        return true;
      }
      if (navigatedPanes.isNotEmpty) {
        safeUnawaited(
          _runFallbackRunSettingsSync(navigatedPanes, navSeq: navSeq),
        );
      }
      notice = '$label からログアウトしました。';
    } else {
      notice = '$label の Cookie 削除に失敗しました。';
    }
    _setGlobalNotice(notice, notify: true);
    return cleared;
  }

  Future<void> reloadPane(int paneIndex) async {
    if (!isValidPaneIndex(paneIndex)) return;
    if (_rejectIfBroadcasting('画面をリロードする操作')) return;
    final globalNavSeq = _navigationSeq;
    final paneNavSeq = ++_paneNavigationSeq[paneIndex];
    final shouldSync = _isWebViewImageMode;
    if (shouldSync) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = true;
    }
    try {
      await _webControllers[paneIndex]?.reload();
    } catch (_) {}
    if (shouldSync && _webControllers[paneIndex] != null) {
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
    if (!isValidPaneIndex(paneIndex) || _isDisposed) return;
    if (_rejectIfBroadcasting('画面を移動する操作')) return;
    if (!AppSettings.isValidAiStudioUrl(url) ||
        (!isConfiguredAiStudioDestination(url) && !isGoogleLoginUrl(url))) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '無効または許可されていない URL のため移動をブロックしました',
      );
      _safeNotifyListeners();
      return;
    }
    final globalNavSeq = _navigationSeq;
    final paneNavSeq = ++_paneNavigationSeq[paneIndex];
    final shouldSync =
        _isWebViewImageMode && isConfiguredAiStudioDestination(url);
    try {
      if (shouldSync) {
        _pendingRunSettingsSyncOnLoad[paneIndex] = true;
      }
      await _webControllers[paneIndex]?.loadUrl(
        urlRequest: URLRequest(url: WebUri(url.trim())),
      );
    } catch (_) {}
    if (shouldSync && _webControllers[paneIndex] != null) {
      safeUnawaited(
        _runFallbackRunSettingsSync(
          [paneIndex],
          navSeq: globalNavSeq,
          paneNavSeqs: {paneIndex: paneNavSeq},
        ),
      );
    }
  }

  Future<void> openAllPanesToAiStudio() async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('全画面を移動する操作')) return;
    final navSeq = ++_navigationSeq;
    resetSessionContext();
    final shouldSyncRunSettings = _isWebViewImageMode;
    final count = _activePaneCount();
    final navigatedPanes = <int>[];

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
      if (shouldSyncRunSettings) {
        _pendingRunSettingsSyncOnLoad[i] = true;
      }
      navigatedPanes.add(i);
      try {
        await controller.loadUrl(
          urlRequest: URLRequest(url: WebUri(targetUrlForPane(i))),
        );
      } catch (_) {}
    }

    await _runFallbackRunSettingsSync(navigatedPanes, navSeq: navSeq);
  }

  Future<String?> checkPaneOriginRejection(
    int paneIndex,
    InAppWebViewController controller,
  ) async {
    if (!isValidPaneIndex(paneIndex)) return null;
    final cachedUrl = _paneStates[paneIndex].currentUrl;
    // キャッシュされた URL はナビゲーションイベント到着前だと古いため、
    // 注入直前は必ず WebView の実 URL を優先する（TOCTOU 対策）。
    var currentUrl = '';
    try {
      currentUrl =
          (await controller.getUrl().timeout(_webviewUrlTimeout))
                  ?.toString()
                  .trim() ??
              '';
    } catch (_) {}
    if (currentUrl.isEmpty) {
      currentUrl = cachedUrl;
    }
    if (currentUrl.isEmpty) {
      return 'ページ読み込み待ちのためスキップ';
    }
    if (isGoogleLoginUrl(currentUrl)) {
      return 'ログイン画面のため送信スキップ';
    }
    if (_paneStates[paneIndex].isWebLoading) {
      return 'ページ読み込み待ちのためスキップ';
    }
    if (!isAllowedAiStudioOrigin(currentUrl)) {
      return 'AI Studio 以外のページのためスキップ';
    }
    return null;
  }

  Future<void> installObserverOnPane(
    int paneIndex, {
    bool forceConfigUpdate = false,
    bool resetPostSubmit = false,
  }) async {
    if (_isDisposed) return;
    if (!forceConfigUpdate && !_effectiveAutoCapture()) return;
    if (!isValidPaneIndex(paneIndex)) return;
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    final rejection = await checkPaneOriginRejection(paneIndex, controller);
    if (rejection != null || _isDisposed) return;
    final script = AiStudioJsBridge.buildImageObserverScript(
      paneIndex: paneIndex,
      selectors: _settings().selectorConfig,
      autoCaptureEnabled: _effectiveAutoCapture(),
      requirePostSubmit: _headlessBatch.isRunning,
      resetPostSubmit: resetPostSubmit,
    );
    try {
      await controller
          .evaluateJavascript(source: script)
          .timeout(_webviewCommandTimeout);
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> inspectPaneGenerationStatus(
    int paneIndex,
  ) async {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return null;
    final controller = _webControllers[paneIndex];
    if (controller == null) return null;
    final rejection = await checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed || rejection != null) return null;
    try {
      final body = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: _settings().selectorConfig,
      );
      final res = await controller
          .callAsyncJavaScript(functionBody: body)
          .timeout(const Duration(seconds: 8));
      if (_isDisposed || res?.error != null) return null;
      return parseJsReport(res?.value);
    } catch (_) {
      return null;
    }
  }

  Future<void> triggerPaneAutoScanQuietly(
    int paneIndex, {
    bool installObserver = false,
  }) async {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return;
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    try {
      if (installObserver) {
        await installObserverOnPane(paneIndex, forceConfigUpdate: true);
        if (_isDisposed || !identical(_webControllers[paneIndex], controller)) {
          return;
        }
      }
      await controller
          .evaluateJavascript(
            source:
                'window.__aiStudioMultiAutoScan && window.__aiStudioMultiAutoScan();',
          )
          .timeout(_webviewCommandTimeout);
    } catch (_) {}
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
    final rejection = await checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
      return false;
    }
    if (rejection != null) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: rejection == 'ログイン画面のため送信スキップ'
            ? 'ログイン画面では画像回収できません'
            : (rejection == 'ページ読み込み待ちのためスキップ'
                  ? 'ページ読み込み中のため画像回収できません'
                  : 'AI Studio 以外のページでは画像回収できません'),
      );
      _safeNotifyListeners();
      return false;
    }
    try {
      final script = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: paneIndex,
        selectors: _settings().selectorConfig,
        autoCaptureEnabled: _effectiveAutoCapture(),
      );
      await controller
          .evaluateJavascript(source: script)
          .timeout(_webviewCommandTimeout);
      await controller
          .evaluateJavascript(
            source:
                'window.__aiStudioMultiManualScan && window.__aiStudioMultiManualScan();',
          )
          .timeout(_webviewCommandTimeout);
      if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
        return false;
      }
      _setGlobalNotice('画面${paneIndex + 1} の画像スキャンを実行しました。', notify: true);
      return true;
    } catch (e) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '画像スキャン失敗: $e',
      );
      _safeNotifyListeners();
      return false;
    }
  }

  Future<int> manualCaptureFromVisiblePanes() async {
    if (_isDisposed) return 0;
    if (_rejectIfBroadcasting('画像を回収する操作')) return 0;
    var triggered = 0;
    for (var i = 0; i < _activePaneCount(); i++) {
      if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
        break;
      }
      final controller = _webControllers[i];
      if (controller == null) continue;
      final rejection = await checkPaneOriginRejection(i, controller);
      if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
        break;
      }
      if (rejection != null) continue;
      try {
        final script = AiStudioJsBridge.buildImageObserverScript(
          paneIndex: i,
          selectors: _settings().selectorConfig,
          autoCaptureEnabled: _effectiveAutoCapture(),
        );
        await controller
            .evaluateJavascript(source: script)
            .timeout(_webviewCommandTimeout);
        await controller
            .evaluateJavascript(
              source:
                  'window.__aiStudioMultiManualScan && window.__aiStudioMultiManualScan();',
            )
            .timeout(_webviewCommandTimeout);
        triggered++;
      } catch (_) {}
    }
    if (_isDisposed || _isBroadcasting() || _isHeadlessBusy) {
      return triggered;
    }
    _setGlobalNotice('$triggered 画面から画像スキャンを実行しました。', notify: true);
    return triggered;
  }

  Future<String> _ensureWebviewSessionId() async {
    final epoch = _sessionEpoch;
    final current = _activeSessionId;
    if (current != null) return current;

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
      if (epoch == _sessionEpoch) {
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

  Future<bool> handleWebviewCapturedImage({
    required int paneIndex,
    required String base64Data,
    required String mimeType,
    bool isAutoCapture = false,
    int remainingInBatch = 0,
  }) async {
    if (_isDisposed || !isValidPaneIndex(paneIndex)) return false;
    if (isAutoCapture && !_effectiveAutoCapture()) return false;
    final captureEpoch = _sessionEpoch;
    final (captureBatchRunSeq, captureBatchRound) = _headlessBatch
        .snapshotCaptureBatchToken();

    const maxRawLength = ((_maxCapturedImageBytes * 4) ~/ 3) + 1024 * 1024;
    if (base64Data.length > maxRawLength) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '画像サイズが上限 (50MB) を超えています',
      );
      _safeNotifyListeners();
      return false;
    }

    final cleanedBase64 = ImageMediaUtils.normalizeBase64Data(base64Data);
    if (cleanedBase64.isEmpty) return false;
    if (cleanedBase64.length > ((_maxCapturedImageBytes * 4) ~/ 3) + 8) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '画像サイズが上限 (50MB) を超えています',
      );
      _safeNotifyListeners();
      return false;
    }

    final trackInFlightHeadlessSave = _headlessBatch.beginInFlightSave(
      paneIndex: paneIndex,
      captureRunSeq: captureBatchRunSeq,
      captureRound: captureBatchRound,
    );
    String? targetSessionId;

    try {
      final bytes = cleanedBase64.length >= _computeBase64ThresholdLength
          ? await compute(base64Decode, cleanedBase64)
          : base64Decode(cleanedBase64);
      if (_isDisposed) return false;
      if (isAutoCapture && !_effectiveAutoCapture()) return false;
      if (captureEpoch != _sessionEpoch) return false;
      if (bytes.length < 1024) return false;
      if (bytes.length > _maxCapturedImageBytes) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: '画像サイズが上限 (50MB) を超えています',
        );
        _safeNotifyListeners();
        return false;
      }

      final sessionId = await _ensureWebviewSessionId();
      targetSessionId = sessionId;
      if (_isDisposed) return false;
      if (isAutoCapture && !_effectiveAutoCapture()) return false;
      if (_library.isSessionDeleted(sessionId)) {
        return true;
      }
      final safeMimeType = ImageMediaUtils.sanitizeMimeType(mimeType);

      final record = await _library.persistImageBytes(
        sessionId: sessionId,
        paneIndex: paneIndex,
        bytes: bytes,
        mimeType: safeMimeType,
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
      );
      if (_isDisposed) return false;
      if (_library.isSessionDeleted(sessionId)) {
        return true;
      }

      final isCurrentEpoch = captureEpoch == _sessionEpoch;
      _library.recordSavedImage(
        sessionId,
        record,
        promoteToLatest: isCurrentEpoch,
        notify: false,
      );
      if (isCurrentEpoch) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          latestRecord: record,
          lastStatusMessage: '画像をライブラリに保存しました',
        );
        _latestCapturedImage = CapturedImageEvent(
          seq: ++_captureEventSeq,
          sessionId: sessionId,
          record: record,
          isAutoCapture: isAutoCapture,
          capturedAt: DateTime.now(),
        );
      }
      _headlessBatch.recordCapturedImage(
        paneIndex: paneIndex,
        captureRunSeq: captureBatchRunSeq,
        captureRound: captureBatchRound,
        remainingInBatch: remainingInBatch,
      );
      _safeNotifyListeners();
      try {
        await _library.refreshLibrary();
      } catch (_) {}
      return true;
    } catch (e) {
      if (_isDisposed) return false;
      final checkSessionId = targetSessionId ?? _activeSessionId;
      if (checkSessionId != null &&
          _library.isSessionDeleted(checkSessionId)) {
        return true;
      }
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '画像保存エラー: $e',
      );
      _safeNotifyListeners();
      return false;
    } finally {
      _headlessBatch.endInFlightSave(
        tracked: trackInFlightHeadlessSave,
        paneIndex: paneIndex,
        captureRunSeq: captureBatchRunSeq,
        captureRound: captureBatchRound,
      );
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
    final forcedAtLoadComplete = _pendingRunSettingsSyncOnLoad[paneIndex];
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
    final forcedByReload =
        forcedAtLoadComplete || _pendingRunSettingsSyncOnLoad[paneIndex];
    _pendingRunSettingsSyncOnLoad[paneIndex] = false;
    final applied = await applyRunSettingsToPane(
      paneIndex,
      silent: !forcedByReload,
    );
    if (!applied &&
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
      );
      final asyncResult = await controller
          .callAsyncJavaScript(functionBody: functionBody)
          .timeout(const Duration(seconds: 20));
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
      if (_isDisposed || seq != _settingsSyncSeq[paneIndex]) {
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

  Future<void> broadcastToWebviews({
    required String prompt,
    required List<int> targets,
    required bool autoSubmit,
    required Future<void> Function() refreshLibraryAfterOperation,
    Map<int, String>? perPanePrompts,
  }) async {
    final refsSnapshot = List<ReferenceImageItem>.of(_referenceImages());
    final refPayloads = <Map<String, String>>[];
    try {
      final validated = await ReferenceImageItem.readValidatedList(
        refsSnapshot,
        maxSingleBytes: _maxSingleWebviewRefBytes,
        maxTotalBytes: _maxTotalWebviewRefBytes,
        singleLimitLabel: 'WebView 送信上限 (15MB)',
        totalLimitLabel: 'WebView 送信上限 (30MB)',
        isCancelled: () => _isDisposed,
      );
      if (_isDisposed) return;
      for (final entry in validated) {
        if (_isDisposed) return;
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
      if (_isDisposed) return;
      _setGlobalNotice('参照画像の読み込みに失敗しました: $e', notify: true);
      return;
    }

    final activeTargets = <int>[];
    var hasAnyInitializedController = false;
    var paneStatusUpdated = false;
    for (final paneIndex in targets) {
      if (_isDisposed) return;
      final controller = _webControllers[paneIndex];
      if (controller == null) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: 'WebView 未初期化',
        );
        paneStatusUpdated = true;
        continue;
      }
      hasAnyInitializedController = true;
      final rejection = await checkPaneOriginRejection(paneIndex, controller);
      if (_isDisposed) return;
      if (rejection != null) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: rejection,
        );
        paneStatusUpdated = true;
        continue;
      }
      activeTargets.add(paneIndex);
    }

    if (hasAnyInitializedController && activeTargets.isEmpty) {
      if (paneStatusUpdated) {
        _safeNotifyListeners();
      }
      _setGlobalNotice(
        'WebView ${targets.length} 画面中 0 画面へ送信しました（送信可能な AI Studio 画面がありません）。',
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

    if (activeTargets.isEmpty) {
      if (paneStatusUpdated) {
        _safeNotifyListeners();
      }
      _setGlobalNotice(
        'WebView ${targets.length} 画面中 0 画面へ一斉送信しました。',
        notify: false,
      );
      await refreshLibraryAfterOperation();
      return;
    }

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

    String? sharedBroadcastFunctionBody;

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
    var rateLimitedCount = 0;
    await Future.wait(
      activeTargets.map((paneIndex) async {
        final delayMs = staggerDelays[paneIndex] ?? 0;
        if (delayMs > 0) {
          final shouldProceed = await _delayCancellable(delayMs);
          if (!shouldProceed) return;
        }
        if (_isDisposed) return;

        final controller = _webControllers[paneIndex];
        if (controller == null) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: 'WebView 未初期化',
          );
          _safeNotifyListeners();
          return;
        }
        final rejection = await checkPaneOriginRejection(paneIndex, controller);
        if (_isDisposed) return;
        if (rejection != null) {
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
            return;
          }
          final panePrompt = perPanePrompts?[paneIndex] ?? prompt;
          final bodyForPane = panePrompt == prompt
              ? (sharedBroadcastFunctionBody ??=
                  AiStudioJsBridge.buildBroadcastFunctionBody(
                    prompt: prompt,
                    referenceFiles: refPayloads,
                    selectors: current.selectorConfig,
                    autoSubmit: autoSubmit,
                    extraSubmitDelayMs: 0,
                  ))
              : AiStudioJsBridge.buildBroadcastFunctionBody(
                  prompt: panePrompt,
                  referenceFiles: refPayloads,
                  selectors: current.selectorConfig,
                  autoSubmit: autoSubmit,
                  extraSubmitDelayMs: 0,
                );
          final asyncResult = await controller
              .callAsyncJavaScript(functionBody: bodyForPane)
              .timeout(const Duration(seconds: 30));
          if (_isDisposed) return;
          if (asyncResult?.error != null) {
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
            }
            statusMsg = '注入結果を取得できませんでした';
          }
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: statusMsg,
          );
          _safeNotifyListeners();
        } catch (e) {
          if (_isDisposed) return;
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: '実行失敗: $e',
          );
          _safeNotifyListeners();
        }
      }),
    );

    if (_isDisposed) return;
    final rateLimitNote = rateLimitedCount > 0
        ? ' ⚠️ $rateLimitedCount 画面でレート制限/アクセス制限を検知しました。タイムラグ間隔を広げるか少し待ってください。'
        : '';
    if (autoSubmit && unsubmittedCount > 0) {
      _setGlobalNotice(
        'WebView ${targets.length} 画面中 $successCount 画面へ送信しました（未送信: $unsubmittedCount 画面）。$rateLimitNote',
        notify: false,
      );
    } else if (!autoSubmit) {
      _setGlobalNotice(
        'WebView ${targets.length} 画面中 $successCount 画面へプロンプトを注入しました。$rateLimitNote',
        notify: false,
      );
    } else {
      _setGlobalNotice(
        'WebView ${targets.length} 画面中 $successCount 画面へ一斉送信しました。$rateLimitNote',
        notify: false,
      );
    }
    await refreshLibraryAfterOperation();
  }

  HeadlessBatchWebViewAdapter createHeadlessBatchAdapter() {
    return HeadlessBatchWebViewAdapter(
      controllerForPane: controllerForPane,
      isPaneWebLoading: (p) => _paneStates[p].isWebLoading,
      setPaneStatusMessage: setPaneStatusMessage,
      checkPaneOriginRejection: checkPaneOriginRejection,
      installObserverOnPane: installObserverOnPane,
      applyRunSettingsForBatch: (paneIndex) =>
          applyRunSettingsToPaneInternalQueued(
            paneIndex,
            silent: true,
            allowDuringHeadlessAutoBatch: true,
          ),
      inspectPaneGenerationStatus: inspectPaneGenerationStatus,
      triggerPaneAutoScanQuietly: triggerPaneAutoScanQuietly,
      parseJsReport: parseJsReport,
      prepareBatchSession: preparePendingSession,
      computeBroadcastDelays: computeBroadcastDelays,
      computeWebviewExtraSubmitDelays: computeWebviewExtraSubmitDelays,
      accountIndexForPane: accountIndexForPane,
      targetUrlForPane: targetUrlForPane,
    );
  }
}
