import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;

import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../services/ai_studio_js_bridge.dart';
import '../services/gemini_api_service.dart';
import '../services/image_platform_actions.dart';
import '../services/library_repository.dart';
import '../services/settings_service.dart';
import '../services/webview_profile_manager.dart';
import 'headless_batch_controller.dart';
import 'library_controller.dart';
import 'webview_coordinator.dart';

export '../services/image_platform_actions.dart'
    show ImagePlatformActionKind, ImagePlatformActions;
export '../services/library_repository.dart' show LibraryStorageStats;
export 'headless_batch_controller.dart';
export 'library_controller.dart';
export 'webview_coordinator.dart';

enum AddToReferenceResult {
  added,
  duplicate,
  limitReached,
  missingFile,
}

class SessionRestoreResult {
  const SessionRestoreResult({
    required this.restoredReferenceCount,
    required this.skippedMissingReferenceCount,
    required this.message,
  });

  final int restoredReferenceCount;
  final int skippedMissingReferenceCount;
  final String message;
}

class WorkspaceController extends ChangeNotifier {
  WorkspaceController({
    required SettingsService settingsService,
    required LibraryRepository libraryRepository,
    required GeminiApiService geminiApiService,
    WebViewProfileManager? profileManager,
    ImagePlatformActions? imagePlatformActions,
    int libraryPageSize = LibraryController.defaultPageSize,
  }) : this._(
         settingsService,
         libraryRepository,
         geminiApiService,
         profileManager ?? WebViewProfileManager(),
         profileManager == null,
         imagePlatformActions ?? ImagePlatformActions(),
         libraryPageSize,
       );

  WorkspaceController._(
    this._settingsService,
    this._libraryRepository,
    this._geminiApiService,
    this._profileManager,
    this._ownsProfileManager,
    this._imagePlatformActions,
    int libraryPageSize,
  ) {
    _library = LibraryController(
      repository: _libraryRepository,
      pageSize: libraryPageSize,
      onReviewApplied: (imageId, {status, isFavorite, note}) {
        _webView.applyReviewToLatestRecords(
          imageId,
          status: status,
          isFavorite: isFavorite,
          note: note,
        );
      },
      onSessionDeleted: (sessionId) {
        _webView.handleSessionDeleted(sessionId);
      },
      onRejectedImagesPurged: () {
        _webView.clearRejectedLatestRecords();
      },
      runCoalesced: _runCoalesced,
    );
    _headlessBatch = HeadlessBatchController();
    _webView = WebViewCoordinator(
      profileManager: _profileManager,
      libraryController: _library,
      headlessBatchController: _headlessBatch,
      settings: () => _settings,
      mode: () => _mode,
      webViewContentMode: () => _webViewContentMode,
      activePaneCount: () => activePaneCount,
      activeAiStudioUrl: () => activeAiStudioUrl,
      effectiveAutoCaptureWebviewImages: () => effectiveAutoCaptureWebviewImages,
      selectedImageModelPreset: () => selectedImageModelPreset,
      referenceImages: () => _referenceImages,
      isBroadcasting: () => _isBroadcasting,
      rejectIfBroadcasting: _rejectIfBroadcasting,
      setGlobalNotice: _setGlobalNotice,
      delayCancellable: _delayCancellable,
    );

    _library.addListener(_onSubControllerChanged);
    _headlessBatch.addListener(_onSubControllerChanged);
    _webView.addListener(_onSubControllerChanged);
  }

  final SettingsService _settingsService;
  final LibraryRepository _libraryRepository;
  final GeminiApiService _geminiApiService;
  final WebViewProfileManager _profileManager;
  final bool _ownsProfileManager;
  final ImagePlatformActions _imagePlatformActions;

  ImagePlatformActions get imagePlatformActions => _imagePlatformActions;

  int _promptRestoreSeq = 0;
  int get promptRestoreSeq => _promptRestoreSeq;

  String _lastRestoredPrompt = '';
  String get lastRestoredPrompt => _lastRestoredPrompt;

  int _workspaceNavigationSeq = 0;
  int get workspaceNavigationSeq => _workspaceNavigationSeq;

  late final LibraryController _library;
  late final HeadlessBatchController _headlessBatch;
  late final WebViewCoordinator _webView;

  /// Fine-grained [Listenable] controllers for selective UI subscriptions.
  LibraryController get library => _library;
  HeadlessBatchController get headlessBatch => _headlessBatch;
  WebViewCoordinator get webView => _webView;

  int _coalesceDepth = 0;
  bool _coalescedDirty = false;

  void _onSubControllerChanged() {
    if (_isDisposed) return;
    if (_coalesceDepth > 0) {
      _coalescedDirty = true;
      return;
    }
    notifyListeners();
  }

