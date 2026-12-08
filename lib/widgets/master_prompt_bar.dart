import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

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
  late final FocusNode _promptFocusNode;
  bool _autoSubmitWebview = true;
  bool _isPickingImages = false;
  bool _showCompactTargets = false;

  @override
  void initState() {
    super.initState();
    _promptFocusNode = FocusNode(onKeyEvent: _handlePromptKeyEvent);
  }

  @override
  void dispose() {
    _promptFocusNode.dispose();
    super.dispose();
  }

  KeyEventResult _handlePromptKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!isEnter) return KeyEventResult.ignored;
    if (!HardwareKeyboard.instance.isControlPressed) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        !widget.controller.isBroadcasting &&
        !widget.controller.isHeadlessAutoBatchRunning) {
      unawaited(_send());
    }
    return KeyEventResult.handled;
  }

  Future<void> _pickReferenceImages() async {
    if (_isPickingImages) return;
    setState(() => _isPickingImages = true);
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
            mimeType: ReferenceImageItem.inferMimeType(
              p.extension(path).isNotEmpty ? path : f.name,
            ),
          ),
        );
      }
      if (!mounted) return;
      if (items.isEmpty) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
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
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            content: Text('参照画像は最大14枚までです。上限を超えた画像はスキップされました。'),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text('参照画像の選択に失敗しました: $e')));
    } finally {
      if (mounted) {
        setState(() => _isPickingImages = false);
      } else {
        _isPickingImages = false;
      }
    }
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
    final isAdvanced = ctrl.isAdvancedMode;
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    final isBusy = ctrl.isBroadcasting || ctrl.isHeadlessAutoBatchRunning;
    final missingApiKey = isApi && ctrl.settings.geminiApiKey.trim().isEmpty;

    final showTargetChips = ctrl.activePaneCount > 1;
    final showCompactStaggerNotice =
        !isAdvanced && ctrl.settings.broadcastStaggerEnabled;
    final useCompactTargetToggle =
        isCompact && showTargetChips && !isAdvanced && !showCompactStaggerNotice;
    final showControlsRow = useCompactTargetToggle
        ? _showCompactTargets
        : (showTargetChips || isAdvanced || showCompactStaggerNotice);
    final selectedTargetCount = ctrl.targetPanes
        .take(ctrl.activePaneCount)
        .where((enabled) => enabled)
        .length;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
      ),
      child: Padding(
        padding: isCompact
            ? const EdgeInsets.fromLTRB(8, 5, 8, 6)
            : const EdgeInsets.fromLTRB(12, 8, 12, 10),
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
                                cacheWidth: 160,
                              ),
                              width: 56,
                              height: 56,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => Container(
                                width: 56,
                                height: 56,
                                color:
                                    theme.colorScheme.surfaceContainerHighest,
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
            if (showControlsRow) ...[
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                  if (showTargetChips) ...[
                    Text(
                      '送信対象',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    for (var i = 0; i < ctrl.activePaneCount; i++)
                      Tooltip(
                        message: ctrl.targetPanes[i]
                            ? '画面${i + 1} を送信対象から外す'
                            : '画面${i + 1} を送信対象に含める',
                        child: FilterChip(
                          showCheckmark: false,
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
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                  ],
                  if (showCompactStaggerNotice)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.timer_outlined,
                            size: 13,
                            color: theme.colorScheme.onSecondaryContainer,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'タイムラグ ${AppSettings.formatBroadcastStaggerLabel(ctrl.settings.broadcastStaggerIntervalMs)}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSecondaryContainer,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (!isApi && !ctrl.isWebViewImageMode)
                    Tooltip(
                      message: '全画面をテキストモードの初期画面へリロード',
                      child: FilledButton.tonalIcon(
                        onPressed: isBusy
                            ? null
                            : () => runGuardedUiAction(
                                context,
                                ctrl.openAllPanesToAiStudio,
                                errorPrefix: '画面の更新に失敗しました',
                              ),
                        icon: const Icon(Icons.restart_alt, size: 15),
                        label: const Text('全画面 テキスト'),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ),
                  if (isAdvanced && !isApi) ...[
                    FilterChip(
                      label: const Text('自動送信'),
                      selected: _autoSubmitWebview,
                      onSelected: (v) => setState(() => _autoSubmitWebview = v),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    if (ctrl.isWebViewImageMode) ...[
                      OutlinedButton.icon(
                        onPressed: isBusy
                            ? null
                            : () => runGuardedUiAction(
                                context,
                                ctrl.manualCaptureFromVisiblePanes,
                                errorPrefix: '画像回収に失敗しました',
                              ),
                        icon: const Icon(Icons.photo_camera_back, size: 15),
                        label: const Text('画像回収'),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ],
                  ],
                  if (isAdvanced) ...[
                    Tooltip(
                      message: 'エラー・レート制限対策として画面ごとに待機時間を空けて一斉送信します',
                      child: FilterChip(
                        avatar: const Icon(Icons.timer_outlined, size: 15),
                        label: const Text('タイムラグ'),
                        selected: ctrl.settings.broadcastStaggerEnabled,
                        onSelected: isBusy
                            ? null
                            : (v) => runGuardedUiAction(
                                context,
                                () => ctrl.setBroadcastStagger(enabled: v),
                                errorPrefix: 'タイムラグ設定の変更に失敗しました',
                              ),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                    PopupMenuButton<int>(
                      tooltip: 'タイムラグ間隔を選択（選択すると自動で有効になります）',
                      enabled: !isBusy,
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
                                if (ctrl.settings.broadcastStaggerIntervalMs ==
                                    ms)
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
                            onPressed: isBusy ? null : () {},
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
                  ],
                ),
              ),
              const SizedBox(height: 6),
            ],
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton.filledTonal(
                  tooltip: ctrl.isWebViewTextMode
                      ? '添付画像を追加（最大14枚）'
                      : '参照画像を追加（最大14枚）',
                  visualDensity: isCompact ? VisualDensity.compact : null,
                  onPressed: _isPickingImages ? null : _pickReferenceImages,
                  icon: Badge(
                    isLabelVisible: ctrl.referenceImages.isNotEmpty,
                    label: Text('${ctrl.referenceImages.length}'),
                    child: Icon(
                      Icons.add_photo_alternate_outlined,
                      size: isCompact ? 20 : 24,
                    ),
                  ),
                ),
                if (useCompactTargetToggle) ...[
                  const SizedBox(width: 4),
                  Tooltip(
                    message: '送信対象画面を選択 ($selectedTargetCount/${ctrl.activePaneCount})',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => setState(
                        () => _showCompactTargets = !_showCompactTargets,
                      ),
                      child: Container(
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 7),
                        decoration: BoxDecoration(
                          color: _showCompactTargets
                              ? theme.colorScheme.primaryContainer
                              : theme.colorScheme.surface,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: _showCompactTargets
                                ? theme.colorScheme.primary.withValues(
                                    alpha: 0.6,
                                  )
                                : theme.colorScheme.outlineVariant,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '$selectedTargetCount/${ctrl.activePaneCount}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                                color: _showCompactTargets
                                    ? theme.colorScheme.onPrimaryContainer
                                    : theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                            Icon(
                              _showCompactTargets
                                  ? Icons.expand_more
                                  : Icons.expand_less,
                              size: 14,
                              color: _showCompactTargets
                                  ? theme.colorScheme.onPrimaryContainer
                                  : theme.colorScheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
                SizedBox(width: isCompact ? 6 : 8),
                Expanded(
                  child: TextField(
                    controller: widget.promptController,
                    focusNode: _promptFocusNode,
                    minLines: 1,
                    maxLines: 3,
                    textInputAction: TextInputAction.newline,
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: theme.colorScheme.surface,
                      hintText: isApi
                          ? (isCompact
                                ? 'プロンプトを入力...'
                                : '選択ペインに並列生成するプロンプトを入力... (Ctrl+Enterで送信)')
                          : (ctrl.isWebViewImageMode
                                ? (isCompact
                                      ? '画像生成プロンプトを一斉送信...'
                                      : 'AI Studio (画像生成) に一斉送信するプロンプトを入力... (Ctrl+Enterで送信)')
                                : (isCompact
                                      ? 'プロンプトを一斉送信...'
                                      : 'AI Studio (テキスト) に一斉送信するプロンプトを入力... (Ctrl+Enterで送信)')),
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: isCompact ? 10 : 12,
                        vertical: isCompact ? 8 : 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
                SizedBox(width: isCompact ? 6 : 8),
                if (isCompact)
                  IconButton.filled(
                    tooltip: isApi ? '選択画面に並列生成' : '選択画面へ一斉送信',
                    visualDensity: VisualDensity.compact,
                    onPressed: isBusy ? null : _send,
                    icon: isBusy
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            isApi ? Icons.auto_awesome : Icons.send,
                            size: 19,
                          ),
                  )
                else
                  Tooltip(
                    message: isApi
                        ? '選択画面に並列生成 (Ctrl+Enter)'
                        : '選択画面へ一斉送信 (Ctrl+Enter)',
                    child: FilledButton.icon(
                      onPressed: isBusy ? null : _send,
                      icon: isBusy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(isApi ? Icons.auto_awesome : Icons.send),
                      label: Text(isApi ? '並列生成' : '一斉送信'),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
