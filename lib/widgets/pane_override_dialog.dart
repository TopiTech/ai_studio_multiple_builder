import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import 'ui_helpers.dart';

Future<void> showPaneOverrideDialog(
  BuildContext context, {
  required WorkspaceController controller,
  required int paneIndex,
}) async {
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => _PaneOverrideDialog(
      parentContext: context,
      controller: controller,
      paneIndex: paneIndex,
    ),
  );
}

class _PaneOverrideDialog extends StatefulWidget {
  const _PaneOverrideDialog({
    required this.parentContext,
    required this.controller,
    required this.paneIndex,
  });

  final BuildContext parentContext;
  final WorkspaceController controller;
  final int paneIndex;

  @override
  State<_PaneOverrideDialog> createState() => _PaneOverrideDialogState();
}

class _PaneOverrideDialogState extends State<_PaneOverrideDialog> {
  final GlobalKey<FormFieldState<ImageResolution?>> _resolutionFieldKey =
      GlobalKey<FormFieldState<ImageResolution?>>();
  final GlobalKey<FormFieldState<ThinkingLevel?>> _thinkingFieldKey =
      GlobalKey<FormFieldState<ThinkingLevel?>>();

  late String? _selectedModel;
  late ImageResolution? _selectedRes;
  late ThinkingLevel? _selectedThink;

  @override
  void initState() {
    super.initState();
    final initial = widget.controller.paneOverrideForPane(widget.paneIndex);
    final rawModel = initial?.modelId?.trim();
    _selectedModel = (rawModel == null || rawModel.isEmpty) ? null : rawModel;
    _selectedRes = initial?.imageResolution;
    _selectedThink = initial?.thinkingLevel;
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final paneIndex = widget.paneIndex;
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
        hasCustomSelectedModel || (_selectedModel == null && isCustomBaseModel);
    final resolvedPreset = selectedPreset ?? baseModelPreset;
    final availableResolutions = isEffectiveCustomModel
        ? ImageResolution.values
        : resolvedPreset.supportedResolutions;
    final availableThinking = isEffectiveCustomModel
        ? ThinkingLevel.values
        : resolvedPreset.supportedThinkingLevels;
    final thinkingLocked =
        !isEffectiveCustomModel &&
        (!resolvedPreset.supportsThinking || availableThinking.length <= 1);
    final safeRes =
        (_selectedRes != null && availableResolutions.contains(_selectedRes))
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
              style: Theme.of(context).textTheme.bodySmall,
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
              onChanged: (value) {
                final isCustom =
                    (value == null && isCustomBaseModel) ||
                    (value != null &&
                        value.isNotEmpty &&
                        GeminiImageModelPreset.findByModelId(value) == null);
                final newPreset = isCustom
                    ? null
                    : (GeminiImageModelPreset.findByModelId(
                            value ?? baseModelPreset.id,
                          ) ??
                          baseModelPreset);
                final nextThinkingLocked =
                    newPreset != null &&
                    (!newPreset.supportsThinking ||
                        newPreset.supportedThinkingLevels.length <= 1);
                final nextResolutions =
                    newPreset?.supportedResolutions ?? ImageResolution.values;
                final nextThinking =
                    newPreset?.supportedThinkingLevels ?? ThinkingLevel.values;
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
                if (resetRes) {
                  _resolutionFieldKey.currentState?.didChange(null);
                }
                if (resetThink) {
                  _thinkingFieldKey.currentState?.didChange(null);
                }
              },
            ),
            const SizedBox(height: 12),
            KeyedSubtree(
              key: const ValueKey('pane_override_resolution_dropdown'),
              child: DropdownButtonFormField<ImageResolution?>(
                key: _resolutionFieldKey,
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
                onChanged: (value) => setState(() => _selectedRes = value),
              ),
            ),
            const SizedBox(height: 12),
            KeyedSubtree(
              key: const ValueKey('pane_override_thinking_dropdown'),
              child: DropdownButtonFormField<ThinkingLevel?>(
                key: _thinkingFieldKey,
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
                onChanged: thinkingLocked
                    ? null
                    : (value) => setState(() => _selectedThink = value),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            Navigator.of(context).pop();
            safeUnawaited(
              runGuardedUiAction(
                widget.parentContext,
                () => controller.setPaneGenerationOverride(paneIndex, null),
                errorPrefix: 'ペイン個別設定の更新に失敗しました',
              ),
            );
          },
          child: const Text('共通に戻す'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('キャンセル'),
        ),
        FilledButton(
          onPressed: () {
            Navigator.of(context).pop();
            safeUnawaited(
              runGuardedUiAction(
                widget.parentContext,
                () => controller.setPaneGenerationOverride(
                  paneIndex,
                  PaneGenerationOverride(
                    modelId: _selectedModel,
                    imageResolution: safeRes,
                    thinkingLevel: thinkingLocked ? null : safeThink,
                  ),
                ),
                errorPrefix: 'ペイン個別設定の更新に失敗しました',
              ),
            );
          },
          child: const Text('適用'),
        ),
      ],
    );
  }
}
