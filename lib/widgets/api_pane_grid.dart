import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../models/generation_models.dart';
import 'image_export_actions.dart';
import 'pane_override_dialog.dart';
import 'review_action_buttons.dart';
import 'safe_file_image.dart';
import 'ui_helpers.dart';

class ApiPaneGrid extends StatelessWidget {
  const ApiPaneGrid({
    super.key,
    required this.controller,
    required this.promptController,
    required this.onInspectSession,
  });

  final WorkspaceController controller;
  final TextEditingController promptController;
  final void Function(String sessionId) onInspectSession;

  @override
  Widget build(BuildContext context) {
    final count = controller.layout.count;
    final crossAxisCount = count == 1 ? 1 : 2;

    return Padding(
      padding: const EdgeInsets.all(8),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final aspectRatio = computeResponsiveGridAspectRatio(
            constraints: constraints,
            itemCount: count,
            crossAxisCount: crossAxisCount,
          );

          return GridView.builder(
            physics: const ClampingScrollPhysics(),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: crossAxisCount,
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
              childAspectRatio: aspectRatio,
            ),
            itemCount: count,
            itemBuilder: (context, index) => _ApiPaneCard(
              paneIndex: index,
              controller: controller,
              promptController: promptController,
              onInspectSession: onInspectSession,
            ),
          );
        },
      ),
    );
  }
}

class _ApiPaneCard extends StatefulWidget {
  const _ApiPaneCard({
    required this.paneIndex,
    required this.controller,
    required this.promptController,
    required this.onInspectSession,
  });

  final int paneIndex;
  final WorkspaceController controller;
  final TextEditingController promptController;
  final void Function(String sessionId) onInspectSession;

  @override
  State<_ApiPaneCard> createState() => _ApiPaneCardState();
}

class _ApiPaneCardState extends State<_ApiPaneCard> {
  bool _isExporting = false;

  int get paneIndex => widget.paneIndex;
  WorkspaceController get controller => widget.controller;
  TextEditingController get promptController => widget.promptController;
  void Function(String sessionId) get onInspectSession =>
      widget.onInspectSession;

