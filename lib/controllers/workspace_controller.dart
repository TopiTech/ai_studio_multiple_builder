import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/api_cost_models.dart';
import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../models/prompt_models.dart';
import '../services/ai_studio_js_bridge.dart';
import '../services/gemini_api_service.dart';
import '../services/image_platform_actions.dart';
import '../services/library_repository.dart';
import '../services/settings_service.dart';
import '../services/webview_profile_manager.dart';
import '../utils/prompt_variation_utils.dart';
import '../widgets/ui_helpers.dart';
import 'api_batch_controller.dart';
import 'headless_batch_controller.dart';
import 'library_controller.dart';
import 'webview_coordinator.dart';

export '../models/api_cost_models.dart';
export '../models/prompt_models.dart';
export '../services/image_platform_actions.dart'
    show ImagePlatformActionKind, ImagePlatformActions, SaveFileLauncher;
export '../services/library_repository.dart' show LibraryStorageStats;
export '../utils/prompt_variation_utils.dart';
export 'api_batch_controller.dart';
export 'headless_batch_controller.dart';
export 'library_controller.dart';
export 'webview_coordinator.dart';

enum AddToReferenceResult {
  added,
  duplicate,
  limitReached,
  missingFile,
  busy,
}

class SessionRestoreResult {
  const SessionRestoreResult({
    required this.restoredReferenceCount,
    required this.skippedMissingReferenceCount,
    required this.message,
    this.skippedLimitReferenceCount = 0,
  });

  final int restoredReferenceCount;
  final int skippedMissingReferenceCount;
  final int skippedLimitReferenceCount;
  final String message;
}

class WorkspaceController extends ChangeNotifier {
  WorkspaceController({
    required SettingsService settingsService,
    required LibraryRepository libraryRepository,
    required GeminiApiService geminiApiService,
    WebViewProfileManager? profileManager,
    ImagePlatformActions? imagePlatformActions,
    Directory Function()? tempDirectoryProvider,
    int libraryPageSize = LibraryController.defaultPageSize,
  }) : this._(
         settingsService,
         libraryRepository,
         geminiApiService,
         profileManager ?? WebViewProfileManager(),
         profileManager == null,
         imagePlatformActions ?? ImagePlatformActions(),
         tempDirectoryProvider,
         libraryPageSize,
       );

