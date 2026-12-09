import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../services/ai_studio_js_bridge.dart';
import '../services/gemini_api_service.dart';
import '../services/library_repository.dart';
import '../services/settings_service.dart';
import '../services/webview_profile_manager.dart';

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

class WorkspaceController extends ChangeNotifier {
  WorkspaceController({
    required SettingsService settingsService,
    required LibraryRepository libraryRepository,
    required GeminiApiService geminiApiService,
    WebViewProfileManager? profileManager,
  }) : this._(
         settingsService,
         libraryRepository,
         geminiApiService,
         profileManager ?? WebViewProfileManager(),
         profileManager == null,
       );

  WorkspaceController._(
    this._settingsService,
    this._libraryRepository,
    this._geminiApiService,
    this._profileManager,
    this._ownsProfileManager,
  );

  final SettingsService _settingsService;
  final LibraryRepository _libraryRepository;
  final GeminiApiService _geminiApiService;
  final WebViewProfileManager _profileManager;
  final bool _ownsProfileManager;

  AppSettings _settings = const AppSettings();
  AppSettings get settings => _settings;

  bool get isAdvancedMode => _settings.advancedMode;

  WorkspaceMode _mode = WorkspaceMode.webview;
  WorkspaceMode get mode => _mode;

  WebViewContentMode _webViewContentMode = WebViewContentMode.text;
  WebViewContentMode get webViewContentMode => _webViewContentMode;

  bool get isWebViewImageMode =>
      _mode == WorkspaceMode.webview &&
      _webViewContentMode == WebViewContentMode.image;

  bool get isWebViewTextMode =>
      _mode == WorkspaceMode.webview &&
      _webViewContentMode == WebViewContentMode.text;

  String get activeAiStudioUrl =>
      _settings.aiStudioUrlForMode(_webViewContentMode);

  bool get effectiveAutoCaptureWebviewImages =>
      (_settings.autoCaptureWebviewImages || _isHeadlessAutoBatchRunning) &&
      _webViewContentMode == WebViewContentMode.image;

  PaneLayout _layout = PaneLayout.quad;
  PaneLayout get layout => _layout;

  int _focusedPaneIndex = 0;
  int get focusedPaneIndex => _focusedPaneIndex;

  /// Android headless mode: one pane is painted while all four WebViews stay
  /// mounted in the background and accept the same broadcast.
  bool get headlessMode => _settings.headlessMode;

  bool get isHeadlessActive =>
      _settings.headlessMode && _mode == WorkspaceMode.webview;

  int get activePaneCount => isHeadlessActive ? 4 : _layout.count;

  String get selectedImageModelId {
    if (_mode == WorkspaceMode.webview &&
        _webViewContentMode == WebViewContentMode.image) {
      final urlModel = AppSettings.imageModelIdFromUrl(activeAiStudioUrl);
      if (urlModel != null &&
          GeminiImageModelPreset.findByModelId(urlModel) != null) {
        return urlModel;
      }
    }
    final apiModel = _settings.effectiveApiModelId;
    return GeminiImageModelPreset.findByModelId(apiModel)?.id ??
        AppSettings.defaultApiModelId;
  }

  GeminiImageModelPreset get selectedImageModelPreset =>
      GeminiImageModelPreset.findByModelId(selectedImageModelId) ??
      GeminiImageModelPreset.presets.first;

  bool _forceGridOnCompact = false;
  bool get forceGridOnCompact => _forceGridOnCompact;

  final List<bool> _targetPanes = [true, true, true, true];
  List<bool> get targetPanes => List.unmodifiable(_targetPanes);

  final List<ReferenceImageItem> _referenceImages = [];
  List<ReferenceImageItem> get referenceImages =>
      List.unmodifiable(_referenceImages);

  final List<InAppWebViewController?> _webControllers = List.filled(4, null);
  final List<bool> _paneWasOnLoginPage = List.filled(4, false);
  final List<int> _apiGenerationSeq = List.filled(4, 0);
  final Set<int> _pendingSingleRegeneratePanes = {};
  bool isPaneApiBusy(int paneIndex) =>
      _isValidPaneIndex(paneIndex) &&
      (_paneStates[paneIndex].isApiGenerating ||
          _pendingSingleRegeneratePanes.contains(paneIndex));
  final List<PaneRuntimeState> _paneStates = List.generate(
    4,
    (index) => PaneRuntimeState(index: index),
  );
  List<PaneRuntimeState> get paneStates => List.unmodifiable(_paneStates);

  bool get supportsMultiAccount => _profileManager.supportsMultiAccount;

  int accountIndexForPane(int paneIndex) =>
      _settings.accountIndexForPane(paneIndex);

  WebViewEnvironment? webViewEnvironmentForPane(int paneIndex) =>
      _profileManager.environmentForAccount(accountIndexForPane(paneIndex));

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

