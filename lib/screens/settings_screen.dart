import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../widgets/api_advanced_params_dialog.dart';
import '../widgets/api_cost_summary_card.dart';
import '../widgets/library_storage_card.dart';
import '../widgets/ui_helpers.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.controller,
    this.isActive = true,
  });

  final WorkspaceController controller;
  final bool isActive;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  static const String _urlErrorMessage =
      'http:// または https:// で始まる有効な URL を入力してください（空白・制御文字・ユーザー情報・バックスラッシュ不可、Google 公式ドメインは https:// 必須）。';
  static const String _customUaErrorMessage =
      'カスタム User-Agent は ${AppSettings.maxCustomUserAgentLength} 文字以内で、ASCII 印字可能文字のみ（制御文字・非 ASCII 不可）にしてください。';
  static const String _apiKeyErrorMessage =
      'API キーに無効な制御文字・空白・非 ASCII 文字が含まれているか、${AppSettings.maxApiKeyLength} 文字を超えています。';
  static const String _modelIdErrorMessage =
      'モデル ID は半角英数字・ドット・ハイフン・アンダースコアのみで ${AppSettings.maxModelIdLength} 文字以内に指定してください（"models/" のみは不可）。';

  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _customModelCtrl;
  late final TextEditingController _promptOptimizationModelCtrl;
  late final TextEditingController _aiStudioUrlCtrl;
  late final TextEditingController _aiStudioImageUrlCtrl;
  late final TextEditingController _customUaCtrl;
  late final TextEditingController _account1LabelCtrl;
  late final TextEditingController _account2LabelCtrl;
  late final TextEditingController _account3LabelCtrl;
  late final TextEditingController _account4LabelCtrl;
  late final TextEditingController _selectorJsonCtrl;
  late final AppLifecycleListener _lifecycleListener;
  Timer? _staggerSaveDebounce;

  late AppSettings _lastSyncedSettings;
  late String _lastSyncedSelectorPrettyJson;
  late bool _observedIsBusy;
  late bool _observedSupportsMultiAccount;
  bool _pendingRebuildWhileInactive = false;
  int? _pendingSliderStaggerMs;
  bool _obscureApiKey = true;
  bool _testingConnection = false;
  bool _isSaving = false;
  bool _isConfirmingDiscard = false;
  int _connectionTestSeq = 0;
  final Set<int> _loggingOutAccounts = {};
  String? _connectionMessage;
  bool _connectionOk = false;
  String? _selectorError;
  String? _apiKeyError;
  String? _customModelError;
  String? _promptOptimizationModelError;
  String? _urlError;
  String? _imageUrlError;
  String? _uaError;
  int _dropdownResetSeq = 0;
  bool _wasDirty = false;
  late String _prevApiKeyText;
  late String _prevCustomModelText;
  late String _prevPromptOptModelText;
  late String _prevUrlText;
  late String _prevImageUrlText;
  late String _prevCustomUaText;
  late String _prevSelectorJsonText;

  bool _isControllerBusy(WorkspaceController ctrl) =>
      ctrl.isAnyBatchOrBroadcastRunning || ctrl.hasActiveApiGeneration;

  bool _computeIsDirty() {
    final s = _lastSyncedSettings;
    final maxAccounts = s.webViewAccountMode.maxAccountCount;
    return _apiKeyCtrl.text != s.geminiApiKey ||
        _customModelCtrl.text != s.customApiModelId ||
        _promptOptimizationModelCtrl.text != s.promptOptimizationModelId ||
        _aiStudioUrlCtrl.text != s.aiStudioUrl ||
        _aiStudioImageUrlCtrl.text != s.aiStudioImageUrl ||
        (s.userAgentPreset == UserAgentPreset.custom &&
            _customUaCtrl.text != s.customUserAgent) ||
        _account1LabelCtrl.text != s.account1Label ||
        (maxAccounts >= 2 && _account2LabelCtrl.text != s.account2Label) ||
        (maxAccounts >= 3 && _account3LabelCtrl.text != s.account3Label) ||
        (maxAccounts >= 4 && _account4LabelCtrl.text != s.account4Label) ||
        _selectorJsonCtrl.text != _lastSyncedSelectorPrettyJson;
  }

  void _resetControllersToSettings(AppSettings s) {
    _lastSyncedSettings = s;
    _lastSyncedSelectorPrettyJson = s.selectorConfig.toPrettyJson();
    _apiKeyCtrl.text = s.geminiApiKey;
    _customModelCtrl.text = s.customApiModelId;
    _promptOptimizationModelCtrl.text = s.promptOptimizationModelId;
    _aiStudioUrlCtrl.text = s.aiStudioUrl;
    _aiStudioImageUrlCtrl.text = s.aiStudioImageUrl;
    _customUaCtrl.text = s.customUserAgent;
    _account1LabelCtrl.text = s.account1Label;
    _account2LabelCtrl.text = s.account2Label;
    _account3LabelCtrl.text = s.account3Label;
    _account4LabelCtrl.text = s.account4Label;
    _selectorJsonCtrl.text = _lastSyncedSelectorPrettyJson;
    _recordPrevTexts();
  }

  void _onFormFieldChanged() {
    if (!mounted) return;
    var needsRebuild = false;
    if (_apiKeyCtrl.text != _prevApiKeyText) {
      _prevApiKeyText = _apiKeyCtrl.text;
      _connectionTestSeq++;
      if (_testingConnection ||
          _apiKeyError != null ||
          _connectionMessage != null ||
          _connectionOk) {
        _testingConnection = false;
        _apiKeyError = null;
        _connectionMessage = null;
        _connectionOk = false;
        needsRebuild = true;
      }
    }
    if (_customModelCtrl.text != _prevCustomModelText) {
      _prevCustomModelText = _customModelCtrl.text;
      _connectionTestSeq++;
      if (_testingConnection ||
          _customModelError != null ||
          _connectionMessage != null ||
          _connectionOk) {
        _testingConnection = false;
        _customModelError = null;
        _connectionMessage = null;
        _connectionOk = false;
        needsRebuild = true;
      }
    }
    if (_promptOptimizationModelCtrl.text != _prevPromptOptModelText) {
      _prevPromptOptModelText = _promptOptimizationModelCtrl.text;
      if (_promptOptimizationModelError != null) {
        _promptOptimizationModelError = null;
        needsRebuild = true;
      }
    }
    if (_aiStudioUrlCtrl.text != _prevUrlText) {
      _prevUrlText = _aiStudioUrlCtrl.text;
      if (_urlError != null) {
        _urlError = null;
        needsRebuild = true;
      }
    }
    if (_aiStudioImageUrlCtrl.text != _prevImageUrlText) {
      _prevImageUrlText = _aiStudioImageUrlCtrl.text;
      if (_imageUrlError != null) {
        _imageUrlError = null;
        needsRebuild = true;
      }
    }
    if (_customUaCtrl.text != _prevCustomUaText) {
      _prevCustomUaText = _customUaCtrl.text;
      if (_uaError != null) {
        _uaError = null;
        needsRebuild = true;
      }
    }
    if (_selectorJsonCtrl.text != _prevSelectorJsonText) {
      _prevSelectorJsonText = _selectorJsonCtrl.text;
      if (_selectorError != null) {
        _selectorError = null;
        needsRebuild = true;
      }
    }
    final nextDirty = _computeIsDirty();
    if (nextDirty != _wasDirty) {
      _wasDirty = nextDirty;
      needsRebuild = true;
    }
    if (needsRebuild) {
      setState(() {});
    }
  }

  void _recordPrevTexts() {
    _prevApiKeyText = _apiKeyCtrl.text;
    _prevCustomModelText = _customModelCtrl.text;
    _prevPromptOptModelText = _promptOptimizationModelCtrl.text;
    _prevUrlText = _aiStudioUrlCtrl.text;
    _prevImageUrlText = _aiStudioImageUrlCtrl.text;
    _prevCustomUaText = _customUaCtrl.text;
    _prevSelectorJsonText = _selectorJsonCtrl.text;
    _wasDirty = _computeIsDirty();
  }

  void _maskApiKeyIfShown() {
    if (!_obscureApiKey && mounted) {
      setState(() => _obscureApiKey = true);
    } else {
      _obscureApiKey = true;
    }
  }

  @override
  void initState() {
    super.initState();
    final s = widget.controller.settings;
    _lastSyncedSettings = s;
    _lastSyncedSelectorPrettyJson = s.selectorConfig.toPrettyJson();
    _observedIsBusy = _isControllerBusy(widget.controller);
    _observedSupportsMultiAccount = widget.controller.supportsMultiAccount;
    _apiKeyCtrl = TextEditingController(text: s.geminiApiKey);
    _customModelCtrl = TextEditingController(text: s.customApiModelId);
    _promptOptimizationModelCtrl = TextEditingController(
      text: s.promptOptimizationModelId,
    );
    _aiStudioUrlCtrl = TextEditingController(text: s.aiStudioUrl);
    _aiStudioImageUrlCtrl = TextEditingController(text: s.aiStudioImageUrl);
    _customUaCtrl = TextEditingController(text: s.customUserAgent);
    _account1LabelCtrl = TextEditingController(text: s.account1Label);
    _account2LabelCtrl = TextEditingController(text: s.account2Label);
    _account3LabelCtrl = TextEditingController(text: s.account3Label);
    _account4LabelCtrl = TextEditingController(text: s.account4Label);
    _selectorJsonCtrl = TextEditingController(
      text: _lastSyncedSelectorPrettyJson,
    );
    _recordPrevTexts();
    for (final c in _allControllers) {
      c.addListener(_onFormFieldChanged);
    }
    _lifecycleListener = AppLifecycleListener(
      onInactive: _maskApiKeyIfShown,
      onHide: _maskApiKeyIfShown,
      onPause: _maskApiKeyIfShown,
    );
    widget.controller.addListener(_handleExternalSettingsChange);
  }

  List<TextEditingController> get _allControllers => [
    _apiKeyCtrl,
    _customModelCtrl,
    _promptOptimizationModelCtrl,
    _aiStudioUrlCtrl,
    _aiStudioImageUrlCtrl,
    _customUaCtrl,
    _account1LabelCtrl,
    _account2LabelCtrl,
    _account3LabelCtrl,
    _account4LabelCtrl,
    _selectorJsonCtrl,
  ];

  @override
  void didUpdateWidget(covariant SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive && !widget.isActive) {
      _obscureApiKey = true;
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_handleExternalSettingsChange);
      widget.controller.addListener(_handleExternalSettingsChange);
      _staggerSaveDebounce?.cancel();
      _pendingSliderStaggerMs = null;
      _connectionTestSeq++;
      _testingConnection = false;
      _isSaving = false;
      _isConfirmingDiscard = false;
      _obscureApiKey = true;
      _loggingOutAccounts.clear();
      _dropdownResetSeq++;
      _connectionMessage = null;
      _connectionOk = false;
      _selectorError = null;
      _apiKeyError = null;
      _customModelError = null;
      _promptOptimizationModelError = null;
      _urlError = null;
      _imageUrlError = null;
      _uaError = null;
      _pendingRebuildWhileInactive = false;
      _observedIsBusy = _isControllerBusy(widget.controller);
      _observedSupportsMultiAccount = widget.controller.supportsMultiAccount;
      _resetControllersToSettings(widget.controller.settings);
    } else if (!oldWidget.isActive && widget.isActive) {
      if (_pendingRebuildWhileInactive) {
        _pendingRebuildWhileInactive = false;
        _observedIsBusy = _isControllerBusy(widget.controller);
        _observedSupportsMultiAccount = widget.controller.supportsMultiAccount;
        _syncSettingsFields(widget.controller.settings);
      }
    }
  }

  void _syncSettingsFields(AppSettings next) {
    if (next == _lastSyncedSettings) return;

    void syncField(
      TextEditingController ctrl,
      String prevValue,
      String nextValue, {
      VoidCallback? onSynced,
    }) {
      if (ctrl.text == prevValue && prevValue != nextValue) {
        ctrl.text = nextValue;
        onSynced?.call();
      }
    }

    syncField(
      _apiKeyCtrl,
      _lastSyncedSettings.geminiApiKey,
      next.geminiApiKey,
      onSynced: () {
        _apiKeyError = null;
        _connectionMessage = null;
        _connectionOk = false;
      },
    );
    syncField(
      _customModelCtrl,
      _lastSyncedSettings.customApiModelId,
      next.customApiModelId,
      onSynced: () {
        _customModelError = null;
        _connectionMessage = null;
        _connectionOk = false;
      },
    );
    syncField(
      _promptOptimizationModelCtrl,
      _lastSyncedSettings.promptOptimizationModelId,
      next.promptOptimizationModelId,
      onSynced: () => _promptOptimizationModelError = null,
    );
    syncField(
      _aiStudioUrlCtrl,
      _lastSyncedSettings.aiStudioUrl,
      next.aiStudioUrl,
      onSynced: () => _urlError = null,
    );
    syncField(
      _aiStudioImageUrlCtrl,
      _lastSyncedSettings.aiStudioImageUrl,
      next.aiStudioImageUrl,
      onSynced: () => _imageUrlError = null,
    );
    syncField(
      _customUaCtrl,
      _lastSyncedSettings.customUserAgent,
      next.customUserAgent,
      onSynced: () => _uaError = null,
    );
    if (next.userAgentPreset != UserAgentPreset.custom) {
      _uaError = null;
    }
    syncField(
      _account1LabelCtrl,
      _lastSyncedSettings.account1Label,
      next.account1Label,
    );
    syncField(
      _account2LabelCtrl,
      _lastSyncedSettings.account2Label,
      next.account2Label,
    );
    syncField(
      _account3LabelCtrl,
      _lastSyncedSettings.account3Label,
      next.account3Label,
    );
    syncField(
      _account4LabelCtrl,
      _lastSyncedSettings.account4Label,
      next.account4Label,
    );
    if (_lastSyncedSettings.selectorConfig != next.selectorConfig) {
      final prevPretty = _lastSyncedSelectorPrettyJson;
      final nextPretty = next.selectorConfig.toPrettyJson();
      _lastSyncedSelectorPrettyJson = nextPretty;
      if (_selectorJsonCtrl.text == prevPretty && prevPretty != nextPretty) {
        _selectorJsonCtrl.text = nextPretty;
        _selectorError = null;
      }
    }
    _lastSyncedSettings = next;
    _recordPrevTexts();
  }

  void _handleExternalSettingsChange() {
    if (!mounted) return;
    final ctrl = widget.controller;
    final next = ctrl.settings;
    final nextIsBusy = _isControllerBusy(ctrl);
    final nextSupportsMulti = ctrl.supportsMultiAccount;
    final settingsChanged = next != _lastSyncedSettings;
    final relevantChanged =
        settingsChanged ||
        nextIsBusy != _observedIsBusy ||
        nextSupportsMulti != _observedSupportsMultiAccount;
    if (!relevantChanged) return;
    if (!widget.isActive) {
      _pendingRebuildWhileInactive = true;
      return;
    }
    _observedIsBusy = nextIsBusy;
    _observedSupportsMultiAccount = nextSupportsMulti;
    if (settingsChanged) {
      _syncSettingsFields(next);
    }
    setState(() {});
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleExternalSettingsChange);
    _lifecycleListener.dispose();
    _staggerSaveDebounce?.cancel();
    for (final c in _allControllers) {
      c
        ..removeListener(_onFormFieldChanged)
        ..dispose();
    }
    super.dispose();
  }

  String? _validateModelField(String rawText) {
    final trimmed = rawText.trim();
    if (trimmed.isEmpty) return null;
    final normalized = AppSettings.normalizeModelId(trimmed);
    if (normalized.isEmpty || !AppSettings.isValidModelId(normalized)) {
      return _modelIdErrorMessage;
    }
    return null;
  }

  void _commitStaggerInterval(int rounded) {
    _staggerSaveDebounce?.cancel();
    final activeCtrl = widget.controller;
    safeUnawaited(
      runGuardedUiAction(
        context,
        () => activeCtrl.setBroadcastStagger(intervalMs: rounded),
        errorPrefix: '送信間隔の保存に失敗しました',
      ).whenComplete(() {
        if (mounted &&
            identical(widget.controller, activeCtrl) &&
            _pendingSliderStaggerMs == rounded) {
          setState(() => _pendingSliderStaggerMs = null);
        }
      }),
    );
  }

  void _showSettingsSnackBar(String message) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.clearSnackBars();
    messenger?.showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.fromLTRB(16, 0, 16, 72 + bottomInset),
      ),
    );
  }

  Future<void> _saveAll() async {
    if (_isSaving) return;
    if (widget.controller.isAnyBatchOrBroadcastRunning ||
        widget.controller.hasActiveApiGeneration) {
      _showSettingsSnackBar('生成・一斉送信中は設定を保存できません。完了または停止後にお試しください。');
      return;
    }
    final rawUrl = _aiStudioUrlCtrl.text.trim();
    final resolvedUrl = rawUrl.isEmpty
        ? AppSettings.defaultAiStudioUrl
        : rawUrl;
    final nextUrlError = !AppSettings.isValidAiStudioUrl(resolvedUrl)
        ? _urlErrorMessage
        : null;

    final rawImageUrl = _aiStudioImageUrlCtrl.text.trim();
    final resolvedImageUrl = rawImageUrl.isEmpty
        ? AppSettings.defaultAiStudioImageUrl
        : rawImageUrl;
    final nextImageUrlError = !AppSettings.isValidAiStudioUrl(resolvedImageUrl)
        ? _urlErrorMessage
        : null;

    final isCustomUaPreset =
        widget.controller.settings.userAgentPreset == UserAgentPreset.custom;
    final customUa = _customUaCtrl.text.trim();
    final nextUaError =
        (isCustomUaPreset &&
            customUa.isNotEmpty &&
            !AppSettings.isValidCustomUserAgent(customUa))
        ? _customUaErrorMessage
        : null;

    final submittedSelectorText = _selectorJsonCtrl.text;
    SelectorConfig? parsedSelectors;
    String? nextSelectorError;
    try {
      parsedSelectors = SelectorConfig.tryParseStrictJson(
        submittedSelectorText,
      );
    } on FormatException catch (e) {
      nextSelectorError = e.message;
    } catch (e) {
      nextSelectorError = 'JSON 構文エラー: $e';
    }

    final apiKey = _apiKeyCtrl.text.trim();
    final nextApiKeyError =
        (apiKey.isNotEmpty && !AppSettings.isValidApiKey(apiKey))
        ? _apiKeyErrorMessage
        : null;

    final normalizedCustomModel = AppSettings.normalizeModelId(
      _customModelCtrl.text,
    );
    final nextCustomModelError = _validateModelField(_customModelCtrl.text);
    final normalizedPromptOptimizationModel = AppSettings.normalizeModelId(
      _promptOptimizationModelCtrl.text,
    );
    final nextPromptOptimizationModelError = _validateModelField(
      _promptOptimizationModelCtrl.text,
    );

    setState(() {
      _urlError = nextUrlError;
      _imageUrlError = nextImageUrlError;
      _uaError = nextUaError;
      _selectorError = nextSelectorError;
      _apiKeyError = nextApiKeyError;
      _customModelError = nextCustomModelError;
      _promptOptimizationModelError = nextPromptOptimizationModelError;
    });

    if (nextUrlError != null ||
        nextImageUrlError != null ||
        nextUaError != null ||
        nextSelectorError != null ||
        nextApiKeyError != null ||
        nextCustomModelError != null ||
        nextPromptOptimizationModelError != null ||
        parsedSelectors == null) {
      return;
    }

    final submittedApiKeyText = _apiKeyCtrl.text;
    final submittedCustomModelText = _customModelCtrl.text;
    final submittedPromptOptimizationModelText =
        _promptOptimizationModelCtrl.text;
    final submittedUrlText = _aiStudioUrlCtrl.text;
    final submittedImageUrlText = _aiStudioImageUrlCtrl.text;
    final submittedCustomUaText = _customUaCtrl.text;
    final submittedAcc1Text = _account1LabelCtrl.text;
    final submittedAcc2Text = _account2LabelCtrl.text;
    final submittedAcc3Text = _account3LabelCtrl.text;
    final submittedAcc4Text = _account4LabelCtrl.text;

    setState(() => _isSaving = true);
    final acc1Label = _account1LabelCtrl.text.trim().isEmpty
        ? 'アカウント1'
        : _account1LabelCtrl.text.trim();
    final acc2Label = _account2LabelCtrl.text.trim().isEmpty
        ? 'アカウント2'
        : _account2LabelCtrl.text.trim();
    final acc3Label = _account3LabelCtrl.text.trim().isEmpty
        ? 'アカウント3'
        : _account3LabelCtrl.text.trim();
    final acc4Label = _account4LabelCtrl.text.trim().isEmpty
        ? 'アカウント4'
        : _account4LabelCtrl.text.trim();
    final activeCtrl = widget.controller;
    try {
      final validSelectors = parsedSelectors;
      await activeCtrl.mutateSettings(
        (current) => current.copyWith(
          geminiApiKey: apiKey,
          customApiModelId: normalizedCustomModel,
          promptOptimizationModelId: normalizedPromptOptimizationModel,
          aiStudioUrl: resolvedUrl,
          aiStudioImageUrl: resolvedImageUrl,
          customUserAgent: isCustomUaPreset ? customUa : null,
          account1Label: acc1Label,
          account2Label: acc2Label,
          account3Label: acc3Label,
          account4Label: acc4Label,
          selectorConfig: validSelectors,
        ),
      );
      if (!mounted || !identical(widget.controller, activeCtrl)) return;
      final saved = activeCtrl.settings;
      _lastSyncedSettings = saved;
      _lastSyncedSelectorPrettyJson = saved.selectorConfig.toPrettyJson();
      if (_apiKeyCtrl.text == submittedApiKeyText) {
        _apiKeyCtrl.text = saved.geminiApiKey;
      }
      if (_aiStudioUrlCtrl.text == submittedUrlText) {
        _aiStudioUrlCtrl.text = saved.aiStudioUrl;
      }
      if (_aiStudioImageUrlCtrl.text == submittedImageUrlText) {
        _aiStudioImageUrlCtrl.text = saved.aiStudioImageUrl;
      }
      if (_customModelCtrl.text == submittedCustomModelText) {
        _customModelCtrl.text = saved.customApiModelId;
      }
      if (_promptOptimizationModelCtrl.text ==
          submittedPromptOptimizationModelText) {
        _promptOptimizationModelCtrl.text = saved.promptOptimizationModelId;
      }
      if (_customUaCtrl.text == submittedCustomUaText) {
        _customUaCtrl.text = saved.customUserAgent;
      }
      if (_account1LabelCtrl.text == submittedAcc1Text) {
        _account1LabelCtrl.text = saved.account1Label;
      }
      if (_account2LabelCtrl.text == submittedAcc2Text) {
        _account2LabelCtrl.text = saved.account2Label;
      }
      if (_account3LabelCtrl.text == submittedAcc3Text) {
        _account3LabelCtrl.text = saved.account3Label;
      }
      if (_account4LabelCtrl.text == submittedAcc4Text) {
        _account4LabelCtrl.text = saved.account4Label;
      }
      if (_selectorJsonCtrl.text == submittedSelectorText) {
        _selectorJsonCtrl.text = _lastSyncedSelectorPrettyJson;
      }
      _recordPrevTexts();
      _showSettingsSnackBar('設定を保存しました。');
    } catch (e) {
      if (!mounted || !identical(widget.controller, activeCtrl)) return;
      _showSettingsSnackBar('設定の保存に失敗しました: $e');
    } finally {
      if (mounted && identical(widget.controller, activeCtrl)) {
        setState(() => _isSaving = false);
      }
    }
  }

  Future<void> _testConnection() async {
    if (_testingConnection) return;
    final trimmedKey = _apiKeyCtrl.text.trim();
    final keyError = (trimmedKey.isNotEmpty && !AppSettings.isValidApiKey(trimmedKey))
        ? _apiKeyErrorMessage
        : null;
    final modelError = _validateModelField(_customModelCtrl.text);
    if (keyError != null || modelError != null) {
      setState(() {
        _apiKeyError = keyError;
        _customModelError = modelError;
        _connectionOk = false;
        _connectionMessage = null;
      });
      return;
    }
    final activeCtrl = widget.controller;
    final testSeq = ++_connectionTestSeq;
    setState(() {
      _testingConnection = true;
      _apiKeyError = null;
      _customModelError = null;
      _connectionMessage = null;
    });
    final customModel = AppSettings.normalizeModelId(_customModelCtrl.text);
    final modelId = customModel.isNotEmpty
        ? customModel
        : activeCtrl.settings.apiModelId;
    var ok = false;
    var msg = '';
    try {
      (ok, msg) = await activeCtrl.testApiConnection(
        apiKey: trimmedKey,
        modelId: modelId,
      );
    } catch (e) {
      ok = false;
      msg = '接続エラー: $e';
    } finally {
      if (mounted &&
          identical(widget.controller, activeCtrl) &&
          testSeq == _connectionTestSeq) {
        setState(() {
          _testingConnection = false;
          _connectionOk = ok;
          _connectionMessage = msg;
        });
      }
    }
  }

  Future<void> _runControllerActionWithNotice(
    Future<void> Function() action, {
    required String errorPrefix,
  }) async {
    final activeCtrl = widget.controller;
    final prevNotice = activeCtrl.lastGlobalNotice;
    final succeeded = await runGuardedUiAction(
      context,
      action,
      errorPrefix: errorPrefix,
    );
    if (!mounted || !identical(widget.controller, activeCtrl)) return;
    final notice = activeCtrl.lastGlobalNotice;
    if (succeeded &&
        notice != null &&
        notice.isNotEmpty &&
        notice != prevNotice) {
      _showSettingsSnackBar(notice);
    }
  }

  Future<void> _logoutAccount(int accountIndex) async {
    if (_loggingOutAccounts.contains(accountIndex)) return;
    final activeCtrl = widget.controller;
    final prevNotice = activeCtrl.lastGlobalNotice;
    setState(() => _loggingOutAccounts.add(accountIndex));
    try {
      final ok = await activeCtrl.logoutAccount(accountIndex);
      if (!mounted || !identical(widget.controller, activeCtrl)) return;
      final label = activeCtrl.settings.accountLabel(accountIndex);
      final notice = activeCtrl.lastGlobalNotice;
      final String? changedNotice =
          notice != null && notice.isNotEmpty && notice != prevNotice
              ? notice
              : null;
      final busy =
          activeCtrl.isAnyBatchOrBroadcastRunning ||
          activeCtrl.hasActiveApiGeneration;
      final String message;
      if (ok) {
        message = changedNotice ?? '$label からログアウトしました。';
      } else if (busy) {
        message =
            changedNotice ??
            (notice != null && notice.isNotEmpty
                ? notice
                : '$label のログアウトを実行できませんでした。');
      } else {
        message = changedNotice ?? '$label の Cookie 削除に失敗しました。';
      }
      _showSettingsSnackBar(message);
    } catch (e) {
      if (!mounted || !identical(widget.controller, activeCtrl)) return;
      _showSettingsSnackBar('ログアウトに失敗しました: $e');
    } finally {
      if (mounted) {
        if (identical(widget.controller, activeCtrl)) {
          setState(() => _loggingOutAccounts.remove(accountIndex));
        }
      } else {
        _loggingOutAccounts.remove(accountIndex);
      }
    }
  }

  void _resetSelectors() {
    setState(() {
      _selectorJsonCtrl.text = SelectorConfig.defaults.toPrettyJson();
      _selectorError = null;
      _recordPrevTexts();
    });
    _showSettingsSnackBar('セレクタ定義を初期値に戻しました。「設定を保存」を押して反映してください。');
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final settings = ctrl.settings;
    final theme = Theme.of(context);
    final isBusy = _isControllerBusy(ctrl);
    final customModelTrimmed = settings.customApiModelId.trim();
    final connectionOkColor = theme.brightness == Brightness.dark
        ? Colors.lightGreenAccent.shade400
        : Colors.green.shade800;
    final isDirty = _computeIsDirty();
    final screenHeight = MediaQuery.sizeOf(context).height;
    final selectorEditorMaxLines = screenHeight < 520 ? 6 : 12;
    final effectivePresetValue =
        GeminiImageModelPreset.presets.any((p) => p.id == settings.apiModelId)
        ? settings.apiModelId
        : GeminiImageModelPreset.presets.first.id;
    final displayedStaggerMs =
        (_pendingSliderStaggerMs ?? settings.broadcastStaggerIntervalMs).clamp(
          AppSettings.minBroadcastStaggerIntervalMs,
          AppSettings.maxBroadcastStaggerIntervalMs,
        );

    return PopScope(
      canPop: !widget.isActive || !isDirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop ||
            !widget.isActive ||
            !_computeIsDirty() ||
            _isConfirmingDiscard) {
          return;
        }
        _isConfirmingDiscard = true;
        final bool? leave;
        try {
          leave = await showDialog<bool>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('未保存の変更があります'),
              content: const Text('保存していない設定変更を破棄して戻りますか？'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('キャンセル'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: const Text('破棄して戻る'),
                ),
              ],
            ),
          );
        } finally {
          _isConfirmingDiscard = false;
        }
        if (leave == true && mounted) {
          setState(() => _resetControllersToSettings(_lastSyncedSettings));
          if (!context.mounted) return;
          final nav = Navigator.of(context);
          if (nav.canPop()) {
            nav.pop();
          } else {
            await SystemNavigator.pop();
          }
        }
      },
      child: Column(
            children: [
              Expanded(
                child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('表示・操作モード', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Column(
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      secondary: Icon(
                        Icons.tune,
                        color: settings.advancedMode
                            ? theme.colorScheme.primary
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                      title: const Text('アドバンスモード'),
                      subtitle: const Text(
                        '有効にすると、メイン画面に「最新バッチを精査」「画像回収」「自動送信」「タイムラグ」「2アカウント切替・全画面リセット」などの詳細コントロールを表示します。',
                      ),
                      value: settings.advancedMode,
                      onChanged: isBusy
                          ? null
                          : (v) => runGuardedUiAction(
                              context,
                              () => ctrl.setAdvancedMode(v),
                              errorPrefix: 'アドバンスモードの更新に失敗しました',
                            ),
                    ),
                    const Divider(height: 8),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      secondary: Icon(
                        Icons.layers_outlined,
                        color: settings.headlessMode
                            ? theme.colorScheme.primary
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                      title: const Text('ヘッドレスモード'),
                      subtitle: const Text(
                        '横長・デスクトップ画面でグリッドの代わりに1ページのみ表示し、バックグラウンドで4画面へ同時送信します（モバイルのタブ表示では標準でこの動作になります）。',
                      ),
                      value: settings.headlessMode,
                      onChanged: isBusy
                          ? null
                          : (v) => _runControllerActionWithNotice(
                              () => ctrl.setHeadlessMode(v),
                              errorPrefix: 'ヘッドレスモードの更新に失敗しました',
                            ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),
            Text('有料 Gemini API モード設定', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: _apiKeyCtrl,
                      obscureText: _obscureApiKey,
                      autocorrect: false,
                      enableSuggestions: false,
                      enableIMEPersonalizedLearning: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      decoration: InputDecoration(
                        labelText: 'Gemini API キー',
                        hintText: 'AIza...',
                        border: const OutlineInputBorder(),
                        errorText: _apiKeyError,
                        suffixIcon: IconButton(
                          tooltip: _obscureApiKey ? 'API キーを表示' : 'API キーを隠す',
                          icon: Icon(
                            _obscureApiKey
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                          onPressed: () =>
                              setState(() => _obscureApiKey = !_obscureApiKey),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      key: ValueKey(
                        'api_model_${effectivePresetValue}_$_dropdownResetSeq',
                      ),
                      initialValue: effectivePresetValue,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: '画像生成モデル（プリセット）',
                        helperText: customModelTrimmed.isNotEmpty
                            ? '※ カスタムモデル ID ($customModelTrimmed) が優先適用されています'
                            : null,
                        helperMaxLines: 2,
                        border: const OutlineInputBorder(),
                      ),
                      items: GeminiImageModelPreset.presets
                          .map(
                            (preset) => DropdownMenuItem(
                              value: preset.id,
                              child: Text(
                                '${preset.displayName} (約 ${formatUsdCost(preset.approxUsdPer1kImage, minDecimals: 2)}/枚)',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: isBusy
                          ? null
                          : (value) async {
                              if (value != null) {
                                await _runControllerActionWithNotice(
                                  () => ctrl.setImageModelPreset(value),
                                  errorPrefix: 'モデルの変更に失敗しました',
                                );
                                if (mounted &&
                                    identical(widget.controller, ctrl) &&
                                    ctrl.settings.apiModelId != value) {
                                  setState(() => _dropdownResetSeq++);
                                }
                              }
                            },
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _customModelCtrl,
                      autocorrect: false,
                      enableSuggestions: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      decoration: InputDecoration(
                        labelText: 'カスタムモデル ID（任意・空欄ならプリセットを使用）',
                        hintText: '例: gemini-nano-banana-3',
                        border: const OutlineInputBorder(),
                        errorText: _customModelError,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          onPressed: _testingConnection
                              ? null
                              : _testConnection,
                          icon: _testingConnection
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.network_check),
                          label: const Text('API 接続テスト'),
                        ),
                        const SizedBox(width: 12),
                        if (_connectionMessage != null)
                          Expanded(
                            child: Text(
                              _connectionMessage!,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: _connectionOk
                                    ? connectionOkColor
                                    : theme.colorScheme.error,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      key: const ValueKey('settings_auto_resize_switch'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('API 送信前に参照画像を自動リサイズ／圧縮'),
                      subtitle: const Text(
                        '長辺 2048px 超や大容量画像を自動圧縮し、それでも 14MB を超える場合は Gemini Files API 経由で送信します。',
                      ),
                      value: settings.autoResizeReferenceImages,
                      onChanged: isBusy
                          ? null
                          : (v) => runGuardedUiAction(
                              context,
                              () => ctrl.mutateSettings(
                                (s) => s.copyWith(
                                  autoResizeReferenceImages: v,
                                ),
                              ),
                              errorPrefix: '自動リサイズ設定の変更に失敗しました',
                            ),
                    ),
                    const Divider(height: 16),
                    SwitchListTile(
                      key: const ValueKey(
                        'settings_prompt_optimization_switch',
                      ),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('送信前にプロンプトを自動最適化'),
                      subtitle: const Text(
                        '送信のたびに Gemini API でプロンプトを具体化・最適化してから送信します（API キーを使用。WebView / API 両モード対応）。',
                      ),
                      value: settings.promptOptimizationEnabled,
                      onChanged: isBusy
                          ? null
                          : (v) => runGuardedUiAction(
                              context,
                              () => ctrl.setPromptOptimization(enabled: v),
                              errorPrefix: 'プロンプト自動最適化設定の変更に失敗しました',
                            ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey(
                        'settings_prompt_optimization_model_field',
                      ),
                      controller: _promptOptimizationModelCtrl,
                      autocorrect: false,
                      enableSuggestions: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      decoration: InputDecoration(
                        labelText: 'プロンプト最適化モデル ID',
                        hintText:
                            AppSettings.defaultPromptOptimizationModelId,
                        helperText:
                            '空欄なら ${AppSettings.defaultPromptOptimizationModelId} を使用（保存ボタンで反映）',
                        border: const OutlineInputBorder(),
                        errorText: _promptOptimizationModelError,
                      ),
                    ),
                    if (settings.advancedMode) ...[
                      const SizedBox(height: 4),
                      ListTile(
                        key: const ValueKey(
                          'settings_api_advanced_params_tile',
                        ),
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.tune_outlined),
                        title: const Text(
                          '詳細パラメータ (System Instruction / Temperature)',
                        ),
                        subtitle: Text(
                          (settings.apiSystemInstruction.trim().isEmpty &&
                                  settings.apiTemperature == null)
                              ? '未設定（モデル既定）'
                              : 'System: ${settings.apiSystemInstruction.trim().isEmpty ? "なし" : "設定済"}'
                                    ' / Temp: ${settings.apiTemperature?.toStringAsFixed(1) ?? "既定"}',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        enabled: !isBusy,
                        onTap: isBusy
                            ? null
                            : () => showApiAdvancedParamsDialog(
                                context,
                                controller: ctrl,
                              ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            ApiCostSummaryCard(controller: ctrl, autoLoad: false),
            const SizedBox(height: 20),
            Text('一斉送信・エラー対策設定', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('一斉送信にタイムラグを入れる'),
                      subtitle: const Text(
                        '同時送信によるレート制限・タイムアウト等のエラーを防ぐため、画面ごとに待機時間を空けて順番に送信します（WebView / 有料 API 共通）。',
                      ),
                      value: settings.broadcastStaggerEnabled,
                      onChanged: isBusy
                          ? null
                          : (v) => runGuardedUiAction(
                              context,
                              () => ctrl.setBroadcastStagger(enabled: v),
                              errorPrefix: 'タイムラグ設定の更新に失敗しました',
                            ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '送信間隔: ${AppSettings.formatBroadcastStaggerLabel(displayedStaggerMs)} ($displayedStaggerMs ms)',
                      style: theme.textTheme.titleSmall,
                    ),
                    Slider(
                      min: AppSettings.minBroadcastStaggerIntervalMs.toDouble(),
                      max: AppSettings.maxBroadcastStaggerIntervalMs.toDouble(),
                      divisions:
                          (AppSettings.maxBroadcastStaggerIntervalMs -
                              AppSettings.minBroadcastStaggerIntervalMs) ~/
                          500,
                      value: displayedStaggerMs.toDouble(),
                      label: AppSettings.formatBroadcastStaggerLabel(
                        displayedStaggerMs,
                      ),
                      onChanged: isBusy
                          ? null
                          : (v) {
                              final rounded = ((v / 500).round() * 500).clamp(
                                AppSettings.minBroadcastStaggerIntervalMs,
                                AppSettings.maxBroadcastStaggerIntervalMs,
                              );
                              setState(() => _pendingSliderStaggerMs = rounded);
                              _staggerSaveDebounce?.cancel();
                              _staggerSaveDebounce = Timer(
                                const Duration(milliseconds: 350),
                                () {
                                  if (!mounted ||
                                      !identical(widget.controller, ctrl)) {
                                    return;
                                  }
                                  _commitStaggerInterval(rounded);
                                },
                              );
                            },
                      onChangeEnd: isBusy
                          ? null
                          : (v) {
                              final rounded = ((v / 500).round() * 500).clamp(
                                AppSettings.minBroadcastStaggerIntervalMs,
                                AppSettings.maxBroadcastStaggerIntervalMs,
                              );
                              setState(() => _pendingSliderStaggerMs = rounded);
                              _commitStaggerInterval(rounded);
                            },
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final ms in AppSettings.broadcastStaggerPresetsMs)
                          ChoiceChip(
                            label: Text(
                              AppSettings.formatBroadcastStaggerLabel(ms),
                            ),
                            selected: displayedStaggerMs == ms,
                            onSelected: isBusy
                                ? null
                                : (_) {
                                    _staggerSaveDebounce?.cancel();
                                    setState(
                                      () => _pendingSliderStaggerMs = null,
                                    );
                                    runGuardedUiAction(
                                      context,
                                      () => ctrl.setBroadcastStagger(
                                        enabled: true,
                                        intervalMs: ms,
                                      ),
                                      errorPrefix: '送信間隔の保存に失敗しました',
                                    );
                                  },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'Google AI Studio WebView 設定',
              style: theme.textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'WebView 起動時のデフォルトモード',
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 6),
                    SegmentedButton<WebViewContentMode>(
                      segments: WebViewContentMode.values
                          .map(
                            (mode) => ButtonSegment(
                              value: mode,
                              label: Text(mode.label),
                            ),
                          )
                          .toList(),
                      selected: {settings.defaultWebViewContentMode},
                      onSelectionChanged: isBusy
                          ? null
                          : (set) => runGuardedUiAction(
                              context,
                              () => ctrl.mutateSettings(
                                (current) => current.copyWith(
                                  defaultWebViewContentMode: set.first,
                                ),
                              ),
                              errorPrefix: 'デフォルトモードの変更に失敗しました',
                            ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _aiStudioUrlCtrl,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      enableSuggestions: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      decoration: InputDecoration(
                        labelText: 'AI Studio テキストモード URL',
                        border: const OutlineInputBorder(),
                        errorText: _urlError,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _aiStudioImageUrlCtrl,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      enableSuggestions: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      decoration: InputDecoration(
                        labelText: 'AI Studio 画像生成モード URL',
                        helperText: '画像生成モードの既定は Nano Banana 3 (gemini-nano-banana-3) 選択画面です',
                        helperMaxLines: 2,
                        border: const OutlineInputBorder(),
                        errorText: _imageUrlError,
                      ),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<UserAgentPreset>(
                      key: ValueKey(
                        'ua_preset_${settings.userAgentPreset.name}_$_dropdownResetSeq',
                      ),
                      initialValue: settings.userAgentPreset,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'User-Agent プリセット（Google ログイン・権限エラー対策）',
                        helperText: 'Windows 版では「デフォルト」を推奨（UA と Client Hints の不整合による権限エラーを防止）',
                        helperMaxLines: 2,
                        border: OutlineInputBorder(),
                      ),
                      items: UserAgentPreset.values
                          .map(
                            (preset) => DropdownMenuItem(
                              value: preset,
                              child: Text(
                                preset.label,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: isBusy
                          ? null
                          : (value) async {
                              if (value != null) {
                                final customUa = _customUaCtrl.text.trim();
                                final hasInvalidCustomUa =
                                    value == UserAgentPreset.custom &&
                                    customUa.isNotEmpty &&
                                    !AppSettings.isValidCustomUserAgent(
                                      customUa,
                                    );
                                setState(() {
                                  _uaError = hasInvalidCustomUa
                                      ? _customUaErrorMessage
                                      : null;
                                });
                                await runGuardedUiAction(
                                  context,
                                  () => ctrl.mutateSettings(
                                    (current) => current.copyWith(
                                      userAgentPreset: value,
                                      customUserAgent:
                                          value == UserAgentPreset.custom
                                          ? (hasInvalidCustomUa
                                                ? ''
                                                : customUa)
                                          : null,
                                    ),
                                  ),
                                  errorPrefix: 'User-Agent の変更に失敗しました',
                                );
                                if (mounted &&
                                    identical(widget.controller, ctrl) &&
                                    ctrl.settings.userAgentPreset != value) {
                                  setState(() => _dropdownResetSeq++);
                                }
                              }
                            },
                    ),
                    if (settings.userAgentPreset == UserAgentPreset.custom) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _customUaCtrl,
                        autocorrect: false,
                        enableSuggestions: false,
                        smartDashesType: SmartDashesType.disabled,
                        smartQuotesType: SmartQuotesType.disabled,
                        decoration: InputDecoration(
                          labelText: 'カスタム User-Agent',
                          border: const OutlineInputBorder(),
                          errorText: _uaError,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('WebView 内の生成画像を自動キャプチャ'),
                      subtitle: const Text(
                        '画像生成モード時に MutationObserver で新規画像を検知してローカルライブラリへ自動保存します',
                      ),
                      value: settings.autoCaptureWebviewImages,
                      onChanged: isBusy
                          ? null
                          : (v) => runGuardedUiAction(
                              context,
                              () => ctrl.mutateSettings(
                                (current) => current.copyWith(
                                  autoCaptureWebviewImages: v,
                                ),
                              ),
                              errorPrefix: '自動キャプチャ設定の更新に失敗しました',
                            ),
                    ),
                    const Divider(height: 24),
                    Text('同時ログインアカウント設定', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 4),
                    Text(
                      ctrl.supportsMultiAccount
                          ? '1アカウント共有（全画面で同じセッション）、2アカウント、または最大4アカウント同時ログイン（Windows WebView2 プロファイル分離）を切り替えられます。'
                          : '現在のプラットフォームでは1アカウント共有モードのみ利用できます（最大4アカウント分離は Windows 版 WebView2 対応）。',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 10),
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final narrow = constraints.maxWidth < 400;
                        final button = SegmentedButton<WebViewAccountMode>(
                          showSelectedIcon: !narrow,
                          segments: WebViewAccountMode.values
                              .map(
                                (mode) => ButtonSegment(
                                  value: mode,
                                  label: Text(
                                    narrow
                                        ? switch (mode) {
                                            WebViewAccountMode.single => '1',
                                            WebViewAccountMode.dual => '2',
                                            WebViewAccountMode.multi => '最大4',
                                          }
                                        : mode.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  enabled:
                                      !mode.isMultiAccount ||
                                      ctrl.supportsMultiAccount,
                                ),
                              )
                              .toList(),
                          selected: {settings.webViewAccountMode},
                          onSelectionChanged: isBusy
                              ? null
                              : (set) => _runControllerActionWithNotice(
                                  () => ctrl.setWebViewAccountMode(set.first),
                                  errorPrefix: 'アカウントモードの切替に失敗しました',
                                ),
                        );
                        if (narrow) {
                          return SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: button,
                          );
                        }
                        return button;
                      },
                    ),
                    const SizedBox(height: 12),
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final field1 = TextField(
                          key: const ValueKey('settings_account_label_1'),
                          controller: _account1LabelCtrl,
                          decoration: const InputDecoration(
                            labelText: 'アカウント1 表示名',
                            border: OutlineInputBorder(),
                          ),
                        );
                        final showMultiFields = ctrl.supportsMultiAccount;
                        final field2 = TextField(
                          key: const ValueKey('settings_account_label_2'),
                          controller: _account2LabelCtrl,
                          decoration: const InputDecoration(
                            labelText: 'アカウント2 表示名',
                            border: OutlineInputBorder(),
                          ),
                        );
                        final showFourFields =
                            showMultiFields &&
                            settings.webViewAccountMode ==
                                WebViewAccountMode.multi;
                        final field3 = TextField(
                          key: const ValueKey('settings_account_label_3'),
                          controller: _account3LabelCtrl,
                          decoration: const InputDecoration(
                            labelText: 'アカウント3 表示名',
                            border: OutlineInputBorder(),
                          ),
                        );
                        final field4 = TextField(
                          key: const ValueKey('settings_account_label_4'),
                          controller: _account4LabelCtrl,
                          decoration: const InputDecoration(
                            labelText: 'アカウント4 表示名',
                            border: OutlineInputBorder(),
                          ),
                        );
                        if (!showMultiFields) {
                          return field1;
                        }
                        if (constraints.maxWidth < 420) {
                          return Column(
                            children: [
                              field1,
                              const SizedBox(height: 12),
                              field2,
                              if (showFourFields) ...[
                                const SizedBox(height: 12),
                                field3,
                                const SizedBox(height: 12),
                                field4,
                              ],
                            ],
                          );
                        }
                        return Column(
                          children: [
                            Row(
                              children: [
                                Expanded(child: field1),
                                const SizedBox(width: 12),
                                Expanded(child: field2),
                              ],
                            ),
                            if (showFourFields) ...[
                              const SizedBox(height: 12),
                              Row(
                                children: [
                                  Expanded(child: field3),
                                  const SizedBox(width: 12),
                                  Expanded(child: field4),
                                ],
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (
                          var acct = 0;
                          acct < (ctrl.supportsMultiAccount ? 4 : 1);
                          acct++
                        )
                          if (acct == 0 ||
                              acct <
                                  settings.webViewAccountMode.maxAccountCount)
                            OutlinedButton(
                              onPressed:
                                  _loggingOutAccounts.contains(acct)
                                  ? null
                                  : () => _logoutAccount(acct),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_loggingOutAccounts.contains(acct))
                                    const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  else
                                    const Icon(Icons.logout, size: 16),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      '${settings.accountLabel(acct)} をログアウト',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'AI Studio DOM セレクタ定義 (JSON)',
                    style: theme.textTheme.titleLarge,
                  ),
                ),
                TextButton.icon(
                  onPressed: _isSaving ? null : _resetSelectors,
                  icon: const Icon(Icons.restore),
                  label: const Text('初期値に戻す'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'AI Studio 側の UI 変更で一斉入力や画像回収が動かなくなった場合、アプリを再ビルドせずにここで CSS セレクタを調整できます。',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _selectorJsonCtrl,
                      maxLines: selectorEditorMaxLines,
                      autocorrect: false,
                      enableSuggestions: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                      decoration: InputDecoration(
                        border: const OutlineInputBorder(),
                        errorText: _selectorError,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),
            Text('ストレージ管理・クリーンアップ', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            LibraryStorageCard(controller: ctrl, autoLoad: false),
            const SizedBox(height: 24),
          ],
                ),
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerLow,
                  border: Border(
                    top: BorderSide(
                      color: theme.colorScheme.outlineVariant,
                    ),
                  ),
                ),
                child: SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        if (isDirty) ...[
                          Icon(
                            Icons.edit_note,
                            size: 18,
                            color: theme.colorScheme.tertiary,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '未保存の変更があります',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.tertiary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ] else
                          const Spacer(),
                        const SizedBox(width: 12),
                        FilledButton.icon(
                          onPressed: _isSaving ? null : _saveAll,
                          icon: _isSaving
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.save),
                          label: const Text('設定を保存'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
  }
}