  WorkspaceController._(
    this._settingsService,
    this._libraryRepository,
    this._geminiApiService,
    this._profileManager,
    this._ownsProfileManager,
    this._imagePlatformActions,
    this._tempDirectoryProvider,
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
      onRejectedImagesPurged: (deletedImageIds) {
        _webView.clearRejectedLatestRecords(deletedImageIds: deletedImageIds);
      },
      runCoalesced: _runCoalesced,
    );
    _headlessBatch = HeadlessBatchController();
    _apiBatch = ApiBatchController();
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
      isBroadcasting: () =>
          (_isBroadcasting && !_isBroadcastWaitingSettings) ||
          (_isHeadlessPreStarting && !_isHeadlessWaitingSettings) ||
          _isOptimizingPrompt,
      rejectIfBroadcasting: _rejectIfBroadcasting,
      setGlobalNotice: _setGlobalNotice,
      delayCancellable: _delayCancellable,
    );

    _library.addListener(_onSubControllerChanged);
    _headlessBatch.addListener(_onSubControllerChanged);
    _apiBatch.addListener(_onSubControllerChanged);
    _webView.addListener(_onSubControllerChanged);
  }

  final SettingsService _settingsService;
  final LibraryRepository _libraryRepository;
  final GeminiApiService _geminiApiService;
  final WebViewProfileManager _profileManager;
  final bool _ownsProfileManager;
  final ImagePlatformActions _imagePlatformActions;
  final Directory Function()? _tempDirectoryProvider;
  static const Uuid _clipboardUuid = Uuid();
  final Set<String> _managedTempRefPaths = {};
  final Map<String, int> _inUseTempRefCounts = {};
  final Set<String> _activeApiSessionIds = {};
  bool _isPastingClipboard = false;

  ImagePlatformActions get imagePlatformActions => _imagePlatformActions;

  List<PromptTemplate> _promptTemplates = const [];
  int _promptTemplatesReadSeq = 0;
  int _promptTemplatesMutationSeq = 0;
  List<PromptTemplate> get promptTemplates =>
      List.unmodifiable(_promptTemplates);

  List<PromptHistoryEntry> _promptHistory = const [];
  int _promptHistorySeq = 0;
  int _promptHistoryMutationSeq = 0;
  List<PromptHistoryEntry> get promptHistory =>
      List.unmodifiable(_promptHistory);

  bool _promptVariationMode = false;
  bool get promptVariationMode => _promptVariationMode;

  int _promptRestoreSeq = 0;
  int get promptRestoreSeq => _promptRestoreSeq;

  String _lastRestoredPrompt = '';
  String get lastRestoredPrompt => _lastRestoredPrompt;

  int _workspaceNavigationSeq = 0;
  int get workspaceNavigationSeq => _workspaceNavigationSeq;

  late final LibraryController _library;
  late final HeadlessBatchController _headlessBatch;
  late final ApiBatchController _apiBatch;
  late final WebViewCoordinator _webView;

  /// Fine-grained [Listenable] controllers for selective UI subscriptions.
  LibraryController get library => _library;
  HeadlessBatchController get headlessBatch => _headlessBatch;
  ApiBatchController get apiBatch => _apiBatch;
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

  AppSettings _settings = AppSettings.forCurrentPlatform();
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
      _mode == WorkspaceMode.webview &&
      _webViewContentMode == WebViewContentMode.image &&
      (_settings.autoCaptureWebviewImages || _headlessBatch.isRunning);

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
  bool _isBroadcastWaitingSettings = false;
  bool get isBroadcasting => _isBroadcasting;
  bool _isOptimizingPrompt = false;
  bool get isOptimizingPrompt => _isOptimizingPrompt;
  bool _isHeadlessPreStarting = false;
  bool _isHeadlessWaitingSettings = false;
  int _restoreSessionSeq = 0;
  int? _preStartHeadlessTargetCount;
  bool _headlessStartCancelRequested = false;
  GeminiUsageMetadata? _lastApiUsageMetadata;
  /// Token usage metadata returned by the most recent completed Gemini API image generation response, if present.
  GeminiUsageMetadata? get lastApiUsageMetadata => _lastApiUsageMetadata;
  Future<void>? _broadcastCompletion;
  GeminiCancelToken? _activeApiBatchCancelToken;
  GeminiCancelToken? _activePromptOptimizationCancelToken;
  final Map<int, GeminiCancelToken> _activePaneCancelTokens = {};

  bool get _isHeadlessBusy =>
      _isHeadlessPreStarting ||
      _headlessBatch.isRunning ||
      _headlessBatch.isStarting ||
      _headlessBatch.isCleaningUp;

  bool get isAnyBatchOrBroadcastRunning =>
      _isBroadcasting ||
      _isOptimizingPrompt ||
      _isHeadlessBusy ||
      _apiBatch.isRunning ||
      _apiBatch.isStarting;

  bool get hasActiveApiGeneration =>
      _apiBatch.isRunning ||
      _apiBatch.isStarting ||
      _activePaneCancelTokens.isNotEmpty ||
      _pendingSingleRegeneratePanes.isNotEmpty ||
      paneStates.any((s) => s.isApiGenerating);

  bool get canCancelApiGeneration =>
      _mode == WorkspaceMode.api &&
      (_isBroadcasting ||
          _isOptimizingPrompt ||
          _activePaneCancelTokens.isNotEmpty ||
          _apiBatch.isRunning ||
          _apiBatch.isStarting);

  bool isPaneApiCancellable(int paneIndex) =>
      _activePaneCancelTokens[paneIndex] != null &&
      !_activePaneCancelTokens[paneIndex]!.isCancelled;

  static const int minHeadlessAutoBatchTarget =
      HeadlessBatchController.minTargetCount;
  static const int maxHeadlessAutoBatchTarget =
      HeadlessBatchController.maxTargetCount;
  static const List<int> headlessAutoBatchPresets =
      HeadlessBatchController.presets;

  bool get isHeadlessAutoBatchRunning =>
      _isHeadlessPreStarting ||
      _headlessBatch.isRunning ||
      _headlessBatch.isStarting;
  bool get headlessAutoBatchStopRequested =>
      _headlessBatch.stopRequested || _headlessStartCancelRequested;
  int get headlessAutoBatchTargetCount => _headlessBatch.isRunning
      ? _headlessBatch.targetCount
      : (_preStartHeadlessTargetCount ?? _headlessBatch.targetCount);
  int get headlessAutoBatchGeneratedCount => _headlessBatch.generatedCount;
  int get headlessAutoBatchRound => _headlessBatch.round;

  bool get isApiAutoBatchRunning => _apiBatch.isRunning;
  bool get isApiAutoBatchStarting => _apiBatch.isStarting;
  bool get apiAutoBatchStopRequested => _apiBatch.stopRequested;
  int get apiAutoBatchTargetCount => _apiBatch.targetCount;
  double? get apiAutoBatchMaxCostUsd => _apiBatch.maxCostUsd;
  int get apiAutoBatchGeneratedCount => _apiBatch.generatedCount;
  double get apiAutoBatchSpentUsd => _apiBatch.spentUsd;
  int get apiAutoBatchRound => _apiBatch.round;

  bool get isSyncingWebviewSettings => _webView.isSyncingSettings;
  String? get activeWebviewSessionId => _webView.activeSessionId;
  CapturedImageEvent? get latestCapturedImage => _webView.latestCapturedImage;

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
  int _latestSettingsMutationSeq = 0;
  int _activeSettingsMutationSeq = 0;
  int? _headlessSettingsLockFromSeq;
  int? _runSettingsLockFromSeq;

  bool get _isBlockedByRunForCurrentSettingsMutation {
    final barrier = _runSettingsLockFromSeq;
    final allowedBeforeBarrier =
        barrier != null && _activeSettingsMutationSeq < barrier;
    if (allowedBeforeBarrier &&
        (_isBroadcastWaitingSettings ||
            _isHeadlessWaitingSettings ||
            (_apiBatch.isStarting && !_apiBatch.isRunning))) {
      return false;
    }
    return isAnyBatchOrBroadcastRunning || hasActiveApiGeneration;
  }
  final Set<Timer> _activeTimers = {};
  final Set<void Function()> _cancelWaiters = {};

  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;
  bool _modeMutatedBeforeInit = false;
  bool _webViewContentModeMutatedBeforeInit = false;
  bool _layoutMutatedBeforeInit = false;

  bool _isDisposed = false;

  void _safeNotifyListeners() {
    if (_isDisposed) return;
    if (_coalesceDepth > 0) {
      _coalescedDirty = true;
      return;
    }
    notifyListeners();
  }

  /// Stops active batches, cancels in-flight HTTP requests and timers, and
  /// removes managed temporary reference files before platform exit cleanup
  /// closes the database and WebView environments. Safe while listeners are
  /// still mounted (does not dispose the [ChangeNotifier]).
  Future<void> prepareForExit() async {
    if (_isDisposed) return;
    _activeApiBatchCancelToken?.cancel();
    _activeApiBatchCancelToken = null;
    _activePromptOptimizationCancelToken?.cancel();
    _activePromptOptimizationCancelToken = null;
    for (final token in _activePaneCancelTokens.values.toList()) {
      token.cancel();
    }
    _activePaneCancelTokens.clear();
    for (final timer in _activeTimers.toList()) {
      timer.cancel();
    }
    _activeTimers.clear();
    for (final cancel in _cancelWaiters.toList()) {
      cancel();
    }
    _cancelWaiters.clear();
    if (_isHeadlessPreStarting ||
        _headlessBatch.isRunning ||
        _headlessBatch.isStarting) {
      stopHeadlessAutoBatch();
    }
    if (_apiBatch.isRunning || _apiBatch.isStarting) {
      stopApiAutoBatch();
    }
    _activeApiSessionIds.clear();
    _inUseTempRefCounts.clear();
    final tempPathsToDelete = _managedTempRefPaths.toList();
    _referenceImages.clear();
    await _cleanupUnreferencedTempFilesAsync(tempPathsToDelete);
  }

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _library.removeListener(_onSubControllerChanged);
    _headlessBatch.removeListener(_onSubControllerChanged);
    _apiBatch.removeListener(_onSubControllerChanged);
    _webView.removeListener(_onSubControllerChanged);
    _activeApiBatchCancelToken?.cancel();
    _activeApiBatchCancelToken = null;
    _activePromptOptimizationCancelToken?.cancel();
    _activePromptOptimizationCancelToken = null;
    for (final token in _activePaneCancelTokens.values.toList()) {
      token.cancel();
    }
    _activePaneCancelTokens.clear();
    for (final timer in _activeTimers.toList()) {
      timer.cancel();
    }
    _activeTimers.clear();
    for (final cancel in _cancelWaiters.toList()) {
      cancel();
    }
    _cancelWaiters.clear();
    _headlessBatch.dispose();
    _apiBatch.dispose();
    _webView.dispose();
    _library.dispose();
    _geminiApiService.dispose();
    _activeApiSessionIds.clear();
    _inUseTempRefCounts.clear();
    final tempPathsToDelete = _managedTempRefPaths.toList();
    _referenceImages.clear();
    _cleanupUnreferencedTempFiles(tempPathsToDelete);
    if (_ownsProfileManager) {
      final profileDisposal = _profileManager.dispose();
      unawaited(
        profileDisposal.catchError((Object error, StackTrace stackTrace) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'ai_studio_multiple_builder',
              context: ErrorDescription('disposing the WebView environment'),
            ),
          );
        }),
      );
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
    final initAtEnqueue = _initializingFuture;
    final broadcastAtEnqueue = _broadcastCompletion;
    final seq = ++_latestSettingsMutationSeq;
    Future<T> runAfterBroadcast() async {
      if (initAtEnqueue != null) {
        try {
          await initAtEnqueue;
        } catch (_) {}
      }
      if (broadcastAtEnqueue != null) {
        try {
          await broadcastAtEnqueue;
        } catch (_) {}
      }
      _activeSettingsMutationSeq = seq;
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
    if (_isDisposed) return Future<void>.value();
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
      _settings = AppSettings.forCurrentPlatform();
      _lastGlobalNotice = '設定の読み込みに失敗したため初期設定を使用します: $e';
    }
    if (_isDisposed) return;

    if (_profileManager.supportsMultiAccount &&
        _profileManager.environmentForAccount(0) == null &&
        _profileManager.lastInitError != null) {
      _lastGlobalNotice ??=
          'WebView2 環境の初期化に問題が発生しました: ${_profileManager.lastInitError}';
    }

    final envCheck = await _ensureSecondaryEnvironmentsForSettings(_settings);
    if (_isDisposed) return;
    final correctedAccountMode =
        envCheck.settings != _settings || envCheck.changed;
    if (correctedAccountMode) {
      _settings = envCheck.settings;
    }
    if (envCheck.notice != null) {
      _lastGlobalNotice = envCheck.notice;
    }
    if (correctedAccountMode) {
      try {
        await _settingsService.save(_settings);
      } catch (e) {
        if (_isDisposed) return;
        final notice = _lastGlobalNotice;
        _lastGlobalNotice = notice == null
            ? 'アカウント設定の補正を保存できませんでした: $e'
            : '$notice（設定の補正を保存できませんでした: $e）';
      }
      if (_isDisposed) return;
    }
    if (!_modeMutatedBeforeInit) {
      _mode = _settings.defaultMode;
    }
    if (!_webViewContentModeMutatedBeforeInit) {
      _webViewContentMode = _settings.defaultWebViewContentMode;
    }
    if (!_layoutMutatedBeforeInit) {
      _layout = _settings.defaultLayout;
    }
    _ensureVisibleTargetPaneSelected();
    try {
      await _library.refreshLibrary();
    } catch (e) {
      _lastGlobalNotice ??= 'ライブラリの読み込みに失敗しました: $e';
    }
    if (_isDisposed) return;
    try {
      await refreshPromptLibrary();
    } catch (e) {
      debugPrint(
        'refreshPromptLibrary failed during initialize: ${e.runtimeType}',
      );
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

  Future<void> _applySettingsUpdate(
    AppSettings updated, {
    WorkspaceMode? modeOverride,
    WebViewContentMode? webViewContentModeOverride,
    void Function()? onPersisted,
  }) async {
    if (_isDisposed) return;
    final modeSnapshot = modeOverride ?? _mode;
    final contentModeSnapshot =
        webViewContentModeOverride ?? _webViewContentMode;
    final isWebViewImageSnapshot =
        modeSnapshot == WorkspaceMode.webview &&
        contentModeSnapshot == WebViewContentMode.image;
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
      paneGenerationOverrides: AppSettings.normalizePaneGenerationOverrides(
        updated.paneGenerationOverrides,
      ),
      promptOptimizationModelId: AppSettings.normalizePromptOptimizationModelId(
        updated.promptOptimizationModelId,
      ),
    );
    final effectiveApiModel = safeCustomModelId.isNotEmpty
        ? safeCustomModelId
        : baseNormalized.apiModelId;
    final webViewUrlModel = AppSettings.imageModelIdFromUrl(
      baseNormalized.aiStudioImageUrl,
    );
    final GeminiImageModelPreset? presetForSettings = switch (modeSnapshot) {
      WorkspaceMode.api => GeminiImageModelPreset.findByModelId(
        effectiveApiModel,
      ),
      WorkspaceMode.webview =>
        isWebViewImageSnapshot && webViewUrlModel != null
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
    var normalized = resolutionNormalized;
    String? pendingNotice;
    if (resolutionNormalized.webViewAccountMode.isMultiAccount) {
      final envResult = await _ensureSecondaryEnvironmentsForSettings(
        resolutionNormalized,
      );
      if (_isDisposed) return;
      normalized = envResult.settings;
      pendingNotice = envResult.notice;
    }

    final uaChanged =
        _settings.effectiveUserAgent != normalized.effectiveUserAgent;
    final activeUrlChanged =
        _settings.aiStudioUrlForMode(contentModeSnapshot) !=
        normalized.aiStudioUrlForMode(contentModeSnapshot);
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
    final lockFromSeq = _headlessSettingsLockFromSeq;
    final headlessLocked =
        _headlessBatch.isRunning ||
        _headlessBatch.isCleaningUp ||
        ((_headlessBatch.isStarting || _isHeadlessPreStarting) &&
            (lockFromSeq == null || _activeSettingsMutationSeq >= lockFromSeq));
    if (headlessLocked &&
        (uaChanged ||
            activeUrlChanged ||
            paneAccountChanged ||
            accountModeChanged ||
            headlessChanged)) {
      throw StateError(
        'ヘッドレス自動生成中は WebView 接続設定（URL / User-Agent / アカウント）とヘッドレスモードを変更できません。停止後にもう一度お試しください。',
      );
    }
    final apiBatchLocked = _apiBatch.isRunning || _apiBatch.isStarting;
    if (apiBatchLocked &&
        (_settings.apiModelId != normalized.apiModelId ||
            _settings.customApiModelId != normalized.customApiModelId ||
            _settings.aspectRatio != normalized.aspectRatio ||
            _settings.imageResolution != normalized.imageResolution ||
            _settings.thinkingLevel != normalized.thinkingLevel ||
            _settings.apiSystemInstruction != normalized.apiSystemInstruction ||
            _settings.apiTemperature != normalized.apiTemperature ||
            _settings.autoResizeReferenceImages !=
                normalized.autoResizeReferenceImages ||
            _settings.geminiApiKey != normalized.geminiApiKey ||
            !listEquals(
              _settings.paneGenerationOverrides,
              normalized.paneGenerationOverrides,
            ))) {
      throw StateError(
        'API 連続生成中はモデル・アスペクト比・解像度・思考強度・詳細パラメータ・API キー・個別設定を変更できません。停止後にもう一度お試しください。',
      );
    }

    await _settingsService.save(normalized);
    if (_isDisposed) return;

    final previous = _settings;
    final previousActiveCount = activePaneCount;
    _settings = normalized;
    if (onPersisted != null) {
      onPersisted();
    }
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
        previous.aiStudioUrlForMode(contentModeSnapshot) !=
        normalized.aiStudioUrlForMode(contentModeSnapshot);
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
        modeSnapshot == WorkspaceMode.webview &&
        _mode == WorkspaceMode.webview &&
        _webViewContentMode == contentModeSnapshot &&
        !headlessLocked) {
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
    if (!isAnyBatchOrBroadcastRunning && !hasActiveApiGeneration) {
      return false;
    }
    _lastGlobalNotice = _isHeadlessBusy
        ? 'ヘッドレス自動生成中は$actionLabelはできません。停止後にもう一度お試しください。'
        : ((_apiBatch.isRunning || _apiBatch.isStarting)
              ? 'API 連続生成中は$actionLabelはできません。停止後にもう一度お試しください。'
              : (_isBroadcasting
                    ? '一斉送信中は$actionLabelはできません。完了後にもう一度お試しください。'
                    : 'Gemini API 生成中は$actionLabelはできません。完了後にもう一度お試しください。'));
    _safeNotifyListeners();
    return true;
  }

  Future<({AppSettings settings, String? notice, bool changed})>
  _ensureSecondaryEnvironmentsForSettings(AppSettings candidate) async {
    if (!candidate.webViewAccountMode.isMultiAccount) {
      return (settings: candidate, notice: null, changed: false);
    }
    if (!_profileManager.supportsMultiAccount) {
      return (
        settings: candidate.copyWith(
          webViewAccountMode: WebViewAccountMode.single,
        ),
        notice: '複数アカウント同時ログイン（セッション分離）は Windows 版 WebView2 で利用できます。',
        changed: true,
      );
    }
    final neededAccounts = <int>{
      for (var i = 0; i < 4; i++) candidate.accountIndexForPane(i),
    }..remove(0);
    if (neededAccounts.isEmpty) {
      neededAccounts.add(1);
    }
    final failedAccounts = <int>{};
    for (final acct in neededAccounts) {
      final env = await _profileManager.ensureEnvironment(acct);
      if (_isDisposed) {
        return (settings: candidate, notice: null, changed: false);
      }
      if (env == null) {
        failedAccounts.add(acct);
      }
    }
    if (failedAccounts.isEmpty) {
      return (settings: candidate, notice: null, changed: false);
    }
    if (failedAccounts.contains(1) &&
        candidate.webViewAccountMode == WebViewAccountMode.dual) {
      return (
        settings: candidate.copyWith(
          webViewAccountMode: WebViewAccountMode.single,
        ),
        notice:
            'アカウント2用の WebView2 プロファイル初期化に失敗したため、1アカウント共有モードで起動しました。',
        changed: true,
      );
    }
    final sanitizedAssignments = candidate.paneAccountAssignments
        .map((acct) => failedAccounts.contains(acct) ? 0 : acct)
        .toList(growable: false);
    final anyNonZeroRemaining = sanitizedAssignments.any((a) => a > 0);
    final failedLabels =
        failedAccounts.map((a) => 'アカウント${a + 1}').toList()..sort();
    if (!anyNonZeroRemaining) {
      return (
        settings: candidate.copyWith(
          webViewAccountMode: WebViewAccountMode.single,
          paneAccountAssignments: sanitizedAssignments,
        ),
        notice:
            '${failedLabels.join(' / ')} の WebView2 プロファイル初期化に失敗したため、1アカウント共有モードに切り替えました。',
        changed: true,
      );
    }
    return (
      settings: candidate.copyWith(paneAccountAssignments: sanitizedAssignments),
      notice:
          '${failedLabels.join(' / ')} の WebView2 プロファイル初期化に失敗したため、該当画面をアカウント1に戻しました。',
      changed: true,
    );
  }

  Future<void> setWebViewAccountMode(WebViewAccountMode accountMode) {
    if (_isDisposed) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('アカウントモードの切替');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('アカウントモードの切替');
        return;
      }
      if (accountMode.isMultiAccount && !_profileManager.supportsMultiAccount) {
        _lastGlobalNotice =
            '複数アカウント同時ログイン（セッション分離）は Windows 版 WebView2 で利用できます。';
        _safeNotifyListeners();
        return;
      }
      if (_settings.webViewAccountMode == accountMode) return;

      var targetCandidate = _settings.copyWith(webViewAccountMode: accountMode);
      if (accountMode == WebViewAccountMode.multi) {
        final distinct = <int>{
          for (var i = 0; i < 4; i++) targetCandidate.accountIndexForPane(i),
        };
        if (distinct.length <= 2) {
          targetCandidate = targetCandidate.copyWith(
            paneAccountAssignments:
                AppSettings.defaultMultiAccountPaneAssignments,
          );
        }
      }

      String? envNotice;
      if (accountMode.isMultiAccount) {
        final envResult = await _ensureSecondaryEnvironmentsForSettings(
          targetCandidate,
        );
        if (_isDisposed) return;
        if (envResult.settings.webViewAccountMode != accountMode) {
          _lastGlobalNotice =
              envResult.notice ?? 'WebView2 プロファイルの初期化に失敗しました。';
          _safeNotifyListeners();
          return;
        }
        targetCandidate = envResult.settings;
        envNotice = envResult.notice;
      }

      final previous = _settings;
      await _settingsService.save(targetCandidate);
      if (_isDisposed) return;
      _settings = targetCandidate;
      _webView.resetChangedAccountPanes(previous, targetCandidate);
      final modeNotice = switch (accountMode) {
        WebViewAccountMode.single =>
          '1アカウント共有モードに切り替えました。全画面で同じアカウントを使用します。',
        WebViewAccountMode.dual =>
          '2アカウント同時ログインモードに切り替えました。各画面のバッジからアカウント1/2を切り替えられます。',
        WebViewAccountMode.multi =>
          '最大4アカウント同時ログインモードに切り替えました。各画面のバッジからアカウント1〜4を切り替えられます。',
      };
      _lastGlobalNotice = envNotice == null
          ? modeNotice
          : '$modeNotice（$envNotice）';
      _safeNotifyListeners();
    });
  }

  Future<void> togglePaneAccount(int paneIndex) {
    if (_isDisposed) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('アカウント切替');
      return Future<void>.value();
    }
    if (!_isValidPaneIndex(paneIndex)) {
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('アカウント切替');
        return;
      }
      if (!_settings.webViewAccountMode.isMultiAccount) return;
      final maxCount = _settings.webViewAccountMode.maxAccountCount;
      final current = _settings.accountIndexForPane(paneIndex);
      final nextAccount = (current + 1) % maxCount;
      await _setPaneAccountUnqueued(paneIndex, nextAccount);
    });
  }

  Future<void> setPaneAccount(int paneIndex, int accountIndex) {
    if (_isDisposed) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('アカウント切替');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(
      () => _setPaneAccountUnqueued(paneIndex, accountIndex),
    );
  }

  Future<void> _setPaneAccountUnqueued(int paneIndex, int accountIndex) async {
    if (_isDisposed) return;
    if (_isBlockedByRunForCurrentSettingsMutation) {
      _rejectIfBroadcasting('アカウント切替');
      return;
    }
    if (!_settings.webViewAccountMode.isMultiAccount) return;
    if (!_isValidPaneIndex(paneIndex)) return;
    final maxIdx = _settings.webViewAccountMode.maxAccountCount - 1;
    final nextAccount = accountIndex.clamp(0, maxIdx);
    final nextAssignments = AppSettings.normalizePaneAccountAssignments(
      _settings.paneAccountAssignments,
    ).toList();
    if (nextAssignments[paneIndex] == nextAccount) return;

    if (nextAccount > 0) {
      final env = await _profileManager.ensureEnvironment(nextAccount);
      if (_isDisposed) return;
      if (env == null) {
        _lastGlobalNotice =
            'アカウント${nextAccount + 1}用の WebView2 プロファイル初期化に失敗しました。';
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
  }

  Future<void> setPaneAccountAssignments(List<int> assignments) {
    if (_isDisposed) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('アカウント配置の変更');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('アカウント配置の変更');
        return;
      }
      if (assignments.length != 4) return;
      final normalized = AppSettings.normalizePaneAccountAssignments(
        assignments,
      );
      var nextMode = _settings.webViewAccountMode;
      if (normalized.any((a) => a >= 2) &&
          nextMode != WebViewAccountMode.multi) {
        nextMode = WebViewAccountMode.multi;
      } else if (nextMode == WebViewAccountMode.single &&
          normalized.any((a) => a > 0)) {
        nextMode = WebViewAccountMode.dual;
      }
      final candidate = _settings.copyWith(
        webViewAccountMode: nextMode,
        paneAccountAssignments: normalized,
      );
      final envResult = await _ensureSecondaryEnvironmentsForSettings(
        candidate,
      );
      if (_isDisposed) return;
      final previous = _settings;
      await _settingsService.save(envResult.settings);
      if (_isDisposed) return;
      _settings = envResult.settings;
      if (envResult.notice != null) {
        _lastGlobalNotice = envResult.notice;
      }
      _webView.resetChangedAccountPanes(previous, envResult.settings);
      _safeNotifyListeners();
    });
  }

  Future<void> _syncObserversAfterModeChange() async {
    if (_isDisposed) return;
    try {
      await _webView.reinstallObserversOnInitializedPanes();
    } catch (e) {
      debugPrint(
        'reinstallObserversOnInitializedPanes failed: ${e.runtimeType}',
      );
    }
  }

  void setMode(WorkspaceMode mode) {
    if (_isDisposed) return;
    if (_mode == mode) return;
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _lastGlobalNotice = _isHeadlessBusy
          ? 'ヘッドレス自動生成中は WebView / API モードを切り替えられません。'
          : ((_apiBatch.isRunning || _apiBatch.isStarting)
                ? 'API 連続生成中は WebView / API モードを切り替えられません。'
                : (_isBroadcasting
                      ? '一斉送信中は WebView / API モードを切り替えられません。'
                      : 'Gemini API 生成中は WebView / API モードを切り替えられません。'));
      _safeNotifyListeners();
      return;
    }
    final previousActiveCount = activePaneCount;
    _mode = mode;
    if (!_isInitialized) {
      _modeMutatedBeforeInit = true;
    }
    if (mode != WorkspaceMode.webview) {
      _webView.cancelPendingSettingsSync();
    }
    if (activePaneCount < previousActiveCount || activePaneCount == 1) {
      _ensureVisibleTargetPaneSelected();
    } else {
      _clampFocusedPaneToActiveCount();
    }
    _safeNotifyListeners();
    if (mode == WorkspaceMode.webview) {
      safeUnawaited(_syncObserversAfterModeChange());
    }
  }

  Future<void> setWebViewContentMode(WebViewContentMode nextMode) async {
    if (_isDisposed) return;
    if (_webViewContentMode == nextMode) return;
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _lastGlobalNotice = _isHeadlessBusy
          ? 'ヘッドレス自動生成中はテキスト/画像モードを切り替えられません。'
          : ((_apiBatch.isRunning || _apiBatch.isStarting)
                ? 'API 連続生成中はテキスト/画像モードを切り替えられません。'
                : (_isBroadcasting
                      ? '一斉送信中はテキスト/画像モードを切り替えられません。'
                      : 'Gemini API 生成中はテキスト/画像モードを切り替えられません。'));
      _safeNotifyListeners();
      return;
    }
    final seq = ++_webViewContentModeSeq;
    _webViewContentMode = nextMode;
    if (!_isInitialized) {
      _webViewContentModeMutatedBeforeInit = true;
    }
    await _webView.navigateForContentModeSwitch(
      nextMode: nextMode,
      contentModeSeq: seq,
      currentContentModeSeq: () => _webViewContentModeSeq,
    );
  }

  void setLayout(PaneLayout layout) {
    if (_isDisposed) return;
    if (_layout == layout) return;
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _lastGlobalNotice = _isHeadlessBusy
          ? 'ヘッドレス自動生成中は画面レイアウトを変更できません。'
          : ((_apiBatch.isRunning || _apiBatch.isStarting)
                ? 'API 連続生成中は画面レイアウトを変更できません。'
                : (_isBroadcasting
                      ? '一斉送信中は画面レイアウトを変更できません。'
                      : 'Gemini API 生成中は画面レイアウトを変更できません。'));
      _safeNotifyListeners();
      return;
    }
    _layout = layout;
    if (!_isInitialized) {
      _layoutMutatedBeforeInit = true;
    }
    _ensureVisibleTargetPaneSelected();
    _safeNotifyListeners();
  }

  void setFocusedPaneIndex(int index) {
    if (_isDisposed) return;
    if (index < 0 || index >= activePaneCount) return;
    _focusedPaneIndex = index;
    _safeNotifyListeners();
  }

  void toggleForceGridOnCompact() {
    if (_isDisposed) return;
    if (isAnyBatchOrBroadcastRunning) {
      _rejectIfBroadcasting('表示形式の切替');
      return;
    }
    _forceGridOnCompact = !_forceGridOnCompact;
    _safeNotifyListeners();
  }

  void toggleTargetPane(int index) {
    if (_isDisposed || isAnyBatchOrBroadcastRunning) return;
    if (index < 0 || index >= 4) return;
    _targetPanes[index] = !_targetPanes[index];
    _safeNotifyListeners();
  }

  int addReferenceImages(List<ReferenceImageItem> items) {
    if (_isDisposed) return 0;
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('参照画像の追加');
      return 0;
    }
    final existingPaths = _referenceImages
        .map((e) => _normalizePathForCompare(e.filePath))
        .toSet();
    var added = 0;
    for (final item in items) {
      if (_referenceImages.length >= GeminiApiService.maxReferenceImageCount) {
        break;
      }
      final normalizedPath = _normalizePathForCompare(item.filePath);
      if (!existingPaths.contains(normalizedPath)) {
        _referenceImages.add(item);
        existingPaths.add(normalizedPath);
        added++;
      }
    }
    if (added > 0) {
      _safeNotifyListeners();
    }
    return added;
  }

  void removeReferenceImageAt(int index) {
    if (_isDisposed) return;
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('参照画像の削除');
      return;
    }
    if (index < 0 || index >= _referenceImages.length) return;
    final removed = _referenceImages.removeAt(index);
    _cleanupUnreferencedTempFiles([removed.filePath]);
    _safeNotifyListeners();
  }

  void clearReferenceImages() {
    if (_isDisposed) return;
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('参照画像のクリア');
      return;
    }
    final removedPaths = _referenceImages.map((e) => e.filePath).toList();
    _referenceImages.clear();
    _cleanupUnreferencedTempFiles(removedPaths);
    _safeNotifyListeners();
  }

  Set<String> _acquireTempRefHolds(Iterable<String> paths) {
    final heldKeys = <String>{};
    for (final rawPath in paths) {
      final key = _normalizePathForCompare(rawPath);
      if (key.isEmpty || !heldKeys.add(key)) continue;
      _inUseTempRefCounts[key] = (_inUseTempRefCounts[key] ?? 0) + 1;
    }
    return heldKeys;
  }

  void _releaseTempRefHolds(Set<String> heldKeys) {
    if (heldKeys.isEmpty) return;
    final orphanedManagedPaths = <String>[];
    for (final key in heldKeys) {
      final remaining = (_inUseTempRefCounts[key] ?? 0) - 1;
      if (remaining <= 0) {
        _inUseTempRefCounts.remove(key);
        for (final managedPath in _managedTempRefPaths) {
          if (_normalizePathForCompare(managedPath) == key) {
            orphanedManagedPaths.add(managedPath);
          }
        }
      } else {
        _inUseTempRefCounts[key] = remaining;
      }
    }
    if (orphanedManagedPaths.isNotEmpty) {
      _cleanupUnreferencedTempFiles(orphanedManagedPaths);
    }
  }

  void _cleanupUnreferencedTempFiles(Iterable<String> candidatePaths) {
    final activeKeys = _referenceImages
        .map((r) => _normalizePathForCompare(r.filePath))
        .toSet();
    for (final rawPath in candidatePaths) {
      final key = _normalizePathForCompare(rawPath);
      final managedMatch = _managedTempRefPaths
          .where((m) => _normalizePathForCompare(m) == key)
          .toList();
      if (managedMatch.isEmpty) continue;
      if (activeKeys.contains(key) || (_inUseTempRefCounts[key] ?? 0) > 0) {
        continue;
      }
      for (final m in managedMatch) {
        _managedTempRefPaths.remove(m);
      }
      try {
        File(rawPath).deleteSync();
      } on PathNotFoundException {
        // Already removed.
      } catch (_) {}
    }
  }

  Future<void> _cleanupUnreferencedTempFilesAsync(
    Iterable<String> candidatePaths,
  ) async {
    final activeKeys = _referenceImages
        .map((r) => _normalizePathForCompare(r.filePath))
        .toSet();
    final toDelete = <String>[];
    for (final rawPath in candidatePaths) {
      final key = _normalizePathForCompare(rawPath);
      final managedMatch = _managedTempRefPaths
          .where((m) => _normalizePathForCompare(m) == key)
          .toList();
      if (managedMatch.isEmpty) continue;
      if (activeKeys.contains(key) || (_inUseTempRefCounts[key] ?? 0) > 0) {
        continue;
      }
      for (final m in managedMatch) {
        _managedTempRefPaths.remove(m);
      }
      toDelete.add(rawPath);
    }
    for (final rawPath in toDelete) {
      try {
        await File(rawPath).delete();
      } on PathNotFoundException {
        // Already removed.
      } catch (_) {}
    }
  }

  Future<Directory> _resolveClipboardTempDir() async {
    final provider = _tempDirectoryProvider;
    final base = provider != null ? provider() : await getTemporaryDirectory();
    final dir = Directory(p.join(base.path, 'ai_studio_clipboard_refs'));
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> _pruneStaleClipboardTempFiles(Directory dir) async {
    try {
      final cutoff = DateTime.now().subtract(const Duration(hours: 24));
      final activeKeys = _referenceImages
          .map((r) => _normalizePathForCompare(r.filePath))
          .toSet();
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final key = _normalizePathForCompare(entity.path);
        if (activeKeys.contains(key) || (_inUseTempRefCounts[key] ?? 0) > 0) {
          continue;
        }
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  ({
    int addedCount,
    int skippedDuplicateCount,
    int skippedUnsupportedCount,
    int skippedLimitCount,
    int skippedMissingCount,
  })
  attachReferencePaths(Iterable<String> paths) {
    if (_isDisposed) {
      return (
        addedCount: 0,
        skippedDuplicateCount: 0,
        skippedUnsupportedCount: 0,
        skippedLimitCount: 0,
        skippedMissingCount: 0,
      );
    }
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('参照画像の追加');
      return (
        addedCount: 0,
        skippedDuplicateCount: 0,
        skippedUnsupportedCount: 0,
        skippedLimitCount: 0,
        skippedMissingCount: 0,
      );
    }
    final existingKeys = _referenceImages
        .map((e) => _normalizePathForCompare(e.filePath))
        .toSet();
    final itemsToAdd = <ReferenceImageItem>[];
    var skippedDup = 0;
    var skippedUnsupported = 0;
    var skippedMissing = 0;
    var newUniqueValid = 0;

    for (final raw in paths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      if (!ImageMediaUtils.isSupportedImagePath(trimmed)) {
        skippedUnsupported++;
        continue;
      }
      final file = File(trimmed);
      if (!file.existsSync()) {
        skippedMissing++;
        continue;
      }
      final key = _normalizePathForCompare(trimmed);
      if (existingKeys.contains(key)) {
        skippedDup++;
        continue;
      }
      existingKeys.add(key);
      newUniqueValid++;
      if (_referenceImages.length + itemsToAdd.length <
          GeminiApiService.maxReferenceImageCount) {
        itemsToAdd.add(
          ReferenceImageItem(
            filePath: trimmed,
            fileName: p.basename(trimmed),
            mimeType: ReferenceImageItem.inferMimeType(trimmed),
          ),
        );
      }
    }

    final added = addReferenceImages(itemsToAdd);
    final skippedLimit = (newUniqueValid - added).clamp(0, newUniqueValid);
    return (
      addedCount: added,
      skippedDuplicateCount: skippedDup,
      skippedUnsupportedCount: skippedUnsupported,
      skippedLimitCount: skippedLimit,
      skippedMissingCount: skippedMissing,
    );
  }

  Future<
    ({
      int addedCount,
      int skippedDuplicateCount,
      int skippedUnsupportedCount,
      int skippedLimitCount,
      int skippedMissingCount,
    })
  >
  _attachReferencePathsAsync(Iterable<String> paths) async {
    if (_isDisposed) {
      return (
        addedCount: 0,
        skippedDuplicateCount: 0,
        skippedUnsupportedCount: 0,
        skippedLimitCount: 0,
        skippedMissingCount: 0,
      );
    }
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('参照画像の追加');
      return (
        addedCount: 0,
        skippedDuplicateCount: 0,
        skippedUnsupportedCount: 0,
        skippedLimitCount: 0,
        skippedMissingCount: 0,
      );
    }
    final livePaths = <String>[];
    var skippedUnsupported = 0;
    var skippedMissing = 0;

    for (final raw in paths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      if (!ImageMediaUtils.isSupportedImagePath(trimmed)) {
        skippedUnsupported++;
        continue;
      }
      final exists = await File(trimmed).exists();
      if (_isDisposed) {
        return (
          addedCount: 0,
          skippedDuplicateCount: 0,
          skippedUnsupportedCount: 0,
          skippedLimitCount: 0,
          skippedMissingCount: 0,
        );
      }
      if (!exists) {
        skippedMissing++;
        continue;
      }
      livePaths.add(trimmed);
    }

    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('参照画像の追加');
      return (
        addedCount: 0,
        skippedDuplicateCount: 0,
        skippedUnsupportedCount: skippedUnsupported,
        skippedLimitCount: 0,
        skippedMissingCount: skippedMissing,
      );
    }

    // Recompute duplicates and remaining capacity synchronously against live _referenceImages.
    final existingKeys = _referenceImages
        .map((e) => _normalizePathForCompare(e.filePath))
        .toSet();
    final itemsToAdd = <ReferenceImageItem>[];
    var skippedDup = 0;
    var newUniqueValid = 0;
    for (final trimmed in livePaths) {
      final key = _normalizePathForCompare(trimmed);
      if (existingKeys.contains(key)) {
        skippedDup++;
        continue;
      }
      existingKeys.add(key);
      newUniqueValid++;
      if (_referenceImages.length + itemsToAdd.length <
          GeminiApiService.maxReferenceImageCount) {
        itemsToAdd.add(
          ReferenceImageItem(
            filePath: trimmed,
            fileName: p.basename(trimmed),
            mimeType: ReferenceImageItem.inferMimeType(trimmed),
          ),
        );
      }
    }

    final added = addReferenceImages(itemsToAdd);
    final skippedLimit = (newUniqueValid - added).clamp(0, newUniqueValid);
    return (
      addedCount: added,
      skippedDuplicateCount: skippedDup,
      skippedUnsupportedCount: skippedUnsupported,
      skippedLimitCount: skippedLimit,
      skippedMissingCount: skippedMissing,
    );
  }

  Future<({int addedCount, bool clipboardHadImage, String? notice})>
  pasteReferenceImagesFromClipboard({bool silentOnError = false}) async {
    if (_isDisposed || _isPastingClipboard) {
      return (addedCount: 0, clipboardHadImage: false, notice: null);
    }
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('参照画像の貼り付け');
      return (
        addedCount: 0,
        clipboardHadImage: false,
        notice: _lastGlobalNotice,
      );
    }
    _isPastingClipboard = true;
    try {
      final filePaths = await _imagePlatformActions.readClipboardFilePaths();
      if (_isDisposed) {
        return (addedCount: 0, clipboardHadImage: false, notice: null);
      }
      if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
        _rejectIfBroadcasting('参照画像の貼り付け');
        return (
          addedCount: 0,
          clipboardHadImage: false,
          notice: _lastGlobalNotice,
        );
      }
      if (filePaths.isNotEmpty) {
        final attach = await _attachReferencePathsAsync(filePaths);
        if (_isDisposed) {
          return (addedCount: 0, clipboardHadImage: false, notice: null);
        }
        final hadAnyImageFile =
            attach.addedCount > 0 ||
            attach.skippedDuplicateCount > 0 ||
            attach.skippedLimitCount > 0;
        if (hadAnyImageFile) {
          final String notice;
          if (attach.addedCount > 0 && attach.skippedLimitCount > 0) {
            notice =
                'クリップボードから ${attach.addedCount} 枚を追加しました（上限14枚を超えた分はスキップしました）。';
          } else if (attach.addedCount > 0) {
            notice = 'クリップボードから参照画像を ${attach.addedCount} 枚追加しました。';
          } else if (attach.skippedLimitCount > 0) {
            notice = '参照画像は最大14枚までです。';
          } else {
            notice = '選択した画像はすでに参照画像に追加されています。';
          }
          _setGlobalNotice(notice);
          return (
            addedCount: attach.addedCount,
            clipboardHadImage: true,
            notice: notice,
          );
        }
      }

      final imageBytes = await _imagePlatformActions.readClipboardImageBytes();
      if (_isDisposed || imageBytes == null || imageBytes.isEmpty) {
        return (addedCount: 0, clipboardHadImage: false, notice: null);
      }
      if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
        _rejectIfBroadcasting('参照画像の貼り付け');
        return (
          addedCount: 0,
          clipboardHadImage: true,
          notice: _lastGlobalNotice,
        );
      }
      final detectedMime = ImageMediaUtils.detectImageMimeFromBytes(imageBytes);
      if (detectedMime == null) {
        const notice = 'クリップボードの画像は未対応または破損しています。';
        _setGlobalNotice(notice);
        return (addedCount: 0, clipboardHadImage: true, notice: notice);
      }
      if (_referenceImages.length >= GeminiApiService.maxReferenceImageCount) {
        const notice = '参照画像は最大14枚までです。';
        _setGlobalNotice(notice);
        return (addedCount: 0, clipboardHadImage: true, notice: notice);
      }

      final dir = await _resolveClipboardTempDir();
      if (_isDisposed) {
        return (addedCount: 0, clipboardHadImage: false, notice: null);
      }
      await _pruneStaleClipboardTempFiles(dir);
      if (_isDisposed) {
        return (addedCount: 0, clipboardHadImage: false, notice: null);
      }
      if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
        _rejectIfBroadcasting('参照画像の貼り付け');
        return (
          addedCount: 0,
          clipboardHadImage: true,
          notice: _lastGlobalNotice,
        );
      }
      final ext = ImageMediaUtils.extensionForMime(detectedMime);
      final fileName =
          'clipboard_${DateTime.now().millisecondsSinceEpoch}_${_clipboardUuid.v4().substring(0, 8)}$ext';
      final filePath = p.join(dir.path, fileName);
      final tempFile = File(filePath);
      await tempFile.writeAsBytes(imageBytes, flush: true);
      if (_isDisposed) {
        try {
          await tempFile.delete();
        } on PathNotFoundException {
          // Already removed.
        } catch (_) {}
        return (addedCount: 0, clipboardHadImage: false, notice: null);
      }

      _managedTempRefPaths.add(filePath);
      if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
        await _cleanupUnreferencedTempFilesAsync([filePath]);
        _rejectIfBroadcasting('参照画像の貼り付け');
        return (
          addedCount: 0,
          clipboardHadImage: true,
          notice: _lastGlobalNotice,
        );
      }
      final added = addReferenceImages([
        ReferenceImageItem(
          filePath: filePath,
          fileName: fileName,
          mimeType: detectedMime,
        ),
      ]);
      if (added == 0) {
        await _cleanupUnreferencedTempFilesAsync([filePath]);
        const notice = '参照画像は最大14枚までです。';
        _setGlobalNotice(notice);
        return (addedCount: 0, clipboardHadImage: true, notice: notice);
      }
      final formatLabel = ext.substring(1).toUpperCase();
      final notice = 'クリップボードの画像を $formatLabel として参照画像に追加しました。';
      _setGlobalNotice(notice);
      return (addedCount: added, clipboardHadImage: true, notice: notice);
    } catch (e) {
      if (silentOnError) {
        return (addedCount: 0, clipboardHadImage: false, notice: null);
      }
      final notice = 'クリップボード画像の貼り付けに失敗しました: $e';
      _setGlobalNotice(notice);
      return (addedCount: 0, clipboardHadImage: false, notice: notice);
    } finally {
      _isPastingClipboard = false;
    }
  }

  void registerWebController(
    int paneIndex,
    InAppWebViewController controller, {
    String? captureNonce,
  }) {
    _webView.registerWebController(
      paneIndex,
      controller,
      captureNonce: captureNonce,
    );
  }

  void unregisterWebController(
    int paneIndex,
    InAppWebViewController controller, {
    bool notify = true,
  }) {
    _webView.unregisterWebController(paneIndex, controller, notify: notify);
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

  Future<({bool ok, bool permanent})> handleWebviewCapturedImageDetailed({
    required int paneIndex,
    required String base64Data,
    required String mimeType,
    bool isAutoCapture = false,
    int remainingInBatch = 0,
  }) => _webView.handleWebviewCapturedImageDetailed(
    paneIndex: paneIndex,
    base64Data: base64Data,
    mimeType: mimeType,
    isAutoCapture: isAutoCapture,
    remainingInBatch: remainingInBatch,
  );

  void cancelPromptOptimization() {
    final token = _activePromptOptimizationCancelToken;
    if (token != null && !token.isCancelled) {
      token.cancel();
    }
  }

  List<int> _selectedVisiblePaneIndices() {
    final indices = <int>[];
    for (var i = 0; i < activePaneCount; i++) {
      if (_targetPanes[i]) indices.add(i);
    }
    return indices;
  }

  String? _validateApiPreflight({
    required String apiKey,
    required String modelId,
    required List<int> targets,
    required int refCount,
  }) {
    if (apiKey.trim().isEmpty) {
      return 'Gemini API キーが未設定です。設定画面から入力してください。';
    }
    if (!AppSettings.isValidApiKey(apiKey)) {
      return 'Gemini API キーに無効な制御文字が含まれているか、長すぎます。';
    }
    if (!AppSettings.isValidModelId(modelId) ||
        targets.any(
          (i) => !AppSettings.isValidModelId(
            _settings.effectiveModelIdForPane(i),
          ),
        )) {
      return 'モデル ID に無効な文字が含まれています。';
    }
    if (refCount > GeminiApiService.maxReferenceImageCount) {
      return '参照画像は最大${GeminiApiService.maxReferenceImageCount}枚までです。';
    }
    return null;
  }

  String? _validateApiBatchStart(
    String effectivePrompt,
    List<ReferenceImageItem> batchRefsSnapshot,
  ) {
    if (effectivePrompt.isEmpty && batchRefsSnapshot.isEmpty) {
      return 'プロンプトまたは参照画像を入力してください。';
    }
    final targets = _selectedVisiblePaneIndices();
    if (targets.isEmpty) {
      return '送信対象の画面を1つ以上選択してください。';
    }
    final preflightError = _validateApiPreflight(
      apiKey: _settings.geminiApiKey,
      modelId: _settings.effectiveApiModelId,
      targets: targets,
      refCount: batchRefsSnapshot.length,
    );
    if (preflightError != null) {
      return preflightError;
    }
    if (targets.any(
      (i) =>
          paneStates[i].isApiGenerating ||
          _pendingSingleRegeneratePanes.contains(i),
    )) {
      return '選択された画面の中に現在生成中の画面があります。完了をお待ちください。';
    }
    return null;
  }

  Future<({bool ok, bool cancelled, String prompt, String? error})>
  _optimizePromptForSend(
    String prompt, {
    bool restoreToPromptBar = true,
  }) async {
    if (!_settings.promptOptimizationEnabled || prompt.trim().isEmpty) {
      return (ok: true, cancelled: false, prompt: prompt, error: null);
    }
    final cancelToken = GeminiCancelToken();
    _activePromptOptimizationCancelToken = cancelToken;
    _isOptimizingPrompt = true;
    _lastGlobalNotice = 'Gemini API でプロンプトを最適化中...';
    _safeNotifyListeners();
    try {
      final result = await _geminiApiService.optimizePrompt(
        apiKey: _settings.geminiApiKey,
        prompt: prompt,
        modelId: _settings.promptOptimizationModelId,
        cancelToken: cancelToken,
      );
      if (_isDisposed) {
        return (ok: false, cancelled: true, prompt: prompt, error: null);
      }
      final usage = result.usageMetadata;
      if (usage != null) {
        debugPrint(
          'Prompt optimization usage (${_settings.promptOptimizationModelId}): '
          'prompt=${usage.promptTokenCount}, '
          'candidates=${usage.candidatesTokenCount}, '
          'thoughts=${usage.thoughtsTokenCount}, '
          'total=${usage.totalTokenCount}',
        );
      }
      if (result.isCancelled || cancelToken.isCancelled) {
        return (ok: false, cancelled: true, prompt: prompt, error: null);
      }
      if (!result.isSuccess) {
        return (
          ok: false,
          cancelled: false,
          prompt: prompt,
          error: result.errorMessage ?? '不明なエラー',
        );
      }
      final optimized = result.optimizedPrompt!.trim();
      if (optimized.isEmpty) {
        return (
          ok: false,
          cancelled: false,
          prompt: prompt,
          error: '最適化結果が空でした。',
        );
      }
      if (restoreToPromptBar) {
        _lastRestoredPrompt = optimized;
        _promptRestoreSeq++;
      }
      return (ok: true, cancelled: false, prompt: optimized, error: null);
    } catch (e) {
      if (_isDisposed) {
        return (ok: false, cancelled: true, prompt: prompt, error: null);
      }
      return (ok: false, cancelled: false, prompt: prompt, error: e.toString());
    } finally {
      if (identical(_activePromptOptimizationCancelToken, cancelToken)) {
        _activePromptOptimizationCancelToken = null;
      }
      _isOptimizingPrompt = false;
    }
  }

  Future<String?> _resolvePromptBeforeSend(
    String prompt, {
    bool restoreToPromptBar = true,
  }) async {
    if (!_settings.promptOptimizationEnabled || prompt.trim().isEmpty) {
      return prompt;
    }
    final result = await _optimizePromptForSend(
      prompt,
      restoreToPromptBar: restoreToPromptBar,
    );
    if (_isDisposed) return null;
    if (result.cancelled) {
      _lastGlobalNotice = 'プロンプトの自動最適化を中止しました。';
      _safeNotifyListeners();
      return null;
    }
    if (!result.ok) {
      _lastGlobalNotice =
          'プロンプトの自動最適化に失敗しました: ${result.error ?? '不明なエラー'}';
      _safeNotifyListeners();
      return null;
    }
    _lastGlobalNotice = null;
    _safeNotifyListeners();
    return result.prompt;
  }

  Future<void> broadcastPromptAndImages({
    required String prompt,
    bool autoSubmitWebview = true,
  }) async {
    if (_isDisposed || isAnyBatchOrBroadcastRunning) {
      return;
    }
    if (_mode == WorkspaceMode.webview && isSyncingWebviewSettings) {
      _lastGlobalNotice = 'WebView 設定を同期中のため完了をお待ちください。';
      _safeNotifyListeners();
      return;
    }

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

    final refHolds = _acquireTempRefHolds(
      _referenceImages.map((e) => e.filePath),
    );
    final pendingInit = _initializingFuture;
    final pendingSettings = _settingsMutationQueue;
    _runSettingsLockFromSeq = _latestSettingsMutationSeq + 1;
    _isBroadcasting = true;
    _isBroadcastWaitingSettings =
        pendingInit != null || pendingSettings != null;
    final broadcastDone = Completer<void>();
    _broadcastCompletion = broadcastDone.future;
    _lastGlobalNotice = null;
    _safeNotifyListeners();

    try {
      if (pendingInit != null) {
        try {
          await pendingInit;
        } catch (_) {}
      }
      if (pendingSettings != null) {
        try {
          await pendingSettings;
        } catch (_) {}
      }
      _isBroadcastWaitingSettings = false;
      _runSettingsLockFromSeq = null;
      if (_isDisposed) return;

      final refsSnapshot = List<ReferenceImageItem>.of(_referenceImages);
      final postMutationHolds = _acquireTempRefHolds(
        refsSnapshot
            .map((e) => e.filePath)
            .where((path) => !refHolds.contains(_normalizePathForCompare(path))),
      );
      refHolds.addAll(postMutationHolds);

      if (trimmedPrompt.isEmpty && refsSnapshot.isEmpty) {
        _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
        return;
      }

      final targets = _selectedVisiblePaneIndices();
      if (targets.isEmpty) {
        _lastGlobalNotice = '送信対象の画面を1つ以上選択してください。';
        return;
      }
      if (_mode == WorkspaceMode.api) {
        if (targets.any(
          (i) =>
              paneStates[i].isApiGenerating ||
              _pendingSingleRegeneratePanes.contains(i),
        )) {
          _lastGlobalNotice = '選択された画面の中に現在生成中の画面があります。完了をお待ちください。';
          return;
        }
        final apiPreflightError = _validateApiPreflight(
          apiKey: _settings.geminiApiKey,
          modelId: _settings.effectiveApiModelId,
          targets: targets,
          refCount: refsSnapshot.length,
        );
        if (apiPreflightError != null) {
          _lastGlobalNotice = apiPreflightError;
          return;
        }
      }

      final effectivePrompt = await _resolvePromptBeforeSend(trimmedPrompt);
      if (effectivePrompt == null || _isDisposed) return;

      if (effectivePrompt.isNotEmpty) {
        safeUnawaited(_recordPromptHistorySafe(effectivePrompt));
      }
      final expandedPanePrompts = PromptVariationUtils.assignPromptsToPanes(
        template: effectivePrompt,
        targets: targets,
        enabled: _promptVariationMode,
      );
      final perPanePrompts = expandedPanePrompts.values.any(
        (p) => p != effectivePrompt,
      )
          ? expandedPanePrompts
          : null;

      if (_mode == WorkspaceMode.webview) {
        await _webView.broadcastToWebviews(
          prompt: effectivePrompt,
          targets: targets,
          autoSubmit: autoSubmitWebview,
          refreshLibraryAfterOperation: _refreshLibraryAfterOperation,
          perPanePrompts: perPanePrompts,
        );
      } else {
        await _broadcastToGeminiApi(
          prompt: effectivePrompt,
          targets: targets,
          perPanePrompts: perPanePrompts,
          referenceImagesOverride: refsSnapshot,
        );
      }
    } catch (e) {
      _lastGlobalNotice = '実行中にエラーが発生しました: $e';
    } finally {
      _releaseTempRefHolds(refHolds);
      _isBroadcasting = false;
      _isBroadcastWaitingSettings = false;
      _runSettingsLockFromSeq = null;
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
      if (_isBlockedByRunForCurrentSettingsMutation) {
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
    if (_isHeadlessPreStarting) return;
    _headlessBatch.setTargetCount(count);
  }

  void stopHeadlessAutoBatch() {
    _runCoalesced(() {
      if (_isHeadlessPreStarting) {
        _headlessStartCancelRequested = true;
        cancelPromptOptimization();
        _lastGlobalNotice = 'ヘッドレス自動生成の停止を要求しました。';
        _safeNotifyListeners();
      }
      final stopped = _headlessBatch.requestStop(
        onNotice: (notice) {
          _lastGlobalNotice = notice;
        },
      );
      if (stopped) {
        cancelPromptOptimization();
      }
    });
  }

  Future<void> startHeadlessAutoBatch({
    required String prompt,
    int? targetCount,
    int pollIntervalMs = 2500,
    int roundTimeoutMs = 120000,
    int postResetDelayMs = 1200,
  }) async {
    if (_isDisposed || isAnyBatchOrBroadcastRunning) return;
    if (_mode == WorkspaceMode.webview && isSyncingWebviewSettings) {
      _lastGlobalNotice = 'WebView 設定を同期中のため完了をお待ちください。';
      _safeNotifyListeners();
      return;
    }
    var effectivePrompt = prompt.trim();
    final refHolds = _acquireTempRefHolds(
      _referenceImages.map((e) => e.filePath),
    );
    _headlessSettingsLockFromSeq = _latestSettingsMutationSeq + 1;
    _runSettingsLockFromSeq = _headlessSettingsLockFromSeq;
    _isHeadlessPreStarting = true;
    _isHeadlessWaitingSettings =
        _initializingFuture != null || _settingsMutationQueue != null;
    _preStartHeadlessTargetCount =
        (targetCount ?? _headlessBatch.targetCount).clamp(
          1,
          HeadlessBatchController.maxTargetCount,
        );
    _headlessStartCancelRequested = false;
    var notifiedPreStart = false;
    try {
      final pendingInit = _initializingFuture;
      final pending = _settingsMutationQueue;
      if (pendingInit != null || pending != null) {
        notifiedPreStart = true;
        _safeNotifyListeners();
        if (pendingInit != null) {
          try {
            await pendingInit;
          } catch (_) {}
        }
        if (pending != null) {
          try {
            await pending;
          } catch (_) {}
        }
        _isHeadlessWaitingSettings = false;
        if (_isDisposed || _headlessStartCancelRequested) {
          if (!_isDisposed && _headlessStartCancelRequested) {
            _lastGlobalNotice = 'ヘッドレス自動生成の開始を中止しました。';
          }
          return;
        }
        final extraHolds = _acquireTempRefHolds(
          _referenceImages
              .map((e) => e.filePath)
              .where(
                (path) => !refHolds.contains(_normalizePathForCompare(path)),
              ),
        );
        refHolds.addAll(extraHolds);
      }
      _isHeadlessWaitingSettings = false;
      if (isHeadlessActive && isWebViewImageMode) {
        if (effectivePrompt.isEmpty && _referenceImages.isEmpty) {
          _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
          notifiedPreStart = true;
          return;
        }
        if (_selectedVisiblePaneIndices().isEmpty) {
          _lastGlobalNotice = '送信対象の画面を1つ以上選択してください。';
          notifiedPreStart = true;
          return;
        }
      }
      if (isHeadlessActive &&
          isWebViewImageMode &&
          _settings.promptOptimizationEnabled) {
        if (!notifiedPreStart) {
          notifiedPreStart = true;
          _safeNotifyListeners();
        }
        final optimized = await _resolvePromptBeforeSend(effectivePrompt);
        if (_isDisposed || _headlessStartCancelRequested || optimized == null) {
          if (!_isDisposed && _headlessStartCancelRequested) {
            _lastGlobalNotice = 'ヘッドレス自動生成の開始を中止しました。';
          }
          return;
        }
        effectivePrompt = optimized;
      }
      if (_isDisposed || _headlessStartCancelRequested) {
        if (!_isDisposed && _headlessStartCancelRequested) {
          _lastGlobalNotice = 'ヘッドレス自動生成の開始を中止しました。';
        }
        return;
      }
      _webView.cancelPendingSettingsSync();
      _isHeadlessPreStarting = false;
      _preStartHeadlessTargetCount = null;
      await _headlessBatch.startAutoBatch(
        prompt: effectivePrompt,
        targetCount: targetCount,
        pollIntervalMs: pollIntervalMs,
        roundTimeoutMs: roundTimeoutMs,
        postResetDelayMs: postResetDelayMs,
        isBroadcasting: () =>
            _isBroadcasting || _apiBatch.isRunning || _apiBatch.isStarting,
        isHeadlessActive: () => isHeadlessActive,
        isWebViewImageMode: () => isWebViewImageMode,
        currentSettings: () => _settings,
        currentReferenceImages: () => _referenceImages,
        selectedVisiblePaneIndices: _selectedVisiblePaneIndices,
        pendingSettingsMutation: () async {
          final pending = _settingsMutationQueue;
          if (pending != null) {
            try {
              await pending;
            } catch (_) {}
          }
          if (!_isDisposed) {
            final extraHolds = _acquireTempRefHolds(
              _referenceImages
                  .map((e) => e.filePath)
                  .where(
                    (path) => !refHolds.contains(_normalizePathForCompare(path)),
                  ),
            );
            refHolds.addAll(extraHolds);
          }
        },
        setGlobalNotice: _setGlobalNotice,
        refreshLibrary: _library.refreshLibrary,
        webAdapter: _webView.createHeadlessBatchAdapter(),
        resolveRoundPrompts: (roundTargets, variationOffset) =>
            PromptVariationUtils.assignPromptsToPanes(
              template: effectivePrompt,
              targets: roundTargets,
              enabled: _promptVariationMode,
              startOffset: variationOffset,
            ),
        onBatchStarted: (startedPrompt) {
          if (startedPrompt.isNotEmpty) {
            safeUnawaited(_recordPromptHistorySafe(startedPrompt));
          }
        },
      );
    } finally {
      final wasPreStarting = _isHeadlessPreStarting;
      final hadPreStartTarget = _preStartHeadlessTargetCount != null;
      _isHeadlessPreStarting = false;
      _isHeadlessWaitingSettings = false;
      _preStartHeadlessTargetCount = null;
      _headlessStartCancelRequested = false;
      _headlessSettingsLockFromSeq = null;
      _runSettingsLockFromSeq = null;
      _releaseTempRefHolds(refHolds);
      if (wasPreStarting || hadPreStartTarget || notifiedPreStart) {
        _safeNotifyListeners();
      }
    }
  }

  Future<void> setImageModelPreset(String modelId) {
    final preset = GeminiImageModelPreset.findByModelId(modelId);
    if (_isDisposed || preset == null) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('画像モデルの変更');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('画像モデルの変更');
        return;
      }
      await _applySettingsUpdate(
        _settings.copyWith(
          apiModelId: preset.id,
          customApiModelId: '',
          aiStudioImageUrl: AppSettings.aiStudioImageUrlForModel(
            _settings.aiStudioImageUrl,
            preset.id,
          ),
          imageResolution: preset.normalizeResolution(
            _settings.imageResolution,
          ),
          thinkingLevel: preset.normalizeThinkingLevel(_settings.thinkingLevel),
        ),
      );
      if (_isDisposed) return;
      _lastGlobalNotice =
          '画像モデルを ${preset.shortLabel} に切り替えました（全$activePaneCount画面）。';
      _safeNotifyListeners();
    });
  }

  Future<void> setImageResolution(ImageResolution resolution) {
    if (_isDisposed) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('解像度の変更');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('解像度の変更');
        return;
      }
      final preset = GeminiImageModelPreset.findByModelId(
        isWebViewImageMode ? selectedImageModelId : _settings.effectiveApiModelId,
      );
      await _applySettingsUpdate(
        _settings.copyWith(
          imageResolution: preset?.normalizeResolution(resolution) ?? resolution,
        ),
      );
      if (_isDisposed || !isWebViewImageMode) return;
      final effective = selectedImageModelPreset.normalizeResolution(
        _settings.imageResolution,
      );
      await applyRunSettingsToWebviews(
        actionLabel: '解像度 (${effective.label})',
      );
    });
  }

  Future<void> setThinkingLevel(ThinkingLevel level) {
    if (_isDisposed) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('思考強度の変更');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('思考強度の変更');
        return;
      }
      final preset = GeminiImageModelPreset.findByModelId(
        isWebViewImageMode ? selectedImageModelId : _settings.effectiveApiModelId,
      );
      await _applySettingsUpdate(
        _settings.copyWith(
          thinkingLevel: preset?.normalizeThinkingLevel(level) ?? level,
        ),
      );
      if (_isDisposed || !isWebViewImageMode) return;
      final effective = selectedImageModelPreset.normalizeThinkingLevel(
        _settings.thinkingLevel,
      );
      await applyRunSettingsToWebviews(
        actionLabel: '思考強度 (${effective.label})',
      );
    });
  }

  Future<void> setAspectRatio(String aspectRatio) {
    if (_isDisposed) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('アスペクト比の変更');
      return Future<void>.value();
    }
    final normalized = AppSettings.normalizeAspectRatio(aspectRatio);
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('アスペクト比の変更');
        return;
      }
      await _applySettingsUpdate(
        _settings.copyWith(aspectRatio: normalized),
      );
      if (_isDisposed || !isWebViewImageMode) return;
      final label = normalized == 'auto' ? '自動' : normalized;
      await applyRunSettingsToWebviews(actionLabel: 'アスペクト比 ($label)');
    });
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

  void setPromptVariationMode(bool enabled) {
    if (_promptVariationMode == enabled) return;
    _promptVariationMode = enabled;
    _safeNotifyListeners();
  }

  Map<int, String> previewExpandedPrompts(
    String template, {
    List<int>? targets,
    List<String>? preExpanded,
  }) {
    final targetIndices = targets ?? _selectedVisiblePaneIndices();
    if (preExpanded != null) {
      final base = template.trim();
      if (!_promptVariationMode || preExpanded.isEmpty) {
        return {for (final pane in targetIndices) pane: base};
      }
      return {
        for (var i = 0; i < targetIndices.length; i++)
          targetIndices[i]: preExpanded[i % preExpanded.length],
      };
    }
    return PromptVariationUtils.assignPromptsToPanes(
      template: template,
      targets: targetIndices,
      enabled: _promptVariationMode,
    );
  }

  Future<void> refreshPromptLibrary() async {
    final tMutBefore = _promptTemplatesMutationSeq;
    final hMutBefore = _promptHistoryMutationSeq;
    final tSeq = ++_promptTemplatesReadSeq;
    final hSeq = ++_promptHistorySeq;
    final templates = await _libraryRepository.listPromptTemplates();
    final history = await _libraryRepository.listPromptHistory();
    if (_isDisposed) return;
    var changed = false;
    if (tSeq == _promptTemplatesReadSeq &&
        tMutBefore == _promptTemplatesMutationSeq) {
      _promptTemplates = templates;
      changed = true;
    }
    if (hSeq == _promptHistorySeq &&
        hMutBefore == _promptHistoryMutationSeq) {
      _promptHistory = history;
      changed = true;
    }
    if (changed) {
      _safeNotifyListeners();
    }
  }

  Future<PromptTemplate> savePromptTemplate({
    String? id,
    required String title,
    required String content,
    String category = '',
  }) async {
    ++_promptTemplatesMutationSeq;
    final saved = await _libraryRepository.savePromptTemplate(
      id: id,
      title: title,
      content: content,
      category: category,
    );
    if (_isDisposed) return saved;
    final readSeq = ++_promptTemplatesReadSeq;
    final mutAfter = _promptTemplatesMutationSeq;
    final templates = await _libraryRepository.listPromptTemplates();
    if (_isDisposed ||
        readSeq != _promptTemplatesReadSeq ||
        mutAfter != _promptTemplatesMutationSeq) {
      return saved;
    }
    _promptTemplates = templates;
    _safeNotifyListeners();
    return saved;
  }

  Future<void> deletePromptTemplate(String id) async {
    ++_promptTemplatesMutationSeq;
    await _libraryRepository.deletePromptTemplate(id);
    if (_isDisposed) return;
    final readSeq = ++_promptTemplatesReadSeq;
    final mutAfter = _promptTemplatesMutationSeq;
    final templates = await _libraryRepository.listPromptTemplates();
    if (_isDisposed ||
        readSeq != _promptTemplatesReadSeq ||
        mutAfter != _promptTemplatesMutationSeq) {
      return;
    }
    _promptTemplates = templates;
    _safeNotifyListeners();
  }

  Future<void> recordPromptHistory(String prompt) async {
    ++_promptHistoryMutationSeq;
    await _libraryRepository.recordPromptHistory(prompt);
    if (_isDisposed) return;
    final readSeq = ++_promptHistorySeq;
    final mutAfter = _promptHistoryMutationSeq;
    final history = await _libraryRepository.listPromptHistory();
    if (_isDisposed ||
        readSeq != _promptHistorySeq ||
        mutAfter != _promptHistoryMutationSeq) {
      return;
    }
    _promptHistory = history;
    _safeNotifyListeners();
  }

  Future<void> _recordPromptHistorySafe(String prompt) async {
    try {
      await recordPromptHistory(prompt);
    } catch (_) {}
  }

  Future<void> deletePromptHistoryEntry(String id) async {
    ++_promptHistoryMutationSeq;
    await _libraryRepository.deletePromptHistoryEntry(id);
    if (_isDisposed) return;
    final readSeq = ++_promptHistorySeq;
    final mutAfter = _promptHistoryMutationSeq;
    final history = await _libraryRepository.listPromptHistory();
    if (_isDisposed ||
        readSeq != _promptHistorySeq ||
        mutAfter != _promptHistoryMutationSeq) {
      return;
    }
    _promptHistory = history;
    _safeNotifyListeners();
  }

  Future<void> clearPromptHistory() async {
    final mutSeq = ++_promptHistoryMutationSeq;
    await _libraryRepository.clearPromptHistory();
    if (_isDisposed) return;
    if (mutSeq != _promptHistoryMutationSeq) {
      final readSeq = ++_promptHistorySeq;
      final mutAfter = _promptHistoryMutationSeq;
      final history = await _libraryRepository.listPromptHistory();
      if (_isDisposed ||
          readSeq != _promptHistorySeq ||
          mutAfter != _promptHistoryMutationSeq) {
        return;
      }
      _promptHistory = history;
      _safeNotifyListeners();
      return;
    }
    ++_promptHistorySeq;
    _promptHistory = const [];
    _safeNotifyListeners();
  }

  PaneGenerationOverride? paneOverrideForPane(int paneIndex) =>
      _settings.paneOverrideForPane(paneIndex);

  String effectiveModelIdForPane(int paneIndex) =>
      _settings.effectiveModelIdForPane(
        paneIndex,
        baseModelId: isWebViewImageMode ? selectedImageModelId : null,
      );

  ImageResolution effectiveResolutionForPane(int paneIndex) =>
      _settings.effectiveResolutionForPane(
        paneIndex,
        baseModelId: isWebViewImageMode ? selectedImageModelId : null,
      );

  ThinkingLevel effectiveThinkingLevelForPane(int paneIndex) =>
      _settings.effectiveThinkingLevelForPane(
        paneIndex,
        baseModelId: isWebViewImageMode ? selectedImageModelId : null,
      );

  Future<void> setPaneGenerationOverride(
    int paneIndex,
    PaneGenerationOverride? override,
  ) {
    if (_isDisposed || !_isValidPaneIndex(paneIndex)) {
      return Future<void>.value();
    }
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('ペイン個別設定の変更');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('ペイン個別設定の変更');
        return;
      }
      final previousModelUrl = _webView.targetUrlForPane(paneIndex);
      final list = AppSettings.normalizePaneGenerationOverrides(
        _settings.paneGenerationOverrides,
      ).toList();
      list[paneIndex] = (override == null || override.isEmpty) ? null : override;
      await _applySettingsUpdate(
        _settings.copyWith(
          paneGenerationOverrides: AppSettings.normalizePaneGenerationOverrides(
            list,
          ),
        ),
      );
      if (_isDisposed || !isWebViewImageMode) return;
      final nextModelUrl = _webView.targetUrlForPane(paneIndex);
      if (!WebViewCoordinator.isSameNormalizedUrl(
        previousModelUrl,
        nextModelUrl,
      )) {
        await _webView.navigatePaneToTargetUrl(paneIndex);
      } else {
        await applyRunSettingsToPane(paneIndex, silent: false);
      }
    });
  }

  Future<void> clearAllPaneGenerationOverrides() {
    if (_isDisposed) return Future<void>.value();
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('ペイン個別設定のリセット');
      return Future<void>.value();
    }
    return _enqueueSettingsMutation(() async {
      if (_isDisposed) return;
      if (_isBlockedByRunForCurrentSettingsMutation) {
        _rejectIfBroadcasting('ペイン個別設定のリセット');
        return;
      }
      final prevUrls = [
        for (var i = 0; i < 4; i++) _webView.targetUrlForPane(i),
      ];
      await _applySettingsUpdate(
        _settings.copyWith(
          paneGenerationOverrides: AppSettings.defaultPaneGenerationOverrides,
        ),
      );
      if (_isDisposed || !isWebViewImageMode) return;
      final count = activePaneCount;
      await Future.wait([
        for (var i = 0; i < count; i++)
          if (!WebViewCoordinator.isSameNormalizedUrl(
            prevUrls[i],
            _webView.targetUrlForPane(i),
          ))
            _webView.navigatePaneToTargetUrl(i)
          else
            applyRunSettingsToPane(i, silent: true),
      ]);
    });
  }

  Future<void> setBroadcastStagger({bool? enabled, int? intervalMs}) {
    return mutateSettings(
      (current) => current.copyWith(
        broadcastStaggerEnabled: enabled,
        broadcastStaggerIntervalMs: intervalMs,
      ),
    );
  }

  Future<void> setPromptOptimization({bool? enabled, String? modelId}) {
    return mutateSettings(
      (current) => current.copyWith(
        promptOptimizationEnabled: enabled,
        promptOptimizationModelId: modelId,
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

  void setApiAutoBatchTargetCount(int count) {
    _apiBatch.setTargetCount(count);
  }

  void setApiAutoBatchMaxCostUsd(double? limitUsd) {
    _apiBatch.setMaxCostUsd(limitUsd);
  }

  void stopApiAutoBatch() {
    _activePromptOptimizationCancelToken?.cancel();
    _runCoalesced(() {
      _apiBatch.requestStop(
        onNotice: (notice) {
          _lastGlobalNotice = notice;
        },
      );
    });
  }

  void cancelApiGeneration() {
    if (_mode != WorkspaceMode.api) return;
    var triggered = false;
    final optimizationToken = _activePromptOptimizationCancelToken;
    if (optimizationToken != null && !optimizationToken.isCancelled) {
      optimizationToken.cancel();
      triggered = true;
    }
    final batchToken = _activeApiBatchCancelToken;
    if (batchToken != null && !batchToken.isCancelled) {
      batchToken.cancel();
      triggered = true;
    }
    for (final paneToken in _activePaneCancelTokens.values.toList()) {
      if (!paneToken.isCancelled) {
        paneToken.cancel();
        triggered = true;
      }
    }
    if ((_apiBatch.isRunning || _apiBatch.isStarting) &&
        !_apiBatch.stopRequested) {
      _apiBatch.requestStop();
      triggered = true;
    }
    if (triggered) {
      _lastGlobalNotice = 'Gemini API 生成の中止をリクエストしました。';
      _safeNotifyListeners();
    }
  }

  void cancelSingleApiPane(int paneIndex) {
    if (_isDisposed ||
        _mode != WorkspaceMode.api ||
        !_isValidPaneIndex(paneIndex)) {
      return;
    }
    final token = _activePaneCancelTokens[paneIndex];
    if (token != null && !token.isCancelled) {
      token.cancel();
      _webView.setPaneStatusMessage(paneIndex, '中止中...');
    }
  }

  ({int paneCount, double totalUsd, bool hasUnknownCustomModel})
  estimatePendingApiCost() {
    return _settings.estimateBatchCost(_selectedVisiblePaneIndices());
  }

  Future<ApiCostSummary> getApiCostSummary() =>
      _libraryRepository.getApiCostSummary();

  Future<void> clearApiCostLogs() async {
    await _libraryRepository.clearApiCostLogs();
    if (!_isDisposed) {
      _safeNotifyListeners();
    }
  }

  Future<void> startApiAutoBatch({
    required String prompt,
    int? targetCount,
    double? maxCostUsd,
    bool clearMaxCostUsd = false,
  }) async {
    if (_isDisposed || isAnyBatchOrBroadcastRunning) return;
    if (_mode == WorkspaceMode.webview && isSyncingWebviewSettings) {
      _lastGlobalNotice = 'WebView 設定を同期中のため完了をお待ちください。';
      _safeNotifyListeners();
      return;
    }
    var effectivePrompt = prompt.trim();
    String? promptOptimizationError;
    var recordedPromptHistory = false;
    var variationOffset = 0;
    var batchRefsSnapshot = List<ReferenceImageItem>.of(_referenceImages);
    final refHolds = _acquireTempRefHolds(
      batchRefsSnapshot.map((e) => e.filePath),
    );
    _runSettingsLockFromSeq = _latestSettingsMutationSeq + 1;
    try {
      await _apiBatch.startAutoBatch(
        targetCountOverride: targetCount,
        maxCostUsdOverride: maxCostUsd,
        clearMaxCostUsd: clearMaxCostUsd,
        prepareBeforeStart: () async {
          final pendingInit = _initializingFuture;
          if (pendingInit != null) {
            try {
              await pendingInit;
            } catch (_) {}
          }
          final pendingSettings = _settingsMutationQueue;
          if (pendingSettings != null) {
            try {
              await pendingSettings;
            } catch (_) {}
          }
          _runSettingsLockFromSeq = null;
          if (!_isDisposed) {
            batchRefsSnapshot = List<ReferenceImageItem>.of(_referenceImages);
            final newHolds = _acquireTempRefHolds(
              batchRefsSnapshot
                  .map((e) => e.filePath)
                  .where(
                    (path) => !refHolds.contains(_normalizePathForCompare(path)),
                  ),
            );
            refHolds.addAll(newHolds);
          }
          if (!_isDisposed) {
            if (_apiBatch.stopRequested || _mode != WorkspaceMode.api) {
              return;
            }
            final preValidationError = _validateApiBatchStart(
              effectivePrompt,
              batchRefsSnapshot,
            );
            if (preValidationError != null) {
              promptOptimizationError = preValidationError;
              return;
            }
            final optimized = await _resolvePromptBeforeSend(effectivePrompt);
            if (_isDisposed) return;
            if (optimized == null) {
              promptOptimizationError =
                  _lastGlobalNotice ?? 'プロンプトの自動最適化に失敗しました。';
            } else {
              effectivePrompt = optimized;
            }
          }
        },
        isBroadcasting: () =>
            _isBroadcasting ||
            _isHeadlessPreStarting ||
            _headlessBatch.isStarting ||
            _headlessBatch.isRunning ||
            _headlessBatch.isCleaningUp,
        isApiMode: () => _mode == WorkspaceMode.api,
        selectedTargets: _selectedVisiblePaneIndices,
        validateBeforeStart: () {
          if (promptOptimizationError != null) {
            return promptOptimizationError;
          }
          return _validateApiBatchStart(effectivePrompt, batchRefsSnapshot);
        },
        estimateRoundCostUsd: (roundTargets) =>
            _settings.estimateBatchCost(roundTargets).totalUsd,
        hasUnknownModelCost: (roundTargets) =>
            _settings.estimateBatchCost(roundTargets).hasUnknownCustomModel,
        prepareRound: () async {
          final pendingSettings = _settingsMutationQueue;
          if (pendingSettings != null) {
            try {
              await pendingSettings;
            } catch (_) {}
          }
        },
        runRound: (roundTargets) async {
          final expanded = PromptVariationUtils.assignPromptsToPanes(
            template: effectivePrompt,
            targets: roundTargets,
            enabled: _promptVariationMode,
            startOffset: variationOffset,
          );
          variationOffset += roundTargets.length;
          final perPanePrompts = expanded.values.any(
            (p) => p != effectivePrompt,
          )
              ? expanded
              : null;
          if (!recordedPromptHistory && effectivePrompt.isNotEmpty) {
            recordedPromptHistory = true;
            safeUnawaited(_recordPromptHistorySafe(effectivePrompt));
          }
          final pendingSettings = _settingsMutationQueue;
          _isBroadcasting = true;
          _isBroadcastWaitingSettings = pendingSettings != null;
          final broadcastDone = Completer<void>();
          _broadcastCompletion = broadcastDone.future;
          _safeNotifyListeners();
          try {
            if (pendingSettings != null) {
              try {
                await pendingSettings;
              } catch (_) {}
            }
            _isBroadcastWaitingSettings = false;
            if (_isDisposed || _apiBatch.stopRequested) {
              return (successCount: 0, estimatedCostUsd: 0.0, cancelled: true);
            }
            return await _broadcastToGeminiApi(
              prompt: effectivePrompt,
              targets: roundTargets,
              perPanePrompts: perPanePrompts,
              referenceImagesOverride: batchRefsSnapshot,
            );
          } finally {
            _isBroadcasting = false;
            _isBroadcastWaitingSettings = false;
            _broadcastCompletion = null;
            if (!broadcastDone.isCompleted) {
              broadcastDone.complete();
            }
            _safeNotifyListeners();
          }
        },
        setGlobalNotice: _setGlobalNotice,
      );
    } finally {
      _runSettingsLockFromSeq = null;
      _releaseTempRefHolds(refHolds);
    }
  }

  Future<({int successCount, double estimatedCostUsd, bool cancelled})>
  _broadcastToGeminiApi({
    required String prompt,
    required List<int> targets,
    Map<int, String>? perPanePrompts,
    List<ReferenceImageItem>? referenceImagesOverride,
  }) async {
    final refsSnapshot = List<ReferenceImageItem>.of(
      referenceImagesOverride ?? _referenceImages,
    );
    final apiKey = _settings.geminiApiKey;
    final modelId = _settings.effectiveApiModelId;
    final perPaneModelIds = <int, String>{
      for (final i in targets) i: _settings.effectiveModelIdForPane(i),
    };
    final perPaneImageSizes = <int, String?>{
      for (final i in targets)
        i: _settings.effectiveImageSizeApiValueForPane(i),
    };
    final perPaneResolutions = <int, ImageResolution>{
      for (final i in targets) i: _settings.effectiveResolutionForPane(i),
    };
    final perPaneThinkingLevels = <int, String?>{
      for (final i in targets)
        i: _settings.effectiveThinkingLevelApiValueForPane(i),
    };
    final preflightError = _validateApiPreflight(
      apiKey: apiKey,
      modelId: modelId,
      targets: targets,
      refCount: refsSnapshot.length,
    );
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
        if (targets.isNotEmpty) {
          _webView.notifyPaneStatesChanged();
        }
      });
      if (targets.isEmpty) {
        _safeNotifyListeners();
      }
      return (successCount: 0, estimatedCostUsd: 0.0, cancelled: false);
    }

    final referencePaths = refsSnapshot.map((e) => e.filePath).toList();
    final aspectRatio = _settings.aspectRatio;
    final imageSize = _settings.effectiveImageSizeApiValue;
    final thinkingLevel = _settings.effectiveThinkingLevelApiValue;
    final systemInstruction = isAdvancedMode
        ? _settings.apiSystemInstruction.trim()
        : '';
    final temperature = isAdvancedMode ? _settings.apiTemperature : null;
    final staggerIntervalMs =
        (targets.length > 1 && _settings.broadcastStaggerEnabled)
        ? _settings.broadcastStaggerIntervalMs.clamp(0, 60000)
        : 0;
    final staggerDelays = computeBroadcastDelays(
      targets: targets,
      staggerEnabled: targets.length > 1 && _settings.broadcastStaggerEnabled,
      intervalMs: staggerIntervalMs,
    );

    final batchCancelToken = GeminiCancelToken();
    if (targets.length > 1 || _activeApiBatchCancelToken == null) {
      _activeApiBatchCancelToken = batchCancelToken;
    }
    final perPaneCancelTokens = <int, GeminiCancelToken>{};
    final paneTokens = <int, int>{};
    _runCoalesced(() {
      for (final paneIndex in targets) {
        final delayMs = staggerDelays[paneIndex] ?? 0;
        paneTokens[paneIndex] = ++_apiGenerationSeq[paneIndex];
        final pToken = GeminiCancelToken();
        perPaneCancelTokens[paneIndex] = pToken;
        _activePaneCancelTokens[paneIndex] = pToken;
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
      if (targets.isNotEmpty) {
        _webView.notifyPaneStatesChanged();
      }
    });

    final refHolds = _acquireTempRefHolds(referencePaths);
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
          if (!_isDisposed) {
            _activeApiSessionIds.add(session.id);
          }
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
    var completedPaneCount = 0;
    var cancelledCount = 0;
    var roundCostUsd = 0.0;
    bool isAllTargetsCancelled() =>
        _isDisposed ||
        batchCancelToken.isCancelled ||
        (perPaneCancelTokens.isNotEmpty &&
            perPaneCancelTokens.values.every((t) => t.isCancelled));
    try {
      try {
        await ReferenceImageItem.validateMetadataList(
          refsSnapshot,
          maxSingleBytes: GeminiApiService.maxFilesApiSingleBytes,
          maxTotalBytes: GeminiApiService.maxFilesApiTotalBytes,
          singleLimitLabel: 'Files API 上限 (100MB)',
          totalLimitLabel: 'Files API 合計上限 (250MB)',
          isCancelled: isAllTargetsCancelled,
        );
      } on FormatException catch (e) {
        if (_isDisposed || isAllTargetsCancelled()) {
          return (
            successCount: 0,
            estimatedCostUsd: 0.0,
            cancelled: true,
          );
        }
        final msg = e.message;
        var updatedAny = false;
        _runCoalesced(() {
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
              updatedAny = true;
            }
          }
          _lastGlobalNotice = msg;
          if (updatedAny) {
            _webView.notifyPaneStatesChanged();
          }
        });
        if (!updatedAny) {
          _safeNotifyListeners();
        }
        return (successCount: 0, estimatedCostUsd: 0.0, cancelled: false);
      }
      if (_isDisposed || isAllTargetsCancelled()) {
        return (
          successCount: 0,
          estimatedCostUsd: 0.0,
          cancelled: true,
        );
      }

      await _geminiApiService.generateParallel(
        paneIndices: targets,
        apiKey: apiKey,
        modelId: modelId,
        prompt: prompt,
        referenceImages: refsSnapshot,
        aspectRatio: aspectRatio,
        imageSize: imageSize,
        thinkingLevel: thinkingLevel,
        systemInstruction: systemInstruction,
        temperature: temperature,
        autoResizeReferenceImages: _settings.autoResizeReferenceImages,
        useFilesApiFallback: true,
        perPanePrompts: perPanePrompts,
        perPaneModelIds: perPaneModelIds,
        perPaneImageSizes: perPaneImageSizes,
        perPaneThinkingLevels: perPaneThinkingLevels,
        cancelToken: batchCancelToken,
        perPaneCancelTokens: perPaneCancelTokens,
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
          if (result.isCancelled) {
            cancelledCount++;
            _webView.updatePaneState(
              result.paneIndex,
              (s) => s.copyWith(
                isApiGenerating: false,
                clearApiError: true,
                lastStatusMessage: '中止済み',
              ),
            );
            return;
          }
          if (result.isSuccess && result.imageBytes != null) {
            final paneModelId =
                perPaneModelIds[result.paneIndex] ?? modelId;
            final paneResolution =
                perPaneResolutions[result.paneIndex] ??
                _settings.effectiveResolutionForPane(result.paneIndex);
            final allImages = result.allImages;
            final usage = result.usageMetadata;
            if (usage != null) {
              _lastApiUsageMetadata = usage;
              debugPrint(
                'Gemini API usage ($paneModelId/${paneResolution.apiValue}): '
                'prompt=${usage.promptTokenCount}, '
                'candidates=${usage.candidatesTokenCount}, '
                'thoughts=${usage.thoughtsTokenCount}, '
                'total=${usage.totalTokenCount}',
              );
            }
            final paneUnitUsd =
                GeminiImageModelPreset.estimateApproxUsdForModel(
                  modelId: paneModelId,
                  resolution: paneResolution,
                );
            final billedCount = allImages.length;
            final paneUsd = paneUnitUsd * billedCount;
            roundCostUsd += paneUsd;
            try {
              await _libraryRepository.recordApiCostLog(
                modelId: paneModelId,
                resolution: paneResolution.apiValue,
                imageCount: billedCount,
                estimatedUsd: paneUsd,
              );
            } catch (e) {
              debugPrint('recordApiCostLog failed: ${e.runtimeType}');
            }
            if (_isDisposed ||
                paneTokens[result.paneIndex] !=
                    _apiGenerationSeq[result.paneIndex]) {
              return;
            }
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
              final savedRecords = <GeneratedImageRecord>[];
              for (final img in allImages) {
                if (_isDisposed ||
                    paneTokens[result.paneIndex] !=
                        _apiGenerationSeq[result.paneIndex] ||
                    _library.isSessionDeleted(session.id)) {
                  break;
                }
                final rec = await _library.persistImageBytes(
                  sessionId: session.id,
                  paneIndex: result.paneIndex,
                  bytes: img.bytes,
                  mimeType: img.mimeType,
                  sourceMode: WorkspaceMode.api,
                  modelId: paneModelId,
                  durationMs: result.durationMs,
                  captionText: result.captionText,
                );
                savedRecords.add(rec);
              }
              if (_isDisposed ||
                  paneTokens[result.paneIndex] !=
                      _apiGenerationSeq[result.paneIndex]) {
                return;
              }
              if (_library.isSessionDeleted(session.id) ||
                  savedRecords.isEmpty) {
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
              completedPaneCount++;
              successCount += savedRecords.length;
              _runCoalesced(() {
                _webView.updatePaneState(
                  result.paneIndex,
                  (s) => s.copyWith(
                    isApiGenerating: false,
                    latestRecord: savedRecords.last,
                    clearApiError: true,
                    lastStatusMessage:
                        '完了 (${(result.durationMs / 1000).toStringAsFixed(1)}s)',
                  ),
                  notify: false,
                );
                _webView.notifyPaneStatesChanged();
                for (var idx = 0; idx < savedRecords.length; idx++) {
                  _library.recordSavedImage(
                    session.id,
                    savedRecords[idx],
                    promoteToLatest: true,
                    notify: idx == savedRecords.length - 1,
                  );
                }
              });
            } catch (e) {
              if (_isDisposed ||
                  paneTokens[result.paneIndex] !=
                      _apiGenerationSeq[result.paneIndex]) {
                return;
              }
              final activeCreatedSession = createdSession;
              if (activeCreatedSession != null &&
                  _library.isSessionDeleted(activeCreatedSession.id)) {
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
      final sessionIdToRelease = createdSession?.id;
      if (sessionIdToRelease != null) {
        _activeApiSessionIds.remove(sessionIdToRelease);
      }
      _releaseTempRefHolds(refHolds);
      if (identical(_activeApiBatchCancelToken, batchCancelToken)) {
        _activeApiBatchCancelToken = null;
      }
      var cleanedAnyPane = false;
      _runCoalesced(() {
        for (final paneIndex in targets) {
          if (identical(
            _activePaneCancelTokens[paneIndex],
            perPaneCancelTokens[paneIndex],
          )) {
            _activePaneCancelTokens.remove(paneIndex);
          }
          if (paneTokens[paneIndex] == _apiGenerationSeq[paneIndex] &&
              paneStates[paneIndex].isApiGenerating) {
            final paneCancelled =
                batchCancelToken.isCancelled ||
                (perPaneCancelTokens[paneIndex]?.isCancelled ?? false);
            _webView.updatePaneState(
              paneIndex,
              (s) => s.copyWith(
                isApiGenerating: false,
                apiError: paneCancelled ? null : '生成処理が中断されました。',
                clearApiError: paneCancelled,
                lastStatusMessage: paneCancelled ? '中止済み' : 'エラー',
              ),
              notify: false,
            );
            cleanedAnyPane = true;
          }
        }
        if (cleanedAnyPane) {
          _webView.notifyPaneStatesChanged();
        }
      });
    }

    if (_isDisposed) {
      return (
        successCount: successCount,
        estimatedCostUsd: roundCostUsd,
        cancelled: true,
      );
    }
    final batchCancelled = batchCancelToken.isCancelled;
    final allPanesCancelled =
        perPaneCancelTokens.isNotEmpty &&
        perPaneCancelTokens.values.every((t) => t.isCancelled);
    final anyCancelled = batchCancelled || cancelledCount > 0 || allPanesCancelled;
    if (!_apiBatch.isRunning) {
      if (successCount != completedPaneCount) {
        _lastGlobalNotice = anyCancelled
            ? 'Gemini API: 生成を中止しました（${targets.length} 画面中 $completedPaneCount 画面完了・計 $successCount 枚保存済み）。'
            : 'Gemini API: ${targets.length} 画面中 $completedPaneCount 画面完了・計 $successCount 枚の画像を生成・保存しました。';
      } else {
        _lastGlobalNotice = anyCancelled
            ? 'Gemini API: 生成を中止しました（${targets.length} 枚中 $successCount 枚保存済み）。'
            : 'Gemini API: ${targets.length} 枚中 $successCount 枚の画像を生成・保存しました。';
      }
    }
    await _refreshLibraryAfterOperation();
    return (
      successCount: successCount,
      estimatedCostUsd: roundCostUsd,
      cancelled: batchCancelled || allPanesCancelled,
    );
  }

  Future<void> regenerateSingleApiPane({
    required int paneIndex,
    required String prompt,
  }) async {
    if (_isDisposed) return;
    if (_mode != WorkspaceMode.api) return;
    if (isAnyBatchOrBroadcastRunning) return;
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

    final refHolds = _acquireTempRefHolds(
      _referenceImages.map((e) => e.filePath),
    );
    _pendingSingleRegeneratePanes.add(paneIndex);
    _safeNotifyListeners();
    try {
      final pendingInit = _initializingFuture;
      if (pendingInit != null) {
        try {
          await pendingInit;
        } catch (_) {}
      }
      final pendingSettings = _settingsMutationQueue;
      if (pendingSettings != null) {
        try {
          await pendingSettings;
        } catch (_) {}
      }
      if (_isDisposed ||
          _mode != WorkspaceMode.api ||
          isAnyBatchOrBroadcastRunning ||
          paneIndex >= activePaneCount ||
          paneStates[paneIndex].isApiGenerating) {
        return;
      }
      final refsSnapshot = List<ReferenceImageItem>.of(_referenceImages);
      final postMutationHolds = _acquireTempRefHolds(
        refsSnapshot
            .map((e) => e.filePath)
            .where((path) => !refHolds.contains(_normalizePathForCompare(path))),
      );
      refHolds.addAll(postMutationHolds);
      if (trimmedPrompt.isEmpty && refsSnapshot.isEmpty) {
        _lastGlobalNotice = 'プロンプトまたは参照画像を入力してください。';
        return;
      }
      final apiPreflightError = _validateApiPreflight(
        apiKey: _settings.geminiApiKey,
        modelId: _settings.effectiveApiModelId,
        targets: [paneIndex],
        refCount: refsSnapshot.length,
      );
      if (apiPreflightError != null) {
        _lastGlobalNotice = apiPreflightError;
        return;
      }
      final resolvedPrompt = await _resolvePromptBeforeSend(
        trimmedPrompt,
        restoreToPromptBar: false,
      );
      if (_isDisposed || resolvedPrompt == null) return;
      final selectedTargets = _selectedVisiblePaneIndices();
      final variationTargets = selectedTargets.contains(paneIndex)
          ? selectedTargets
          : List<int>.generate(activePaneCount, (i) => i);
      final assigned = PromptVariationUtils.assignPromptsToPanes(
        template: resolvedPrompt,
        targets: variationTargets,
        enabled: _promptVariationMode,
      );
      final panePrompt = assigned[paneIndex] ?? resolvedPrompt;
      await _broadcastToGeminiApi(
        prompt: resolvedPrompt,
        targets: [paneIndex],
        perPanePrompts: panePrompt == resolvedPrompt
            ? null
            : {paneIndex: panePrompt},
        referenceImagesOverride: refsSnapshot,
      );
    } catch (e) {
      if (!_isDisposed) {
        _lastGlobalNotice = '再生成中にエラーが発生しました: $e';
        _safeNotifyListeners();
      }
    } finally {
      _releaseTempRefHolds(refHolds);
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

  Future<int> exportImageRecords({
    required GenerationSession session,
    required List<GeneratedImageRecord> records,
    required String targetDirectoryPath,
    bool includeMetadataJson = true,
  }) => _library.exportImageRecords(
    session: session,
    records: records,
    targetDirectoryPath: targetDirectoryPath,
    includeMetadataJson: includeMetadataJson,
  );

  Future<int> exportImageRecordsToSaf({
    required GenerationSession session,
    required List<GeneratedImageRecord> records,
    required Uri treeUri,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) => _library.exportImageRecordsToSaf(
    session: session,
    records: records,
    treeUri: treeUri,
    includeMetadataJson: includeMetadataJson,
    safWriter: safWriter,
  );

  Set<String> _protectedSessionIds() {
    final activeWeb = activeWebviewSessionId;
    return {
      if (activeWeb != null) activeWeb,
      ..._activeApiSessionIds,
    };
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
    if (_isDisposed) {
      return AddToReferenceResult.missingFile;
    }
    if (isAnyBatchOrBroadcastRunning || hasActiveApiGeneration) {
      _rejectIfBroadcasting('参照画像の追加');
      return AddToReferenceResult.busy;
    }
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
    if (hasActiveApiGeneration) {
      _lastGlobalNotice =
          'Gemini API 生成中は過去セッションの復元はできません。完了後にもう一度お試しください。';
      _safeNotifyListeners();
      return null;
    }

    final restoreSeq = ++_restoreSessionSeq;
    final restoredRefs = <ReferenceImageItem>[];
    final seenKeys = <String>{};
    var skippedMissing = 0;
    var skippedLimit = 0;

    for (final rawPath in session.referenceImagePaths) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty) continue;
      if (!ImageMediaUtils.isSupportedImagePath(trimmed)) {
        skippedMissing++;
        continue;
      }
      final file = File(trimmed);
      if (!await file.exists()) {
        skippedMissing++;
        continue;
      }
      if (_isDisposed || restoreSeq != _restoreSessionSeq) return null;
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
      } else {
        skippedLimit++;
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

    return _enqueueSettingsMutation(() async {
      if (_isDisposed || restoreSeq != _restoreSessionSeq) return null;
      if (_rejectIfBroadcasting('過去セッションの復元')) return null;
      if (hasActiveApiGeneration) {
        _lastGlobalNotice =
            'Gemini API 生成中は過去セッションの復元はできません。完了後にもう一度お試しください。';
        _safeNotifyListeners();
        return null;
      }

      final previousWebContentMode = _webViewContentMode;
      final previousActiveCount = activePaneCount;
      final needsWebContentSwitchToImage =
          session.sourceMode == WorkspaceMode.webview &&
          previousWebContentMode != WebViewContentMode.image;
      final targetWebContentMode = needsWebContentSwitchToImage
          ? WebViewContentMode.image
          : previousWebContentMode;
      final preUpdateImageUrl = _settings.aiStudioImageUrl;
      var contentModeSeqSnapshot = _webViewContentModeSeq;

      final current = _settings;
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
      List<String> previousRefPaths = const [];
      await _applySettingsUpdate(
        next,
        modeOverride: session.sourceMode,
        webViewContentModeOverride: targetWebContentMode,
        onPersisted: () {
          _mode = session.sourceMode;
          if (!_isInitialized) {
            _modeMutatedBeforeInit = true;
          }
          if (needsWebContentSwitchToImage) {
            _webViewContentMode = WebViewContentMode.image;
            if (!_isInitialized) {
              _webViewContentModeMutatedBeforeInit = true;
            }
            contentModeSeqSnapshot = ++_webViewContentModeSeq;
          } else if (_mode != WorkspaceMode.webview) {
            _webView.cancelPendingSettingsSync();
          }
          previousRefPaths = _referenceImages
              .map((e) => e.filePath)
              .toList(growable: false);
          _referenceImages
            ..clear()
            ..addAll(restoredRefs);
          _lastRestoredPrompt = session.prompt;
          _promptRestoreSeq++;
          _workspaceNavigationSeq++;
        },
      );
      if (_isDisposed) return null;

      await _cleanupUnreferencedTempFilesAsync(previousRefPaths);
      if (_isDisposed) return null;

      if (needsWebContentSwitchToImage &&
          _settings.aiStudioImageUrl == preUpdateImageUrl) {
        await _webView.navigateForContentModeSwitch(
          nextMode: WebViewContentMode.image,
          contentModeSeq: contentModeSeqSnapshot,
          currentContentModeSeq: () => _webViewContentModeSeq,
        );
        if (_isDisposed) return null;
      } else if (session.sourceMode == WorkspaceMode.webview &&
          !needsWebContentSwitchToImage &&
          _settings.aiStudioImageUrl == preUpdateImageUrl) {
        await _webView.applyRunSettingsToWebviews(silent: true);
        if (_isDisposed) return null;
      }

      if (activePaneCount < previousActiveCount || activePaneCount == 1) {
        _ensureVisibleTargetPaneSelected();
      } else {
        _clampFocusedPaneToActiveCount();
      }

      final details = <String>[
        if (skippedMissing > 0)
          '移動・削除済みの参照画像 $skippedMissing 枚をスキップしました',
        if (skippedLimit > 0)
          '上限${GeminiApiService.maxReferenceImageCount}枚を超えた参照画像 $skippedLimit 枚をスキップしました',
      ];
      final message = details.isEmpty
          ? 'セッションをワークスペースへ復元しました。'
          : 'セッションをワークスペースへ復元しました（${details.join('、')}）。';
      _lastGlobalNotice = message;
      _safeNotifyListeners();

      return SessionRestoreResult(
        restoredReferenceCount: restoredRefs.length,
        skippedMissingReferenceCount: skippedMissing,
        skippedLimitReferenceCount: skippedLimit,
        message: message,
      );
    });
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

  /// Prompts the user to save a single generated image using the platform save
  /// dialog (Downloads on desktop by default, SAF document picker on Android).
  Future<Uri?> saveGeneratedImage(
    GeneratedImageRecord record, {
    String? dialogTitle,
  }) {
    final safeMime = ImageMediaUtils.sanitizeMimeType(record.mimeType);
    var ext = p.extension(record.filePath).toLowerCase();
    if (!ImageMediaUtils.supportedImageExtensions.contains(ext)) {
      ext = ImageMediaUtils.extensionForMime(safeMime);
    }
    final fileName =
        'aistudio_${record.createdAt.millisecondsSinceEpoch}_pane${record.paneIndex + 1}$ext';
    return _imagePlatformActions.saveImageFile(
      record.filePath,
      fileName: fileName,
      mimeType: safeMime,
      dialogTitle: dialogTitle ?? '画像を保存',
    );
  }
}