    return matchesConfiguredOrigin(_settings.aiStudioUrl) ||
        matchesConfiguredOrigin(_settings.aiStudioImageUrl);
  }

  bool isConfiguredAiStudioDestination(String? url) {
    return isAllowedAiStudioOrigin(url);
  }

  bool _isBroadcasting = false;
  bool get isBroadcasting => _isBroadcasting;
  Future<void>? _broadcastCompletion;

  static const int minHeadlessAutoBatchTarget = 1;
  static const int maxHeadlessAutoBatchTarget = 200;
  static const List<int> headlessAutoBatchPresets = [4, 8, 12, 16, 24, 32, 50];

  bool _isHeadlessAutoBatchRunning = false;
  bool get isHeadlessAutoBatchRunning => _isHeadlessAutoBatchRunning;

  bool _headlessAutoBatchStopRequested = false;
  bool get headlessAutoBatchStopRequested => _headlessAutoBatchStopRequested;

  int _headlessAutoBatchTargetCount = 8;
  int get headlessAutoBatchTargetCount => _headlessAutoBatchTargetCount;

  int _headlessAutoBatchGeneratedCount = 0;
  int get headlessAutoBatchGeneratedCount => _headlessAutoBatchGeneratedCount;

  int _headlessAutoBatchRound = 0;
  int get headlessAutoBatchRound => _headlessAutoBatchRound;

  int _headlessAutoBatchRunSeq = 0;
  final Set<int> _headlessRoundCapturedPanes = {};
  final Set<int> _headlessRoundActivePanes = {};
  final Map<int, int> _headlessInFlightSaveCounts = {};
  Completer<void>? _headlessCaptureWakeup;
  final Set<void Function()> _headlessBatchCancelWaiters = {};

  bool _hasInFlightHeadlessSaveForPane(int paneIndex) =>
      (_headlessInFlightSaveCounts[paneIndex] ?? 0) > 0;

  bool get _hasAnyInFlightHeadlessSave =>
      _headlessInFlightSaveCounts.values.any((count) => count > 0);

  bool _isSyncingWebviewSettings = false;
  bool get isSyncingWebviewSettings => _isSyncingWebviewSettings;

  final List<int> _webviewSettingsSyncSeq = List.filled(4, 0);
  final List<bool> _pendingRunSettingsSyncOnLoad = List.filled(4, false);
  final List<Future<void>?> _paneRunSettingsQueues = List.filled(4, null);
  int _webviewSettingsBatchSeq = 0;

  void _cancelPendingWebviewSettingsSync() {
    _webviewSettingsBatchSeq++;
    for (var i = 0; i < _webviewSettingsSyncSeq.length; i++) {
      _webviewSettingsSyncSeq[i]++;
    }
    _isSyncingWebviewSettings = false;
  }

  String? _activeWebviewSessionId;
  String? get activeWebviewSessionId => _activeWebviewSessionId;
  Future<String>? _pendingWebviewSessionFuture;
  int _pendingWebviewSessionEpoch = -1;
  int _webviewSessionEpoch = 0;
  _PendingWebviewSession? _pendingWebviewSession;

  String? _lastGlobalNotice;
  String? get lastGlobalNotice => _lastGlobalNotice;

  void clearGlobalNotice() {
    if (_lastGlobalNotice == null) return;
    _lastGlobalNotice = null;
    _safeNotifyListeners();
  }

  List<GenerationSession> _sessions = const [];
  List<GenerationSession> get sessions => _sessions;

  GenerationSession? _latestSession;
  GenerationSession? get latestSession => _latestSession;

  static const int _maxCachedSessions = 120;
  static const int _computeBase64ThresholdLength = 1024 * 1024;
  static const int _maxCapturedImageBytes = 50 * 1024 * 1024;
  static const int _maxSingleWebviewRefBytes = 15 * 1024 * 1024;
  static const int _maxTotalWebviewRefBytes = 30 * 1024 * 1024;
  static const Duration _webviewCommandTimeout = Duration(seconds: 15);
  static const Duration _webviewUrlTimeout = Duration(seconds: 5);
  final Map<String, GenerationSession> _sessionsById = {};
  final Set<String> _deletedSessionIds = {};
  int _libraryRefreshSeq = 0;
  int _libraryMutationSeq = 0;
  int _libraryFilterSeq = 0;
  int _webViewContentModeSeq = 0;
  int _webviewNavigationSeq = 0;
  Future<void>? _inFlightRefresh;
  @visibleForTesting
  bool get isRefreshingLibrary => _inFlightRefresh != null;
  bool _refreshQueued = false;
  Future<void>? _initializingFuture;
  Future<void>? _settingsMutationQueue;
  final Set<Timer> _activeTimers = {};
  final Set<void Function()> _cancelWaiters = {};

  String _librarySearchQuery = '';
  String get librarySearchQuery => _librarySearchQuery;

  WorkspaceMode? _libraryModeFilter;
  WorkspaceMode? get libraryModeFilter => _libraryModeFilter;

  ReviewStatus? _libraryStatusFilter;
  ReviewStatus? get libraryStatusFilter => _libraryStatusFilter;

  bool _libraryFavoritesOnly = false;
  bool get libraryFavoritesOnly => _libraryFavoritesOnly;

  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;

  bool _isDisposed = false;

  void _safeNotifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _headlessAutoBatchStopRequested = true;
    _isHeadlessAutoBatchRunning = false;
    _headlessRoundActivePanes.clear();
    _headlessInFlightSaveCounts.clear();
    _wakeHeadlessBatchWaiters();
    for (final timer in _activeTimers.toList()) {
      timer.cancel();
    }
    _activeTimers.clear();
    for (final cancel in _cancelWaiters.toList()) {
      cancel();
    }
    _cancelWaiters.clear();
    _webControllers.fillRange(0, _webControllers.length, null);
    _sessionsById.clear();
    _deletedSessionIds.clear();
    _geminiApiService.dispose();
    if (_ownsProfileManager) {
      unawaited(_profileManager.dispose());
    }
    super.dispose();
  }

  Future<bool> _delayCancellable(int delayMs) {
    if (delayMs <= 0) return Future<bool>.value(!_isDisposed);
    if (_isDisposed) return Future<bool>.value(false);
    final done = Completer<bool>();
    late final Timer timer;
    void onDisposeCancel() {
      _cancelWaiters.remove(onDisposeCancel);
      _activeTimers.remove(timer);
      timer.cancel();
      if (!done.isCompleted) done.complete(false);
    }

    timer = Timer(Duration(milliseconds: delayMs), () {
      _activeTimers.remove(timer);
      _cancelWaiters.remove(onDisposeCancel);
      if (!done.isCompleted) done.complete(!_isDisposed);
    });
    _activeTimers.add(timer);
    _cancelWaiters.add(onDisposeCancel);
    return done.future;
  }

  Future<T> _enqueueSettingsMutation<T>(Future<T> Function() action) {
    // Capture the active broadcast at enqueue time. Mutations accepted before
    // a broadcast begins are awaited by that broadcast; only later mutations
    // wait for the broadcast (which avoids a mutual-wait deadlock).
    final broadcastAtEnqueue = _broadcastCompletion;
    Future<T> runAfterBroadcast() async {
      if (broadcastAtEnqueue != null) {
        try {
          await broadcastAtEnqueue;
        } catch (_) {}
      }
      return action();
    }

    final previous = _settingsMutationQueue;
    final next = previous == null
        ? runAfterBroadcast()
        : previous.catchError((_) {}).then((_) => runAfterBroadcast());
    final tail = next.then((_) {}, onError: (_) {});
    _settingsMutationQueue = tail;
    unawaited(
      tail.whenComplete(() {
        if (identical(_settingsMutationQueue, tail)) {
          _settingsMutationQueue = null;
        }
      }),
    );
    return next;
  }

  bool _isValidPaneIndex(int paneIndex) => paneIndex >= 0 && paneIndex < 4;

  void _cacheSession(GenerationSession session) {
    if (_deletedSessionIds.contains(session.id)) return;
    _sessionsById.remove(session.id);
    _sessionsById[session.id] = session;
    _pruneSessionCache();
  }

  void _pruneSessionCache() {
    if (_sessionsById.length <= _maxCachedSessions) return;
    final protectedIds = <String>{
      for (final s in _sessions) s.id,
      if (_latestSession != null) _latestSession!.id,
    };
    final keys = _sessionsById.keys.toList();
    for (final key in keys) {
      if (_sessionsById.length <= _maxCachedSessions) break;
      if (!protectedIds.contains(key)) {
        _sessionsById.remove(key);
      }
    }
  }

  GenerationSession? findSessionById(String sessionId) {
    final cached = _sessionsById[sessionId];
    if (cached != null) return cached;
    for (final s in _sessions) {
      if (s.id == sessionId) return s;
    }
    return null;
  }

  Future<GenerationSession?> loadSessionById(String sessionId) async {
    if (_isDisposed || _deletedSessionIds.contains(sessionId)) return null;
    GenerationSession? lastFetched;
    for (var attempt = 0; attempt < 8; attempt++) {
      final mutationSeq = _libraryMutationSeq;
      final session = await _libraryRepository.getSessionById(sessionId);
      if (_isDisposed || _deletedSessionIds.contains(sessionId)) return null;
      lastFetched = session;
      if (mutationSeq == _libraryMutationSeq) {
        if (session != null) {
          _cacheSession(session);
        } else {
          _sessionsById.remove(sessionId);
        }
        _safeNotifyListeners();
        return session;
      }
      final cached = findSessionById(sessionId);
      if (cached != null) return cached;
    }
    final fallback = findSessionById(sessionId) ?? lastFetched;
    if (fallback != null && !_deletedSessionIds.contains(sessionId)) {
      _cacheSession(fallback);
      _safeNotifyListeners();
    }
    return fallback;
  }

  Future<void> initialize() {
    if (_isInitialized) return Future<void>.value();
    final existing = _initializingFuture;
    if (existing != null) return existing;
    final future = _initializeInternal();
    _initializingFuture = future;
    return future.whenComplete(() {
      if (identical(_initializingFuture, future)) {
        _initializingFuture = null;
      }
    });
  }

  Future<void> _initializeInternal() async {
    try {
      _settings = await _settingsService.load();
    } catch (e) {
      _settings = const AppSettings();
      _lastGlobalNotice = '設定の読み込みに失敗したため初期設定を使用します: $e';
    }
    if (_isDisposed) return;

    if (_profileManager.supportsMultiAccount &&
        _profileManager.environmentForAccount(0) == null &&
        _profileManager.lastInitError != null) {
      _lastGlobalNotice ??=
          'WebView2 環境の初期化に問題が発生しました: ${_profileManager.lastInitError}';
    }

    var correctedAccountMode = false;
    if (_settings.webViewAccountMode == WebViewAccountMode.dual) {
      if (!_profileManager.supportsMultiAccount) {
        _settings = _settings.copyWith(
          webViewAccountMode: WebViewAccountMode.single,
        );
        correctedAccountMode = true;
      } else {
        final env1 = await _profileManager.ensureEnvironment(1);
        if (_isDisposed) return;
        if (env1 == null) {
          _settings = _settings.copyWith(
            webViewAccountMode: WebViewAccountMode.single,
          );
          correctedAccountMode = true;
          _lastGlobalNotice =
              'アカウント2用の WebView2 プロファイル初期化に失敗したため、1アカウント共有モードで起動しました。';
        }
      }
    }
    if (correctedAccountMode) {
      // Keep persisted settings consistent with the effective mode. Otherwise a
      // stale "dual" value is retried on every launch and cannot be cleared by
      // selecting the already-effective single mode in the UI.
      try {
        await _settingsService.save(_settings);
      } catch (e) {
        if (_isDisposed) return;
        final notice = _lastGlobalNotice;
        _lastGlobalNotice = notice == null
            ? '1アカウント共有モードへの補正を保存できませんでした: $e'
            : '$notice（1アカウント共有モードへの補正を保存できませんでした: $e）';
      }
      if (_isDisposed) return;
    }
    _mode = _settings.defaultMode;
    _webViewContentMode = _settings.defaultWebViewContentMode;
    _layout = _settings.defaultLayout;
    _ensureVisibleTargetPaneSelected();
    try {
      await refreshLibrary();
    } catch (e) {
      _lastGlobalNotice ??= 'ライブラリの読み込みに失敗しました: $e';
    }
    if (_isDisposed) return;
    _isInitialized = true;
    _safeNotifyListeners();
  }

  Future<void> mutateSettings(
    AppSettings Function(AppSettings current) transform,
  ) {
    return _enqueueSettingsMutation(() => _applySettingsUpdate(transform(_settings)));
  }

  Future<void> updateSettings(AppSettings updated) {
    return mutateSettings((_) => updated);
  }

  Future<void> _applySettingsUpdate(AppSettings updated) async {
    if (_isDisposed) return;
    final normalizedModelId = AppSettings.normalizeModelId(updated.apiModelId);
    final safeModelId = AppSettings.isValidModelId(normalizedModelId)
        ? normalizedModelId
        : AppSettings.defaultApiModelId;
    final normalizedCustomModelId = AppSettings.normalizeModelId(
      updated.customApiModelId,
    );
    final safeCustomModelId =
        AppSettings.isValidModelId(normalizedCustomModelId)
        ? normalizedCustomModelId
        : '';
    final baseNormalized = updated.copyWith(
      aiStudioUrl: AppSettings.normalizeAiStudioUrl(updated.aiStudioUrl),
      aiStudioImageUrl: AppSettings.normalizeAiStudioImageUrl(
        updated.aiStudioImageUrl,
      ),
      apiModelId: safeModelId,
      customApiModelId: safeCustomModelId,
      aspectRatio: AppSettings.normalizeAspectRatio(updated.aspectRatio),
      paneAccountAssignments: AppSettings.normalizePaneAccountAssignments(
        updated.paneAccountAssignments,
      ),
    );
    final effectiveApiModel = safeCustomModelId.isNotEmpty
        ? safeCustomModelId
        : baseNormalized.apiModelId;
    final webViewUrlModel = AppSettings.imageModelIdFromUrl(
      baseNormalized.aiStudioImageUrl,
    );
    // Resolution/thinking preferences belong to the model that will actually
    // consume them: the paid API model in API mode, and the URL model in WebView
    // image mode. WebView text mode has no image model active, so keep the
    // stored preferences untouched or an unrelated API preset change would
    // silently clamp them for a later image-mode session.
    final GeminiImageModelPreset? presetForSettings = switch (_mode) {
      WorkspaceMode.api => GeminiImageModelPreset.findByModelId(
        effectiveApiModel,
      ),
      WorkspaceMode.webview =>
        isWebViewImageMode && webViewUrlModel != null
            ? GeminiImageModelPreset.findByModelId(webViewUrlModel)
            : null,
    };
    final resolutionNormalized = presetForSettings == null
        ? baseNormalized
        : baseNormalized.copyWith(
            imageResolution: presetForSettings.normalizeResolution(
              baseNormalized.imageResolution,
            ),
            thinkingLevel: presetForSettings.normalizeThinkingLevel(
              baseNormalized.thinkingLevel,
            ),
          );
    var normalized =
        (resolutionNormalized.webViewAccountMode == WebViewAccountMode.dual &&
            !_profileManager.supportsMultiAccount)
        ? resolutionNormalized.copyWith(
            webViewAccountMode: WebViewAccountMode.single,
          )
        : resolutionNormalized;

    final uaChanged =
        _settings.effectiveUserAgent != normalized.effectiveUserAgent;
    final activeUrlChanged =
        _settings.aiStudioUrlForMode(_webViewContentMode) !=
        normalized.aiStudioUrlForMode(_webViewContentMode);
    var paneAccountChanged = false;
    for (var i = 0; i < 4; i++) {
      if (_settings.accountIndexForPane(i) != normalized.accountIndexForPane(i)) {
        paneAccountChanged = true;
        break;
      }
    }
    final accountModeChanged =
        _settings.webViewAccountMode != normalized.webViewAccountMode;
    final headlessChanged =
        _settings.headlessMode != normalized.headlessMode;
    if (_isHeadlessAutoBatchRunning &&
        (uaChanged ||
            activeUrlChanged ||
            paneAccountChanged ||
            accountModeChanged ||
            headlessChanged)) {
      throw StateError(
        'ヘッドレス自動生成中は WebView 接続設定（URL / User-Agent / アカウント）とヘッドレスモードを変更できません。停止後にもう一度お試しください。',
      );
    }

    String? pendingNotice;
    if (normalized.webViewAccountMode == WebViewAccountMode.dual) {
      final env1 = await _profileManager.ensureEnvironment(1);
      if (_isDisposed) return;
      if (env1 == null) {
        normalized = normalized.copyWith(
          webViewAccountMode: WebViewAccountMode.single,
        );
        pendingNotice =
            'アカウント2用の WebView2 プロファイル初期化に失敗したため、1アカウント共有モードに切り替えました。';
      }
    }

    await _settingsService.save(normalized);
    if (_isDisposed) return;

    final previous = _settings;
    final previousActiveCount = activePaneCount;
    _settings = normalized;
    if (activePaneCount < previousActiveCount || activePaneCount == 1) {
      _ensureVisibleTargetPaneSelected();
    } else {
      _clampFocusedPaneToActiveCount();
    }
    if (pendingNotice != null) {
      _lastGlobalNotice = pendingNotice;
    }
    final finalUaChanged =
        previous.effectiveUserAgent != normalized.effectiveUserAgent;
    final finalActiveUrlChanged =
        previous.aiStudioUrlForMode(_webViewContentMode) !=
        normalized.aiStudioUrlForMode(_webViewContentMode);
    final observerConfigChanged =
        previous.autoCaptureWebviewImages !=
            normalized.autoCaptureWebviewImages ||
        previous.selectorConfig != normalized.selectorConfig;

    if (finalUaChanged) {
      _resetAllWebPanes();
    } else {
      _resetChangedAccountPanes(previous, normalized);
    }
    _safeNotifyListeners();

    if (!finalUaChanged &&
        finalActiveUrlChanged &&
        _mode == WorkspaceMode.webview &&
        !_isHeadlessAutoBatchRunning) {
      await _navigateAllActivePanesToActiveUrl();
    }
    if (!finalUaChanged && observerConfigChanged) {
      for (var i = 0; i < 4; i++) {
        if (_webControllers[i] != null) {
          await installObserverOnPane(i, forceConfigUpdate: true);
        }
      }
    }
  }

  void _resetWebPaneRuntime(int paneIndex) {
    _webControllers[paneIndex] = null;
    _paneWasOnLoginPage[paneIndex] = false;
    _webviewSettingsSyncSeq[paneIndex]++;
    _pendingRunSettingsSyncOnLoad[paneIndex] = false;
    // Reset only WebView-owned fields. The pane may still be generating an API
    // image (or showing the previous result), and wiping that state would make
    // the UI look idle while the in-flight request is still running.
    final state = _paneStates[paneIndex];
    _paneStates[paneIndex] = state.copyWith(
      isWebLoading: false,
      currentUrl: '',
      clearLastStatusMessage: !state.isApiGenerating,
    );
  }

  void _resetAllWebPanes() {
    for (var i = 0; i < 4; i++) {
      _resetWebPaneRuntime(i);
    }
  }

  void _resetChangedAccountPanes(AppSettings previous, AppSettings next) {
    for (var i = 0; i < 4; i++) {
      if (previous.accountIndexForPane(i) != next.accountIndexForPane(i)) {
        _resetWebPaneRuntime(i);
      }
    }
  }

  void _clampFocusedPaneToActiveCount() {
    if (_focusedPaneIndex >= activePaneCount) {
      _focusedPaneIndex = 0;
    }
  }

  void _ensureVisibleTargetPaneSelected() {
    final visibleCount = activePaneCount;
    if (visibleCount > 0 &&
        !_targetPanes.take(visibleCount).any((selected) => selected)) {
      // A single-pane layout has no visible target chip, so leaving every
      // visible pane deselected would brick sending until the layout changes.
      _targetPanes[_focusedPaneIndex.clamp(0, visibleCount - 1)] = true;
    }
    _clampFocusedPaneToActiveCount();
  }

  void _markPendingRunSettingsSync(int paneIndex) {
    if (isWebViewImageMode && _isValidPaneIndex(paneIndex)) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = true;
    }
  }

  Future<void> _runFallbackRunSettingsSync(
    List<int> navigatedPanes, {
    required int navSeq,
    int? contentModeSeq,
  }) async {
    if (_isDisposed ||
        navSeq != _webviewNavigationSeq ||
        (contentModeSeq != null && contentModeSeq != _webViewContentModeSeq) ||
        !isWebViewImageMode ||
        navigatedPanes.isEmpty) {
      return;
    }
    // Fallback: if a pane does not fire onLoadStop (e.g. same-URL SPA route
    // or instant load), still apply the currently selected resolution,
    // thinking level, and aspect ratio automatically.
    final ok = await _delayCancellable(1200);
    if (!ok ||
        _isDisposed ||
        navSeq != _webviewNavigationSeq ||
        (contentModeSeq != null && contentModeSeq != _webViewContentModeSeq) ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning ||
        !isWebViewImageMode) {
      return;
    }

    final remainingPanes = <int>[];
    for (final paneIndex in navigatedPanes) {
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

  bool _rejectIfBroadcasting(String actionLabel) {
    if (!_isBroadcasting && !_isHeadlessAutoBatchRunning) return false;
    _lastGlobalNotice = _isHeadlessAutoBatchRunning
        ? 'ヘッドレス自動生成中は$actionLabelはできません。停止後にもう一度お試しください。'
        : '一斉送信中は$actionLabelはできません。完了後にもう一度お試しください。';
    _safeNotifyListeners();
    return true;
  }

  Future<void> setWebViewAccountMode(WebViewAccountMode accountMode) {
    if (_isHeadlessAutoBatchRunning) {
      _rejectIfBroadcasting('アカウントモードの切替');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
        _rejectIfBroadcasting('アカウントモードの切替');
        return;
      }
      if (accountMode == WebViewAccountMode.dual &&
          !_profileManager.supportsMultiAccount) {
        _lastGlobalNotice =
            '2アカウント同時ログイン（セッション分離）は Windows 版 WebView2 で利用できます。';
        _safeNotifyListeners();
        return;
      }
      if (_settings.webViewAccountMode == accountMode) return;

      if (accountMode == WebViewAccountMode.dual) {
        final env1 = await _profileManager.ensureEnvironment(1);
        if (_isDisposed) return;
        if (env1 == null) {
          _lastGlobalNotice = 'アカウント2用の WebView2 プロファイル初期化に失敗しました。';
          _safeNotifyListeners();
          return;
        }
      }

      final previous = _settings;
      final updated = _settings.copyWith(webViewAccountMode: accountMode);
      await _settingsService.save(updated);
      if (_isDisposed) return;
      _settings = updated;
      _resetChangedAccountPanes(previous, updated);
      _lastGlobalNotice = accountMode == WebViewAccountMode.dual
          ? '2アカウント同時ログインモードに切り替えました。各画面のバッジからアカウント1/2を切り替えられます。'
          : '1アカウント共有モードに切り替えました。全画面で同じアカウントを使用します。';
      _safeNotifyListeners();
    });
  }

  Future<void> togglePaneAccount(int paneIndex) {
    if (_isHeadlessAutoBatchRunning) {
      _rejectIfBroadcasting('アカウント切替');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
        _rejectIfBroadcasting('アカウント切替');
        return;
      }
      if (_settings.webViewAccountMode != WebViewAccountMode.dual) return;
      if (!_isValidPaneIndex(paneIndex)) return;
      final nextAssignments = AppSettings.normalizePaneAccountAssignments(
        _settings.paneAccountAssignments,
      ).toList();
      final nextAccount = nextAssignments[paneIndex] == 0 ? 1 : 0;
      if (nextAccount == 1) {
        final env1 = await _profileManager.ensureEnvironment(1);
        if (_isDisposed) return;
        if (env1 == null) {
          _lastGlobalNotice = 'アカウント2用の WebView2 プロファイル初期化に失敗しました。';
          _safeNotifyListeners();
          return;
        }
      }
      nextAssignments[paneIndex] = nextAccount;
      final previous = _settings;
      final updated = _settings.copyWith(paneAccountAssignments: nextAssignments);
      await _settingsService.save(updated);
      if (_isDisposed) return;
      _settings = updated;
      _resetChangedAccountPanes(previous, updated);
      _safeNotifyListeners();
    });
  }

  Future<void> setPaneAccountAssignments(List<int> assignments) {
    if (_isHeadlessAutoBatchRunning) {
      _rejectIfBroadcasting('アカウント配置の変更');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
        _rejectIfBroadcasting('アカウント配置の変更');
        return;
      }
      if (assignments.length != 4) return;
      final normalized = AppSettings.normalizePaneAccountAssignments(assignments);
      var nextMode = _settings.webViewAccountMode;
      String? pendingNotice;
      if (nextMode == WebViewAccountMode.dual && !_profileManager.supportsMultiAccount) {
        nextMode = WebViewAccountMode.single;
      } else if (nextMode == WebViewAccountMode.dual && normalized.contains(1)) {
        final env1 = await _profileManager.ensureEnvironment(1);
        if (_isDisposed) return;
        if (env1 == null) {
          nextMode = WebViewAccountMode.single;
          pendingNotice =
              'アカウント2用の WebView2 プロファイル初期化に失敗したため、1アカウント共有モードに切り替えました。';
        }
      }
      final previous = _settings;
      final updated = _settings.copyWith(
        webViewAccountMode: nextMode,
        paneAccountAssignments: normalized,
      );
      await _settingsService.save(updated);
      if (_isDisposed) return;
      _settings = updated;
      if (pendingNotice != null) {
        _lastGlobalNotice = pendingNotice;
      }
      _resetChangedAccountPanes(previous, updated);
      _safeNotifyListeners();
    });
  }

  void setMode(WorkspaceMode mode) {
    if (_mode == mode) return;
    if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
      _lastGlobalNotice = _isHeadlessAutoBatchRunning
          ? 'ヘッドレス自動生成中は WebView / API モードを切り替えられません。'
          : '一斉送信中は WebView / API モードを切り替えられません。';
      _safeNotifyListeners();
      return;
    }
    final previousActiveCount = activePaneCount;
    _mode = mode;
    if (mode != WorkspaceMode.webview) {
      _cancelPendingWebviewSettingsSync();
    }
    if (activePaneCount < previousActiveCount || activePaneCount == 1) {
      _ensureVisibleTargetPaneSelected();
    } else {
      _clampFocusedPaneToActiveCount();
    }
    _safeNotifyListeners();
  }

  void _resetWebviewSessionContext() {
    _webviewSessionEpoch++;
    _activeWebviewSessionId = null;
    _pendingWebviewSession = null;
  }

  Future<void> setWebViewContentMode(WebViewContentMode nextMode) async {
    if (_isDisposed) return;
    if (_webViewContentMode == nextMode) return;
    if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
      _lastGlobalNotice = _isHeadlessAutoBatchRunning
          ? 'ヘッドレス自動生成中はテキスト/画像モードを切り替えられません。'
          : '一斉送信中はテキスト/画像モードを切り替えられません。';
      _safeNotifyListeners();
      return;
    }
    final seq = ++_webViewContentModeSeq;
    final navSeq = ++_webviewNavigationSeq;
    _webViewContentMode = nextMode;
    _resetWebviewSessionContext();
    if (nextMode != WebViewContentMode.image) {
      _cancelPendingWebviewSettingsSync();
    }
    _safeNotifyListeners();

    if (_mode != WorkspaceMode.webview) return;

    final targetUri = WebUri(activeAiStudioUrl);
    final visibleCount = activePaneCount;
    final navigatedPanes = <int>[];
    final sameUrlPanes = <int>[];
    var loadedOrder = 0;
    for (var i = 0; i < visibleCount; i++) {
      if (_isDisposed ||
          seq != _webViewContentModeSeq ||
          navSeq != _webviewNavigationSeq ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning ||
          _mode != WorkspaceMode.webview) {
        return;
      }
      final controller = _webControllers[i];
      if (controller == null) continue;
      if (isGoogleLoginUrl(_paneStates[i].currentUrl)) {
        continue;
      }
      if (_isSameNormalizedUrl(_paneStates[i].currentUrl, activeAiStudioUrl)) {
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
            seq != _webViewContentModeSeq ||
            navSeq != _webviewNavigationSeq ||
            _isBroadcasting ||
            _isHeadlessAutoBatchRunning ||
            _mode != WorkspaceMode.webview) {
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
        await controller.loadUrl(urlRequest: URLRequest(url: targetUri));
      } catch (_) {}
    }
    if (sameUrlPanes.isNotEmpty &&
        !_isDisposed &&
        seq == _webViewContentModeSeq &&
        navSeq == _webviewNavigationSeq &&
        isWebViewImageMode) {
      unawaited(
        Future.wait(
          sameUrlPanes.map(
            (paneIndex) => applyRunSettingsToPane(paneIndex, silent: true),
          ),
        ),
      );
    }
    if (navigatedPanes.isNotEmpty) {
      unawaited(
        _runFallbackRunSettingsSync(
          navigatedPanes,
          navSeq: navSeq,
          contentModeSeq: seq,
        ),
      );
    }
  }

  void setLayout(PaneLayout layout) {
    if (_layout == layout) return;
    if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
      _lastGlobalNotice = _isHeadlessAutoBatchRunning
          ? 'ヘッドレス自動生成中は画面レイアウトを変更できません。'
          : '一斉送信中は画面レイアウトを変更できません。';
      _safeNotifyListeners();
      return;
    }
    _layout = layout;
    _ensureVisibleTargetPaneSelected();
    _safeNotifyListeners();
  }

  void setFocusedPaneIndex(int index) {
    if (index < 0 || index >= activePaneCount) return;
    _focusedPaneIndex = index;
    _safeNotifyListeners();
  }

  void toggleForceGridOnCompact() {
    if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
      _rejectIfBroadcasting('表示形式の切替');
      return;
    }
    _forceGridOnCompact = !_forceGridOnCompact;
    _safeNotifyListeners();
  }

  void toggleTargetPane(int index) {
    if (index < 0 || index >= 4) return;
    _targetPanes[index] = !_targetPanes[index];
    _safeNotifyListeners();
  }

  int addReferenceImages(List<ReferenceImageItem> items) {
    final existingPaths = _referenceImages.map((e) => e.filePath).toSet();
    var added = 0;
    for (final item in items) {
      if (_referenceImages.length >= GeminiApiService.maxReferenceImageCount) {
        break;
      }
      if (!existingPaths.contains(item.filePath)) {
        _referenceImages.add(item);
        existingPaths.add(item.filePath);
        added++;
      }
    }
    if (added > 0) {
      _safeNotifyListeners();
    }
    return added;
  }

  void removeReferenceImageAt(int index) {
    if (index < 0 || index >= _referenceImages.length) return;
    _referenceImages.removeAt(index);
    _safeNotifyListeners();
  }

  void clearReferenceImages() {
    _referenceImages.clear();
    _safeNotifyListeners();
  }

  void registerWebController(int paneIndex, InAppWebViewController controller) {
    if (!_isValidPaneIndex(paneIndex)) return;
    _webControllers[paneIndex] = controller;
  }

  void unregisterWebController(
    int paneIndex,
    InAppWebViewController controller,
  ) {
    if (!_isValidPaneIndex(paneIndex)) return;
    if (identical(_webControllers[paneIndex], controller)) {
      _webControllers[paneIndex] = null;
      if (_paneStates[paneIndex].isWebLoading) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          isWebLoading: false,
        );
        _safeNotifyListeners();
      }
    }
  }

  void updateWebPaneLoading(int paneIndex, bool loading, {String? url}) {
    if (!_isValidPaneIndex(paneIndex)) return;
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
    if (!_isValidPaneIndex(paneIndex) || url == null || url.isEmpty) return;
    if (isGoogleLoginUrl(url)) {
      _paneWasOnLoginPage[paneIndex] = true;
    }
    if (_paneStates[paneIndex].currentUrl != url) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        currentUrl: url,
      );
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
      if (_needsImageModelRedirectAfterLogin(effectiveUrl)) {
        unawaited(_navigatePaneToActiveUrl(paneIndex));
      }
      unawaited(_syncSiblingLoginPanes(sourcePaneIndex: paneIndex));
    }
  }

  bool _needsImageModelRedirectAfterLogin(String url) {
    if (_webViewContentMode != WebViewContentMode.image) return false;
    final targetUri = Uri.tryParse(activeAiStudioUrl);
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
    if (!_isValidPaneIndex(paneIndex) ||
        _isDisposed ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning) {
      return;
    }
    _markPendingRunSettingsSync(paneIndex);
    try {
      await _webControllers[paneIndex]?.loadUrl(
        urlRequest: URLRequest(url: WebUri(activeAiStudioUrl)),
      );
    } catch (_) {}
  }

  void updateWebPaneError(int paneIndex, String description) {
    if (!_isValidPaneIndex(paneIndex)) return;
    _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
      isWebLoading: false,
      lastStatusMessage: '読み込みエラー: $description',
    );
    _safeNotifyListeners();
  }

  Future<void> _syncSiblingLoginPanes({required int sourcePaneIndex}) async {
    if (_isDisposed || _isBroadcasting || _isHeadlessAutoBatchRunning) return;
    final accountIndex = accountIndexForPane(sourcePaneIndex);
    final aiStudioUri = WebUri(activeAiStudioUrl);
    final navSeq = _webviewNavigationSeq;
    var synced = 0;

    for (var i = 0; i < activePaneCount; i++) {
      if (_isDisposed ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning ||
          _mode != WorkspaceMode.webview ||
          navSeq != _webviewNavigationSeq) {
        return;
      }
      if (i == sourcePaneIndex) continue;
      if (accountIndexForPane(i) != accountIndex) continue;
      if (!isGoogleLoginUrl(_paneStates[i].currentUrl)) continue;
      final controller = _webControllers[i];
      if (controller == null) continue;
      // We are navigating this login-page sibling to AI Studio; treat it as
      // already handled so its own load-stop does not trigger another sibling
      // sync cascade (which used to reload the remaining login panes again).
      _paneWasOnLoginPage[i] = false;
      _markPendingRunSettingsSync(i);
      try {
        await controller.loadUrl(urlRequest: URLRequest(url: aiStudioUri));
        synced++;
      } catch (_) {}
    }

    if (_isDisposed ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning ||
        _mode != WorkspaceMode.webview ||
        navSeq != _webviewNavigationSeq) {
      return;
    }
    if (synced > 0) {
      _lastGlobalNotice =
          '${_settings.accountLabel(accountIndex)} のログイン完了を検知し、同じアカウントの他 $synced 画面を AI Studio へ更新しました。';
      _safeNotifyListeners();
    }
  }

  List<int> visiblePanesForAccount(int accountIndex) {
    final result = <int>[];
    for (var i = 0; i < activePaneCount; i++) {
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
      _lastGlobalNotice =
          '現在のレイアウト内に ${_settings.accountLabel(accountIndex)} が割り当てられた画面がありません。';
      _safeNotifyListeners();
      return;
    }
    final loginUrl =
        'https://accounts.google.com/AccountChooser?continue=${Uri.encodeComponent(activeAiStudioUrl)}';
    await openUrlInPane(targetPanes.first, loginUrl);
    if (_isDisposed) return;
    if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
      // A broadcast/auto-batch started while the navigation was in flight. Do
      // not overwrite its progress notice with the (already completed) login
      // navigation message.
      return;
    }
    _lastGlobalNotice =
        '画面${targetPanes.first + 1} で ${_settings.accountLabel(accountIndex)} のログイン画面を開きました。ログイン完了後、同じアカウントの他画面も自動更新されます。';
    _safeNotifyListeners();
  }

  Future<void> reloadAccountPanes(int accountIndex) async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('画面を更新する操作')) return;
    final navSeq = ++_webviewNavigationSeq;
    final targetPanes = visiblePanesForAccount(accountIndex);
    final aiStudioUri = WebUri(activeAiStudioUrl);
    if (targetPanes.isNotEmpty) {
      _resetWebviewSessionContext();
    }
    var loadedOrder = 0;
    for (final paneIndex in targetPanes) {
      if (_isDisposed ||
          navSeq != _webviewNavigationSeq ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning) {
        return;
      }
      final controller = _webControllers[paneIndex];
      if (controller == null) continue;
      if (loadedOrder > 0) {
        final ok = await _delayCancellable(200);
        if (!ok ||
            _isDisposed ||
            navSeq != _webviewNavigationSeq ||
            _isBroadcasting ||
            _isHeadlessAutoBatchRunning) {
          return;
        }
      }
      if (!identical(_webControllers[paneIndex], controller)) continue;
      loadedOrder++;
      _markPendingRunSettingsSync(paneIndex);
      try {
        await controller.loadUrl(
          urlRequest: URLRequest(url: aiStudioUri),
        );
      } catch (_) {}
    }
    if (_isDisposed ||
        navSeq != _webviewNavigationSeq ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning) {
      return;
    }
    if (targetPanes.isNotEmpty) {
      _lastGlobalNotice =
          '${_settings.accountLabel(accountIndex)} の ${targetPanes.length} 画面を AI Studio へ更新しました。';
      _safeNotifyListeners();
    }
  }

  Future<bool> logoutAccount(int accountIndex) async {
    if (_isDisposed) return false;
    if (_rejectIfBroadcasting('ログアウトする操作')) return false;
    final cleared = await _profileManager.clearAccountCookies(accountIndex);
    if (_isDisposed) return false;
    final label = _settings.accountLabel(accountIndex);
    if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
      // Cookies are already cleared. Reloading panes now would tear down the
      // in-flight broadcast/auto-batch, so defer it to the next navigation.
      _lastGlobalNotice = cleared
          ? '$label からログアウトしました（一斉送信中/自動生成中のため画面の再読み込みはスキップしました）。'
          : '$label の Cookie 削除に失敗しました。';
      _safeNotifyListeners();
      return cleared;
    }
    final targetPanes = visiblePanesForAccount(accountIndex);
    final aiStudioUri = WebUri(activeAiStudioUrl);
    if (cleared) {
      final navSeq = ++_webviewNavigationSeq;
      _resetWebviewSessionContext();
      for (final paneIndex in targetPanes) {
        if (_isDisposed ||
            navSeq != _webviewNavigationSeq ||
            _isBroadcasting ||
            _isHeadlessAutoBatchRunning) {
          return true;
        }
        _paneWasOnLoginPage[paneIndex] = false;
        _markPendingRunSettingsSync(paneIndex);
        try {
          await _webControllers[paneIndex]?.loadUrl(
            urlRequest: URLRequest(url: aiStudioUri),
          );
        } catch (_) {}
      }
      if (_isDisposed ||
          navSeq != _webviewNavigationSeq ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning) {
        return true;
      }
      _lastGlobalNotice = '$label からログアウトしました。';
    } else {
      _lastGlobalNotice = '$label の Cookie 削除に失敗しました。';
    }
    _safeNotifyListeners();
    return cleared;
  }

  Future<void> reloadPane(int paneIndex) async {
    if (!_isValidPaneIndex(paneIndex)) return;
    if (_rejectIfBroadcasting('画面をリロードする操作')) return;
    if (isWebViewImageMode) {
      _pendingRunSettingsSyncOnLoad[paneIndex] = true;
    }
    try {
      await _webControllers[paneIndex]?.reload();
    } catch (_) {}
  }

  Future<void> openUrlInPane(int paneIndex, String url) async {
    if (!_isValidPaneIndex(paneIndex) || _isDisposed) return;
    if (_rejectIfBroadcasting('画面を移動する操作')) return;
    if (!AppSettings.isValidAiStudioUrl(url) ||
        (!isConfiguredAiStudioDestination(url) && !isGoogleLoginUrl(url))) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '無効または許可されていない URL のため移動をブロックしました',
      );
      _safeNotifyListeners();
      return;
    }
    try {
      if (isWebViewImageMode && isConfiguredAiStudioDestination(url)) {
        _pendingRunSettingsSyncOnLoad[paneIndex] = true;
      }
      await _webControllers[paneIndex]?.loadUrl(
        urlRequest: URLRequest(url: WebUri(url.trim())),
      );
    } catch (_) {}
  }

  Future<void> openAllPanesToAiStudio() async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('全画面を移動する操作')) return;
    final navSeq = ++_webviewNavigationSeq;
    _resetWebviewSessionContext();
    final url = WebUri(activeAiStudioUrl);
    final shouldSyncRunSettings = isWebViewImageMode;
    final count = activePaneCount;
    final navigatedPanes = <int>[];

    for (var i = 0; i < count; i++) {
      if (_isDisposed ||
          navSeq != _webviewNavigationSeq ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning ||
          _mode != WorkspaceMode.webview) {
        return;
      }
      final controller = _webControllers[i];
      if (controller == null) continue;
      if (navigatedPanes.isNotEmpty) {
        final ok = await _delayCancellable(200);
        if (!ok ||
            _isDisposed ||
            navSeq != _webviewNavigationSeq ||
            _isBroadcasting ||
            _isHeadlessAutoBatchRunning ||
            _mode != WorkspaceMode.webview) {
          return;
        }
      }
      if (!identical(_webControllers[i], controller)) continue;
      if (shouldSyncRunSettings) {
        _pendingRunSettingsSyncOnLoad[i] = true;
      }
      navigatedPanes.add(i);
      try {
        await controller.loadUrl(urlRequest: URLRequest(url: url));
      } catch (_) {}
    }

    await _runFallbackRunSettingsSync(navigatedPanes, navSeq: navSeq);
  }

  Future<String?> _checkPaneOriginRejection(
    int paneIndex,
    InAppWebViewController controller,
  ) async {
    var currentUrl = _paneStates[paneIndex].currentUrl;
    if (currentUrl.isEmpty) {
      try {
        currentUrl =
            (await controller.getUrl().timeout(_webviewUrlTimeout))
                    ?.toString() ??
                '';
      } catch (_) {}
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
    if (!forceConfigUpdate && !effectiveAutoCaptureWebviewImages) return;
    if (!_isValidPaneIndex(paneIndex)) return;
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    final rejection = await _checkPaneOriginRejection(paneIndex, controller);
    if (rejection != null || _isDisposed) return;
    final script = AiStudioJsBridge.buildImageObserverScript(
      paneIndex: paneIndex,
      selectors: _settings.selectorConfig,
      autoCaptureEnabled: effectiveAutoCaptureWebviewImages,
      requirePostSubmit: _isHeadlessAutoBatchRunning,
      resetPostSubmit: resetPostSubmit,
    );
    try {
      await controller
          .evaluateJavascript(source: script)
          .timeout(_webviewCommandTimeout);
    } catch (_) {}
  }

  Future<bool> manualCaptureFromPane(int paneIndex) async {
    if (!_isValidPaneIndex(paneIndex) || _isDisposed) return false;
    if (_rejectIfBroadcasting('画像を回収する操作')) return false;
    final controller = _webControllers[paneIndex];
    if (controller == null) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: 'WebView 未初期化',
      );
      _safeNotifyListeners();
      return false;
    }
    final rejection = await _checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning) {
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
        selectors: _settings.selectorConfig,
        autoCaptureEnabled: effectiveAutoCaptureWebviewImages,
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
      if (_isDisposed ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning) {
        return false;
      }
      _lastGlobalNotice = '画面${paneIndex + 1} の画像スキャンを実行しました。';
      _safeNotifyListeners();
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
    for (var i = 0; i < activePaneCount; i++) {
      if (_isDisposed ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning) {
        break;
      }
      final controller = _webControllers[i];
      if (controller == null) continue;
      final rejection = await _checkPaneOriginRejection(i, controller);
      if (_isDisposed ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning) {
        break;
      }
      if (rejection != null) continue;
      try {
        final script = AiStudioJsBridge.buildImageObserverScript(
          paneIndex: i,
          selectors: _settings.selectorConfig,
          autoCaptureEnabled: effectiveAutoCaptureWebviewImages,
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
    if (_isDisposed ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning) {
      return triggered;
    }
    _lastGlobalNotice = '$triggered 画面から画像スキャンを実行しました。';
    _safeNotifyListeners();
    return triggered;
  }

  Future<String> _ensureWebviewSessionId() async {
    final epoch = _webviewSessionEpoch;
    final current = _activeWebviewSessionId;
    if (current != null) return current;

    final pending = _pendingWebviewSessionFuture;
    if (pending != null && _pendingWebviewSessionEpoch == epoch) {
      return pending;
    }

    final pendingMeta = _pendingWebviewSession;
    final future = () async {
      final session = await _libraryRepository.createSession(
        prompt: (pendingMeta != null && pendingMeta.prompt.isNotEmpty)
            ? pendingMeta.prompt
            : '(WebView 自動キャプチャ)',
        referenceImagePaths:
            pendingMeta?.referenceImagePaths ??
            _referenceImages.map((e) => e.filePath).toList(),
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
        aspectRatio: pendingMeta?.aspectRatio ?? _settings.aspectRatio,
      );
      if (_isDisposed) return session.id;
      if (epoch == _webviewSessionEpoch) {
        _activeWebviewSessionId = session.id;
        _pendingWebviewSession = null;
      }
      _cacheSession(session);
      return session.id;
    }();
    _pendingWebviewSessionFuture = future;
    _pendingWebviewSessionEpoch = epoch;
    try {
      return await future;
    } finally {
      if (identical(_pendingWebviewSessionFuture, future)) {
        _pendingWebviewSessionFuture = null;
      }
    }
  }

  void _replaceSessionInMemoryLists(GenerationSession updatedSession) {
    _cacheSession(updatedSession);
    if (_latestSession?.id == updatedSession.id) {
      _latestSession = updatedSession;
    }
    final listIdx = _sessions.indexWhere((s) => s.id == updatedSession.id);
    if (listIdx >= 0) {
      final nextList = List<GenerationSession>.of(_sessions);
      nextList[listIdx] = updatedSession;
      _sessions = nextList;
    }
  }

  void _updateCachedSessionWithImage(
    String sessionId,
    GeneratedImageRecord record,
  ) {
    final existing =
        findSessionById(sessionId) ??
        (_latestSession?.id == sessionId ? _latestSession : null);
    if (existing != null && !existing.images.any((i) => i.id == record.id)) {
      final updatedImages = List<GeneratedImageRecord>.of(existing.images)
        ..add(record)
        ..sort((a, b) {
          final paneCmp = a.paneIndex.compareTo(b.paneIndex);
          return paneCmp != 0 ? paneCmp : a.createdAt.compareTo(b.createdAt);
        });
      _replaceSessionInMemoryLists(existing.copyWith(images: updatedImages));
    }
  }

  Future<bool> handleWebviewCapturedImage({
    required int paneIndex,
    required String base64Data,
    required String mimeType,
    bool isAutoCapture = false,
    int remainingInBatch = 0,
  }) async {
    if (_isDisposed || !_isValidPaneIndex(paneIndex)) return false;
    if (isAutoCapture && !effectiveAutoCaptureWebviewImages) return false;
    final captureEpoch = _webviewSessionEpoch;
    final captureBatchRunSeq =
        _isHeadlessAutoBatchRunning ? _headlessAutoBatchRunSeq : null;
    final captureBatchRound =
        captureBatchRunSeq != null ? _headlessAutoBatchRound : null;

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

    final trackInFlightHeadlessSave =
        captureBatchRunSeq != null &&
        captureBatchRound != null &&
        captureBatchRound > 0;
    if (trackInFlightHeadlessSave) {
      _headlessInFlightSaveCounts[paneIndex] =
          (_headlessInFlightSaveCounts[paneIndex] ?? 0) + 1;
    }

    try {
      final bytes = cleanedBase64.length >= _computeBase64ThresholdLength
          ? await compute(base64Decode, cleanedBase64)
          : base64Decode(cleanedBase64);
      if (_isDisposed) return false;
      if (isAutoCapture && !effectiveAutoCaptureWebviewImages) return false;
      if (captureEpoch != _webviewSessionEpoch) return false;
      if (bytes.length < 1024) return false;
      if (bytes.length > _maxCapturedImageBytes) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: '画像サイズが上限 (50MB) を超えています',
        );
        _safeNotifyListeners();
        return false;
      }

      final sessionId = await _ensureWebviewSessionId();
      if (_isDisposed) return false;
      if (isAutoCapture && !effectiveAutoCaptureWebviewImages) return false;
      if (_deletedSessionIds.contains(sessionId)) {
        return true;
      }
      final safeMimeType = ImageMediaUtils.sanitizeMimeType(mimeType);

      final record = await _libraryRepository.saveImageBytes(
        sessionId: sessionId,
        paneIndex: paneIndex,
        bytes: bytes,
        mimeType: safeMimeType,
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
      );
      _libraryMutationSeq++;
      if (_isDisposed) return false;
      if (_deletedSessionIds.contains(sessionId)) {
        // The session was deleted while the image bytes were being written and
        // persisted. Do not resurrect a deleted session in pane/UI state. Report
        // success so the JS observer marks the image as captured instead of
        // retrying it into a fresh session.
        return true;
      }

      final isCurrentEpoch = captureEpoch == _webviewSessionEpoch;
      _updateCachedSessionWithImage(sessionId, record);
      if (isCurrentEpoch) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          latestRecord: record,
          lastStatusMessage: '画像をライブラリに保存しました',
        );
      }
      if (captureBatchRunSeq != null &&
          _isHeadlessAutoBatchRunning &&
          captureBatchRunSeq == _headlessAutoBatchRunSeq) {
        _headlessAutoBatchGeneratedCount++;
        // A single response can contain several final images. Only mark the
        // pane complete after the last capture in the same round so the round
        // does not reset the page (and lose remaining captures) between them
        // or let a late save mark a later round's pane as done.
        if (remainingInBatch <= 0 &&
            captureBatchRound == _headlessAutoBatchRound &&
            _headlessRoundActivePanes.contains(paneIndex)) {
          _headlessRoundCapturedPanes.add(paneIndex);
        }
        final wakeup = _headlessCaptureWakeup;
        if (wakeup != null && !wakeup.isCompleted) {
          wakeup.complete();
        }
      }
      final updatedSession = findSessionById(sessionId);
      if (isCurrentEpoch &&
          updatedSession != null &&
          updatedSession.images.isNotEmpty) {
        _latestSession = updatedSession;
      }
      _safeNotifyListeners();
      try {
        await refreshLibrary();
      } catch (_) {}
      return true;
    } catch (e) {
      if (_isDisposed) return false;
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '画像保存エラー: $e',
      );
      _safeNotifyListeners();
      return false;
    } finally {
      if (trackInFlightHeadlessSave &&
          captureBatchRunSeq == _headlessAutoBatchRunSeq &&
          captureBatchRound == _headlessAutoBatchRound) {
        final nextCount = (_headlessInFlightSaveCounts[paneIndex] ?? 1) - 1;
        if (nextCount <= 0) {
          _headlessInFlightSaveCounts.remove(paneIndex);
        } else {
          _headlessInFlightSaveCounts[paneIndex] = nextCount;
        }
        final wakeup = _headlessCaptureWakeup;
        if (wakeup != null && !wakeup.isCompleted) {
          wakeup.complete();
        }
      }
    }
  }

  List<int> _selectedVisiblePaneIndices() {
    final indices = <int>[];
    for (var i = 0; i < activePaneCount; i++) {
      if (_targetPanes[i]) indices.add(i);
    }
    return indices;
  }

  Future<void> broadcastPromptAndImages({
    required String prompt,
    bool autoSubmitWebview = true,
  }) async {
    if (_isBroadcasting || _isHeadlessAutoBatchRunning) return;

    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty && _referenceImages.isEmpty) {
      _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
      _safeNotifyListeners();
      return;
    }

    final initialTargets = _selectedVisiblePaneIndices();
    if (initialTargets.isEmpty) {
      _lastGlobalNotice = '送信対象の画面を1つ以上選択してください。';
      _safeNotifyListeners();
      return;
    }

    if (_mode == WorkspaceMode.api &&
        initialTargets.any(
          (i) =>
              _paneStates[i].isApiGenerating ||
              _pendingSingleRegeneratePanes.contains(i),
        )) {
      _lastGlobalNotice = '選択された画面の中に現在生成中の画面があります。完了をお待ちください。';
      _safeNotifyListeners();
      return;
    }

    // Capture the queue before marking the broadcast active: listeners fired by
    // notifyListeners() must not be able to enqueue a mutation that this
    // broadcast then waits on (deadlock).
    final pendingSettings = _settingsMutationQueue;
    _isBroadcasting = true;
    final broadcastDone = Completer<void>();
    _broadcastCompletion = broadcastDone.future;
    _lastGlobalNotice = null;
    _safeNotifyListeners();

    try {
      // Let a settings mutation that is already in flight finish before the
      // broadcast snapshot is taken. New mutations wait for this broadcast.
      if (pendingSettings != null) {
        await pendingSettings;
      }
      if (_isDisposed) return;

      // Pending settings can change headless/layout or reset panes, so derive
      // the final target set once that queue has drained.
      final targets = _selectedVisiblePaneIndices();
      if (targets.isEmpty) {
        _lastGlobalNotice = '送信対象の画面を1つ以上選択してください。';
        return;
      }
      if (_mode == WorkspaceMode.api &&
          targets.any(
            (i) =>
                _paneStates[i].isApiGenerating ||
                _pendingSingleRegeneratePanes.contains(i),
          )) {
        _lastGlobalNotice = '選択された画面の中に現在生成中の画面があります。完了をお待ちください。';
        return;
      }

      if (_mode == WorkspaceMode.webview) {
        await _broadcastToWebviews(
          prompt: trimmedPrompt,
          targets: targets,
          autoSubmit: autoSubmitWebview,
        );
      } else {
        await _broadcastToGeminiApi(
          prompt: trimmedPrompt,
          targets: targets,
        );
      }
    } catch (e) {
      _lastGlobalNotice = '実行中にエラーが発生しました: $e';
    } finally {
      _isBroadcasting = false;
      _broadcastCompletion = null;
      if (!broadcastDone.isCompleted) {
        broadcastDone.complete();
      }
      _safeNotifyListeners();
    }
  }

  static bool _isSameNormalizedUrl(String currentUrl, String targetUrl) {
    final cur = Uri.tryParse(currentUrl.trim());
    final tgt = Uri.tryParse(targetUrl.trim());
    if (cur == null || tgt == null) return false;
    return cur.scheme.toLowerCase() == tgt.scheme.toLowerCase() &&
        cur.host.toLowerCase() == tgt.host.toLowerCase() &&
        cur.port == tgt.port &&
        cur.path == tgt.path &&
        cur.query == tgt.query;
  }

  Future<void> _navigateAllActivePanesToActiveUrl() async {
    if (_isDisposed || _isHeadlessAutoBatchRunning) return;
    final navSeq = ++_webviewNavigationSeq;
    _resetWebviewSessionContext();
    final targetUri = WebUri(activeAiStudioUrl);
    final count = activePaneCount;
    final navigatedPanes = <int>[];
    var loadedOrder = 0;
    for (var i = 0; i < count; i++) {
      if (_isDisposed ||
          navSeq != _webviewNavigationSeq ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning ||
          _mode != WorkspaceMode.webview) {
        return;
      }
      final controller = _webControllers[i];
      if (controller == null) continue;
      if (isGoogleLoginUrl(_paneStates[i].currentUrl)) continue;
      if (_isSameNormalizedUrl(_paneStates[i].currentUrl, activeAiStudioUrl)) {
        await installObserverOnPane(i, forceConfigUpdate: true);
        continue;
      }
      if (loadedOrder > 0) {
        final ok = await _delayCancellable(200);
        if (!ok ||
            _isDisposed ||
            navSeq != _webviewNavigationSeq ||
            _isBroadcasting ||
            _isHeadlessAutoBatchRunning ||
            _mode != WorkspaceMode.webview) {
          return;
        }
      }
      if (!identical(_webControllers[i], controller)) continue;
      loadedOrder++;
      if (isWebViewImageMode) {
        _pendingRunSettingsSyncOnLoad[i] = true;
        navigatedPanes.add(i);
      }
      try {
        await controller.loadUrl(urlRequest: URLRequest(url: targetUri));
      } catch (_) {}
    }
    if (navigatedPanes.isNotEmpty) {
      unawaited(_runFallbackRunSettingsSync(navigatedPanes, navSeq: navSeq));
    }
  }

  Future<void> setHeadlessMode(bool enabled) async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('ヘッドレスモードの切替')) return;
    await _enqueueSettingsMutation(() async {
      if (_isDisposed || _settings.headlessMode == enabled) return;
      if (_isBroadcasting || _isHeadlessAutoBatchRunning) {
        _rejectIfBroadcasting('ヘッドレスモードの切替');
        return;
      }
      await _applySettingsUpdate(_settings.copyWith(headlessMode: enabled));
      if (_isDisposed) return;
      if (enabled) {
        _targetPanes.setAll(0, const [true, true, true, true]);
      }
      _ensureVisibleTargetPaneSelected();
      _lastGlobalNotice = enabled
          ? 'ヘッドレスモードを有効にしました。画面には1ページのみ表示し、バックグラウンドの4画面へ同時送信します。'
          : 'ヘッドレスモードを無効にしました。';
      _safeNotifyListeners();
    });
  }

  void setHeadlessAutoBatchTargetCount(int count) {
    // The running batch owns its resolved target. Letting the UI/property drift
    // during a run would make the progress text and stop condition disagree.
    if (_isHeadlessAutoBatchRunning) return;
    final clamped = count.clamp(
      minHeadlessAutoBatchTarget,
      maxHeadlessAutoBatchTarget,
    );
    if (_headlessAutoBatchTargetCount == clamped) return;
    _headlessAutoBatchTargetCount = clamped;
    _safeNotifyListeners();
  }

  void _wakeHeadlessBatchWaiters() {
    final wakeup = _headlessCaptureWakeup;
    if (wakeup != null && !wakeup.isCompleted) {
      wakeup.complete();
    }
    for (final cancel in _headlessBatchCancelWaiters.toList()) {
      cancel();
    }
    _headlessBatchCancelWaiters.clear();
  }

  Future<bool> _delayHeadlessBatch(int delayMs, {required int runSeq}) {
    if (_isDisposed ||
        _headlessAutoBatchStopRequested ||
        runSeq != _headlessAutoBatchRunSeq) {
      return Future<bool>.value(false);
    }
    if (delayMs <= 0) return Future<bool>.value(true);
    final done = Completer<bool>();
    late final Timer timer;
    void cancelWaiter() {
      _headlessBatchCancelWaiters.remove(cancelWaiter);
      _cancelWaiters.remove(cancelWaiter);
      _activeTimers.remove(timer);
      timer.cancel();
      if (!done.isCompleted) done.complete(false);
    }

    timer = Timer(Duration(milliseconds: delayMs), () {
      _headlessBatchCancelWaiters.remove(cancelWaiter);
      _cancelWaiters.remove(cancelWaiter);
      _activeTimers.remove(timer);
      if (!done.isCompleted) {
        done.complete(
          !_isDisposed &&
              !_headlessAutoBatchStopRequested &&
              runSeq == _headlessAutoBatchRunSeq,
        );
      }
    });
    _activeTimers.add(timer);
    _cancelWaiters.add(cancelWaiter);
    _headlessBatchCancelWaiters.add(cancelWaiter);
    return done.future;
  }

  Future<void> _waitForHeadlessCaptureOrPoll(
    int delayMs, {
    required int runSeq,
  }) async {
    if (_isDisposed ||
        _headlessAutoBatchStopRequested ||
        runSeq != _headlessAutoBatchRunSeq ||
        delayMs <= 0) {
      return;
    }
    final wakeup = Completer<void>();
    _headlessCaptureWakeup = wakeup;
    late final Timer timer;
    void finish() {
      _headlessBatchCancelWaiters.remove(finish);
      _cancelWaiters.remove(finish);
      _activeTimers.remove(timer);
      timer.cancel();
      if (identical(_headlessCaptureWakeup, wakeup)) {
        _headlessCaptureWakeup = null;
      }
      if (!wakeup.isCompleted) wakeup.complete();
    }

    timer = Timer(Duration(milliseconds: delayMs), finish);
    _activeTimers.add(timer);
    _cancelWaiters.add(finish);
    _headlessBatchCancelWaiters.add(finish);
    try {
      await wakeup.future;
    } finally {
      finish();
    }
  }

  void stopHeadlessAutoBatch() {
    if (!_isHeadlessAutoBatchRunning) return;
    _headlessAutoBatchStopRequested = true;
    _lastGlobalNotice =
        'ヘッドレス自動生成の停止を要求しました（現在 $_headlessAutoBatchGeneratedCount / $_headlessAutoBatchTargetCount 枚）。';
    _wakeHeadlessBatchWaiters();
    _safeNotifyListeners();
  }

  Future<Map<String, dynamic>?> _inspectPaneGenerationStatus(
    int paneIndex,
  ) async {
    if (_isDisposed || !_isValidPaneIndex(paneIndex)) return null;
    final controller = _webControllers[paneIndex];
    if (controller == null) return null;
    final rejection = await _checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed || rejection != null) return null;
    try {
      final body = AiStudioJsBridge.buildPaneStatusCheckFunctionBody(
        selectors: _settings.selectorConfig,
      );
      final res = await controller
          .callAsyncJavaScript(functionBody: body)
          .timeout(const Duration(seconds: 8));
      if (_isDisposed || res?.error != null) return null;
      return _parseJsReport(res?.value);
    } catch (_) {
      return null;
    }
  }

  Future<void> _triggerPaneAutoScanQuietly(
    int paneIndex, {
    bool installObserver = false,
  }) async {
    if (_isDisposed || !_isValidPaneIndex(paneIndex)) return;
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    try {
      if (installObserver) {
        await installObserverOnPane(paneIndex, forceConfigUpdate: true);
        if (_isDisposed || !identical(_webControllers[paneIndex], controller)) {
          return;
        }
      }
      // ヘッドレス自動生成では最終画像のみを対象にした自動スキャンを使う
      await controller
          .evaluateJavascript(
            source:
                'window.__aiStudioMultiAutoScan && window.__aiStudioMultiAutoScan();',
          )
          .timeout(_webviewCommandTimeout);
    } catch (_) {}
  }

  Future<void> _resetPanesForHeadlessRound(
    List<int> panes, {
    required int runSeq,
    required int postResetDelayMs,
  }) async {
    final targetUri = WebUri(activeAiStudioUrl);
    for (var idx = 0; idx < panes.length; idx++) {
      if (_isDisposed ||
          _headlessAutoBatchStopRequested ||
          runSeq != _headlessAutoBatchRunSeq) {
        return;
      }
      final paneIndex = panes[idx];
      final controller = _webControllers[paneIndex];
      if (controller == null) continue;
      if (idx > 0) {
        final ok = await _delayHeadlessBatch(200, runSeq: runSeq);
        if (!ok) return;
      }
      try {
        await controller.loadUrl(urlRequest: URLRequest(url: targetUri));
      } catch (_) {}
    }

    final ok = await _delayHeadlessBatch(postResetDelayMs, runSeq: runSeq);
    if (!ok) return;

    // Wait briefly if any pane is still loading, then re-apply run settings.
    final waitDeadline = DateTime.now().add(const Duration(seconds: 30));
    while (!_isDisposed &&
        !_headlessAutoBatchStopRequested &&
        runSeq == _headlessAutoBatchRunSeq &&
        DateTime.now().isBefore(waitDeadline)) {
      final anyLoading = panes.any((p) => _paneStates[p].isWebLoading);
      if (!anyLoading) break;
      final stepOk = await _delayHeadlessBatch(300, runSeq: runSeq);
      if (!stepOk) return;
    }

    if (_isDisposed ||
        _headlessAutoBatchStopRequested ||
        runSeq != _headlessAutoBatchRunSeq) {
      return;
    }

    await Future.wait(
      panes.map((paneIndex) async {
        await installObserverOnPane(paneIndex, forceConfigUpdate: true);
        if (_isDisposed ||
            _headlessAutoBatchStopRequested ||
            runSeq != _headlessAutoBatchRunSeq) {
          return;
        }
        await _applyRunSettingsToPaneInternalQueued(
          paneIndex,
          silent: true,
          allowDuringHeadlessAutoBatch: true,
        );
      }),
    );
  }

  /// Headless-only continuous image generation loop: repeatedly sends the same
  /// prompt and reference images until [targetCount] images have been saved to
  /// the library (or the user stops it).
  Future<void> startHeadlessAutoBatch({
    required String prompt,
    int? targetCount,
    int pollIntervalMs = 2500,
    int roundTimeoutMs = 120000,
    int postResetDelayMs = 1200,
  }) async {
    if (_isDisposed) return;
    if (_isBroadcasting || _isHeadlessAutoBatchRunning) return;

    if (!isHeadlessActive) {
      _lastGlobalNotice = '指定枚数の自動連続生成はヘッドレスモード専用機能です。';
      _safeNotifyListeners();
      return;
    }
    if (!isWebViewImageMode) {
      _lastGlobalNotice = '指定枚数の自動連続生成は WebView 画像生成モードでのみ利用できます。';
      _safeNotifyListeners();
      return;
    }

    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty && _referenceImages.isEmpty) {
      _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
      _safeNotifyListeners();
      return;
    }

    final resolvedTarget = (targetCount ?? _headlessAutoBatchTargetCount).clamp(
      minHeadlessAutoBatchTarget,
      maxHeadlessAutoBatchTarget,
    );
    _headlessAutoBatchTargetCount = resolvedTarget;

    final initialTargets = _selectedVisiblePaneIndices();
    if (initialTargets.isEmpty) {
      _lastGlobalNotice = '送信対象の画面を1つ以上選択してください。';
      _safeNotifyListeners();
      return;
    }

    final safePollIntervalMs = pollIntervalMs.clamp(10, 60000);
    final safeRoundTimeoutMs = roundTimeoutMs.clamp(200, 600000);
    final safePostResetDelayMs = postResetDelayMs.clamp(0, 30000);

    // Synchronously lock headless batch state before any await so concurrent
    // startHeadlessAutoBatch or broadcastPromptAndImages calls cannot race.
    final pendingSettings = _settingsMutationQueue;
    final runSeq = ++_headlessAutoBatchRunSeq;
    _isHeadlessAutoBatchRunning = true;
    _headlessAutoBatchStopRequested = false;
    _headlessAutoBatchGeneratedCount = 0;
    _headlessAutoBatchRound = 0;
    _headlessRoundCapturedPanes.clear();
    _headlessRoundActivePanes.clear();
    _headlessInFlightSaveCounts.clear();
    _lastGlobalNotice =
        'ヘッドレス自動生成を準備しています（目標: $resolvedTarget 枚）...';
    _safeNotifyListeners();

    var consecutiveNoProgressRounds = 0;
    var consecutiveRateLimitHits = 0;
    String? stopReason;
    var preserveCustomNotice = false;

    try {
      if (pendingSettings != null) {
        try {
          await pendingSettings;
        } catch (_) {}
      }
      if (_isDisposed ||
          _headlessAutoBatchStopRequested ||
          runSeq != _headlessAutoBatchRunSeq) {
        return;
      }

      if (!isHeadlessActive || !isWebViewImageMode) {
        stopReason = 'モードが変更されたため自動生成を開始できませんでした。';
        return;
      }

      final refsSnapshot = List<ReferenceImageItem>.of(_referenceImages);
      final refPayloads = <Map<String, String>>[];
      try {
        final validated = await ReferenceImageItem.readValidatedList(
          refsSnapshot,
          maxSingleBytes: _maxSingleWebviewRefBytes,
          maxTotalBytes: _maxTotalWebviewRefBytes,
          singleLimitLabel: 'WebView 送信上限 (15MB)',
          totalLimitLabel: 'WebView 送信上限 (30MB)',
          isCancelled: () =>
              _isDisposed ||
              _headlessAutoBatchStopRequested ||
              runSeq != _headlessAutoBatchRunSeq,
        );
        if (_isDisposed ||
            _headlessAutoBatchStopRequested ||
            runSeq != _headlessAutoBatchRunSeq) {
          return;
        }
        for (final entry in validated) {
          if (_isDisposed ||
              _headlessAutoBatchStopRequested ||
              runSeq != _headlessAutoBatchRunSeq) {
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
        if (!_isDisposed && runSeq == _headlessAutoBatchRunSeq) {
          _lastGlobalNotice = '参照画像の読み込みに失敗しました: $e';
          preserveCustomNotice = true;
        }
        return;
      }

      // Group all images from this auto-batch run into one library session.
      _webviewSessionEpoch++;
      _activeWebviewSessionId = null;
      _pendingWebviewSession = _PendingWebviewSession(
        prompt: trimmedPrompt,
        referenceImagePaths: refsSnapshot.map((e) => e.filePath).toList(),
        aspectRatio: _settings.aspectRatio,
      );

      _lastGlobalNotice =
          'ヘッドレス自動生成を開始しました（目標: $resolvedTarget 枚）。';
      _safeNotifyListeners();

      while (!_isDisposed &&
          !_headlessAutoBatchStopRequested &&
          runSeq == _headlessAutoBatchRunSeq &&
          _headlessAutoBatchGeneratedCount < resolvedTarget) {
        final remaining = resolvedTarget - _headlessAutoBatchGeneratedCount;
        final availableTargets = _selectedVisiblePaneIndices();
        final roundCandidates = availableTargets
            .take(min(remaining, availableTargets.length))
            .toList();

        if (roundCandidates.isEmpty) {
          stopReason = '送信可能な画面がありません。';
          break;
        }

        _headlessAutoBatchRound++;
        final roundNumber = _headlessAutoBatchRound;
        _lastGlobalNotice =
            'ヘッドレス自動生成 実行中: $_headlessAutoBatchGeneratedCount / $resolvedTarget 枚（周回 $roundNumber・${roundCandidates.length}画面へ送信）';
        _safeNotifyListeners();

        // Reset panes on round 2+ so each round runs cleanly with the exact
        // same prompt, reference images, and run settings without context drift.
        if (roundNumber > 1) {
          await _resetPanesForHeadlessRound(
            roundCandidates,
            runSeq: runSeq,
            postResetDelayMs: safePostResetDelayMs,
          );
          if (_isDisposed ||
              _headlessAutoBatchStopRequested ||
              runSeq != _headlessAutoBatchRunSeq ||
              _headlessAutoBatchGeneratedCount >= resolvedTarget) {
            break;
          }
        }

        // Verify eligible panes.
        final activeTargets = <int>[];
        for (final paneIndex in roundCandidates) {
          if (_isDisposed ||
              _headlessAutoBatchStopRequested ||
              runSeq != _headlessAutoBatchRunSeq) {
            break;
          }
          final controller = _webControllers[paneIndex];
          if (controller == null) continue;
          final rejection = await _checkPaneOriginRejection(
            paneIndex,
            controller,
          );
          if (_isDisposed ||
              _headlessAutoBatchStopRequested ||
              runSeq != _headlessAutoBatchRunSeq) {
            break;
          }
          if (rejection == null) {
            activeTargets.add(paneIndex);
          } else {
            _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
              lastStatusMessage: rejection,
            );
          }
        }
        if (_isDisposed ||
            _headlessAutoBatchStopRequested ||
            runSeq != _headlessAutoBatchRunSeq) {
          break;
        }
        if (activeTargets.isEmpty) {
          stopReason = '送信可能な AI Studio 画面が見つかりませんでした。';
          break;
        }

        final userStaggerDelays = computeBroadcastDelays(
          targets: activeTargets,
          staggerEnabled: _settings.broadcastStaggerEnabled,
          intervalMs: _settings.broadcastStaggerIntervalMs,
        );
        final accountProtectionDelays = computeWebviewExtraSubmitDelays(
          targets: activeTargets,
          accountForPane: accountIndexForPane,
        );
        final sendDelays = <int, int>{
          for (final pane in activeTargets)
            pane: max(
              userStaggerDelays[pane] ?? 0,
              accountProtectionDelays[pane] ?? 0,
            ),
        };

        final countBeforeRound = _headlessAutoBatchGeneratedCount;
        _headlessRoundCapturedPanes.clear();
        _headlessRoundActivePanes.clear();
        _headlessInFlightSaveCounts.clear();
        final submittedPanes = <int>[];
        var roundRateLimited = false;
        // Pane-independent and potentially large (embedded reference images).
        final roundBroadcastBody = AiStudioJsBridge.buildBroadcastFunctionBody(
          prompt: trimmedPrompt,
          referenceFiles: refPayloads,
          selectors: _settings.selectorConfig,
          autoSubmit: true,
          extraSubmitDelayMs: 0,
        );

        await Future.wait(
          activeTargets.map((paneIndex) async {
            final delayMs = sendDelays[paneIndex] ?? 0;
            if (delayMs > 0) {
              _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
                lastStatusMessage:
                    '自動生成 待機中 (${(delayMs / 1000).toStringAsFixed(1)}s)...',
              );
              _safeNotifyListeners();
              final ok = await _delayHeadlessBatch(delayMs, runSeq: runSeq);
              if (!ok || _headlessAutoBatchGeneratedCount >= resolvedTarget) {
                return;
              }
            }

            if (_headlessAutoBatchGeneratedCount >= resolvedTarget) return;
            final controller = _webControllers[paneIndex];
            if (controller == null) return;
            final rejection = await _checkPaneOriginRejection(
              paneIndex,
              controller,
            );
            if (rejection != null ||
                _isDisposed ||
                _headlessAutoBatchStopRequested ||
                runSeq != _headlessAutoBatchRunSeq ||
                _headlessAutoBatchGeneratedCount >= resolvedTarget) {
              return;
            }

            _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
              lastStatusMessage: '自動生成 送信中 (周回$roundNumber)...',
            );
            _safeNotifyListeners();
            _headlessRoundActivePanes.add(paneIndex);

            try {
              await installObserverOnPane(
                paneIndex,
                forceConfigUpdate: true,
                resetPostSubmit: true,
              );
              if (_isDisposed ||
                  _headlessAutoBatchStopRequested ||
                  runSeq != _headlessAutoBatchRunSeq ||
                  !identical(_webControllers[paneIndex], controller)) {
                _headlessRoundActivePanes.remove(paneIndex);
                return;
              }
              final asyncResult = await controller
                  .callAsyncJavaScript(functionBody: roundBroadcastBody)
                  .timeout(const Duration(seconds: 30));
              if (_isDisposed || runSeq != _headlessAutoBatchRunSeq) {
                _headlessRoundActivePanes.remove(paneIndex);
                return;
              }

              final parsed = _parseJsReport(asyncResult?.value);
              if (parsed != null && parsed['rateLimited'] == true) {
                roundRateLimited = true;
              }
              if (asyncResult?.error == null &&
                  parsed != null &&
                  parsed['error'] == null &&
                  parsed['submitted'] == true) {
                submittedPanes.add(paneIndex);
                _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
                  lastStatusMessage: '自動生成中 (周回$roundNumber)...',
                );
              } else {
                _headlessRoundActivePanes.remove(paneIndex);
                _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
                  lastStatusMessage: '自動生成 未送信 (周回$roundNumber)',
                );
              }
              _safeNotifyListeners();
            } catch (e) {
              _headlessRoundActivePanes.remove(paneIndex);
              if (!_isDisposed) {
                _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
                  lastStatusMessage: '自動生成 送信失敗: $e',
                );
                _safeNotifyListeners();
              }
            }
          }),
        );

        if (_isDisposed ||
            _headlessAutoBatchStopRequested ||
            runSeq != _headlessAutoBatchRunSeq) {
          break;
        }

        if (submittedPanes.isEmpty) {
          if (_headlessAutoBatchGeneratedCount > countBeforeRound) {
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
            _lastGlobalNotice =
                'レート制限を検知しました。${cooldownMs ~/ 1000}秒待機して再開します（$_headlessAutoBatchGeneratedCount / $resolvedTarget 枚）...';
            _safeNotifyListeners();
            final ok = await _delayHeadlessBatch(cooldownMs, runSeq: runSeq);
            if (!ok) break;
            continue;
          }
          consecutiveNoProgressRounds++;
          if (consecutiveNoProgressRounds >= 3) {
            stopReason = '連続して送信に失敗したため自動生成を停止しました。';
            break;
          }
          final ok = await _delayHeadlessBatch(3000, runSeq: runSeq);
          if (!ok) break;
          continue;
        }

        final roundDeadline = DateTime.now().add(
          Duration(milliseconds: safeRoundTimeoutMs),
        );
        final sawActivity = <int>{};
        final idleSince = <int, DateTime>{};
        final idleChecks = <int, int>{};
        final observerTriggeredInRound = <int>{};
        final lastAutoScanAt = <int, DateTime>{};

        while (!_isDisposed &&
            !_headlessAutoBatchStopRequested &&
            runSeq == _headlessAutoBatchRunSeq &&
            (_headlessAutoBatchGeneratedCount < resolvedTarget ||
                _hasAnyInFlightHeadlessSave) &&
            DateTime.now().isBefore(roundDeadline)) {
          final allCaptured =
              !_hasAnyInFlightHeadlessSave &&
              submittedPanes.every(_headlessRoundCapturedPanes.contains);
          if (allCaptured) break;

          await _waitForHeadlessCaptureOrPoll(
            safePollIntervalMs,
            runSeq: runSeq,
          );

          if (_isDisposed ||
              _headlessAutoBatchStopRequested ||
              runSeq != _headlessAutoBatchRunSeq ||
              (_headlessAutoBatchGeneratedCount >= resolvedTarget &&
                  !_hasAnyInFlightHeadlessSave)) {
            break;
          }

          final pendingPanes = submittedPanes
              .where(
                (p) =>
                    !_headlessRoundCapturedPanes.contains(p) ||
                    _hasInFlightHeadlessSaveForPane(p),
              )
              .toList();
          if (pendingPanes.isEmpty && !_hasAnyInFlightHeadlessSave) break;
          if (pendingPanes.isEmpty) continue;

          final statuses = await Future.wait(
            pendingPanes.map(_inspectPaneGenerationStatus),
          );
          if (_isDisposed ||
              _headlessAutoBatchStopRequested ||
              runSeq != _headlessAutoBatchRunSeq) {
            break;
          }

          var allPendingDone = !_hasAnyInFlightHeadlessSave;
          for (var i = 0; i < pendingPanes.length; i++) {
            final paneIndex = pendingPanes[i];
            if (_headlessRoundCapturedPanes.contains(paneIndex) &&
                !_hasInFlightHeadlessSaveForPane(paneIndex)) {
              continue;
            }
            if (_hasInFlightHeadlessSaveForPane(paneIndex)) {
              sawActivity.add(paneIndex);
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
              _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
                lastStatusMessage: 'レート制限検知',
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
              sawActivity.add(paneIndex);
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
                  await _triggerPaneAutoScanQuietly(
                    paneIndex,
                    installObserver: needInstall,
                  );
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
                _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
                  lastStatusMessage: 'エラー検知: $rawErrorText',
                );
              }
              final requiredErrorIdleMs = min(safePollIntervalMs * 2, 3000);
              if (nextIdle < 2 ||
                  now.difference(firstIdleAt).inMilliseconds <
                      requiredErrorIdleMs) {
                allPendingDone = false;
              }
              continue;
            }

            // Neither generating nor capturing, and no uncaptured output yet.
            // Use wall-clock idle duration so capture wakeups from other panes
            // cannot exhaust idleChecks in milliseconds.
            final now = DateTime.now();
            final firstIdleAt = idleSince.putIfAbsent(paneIndex, () => now);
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
              await _triggerPaneAutoScanQuietly(
                paneIndex,
                installObserver: needInstall,
              );
            }

            final requiredIdleCount = sawActivity.contains(paneIndex) ? 4 : 6;
            final requiredIdleMs = safePollIntervalMs * requiredIdleCount;
            if (nextIdle < requiredIdleCount ||
                now.difference(firstIdleAt).inMilliseconds < requiredIdleMs) {
              allPendingDone = false;
            }
          }

          _lastGlobalNotice =
              'ヘッドレス自動生成 実行中: $_headlessAutoBatchGeneratedCount / $resolvedTarget 枚（周回 $roundNumber）';
          _safeNotifyListeners();

          if (allPendingDone && !_hasAnyInFlightHeadlessSave) {
            break;
          }
        }

        if (_hasAnyInFlightHeadlessSave &&
            !_isDisposed &&
            !_headlessAutoBatchStopRequested &&
            runSeq == _headlessAutoBatchRunSeq) {
          final saveFlushDeadline = DateTime.now().add(
            const Duration(seconds: 15),
          );
          while (!_isDisposed &&
              !_headlessAutoBatchStopRequested &&
              runSeq == _headlessAutoBatchRunSeq &&
              _hasAnyInFlightHeadlessSave &&
              DateTime.now().isBefore(saveFlushDeadline)) {
            await _waitForHeadlessCaptureOrPoll(200, runSeq: runSeq);
          }
        }

        if (_headlessAutoBatchGeneratedCount > countBeforeRound) {
          consecutiveNoProgressRounds = 0;
          consecutiveRateLimitHits = 0;
        } else if (roundRateLimited) {
          consecutiveRateLimitHits++;
          if (consecutiveRateLimitHits >= 3) {
            stopReason = 'レート制限が連続して検知されたため安全停止しました。';
            break;
          }
          final cooldownMs = 15000 * consecutiveRateLimitHits;
          _lastGlobalNotice =
              'レート制限を検知しました。${cooldownMs ~/ 1000}秒待機して再開します（$_headlessAutoBatchGeneratedCount / $resolvedTarget 枚）...';
          _safeNotifyListeners();
          final ok = await _delayHeadlessBatch(cooldownMs, runSeq: runSeq);
          if (!ok) break;
        } else {
          consecutiveNoProgressRounds++;
          if (consecutiveNoProgressRounds >= 3) {
            stopReason = '画像の生成・回収が連続して完了しなかったため自動生成を停止しました。';
            break;
          }
        }
      }
    } catch (e) {
      stopReason = 'エラーが発生しました: $e';
    } finally {
      if (runSeq == _headlessAutoBatchRunSeq) {
        _isHeadlessAutoBatchRunning = false;
        final wasStopped = _headlessAutoBatchStopRequested;
        _headlessAutoBatchStopRequested = false;
        _headlessRoundCapturedPanes.clear();
        _headlessRoundActivePanes.clear();
        _headlessInFlightSaveCounts.clear();
        _wakeHeadlessBatchWaiters();
        if (!_isDisposed) {
          if (!preserveCustomNotice) {
            if (_headlessAutoBatchGeneratedCount >= resolvedTarget) {
              _lastGlobalNotice =
                  'ヘッドレス自動生成が完了しました（$_headlessAutoBatchGeneratedCount / $resolvedTarget 枚をライブラリに保存）。';
            } else if (wasStopped) {
              _lastGlobalNotice =
                  'ヘッドレス自動生成を停止しました（$_headlessAutoBatchGeneratedCount / $resolvedTarget 枚保存済み）。';
            } else if (stopReason != null) {
              _lastGlobalNotice =
                  'ヘッドレス自動生成を終了しました（$_headlessAutoBatchGeneratedCount / $resolvedTarget 枚）: $stopReason';
            }
          }
          // Restore the normal observer config after the batch. This also
          // clears the headless-only requirePostSubmit setting when auto
          // capture is enabled.
          try {
            await Future.wait([
              for (var i = 0; i < 4; i++)
                if (_webControllers[i] != null)
                  installObserverOnPane(i, forceConfigUpdate: true),
            ]);
          } catch (_) {}
          _safeNotifyListeners();
          try {
            await refreshLibrary();
          } catch (_) {}
        }
      }
    }
  }

  Future<void> setImageModelPreset(String modelId) async {
    final preset = GeminiImageModelPreset.findByModelId(modelId);
    if (_isDisposed || preset == null) return;
    if (_isHeadlessAutoBatchRunning) {
      _rejectIfBroadcasting('画像モデルの変更');
      return;
    }
    await mutateSettings(
      (current) => current.copyWith(
        apiModelId: preset.id,
        customApiModelId: '',
        aiStudioImageUrl: AppSettings.aiStudioImageUrlForModel(
          current.aiStudioImageUrl,
          preset.id,
        ),
        imageResolution: preset.normalizeResolution(current.imageResolution),
        thinkingLevel: preset.normalizeThinkingLevel(current.thinkingLevel),
      ),
    );
    if (_isDisposed) return;
    // The image URL is part of the saved settings; _applySettingsUpdate already
    // navigates open WebView panes when that URL changes, so do not reload them
    // a second time here.
    _lastGlobalNotice =
        '画像モデルを ${preset.shortLabel} に切り替えました（全$activePaneCount画面）。';
    _safeNotifyListeners();
  }

  Future<void> setImageResolution(ImageResolution resolution) async {
    if (_isDisposed) return;
    if (_isHeadlessAutoBatchRunning) {
      _rejectIfBroadcasting('解像度の変更');
      return;
    }
    await mutateSettings((current) {
      final preset = GeminiImageModelPreset.findByModelId(
        isWebViewImageMode ? selectedImageModelId : current.effectiveApiModelId,
      );
      return current.copyWith(
        imageResolution:
            preset?.normalizeResolution(resolution) ?? resolution,
      );
    });
    if (_isDisposed || !isWebViewImageMode) return;
    final effective = selectedImageModelPreset.normalizeResolution(
      _settings.imageResolution,
    );
    await applyRunSettingsToWebviews(actionLabel: '解像度 (${effective.label})');
  }

  Future<void> setThinkingLevel(ThinkingLevel level) async {
    if (_isDisposed) return;
    if (_isHeadlessAutoBatchRunning) {
      _rejectIfBroadcasting('思考強度の変更');
      return;
    }
    await mutateSettings((current) {
      final preset = GeminiImageModelPreset.findByModelId(
        isWebViewImageMode ? selectedImageModelId : current.effectiveApiModelId,
      );
      return current.copyWith(
        thinkingLevel: preset?.normalizeThinkingLevel(level) ?? level,
      );
    });
    if (_isDisposed || !isWebViewImageMode) return;
    final effective = selectedImageModelPreset.normalizeThinkingLevel(
      _settings.thinkingLevel,
    );
    await applyRunSettingsToWebviews(actionLabel: '思考強度 (${effective.label})');
  }

  Future<void> setAspectRatio(String aspectRatio) async {
    if (_isDisposed) return;
    if (_isHeadlessAutoBatchRunning) {
      _rejectIfBroadcasting('アスペクト比の変更');
      return;
    }
    final normalized = AppSettings.normalizeAspectRatio(aspectRatio);
    await mutateSettings((current) => current.copyWith(aspectRatio: normalized));
    if (_isDisposed || !isWebViewImageMode) return;
    final label = normalized == 'auto' ? '自動' : normalized;
    await applyRunSettingsToWebviews(actionLabel: 'アスペクト比 ($label)');
  }

  Future<void> onWebPaneLoadCompleted(int paneIndex) async {
    if (_isDisposed || !_isValidPaneIndex(paneIndex)) return;
    if (!isWebViewImageMode ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning) {
      return;
    }
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    final rejection = await _checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed || rejection != null) return;
    final forcedByReload = _pendingRunSettingsSyncOnLoad[paneIndex];
    _pendingRunSettingsSyncOnLoad[paneIndex] = false;
    // Angular の初期描画完了を少し待ってから現在の UI 設定を復元する
    final shouldProceed = await _delayCancellable(700);
    if (!shouldProceed ||
        _isDisposed ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning ||
        !isWebViewImageMode ||
        _paneStates[paneIndex].isWebLoading) {
      return;
    }
    if (!identical(_webControllers[paneIndex], controller)) return;
    final applied = await applyRunSettingsToPane(
      paneIndex,
      silent: !forcedByReload,
    );
    if (!applied &&
        forcedByReload &&
        !_isDisposed &&
        !_isBroadcasting &&
        !_isHeadlessAutoBatchRunning) {
      final retryOk = await _delayCancellable(1200);
      if (!retryOk ||
          _isDisposed ||
          _isBroadcasting ||
          _isHeadlessAutoBatchRunning ||
          !isWebViewImageMode ||
          _paneStates[paneIndex].isWebLoading) {
        return;
      }
      if (!identical(_webControllers[paneIndex], controller)) return;
      await applyRunSettingsToPane(paneIndex, silent: false);
    }
  }

  Map<String, dynamic>? _parseJsReport(dynamic rawValue) {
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

  Future<bool> applyRunSettingsToPane(
    int paneIndex, {
    bool silent = false,
  }) {
    if (_isDisposed ||
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning ||
        !_isValidPaneIndex(paneIndex) ||
        !isWebViewImageMode) {
      return Future<bool>.value(false);
    }
    return _applyRunSettingsToPaneInternalQueued(
      paneIndex,
      silent: silent,
      allowDuringHeadlessAutoBatch: false,
    );
  }

  Future<bool> _applyRunSettingsToPaneInternalQueued(
    int paneIndex, {
    required bool silent,
    required bool allowDuringHeadlessAutoBatch,
  }) {
    if (_isDisposed ||
        _isBroadcasting ||
        (!allowDuringHeadlessAutoBatch && _isHeadlessAutoBatchRunning) ||
        !_isValidPaneIndex(paneIndex) ||
        !isWebViewImageMode) {
      return Future<bool>.value(false);
    }
    final seq = ++_webviewSettingsSyncSeq[paneIndex];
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
        _isBroadcasting ||
        (!allowDuringHeadlessAutoBatch && _isHeadlessAutoBatchRunning) ||
        !_isValidPaneIndex(paneIndex) ||
        !isWebViewImageMode ||
        seq != _webviewSettingsSyncSeq[paneIndex]) {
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
    final rejection = await _checkPaneOriginRejection(paneIndex, controller);
    if (_isDisposed ||
        _isBroadcasting ||
        (!allowDuringHeadlessAutoBatch && _isHeadlessAutoBatchRunning) ||
        !isWebViewImageMode ||
        seq != _webviewSettingsSyncSeq[paneIndex] ||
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

    final preset = selectedImageModelPreset;
    final resolutionValue = preset
        .normalizeResolution(_settings.imageResolution)
        .apiValue;
    final thinkingValue = preset.thinkingApiValue(_settings.thinkingLevel);
    final aspectRatioValue = AppSettings.normalizeAspectRatio(
      _settings.aspectRatio,
    );

    try {
      final functionBody = AiStudioJsBridge.buildApplyRunSettingsFunctionBody(
        selectors: _settings.selectorConfig,
        resolution: resolutionValue,
        thinkingLevel: thinkingValue,
        aspectRatio: aspectRatioValue,
      );
      final asyncResult = await controller
          .callAsyncJavaScript(functionBody: functionBody)
          .timeout(const Duration(seconds: 20));
      if (_isDisposed ||
          _isBroadcasting ||
          (!allowDuringHeadlessAutoBatch && _isHeadlessAutoBatchRunning) ||
          !isWebViewImageMode ||
          seq != _webviewSettingsSyncSeq[paneIndex] ||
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

      final report = _parseJsReport(asyncResult?.value);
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
      if (_isDisposed || seq != _webviewSettingsSyncSeq[paneIndex]) {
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
        _isBroadcasting ||
        _isHeadlessAutoBatchRunning ||
        !isWebViewImageMode) {
      return;
    }
    final count = activePaneCount;
    final readyPanes = <int>[];
    for (var i = 0; i < count; i++) {
      if (_webControllers[i] != null) {
        readyPanes.add(i);
      }
    }
    if (readyPanes.isEmpty) {
      if (!silent && actionLabel != null) {
        _lastGlobalNotice = '$actionLabel を保存しました（WebView 準備完了後に自動反映されます）。';
        _safeNotifyListeners();
      }
      return;
    }

    final batchSeq = ++_webviewSettingsBatchSeq;
    _isSyncingWebviewSettings = true;
    _safeNotifyListeners();

    var successCount = 0;
    try {
      final results = await Future.wait(
        readyPanes.map((paneIndex) => applyRunSettingsToPane(paneIndex, silent: silent)),
      );
      for (final ok in results) {
        if (ok) successCount++;
      }
    } finally {
      if (!_isDisposed && batchSeq == _webviewSettingsBatchSeq) {
        _isSyncingWebviewSettings = false;
        if (!silent && isWebViewImageMode) {
          final prefix = actionLabel != null ? '$actionLabel を' : 'WebView 設定を';
          final unapplied = readyPanes.length - successCount;
          _lastGlobalNotice = unapplied == 0
              ? '$prefix全${readyPanes.length}画面へ反映しました。'
              : '$prefix ${readyPanes.length}画面中 $successCount画面へ反映しました（未反映 $unapplied画面: ページ上の項目名を確認してください）。';
        }
        _safeNotifyListeners();
      }
    }
  }

  Future<void> setBroadcastStagger({
    bool? enabled,
    int? intervalMs,
  }) {
    return mutateSettings(
      (current) => current.copyWith(
        broadcastStaggerEnabled: enabled,
        broadcastStaggerIntervalMs: intervalMs,
      ),
    );
  }

  Future<void> setAdvancedMode(bool enabled) {
    return _enqueueSettingsMutation(() async {
      if (_isDisposed || _settings.advancedMode == enabled) return;
      await _applySettingsUpdate(_settings.copyWith(advancedMode: enabled));
    });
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

  Future<void> _broadcastToWebviews({
    required String prompt,
    required List<int> targets,
    required bool autoSubmit,
  }) async {
    final refsSnapshot = List<ReferenceImageItem>.of(_referenceImages);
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
      _lastGlobalNotice = '参照画像の読み込みに失敗しました: $e';
      _safeNotifyListeners();
      return;
    }

    final activeTargets = <int>[];
    var hasAnyInitializedController = false;
    for (final paneIndex in targets) {
      if (_isDisposed) return;
      final controller = _webControllers[paneIndex];
      if (controller == null) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: 'WebView 未初期化',
        );
        continue;
      }
      hasAnyInitializedController = true;
      final rejection = await _checkPaneOriginRejection(paneIndex, controller);
      if (_isDisposed) return;
      if (rejection != null) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: rejection,
        );
        continue;
      }
      activeTargets.add(paneIndex);
    }

    if (hasAnyInitializedController && activeTargets.isEmpty) {
      _lastGlobalNotice =
          'WebView ${targets.length} 画面中 0 画面へ送信しました（送信可能な AI Studio 画面がありません）。';
      _safeNotifyListeners();
      return;
    }

    // Defer creating the library session until an image is actually captured,
    // so text-only prompts or failed runs do not pollute the image library.
    _webviewSessionEpoch++;
    _activeWebviewSessionId = null;
    _pendingWebviewSession = _PendingWebviewSession(
      prompt: prompt,
      referenceImagePaths: refsSnapshot.map((e) => e.filePath).toList(),
      aspectRatio: _settings.aspectRatio,
    );

    if (activeTargets.isEmpty) {
      _lastGlobalNotice = 'WebView ${targets.length} 画面中 0 画面へ一斉送信しました。';
      await _refreshLibraryAfterOperation();
      return;
    }

    final userStaggerDelays = autoSubmit
        ? computeBroadcastDelays(
            targets: activeTargets,
            staggerEnabled: _settings.broadcastStaggerEnabled,
            intervalMs: _settings.broadcastStaggerIntervalMs,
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

    // The broadcast body is pane-independent and can be large (reference images
    // are embedded as base64). Build it once instead of re-encoding it per pane.
    final broadcastFunctionBody = AiStudioJsBridge.buildBroadcastFunctionBody(
      prompt: prompt,
      referenceFiles: refPayloads,
      selectors: _settings.selectorConfig,
      autoSubmit: autoSubmit,
      extraSubmitDelayMs: 0,
    );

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
        final rejection = await _checkPaneOriginRejection(
          paneIndex,
          controller,
        );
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
          final asyncResult = await controller
              .callAsyncJavaScript(functionBody: broadcastFunctionBody)
              .timeout(const Duration(seconds: 30));
          if (_isDisposed) return;
          if (asyncResult?.error != null) {
            _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
              lastStatusMessage: '注入エラー: ${asyncResult!.error}',
            );
            _safeNotifyListeners();
            return;
          }

          final parsed = _parseJsReport(asyncResult?.value);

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
      _lastGlobalNotice =
          'WebView ${targets.length} 画面中 $successCount 画面へ送信しました（未送信: $unsubmittedCount 画面）。$rateLimitNote';
    } else if (!autoSubmit) {
      _lastGlobalNotice =
          'WebView ${targets.length} 画面中 $successCount 画面へプロンプトを注入しました。$rateLimitNote';
    } else {
      _lastGlobalNotice =
          'WebView ${targets.length} 画面中 $successCount 画面へ一斉送信しました。$rateLimitNote';
    }
    await _refreshLibraryAfterOperation();
  }

  Future<void> _broadcastToGeminiApi({
    required String prompt,
    required List<int> targets,
  }) async {
    final apiKey = _settings.geminiApiKey;
    final modelId = _settings.effectiveApiModelId;
    String? preflightError;
    if (apiKey.trim().isEmpty) {
      preflightError = 'Gemini API キーが未設定です。設定画面から入力してください。';
    } else if (!AppSettings.isValidApiKey(apiKey)) {
      preflightError = 'Gemini API キーに無効な制御文字が含まれているか、長すぎます。';
    } else if (!AppSettings.isValidModelId(modelId)) {
      preflightError = 'モデル ID に無効な文字が含まれています。';
    } else if (_referenceImages.length > GeminiApiService.maxReferenceImageCount) {
      preflightError =
          '参照画像は最大${GeminiApiService.maxReferenceImageCount}枚までです。';
    }
    if (preflightError != null) {
      for (final paneIndex in targets) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          isApiGenerating: false,
          apiError: preflightError,
          lastStatusMessage: 'エラー',
        );
      }
      _lastGlobalNotice = preflightError;
      _safeNotifyListeners();
      return;
    }

    final refsSnapshot = List<ReferenceImageItem>.of(_referenceImages);
    final referencePaths = refsSnapshot.map((e) => e.filePath).toList();
    final aspectRatio = _settings.aspectRatio;
    final imageSize = _settings.effectiveImageSizeApiValue;
    final thinkingLevel = _settings.effectiveThinkingLevelApiValue;
    final staggerIntervalMs =
        (targets.length > 1 && _settings.broadcastStaggerEnabled)
        ? _settings.broadcastStaggerIntervalMs.clamp(0, 60000)
        : 0;
    final staggerDelays = computeBroadcastDelays(
      targets: targets,
      staggerEnabled: targets.length > 1 && _settings.broadcastStaggerEnabled,
      intervalMs: staggerIntervalMs,
    );

    final paneTokens = <int, int>{};
    for (final paneIndex in targets) {
      final delayMs = staggerDelays[paneIndex] ?? 0;
      paneTokens[paneIndex] = ++_apiGenerationSeq[paneIndex];
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        isApiGenerating: true,
        clearApiError: true,
        lastStatusMessage: delayMs > 0
            ? '待機中 (${(delayMs / 1000).toStringAsFixed(1)}s後)...'
            : '生成中...',
      );
    }
    _safeNotifyListeners();

    GenerationSession? createdSession;
    Future<GenerationSession>? creatingSession;

    Future<GenerationSession> ensureApiSession() {
      if (createdSession != null) return Future.value(createdSession);
      final existing = creatingSession;
      if (existing != null) return existing;
      late final Future<GenerationSession> future;
      future = () async {
        try {
          final session = await _libraryRepository.createSession(
            prompt: prompt,
            referenceImagePaths: referencePaths,
            sourceMode: WorkspaceMode.api,
            modelId: modelId,
            aspectRatio: aspectRatio,
          );
          createdSession = session;
          _cacheSession(session);
          return session;
        } catch (_) {
          if (identical(creatingSession, future)) {
            creatingSession = null;
          }
          rethrow;
        }
      }();
      creatingSession = future;
      return future;
    }

    var successCount = 0;
    try {
      try {
        await ReferenceImageItem.validateMetadataList(
          refsSnapshot,
          maxSingleBytes: GeminiApiService.maxSingleReferenceBytes,
          maxTotalBytes: GeminiApiService.maxTotalReferenceBytes,
          singleLimitLabel: 'サイズ上限 (14MB)',
          totalLimitLabel: '上限 (14MB)',
          isCancelled: () => _isDisposed,
        );
      } on FormatException catch (e) {
        if (_isDisposed) return;
        final msg = e.message;
        for (final paneIndex in targets) {
          if (paneTokens[paneIndex] == _apiGenerationSeq[paneIndex]) {
            _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
              isApiGenerating: false,
              apiError: msg,
              lastStatusMessage: 'エラー',
            );
          }
        }
        _lastGlobalNotice = msg;
        _safeNotifyListeners();
        return;
      }
      if (_isDisposed) return;

      await _geminiApiService.generateParallel(
        paneIndices: targets,
        apiKey: apiKey,
        modelId: modelId,
        prompt: prompt,
        referenceImages: refsSnapshot,
        aspectRatio: aspectRatio,
        imageSize: imageSize,
        thinkingLevel: thinkingLevel,
        staggerIntervalMs: staggerIntervalMs,
        onPaneStarted: (paneIndex) {
          if (_isDisposed ||
              paneTokens[paneIndex] != _apiGenerationSeq[paneIndex]) {
            return;
          }
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: '生成中...',
          );
          _safeNotifyListeners();
        },
        onPaneStatusUpdate: (paneIndex, status) {
          if (_isDisposed ||
              paneTokens[paneIndex] != _apiGenerationSeq[paneIndex]) {
            return;
          }
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: status,
          );
          _safeNotifyListeners();
        },
        onPaneCompleted: (result) async {
          if (_isDisposed ||
              paneTokens[result.paneIndex] !=
                  _apiGenerationSeq[result.paneIndex]) {
            return;
          }
          if (result.isSuccess && result.imageBytes != null) {
            try {
              final session = await ensureApiSession();
              if (_isDisposed) return;
              if (_deletedSessionIds.contains(session.id)) {
                if (paneTokens[result.paneIndex] ==
                    _apiGenerationSeq[result.paneIndex]) {
                  _paneStates[result.paneIndex] = _paneStates[result.paneIndex]
                      .copyWith(
                        isApiGenerating: false,
                        clearApiError: true,
                        lastStatusMessage: 'セッション削除済み',
                      );
                  _safeNotifyListeners();
                }
                return;
              }
              final record = await _libraryRepository.saveImageBytes(
                sessionId: session.id,
                paneIndex: result.paneIndex,
                bytes: result.imageBytes!,
                mimeType: result.mimeType,
                sourceMode: WorkspaceMode.api,
                modelId: modelId,
                durationMs: result.durationMs,
                captionText: result.captionText,
              );
              _libraryMutationSeq++;
              if (_isDisposed ||
                  paneTokens[result.paneIndex] !=
                      _apiGenerationSeq[result.paneIndex]) {
                return;
              }
              if (_deletedSessionIds.contains(session.id)) {
                _paneStates[result.paneIndex] = _paneStates[result.paneIndex]
                    .copyWith(
                      isApiGenerating: false,
                      clearApiError: true,
                      lastStatusMessage: 'セッション削除済み',
                    );
                _safeNotifyListeners();
                return;
              }
              successCount++;
              _paneStates[result.paneIndex] = _paneStates[result.paneIndex]
                  .copyWith(
                    isApiGenerating: false,
                    latestRecord: record,
                    clearApiError: true,
                    lastStatusMessage:
                        '完了 (${(result.durationMs / 1000).toStringAsFixed(1)}s)',
                  );
              _updateCachedSessionWithImage(session.id, record);
              final updatedSession = findSessionById(session.id);
              if (updatedSession != null && updatedSession.images.isNotEmpty) {
                _latestSession = updatedSession;
              }
              _safeNotifyListeners();
            } catch (e) {
              if (_isDisposed ||
                  paneTokens[result.paneIndex] !=
                      _apiGenerationSeq[result.paneIndex]) {
                return;
              }
              _paneStates[result.paneIndex] = _paneStates[result.paneIndex]
                  .copyWith(
                    isApiGenerating: false,
                    apiError: '画像保存に失敗しました: $e',
                    lastStatusMessage: '保存エラー',
                  );
              _safeNotifyListeners();
            }
          } else {
            _paneStates[result.paneIndex] = _paneStates[result.paneIndex]
                .copyWith(
                  isApiGenerating: false,
                  apiError: result.errorMessage ?? '不明なエラー',
                  lastStatusMessage: 'エラー',
                );
            _safeNotifyListeners();
          }
        },
      );
    } finally {
      for (final paneIndex in targets) {
        if (paneTokens[paneIndex] == _apiGenerationSeq[paneIndex] &&
            _paneStates[paneIndex].isApiGenerating) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            isApiGenerating: false,
            apiError: '生成処理が中断されました。',
            lastStatusMessage: 'エラー',
          );
        }
      }
    }

    if (_isDisposed) return;
    _lastGlobalNotice =
        'Gemini API: ${targets.length} 枚中 $successCount 枚の画像を生成・保存しました。';
    await _refreshLibraryAfterOperation();
  }

  Future<void> regenerateSingleApiPane({
    required int paneIndex,
    required String prompt,
  }) async {
    if (_isDisposed) return;
    if (_mode != WorkspaceMode.api) return;
    if (_isBroadcasting) return;
    if (!_isValidPaneIndex(paneIndex)) return;
    if (_paneStates[paneIndex].isApiGenerating ||
        _pendingSingleRegeneratePanes.contains(paneIndex)) {
      return;
    }

    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty && _referenceImages.isEmpty) {
      _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
      _safeNotifyListeners();
      return;
    }

    _pendingSingleRegeneratePanes.add(paneIndex);
    _safeNotifyListeners();
    try {
      final pendingSettings = _settingsMutationQueue;
      if (pendingSettings != null) {
        try {
          await pendingSettings;
        } catch (_) {}
      }
      if (_isDisposed ||
          _mode != WorkspaceMode.api ||
          _isBroadcasting ||
          _paneStates[paneIndex].isApiGenerating) {
        return;
      }
      await _broadcastToGeminiApi(prompt: trimmedPrompt, targets: [paneIndex]);
    } catch (e) {
      if (!_isDisposed) {
        _lastGlobalNotice = '再生成中にエラーが発生しました: $e';
        _safeNotifyListeners();
      }
    } finally {
      _pendingSingleRegeneratePanes.remove(paneIndex);
      _safeNotifyListeners();
    }
  }

  Future<(bool ok, String message)> testApiConnection({
    required String apiKey,
    required String modelId,
  }) {
    return _geminiApiService.testConnection(apiKey: apiKey, modelId: modelId);
  }

  Future<void> refreshLibrary() async {
    if (_isDisposed) return;
    _refreshQueued = true;
    while (!_isDisposed) {
      final inFlight = _inFlightRefresh;
      if (inFlight != null) {
        try {
          await inFlight;
        } catch (_) {}
        if (identical(_inFlightRefresh, inFlight)) {
          _inFlightRefresh = null;
        }
        continue;
      }
      if (!_refreshQueued) return;
      _refreshQueued = false;

      final future = _runSingleRefresh();
      _inFlightRefresh = future;
      try {
        await future;
      } finally {
        if (identical(_inFlightRefresh, future)) {
          _inFlightRefresh = null;
        }
      }
    }
  }

  /// Refreshes the library after a send/generation operation without turning a
  /// successful (and already reported) operation into a failure notice. A
  /// transient DB/read error only means the in-memory library is stale; the
  /// next explicit or automatic refresh will retry.
  Future<void> _refreshLibraryAfterOperation() async {
    try {
      await refreshLibrary();
    } catch (e) {
      if (_isDisposed) return;
      final notice = _lastGlobalNotice;
      _lastGlobalNotice = notice == null
          ? 'ライブラリの更新に失敗しました: $e'
          : '$notice（ライブラリの更新に失敗しました: $e）';
      _safeNotifyListeners();
    }
  }

  Future<void> _runSingleRefresh() async {
    final seq = ++_libraryRefreshSeq;
    final mutationSeq = _libraryMutationSeq;
    final filterSeq = _libraryFilterSeq;
    final results = await Future.wait<Object?>([
      _libraryRepository.listSessions(
        searchQuery: _librarySearchQuery,
        modeFilter: _libraryModeFilter,
        statusFilter: _libraryStatusFilter,
        favoritesOnly: _libraryFavoritesOnly,
        onlyWithImages: true,
      ),
      _libraryRepository.getLatestSession(onlyWithImages: true),
    ]);
    if (seq != _libraryRefreshSeq || _isDisposed) return;
    if (mutationSeq != _libraryMutationSeq || filterSeq != _libraryFilterSeq) {
      _refreshQueued = true;
      return;
    }

    final filteredSessions = results[0]! as List<GenerationSession>;
    final latest = results[1] as GenerationSession?;

    _sessions = filteredSessions;
    _latestSession = latest;
    for (final s in filteredSessions) {
      _deletedSessionIds.remove(s.id);
      _cacheSession(s);
    }
    if (latest != null) {
      _deletedSessionIds.remove(latest.id);
      _cacheSession(latest);
    }
    _safeNotifyListeners();
  }

  Future<void> setLibraryFilters({
    String? searchQuery,
    WorkspaceMode? modeFilter,
    bool clearModeFilter = false,
    ReviewStatus? statusFilter,
    bool clearStatusFilter = false,
    bool? favoritesOnly,
  }) async {
    _libraryFilterSeq++;
    if (searchQuery != null) _librarySearchQuery = searchQuery;
    if (clearModeFilter) {
      _libraryModeFilter = null;
    } else if (modeFilter != null) {
      _libraryModeFilter = modeFilter;
    }
    if (clearStatusFilter) {
      _libraryStatusFilter = null;
    } else if (statusFilter != null) {
      _libraryStatusFilter = statusFilter;
    }
    if (favoritesOnly != null) _libraryFavoritesOnly = favoritesOnly;
    _safeNotifyListeners();
    await refreshLibrary();
  }

  Future<void> updateImageReview({
    required String imageId,
    ReviewStatus? status,
    bool? isFavorite,
    String? note,
  }) async {
    if (_isDisposed) return;
    await _libraryRepository.updateImageReview(
      imageId: imageId,
      status: status,
      isFavorite: isFavorite,
      note: note,
    );
    _libraryMutationSeq++;
    if (_isDisposed) return;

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
      }
    }

    final candidateSessions = <String, GenerationSession>{
      for (final s in _sessions) s.id: s,
      if (_latestSession != null) _latestSession!.id: _latestSession!,
      ..._sessionsById,
    };
    for (final session in candidateSessions.values) {
      final idx = session.images.indexWhere((img) => img.id == imageId);
      if (idx >= 0) {
        final updatedImages = List<GeneratedImageRecord>.of(session.images);
        updatedImages[idx] = updatedImages[idx].copyWith(
          status: status,
          isFavorite: isFavorite,
          note: note,
        );
        _replaceSessionInMemoryLists(session.copyWith(images: updatedImages));
      }
    }

    _safeNotifyListeners();
    await refreshLibrary();
  }

  Future<void> deleteSession(String sessionId) async {
    if (_isDisposed) return;
    _libraryMutationSeq++;
    try {
      await _libraryRepository.deleteSession(sessionId);
    } finally {
      _libraryMutationSeq++;
      if (!_isDisposed) {
        _deletedSessionIds.add(sessionId);
        while (_deletedSessionIds.length > 500) {
          _deletedSessionIds.remove(_deletedSessionIds.first);
        }
        if (_activeWebviewSessionId == sessionId) {
          _activeWebviewSessionId = null;
        }
        _sessionsById.remove(sessionId);
        _sessions = _sessions.where((s) => s.id != sessionId).toList();
        if (_latestSession?.id == sessionId) {
          _latestSession = null;
        }
        for (var i = 0; i < _paneStates.length; i++) {
          if (_paneStates[i].latestRecord?.sessionId == sessionId) {
            _paneStates[i] = _paneStates[i].copyWith(clearLatestRecord: true);
          }
        }
        _safeNotifyListeners();
        try {
          await refreshLibrary();
        } catch (_) {}
      }
    }
  }

  Future<int> exportSession({
    required GenerationSession session,
    required String targetDirectoryPath,
    required bool pickedOnly,
    bool includeMetadataJson = true,
  }) {
    return _libraryRepository.exportSessionImages(
      session: session,
      targetDirectoryPath: targetDirectoryPath,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
    );
  }

  Future<int> exportSessionToSaf({
    required GenerationSession session,
    required Uri treeUri,
    required bool pickedOnly,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) {
    return _libraryRepository.exportSessionImagesToSaf(
      session: session,
      treeUri: treeUri,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
      safWriter: safWriter,
    );
  }
}
