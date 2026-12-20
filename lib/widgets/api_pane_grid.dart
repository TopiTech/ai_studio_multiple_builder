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
              key: ValueKey('api_pane_card_$index'),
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
    super.key,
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
  bool _isCopyingOrSharing = false;
  final Set<String> _pendingReviewIds = <String>{};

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
      _isCopyingOrSharing = false;
      _pendingReviewIds.clear();
    }
  }

  Future<void> _updateReview({
    required GeneratedImageRecord snapshot,
    ReviewStatus? toggleStatus,
    bool toggleFavorite = false,
    required String errorPrefix,
  }) async {
    final recordId = snapshot.id;
    if (_pendingReviewIds.contains(recordId)) return;
    final targetController = widget.controller;
    final latest = targetController.paneStates[paneIndex].latestRecord;
    final base = (latest != null && latest.id == recordId) ? latest : snapshot;
    final nextStatus = toggleStatus == null
        ? null
        : (base.status == toggleStatus
              ? ReviewStatus.unreviewed
              : toggleStatus);
    final nextFavorite = toggleFavorite ? !base.isFavorite : null;

    _pendingReviewIds.add(recordId);
    try {
      await runGuardedUiAction(
        context,
        () => targetController.updateImageReview(
          imageId: recordId,
          status: nextStatus,
          isFavorite: nextFavorite,
        ),
        errorPrefix: errorPrefix,
      );
    } finally {
      if (identical(widget.controller, targetController)) {
        _pendingReviewIds.remove(recordId);
      }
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
      AddToReferenceResult.busy =>
        controller.lastGlobalNotice ?? '生成中は参照画像を追加できません。',
    };
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _handleCopyOrShare(
    BuildContext context,
    GeneratedImageRecord record,
  ) async {
    if (_isCopyingOrSharing) return;
    final targetController = controller;
    final usesShare = targetController.imagePlatformActions.usesShareSheet;
    _isCopyingOrSharing = true;
    try {
      await runGuardedUiAction(context, () async {
        await targetController.copyOrShareGeneratedImage(record);
        if (!usesShare && context.mounted) {
          ScaffoldMessenger.maybeOf(
            context,
          )?.showSnackBar(const SnackBar(content: Text('画像をクリップボードにコピーしました。')));
        }
      }, errorPrefix: usesShare ? '画像の共有に失敗しました' : 'クリップボードへのコピーに失敗しました');
    } finally {
      if (identical(widget.controller, targetController)) {
        _isCopyingOrSharing = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = controller.paneStates[paneIndex];
    final record = state.latestRecord;
    final theme = Theme.of(context);
    final pickedAccent = theme.brightness == Brightness.dark
        ? Colors.green.shade400
        : Colors.green.shade700;

    Color borderColor = controller.targetPanes[paneIndex]
        ? theme.colorScheme.primary.withValues(alpha: 0.65)
        : theme.dividerColor;
    if (record?.status == ReviewStatus.picked) {
      borderColor = pickedAccent;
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
                final textScale = MediaQuery.textScalerOf(context)
                    .scale(1.0)
                    .clamp(1.0, 1.5);
                final isBusy = controller.isPaneApiBusy(paneIndex);
                final showTune = controller.isAdvancedMode;
                final showCancel =
                    isBusy && controller.isPaneApiCancellable(paneIndex);
                final showNullRefresh = record == null;
                final paneOverride = controller.paneOverrideForPane(paneIndex);
                final overridePreset = paneOverride?.modelId != null
                    ? GeminiImageModelPreset.findByModelId(
                        paneOverride!.modelId!,
                      )
                    : null;
                final fixedChromeWidth =
                    26.0 + // CircleAvatar(20) + gap(6)
                    (showTune ? 28.0 : 0.0) +
                    (showCancel ? 28.0 : 0.0) +
                    (showNullRefresh ? 28.0 : 0.0) +
                    (48.0 * textScale); // Minimum status text room
                final remainingWidth = constraints.maxWidth - fixedChromeWidth;
                final showOverrideBadge =
                    showTune &&
                    paneOverride != null &&
                    remainingWidth >=
                        (record != null ? 160.0 : 64.0) * textScale;
                final badgeMaxWidth = 72.0 * textScale;
                final reservedBadgeWidth = showOverrideBadge
                    ? (badgeMaxWidth + 4.0)
                    : 0.0;
                final reviewRoom = remainingWidth - reservedBadgeWidth;
                final compactActions = reviewRoom < 176.0;
                final foldUtilityActions =
                    !compactActions && reviewRoom < 256.0;
                final isTarget = controller.targetPanes[paneIndex];
                return Row(
                  children: [
                    CircleAvatar(
                      radius: 10,
                      backgroundColor: isTarget
                          ? theme.colorScheme.primary
                          : theme.colorScheme.surfaceContainerHigh,
                      child: Text(
                        '${paneIndex + 1}',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: isTarget
                              ? theme.colorScheme.onPrimary
                              : theme.colorScheme.onSurfaceVariant,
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
                    if (showTune) ...[
                      if (showOverrideBadge)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: badgeMaxWidth),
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
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontSize: 10,
                                  color: theme.colorScheme.onPrimaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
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
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: Icon(
                          Icons.tune,
                          color: paneOverride != null
                              ? theme.colorScheme.primary
                              : null,
                        ),
                        onPressed:
                            (isBusy || controller.isAnyBatchOrBroadcastRunning)
                            ? null
                            : () => safeUnawaited(
                                showPaneOverrideDialog(
                                  context,
                                  controller: controller,
                                  paneIndex: paneIndex,
                                ),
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
                        onTogglePicked: () => safeUnawaited(
                          _updateReview(
                            snapshot: record,
                            toggleStatus: ReviewStatus.picked,
                            errorPrefix: 'レビュー更新に失敗しました',
                          ),
                        ),
                        onToggleRejected: () => safeUnawaited(
                          _updateReview(
                            snapshot: record,
                            toggleStatus: ReviewStatus.rejected,
                            errorPrefix: 'レビュー更新に失敗しました',
                          ),
                        ),
                        onToggleFavorite: () => safeUnawaited(
                          _updateReview(
                            snapshot: record,
                            toggleFavorite: true,
                            errorPrefix: 'お気に入り更新に失敗しました',
                          ),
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
                            !isBusy && !controller.isAnyBatchOrBroadcastRunning,
                        regenerateTooltip: 'この画面のみ再生成',
                      ),
                    if (showCancel)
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
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(12),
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
      return Semantics(
        button: true,
        label: '画面${paneIndex + 1}の生成画像を精査比較ビューで開く',
        child: Tooltip(
          message: '精査比較ビューで開く',
          child: InkWell(
            onTap: () => onInspectSession(record.sessionId),
            child: Stack(
              fit: StackFit.expand,
              children: [
                InteractiveViewer(
                  key: ValueKey('api_viewer_${record.id}'),
                  minScale: 1,
                  maxScale: 5,
                  child: Image(
                    // The grid is a preview; the compare view caps decode at 1600px.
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
                          ? Colors.green.shade800.withValues(alpha: 0.92)
                          : theme.colorScheme.error.withValues(alpha: 0.92),
                      labelStyle: TextStyle(
                        color: record.status == ReviewStatus.picked
                            ? Colors.white
                            : theme.colorScheme.onError,
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ],
            ),
          ),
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
