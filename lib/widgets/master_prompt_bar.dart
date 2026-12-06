import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../models/generation_models.dart';
import 'safe_file_image.dart';
import 'ui_helpers.dart';

class MasterPromptBar extends StatefulWidget {
  const MasterPromptBar({
    super.key,
    required this.controller,
    required this.promptController,
    required this.onOpenSettings,
  });

  final WorkspaceController controller;
  final TextEditingController promptController;
  final VoidCallback onOpenSettings;

  @override
  State<MasterPromptBar> createState() => _MasterPromptBarState();
}

class _MasterPromptBarState extends State<MasterPromptBar> {
  bool _autoSubmitWebview = true;

  Future<void> _pickReferenceImages() async {
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.image,
      );
      if (files.isEmpty) return;
      final items = <ReferenceImageItem>[];
      for (final f in files) {
        final path = f.path;
        if (path == null || path.isEmpty) continue;
        items.add(
          ReferenceImageItem(
            filePath: path,
            fileName: f.name,
            mimeType: ReferenceImageItem.inferMimeType(path),
          ),
        );
      }
      if (!mounted) return;
      if (items.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('選択した画像のファイルパスを取得できませんでした。')),
        );
        return;
      }
      final existingPaths = widget.controller.referenceImages
          .map((e) => e.filePath)
          .toSet();
      final uniquePickedPaths = items.map((e) => e.filePath).toSet();
      final newUniqueCount = uniquePickedPaths.difference(existingPaths).length;
      final added = widget.controller.addReferenceImages(items);
      if (added < newUniqueCount) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('参照画像は最大14枚までです。上限を超えた画像はスキップされました。'),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('参照画像の選択に失敗しました: $e')));
    }
  }

  static String _webViewImageModelBadgeLabel(String url) {
    final model = Uri.tryParse(url)?.queryParameters['model']?.trim() ?? '';
    if (model.isEmpty || model == 'gemini-nano-banana-2.1') {
      return 'Nano Banana 2.1';
    }
    return model;
  }

  Future<void> _send() async {
    await runGuardedUiAction(
      context,
      () => widget.controller.broadcastPromptAndImages(
        prompt: widget.promptController.text,
        autoSubmitWebview: _autoSubmitWebview,
      ),
      errorPrefix: '送信に失敗しました',
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final theme = Theme.of(context);
    final isApi = ctrl.mode == WorkspaceMode.api;
    final missingApiKey = isApi && ctrl.settings.geminiApiKey.trim().isEmpty;

    return Material(
      elevation: 4,
      color: theme.colorScheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (missingApiKey)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 18,
                      color: theme.colorScheme.onErrorContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '有料の Gemini API モードを使用するには設定画面で API キーを登録してください。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: widget.onOpenSettings,
                      child: const Text('設定を開く'),
                    ),
                  ],
                ),
              ),
            if (ctrl.referenceImages.isNotEmpty)
              SizedBox(
                height: 68,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: ctrl.referenceImages.length + 1,
                  separatorBuilder: (_, _) => const SizedBox(width: 4),
                  itemBuilder: (context, index) {
                    if (index == ctrl.referenceImages.length) {
                      return Center(
                        child: TextButton.icon(
                          onPressed: ctrl.clearReferenceImages,
                          icon: const Icon(Icons.delete_sweep, size: 18),
                          label: const Text('全解除'),
                        ),
                      );
                    }
                    final item = ctrl.referenceImages[index];
                    return Padding(
                      padding: const EdgeInsets.only(top: 6, right: 6),
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: Image(
                              image: SafeFileImage.thumbnail(
                                File(item.filePath),
                                cacheWidth: 256,
                              ),
                              width: 56,
                              height: 56,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => Container(
                                width: 56,
                                height: 56,
                                color: theme.colorScheme.surfaceContainerHighest,
                                child: const Icon(Icons.broken_image, size: 20),
                              ),
                            ),
                          ),
                          Positioned(
                            top: -6,
                            right: -6,
                            child: InkWell(
                              onTap: () => ctrl.removeReferenceImageAt(index),
                              child: CircleAvatar(
                                radius: 10,
                                backgroundColor: theme.colorScheme.error,
                                child: Icon(
                                  Icons.close,
                                  size: 12,
                                  color: theme.colorScheme.onError,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            if (ctrl.referenceImages.isNotEmpty) const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('送信対象:', style: theme.textTheme.labelMedium),
                for (var i = 0; i < ctrl.layout.count; i++)
                  FilterChip(
                    label: Text(
                      !isApi &&
                              ctrl.settings.webViewAccountMode ==
                                  WebViewAccountMode.dual
                          ? '画面${i + 1} (A${ctrl.accountIndexForPane(i) + 1})'
                          : '画面${i + 1}',
                    ),
                    selected: ctrl.targetPanes[i],
                    onSelected: (_) => ctrl.toggleTargetPane(i),
                    visualDensity: VisualDensity.compact,
                  ),
                if (isApi) ...[
                  const SizedBox(width: 6),
                  DropdownButton<String>(
                    value: AppSettings.supportedAspectRatios.contains(
                          ctrl.settings.aspectRatio,
                        )
                        ? ctrl.settings.aspectRatio
                        : '1:1',
                    isDense: true,
                    underline: const SizedBox.shrink(),
                    items: AppSettings.supportedAspectRatios
                        .map(
                          (r) =>
                              DropdownMenuItem(value: r, child: Text('比率 $r')),
                        )
                        .toList(),
                    onChanged: (value) {
                      if (value != null) {
                        runGuardedUiAction(
                          context,
                          () => ctrl.updateSettings(
                            ctrl.settings.copyWith(aspectRatio: value),
                          ),
                          errorPrefix: 'アスペクト比の変更に失敗しました',
                        );
                      }
                    },
                  ),
                  Chip(
                    avatar: const Icon(Icons.memory, size: 15),
                    label: Text(
                      ctrl.settings.effectiveApiModelId,
                      style: theme.textTheme.labelSmall,
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                ] else ...[
                  FilterChip(
                    label: const Text('自動送信'),
                    selected: _autoSubmitWebview,
                    onSelected: (v) => setState(() => _autoSubmitWebview = v),
                    visualDensity: VisualDensity.compact,
                  ),
                  if (ctrl.isWebViewImageMode) ...[
                    OutlinedButton.icon(
                      onPressed: () => runGuardedUiAction(
                        context,
                        ctrl.manualCaptureFromVisiblePanes,
                        errorPrefix: '画像回収に失敗しました',
                      ),
                      icon: const Icon(Icons.photo_camera_back, size: 16),
                      label: const Text('画像回収'),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                    Chip(
                      avatar: const Icon(Icons.auto_awesome, size: 15),
                      label: Text(
                        _webViewImageModelBadgeLabel(
                          ctrl.settings.aiStudioImageUrl,
                        ),
                        style: theme.textTheme.labelSmall,
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ],
                Tooltip(
                  message: 'エラー・レート制限対策として画面ごとに待機時間を空けて一斉送信します',
                  child: FilterChip(
                    avatar: const Icon(Icons.timer_outlined, size: 15),
                    label: const Text('タイムラグ'),
                    selected: ctrl.settings.broadcastStaggerEnabled,
                    onSelected: ctrl.isBroadcasting
                        ? null
                        : (v) => runGuardedUiAction(
                            context,
                            () => ctrl.setBroadcastStagger(enabled: v),
                            errorPrefix: 'タイムラグ設定の変更に失敗しました',
                          ),
                    visualDensity: VisualDensity.compact,
                  ),
                ),
                PopupMenuButton<int>(
                  tooltip: 'タイムラグ間隔を選択（選択すると自動で有効になります）',
                  enabled: !ctrl.isBroadcasting,
                  initialValue: ctrl.settings.broadcastStaggerIntervalMs,
                  onSelected: (ms) => runGuardedUiAction(
                    context,
                    () => ctrl.setBroadcastStagger(
                      enabled: true,
                      intervalMs: ms,
                    ),
                    errorPrefix: 'タイムラグ設定の変更に失敗しました',
                  ),
                  itemBuilder: (context) => [
                    for (final ms in AppSettings.broadcastStaggerPresetsMs)
                      PopupMenuItem<int>(
                        value: ms,
                        child: Row(
                          children: [
                            if (ctrl.settings.broadcastStaggerIntervalMs == ms)
                              const Icon(Icons.check, size: 16)
                            else
                              const SizedBox(width: 16),
                            const SizedBox(width: 8),
                            Text(
                              '${AppSettings.formatBroadcastStaggerLabel(ms)} 間隔',
                            ),
                          ],
                        ),
                      ),
                  ],
                  child: Focus(
                    canRequestFocus: false,
                    descendantsAreFocusable: false,
                    child: IgnorePointer(
                      child: OutlinedButton(
                        onPressed: ctrl.isBroadcasting ? null : () {},
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              AppSettings.formatBroadcastStaggerLabel(
                                ctrl.settings.broadcastStaggerIntervalMs,
                              ),
                            ),
                            const SizedBox(width: 2),
                            const Icon(Icons.arrow_drop_down, size: 16),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton.filledTonal(
                  tooltip: ctrl.isWebViewTextMode
                      ? '添付画像を追加（最大14枚）'
                      : '参照画像を追加（最大14枚）',
                  onPressed: _pickReferenceImages,
                  icon: Badge(
                    isLabelVisible: ctrl.referenceImages.isNotEmpty,
                    label: Text('${ctrl.referenceImages.length}'),
                    child: const Icon(Icons.add_photo_alternate_outlined),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: widget.promptController,
                    minLines: 1,
                    maxLines: 3,
                    textInputAction: TextInputAction.newline,
                    decoration: InputDecoration(
                      hintText: isApi
                          ? '全選択ペインに同時生成するプロンプトを入力（有料 Gemini API）...'
                          : (ctrl.isWebViewImageMode
                                ? '全選択 AI Studio (画像生成) 画面に同時注入するプロンプトを入力...'
                                : '全選択 AI Studio (テキスト) 画面に同時注入するプロンプトを入力...'),
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: ctrl.isBroadcasting ? null : _send,
                  icon: ctrl.isBroadcasting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(isApi ? Icons.auto_awesome : Icons.send),
                  label: Text(isApi ? '並列生成' : '一斉送信'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
