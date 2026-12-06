import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/generation_models.dart';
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
            physics: const NeverScrollableScrollPhysics(),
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

class _ApiPaneCard extends StatelessWidget {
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
            child: Row(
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
                if (record != null) ...[
                  IconButton(
                    tooltip: '採用',
                    iconSize: 18,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    color: record.status == ReviewStatus.picked
                        ? Colors.green
                        : null,
                    icon: const Icon(Icons.check_circle_outline),
                    onPressed: () => runGuardedUiAction(
                      context,
                      () => controller.updateImageReview(
                        imageId: record.id,
                        status: record.status == ReviewStatus.picked
                            ? ReviewStatus.unreviewed
                            : ReviewStatus.picked,
                      ),
                      errorPrefix: 'レビュー更新に失敗しました',
                    ),
                  ),
                  IconButton(
                    tooltip: '却下',
                    iconSize: 18,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    color: record.status == ReviewStatus.rejected
                        ? theme.colorScheme.error
                        : null,
                    icon: const Icon(Icons.cancel_outlined),
                    onPressed: () => runGuardedUiAction(
                      context,
                      () => controller.updateImageReview(
                        imageId: record.id,
                        status: record.status == ReviewStatus.rejected
                            ? ReviewStatus.unreviewed
                            : ReviewStatus.rejected,
                      ),
                      errorPrefix: 'レビュー更新に失敗しました',
                    ),
                  ),
                  IconButton(
                    tooltip: 'お気に入り',
                    iconSize: 18,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    color: record.isFavorite ? Colors.amber : null,
                    icon: Icon(
                      record.isFavorite ? Icons.star : Icons.star_border,
                    ),
                    onPressed: () => runGuardedUiAction(
                      context,
                      () => controller.updateImageReview(
                        imageId: record.id,
                        isFavorite: !record.isFavorite,
                      ),
                      errorPrefix: 'お気に入り更新に失敗しました',
                    ),
                  ),
                ],
                IconButton(
                  tooltip: 'この画面のみ再生成',
                  iconSize: 18,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  icon: const Icon(Icons.refresh),
                  onPressed: (state.isApiGenerating || controller.isBroadcasting)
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
    if (state.isApiGenerating) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 10),
            Text('Gemini API で生成中...'),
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
                image: SafeFileImage(File(record.filePath)),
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