  @override
  void didUpdateWidget(covariant _ApiPaneCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _isExporting = false;
    }
  }

  Future<void> _handleDownload(
    BuildContext context,
    GeneratedImageRecord record,
  ) async {
    if (_isExporting) return;
    final targetController = controller;
    setState(() => _isExporting = true);
    try {
      await saveSingleGeneratedImage(context, targetController, record);
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isExporting = false);
        }
      } else {
        _isExporting = false;
      }
    }
  }

  void _handleAddToReference(
    BuildContext context,
    GeneratedImageRecord record,
  ) {
    final result = controller.addGeneratedImageToReferences(record);
    final msg = switch (result) {
      AddToReferenceResult.added =>
        '参照画像に追加しました（${controller.referenceImages.length}/14枚）。',
      AddToReferenceResult.duplicate => 'この画像は既に参照画像に追加されています。',
      AddToReferenceResult.limitReached => '参照画像は最大14枚までです。',
      AddToReferenceResult.missingFile => '元画像ファイルが見つかりませんでした。',
    };
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _handleCopyOrShare(
    BuildContext context,
    GeneratedImageRecord record,
  ) async {
    final usesShare = controller.imagePlatformActions.usesShareSheet;
    await runGuardedUiAction(context, () async {
      await controller.copyOrShareGeneratedImage(record);
      if (!usesShare && context.mounted) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(const SnackBar(content: Text('画像をクリップボードにコピーしました。')));
      }
    }, errorPrefix: usesShare ? '画像の共有に失敗しました' : 'クリップボードへのコピーに失敗しました');
  }

  @override
  Widget build(BuildContext context) {
    final state = controller.paneStates[paneIndex];
    final record = state.latestRecord;
    final theme = Theme.of(context);

    Color borderColor = controller.targetPanes[paneIndex]
        ? theme.colorScheme.primary.withValues(alpha: 0.65)
        : theme.dividerColor;
    if (record?.status == ReviewStatus.picked) {
      borderColor = Colors.green;
    } else if (record?.status == ReviewStatus.rejected) {
      borderColor = theme.colorScheme.error;
    }

    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLowest,
        border: Border.all(color: borderColor, width: 1.5),
        borderRadius: BorderRadius.circular(10),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            color: theme.colorScheme.surfaceContainerHighest,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final compactActions = constraints.maxWidth < 280;
                final foldUtilityActions =
                    !compactActions && constraints.maxWidth < 360;
                final paneOverride = controller.paneOverrideForPane(paneIndex);
                final overridePreset = paneOverride?.modelId != null
                    ? GeminiImageModelPreset.findByModelId(
                        paneOverride!.modelId!,
                      )
                    : null;
                return Row(
                  children: [
                    CircleAvatar(
                      radius: 10,
                      backgroundColor: controller.targetPanes[paneIndex]
                          ? theme.colorScheme.primary
                          : theme.colorScheme.outline,
                      child: Text(
                        '${paneIndex + 1}',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        state.lastStatusMessage ?? 'API 待機中',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall,
                      ),
                    ),
                    if (controller.isAdvancedMode) ...[
                      if (paneOverride != null && !compactActions)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.primaryContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              overridePreset?.shortLabel ?? '個別',
                              style: theme.textTheme.labelSmall?.copyWith(
                                fontSize: 10,
                                color: theme.colorScheme.onPrimaryContainer,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      IconButton(
                        key: ValueKey('api_pane_override_button_$paneIndex'),
                        tooltip: paneOverride != null
                            ? '個別設定（適用中）を変更'
                            : '画面${paneIndex + 1} のモデル・解像度・思考強度を個別設定',
                        iconSize: 17,
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        icon: Icon(
                          Icons.tune,
                          color: paneOverride != null
                              ? theme.colorScheme.primary
                              : null,
                        ),
                        onPressed:
                            (controller.isPaneApiBusy(paneIndex) ||
                                controller.isAnyBatchOrBroadcastRunning)
                            ? null
                            : () => showPaneOverrideDialog(
                                context,
                                controller: controller,
                                paneIndex: paneIndex,
                              ),
                      ),
                    ],
                    if (record != null)
                      ReviewActionButtons(
                        record: record,
                        compact: compactActions,
                        foldUtilityActions: foldUtilityActions,
                        usesShareSheet:
                            controller.imagePlatformActions.usesShareSheet,
                        onTogglePicked: () => runGuardedUiAction(
                          context,
                          () => controller.updateImageReview(
                            imageId: record.id,
                            status: record.status == ReviewStatus.picked
                                ? ReviewStatus.unreviewed
                                : ReviewStatus.picked,
                          ),
                          errorPrefix: 'レビュー更新に失敗しました',
                        ),
                        onToggleRejected: () => runGuardedUiAction(
                          context,
                          () => controller.updateImageReview(
                            imageId: record.id,
                            status: record.status == ReviewStatus.rejected
                                ? ReviewStatus.unreviewed
                                : ReviewStatus.rejected,
                          ),
                          errorPrefix: 'レビュー更新に失敗しました',
                        ),
                        onToggleFavorite: () => runGuardedUiAction(
                          context,
                          () => controller.updateImageReview(
                            imageId: record.id,
                            isFavorite: !record.isFavorite,
                          ),
                          errorPrefix: 'お気に入り更新に失敗しました',
                        ),
                        onAddToReference: () =>
                            _handleAddToReference(context, record),
                        onCopyOrShare: () =>
                            _handleCopyOrShare(context, record),
                        onDownload: _isExporting
                            ? null
                            : () => safeUnawaited(
                                _handleDownload(context, record),
                              ),
                        onRegenerate: () => runGuardedUiAction(
                          context,
                          () => controller.regenerateSingleApiPane(
                            paneIndex: paneIndex,
                            prompt: promptController.text,
                          ),
                          errorPrefix: '再生成に失敗しました',
                        ),
                        regenerateEnabled:
                            !controller.isPaneApiBusy(paneIndex) &&
                            !controller.isAnyBatchOrBroadcastRunning,
                        regenerateTooltip: 'この画面のみ再生成',
                      ),
                    if (controller.isPaneApiBusy(paneIndex) &&
                        controller.isPaneApiCancellable(paneIndex))
                      IconButton(
                        key: ValueKey('api_pane_cancel_button_$paneIndex'),
                        tooltip: 'この画面の生成を中止',
                        iconSize: 18,
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        color: theme.colorScheme.error,
                        icon: const Icon(Icons.stop_circle_outlined),
                        onPressed: () =>
                            controller.cancelSingleApiPane(paneIndex),
                      ),
                    if (record == null)
                      IconButton(
                        tooltip: 'この画面のみ再生成',
                        iconSize: 18,
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        icon: const Icon(Icons.refresh),
                        onPressed:
                            (controller.isPaneApiBusy(paneIndex) ||
                                controller.isAnyBatchOrBroadcastRunning)
                            ? null
                            : () => runGuardedUiAction(
                                context,
                                () => controller.regenerateSingleApiPane(
                                  paneIndex: paneIndex,
                                  prompt: promptController.text,
                                ),
                                errorPrefix: '再生成に失敗しました',
                              ),
                      ),
                  ],
                );
              },
            ),
          ),
          Expanded(child: _buildBody(context, state, record)),
        ],
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    PaneRuntimeState state,
    GeneratedImageRecord? record,
  ) {
    final theme = Theme.of(context);
    if (controller.isPaneApiBusy(paneIndex)) {
      final canCancel = controller.isPaneApiCancellable(paneIndex);
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 10),
            const Text('Gemini API で生成中...'),
            if (canCancel) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () => controller.cancelSingleApiPane(paneIndex),
                icon: const Icon(Icons.stop, size: 16),
                label: const Text('この画面を中止'),
              ),
            ],
          ],
        ),
      );
    }

    if (state.apiError != null) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Center(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.error_outline,
                  color: theme.colorScheme.error,
                  size: 32,
                ),
                const SizedBox(height: 8),
                Text(
                  state.apiError!,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (record != null) {
      return InkWell(
        onTap: () => onInspectSession(record.sessionId),
        child: Stack(
          fit: StackFit.expand,
          children: [
            InteractiveViewer(
              key: ValueKey('api_viewer_${record.id}'),
              minScale: 1,
              maxScale: 5,
              child: Image(
                // The grid is a preview; the compare view loads the full image.
                // Bounding the preview decode avoids holding four 4K bitmaps.
                image: SafeFileImage.thumbnail(
                  File(record.filePath),
                  cacheWidth: 1024,
                ),
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) =>
                    const Center(child: Icon(Icons.broken_image, size: 36)),
              ),
            ),
            if (record.status != ReviewStatus.unreviewed)
              Positioned(
                top: 8,
                left: 8,
                child: Chip(
                  label: Text(record.status.label),
                  backgroundColor: record.status == ReviewStatus.picked
                      ? Colors.green.withValues(alpha: 0.85)
                      : theme.colorScheme.error.withValues(alpha: 0.85),
                  labelStyle: const TextStyle(color: Colors.white),
                  visualDensity: VisualDensity.compact,
                ),
              ),
          ],
        ),
      );
    }

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.auto_awesome_outlined,
              size: 32,
              color: theme.colorScheme.outline,
            ),
            const SizedBox(height: 6),
            Text(
              '画面 ${paneIndex + 1}\n下部バーから並列生成を実行',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.outline,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
