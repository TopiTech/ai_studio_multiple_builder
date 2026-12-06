import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.controller});

  final WorkspaceController controller;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _customModelCtrl;
  late final TextEditingController _aiStudioUrlCtrl;
  late final TextEditingController _customUaCtrl;
  late final TextEditingController _account1LabelCtrl;
  late final TextEditingController _account2LabelCtrl;
  late final TextEditingController _selectorJsonCtrl;

  bool _obscureApiKey = true;
  bool _testingConnection = false;
  String? _connectionMessage;
  bool _connectionOk = false;
  String? _selectorError;
  String? _urlError;

  @override
  void initState() {
    super.initState();
    final s = widget.controller.settings;
    _apiKeyCtrl = TextEditingController(text: s.geminiApiKey);
    _customModelCtrl = TextEditingController(text: s.customApiModelId);
    _aiStudioUrlCtrl = TextEditingController(text: s.aiStudioUrl);
    _customUaCtrl = TextEditingController(text: s.customUserAgent);
    _account1LabelCtrl = TextEditingController(text: s.account1Label);
    _account2LabelCtrl = TextEditingController(text: s.account2Label);
    _selectorJsonCtrl = TextEditingController(
      text: s.selectorConfig.toPrettyJson(),
    );
  }

  @override
  void dispose() {
    _apiKeyCtrl.dispose();
    _customModelCtrl.dispose();
    _aiStudioUrlCtrl.dispose();
    _customUaCtrl.dispose();
    _account1LabelCtrl.dispose();
    _account2LabelCtrl.dispose();
    _selectorJsonCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveAll() async {
    final rawUrl = _aiStudioUrlCtrl.text.trim();
    final resolvedUrl = rawUrl.isEmpty
        ? AppSettings.defaultAiStudioUrl
        : rawUrl;
    if (!AppSettings.isValidAiStudioUrl(resolvedUrl)) {
      setState(
        () => _urlError = 'http:// または https:// で始まる有効な URL を入力してください。',
      );
      return;
    }
    setState(() => _urlError = null);

    SelectorConfig parsedSelectors;
    try {
      parsedSelectors = SelectorConfig.tryParseJson(_selectorJsonCtrl.text);
      setState(() => _selectorError = null);
    } catch (e) {
      setState(() => _selectorError = 'JSON 構文エラー: $e');
      return;
    }

    final current = widget.controller.settings;
    final updated = current.copyWith(
      geminiApiKey: _apiKeyCtrl.text.trim(),
      customApiModelId: _customModelCtrl.text.trim(),
      aiStudioUrl: resolvedUrl,
      customUserAgent: _customUaCtrl.text.trim(),
      account1Label: _account1LabelCtrl.text.trim().isEmpty
          ? 'アカウント1'
          : _account1LabelCtrl.text.trim(),
      account2Label: _account2LabelCtrl.text.trim().isEmpty
          ? 'アカウント2'
          : _account2LabelCtrl.text.trim(),
      selectorConfig: parsedSelectors,
    );
    try {
      await widget.controller.updateSettings(updated);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('設定を保存しました。')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('設定の保存に失敗しました: $e')));
    }
  }

  Future<void> _testConnection() async {
    setState(() {
      _testingConnection = true;
      _connectionMessage = null;
    });
    final modelId = _customModelCtrl.text.trim().isNotEmpty
        ? _customModelCtrl.text.trim()
        : widget.controller.settings.apiModelId;
    var ok = false;
    var msg = '';
    try {
      (ok, msg) = await widget.controller.testApiConnection(
        apiKey: _apiKeyCtrl.text.trim(),
        modelId: modelId,
      );
    } catch (e) {
      ok = false;
      msg = '接続エラー: $e';
    } finally {
      if (mounted) {
        setState(() {
          _testingConnection = false;
          _connectionOk = ok;
          _connectionMessage = msg;
        });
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
    final settings = ctrl.settings;
    final theme = Theme.of(context);
    final effectivePresetValue =
        GeminiImageModelPreset.presets.any((p) => p.id == settings.apiModelId)
        ? settings.apiModelId
        : GeminiImageModelPreset.presets.first.id;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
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
                  decoration: InputDecoration(
                    labelText: 'Gemini API キー',
                    hintText: 'AIza...',
                    border: const OutlineInputBorder(),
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
                  key: ValueKey('api_model_$effectivePresetValue'),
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
                  onChanged: (value) {
                    if (value != null) {
                      ctrl.updateSettings(settings.copyWith(apiModelId: value));
                    }
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _customModelCtrl,
                  decoration: const InputDecoration(
                    labelText: 'カスタムモデル ID（任意・空欄ならプリセットを使用）',
                    hintText: '例: gemini-nano-banana-2.1',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    OutlinedButton.icon(
                      onPressed: _testingConnection ? null : _testConnection,
                      icon: _testingConnection
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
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
              ],
            ),
          ),
        ),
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
                  onChanged: (v) => ctrl.setBroadcastStagger(enabled: v),
                ),
                const SizedBox(height: 8),
                Text(
                  '送信間隔: ${AppSettings.formatBroadcastStaggerLabel(settings.broadcastStaggerIntervalMs)} (${settings.broadcastStaggerIntervalMs} ms)',
                  style: theme.textTheme.titleSmall,
                ),
                Slider(
                  min: AppSettings.minBroadcastStaggerIntervalMs.toDouble(),
                  max: AppSettings.maxBroadcastStaggerIntervalMs.toDouble(),
                  divisions: (AppSettings.maxBroadcastStaggerIntervalMs -
                          AppSettings.minBroadcastStaggerIntervalMs) ~/
                      500,
                  value: settings.broadcastStaggerIntervalMs
                      .clamp(
                        AppSettings.minBroadcastStaggerIntervalMs,
                        AppSettings.maxBroadcastStaggerIntervalMs,
                      )
                      .toDouble(),
                  label: AppSettings.formatBroadcastStaggerLabel(
                    settings.broadcastStaggerIntervalMs,
                  ),
                  onChanged: (v) {
                    final rounded = ((v / 500).round() * 500).clamp(
                      AppSettings.minBroadcastStaggerIntervalMs,
                      AppSettings.maxBroadcastStaggerIntervalMs,
                    );
                    ctrl.setBroadcastStagger(intervalMs: rounded);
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
                        selected: settings.broadcastStaggerIntervalMs == ms,
                        onSelected: (_) => ctrl.setBroadcastStagger(
                          enabled: true,
                          intervalMs: ms,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        Text('Google AI Studio WebView 設定', style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: _aiStudioUrlCtrl,
                  decoration: InputDecoration(
                    labelText: 'AI Studio 初期 URL',
                    border: const OutlineInputBorder(),
                    errorText: _urlError,
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<UserAgentPreset>(
                  key: ValueKey('ua_preset_${settings.userAgentPreset.name}'),
                  initialValue: settings.userAgentPreset,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'User-Agent プリセット（Google ログイン・権限エラー対策）',
                    helperText:
                        'Windows 版では「デフォルト」を推奨（UA と Client Hints の不整合による権限エラーを防止）',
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
                  onChanged: (value) {
                    if (value != null) {
                      ctrl.updateSettings(
                        settings.copyWith(userAgentPreset: value),
                      );
                    }
                  },
                ),
                if (settings.userAgentPreset == UserAgentPreset.custom) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: _customUaCtrl,
                    decoration: const InputDecoration(
                      labelText: 'カスタム User-Agent',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('WebView 内の生成画像を自動キャプチャ'),
                  subtitle: const Text(
                    'MutationObserver で新規画像を検知してローカルライブラリへ自動保存します',
                  ),
                  value: settings.autoCaptureWebviewImages,
                  onChanged: (v) => ctrl.updateSettings(
                    settings.copyWith(autoCaptureWebviewImages: v),
                  ),
                ),
                const Divider(height: 24),
                Text('同時ログインアカウント設定', style: theme.textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(
                  ctrl.supportsMultiAccount
                      ? '1アカウント共有（全画面で同じセッション）と、2アカウント同時ログイン（Windows WebView2 プロファイル分離）を切り替えられます。'
                      : '現在のプラットフォームでは1アカウント共有モードのみ利用できます（2アカウント分離は Windows 版 WebView2 対応）。',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
                SegmentedButton<WebViewAccountMode>(
                  segments: WebViewAccountMode.values
                      .map(
                        (mode) => ButtonSegment(
                          value: mode,
                          label: Text(mode.label),
                        ),
                      )
                      .toList(),
                  selected: {settings.webViewAccountMode},
                  onSelectionChanged: (set) =>
                      ctrl.setWebViewAccountMode(set.first),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _account1LabelCtrl,
                        decoration: const InputDecoration(
                          labelText: 'アカウント1 表示名',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: _account2LabelCtrl,
                        decoration: const InputDecoration(
                          labelText: 'アカウント2 表示名',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () async {
                        final ok = await ctrl.logoutAccount(0);
                        if (!context.mounted) return;
                        final label = ctrl.settings.accountLabel(0);
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              ok
                                  ? '$label からログアウトしました。'
                                  : '$label の Cookie 削除に失敗しました。',
                            ),
                          ),
                        );
                      },
                      icon: const Icon(Icons.logout, size: 16),
                      label: Text('${settings.accountLabel(0)} をログアウト'),
                    ),
                    if (ctrl.supportsMultiAccount)
                      OutlinedButton.icon(
                        onPressed: () async {
                          final ok = await ctrl.logoutAccount(1);
                          if (!context.mounted) return;
                          final label = ctrl.settings.accountLabel(1);
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                ok
                                    ? '$label からログアウトしました。'
                                    : '$label の Cookie 削除に失敗しました。',
                              ),
                            ),
                          );
                        },
                        icon: const Icon(Icons.logout, size: 16),
                        label: Text('${settings.accountLabel(1)} をログアウト'),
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
              onPressed: _resetSelectors,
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
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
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
            onPressed: _saveAll,
            icon: const Icon(Icons.save),
            label: const Text('設定を保存'),
          ),
        ),
        const SizedBox(height: 24),
      ],
    );
  }
}
