import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';

Future<void> showPaneOverrideDialog(
  BuildContext context, {
  required WorkspaceController controller,
  required int paneIndex,
}) async {
  final initial = controller.paneOverrideForPane(paneIndex);
  String? selectedModel = initial?.modelId;
  ImageResolution? selectedRes = initial?.imageResolution;
  ThinkingLevel? selectedThink = initial?.thinkingLevel;

  final baseModelPreset = controller.selectedImageModelPreset;
  final baseRes = controller.settings.imageResolution;
  final baseThink = controller.settings.thinkingLevel;

  await showDialog<void>(
    context: context,
    builder: (dialogContext) {
      return StatefulBuilder(
        builder: (context, setDialogState) {
          final effectiveModelId = selectedModel ?? baseModelPreset.id;
          final effectivePreset =
              GeminiImageModelPreset.findByModelId(effectiveModelId) ??
              baseModelPreset;
          final availableResolutions = effectivePreset.supportedResolutions;
          final availableThinking = effectivePreset.supportedThinkingLevels;
          final safeRes =
              (selectedRes != null &&
                  availableResolutions.contains(selectedRes))
              ? selectedRes
              : null;
          final safeThink =
              (selectedThink != null &&
                  availableThinking.contains(selectedThink))
              ? selectedThink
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
                    initialValue: selectedModel,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '画像モデル',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      DropdownMenuItem<String?>(
                        value: null,
                        child: Text(
                          '共通設定 (${baseModelPreset.shortLabel})',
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
                    ],
                    onChanged: (value) {
                      setDialogState(() {
                        selectedModel = value;
                        final newPreset =
                            GeminiImageModelPreset.findByModelId(
                              value ?? baseModelPreset.id,
                            ) ??
                            baseModelPreset;
                        if (selectedRes != null &&
                            !newPreset.supportedResolutions.contains(
                              selectedRes,
                            )) {
                          selectedRes = null;
                        }
                        if (selectedThink != null &&
                            !newPreset.supportedThinkingLevels.contains(
                              selectedThink,
                            )) {
                          selectedThink = null;
                        }
                      });
                    },
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<ImageResolution?>(
                    key: const ValueKey('pane_override_resolution_dropdown'),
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
                          '共通設定 (${effectivePreset.normalizeResolution(baseRes).label})',
                        ),
                      ),
                      for (final res in availableResolutions)
                        DropdownMenuItem<ImageResolution?>(
                          value: res,
                          child: Text(res.label),
                        ),
                    ],
                    onChanged: (value) =>
                        setDialogState(() => selectedRes = value),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<ThinkingLevel?>(
                    key: const ValueKey('pane_override_thinking_dropdown'),
                    initialValue: safeThink,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: '思考強度 (Thinking)',
                      border: const OutlineInputBorder(),
                      helperText: availableThinking.length <= 1
                          ? 'このモデルの思考強度は固定です'
                          : null,
                    ),
                    items: [
                      DropdownMenuItem<ThinkingLevel?>(
                        value: null,
                        child: Text(
                          '共通設定 (${effectivePreset.normalizeThinkingLevel(baseThink).label})',
                        ),
                      ),
                      for (final level in availableThinking)
                        DropdownMenuItem<ThinkingLevel?>(
                          value: level,
                          child: Text(level.label),
                        ),
                    ],
                    onChanged: availableThinking.length <= 1
                        ? null
                        : (value) => setDialogState(() => selectedThink = value),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  Navigator.of(dialogContext).pop();
                  await controller.setPaneGenerationOverride(paneIndex, null);
                },
                child: const Text('共通に戻す'),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('キャンセル'),
              ),
              FilledButton(
                onPressed: () async {
                  Navigator.of(dialogContext).pop();
                  await controller.setPaneGenerationOverride(
                    paneIndex,
                    PaneGenerationOverride(
                      modelId: selectedModel,
                      imageResolution: safeRes,
                      thinkingLevel: safeThink,
                    ),
                  );
                },
                child: const Text('適用'),
              ),
            ],
          );
        },
      );
    },
  );
}
