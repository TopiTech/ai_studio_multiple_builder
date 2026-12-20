import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import 'api_advanced_params_dialog.dart';
import 'ui_helpers.dart';

/// One-touch image generation settings shared by every pane.
///
/// In API mode this changes the model, resolution, thinking level and aspect
/// ratio for all parallel requests. In WebView image mode it changes the model
/// URL and syncs resolution, thinking level and aspect ratio into every AI
/// Studio pane's Run Settings panel.
class GenerationSettingsBar extends StatelessWidget {
  const GenerationSettingsBar({super.key, required this.controller});

  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final isApi = controller.mode == WorkspaceMode.api;
        final isWebImage = controller.isWebViewImageMode;
        if (!isApi && !isWebImage) return const SizedBox.shrink();

        final theme = Theme.of(context);
        final settings = controller.settings;
        final preset = controller.selectedImageModelPreset;
        final isCustomApiModel = isApi && settings.activeModelPreset == null;
        final isCompact = MediaQuery.sizeOf(context).width < 600;
        final isSyncing = controller.isSyncingWebviewSettings;
        final enabled =
            !controller.isAnyBatchOrBroadcastRunning &&
            !controller.hasActiveApiGeneration &&
            !isSyncing;
        final aspectRatio =
            AppSettings.supportedAspectRatios.contains(settings.aspectRatio)
            ? settings.aspectRatio
            : '1:1';

