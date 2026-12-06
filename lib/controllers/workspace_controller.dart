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

  bool _isBroadcasting = false;
  bool get isBroadcasting => _isBroadcasting;

  String? _activeWebviewSessionId;
  String? get activeWebviewSessionId => _activeWebviewSessionId;

  String? _lastGlobalNotice;
  String? get lastGlobalNotice => _lastGlobalNotice;

  List<GenerationSession> _sessions = const [];
  List<GenerationSession> get sessions => _sessions;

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

  Future<void> initialize() async {
    _settings = await _settingsService.load();
    if (_settings.webViewAccountMode == WebViewAccountMode.dual &&
        !_profileManager.supportsMultiAccount) {
      _settings = _settings.copyWith(
        webViewAccountMode: WebViewAccountMode.single,
      );
    }
    _mode = _settings.defaultMode;
    _layout = _settings.defaultLayout;
    await refreshLibrary();
    _isInitialized = true;
    notifyListeners();
  }

  Future<void> updateSettings(AppSettings updated) async {
    final normalized =
        (updated.webViewAccountMode == WebViewAccountMode.dual &&
            !_profileManager.supportsMultiAccount)
        ? updated.copyWith(webViewAccountMode: WebViewAccountMode.single)
        : updated;

    if (normalized.webViewAccountMode == WebViewAccountMode.dual) {
      await _profileManager.ensureEnvironment(1);
    }

    final previous = _settings;
    _settings = normalized;
    _resetChangedAccountPanes(previous, normalized);
    await _settingsService.save(normalized);
    notifyListeners();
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
      notifyListeners();
      return;
    }
    if (_settings.webViewAccountMode == accountMode) return;

    if (accountMode == WebViewAccountMode.dual) {
      final env1 = await _profileManager.ensureEnvironment(1);
      if (env1 == null) {
        _lastGlobalNotice = 'アカウント2用の WebView2 プロファイル初期化に失敗しました。';
        notifyListeners();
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
    notifyListeners();
  }

  Future<void> togglePaneAccount(int paneIndex) async {
    if (_settings.webViewAccountMode != WebViewAccountMode.dual) return;
    if (paneIndex < 0 || paneIndex >= 4) return;
    final nextAssignments = List<int>.of(_settings.paneAccountAssignments);
    final nextAccount = nextAssignments[paneIndex] == 0 ? 1 : 0;
    if (nextAccount == 1) {
      final env1 = await _profileManager.ensureEnvironment(1);
      if (env1 == null) {
        _lastGlobalNotice = 'アカウント2用の WebView2 プロファイル初期化に失敗しました。';
        notifyListeners();
        return;
      }
    }
    nextAssignments[paneIndex] = nextAccount;
    final previous = _settings;
    final updated = _settings.copyWith(paneAccountAssignments: nextAssignments);
    _settings = updated;
    _resetChangedAccountPanes(previous, updated);
    await _settingsService.save(updated);
    notifyListeners();
  }

  Future<void> setPaneAccountAssignments(List<int> assignments) async {
    if (assignments.length != 4) return;
    final normalized = assignments.map((e) => e.clamp(0, 1)).toList();
    if (normalized.contains(1) && _profileManager.supportsMultiAccount) {
      await _profileManager.ensureEnvironment(1);
    }
    final previous = _settings;
    final updated = _settings.copyWith(paneAccountAssignments: normalized);
    _settings = updated;
    _resetChangedAccountPanes(previous, updated);
    await _settingsService.save(updated);
    notifyListeners();
  }

  void setMode(WorkspaceMode mode) {
    if (_mode == mode) return;
    _mode = mode;
    notifyListeners();
  }

  void setLayout(PaneLayout layout) {
    if (_layout == layout) return;
    _layout = layout;
    if (_focusedPaneIndex >= layout.count) {
      _focusedPaneIndex = 0;
    }
    notifyListeners();
  }

  void setFocusedPaneIndex(int index) {
    if (index < 0 || index >= _layout.count) return;
    _focusedPaneIndex = index;
    notifyListeners();
  }

  void toggleForceGridOnCompact() {
    _forceGridOnCompact = !_forceGridOnCompact;
    notifyListeners();
  }

  void toggleTargetPane(int index) {
    if (index < 0 || index >= 4) return;
    _targetPanes[index] = !_targetPanes[index];
    notifyListeners();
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
    notifyListeners();
  }

  void removeReferenceImageAt(int index) {
    if (index < 0 || index >= _referenceImages.length) return;
    _referenceImages.removeAt(index);
    notifyListeners();
  }

  void clearReferenceImages() {
    _referenceImages.clear();
    notifyListeners();
  }

  void registerWebController(int paneIndex, InAppWebViewController controller) {
    _webControllers[paneIndex] = controller;
  }

  void unregisterWebController(
    int paneIndex,
    InAppWebViewController controller,
  ) {
    if (identical(_webControllers[paneIndex], controller)) {
      _webControllers[paneIndex] = null;
    }
  }

  void updateWebPaneLoading(int paneIndex, bool loading, {String? url}) {
    final effectiveUrl = url ?? _paneStates[paneIndex].currentUrl;
    if (url != null && isGoogleLoginUrl(url)) {
      _paneWasOnLoginPage[paneIndex] = true;
    }

    _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
      isWebLoading: loading,
      currentUrl: effectiveUrl,
    );
    notifyListeners();

    if (!loading &&
        isAiStudioUrl(effectiveUrl) &&
        _paneWasOnLoginPage[paneIndex]) {
      _paneWasOnLoginPage[paneIndex] = false;
      _syncSiblingLoginPanes(sourcePaneIndex: paneIndex);
    }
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
      notifyListeners();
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
      notifyListeners();
      return;
    }
    final loginUrl =
        'https://accounts.google.com/AccountChooser?continue=${Uri.encodeComponent(_settings.aiStudioUrl)}';
    await openUrlInPane(targetPanes.first, loginUrl);
    _lastGlobalNotice =
        '画面${targetPanes.first + 1} で ${_settings.accountLabel(accountIndex)} のログイン画面を開きました。ログイン完了後、同じアカウントの他画面も自動更新されます。';
    notifyListeners();
  }

  Future<void> reloadAccountPanes(int accountIndex) async {
    final targetPanes = visiblePanesForAccount(accountIndex);
    final aiStudioUri = WebUri(_settings.aiStudioUrl);
    for (final paneIndex in targetPanes) {
      await _webControllers[paneIndex]?.loadUrl(
        urlRequest: URLRequest(url: aiStudioUri),
      );
    }
    if (targetPanes.isNotEmpty) {
      _lastGlobalNotice =
          '${_settings.accountLabel(accountIndex)} の ${targetPanes.length} 画面を AI Studio へ更新しました。';
      notifyListeners();
    }
  }

  Future<void> logoutAccount(int accountIndex) async {
    await _profileManager.clearAccountCookies(accountIndex);
    final targetPanes = visiblePanesForAccount(accountIndex);
    final aiStudioUri = WebUri(_settings.aiStudioUrl);
    for (final paneIndex in targetPanes) {
      _paneWasOnLoginPage[paneIndex] = false;
      await _webControllers[paneIndex]?.loadUrl(
        urlRequest: URLRequest(url: aiStudioUri),
      );
    }
    _lastGlobalNotice =
        '${_settings.accountLabel(accountIndex)} からログアウトしました。';
    notifyListeners();
  }

  Future<void> reloadPane(int paneIndex) async {
    await _webControllers[paneIndex]?.reload();
  }

  Future<void> openUrlInPane(int paneIndex, String url) async {
    await _webControllers[paneIndex]?.loadUrl(
      urlRequest: URLRequest(url: WebUri(url)),
    );
  }

  Future<void> openAllPanesToAiStudio() async {
    final url = WebUri(_settings.aiStudioUrl);
    for (var i = 0; i < _layout.count; i++) {
      await _webControllers[i]?.loadUrl(urlRequest: URLRequest(url: url));
    }
  }

  Future<void> installObserverOnPane(int paneIndex) async {
    if (!_settings.autoCaptureWebviewImages) return;
    final controller = _webControllers[paneIndex];
    if (controller == null) return;
    final script = AiStudioJsBridge.buildImageObserverScript(
      paneIndex: paneIndex,
      selectors: _settings.selectorConfig,
    );
    try {
      await controller.evaluateJavascript(source: script);
    } catch (_) {}
  }

  Future<int> manualCaptureFromVisiblePanes() async {
    var triggered = 0;
    for (var i = 0; i < _layout.count; i++) {
      final controller = _webControllers[i];
      if (controller == null) continue;
      try {
        await installObserverOnPane(i);
        await controller.evaluateJavascript(
          source: 'window.__aiStudioMultiManualScan && window.__aiStudioMultiManualScan();',
        );
        triggered++;
      } catch (_) {}
    }
    _lastGlobalNotice = '$triggered 画面から画像スキャンを実行しました。';
    notifyListeners();
    return triggered;
  }

  Future<void> handleWebviewCapturedImage({
    required int paneIndex,
    required String base64Data,
    required String mimeType,
  }) async {
    try {
      final bytes = base64Decode(base64Data);
      if (bytes.length < 1024) return;

      var sessionId = _activeWebviewSessionId;
      if (sessionId == null) {
        final session = await _libraryRepository.createSession(
          prompt: '(WebView 自動キャプチャ)',
          referenceImagePaths: _referenceImages.map((e) => e.filePath).toList(),
          sourceMode: WorkspaceMode.webview,
          modelId: 'ai-studio-web',
          aspectRatio: _settings.aspectRatio,
        );
        sessionId = session.id;
        _activeWebviewSessionId = sessionId;
      }

      final record = await _libraryRepository.saveImageBytes(
        sessionId: sessionId,
        paneIndex: paneIndex,
        bytes: bytes,
        mimeType: mimeType,
        sourceMode: WorkspaceMode.webview,
        modelId: 'ai-studio-web',
      );

      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        latestRecord: record,
        lastStatusMessage: '画像をライブラリに保存しました',
      );
      await refreshLibrary();
      notifyListeners();
    } catch (e) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        lastStatusMessage: '画像保存エラー: $e',
      );
      notifyListeners();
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
    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty && _referenceImages.isEmpty) {
      _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
      notifyListeners();
      return;
    }

    final targets = _selectedVisiblePaneIndices();
    if (targets.isEmpty) {
      _lastGlobalNotice = '送信対象の画面を1つ以上選択してください。';
      notifyListeners();
      return;
    }

    _isBroadcasting = true;
    _lastGlobalNotice = null;
    notifyListeners();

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
    } finally {
      _isBroadcasting = false;
      notifyListeners();
    }
  }

  Future<void> _broadcastToWebviews({
    required String prompt,
    required List<int> targets,
    required bool autoSubmit,
  }) async {
    final session = await _libraryRepository.createSession(
      prompt: prompt,
      referenceImagePaths: _referenceImages.map((e) => e.filePath).toList(),
      sourceMode: WorkspaceMode.webview,
      modelId: 'ai-studio-web',
      aspectRatio: _settings.aspectRatio,
    );
    _activeWebviewSessionId = session.id;

    final refPayloads = <Map<String, String>>[];
    for (final ref in _referenceImages) {
      refPayloads.add({
        'name': ref.fileName,
        'mimeType': ref.mimeType,
        'base64': await ref.readBase64(),
      });
    }

    final script = AiStudioJsBridge.buildBroadcastScript(
      prompt: prompt,
      referenceFiles: refPayloads,
      selectors: _settings.selectorConfig,
      autoSubmit: autoSubmit,
    );

    var successCount = 0;
    await Future.wait(
      targets.map((paneIndex) async {
        final controller = _webControllers[paneIndex];
        if (controller == null) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: 'WebView 未初期化',
          );
          return;
        }
        try {
          await installObserverOnPane(paneIndex);
          final rawResult = await controller.evaluateJavascript(source: script);
          final resultText = rawResult?.toString() ?? '';
          String statusMsg = '送信完了';
          if (resultText.isNotEmpty) {
            try {
              final map = jsonDecode(resultText) as Map<String, dynamic>;
              if (map['error'] != null) {
                statusMsg = '注入エラー: ${map['error']}';
              } else {
                successCount++;
                statusMsg =
                    '注入OK (画像:${map['filesInjected']} / 送信:${map['submitted']})';
              }
            } catch (_) {
              successCount++;
            }
          }
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: statusMsg,
          );
        } catch (e) {
          _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
            lastStatusMessage: '実行失敗: $e',
          );
        }
      }),
    );

    _lastGlobalNotice =
        'WebView ${targets.length} 画面中 $successCount 画面へ一斉送信しました。';
    await refreshLibrary();
  }

  Future<void> _broadcastToGeminiApi({
    required String prompt,
    required List<int> targets,
  }) async {
    final modelId = _settings.effectiveApiModelId;
    final session = await _libraryRepository.createSession(
      prompt: prompt,
      referenceImagePaths: _referenceImages.map((e) => e.filePath).toList(),
      sourceMode: WorkspaceMode.api,
      modelId: modelId,
      aspectRatio: _settings.aspectRatio,
    );

    for (final paneIndex in targets) {
      _paneStates[paneIndex] = _paneStates[paneIndex].copyWith(
        isApiGenerating: true,
        clearApiError: true,
        lastStatusMessage: '生成中...',
      );
    }
    notifyListeners();

    var successCount = 0;
    await _geminiApiService.generateParallel(
      paneIndices: targets,
      apiKey: _settings.geminiApiKey,
      modelId: modelId,
      prompt: prompt,
      referenceImages: List.of(_referenceImages),
      aspectRatio: _settings.aspectRatio,
      onPaneCompleted: (result) async {
        if (result.isSuccess && result.imageBytes != null) {
          successCount++;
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
          _paneStates[result.paneIndex] = _paneStates[result.paneIndex]
              .copyWith(
                isApiGenerating: false,
                latestRecord: record,
                clearApiError: true,
                lastStatusMessage:
                    '完了 (${(result.durationMs / 1000).toStringAsFixed(1)}s)',
              );
        } else {
          _paneStates[result.paneIndex] = _paneStates[result.paneIndex]
              .copyWith(
                isApiGenerating: false,
                apiError: result.errorMessage ?? '不明なエラー',
                lastStatusMessage: 'エラー',
              );
        }
        await refreshLibrary();
        notifyListeners();
      },
    );

    _lastGlobalNotice =
        'Gemini API: ${targets.length} 枚中 $successCount 枚の画像を生成・保存しました。';
    await refreshLibrary();
  }

  Future<void> regenerateSingleApiPane({
    required int paneIndex,
    required String prompt,
  }) async {
    if (_mode != WorkspaceMode.api) return;
    await _broadcastToGeminiApi(prompt: prompt.trim(), targets: [paneIndex]);
  }

  Future<(bool ok, String message)> testApiConnection({
    required String apiKey,
    required String modelId,
  }) {
    return _geminiApiService.testConnection(apiKey: apiKey, modelId: modelId);
  }

  Future<void> refreshLibrary() async {
    _sessions = await _libraryRepository.listSessions(
      searchQuery: _librarySearchQuery,
      modeFilter: _libraryModeFilter,
      statusFilter: _libraryStatusFilter,
      favoritesOnly: _libraryFavoritesOnly,
    );
    notifyListeners();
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
    await refreshLibrary();
  }

  Future<void> deleteSession(String sessionId) async {
    await _libraryRepository.deleteSession(sessionId);
    if (_activeWebviewSessionId == sessionId) {
      _activeWebviewSessionId = null;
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
