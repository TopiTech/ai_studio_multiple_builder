import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';

/// Shows a dialog to edit Gemini API advanced parameters (`systemInstruction`
/// and `temperature`).
Future<void> showApiAdvancedParamsDialog(
  BuildContext context, {
  required WorkspaceController controller,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _ApiAdvancedParamsDialog(controller: controller),
  );
}

class _ApiAdvancedParamsDialog extends StatefulWidget {
  const _ApiAdvancedParamsDialog({required this.controller});

  final WorkspaceController controller;

  @override
  State<_ApiAdvancedParamsDialog> createState() =>
      _ApiAdvancedParamsDialogState();
}

class _ApiAdvancedParamsDialogState extends State<_ApiAdvancedParamsDialog> {
  late final TextEditingController _systemCtrl;
  late bool _useCustomTemp;
  late double _temperature;
  bool _isSaving = false;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    final settings = widget.controller.settings;
    _systemCtrl = TextEditingController(text: settings.apiSystemInstruction);
    _useCustomTemp = settings.apiTemperature != null;
    final rawTemp = settings.apiTemperature;
    final clampedTemp = (rawTemp != null && rawTemp.isFinite)
        ? rawTemp.clamp(0.0, 2.0)
        : 1.0;
    _temperature = double.parse(clampedTemp.toStringAsFixed(1));
  }

  @override
  void dispose() {
    _systemCtrl.dispose();
    super.dispose();
  }

  Future<void> _apply({
    required String systemInstruction,
    required double? temperature,
  }) async {
    if (_isSaving) return;
    if (widget.controller.isAnyBatchOrBroadcastRunning ||
        widget.controller.hasActiveApiGeneration) {
      setState(
        () => _errorText = '生成・一斉送信中は詳細パラメータを変更できません。完了または停止後にお試しください。',
      );
      return;
    }
    setState(() {
      _isSaving = true;
      _errorText = null;
    });
    try {
      await widget.controller.mutateSettings(
        (current) => current.copyWith(
          apiSystemInstruction: systemInstruction,
          clearApiTemperature: temperature == null,
          apiTemperature: temperature,
        ),
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).pop();
      messenger?.showSnackBar(
        const SnackBar(content: Text('Gemini API 詳細パラメータを更新しました。')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isSaving = false;
        _errorText = '詳細パラメータの保存に失敗しました: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_isSaving,
      child: AlertDialog(
        title: const Text('Gemini API 詳細パラメータ'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'アドバンスモード時に Gemini API の generateContent リクエストへ反映されます。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('api_system_instruction_field'),
                  controller: _systemCtrl,
                  enabled: !_isSaving,
                  maxLength: AppSettings.maxApiSystemInstructionLength,
                  minLines: 3,
                  maxLines: 6,
                  decoration: const InputDecoration(
                    labelText: 'System Instruction（任意）',
                    hintText:
                        '例: Always render crisp cinematic lighting without text.',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  key: const ValueKey('api_temperature_switch'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Temperature を手動指定'),
                  subtitle: Text(
                    _useCustomTemp
                        ? '指定値: ${_temperature.toStringAsFixed(1)}（低いほど安定的、高いほど多様）'
                        : '未指定（モデル既定値を使用）',
                  ),
                  value: _useCustomTemp,
                  onChanged: _isSaving
                      ? null
                      : (v) => setState(() => _useCustomTemp = v),
                ),
                if (_useCustomTemp)
                  Slider(
                    key: const ValueKey('api_temperature_slider'),
                    value: _temperature.clamp(0.0, 2.0),
                    min: 0.0,
                    max: 2.0,
                    divisions: 20,
                    label: _temperature.toStringAsFixed(1),
                    onChanged: _isSaving
                        ? null
                        : (v) => setState(
                            () => _temperature = double.parse(
                              v.toStringAsFixed(1),
                            ),
                          ),
                  ),
                if (_errorText != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _errorText!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _isSaving
                ? null
                : () => _apply(systemInstruction: '', temperature: null),
            child: const Text('既定に戻す'),
          ),
          TextButton(
            onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            key: const ValueKey('api_advanced_params_save_button'),
            onPressed: _isSaving
                ? null
                : () => _apply(
                    systemInstruction: _systemCtrl.text.trim(),
                    temperature: _useCustomTemp ? _temperature : null,
                  ),
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }
}