        final controls = <Widget>[
          _SettingMenuButton<GeminiImageModelPreset>(
            icon: Icons.auto_awesome,
            label: isCustomApiModel
                ? 'カスタム: ${settings.effectiveApiModelId}'
                : (isCompact ? preset.shortLabel : preset.displayName),
            tooltip: '全画面の画像モデルを一括変更',
            enabled: enabled,
            values: GeminiImageModelPreset.presets,
            selected: isCustomApiModel ? null : preset,
            labelFor: (value) => value.shortLabel,
            onSelected: (value) => runGuardedUiAction(
              context,
              () => controller.setImageModelPreset(value.id),
              errorPrefix: 'モデルの変更に失敗しました',
            ),
          ),
          if (isCustomApiModel) ...[
            const _SettingBadge(
              icon: Icons.photo_size_select_large,
              label: '解像度 モデル既定',
            ),
            const _SettingBadge(
              icon: Icons.psychology_outlined,
              label: '思考 モデル既定',
            ),
          ] else ...[
            _SettingMenuButton<ImageResolution>(
              icon: Icons.photo_size_select_large,
              label:
                  '解像度 ${preset.normalizeResolution(settings.imageResolution).label}',
              tooltip: isWebImage
                  ? '全画面の AI Studio 解像度を一括変更'
                  : '全画面の生成解像度を一括変更',
              enabled: enabled,
              values: preset.supportedResolutions,
              selected: preset.normalizeResolution(settings.imageResolution),
              labelFor: (value) => value.label,
              onSelected: (value) => runGuardedUiAction(
                context,
                () => controller.setImageResolution(value),
                errorPrefix: '解像度の変更に失敗しました',
              ),
            ),
            if (preset.supportsThinking)
              _SettingMenuButton<ThinkingLevel>(
                icon: Icons.psychology_outlined,
                label:
                    '思考 ${preset.normalizeThinkingLevel(settings.thinkingLevel).label}',
                tooltip: isWebImage
                    ? '全画面の AI Studio 思考強度を一括変更'
                    : '全画面の思考強度を一括変更',
                enabled: enabled,
                values: preset.supportedThinkingLevels,
                selected: preset.normalizeThinkingLevel(settings.thinkingLevel),
                labelFor: (value) => value.label,
                onSelected: (value) => runGuardedUiAction(
                  context,
                  () => controller.setThinkingLevel(value),
                  errorPrefix: '思考強度の変更に失敗しました',
                ),
              )
            else
              _SettingBadge(
                icon: Icons.psychology_outlined,
                label: preset.supportedThinkingLevels.isEmpty
                    ? '思考 非対応'
                    : '思考 固定 (${preset.supportedThinkingLevels.first.label})',
              ),
          ],
          _SettingMenuButton<String>(
            icon: Icons.aspect_ratio,
            label: aspectRatio == 'auto' ? '比率 自動' : '比率 $aspectRatio',
            tooltip: isWebImage
                ? '全画面の AI Studio アスペクト比を一括変更'
                : '全画面のアスペクト比を一括変更',
            enabled: enabled,
            values: AppSettings.supportedAspectRatios,
            selected: aspectRatio,
            labelFor: (value) => value == 'auto' ? '自動' : value,
            onSelected: (value) => runGuardedUiAction(
              context,
              () => controller.setAspectRatio(value),
              errorPrefix: 'アスペクト比の変更に失敗しました',
            ),
          ),
          if (isWebImage) ...[
            Tooltip(
              message:
                  '全画面を ${preset.shortLabel} (画像生成) の初期画面へリロードし、選択中の解像度・思考・比率を自動反映',
              child: FilledButton.tonalIcon(
                onPressed: enabled
                    ? () => runGuardedUiAction(
                        context,
                        controller.openAllPanesToAiStudio,
                        errorPrefix: '画面の更新に失敗しました',
                      )
                    : null,
                icon: const Icon(Icons.restart_alt, size: 16),
                label: const Text('全画面 画像生成'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 7,
                  ),
                ),
              ),
            ),
            _SyncActionButton(
              isSyncing: isSyncing,
              enabled: enabled,
              onPressed: () => runGuardedUiAction(
                context,
                () => controller.applyRunSettingsToWebviews(
                  actionLabel: '解像度・思考・比率',
                ),
                errorPrefix: 'WebView 設定の同期に失敗しました',
              ),
            ),
          ],
          if (isApi && controller.isAdvancedMode)
            Tooltip(
              message: 'System Instruction / Temperature を設定',
              child:
                  (settings.apiSystemInstruction.trim().isNotEmpty ||
                      settings.apiTemperature != null)
                  ? FilledButton.tonalIcon(
                      key: const ValueKey('api_advanced_params_button'),
                      onPressed: enabled
                          ? () => safeUnawaited(
                              showApiAdvancedParamsDialog(
                                context,
                                controller: controller,
                              ),
                            )
                          : null,
                      icon: const Icon(Icons.tune, size: 15),
                      label: Text(isCompact ? '詳細済' : '詳細設定済'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                      ),
                    )
                  : OutlinedButton.icon(
                      key: const ValueKey('api_advanced_params_button'),
                      onPressed: enabled
                          ? () => safeUnawaited(
                              showApiAdvancedParamsDialog(
                                context,
                                controller: controller,
                              ),
                            )
                          : null,
                      icon: const Icon(Icons.tune, size: 15),
                      label: Text(isCompact ? '詳細' : '詳細パラメータ'),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                      ),
                    ),
            ),
          if (controller.isHeadlessActive && !isCompact)
            const _SettingBadge(
              icon: Icons.layers_outlined,
              label: '1画面表示 / 4面送信',
            ),
        ];

        return DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerLow,
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: isCompact
                ? const EdgeInsets.fromLTRB(8, 4, 8, 2)
                : const EdgeInsets.fromLTRB(12, 6, 12, 2),
            child: Row(
              children: [
                for (var i = 0; i < controls.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  controls[i],
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SettingMenuButton<T> extends StatelessWidget {
  const _SettingMenuButton({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.values,
    required this.selected,
    required this.labelFor,
    required this.onSelected,
    required this.enabled,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final List<T> values;
  final T? selected;
  final String Function(T value) labelFor;
  final ValueChanged<T> onSelected;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: tooltip,
      child: PopupMenuButton<T>(
        enabled: enabled,
        tooltip: '',
        onSelected: onSelected,
        itemBuilder: (context) => [
          for (final value in values)
            PopupMenuItem<T>(
              value: value,
              child: Row(
                children: [
                  SizedBox(
                    width: 22,
                    child: value == selected
                        ? Icon(
                            Icons.check,
                            size: 16,
                            color: theme.colorScheme.primary,
                          )
                        : null,
                  ),
                  Flexible(
                    child: Text(
                      labelFor(value),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
        ],
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.8),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 14,
                color: enabled
                    ? theme.colorScheme.primary
                    : theme.colorScheme.outline,
              ),
              const SizedBox(width: 5),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 190),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: enabled
                        ? theme.colorScheme.onSurface
                        : theme.colorScheme.outline,
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                Icons.arrow_drop_down,
                size: 16,
                color: enabled
                    ? theme.colorScheme.onSurfaceVariant
                    : theme.colorScheme.outline,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SyncActionButton extends StatelessWidget {
  const _SyncActionButton({
    required this.isSyncing,
    required this.enabled,
    required this.onPressed,
  });

  final bool isSyncing;
  final bool enabled;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      enabled: enabled,
      label: isSyncing ? 'ページ設定を同期中' : 'ページへ反映',
      child: Tooltip(
        message: '現在選択中の解像度・思考・比率を全 WebView 画面へ再適用',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: enabled ? onPressed : null,
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: theme.colorScheme.outlineVariant.withValues(
                    alpha: 0.8,
                  ),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isSyncing)
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    Icon(
                      Icons.sync,
                      size: 14,
                      color: enabled
                          ? theme.colorScheme.primary
                          : theme.colorScheme.outline,
                    ),
                  const SizedBox(width: 5),
                  Text(
                    isSyncing ? '同期中...' : 'ページへ反映',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: enabled
                          ? theme.colorScheme.onSurface
                          : theme.colorScheme.outline,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SettingBadge extends StatelessWidget {
  const _SettingBadge({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: theme.colorScheme.onSecondaryContainer),
          const SizedBox(width: 5),
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSecondaryContainer,
            ),
          ),
        ],
      ),
    );
  }
}