  void _runCoalesced(void Function() action) {
    _coalesceDepth++;
    try {
      action();
    } finally {
      _coalesceDepth--;
      if (_coalesceDepth == 0 && _coalescedDirty) {
        _coalescedDirty = false;
        _safeNotifyListeners();
      }
    }
  }

  void _setGlobalNotice(String? notice, {bool notify = true}) {
    _lastGlobalNotice = notice;
    if (notify) {
      _safeNotifyListeners();
    }
  }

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
      (_settings.autoCaptureWebviewImages || _headlessBatch.isRunning) &&
      _webViewContentMode == WebViewContentMode.image;

  PaneLayout _layout = PaneLayout.quad;
  PaneLayout get layout => _layout;

  int _focusedPaneIndex = 0;
  int get focusedPaneIndex => _focusedPaneIndex;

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

  final List<int> _apiGenerationSeq = List.filled(4, 0);
  final Set<int> _pendingSingleRegeneratePanes = {};

  bool isPaneApiBusy(int paneIndex) =>
      _isValidPaneIndex(paneIndex) &&
      (paneStates[paneIndex].isApiGenerating ||
          _pendingSingleRegeneratePanes.contains(paneIndex));

  List<PaneRuntimeState> get paneStates => _webView.paneStates;

  bool get supportsMultiAccount => _profileManager.supportsMultiAccount;

  int accountIndexForPane(int paneIndex) =>
      _settings.accountIndexForPane(paneIndex);

  WebViewEnvironment? webViewEnvironmentForPane(int paneIndex) =>
      _profileManager.environmentForAccount(accountIndexForPane(paneIndex));

  static bool isGoogleLoginUrl(String? url) =>
      WebViewCoordinator.isGoogleLoginUrl(url);

  static bool isAiStudioUrl(String? url) =>
      WebViewCoordinator.isAiStudioUrl(url);

  bool isAllowedAiStudioOrigin(String? url) =>
      _webView.isAllowedAiStudioOrigin(url);

  bool isConfiguredAiStudioDestination(String? url) =>
      _webView.isConfiguredAiStudioDestination(url);

  bool _isBroadcasting = false;
  bool get isBroadcasting => _isBroadcasting;
  Future<void>? _broadcastCompletion;

  static const int minHeadlessAutoBatchTarget =
      HeadlessBatchController.minTargetCount;
  static const int maxHeadlessAutoBatchTarget =
      HeadlessBatchController.maxTargetCount;
  static const List<int> headlessAutoBatchPresets =
      HeadlessBatchController.presets;

  bool get isHeadlessAutoBatchRunning => _headlessBatch.isRunning;
  bool get headlessAutoBatchStopRequested => _headlessBatch.stopRequested;
  int get headlessAutoBatchTargetCount => _headlessBatch.targetCount;
  int get headlessAutoBatchGeneratedCount => _headlessBatch.generatedCount;
  int get headlessAutoBatchRound => _headlessBatch.round;

  bool get isSyncingWebviewSettings => _webView.isSyncingSettings;
  String? get activeWebviewSessionId => _webView.activeSessionId;

  String? _lastGlobalNotice;
  String? get lastGlobalNotice => _lastGlobalNotice;

  void clearGlobalNotice() {
    if (_lastGlobalNotice == null) return;
    _lastGlobalNotice = null;
    _safeNotifyListeners();
  }

  List<GenerationSession> get sessions => _library.sessions;
  GenerationSession? get latestSession => _library.latestSession;
  bool get hasMoreLibrarySessions => _library.hasMoreSessions;
  bool get isLoadingMoreLibrarySessions => _library.isLoadingMore;

  bool get isRefreshingLibrary => _library.isRefreshingLibrary;

  String get librarySearchQuery => _library.searchQuery;
  WorkspaceMode? get libraryModeFilter => _library.modeFilter;
  ReviewStatus? get libraryStatusFilter => _library.statusFilter;
  bool get libraryFavoritesOnly => _library.favoritesOnly;

  int _webViewContentModeSeq = 0;
  Future<void>? _initializingFuture;
  Future<void>? _settingsMutationQueue;
  final Set<Timer> _activeTimers = {};
  final Set<void Function()> _cancelWaiters = {};

  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;

  bool _isDisposed = false;

