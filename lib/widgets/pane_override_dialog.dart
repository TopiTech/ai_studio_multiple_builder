import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';

Future<void> showPaneOverrideDialog(
  BuildContext context, {
  required WorkspaceController controller,
  required int paneIndex,
}) async {
  await showDialog<void>(
    context: context,
    builder: (_) => _PaneOverrideDialog(
      controller: controller,
      paneIndex: paneIndex,
    ),
  );
}

class _PaneOverrideDialog extends StatefulWidget {
  const _PaneOverrideDialog({
    required this.controller,
    required this.paneIndex,
  });

  final WorkspaceController controller;
  final int paneIndex;

  @override
  State<_PaneOverrideDialog> createState() => _PaneOverrideDialogState();
}

class _PaneOverrideDialogState extends State<_PaneOverrideDialog> {
  late String? _selectedModel;
  late ImageResolution? _selectedRes;
  late ThinkingLevel? _selectedThink;
  bool _isSaving = false;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    final ctrl = widget.controller;
    final initial = ctrl.paneOverrideForPane(widget.paneIndex);
    final rawModel = initial?.modelId?.trim();
    _selectedModel = (rawModel == null || rawModel.isEmpty) ? null : rawModel;
    final isCustomBaseModel =
        ctrl.mode == WorkspaceMode.api &&
        ctrl.settings.activeModelPreset == null;
    final hasCustomSelectedModel =
        _selectedModel != null &&
        GeminiImageModelPreset.findByModelId(_selectedModel!) == null;
    final isCustom =
        hasCustomSelectedModel ||
        (_selectedModel == null && isCustomBaseModel);
    final resolvedPreset = isCustom
        ? null
        : (GeminiImageModelPreset.findByModelId(
                _selectedModel ?? ctrl.selectedImageModelPreset.id,
              ) ??
              ctrl.selectedImageModelPreset);
    final res = initial?.imageResolution;
    _selectedRes = (res != null &&
            (isCustom ||
                resolvedPreset == null ||
                resolvedPreset.supportedResolutions.contains(res)))
        ? res
        : null;
    final think = initial?.thinkingLevel;
    final thinkingLocked =
        !isCustom &&
        resolvedPreset != null &&
        (!resolvedPreset.supportsThinking ||
            resolvedPreset.supportedThinkingLevels.length <= 1);
    _selectedThink = (!thinkingLocked &&
            think != null &&
            (isCustom ||
                resolvedPreset == null ||
                resolvedPreset.supportedThinkingLevels.contains(think)))
        ? think
        : null;
  }

  Future<void> _applyOverride(PaneGenerationOverride? override) async {
    if (_isSaving) return;
    final controller = widget.controller;
    if (controller.isAnyBatchOrBroadcastRunning ||
        controller.hasActiveApiGeneration ||
        controller.isSyncingWebviewSettings) {
      setState(
        () => _errorText = '生成・一斉送信・設定同期中はペイン個別設定を変更できません。完了または停止後にお試しください。',
      );
      return;
    }
    setState(() {
      _isSaving = true;
      _errorText = null;
    });
    try {
      await controller.setPaneGenerationOverride(widget.paneIndex, override);
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isSaving = false;
        _errorText = 'ペイン個別設定の更新に失敗しました: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final paneIndex = widget.paneIndex;

    return PopScope(
      canPop: !_isSaving,
      child: ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final theme = Theme.of(context);
          final baseModelPreset = controller.selectedImageModelPreset;
          final isCustomBaseModel =
              controller.mode == WorkspaceMode.api &&
              controller.settings.activeModelPreset == null;
          final baseModelLabel = isCustomBaseModel
              ? 'カスタム: ${controller.settings.effectiveApiModelId}'
              : baseModelPreset.shortLabel;
          final baseRes = controller.settings.imageResolution;
          final baseThink = controller.settings.thinkingLevel;

          final effectiveModelId = _selectedModel ?? baseModelPreset.id;
          final selectedPreset = GeminiImageModelPreset.findByModelId(
            effectiveModelId,
          );
          final hasCustomSelectedModel =
              _selectedModel != null &&
              _selectedModel!.isNotEmpty &&
              GeminiImageModelPreset.findByModelId(_selectedModel!) == null;
          final isEffectiveCustomModel =
              hasCustomSelectedModel ||
              (_selectedModel == null && isCustomBaseModel);
          final resolvedPreset = selectedPreset ?? baseModelPreset;
          final availableResolutions = isEffectiveCustomModel
              ? ImageResolution.values
              : resolvedPreset.supportedResolutions;
          final availableThinking = isEffectiveCustomModel
              ? ThinkingLevel.values
              : resolvedPreset.supportedThinkingLevels;
          final thinkingLocked =
              !isEffectiveCustomModel &&
              (!resolvedPreset.supportsThinking ||
                  availableThinking.length <= 1);
          final safeRes =
              (_selectedRes != null &&
                  availableResolutions.contains(_selectedRes))
              ? _selectedRes
              : null;
          final safeThink =
              (!thinkingLocked &&
                  _selectedThink != null &&
                  availableThinking.contains(_selectedThink))
              ? _selectedThink
              : null;

          return AlertDialog(
            title: Text('画面${paneIndex + 1} の個別設定'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    controller.mode == WorkspaceMode.api
                        ? 'API 並列生成時に、この画面だけ別のモデル・解像度・思考強度を指定できます。'
                        : 'WebView 画像生成モードで、この画面だけ別の設定（モデルURL / Run Settings）を適用します。',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String?>(
                    key: const ValueKey('pane_override_model_dropdown'),
                    initialValue: _selectedModel,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '画像モデル',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      DropdownMenuItem<String?>(
                        value: null,
                        child: Text(
                          '共通設定 ($baseModelLabel)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      for (final preset in GeminiImageModelPreset.presets)
                        DropdownMenuItem<String?>(
                          value: preset.id,
                          child: Text(
                            preset.displayName,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      if (hasCustomSelectedModel)
                        DropdownMenuItem<String?>(
                          value: _selectedModel,
                          child: Text(
                            '$_selectedModel (カスタム)',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _isSaving
                        ? null
                        : (value) {
                            final isCustom =
                                (value == null && isCustomBaseModel) ||
                                (value != null &&
                                    value.isNotEmpty &&
                                    GeminiImageModelPreset.findByModelId(
                                          value,
                                        ) ==
                                        null);
                            final newPreset = isCustom
                                ? null
                                : (GeminiImageModelPreset.findByModelId(
                                        value ?? baseModelPreset.id,
                                      ) ??
                                      baseModelPreset);
                            final nextThinkingLocked =
                                newPreset != null &&
                                (!newPreset.supportsThinking ||
                                    newPreset.supportedThinkingLevels.length <=
                                        1);
                            final nextResolutions =
                                newPreset?.supportedResolutions ??
                                ImageResolution.values;
                            final nextThinking =
                                newPreset?.supportedThinkingLevels ??
                                ThinkingLevel.values;
                            final resetRes =
                                _selectedRes != null &&
                                !nextResolutions.contains(_selectedRes);
                            final resetThink =
                                nextThinkingLocked ||
                                (_selectedThink != null &&
                                    !nextThinking.contains(_selectedThink));
                            setState(() {
                              _selectedModel = value;
                              if (resetRes) {
                                _selectedRes = null;
                              }
                              if (resetThink) {
                                _selectedThink = null;
                              }
                            });
                          },
                  ),
                  const SizedBox(height: 12),
                  KeyedSubtree(
                    key: const ValueKey('pane_override_resolution_dropdown'),
                    child: DropdownButtonFormField<ImageResolution?>(
                      key: ValueKey(
                        'res_${safeRes?.name ?? 'null'}_${isEffectiveCustomModel ? 'custom' : resolvedPreset.id}',
                      ),
                      initialValue: safeRes,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: '解像度',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        DropdownMenuItem<ImageResolution?>(
                          value: null,
                          child: Text(
                            isEffectiveCustomModel
                                ? '共通設定 (モデル既定)'
                                : '共通設定 (${resolvedPreset.normalizeResolution(baseRes).label})',
                          ),
                        ),
                        for (final res in availableResolutions)
                          DropdownMenuItem<ImageResolution?>(
                            value: res,
                            child: Text(res.label),
                          ),
                      ],
                      onChanged: _isSaving
                          ? null
                          : (value) => setState(() => _selectedRes = value),
                    ),
                  ),
                  const SizedBox(height: 12),
                  KeyedSubtree(
                    key: const ValueKey('pane_override_thinking_dropdown'),
                    child: DropdownButtonFormField<ThinkingLevel?>(
                      key: ValueKey(
                        'think_${safeThink?.name ?? 'null'}_${thinkingLocked ? 'locked' : (isEffectiveCustomModel ? 'custom' : resolvedPreset.id)}',
                      ),
                      initialValue: safeThink,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: '思考強度 (Thinking)',
                        border: const OutlineInputBorder(),
                        helperText: thinkingLocked ? 'このモデルの思考強度は固定です' : null,
                      ),
                      items: [
                        DropdownMenuItem<ThinkingLevel?>(
                          value: null,
                          child: Text(
                            isEffectiveCustomModel
                                ? '共通設定 (モデル既定)'
                                : '共通設定 (${resolvedPreset.normalizeThinkingLevel(baseThink).label})',
                          ),
                        ),
                        for (final level in availableThinking)
                          DropdownMenuItem<ThinkingLevel?>(
                            value: level,
                            child: Text(level.label),
                          ),
                      ],
                      onChanged: (_isSaving || thinkingLocked)
                          ? null
                          : (value) => setState(() => _selectedThink = value),
                    ),
                  ),
                  if (_errorText != null) ...[
                    const SizedBox(height: 10),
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
            actions: [
              TextButton(
                onPressed: _isSaving ? null : () => _applyOverride(null),
                child: const Text('共通に戻す'),
              ),
              TextButton(
                onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
                child: const Text('キャンセル'),
              ),
              FilledButton(
                onPressed: _isSaving
                    ? null
                    : () => _applyOverride(
                        PaneGenerationOverride(
                          modelId: _selectedModel,
                          imageResolution: safeRes,
                          thinkingLevel: thinkingLocked ? null : safeThink,
                        ),
                      ),
                child: const Text('適用'),
              ),
            ],
          );
        },
      ),
    );
  }
}
