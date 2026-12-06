import 'dart:convert';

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
      lastStatusMessage: lastStatusMessage ?? this.lastStatusMessage,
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
  }) : _settingsService = settingsService,
       _libraryRepository = libraryRepository,
       _geminiApiService = geminiApiService,
       _profileManager = profileManager ?? WebViewProfileManager();

  final SettingsService _settingsService;
  final LibraryRepository _libraryRepository;
  final GeminiApiService _geminiApiService;
  final WebViewProfileManager _profileManager;

  AppSettings _settings = const AppSettings();
  AppSettings get settings => _settings;

  WorkspaceMode _mode = WorkspaceMode.webview;
  WorkspaceMode get mode => _mode;

  PaneLayout _layout = PaneLayout.quad;
  PaneLayout get layout => _layout;

  int _focusedPaneIndex = 0;
  int get focusedPaneIndex => _focusedPaneIndex;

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
    if (url == null || url.isEmpty) return false;
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    return uri.host == 'accounts.google.com' ||
        uri.host.endsWith('.accounts.google.com');
  }

  static bool isAiStudioUrl(String? url) {
    if (url == null || url.isEmpty) return false;
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    return uri.host == 'aistudio.google.com';
  }

  bool isAllowedAiStudioOrigin(String? url) {
    if (url == null || url.trim().isEmpty) return false;
    if (isGoogleLoginUrl(url)) return false;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') return false;
    if (uri.host.toLowerCase() == 'aistudio.google.com') return true;
    final configured = Uri.tryParse(_settings.aiStudioUrl);
    return configured != null &&
        configured.host.isNotEmpty &&
        uri.host.toLowerCase() == configured.host.toLowerCase();
  }

  bool _isBroadcasting = false;
  bool get isBroadcasting => _isBroadcasting;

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

  static const int _maxCachedSessions = 200;
  static const int _maxCapturedImageBytes = 50 * 1024 * 1024;
  final Map<String, GenerationSession> _sessionsById = {};
  int _libraryRefreshSeq = 0;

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
    _isDisposed = true;
    _webControllers.fillRange(0, _webControllers.length, null);
    _sessionsById.clear();
    _geminiApiService.dispose();
    super.dispose();
  }

  bool _isValidPaneIndex(int paneIndex) => paneIndex >= 0 && paneIndex < 4;

  void _cacheSession(GenerationSession session) {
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
    for (final s in _sessions) {
      if (s.id == sessionId) return s;
    }
    return _sessionsById[sessionId];
  }

  Future<GenerationSession?> loadSessionById(String sessionId) async {
    final session = await _libraryRepository.getSessionById(sessionId);
    if (session != null) {
      _cacheSession(session);
    } else {
      _sessionsById.remove(sessionId);
    }
    _safeNotifyListeners();
    return session;
  }

  Future<void> initialize() async {
    _settings = await _settingsService.load();
    if (_settings.webViewAccountMode == WebViewAccountMode.dual) {
      if (!_profileManager.supportsMultiAccount) {
        _settings = _settings.copyWith(
          webViewAccountMode: WebViewAccountMode.single,
        );
      } else {
        final env1 = await _profileManager.ensureEnvironment(1);
        if (env1 == null) {
          _settings = _settings.copyWith(
            webViewAccountMode: WebViewAccountMode.single,
          );
          _lastGlobalNotice =
              'アカウント2用の WebView2 プロファイル初期化に失敗したため、1アカウント共有モードで起動しました。';
        }
      }
    }
    _mode = _settings.defaultMode;
    _layout = _settings.defaultLayout;
    await refreshLibrary();
    _isInitialized = true;
    _safeNotifyListeners();
  }

  Future<void> updateSettings(AppSettings updated) async {
    final baseNormalized = updated.copyWith(
      aiStudioUrl: AppSettings.normalizeAiStudioUrl(updated.aiStudioUrl),
      paneAccountAssignments: AppSettings.normalizePaneAccountAssignments(
        updated.paneAccountAssignments,
      ),
    );
    var normalized =
        (baseNormalized.webViewAccountMode == WebViewAccountMode.dual &&
            !_profileManager.supportsMultiAccount)
        ? baseNormalized.copyWith(webViewAccountMode: WebViewAccountMode.single)
        : baseNormalized;

    if (normalized.webViewAccountMode == WebViewAccountMode.dual) {
      final env1 = await _profileManager.ensureEnvironment(1);
      if (env1 == null) {
        normalized = normalized.copyWith(
          webViewAccountMode: WebViewAccountMode.single,
        );
        _lastGlobalNotice =
            'アカウント2用の WebView2 プロファイル初期化に失敗したため、1アカウント共有モードに切り替えました。';
      }
    }

    final previous = _settings;
    _settings = normalized;
    final uaChanged = previous.effectiveUserAgent != normalized.effectiveUserAgent;
    final observerConfigChanged =
        previous.autoCaptureWebviewImages !=
            normalized.autoCaptureWebviewImages ||
        previous.selectorConfig.toPrettyJson() !=
            normalized.selectorConfig.toPrettyJson();

    if (uaChanged) {
      _resetAllWebPanes();
    } else {
      _resetChangedAccountPanes(previous, normalized);
    }
    await _settingsService.save(normalized);
    _safeNotifyListeners();

    if (!uaChanged && observerConfigChanged) {
      for (var i = 0; i < 4; i++) {
        if (_webControllers[i] != null) {
          await installObserverOnPane(i, forceConfigUpdate: true);
        }
      }
    }
  }

  void _resetAllWebPanes() {
    for (var i = 0; i < 4; i++) {
      _webControllers[i] = null;
      _paneWasOnLoginPage[i] = false;
      _paneStates[i] = PaneRuntimeState(index: i);
    }
  }

  void _resetChangedAccountPanes(AppSettings previous, AppSettings next) {
    for (var i = 0; i < 4; i++) {
      if (previous.accountIndexForPane(i) != next.accountIndexForPane(i)) {
        _webControllers[i] = null;
        _paneWasOnLoginPage[i] = false;
        _paneStates[i] = PaneRuntimeState(index: i);
      }
    }
  }

  Future<void> setWebViewAccountMode(WebViewAccountMode accountMode) async {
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
      if (env1 == null) {
        _lastGlobalNotice = 'アカウント2用の WebView2 プロファイル初期化に失敗しました。';
        _safeNotifyListeners();
        return;
      }
    }

    final previous = _settings;
    final updated = _settings.copyWith(webViewAccountMode: accountMode);
    _settings = updated;
    _resetChangedAccountPanes(previous, updated);
    await _settingsService.save(updated);
    _lastGlobalNotice = accountMode == WebViewAccountMode.dual
        ? '2アカウント同時ログインモードに切り替えました。各画面のバッジからアカウント1/2を切り替えられます。'
        : '1アカウント共有モードに切り替えました。全画面で同じアカウントを使用します。';
    _safeNotifyListeners();
  }

  Future<void> togglePaneAccount(int paneIndex) async {
    if (_settings.webViewAccountMode != WebViewAccountMode.dual) return;
    if (!_isValidPaneIndex(paneIndex)) return;
    final nextAssignments = AppSettings.normalizePaneAccountAssignments(
      _settings.paneAccountAssignments,
    ).toList();
    final nextAccount = nextAssignments[paneIndex] == 0 ? 1 : 0;
    if (nextAccount == 1) {
      final env1 = await _profileManager.ensureEnvironment(1);
      if (env1 == null) {
        _lastGlobalNotice = 'アカウント2用の WebView2 プロファイル初期化に失敗しました。';
        _safeNotifyListeners();
        return;
      }
    }
    nextAssignments[paneIndex] = nextAccount;
    final previous = _settings;
    final updated = _settings.copyWith(paneAccountAssignments: nextAssignments);
    _settings = updated;
    _resetChangedAccountPanes(previous, updated);
    await _settingsService.save(updated);
    _safeNotifyListeners();
  }

  Future<void> setPaneAccountAssignments(List<int> assignments) async {
    if (assignments.length != 4) return;
    final normalized = AppSettings.normalizePaneAccountAssignments(assignments);
    var nextMode = _settings.webViewAccountMode;
    if (nextMode == WebViewAccountMode.dual &&
        normalized.contains(1) &&
        _profileManager.supportsMultiAccount) {
      final env1 = await _profileManager.ensureEnvironment(1);
      if (env1 == null) {
        nextMode = WebViewAccountMode.single;
        _lastGlobalNotice =
            'アカウント2用の WebView2 プロファイル初期化に失敗したため、1アカウント共有モードに切り替えました。';
      }
    }
    final previous = _settings;
    final updated = _settings.copyWith(
      webViewAccountMode: nextMode,
      paneAccountAssignments: normalized,
    );
    _settings = updated;
    _resetChangedAccountPanes(previous, updated);
    await _settingsService.save(updated);
    _safeNotifyListeners();
  }

  void setMode(WorkspaceMode mode) {
    if (_mode == mode) return;
    _mode = mode;
    _safeNotifyListeners();
  }

  void setLayout(PaneLayout layout) {
    if (_layout == layout) return;
    _layout = layout;
    if (_focusedPaneIndex >= layout.count) {
      _focusedPaneIndex = 0;
    }
    _safeNotifyListeners();
  }

  void setFocusedPaneIndex(int index) {
    if (index < 0 || index >= _layout.count) return;
    _focusedPaneIndex = index;
    _safeNotifyListeners();
  }

  void toggleForceGridOnCompact() {
    _forceGridOnCompact = !_forceGridOnCompact;
    _safeNotifyListeners();
  }

  void toggleTargetPane(int index) {
    if (index < 0 || index >= 4) return;
    _targetPanes[index] = !_targetPanes[index];
    _safeNotifyListeners();
  }

  void addReferenceImages(List<ReferenceImageItem> items) {
    final existingPaths = _referenceImages.map((e) => e.filePath).toSet();
    for (final item in items) {
      if (_referenceImages.length >= 14) break;
      if (!existingPaths.contains(item.filePath)) {
        _referenceImages.add(item);
        existingPaths.add(item.filePath);
      }
    }
    _safeNotifyListeners();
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
    }
  }

  void updateWebPaneLoading(int paneIndex, bool loading, {String? url}) {
    if (!_isValidPaneIndex(paneIndex)) return;
    final effectiveUrl = url ?? _paneStates[paneIndex].currentUrl;
    if (url != null && isGoogleLoginUrl(url)) {
      _paneWasOnLoginPage[paneIndex] = true;
    }

    _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
      isWebLoading: loading,
      currentUrl: effectiveUrl,
    );
    _safeNotifyListeners();

    if (!loading &&
        isAiStudioUrl(effectiveUrl) &&
        _paneWasOnLoginPage[paneIndex]) {
      _paneWasOnLoginPage[paneIndex] = false;
      _syncSiblingLoginPanes(sourcePaneIndex: paneIndex);
    }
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
    final accountIndex = accountIndexForPane(sourcePaneIndex);
    final aiStudioUri = WebUri(_settings.aiStudioUrl);
    var synced = 0;

    for (var i = 0; i < _layout.count; i++) {
      if (i == sourcePaneIndex) continue;
      if (accountIndexForPane(i) != accountIndex) continue;
      if (!isGoogleLoginUrl(_paneStates[i].currentUrl)) continue;
      final controller = _webControllers[i];
      if (controller == null) continue;
      try {
        await controller.loadUrl(urlRequest: URLRequest(url: aiStudioUri));
        synced++;
      } catch (_) {}
    }

    if (synced > 0) {
      _lastGlobalNotice =
          '${_settings.accountLabel(accountIndex)} のログイン完了を検知し、同じアカウントの他 $synced 画面を AI Studio へ更新しました。';
      _safeNotifyListeners();
    }
  }

  List<int> visiblePanesForAccount(int accountIndex) {
    final result = <int>[];
    for (var i = 0; i < _layout.count; i++) {
      if (accountIndexForPane(i) == accountIndex) {
        result.add(i);
      }
    }
    return result;
  }

  Future<void> openAccountLogin(int accountIndex) async {
    final targetPanes = visiblePanesForAccount(accountIndex);
    if (targetPanes.isEmpty) {
      _lastGlobalNotice =
          '現在のレイアウト内に ${_settings.accountLabel(accountIndex)} が割り当てられた画面がありません。';
      _safeNotifyListeners();
      return;
    }
    final loginUrl =
        'https://accounts.google.com/AccountChooser?continue=${Uri.encodeComponent(_settings.aiStudioUrl)}';
    await openUrlInPane(targetPanes.first, loginUrl);
    _lastGlobalNotice =
        '画面${targetPanes.first + 1} で ${_settings.accountLabel(accountIndex)} のログイン画面を開きました。ログイン完了後、同じアカウントの他画面も自動更新されます。';
    _safeNotifyListeners();
  }

  Future<void> reloadAccountPanes(int accountIndex) async {
    final targetPanes = visiblePanesForAccount(accountIndex);
    final aiStudioUri = WebUri(_settings.aiStudioUrl);
    for (final paneIndex in targetPanes) {
      try {
        await _webControllers[paneIndex]?.loadUrl(
          urlRequest: URLRequest(url: aiStudioUri),
        );
      } catch (_) {}
    }
    if (targetPanes.isNotEmpty) {
      _lastGlobalNotice =
          '${_settings.accountLabel(accountIndex)} の ${targetPanes.length} 画面を AI Studio へ更新しました。';
      _safeNotifyListeners();
    }
  }

  Future<bool> logoutAccount(int accountIndex) async {
    final cleared = await _profileManager.clearAccountCookies(accountIndex);
    final targetPanes = visiblePanesForAccount(accountIndex);
    final aiStudioUri = WebUri(_settings.aiStudioUrl);
    if (cleared) {
      for (final paneIndex in targetPanes) {
        _paneWasOnLoginPage[paneIndex] = false;
        try {
          await _webControllers[paneIndex]?.loadUrl(
            urlRequest: URLRequest(url: aiStudioUri),
          );
        } catch (_) {}
      }
      _lastGlobalNotice =
          '${_settings.accountLabel(accountIndex)} からログアウトしました。';
    } else {
      _lastGlobalNotice =
          '${_settings.accountLabel(accountIndex)} の Cookie 削除に失敗しました。';
    }
    _safeNotifyListeners();
    return cleared;
  }

  Future<void> reloadPane(int paneIndex) async {
    if (!_isValidPaneIndex(paneIndex)) return;
    try {
      await _webControllers[paneIndex]?.reload();
    } catch (_) {}
  }

  Future<void> openUrlInPane(int paneIndex, String url) async {
    if (!_isValidPaneIndex(paneIndex)) return;
    try {
      await _webControllers[paneIndex]?.loadUrl(
        urlRequest: URLRequest(url: WebUri(url)),
      );
    } catch (_) {}
  }

  Future<void> openAllPanesToAiStudio() async {
    final url = WebUri(_settings.aiStudioUrl);
    for (var i = 0; i < _layout.count; i++) {
      try {
        await _webControllers[i]?.loadUrl(urlRequest: URLRequest(url: url));
      } catch (_) {}
    }
  }

  Future<void> installObserverOnPane(
    int paneIndex, {
    bool forceConfigUpdate = false,
  }) async {
    if (!forceConfigUpdate && !_settings.autoCaptureWebviewImages) return;
    if (!_isValidPaneIndex(paneIndex)) return;
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    final currentUrl = _paneStates[paneIndex].currentUrl;
    if (currentUrl.isNotEmpty &&
        (isGoogleLoginUrl(currentUrl) ||
            !isAllowedAiStudioOrigin(currentUrl))) {
      return;
    }
    final script = AiStudioJsBridge.buildImageObserverScript(
      paneIndex: paneIndex,
      selectors: _settings.selectorConfig,
      autoCaptureEnabled: _settings.autoCaptureWebviewImages,
    );
    try {
      await controller.evaluateJavascript(source: script);
    } catch (_) {}
  }

  Future<bool> manualCaptureFromPane(int paneIndex) async {
    if (!_isValidPaneIndex(paneIndex)) return false;
    final controller = _webControllers[paneIndex];
    if (controller == null) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: 'WebView 未初期化',
      );
      _safeNotifyListeners();
      return false;
    }
    final currentUrl = _paneStates[paneIndex].currentUrl;
    if (currentUrl.isNotEmpty &&
        (isGoogleLoginUrl(currentUrl) ||
            !isAllowedAiStudioOrigin(currentUrl))) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: 'AI Studio 以外のページでは画像回収できません',
      );
      _safeNotifyListeners();
      return false;
    }
    try {
      final script = AiStudioJsBridge.buildImageObserverScript(
        paneIndex: paneIndex,
        selectors: _settings.selectorConfig,
        autoCaptureEnabled: _settings.autoCaptureWebviewImages,
      );
      await controller.evaluateJavascript(source: script);
      await controller.evaluateJavascript(
        source:
            'window.__aiStudioMultiManualScan && window.__aiStudioMultiManualScan();',
      );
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
    var triggered = 0;
    for (var i = 0; i < _layout.count; i++) {
      final controller = _webControllers[i];
      if (controller == null) continue;
      final currentUrl = _paneStates[i].currentUrl;
      if (currentUrl.isNotEmpty &&
          (isGoogleLoginUrl(currentUrl) ||
              !isAllowedAiStudioOrigin(currentUrl))) {
        continue;
      }
      try {
        final script = AiStudioJsBridge.buildImageObserverScript(
          paneIndex: i,
          selectors: _settings.selectorConfig,
          autoCaptureEnabled: _settings.autoCaptureWebviewImages,
        );
        await controller.evaluateJavascript(source: script);
        await controller.evaluateJavascript(
          source:
              'window.__aiStudioMultiManualScan && window.__aiStudioMultiManualScan();',
        );
        triggered++;
      } catch (_) {}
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
      if (epoch == _webviewSessionEpoch && !_isDisposed) {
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

  static String _sanitizeImageMimeType(String raw) {
    final normalized = raw.trim().toLowerCase();
    if (normalized.startsWith('image/') && normalized.length <= 64) {
      final subtype = normalized.substring(6).split(';').first.trim();
      if (RegExp(r'^[a-z0-9.+_-]+$').hasMatch(subtype)) {
        return 'image/$subtype';
      }
    }
    return 'image/png';
  }

  Future<bool> handleWebviewCapturedImage({
    required int paneIndex,
    required String base64Data,
    required String mimeType,
    bool isAutoCapture = false,
  }) async {
    if (!_isValidPaneIndex(paneIndex)) return false;
    if (isAutoCapture && !_settings.autoCaptureWebviewImages) return false;

    final cleanedBase64 = base64Data.trim();
    if (cleanedBase64.isEmpty) return false;
    if (cleanedBase64.length > ((_maxCapturedImageBytes * 4) ~/ 3) + 8) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '画像サイズが上限 (50MB) を超えています',
      );
      _safeNotifyListeners();
      return false;
    }

    try {
      final bytes = base64Decode(cleanedBase64);
      if (bytes.length < 1024) return false;
      if (bytes.length > _maxCapturedImageBytes) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: '画像サイズが上限 (50MB) を超えています',
        );
        _safeNotifyListeners();
        return false;
      }

      final sessionId = await _ensureWebviewSessionId();
      final safeMimeType = _sanitizeImageMimeType(mimeType);

      final record = await _libraryRepository.saveImageBytes(
        sessionId: sessionId,
        paneIndex: paneIndex,
        bytes: bytes,
        mimeType: safeMimeType,
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
      );

      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        latestRecord: record,
        lastStatusMessage: '画像をライブラリに保存しました',
      );
      await refreshLibrary();
      return true;
    } catch (e) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '画像保存エラー: $e',
      );
      _safeNotifyListeners();
      return false;
    }
  }

  List<int> _selectedVisiblePaneIndices() {
    final indices = <int>[];
    for (var i = 0; i < _layout.count; i++) {
      if (_targetPanes[i]) indices.add(i);
    }
    return indices;
  }

  Future<void> broadcastPromptAndImages({
    required String prompt,
    bool autoSubmitWebview = true,
  }) async {
    if (_isBroadcasting) return;

    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty && _referenceImages.isEmpty) {
      _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
      _safeNotifyListeners();
      return;
    }

    final targets = _selectedVisiblePaneIndices();
    if (targets.isEmpty) {
      _lastGlobalNotice = '送信対象の画面を1つ以上選択してください。';
      _safeNotifyListeners();
      return;
    }

    if (_mode == WorkspaceMode.api &&
        targets.any((i) => _paneStates[i].isApiGenerating)) {
      _lastGlobalNotice = '選択された画面の中に現在生成中の画面があります。完了をお待ちください。';
      _safeNotifyListeners();
      return;
    }

    _isBroadcasting = true;
    _lastGlobalNotice = null;
    _safeNotifyListeners();

    try {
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
      _safeNotifyListeners();
    }
  }

  Future<void> setBroadcastStagger({
    bool? enabled,
    int? intervalMs,
  }) async {
    final updated = _settings.copyWith(
      broadcastStaggerEnabled: enabled,
      broadcastStaggerIntervalMs: intervalMs,
    );
    await updateSettings(updated);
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
    final refPayloads = <Map<String, String>>[];
    try {
      for (final ref in _referenceImages) {
        refPayloads.add({
          'name': ref.fileName,
          'mimeType': ref.mimeType,
          'base64': await ref.readBase64(),
        });
      }
    } catch (e) {
      _lastGlobalNotice = '参照画像の読み込みに失敗しました: $e';
      _safeNotifyListeners();
      return;
    }

    // Defer creating the library session until an image is actually captured,
    // so text-only prompts or failed runs do not pollute the image library.
    _webviewSessionEpoch++;
    _activeWebviewSessionId = null;
    _pendingWebviewSession = _PendingWebviewSession(
      prompt: prompt,
      referenceImagePaths: _referenceImages.map((e) => e.filePath).toList(),
      aspectRatio: _settings.aspectRatio,
    );

    final activeTargets = <int>[];
    for (final paneIndex in targets) {
      final controller = _webControllers[paneIndex];
      if (controller == null) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: 'WebView 未初期化',
        );
        continue;
      }
      final currentUrl = _paneStates[paneIndex].currentUrl;
      if (isGoogleLoginUrl(currentUrl)) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: 'ログイン画面のため送信スキップ',
        );
        continue;
      }
      if (currentUrl.isNotEmpty && !isAllowedAiStudioOrigin(currentUrl)) {
        _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
          lastStatusMessage: 'AI Studio 以外のページのため送信スキップ',
        );
        continue;
      }
      activeTargets.add(paneIndex);
    }

    final staggerDelays = autoSubmit
        ? computeBroadcastDelays(
            targets: activeTargets,
            staggerEnabled: _settings.broadcastStaggerEnabled,
            intervalMs: _settings.broadcastStaggerIntervalMs,
          )
        : {for (final pane in activeTargets) pane: 0};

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
    await Future.wait(
      activeTargets.map((paneIndex) async {
        final delayMs = staggerDelays[paneIndex] ?? 0;
        if (delayMs > 0) {
          await Future<void>.delayed(Duration(milliseconds: delayMs));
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
        final currentUrl = _paneStates[paneIndex].currentUrl;
        if (isGoogleLoginUrl(currentUrl)) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: 'ログイン画面のため送信スキップ',
          );
          _safeNotifyListeners();
          return;
        }
        if (currentUrl.isNotEmpty && !isAllowedAiStudioOrigin(currentUrl)) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: 'AI Studio 以外のページのため送信スキップ',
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
          final functionBody = AiStudioJsBridge.buildBroadcastFunctionBody(
            prompt: prompt,
            referenceFiles: refPayloads,
            selectors: _settings.selectorConfig,
            autoSubmit: autoSubmit,
            extraSubmitDelayMs: 0,
          );
          final asyncResult = await controller
              .callAsyncJavaScript(functionBody: functionBody)
              .timeout(const Duration(seconds: 30));
          if (asyncResult?.error != null) {
            _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
              lastStatusMessage: '注入エラー: ${asyncResult!.error}',
            );
            _safeNotifyListeners();
            return;
          }

          final rawValue = asyncResult?.value;
          Map<String, dynamic>? parsed;
          if (rawValue is Map) {
            parsed = Map<String, dynamic>.from(rawValue);
          } else if (rawValue is String && rawValue.isNotEmpty) {
            try {
              final decoded = jsonDecode(rawValue);
              if (decoded is Map) {
                parsed = Map<String, dynamic>.from(decoded);
              }
            } catch (_) {}
          }

          String statusMsg = '送信完了';
          if (parsed != null) {
            if (parsed['error'] != null) {
              statusMsg = '注入エラー: ${parsed['error']}';
            } else {
              final submitted = parsed['submitted'] == true;
              final filesInjected = parsed['filesInjected'] ?? 0;
              if (autoSubmit && !submitted) {
                unsubmittedCount++;
                final detail = parsed['submitDetail']?.toString();
                statusMsg = (detail != null && detail.isNotEmpty)
                    ? '入力OK / 未送信 ($detail)'
                    : '入力OK / 未送信';
              } else {
                successCount++;
                statusMsg = '注入OK (画像:$filesInjected / 送信:$submitted)';
              }
            }
          } else {
            successCount++;
          }
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: statusMsg,
          );
          _safeNotifyListeners();
        } catch (e) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: '実行失敗: $e',
          );
          _safeNotifyListeners();
        }
      }),
    );

    if (autoSubmit && unsubmittedCount > 0) {
      _lastGlobalNotice =
          'WebView ${targets.length} 画面中 $successCount 画面へ送信しました（未送信: $unsubmittedCount 画面）。';
    } else if (!autoSubmit) {
      _lastGlobalNotice =
          'WebView ${targets.length} 画面中 $successCount 画面へプロンプトを注入しました。';
    } else {
      _lastGlobalNotice =
          'WebView ${targets.length} 画面中 $successCount 画面へ一斉送信しました。';
    }
    await refreshLibrary();
  }

  Future<void> _broadcastToGeminiApi({
    required String prompt,
    required List<int> targets,
  }) async {
    final modelId = _settings.effectiveApiModelId;
    final referencePaths = _referenceImages.map((e) => e.filePath).toList();
    final aspectRatio = _settings.aspectRatio;
    GenerationSession? createdSession;
    Future<GenerationSession>? creatingSession;

    Future<GenerationSession> ensureApiSession() {
      if (createdSession != null) return Future.value(createdSession);
      return creatingSession ??= () async {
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
      }();
    }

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

    var successCount = 0;
    try {
      await _geminiApiService.generateParallel(
        paneIndices: targets,
        apiKey: _settings.geminiApiKey,
        modelId: modelId,
        prompt: prompt,
        referenceImages: List.of(_referenceImages),
        aspectRatio: aspectRatio,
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
        onPaneCompleted: (result) async {
          if (_isDisposed ||
              paneTokens[result.paneIndex] !=
                  _apiGenerationSeq[result.paneIndex]) {
            return;
          }
          if (result.isSuccess && result.imageBytes != null) {
            try {
              final session = await ensureApiSession();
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
              if (_isDisposed ||
                  paneTokens[result.paneIndex] !=
                      _apiGenerationSeq[result.paneIndex]) {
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
            }
            try {
              await refreshLibrary();
            } catch (_) {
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

    _lastGlobalNotice =
        'Gemini API: ${targets.length} 枚中 $successCount 枚の画像を生成・保存しました。';
    await refreshLibrary();
  }

  Future<void> regenerateSingleApiPane({
    required int paneIndex,
    required String prompt,
  }) async {
    if (_mode != WorkspaceMode.api) return;
    if (_isBroadcasting) return;
    if (!_isValidPaneIndex(paneIndex)) return;
    if (_paneStates[paneIndex].isApiGenerating) return;

    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty && _referenceImages.isEmpty) {
      _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
      _safeNotifyListeners();
      return;
    }

    try {
      await _broadcastToGeminiApi(prompt: trimmedPrompt, targets: [paneIndex]);
    } catch (e) {
      _lastGlobalNotice = '再生成中にエラーが発生しました: $e';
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
    final seq = ++_libraryRefreshSeq;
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

    final filteredSessions = results[0]! as List<GenerationSession>;
    final latest = results[1] as GenerationSession?;

    _sessions = filteredSessions;
    _latestSession = latest;
    for (final s in filteredSessions) {
      _cacheSession(s);
    }
    if (latest != null) {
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
    await refreshLibrary();
  }

  Future<void> updateImageReview({
    required String imageId,
    ReviewStatus? status,
    bool? isFavorite,
    String? note,
  }) async {
    await _libraryRepository.updateImageReview(
      imageId: imageId,
      status: status,
      isFavorite: isFavorite,
      note: note,
    );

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

    for (final entry in _sessionsById.entries.toList()) {
      final session = entry.value;
      final idx = session.images.indexWhere((img) => img.id == imageId);
      if (idx >= 0) {
        final updatedImages = List<GeneratedImageRecord>.of(session.images);
        updatedImages[idx] = updatedImages[idx].copyWith(
          status: status,
          isFavorite: isFavorite,
          note: note,
        );
        _cacheSession(session.copyWith(images: updatedImages));
      }
    }

    await refreshLibrary();
  }

  Future<void> deleteSession(String sessionId) async {
    await _libraryRepository.deleteSession(sessionId);
    if (_activeWebviewSessionId == sessionId) {
      _activeWebviewSessionId = null;
    }
    _sessionsById.remove(sessionId);
    for (var i = 0; i < _paneStates.length; i++) {
      if (_paneStates[i].latestRecord?.sessionId == sessionId) {
        _paneStates[i] = _paneStates[i].copyWith(clearLatestRecord: true);
      }
    }
    await refreshLibrary();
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
}