  void _safeNotifyListeners() {
    if (_isDisposed) return;
    if (_coalesceDepth > 0) {
      _coalescedDirty = true;
      return;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _library.removeListener(_onSubControllerChanged);
    _headlessBatch.removeListener(_onSubControllerChanged);
    _webView.removeListener(_onSubControllerChanged);
    for (final timer in _activeTimers.toList()) {
      timer.cancel();
    }
    _activeTimers.clear();
    for (final cancel in _cancelWaiters.toList()) {
      cancel();
    }
    _cancelWaiters.clear();
    _headlessBatch.dispose();
    _webView.dispose();
    _library.dispose();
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

  bool _isValidPaneIndex(int paneIndex) =>
      WebViewCoordinator.isValidPaneIndex(paneIndex);

  GenerationSession? findSessionById(String sessionId) =>
      _library.findSessionById(sessionId);

  Future<GenerationSession?> loadSessionById(String sessionId) =>
      _library.loadSessionById(sessionId);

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
    await AiStudioJsBridge.preloadAssets();
    if (_isDisposed) return;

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
      await _library.refreshLibrary();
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
    return _enqueueSettingsMutation(
      () => _applySettingsUpdate(transform(_settings)),
    );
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
      if (_settings.accountIndexForPane(i) !=
          normalized.accountIndexForPane(i)) {
        paneAccountChanged = true;
        break;
      }
    }
    final accountModeChanged =
        _settings.webViewAccountMode != normalized.webViewAccountMode;
    final headlessChanged = _settings.headlessMode != normalized.headlessMode;
    if (_headlessBatch.isRunning &&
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
      _webView.resetAllWebPanes();
    } else {
      _webView.resetChangedAccountPanes(previous, normalized);
    }
    _safeNotifyListeners();

    if (!finalUaChanged &&
        finalActiveUrlChanged &&
        _mode == WorkspaceMode.webview &&
        !_headlessBatch.isRunning) {
      await _webView.navigateAllActivePanesToActiveUrl();
    }
    if (!finalUaChanged && observerConfigChanged) {
      await _webView.reinstallObserversOnInitializedPanes();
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
      _targetPanes[_focusedPaneIndex.clamp(0, visibleCount - 1)] = true;
    }
    _clampFocusedPaneToActiveCount();
  }

  bool _rejectIfBroadcasting(String actionLabel) {
    if (!_isBroadcasting && !_headlessBatch.isRunning) return false;
    _lastGlobalNotice = _headlessBatch.isRunning
        ? 'ヘッドレス自動生成中は$actionLabelはできません。停止後にもう一度お試しください。'
        : '一斉送信中は$actionLabelはできません。完了後にもう一度お試しください。';
    _safeNotifyListeners();
    return true;
  }

