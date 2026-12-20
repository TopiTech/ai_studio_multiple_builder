import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../widgets/api_advanced_params_dialog.dart';
import '../widgets/api_cost_summary_card.dart';
import '../widgets/library_storage_card.dart';
import '../widgets/ui_helpers.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.controller});

  final WorkspaceController controller;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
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

  late AppSettings _lastSyncedSettings;
  int? _pendingSliderStaggerMs;
  bool _obscureApiKey = true;
  bool _testingConnection = false;
  bool _isSaving = false;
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

  @override
  void initState() {
    super.initState();
    final s = widget.controller.settings;
    _lastSyncedSettings = s;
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
      text: s.selectorConfig.toPrettyJson(),
    );
    widget.controller.addListener(_handleExternalSettingsChange);
  }

  @override
  void didUpdateWidget(covariant SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_handleExternalSettingsChange);
      widget.controller.addListener(_handleExternalSettingsChange);
      _pendingSliderStaggerMs = null;
      _testingConnection = false;
      _isSaving = false;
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
      _handleExternalSettingsChange();
    }
  }

  void _handleExternalSettingsChange() {
    if (!mounted) return;
    final next = widget.controller.settings;
    if (next == _lastSyncedSettings) return;

    void syncField(
      TextEditingController ctrl,
      String prevValue,
      String nextValue,
    ) {
      if (ctrl.text == prevValue && prevValue != nextValue) {
        ctrl.text = nextValue;
      }
    }

    syncField(_apiKeyCtrl, _lastSyncedSettings.geminiApiKey, next.geminiApiKey);
    syncField(
      _customModelCtrl,
      _lastSyncedSettings.customApiModelId,
      next.customApiModelId,
    );
    syncField(
      _promptOptimizationModelCtrl,
      _lastSyncedSettings.promptOptimizationModelId,
      next.promptOptimizationModelId,
    );
    syncField(
      _aiStudioUrlCtrl,
      _lastSyncedSettings.aiStudioUrl,
      next.aiStudioUrl,
    );
    syncField(
      _aiStudioImageUrlCtrl,
      _lastSyncedSettings.aiStudioImageUrl,
      next.aiStudioImageUrl,
    );
    syncField(
      _customUaCtrl,
      _lastSyncedSettings.customUserAgent,
      next.customUserAgent,
    );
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
      final prevPretty = _lastSyncedSettings.selectorConfig.toPrettyJson();
      final nextPretty = next.selectorConfig.toPrettyJson();
      if (_selectorJsonCtrl.text == prevPretty && prevPretty != nextPretty) {
        _selectorJsonCtrl.text = nextPretty;
      }
    }
    _lastSyncedSettings = next;
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleExternalSettingsChange);
    _apiKeyCtrl.dispose();
    _customModelCtrl.dispose();
    _promptOptimizationModelCtrl.dispose();
    _aiStudioUrlCtrl.dispose();
    _aiStudioImageUrlCtrl.dispose();
    _customUaCtrl.dispose();
    _account1LabelCtrl.dispose();
    _account2LabelCtrl.dispose();
    _account3LabelCtrl.dispose();
    _account4LabelCtrl.dispose();
    _selectorJsonCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveAll() async {
    if (_isSaving) return;
    if (widget.controller.isAnyBatchOrBroadcastRunning ||
        widget.controller.hasActiveApiGeneration) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('生成・一斉送信中は設定を保存できません。完了または停止後にお試しください。'),
        ),
      );
      return;
    }
    final rawUrl = _aiStudioUrlCtrl.text.trim();
    final resolvedUrl = rawUrl.isEmpty
        ? AppSettings.defaultAiStudioUrl
        : rawUrl;
    final nextUrlError = !AppSettings.isValidAiStudioUrl(resolvedUrl)
        ? 'http:// または https:// で始まる有効な URL を入力してください。'
        : null;

    final rawImageUrl = _aiStudioImageUrlCtrl.text.trim();
    final resolvedImageUrl = rawImageUrl.isEmpty
        ? AppSettings.defaultAiStudioImageUrl
        : rawImageUrl;
    final nextImageUrlError = !AppSettings.isValidAiStudioUrl(resolvedImageUrl)
        ? 'http:// または https:// で始まる有効な URL を入力してください。'
        : null;

    final customUa = _customUaCtrl.text.trim();
    final nextUaError =
        (customUa.isNotEmpty && !AppSettings.isValidCustomUserAgent(customUa))
        ? 'カスタム User-Agent は 1024 文字以内で、制御文字を含まないようにしてください。'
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
        ? 'API キーに無効な制御文字が含まれているか、長すぎます。'
        : null;

    final normalizedCustomModel = AppSettings.normalizeModelId(
      _customModelCtrl.text,
    );
    final nextCustomModelError =
        (normalizedCustomModel.isNotEmpty &&
            !AppSettings.isValidModelId(normalizedCustomModel))
        ? 'モデル ID は半角英数字・ドット・ハイフン・アンダースコアのみで 128 文字以内に指定してください。'
        : null;
    final normalizedPromptOptimizationModel = AppSettings.normalizeModelId(
      _promptOptimizationModelCtrl.text,
    );
    final nextPromptOptimizationModelError =
        (normalizedPromptOptimizationModel.isNotEmpty &&
            !AppSettings.isValidModelId(normalizedPromptOptimizationModel))
        ? 'モデル ID は半角英数字・ドット・ハイフン・アンダースコアのみで 128 文字以内に指定してください。'
        : null;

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
          customUserAgent: customUa,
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
        _selectorJsonCtrl.text = saved.selectorConfig.toPrettyJson();
      }
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('設定を保存しました。')));
    } catch (e) {
      if (!mounted || !identical(widget.controller, activeCtrl)) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('設定の保存に失敗しました: $e')));
    } finally {
      if (mounted && identical(widget.controller, activeCtrl)) {
        setState(() => _isSaving = false);
      }
    }
  }

  Future<void> _testConnection() async {
    if (_testingConnection) return;
    final activeCtrl = widget.controller;
    setState(() {
      _testingConnection = true;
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
        apiKey: _apiKeyCtrl.text.trim(),
        modelId: modelId,
      );
    } catch (e) {
      ok = false;
      msg = '接続エラー: $e';
    } finally {
      if (mounted && identical(widget.controller, activeCtrl)) {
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
    final wasBusy =
        activeCtrl.isAnyBatchOrBroadcastRunning ||
        activeCtrl.hasActiveApiGeneration;
    final prevNotice = activeCtrl.lastGlobalNotice;
    await runGuardedUiAction(context, action, errorPrefix: errorPrefix);
    if (!mounted || !identical(widget.controller, activeCtrl)) return;
    final notice = activeCtrl.lastGlobalNotice;
    if (notice != null &&
        notice.isNotEmpty &&
        (wasBusy || notice != prevNotice)) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(notice)));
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
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(message)));
    } catch (e) {
      if (!mounted || !identical(widget.controller, activeCtrl)) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('ログアウトに失敗しました: $e')));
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
    });
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;

    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        final settings = ctrl.settings;
        final theme = Theme.of(context);
        final effectivePresetValue =
            GeminiImageModelPreset.presets.any(
              (p) => p.id == settings.apiModelId,
            )
            ? settings.apiModelId
            : GeminiImageModelPreset.presets.first.id;
        final displayedStaggerMs =
            (_pendingSliderStaggerMs ?? settings.broadcastStaggerIntervalMs)
                .clamp(
                  AppSettings.minBroadcastStaggerIntervalMs,
                  AppSettings.maxBroadcastStaggerIntervalMs,
                );

        return ListView(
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
                      onChanged: (v) => runGuardedUiAction(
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
                      onChanged: (v) => _runControllerActionWithNotice(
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
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      decoration: InputDecoration(
                        labelText: 'Gemini API キー',
                        hintText: 'AIza...',
                        border: const OutlineInputBorder(),
                        errorText: _apiKeyError,
                        suffixIcon: IconButton(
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
                      decoration: const InputDecoration(
                        labelText: '画像生成モデル（プリセット）',
                        border: OutlineInputBorder(),
                      ),
                      items: GeminiImageModelPreset.presets
                          .map(
                            (preset) => DropdownMenuItem(
                              value: preset.id,
                              child: Text(
                                '${preset.displayName} (約 \$${preset.approxUsdPer1kImage}/枚)',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: (value) async {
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
                                    ? Colors.green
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
                      onChanged: (v) => runGuardedUiAction(
                        context,
                        () => ctrl.mutateSettings(
                          (s) => s.copyWith(autoResizeReferenceImages: v),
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
                      onChanged: (ctrl.isAnyBatchOrBroadcastRunning ||
                              ctrl.hasActiveApiGeneration)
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
                        enabled: !(ctrl.isAnyBatchOrBroadcastRunning ||
                            ctrl.hasActiveApiGeneration),
                        onTap: (ctrl.isAnyBatchOrBroadcastRunning ||
                                ctrl.hasActiveApiGeneration)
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
                      onChanged: (v) => runGuardedUiAction(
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
                      onChanged: (v) {
                        final rounded = ((v / 500).round() * 500).clamp(
                          AppSettings.minBroadcastStaggerIntervalMs,
                          AppSettings.maxBroadcastStaggerIntervalMs,
                        );
                        setState(() => _pendingSliderStaggerMs = rounded);
                      },
                      onChangeEnd: (v) {
                        final rounded = ((v / 500).round() * 500).clamp(
                          AppSettings.minBroadcastStaggerIntervalMs,
                          AppSettings.maxBroadcastStaggerIntervalMs,
                        );
                        final activeCtrl = ctrl;
                        setState(() => _pendingSliderStaggerMs = rounded);
                        safeUnawaited(
                          runGuardedUiAction(
                            context,
                            () => activeCtrl.setBroadcastStagger(
                              intervalMs: rounded,
                            ),
                            errorPrefix: '送信間隔の保存に失敗しました',
                          ).whenComplete(() {
                            if (mounted &&
                                identical(widget.controller, activeCtrl) &&
                                _pendingSliderStaggerMs == rounded) {
                              setState(() => _pendingSliderStaggerMs = null);
                            }
                          }),
                        );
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
                            onSelected: (_) {
                              setState(() => _pendingSliderStaggerMs = null);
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
                      onSelectionChanged: (set) => runGuardedUiAction(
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
                      onChanged: (value) async {
                        if (value != null) {
                          if (ctrl.isAnyBatchOrBroadcastRunning ||
                              ctrl.hasActiveApiGeneration) {
                            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                              const SnackBar(
                                content: Text(
                                  '生成・一斉送信中は User-Agent を変更できません。完了または停止後にお試しください。',
                                ),
                              ),
                            );
                            setState(() => _dropdownResetSeq++);
                            return;
                          }
                          final customUa = _customUaCtrl.text.trim();
                          if (value == UserAgentPreset.custom &&
                              customUa.isNotEmpty &&
                              !AppSettings.isValidCustomUserAgent(customUa)) {
                            setState(() {
                              _uaError = 'カスタム User-Agent は 1024 文字以内で、制御文字を含まないようにしてください。';
                              _dropdownResetSeq++;
                            });
                            return;
                          }
                          setState(() => _uaError = null);
                          await runGuardedUiAction(
                            context,
                            () => ctrl.mutateSettings(
                              (current) => current.copyWith(
                                userAgentPreset: value,
                                customUserAgent: value == UserAgentPreset.custom
                                    ? customUa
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
                    if (settings.userAgentPreset != UserAgentPreset.custom &&
                        _uaError != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        _uaError!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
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
                      onChanged: (v) => runGuardedUiAction(
                        context,
                        () => ctrl.mutateSettings(
                          (current) =>
                              current.copyWith(autoCaptureWebviewImages: v),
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
                    SegmentedButton<WebViewAccountMode>(
                      segments: WebViewAccountMode.values
                          .map(
                            (mode) => ButtonSegment(
                              value: mode,
                              label: Text(mode.label),
                              enabled:
                                  !mode.isMultiAccount ||
                                  ctrl.supportsMultiAccount,
                            ),
                          )
                          .toList(),
                      selected: {settings.webViewAccountMode},
                      onSelectionChanged: (set) =>
                          _runControllerActionWithNotice(
                            () => ctrl.setWebViewAccountMode(set.first),
                            errorPrefix: 'アカウントモードの切替に失敗しました',
                          ),
                    ),
                    const SizedBox(height: 12),
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final field1 = TextField(
                          controller: _account1LabelCtrl,
                          decoration: const InputDecoration(
                            labelText: 'アカウント1 表示名',
                            border: OutlineInputBorder(),
                          ),
                        );
                        final field2 = TextField(
                          controller: _account2LabelCtrl,
                          decoration: const InputDecoration(
                            labelText: 'アカウント2 表示名',
                            border: OutlineInputBorder(),
                          ),
                        );
                        final showFourFields =
                            ctrl.supportsMultiAccount &&
                            settings.webViewAccountMode ==
                                WebViewAccountMode.multi;
                        final field3 = TextField(
                          controller: _account3LabelCtrl,
                          decoration: const InputDecoration(
                            labelText: 'アカウント3 表示名',
                            border: OutlineInputBorder(),
                          ),
                        );
                        final field4 = TextField(
                          controller: _account4LabelCtrl,
                          decoration: const InputDecoration(
                            labelText: 'アカウント4 表示名',
                            border: OutlineInputBorder(),
                          ),
                        );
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
                            OutlinedButton.icon(
                              onPressed: _loggingOutAccounts.contains(acct)
                                  ? null
                                  : () => _logoutAccount(acct),
                              icon: const Icon(Icons.logout, size: 16),
                              label: Text(
                                '${settings.accountLabel(acct)} をログアウト',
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
                      maxLines: 12,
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
            const SizedBox(height: 20),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _isSaving ? null : _saveAll,
                icon: _isSaving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save),
                label: const Text('設定を保存'),
              ),
            ),
            const SizedBox(height: 24),
            Text('ストレージ管理・クリーンアップ', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            LibraryStorageCard(controller: ctrl, autoLoad: false),
            const SizedBox(height: 24),
          ],
        );
      },
    );
  }
}