  Future<void> setWebViewAccountMode(WebViewAccountMode accountMode) {
    if (_headlessBatch.isRunning) {
      _rejectIfBroadcasting('アカウントモードの切替');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBroadcasting || _headlessBatch.isRunning) {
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
      _webView.resetChangedAccountPanes(previous, updated);
      _lastGlobalNotice = accountMode == WebViewAccountMode.dual
          ? '2アカウント同時ログインモードに切り替えました。各画面のバッジからアカウント1/2を切り替えられます。'
          : '1アカウント共有モードに切り替えました。全画面で同じアカウントを使用します。';
      _safeNotifyListeners();
    });
  }

  Future<void> togglePaneAccount(int paneIndex) {
    if (_headlessBatch.isRunning) {
      _rejectIfBroadcasting('アカウント切替');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBroadcasting || _headlessBatch.isRunning) {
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
      final updated = _settings.copyWith(
        paneAccountAssignments: nextAssignments,
      );
      await _settingsService.save(updated);
      if (_isDisposed) return;
      _settings = updated;
      _webView.resetChangedAccountPanes(previous, updated);
      _safeNotifyListeners();
    });
  }

  Future<void> setPaneAccountAssignments(List<int> assignments) {
    if (_headlessBatch.isRunning) {
      _rejectIfBroadcasting('アカウント配置の変更');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBroadcasting || _headlessBatch.isRunning) {
        _rejectIfBroadcasting('アカウント配置の変更');
        return;
      }
      if (assignments.length != 4) return;
      final normalized = AppSettings.normalizePaneAccountAssignments(
        assignments,
      );
      var nextMode = _settings.webViewAccountMode;
      String? pendingNotice;
      if (nextMode == WebViewAccountMode.dual &&
          !_profileManager.supportsMultiAccount) {
        nextMode = WebViewAccountMode.single;
      } else if (nextMode == WebViewAccountMode.dual &&
          normalized.contains(1)) {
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
      _webView.resetChangedAccountPanes(previous, updated);
      _safeNotifyListeners();
    });
  }

  void setMode(WorkspaceMode mode) {
    if (_mode == mode) return;
    if (_isBroadcasting || _headlessBatch.isRunning) {
      _lastGlobalNotice = _headlessBatch.isRunning
          ? 'ヘッドレス自動生成中は WebView / API モードを切り替えられません。'
          : '一斉送信中は WebView / API モードを切り替えられません。';
      _safeNotifyListeners();
      return;
    }
    final previousActiveCount = activePaneCount;
    _mode = mode;
    if (mode != WorkspaceMode.webview) {
      _webView.cancelPendingSettingsSync();
    }
    if (activePaneCount < previousActiveCount || activePaneCount == 1) {
      _ensureVisibleTargetPaneSelected();
    } else {
      _clampFocusedPaneToActiveCount();
    }
    _safeNotifyListeners();
  }

  Future<void> setWebViewContentMode(WebViewContentMode nextMode) async {
    if (_isDisposed) return;
    if (_webViewContentMode == nextMode) return;
    if (_isBroadcasting || _headlessBatch.isRunning) {
      _lastGlobalNotice = _headlessBatch.isRunning
          ? 'ヘッドレス自動生成中はテキスト/画像モードを切り替えられません。'
          : '一斉送信中はテキスト/画像モードを切り替えられません。';
      _safeNotifyListeners();
      return;
    }
    final seq = ++_webViewContentModeSeq;
    _webViewContentMode = nextMode;
    await _webView.navigateForContentModeSwitch(
      nextMode: nextMode,
      contentModeSeq: seq,
      currentContentModeSeq: () => _webViewContentModeSeq,
    );
  }

  void setLayout(PaneLayout layout) {
    if (_layout == layout) return;
    if (_isBroadcasting || _headlessBatch.isRunning) {
      _lastGlobalNotice = _headlessBatch.isRunning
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
    if (_isBroadcasting || _headlessBatch.isRunning) {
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
    _webView.registerWebController(paneIndex, controller);
  }

  void unregisterWebController(
    int paneIndex,
    InAppWebViewController controller,
  ) {
    _webView.unregisterWebController(paneIndex, controller);
  }

  void updateWebPaneLoading(int paneIndex, bool loading, {String? url}) {
    _webView.updateWebPaneLoading(paneIndex, loading, url: url);
  }

  void updateWebPaneVisitedUrl(int paneIndex, String? url) {
    _webView.updateWebPaneVisitedUrl(paneIndex, url);
  }

  void updateWebPaneError(int paneIndex, String description) {
    _webView.updateWebPaneError(paneIndex, description);
  }

  List<int> visiblePanesForAccount(int accountIndex) =>
      _webView.visiblePanesForAccount(accountIndex);

  Future<void> openAccountLogin(int accountIndex) =>
      _webView.openAccountLogin(accountIndex);

  Future<void> reloadAccountPanes(int accountIndex) =>
      _webView.reloadAccountPanes(accountIndex);

  Future<bool> logoutAccount(int accountIndex) =>
      _webView.logoutAccount(accountIndex);

  Future<void> reloadPane(int paneIndex) => _webView.reloadPane(paneIndex);

  Future<void> openUrlInPane(int paneIndex, String url) =>
      _webView.openUrlInPane(paneIndex, url);

  Future<void> openAllPanesToAiStudio() => _webView.openAllPanesToAiStudio();

  Future<void> installObserverOnPane(
    int paneIndex, {
    bool forceConfigUpdate = false,
    bool resetPostSubmit = false,
  }) => _webView.installObserverOnPane(
    paneIndex,
    forceConfigUpdate: forceConfigUpdate,
    resetPostSubmit: resetPostSubmit,
  );

  Future<bool> manualCaptureFromPane(int paneIndex) =>
      _webView.manualCaptureFromPane(paneIndex);

  Future<int> manualCaptureFromVisiblePanes() =>
      _webView.manualCaptureFromVisiblePanes();

  Future<bool> handleWebviewCapturedImage({
    required int paneIndex,
    required String base64Data,
    required String mimeType,
    bool isAutoCapture = false,
    int remainingInBatch = 0,
  }) => _webView.handleWebviewCapturedImage(
    paneIndex: paneIndex,
    base64Data: base64Data,
    mimeType: mimeType,
    isAutoCapture: isAutoCapture,
    remainingInBatch: remainingInBatch,
  );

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
    if (_isBroadcasting || _headlessBatch.isRunning) return;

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
              paneStates[i].isApiGenerating ||
              _pendingSingleRegeneratePanes.contains(i),
        )) {
      _lastGlobalNotice = '選択された画面の中に現在生成中の画面があります。完了をお待ちください。';
      _safeNotifyListeners();
      return;
    }

    final pendingSettings = _settingsMutationQueue;
    _isBroadcasting = true;
    final broadcastDone = Completer<void>();
    _broadcastCompletion = broadcastDone.future;
    _lastGlobalNotice = null;
    _safeNotifyListeners();

    try {
      if (pendingSettings != null) {
        await pendingSettings;
      }
      if (_isDisposed) return;

      final targets = _selectedVisiblePaneIndices();
      if (targets.isEmpty) {
        _lastGlobalNotice = '送信対象の画面を1つ以上選択してください。';
        return;
      }
      if (_mode == WorkspaceMode.api &&
          targets.any(
            (i) =>
                paneStates[i].isApiGenerating ||
                _pendingSingleRegeneratePanes.contains(i),
          )) {
        _lastGlobalNotice = '選択された画面の中に現在生成中の画面があります。完了をお待ちください。';
        return;
      }

      if (_mode == WorkspaceMode.webview) {
        await _webView.broadcastToWebviews(
          prompt: trimmedPrompt,
          targets: targets,
          autoSubmit: autoSubmitWebview,
          refreshLibraryAfterOperation: _refreshLibraryAfterOperation,
        );
      } else {
        await _broadcastToGeminiApi(prompt: trimmedPrompt, targets: targets);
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

  Future<void> setHeadlessMode(bool enabled) async {
    if (_isDisposed) return;
    if (_rejectIfBroadcasting('ヘッドレスモードの切替')) return;
    await _enqueueSettingsMutation(() async {
      if (_isDisposed || _settings.headlessMode == enabled) return;
      if (_isBroadcasting || _headlessBatch.isRunning) {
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
    _headlessBatch.setTargetCount(count);
  }

  void stopHeadlessAutoBatch() {
    _runCoalesced(() {
      _headlessBatch.requestStop(
        onNotice: (notice) {
          _lastGlobalNotice = notice;
        },
      );
    });
  }

  Future<void> startHeadlessAutoBatch({
    required String prompt,
    int? targetCount,
    int pollIntervalMs = 2500,
    int roundTimeoutMs = 120000,
    int postResetDelayMs = 1200,
  }) {
    return _headlessBatch.startAutoBatch(
      prompt: prompt,
      targetCount: targetCount,
      pollIntervalMs: pollIntervalMs,
      roundTimeoutMs: roundTimeoutMs,
      postResetDelayMs: postResetDelayMs,
      isBroadcasting: () => _isBroadcasting,
      isHeadlessActive: () => isHeadlessActive,
      isWebViewImageMode: () => isWebViewImageMode,
      activeAiStudioUrl: () => activeAiStudioUrl,
      currentSettings: () => _settings,
      currentReferenceImages: () => _referenceImages,
      selectedVisiblePaneIndices: _selectedVisiblePaneIndices,
      pendingSettingsMutation: () => _settingsMutationQueue,
      setGlobalNotice: _setGlobalNotice,
      refreshLibrary: _library.refreshLibrary,
      webAdapter: _webView.createHeadlessBatchAdapter(),
    );
  }

  Future<void> setImageModelPreset(String modelId) async {
    final preset = GeminiImageModelPreset.findByModelId(modelId);
    if (_isDisposed || preset == null) return;
    if (_headlessBatch.isRunning) {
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
    _lastGlobalNotice =
        '画像モデルを ${preset.shortLabel} に切り替えました（全$activePaneCount画面）。';
    _safeNotifyListeners();
  }

  Future<void> setImageResolution(ImageResolution resolution) async {
    if (_isDisposed) return;
    if (_headlessBatch.isRunning) {
      _rejectIfBroadcasting('解像度の変更');
      return;
    }
    await mutateSettings((current) {
      final preset = GeminiImageModelPreset.findByModelId(
        isWebViewImageMode ? selectedImageModelId : current.effectiveApiModelId,
      );
      return current.copyWith(
        imageResolution: preset?.normalizeResolution(resolution) ?? resolution,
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
    if (_headlessBatch.isRunning) {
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
    if (_headlessBatch.isRunning) {
      _rejectIfBroadcasting('アスペクト比の変更');
      return;
    }
    final normalized = AppSettings.normalizeAspectRatio(aspectRatio);
    await mutateSettings(
      (current) => current.copyWith(aspectRatio: normalized),
    );
    if (_isDisposed || !isWebViewImageMode) return;
    final label = normalized == 'auto' ? '自動' : normalized;
    await applyRunSettingsToWebviews(actionLabel: 'アスペクト比 ($label)');
  }

  Future<void> onWebPaneLoadCompleted(int paneIndex) =>
      _webView.onWebPaneLoadCompleted(paneIndex);

  Future<bool> applyRunSettingsToPane(int paneIndex, {bool silent = false}) =>
      _webView.applyRunSettingsToPane(paneIndex, silent: silent);

  Future<void> applyRunSettingsToWebviews({
    bool silent = false,
    String? actionLabel,
  }) => _webView.applyRunSettingsToWebviews(
    silent: silent,
    actionLabel: actionLabel,
  );

  Future<void> setBroadcastStagger({bool? enabled, int? intervalMs}) {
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
  }) => WebViewCoordinator.computeBroadcastDelays(
    targets: targets,
    staggerEnabled: staggerEnabled,
    intervalMs: intervalMs,
  );

  static Map<int, int> computeWebviewExtraSubmitDelays({
    required List<int> targets,
    required int Function(int paneIndex) accountForPane,
    int sameAccountGapMs = 1500,
    int crossPaneGapMs = 350,
  }) => WebViewCoordinator.computeWebviewExtraSubmitDelays(
    targets: targets,
    accountForPane: accountForPane,
    sameAccountGapMs: sameAccountGapMs,
    crossPaneGapMs: crossPaneGapMs,
  );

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
    } else if (_referenceImages.length >
        GeminiApiService.maxReferenceImageCount) {
      preflightError =
          '参照画像は最大${GeminiApiService.maxReferenceImageCount}枚までです。';
    }
    if (preflightError != null) {
      _runCoalesced(() {
        for (final paneIndex in targets) {
          _webView.updatePaneState(
            paneIndex,
            (s) => s.copyWith(
              isApiGenerating: false,
              apiError: preflightError,
              lastStatusMessage: 'エラー',
            ),
            notify: false,
          );
        }
        _lastGlobalNotice = preflightError;
        _safeNotifyListeners();
      });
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
      _webView.updatePaneState(
        paneIndex,
        (s) => s.copyWith(
          isApiGenerating: true,
          clearApiError: true,
          lastStatusMessage: delayMs > 0
              ? '待機中 (${(delayMs / 1000).toStringAsFixed(1)}s後)...'
              : '生成中...',
        ),
        notify: false,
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
          final session = await _library.createSession(
            prompt: prompt,
            referenceImagePaths: referencePaths,
            sourceMode: WorkspaceMode.api,
            modelId: modelId,
            aspectRatio: aspectRatio,
          );
          createdSession = session;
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
            _webView.updatePaneState(
              paneIndex,
              (s) => s.copyWith(
                isApiGenerating: false,
                apiError: msg,
                lastStatusMessage: 'エラー',
              ),
              notify: false,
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
          _webView.setPaneStatusMessage(paneIndex, '生成中...');
        },
        onPaneStatusUpdate: (paneIndex, status) {
          if (_isDisposed ||
              paneTokens[paneIndex] != _apiGenerationSeq[paneIndex]) {
            return;
          }
          _webView.setPaneStatusMessage(paneIndex, status);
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
              if (_library.isSessionDeleted(session.id)) {
                if (paneTokens[result.paneIndex] ==
                    _apiGenerationSeq[result.paneIndex]) {
                  _webView.updatePaneState(
                    result.paneIndex,
                    (s) => s.copyWith(
                      isApiGenerating: false,
                      clearApiError: true,
                      lastStatusMessage: 'セッション削除済み',
                    ),
                  );
                }
                return;
              }
              final record = await _library.persistImageBytes(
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
              if (_library.isSessionDeleted(session.id)) {
                _webView.updatePaneState(
                  result.paneIndex,
                  (s) => s.copyWith(
                    isApiGenerating: false,
                    clearApiError: true,
                    lastStatusMessage: 'セッション削除済み',
                  ),
                );
                return;
              }
              successCount++;
              _runCoalesced(() {
                _webView.updatePaneState(
                  result.paneIndex,
                  (s) => s.copyWith(
                    isApiGenerating: false,
                    latestRecord: record,
                    clearApiError: true,
                    lastStatusMessage:
                        '完了 (${(result.durationMs / 1000).toStringAsFixed(1)}s)',
                  ),
                  notify: false,
                );
                _library.recordSavedImage(
                  session.id,
                  record,
                  promoteToLatest: true,
                  notify: true,
                );
              });
            } catch (e) {
              if (_isDisposed ||
                  paneTokens[result.paneIndex] !=
                      _apiGenerationSeq[result.paneIndex]) {
                return;
              }
              _webView.updatePaneState(
                result.paneIndex,
                (s) => s.copyWith(
                  isApiGenerating: false,
                  apiError: '画像保存に失敗しました: $e',
                  lastStatusMessage: '保存エラー',
                ),
              );
            }
          } else {
            _webView.updatePaneState(
              result.paneIndex,
              (s) => s.copyWith(
                isApiGenerating: false,
                apiError: result.errorMessage ?? '不明なエラー',
                lastStatusMessage: 'エラー',
              ),
            );
          }
        },
      );
    } finally {
      for (final paneIndex in targets) {
        if (paneTokens[paneIndex] == _apiGenerationSeq[paneIndex] &&
            paneStates[paneIndex].isApiGenerating) {
          _webView.updatePaneState(
            paneIndex,
            (s) => s.copyWith(
              isApiGenerating: false,
              apiError: '生成処理が中断されました。',
              lastStatusMessage: 'エラー',
            ),
            notify: false,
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
    if (paneStates[paneIndex].isApiGenerating ||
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
          paneStates[paneIndex].isApiGenerating) {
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

  Future<void> refreshLibrary() => _library.refreshLibrary();

  Future<void> _refreshLibraryAfterOperation() async {
    try {
      await _library.refreshLibrary();
    } catch (e) {
      if (_isDisposed) return;
      final notice = _lastGlobalNotice;
      _lastGlobalNotice = notice == null
          ? 'ライブラリの更新に失敗しました: $e'
          : '$notice（ライブラリの更新に失敗しました: $e）';
      _safeNotifyListeners();
    }
  }

  Future<void> setLibraryFilters({
    String? searchQuery,
    WorkspaceMode? modeFilter,
    bool clearModeFilter = false,
    ReviewStatus? statusFilter,
    bool clearStatusFilter = false,
    bool? favoritesOnly,
  }) => _library.setLibraryFilters(
    searchQuery: searchQuery,
    modeFilter: modeFilter,
    clearModeFilter: clearModeFilter,
    statusFilter: statusFilter,
    clearStatusFilter: clearStatusFilter,
    favoritesOnly: favoritesOnly,
  );

  Future<void> updateImageReview({
    required String imageId,
    ReviewStatus? status,
    bool? isFavorite,
    String? note,
  }) => _library.updateImageReview(
    imageId: imageId,
    status: status,
    isFavorite: isFavorite,
    note: note,
  );

  Future<void> deleteSession(String sessionId) =>
      _library.deleteSession(sessionId);

  Future<int> exportSession({
    required GenerationSession session,
    required String targetDirectoryPath,
    required bool pickedOnly,
    bool includeMetadataJson = true,
  }) => _library.exportSessionImages(
    session: session,
    targetDirectoryPath: targetDirectoryPath,
    pickedOnly: pickedOnly,
    includeMetadataJson: includeMetadataJson,
  );

  Future<int> exportSessionToSaf({
    required GenerationSession session,
    required Uri treeUri,
    required bool pickedOnly,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) => _library.exportSessionImagesToSaf(
    session: session,
    treeUri: treeUri,
    pickedOnly: pickedOnly,
    includeMetadataJson: includeMetadataJson,
    safWriter: safWriter,
  );

  Future<void> loadMoreLibrarySessions() => _library.loadMoreSessions();

  Future<List<GenerationSession>> listAllFilteredLibrarySessions() =>
      _library.listAllFilteredSessions();

  Future<int> exportMultipleSessions({
    required List<GenerationSession> sessions,
    required String targetDirectoryPath,
    required bool pickedOnly,
    bool includeMetadataJson = true,
  }) => _library.exportMultipleSessionsImages(
    sessions: sessions,
    targetDirectoryPath: targetDirectoryPath,
    pickedOnly: pickedOnly,
    includeMetadataJson: includeMetadataJson,
  );

  Future<int> exportMultipleSessionsToSaf({
    required List<GenerationSession> sessions,
    required Uri treeUri,
    required bool pickedOnly,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) => _library.exportMultipleSessionsImagesToSaf(
    sessions: sessions,
    treeUri: treeUri,
    pickedOnly: pickedOnly,
    includeMetadataJson: includeMetadataJson,
    safWriter: safWriter,
  );

  Set<String> _protectedSessionIds() {
    final activeWeb = activeWebviewSessionId;
    return activeWeb != null ? {activeWeb} : const {};
  }

  Future<LibraryStorageStats> getLibraryStorageStats() {
    return _library.computeStorageStats(
      protectedSessionIds: _protectedSessionIds(),
    );
  }

  Future<({int deletedImages, int deletedSessions, int freedBytes})>
  purgeRejectedLibraryImages() {
    return _library.purgeRejectedImages(
      protectedSessionIds: _protectedSessionIds(),
    );
  }

  Future<({int deletedFiles, int deletedDirectories, int freedBytes})>
  cleanupOrphanLibraryFiles() {
    return _library.cleanupOrphanFiles(
      protectedSessionIds: _protectedSessionIds(),
    );
  }

  static String _normalizePathForCompare(String filePath) {
    final normalized = p.normalize(File(filePath).absolute.path);
    return (!kIsWeb && Platform.isWindows)
        ? normalized.toLowerCase()
        : normalized;
  }

  AddToReferenceResult addGeneratedImageToReferences(
    GeneratedImageRecord record,
  ) {
    final file = File(record.filePath);
    if (!file.existsSync()) {
      return AddToReferenceResult.missingFile;
    }
    final targetKey = _normalizePathForCompare(record.filePath);
    final existsAlready = _referenceImages.any(
      (r) => _normalizePathForCompare(r.filePath) == targetKey,
    );
    if (existsAlready) {
      return AddToReferenceResult.duplicate;
    }
    if (_referenceImages.length >= GeminiApiService.maxReferenceImageCount) {
      return AddToReferenceResult.limitReached;
    }
    _referenceImages.add(
      ReferenceImageItem(
        filePath: record.filePath,
        fileName: p.basename(record.filePath),
        mimeType: record.mimeType,
      ),
    );
    _safeNotifyListeners();
    return AddToReferenceResult.added;
  }

  Future<SessionRestoreResult?> restoreSessionToWorkspace(
    GenerationSession session,
  ) async {
    if (_isDisposed) return null;
    if (_rejectIfBroadcasting('過去セッションの復元')) return null;

    final restoredRefs = <ReferenceImageItem>[];
    final seenKeys = <String>{};
    var skippedMissing = 0;

    for (final rawPath in session.referenceImagePaths) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty) continue;
      final file = File(trimmed);
      if (!file.existsSync()) {
        skippedMissing++;
        continue;
      }
      final ext = p.extension(trimmed).toLowerCase();
      if (ext == '.svg' || ext == '.svgz') {
        skippedMissing++;
        continue;
      }
      final key = _normalizePathForCompare(trimmed);
      if (!seenKeys.add(key)) continue;
      if (restoredRefs.length < GeminiApiService.maxReferenceImageCount) {
        restoredRefs.add(
          ReferenceImageItem(
            filePath: trimmed,
            fileName: p.basename(trimmed),
            mimeType: ReferenceImageItem.inferMimeType(trimmed),
          ),
        );
      }
    }

    final normalizedRatio = AppSettings.normalizeAspectRatio(
      session.aspectRatio,
    );
    final preset = GeminiImageModelPreset.findByModelId(session.modelId);
    final normalizedSessionModel = AppSettings.normalizeModelId(
      session.modelId,
    );
    final isWebSentinel =
        normalizedSessionModel.isEmpty ||
        normalizedSessionModel == 'ai-studio-web';

    await mutateSettings((current) {
      var next = current.copyWith(aspectRatio: normalizedRatio);
      if (preset != null) {
        next = next.copyWith(
          apiModelId: preset.id,
          customApiModelId: '',
          aiStudioImageUrl: AppSettings.aiStudioImageUrlForModel(
            current.aiStudioImageUrl,
            preset.id,
          ),
          imageResolution: preset.normalizeResolution(current.imageResolution),
          thinkingLevel: preset.normalizeThinkingLevel(current.thinkingLevel),
        );
      } else if (!isWebSentinel &&
          AppSettings.isValidModelId(normalizedSessionModel)) {
        next = next.copyWith(customApiModelId: normalizedSessionModel);
      }
      return next;
    });
    if (_isDisposed) return null;

    if (_mode != session.sourceMode) {
      setMode(session.sourceMode);
    }
    if (session.sourceMode == WorkspaceMode.webview &&
        _webViewContentMode != WebViewContentMode.image) {
      await setWebViewContentMode(WebViewContentMode.image);
      if (_isDisposed) return null;
    }

    _referenceImages
      ..clear()
      ..addAll(restoredRefs);
    _lastRestoredPrompt = session.prompt;
    _promptRestoreSeq++;
    _workspaceNavigationSeq++;

    final message = skippedMissing > 0
        ? 'セッションをワークスペースへ復元しました（移動・削除済みの参照画像 $skippedMissing 枚をスキップしました）。'
        : 'セッションをワークスペースへ復元しました。';
    _lastGlobalNotice = message;
    _safeNotifyListeners();

    return SessionRestoreResult(
      restoredReferenceCount: restoredRefs.length,
      skippedMissingReferenceCount: skippedMissing,
      message: message,
    );
  }

  Future<void> copyGeneratedImageToClipboard(GeneratedImageRecord record) {
    return _imagePlatformActions.copyImageFileToClipboard(record.filePath);
  }

  Future<void> shareGeneratedImage(
    GeneratedImageRecord record, {
    String? promptText,
  }) {
    return _imagePlatformActions.shareImageFile(
      record.filePath,
      mimeType: record.mimeType,
      text: promptText,
    );
  }

  Future<void> copyOrShareGeneratedImage(
    GeneratedImageRecord record, {
    String? promptText,
  }) {
    if (_imagePlatformActions.usesShareSheet) {
      return shareGeneratedImage(record, promptText: promptText);
    }
    return copyGeneratedImageToClipboard(record);
  }
}
