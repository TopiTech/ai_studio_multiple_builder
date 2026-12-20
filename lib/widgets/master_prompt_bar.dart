import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import 'prompt_library_sheets.dart';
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
  bool _isDraggingFiles = false;

  @override
  void initState() {
    super.initState();
    _promptFocusNode = FocusNode(
      debugLabel: 'master_prompt_input',
      onKeyEvent: _handlePromptKeyEvent,
    );
  }

  @override
  void didUpdateWidget(covariant MasterPromptBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _isPickingImages = false;
      _isDraggingFiles = false;
    }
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
    final isCtrl = HardwareKeyboard.instance.isControlPressed;
    if (!isCtrl) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyV &&
        !HardwareKeyboard.instance.isAltPressed &&
        !HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isMetaPressed) {
      if (!widget.controller.isAnyBatchOrBroadcastRunning &&
          !widget.controller.hasActiveApiGeneration) {
        safeUnawaited(_pasteClipboardImages());
      }
      return KeyEventResult.ignored;
    }
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!isEnter) return KeyEventResult.ignored;
    if (HardwareKeyboard.instance.isAltPressed ||
        HardwareKeyboard.instance.isShiftPressed ||
        HardwareKeyboard.instance.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final composing = widget.promptController.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        !widget.controller.isAnyBatchOrBroadcastRunning &&
        !widget.controller.hasActiveApiGeneration) {
      safeUnawaited(_send());
    }
    return KeyEventResult.handled;
  }

  Future<void> _pasteClipboardImages() async {
    await runGuardedUiAction(context, () async {
      await widget.controller.pasteReferenceImagesFromClipboard(
        silentOnError: false,
      );
    }, errorPrefix: 'クリップボード貼り付けに失敗しました');
  }

  void _handleAttachPaths(Iterable<String> rawPaths, {String? sourceLabel}) {
    if (widget.controller.isAnyBatchOrBroadcastRunning ||
        widget.controller.hasActiveApiGeneration) {
      final res = widget.controller.attachReferencePaths(rawPaths);
      if (!mounted) return;
      if (res.addedCount == 0) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              widget.controller.lastGlobalNotice ?? '生成・一斉送信中は参照画像を追加できません。',
            ),
          ),
        );
      }
      return;
    }
    final res = widget.controller.attachReferencePaths(rawPaths);
    if (!mounted) return;
    if (res.addedCount == 0 &&
        res.skippedDuplicateCount == 0 &&
        res.skippedLimitCount == 0 &&
        res.skippedUnsupportedCount == 0 &&
        res.skippedMissingCount == 0) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('${sourceLabel ?? '指定した'}画像のファイルパスを取得できませんでした。'),
        ),
      );
      return;
    }
    final notes = <String>[];
    if (res.addedCount > 0) {
      notes.add('${res.addedCount}枚追加');
    }
    if (res.skippedMissingCount > 0) {
      notes.add('見つからないファイル ${res.skippedMissingCount}件スキップ');
    }
    if (res.skippedUnsupportedCount > 0) {
      notes.add('非対応形式 ${res.skippedUnsupportedCount}件スキップ');
    }
    if (res.skippedLimitCount > 0) {
      notes.add('上限14枚超過 ${res.skippedLimitCount}件スキップ');
    }
    if (res.skippedDuplicateCount > 0 && res.addedCount == 0) {
      notes.add('既に登録済み');
    }
    if (res.skippedMissingCount > 0 ||
        res.skippedUnsupportedCount > 0 ||
        res.skippedLimitCount > 0 ||
        (res.addedCount == 0 && notes.isNotEmpty) ||
        sourceLabel != null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            res.skippedLimitCount > 0
                ? '参照画像は最大14枚までです（${notes.join(' / ')}）。'
                : '参照画像: ${notes.join(' / ')}',
          ),
        ),
      );
    }
  }

  Future<void> _pickReferenceImages() async {
    if (_isPickingImages) return;
    final targetController = widget.controller;
    setState(() => _isPickingImages = true);
    try {
      final files = await FilePicker.pickFiles(type: FileType.image);
      if (files.isEmpty) return;
      final paths = files
          .map((f) => f.path)
          .whereType<String>()
          .where((path) => path.isNotEmpty)
          .toList();
      if (!mounted || !identical(widget.controller, targetController)) return;
      if (targetController.isAnyBatchOrBroadcastRunning ||
          targetController.hasActiveApiGeneration) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('生成・一斉送信中は参照画像を追加できません。')),
        );
        return;
      }
      if (paths.isEmpty) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('選択した画像のファイルパスを取得できませんでした。')),
        );
        return;
      }
      _handleAttachPaths(paths);
    } catch (e) {
      if (!mounted || !identical(widget.controller, targetController)) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('参照画像の選択に失敗しました: $e')));
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isPickingImages = false);
        }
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
        autoSubmitWebview: !widget.controller.isAdvancedMode || _autoSubmitWebview,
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
    final isBusy =
        ctrl.isAnyBatchOrBroadcastRunning || ctrl.hasActiveApiGeneration;
    final missingApiKey =
        (isApi || ctrl.settings.promptOptimizationEnabled) &&
        ctrl.settings.geminiApiKey.trim().isEmpty;
    final costEstimate = isApi ? ctrl.estimatePendingApiCost() : null;
    final hasCustomApiParams =
        isApi &&
        isAdvanced &&
        (ctrl.settings.apiSystemInstruction.trim().isNotEmpty ||
            ctrl.settings.apiTemperature != null);

    final showTargetChips = ctrl.activePaneCount > 1;
    final showVariationChip =
        ctrl.activePaneCount > 1 || ctrl.promptVariationMode || isAdvanced;
    final showOptimizeChip =
        isAdvanced || ctrl.settings.promptOptimizationEnabled;
    final showCompactStaggerNotice =
        !isAdvanced && ctrl.settings.broadcastStaggerEnabled;
    final useCompactTargetToggle =
        isCompact &&
        showTargetChips &&
        !isAdvanced &&
        !showCompactStaggerNotice &&
        !ctrl.promptVariationMode &&
        !showOptimizeChip;
    final showControlsRow = useCompactTargetToggle
        ? _showCompactTargets
        : (showTargetChips ||
              isAdvanced ||
              showCompactStaggerNotice ||
              showVariationChip ||
              showOptimizeChip);
    final selectedTargetCount = ctrl.targetPanes
        .take(ctrl.activePaneCount)
        .where((enabled) => enabled)
        .length;
    final mediaSize = MediaQuery.sizeOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final availableHeight = (mediaSize.height - viewInsets.bottom).clamp(
      0.0,
      mediaSize.height,
    );
    final double scaledStacked = availableHeight * 0.35;
    final double stackedMaxHeight = scaledStacked
        .clamp(math.min<double>(72.0, scaledStacked), 280.0)
        .toDouble();
    final hasStackedSections =
        _isDraggingFiles ||
        missingApiKey ||
        costEstimate != null ||
        ctrl.referenceImages.isNotEmpty ||
        showControlsRow ||
        ctrl.promptVariationMode;

    return DropTarget(
      onDragEntered: (_) {
        if (isBusy) return;
        if (!_isDraggingFiles && mounted) {
          setState(() => _isDraggingFiles = true);
        }
      },
      onDragExited: (_) {
        if (_isDraggingFiles && mounted) {
          setState(() => _isDraggingFiles = false);
        }
      },
      onDragDone: (details) {
        if (_isDraggingFiles && mounted) {
          setState(() => _isDraggingFiles = false);
        }
        if (widget.controller.isAnyBatchOrBroadcastRunning ||
            widget.controller.hasActiveApiGeneration) {
          return;
        }
        try {
          _handleAttachPaths(
            details.files.map((f) => f.path),
            sourceLabel: 'ドロップされた',
          );
        } catch (e) {
          if (!mounted) return;
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(content: Text('ドロップされた画像の追加に失敗しました: $e')),
          );
        }
      },
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: _isDraggingFiles
              ? theme.colorScheme.primaryContainer.withValues(alpha: 0.45)
              : theme.colorScheme.surfaceContainerLow,
          border: Border(
            top: BorderSide(
              color: _isDraggingFiles
                  ? theme.colorScheme.primary
                  : theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
              width: _isDraggingFiles ? 2 : 1,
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
              if (hasStackedSections)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: stackedMaxHeight),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_isDraggingFiles)
                Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.file_upload_outlined,
                        size: 16,
                        color: theme.colorScheme.onPrimaryContainer,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '画像ファイルをドロップして参照画像に追加',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: theme.colorScheme.onPrimaryContainer,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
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
                          isApi
                              ? '有料の Gemini API モードを使用するには設定画面で API キーを登録してください。'
                              : 'プロンプト自動最適化を使用するには設定画面で Gemini API キーを登録してください。',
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
              if (costEstimate != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    children: [
                      Icon(
                        Icons.payments_outlined,
                        size: 14,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          _formatPendingCostLabel(costEstimate),
                          key: const ValueKey('api_cost_estimate_label'),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (hasCustomApiParams) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.tertiaryContainer,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            'System/Temp 適用中',
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontSize: 10,
                              color: theme.colorScheme.onTertiaryContainer,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              if (ctrl.referenceImages.isNotEmpty)
                SizedBox(
                  height: 74,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: ctrl.referenceImages.length + 1,
                    separatorBuilder: (_, _) => const SizedBox(width: 4),
                    itemBuilder: (context, index) {
                      if (index == ctrl.referenceImages.length) {
                        return Center(
                          child: TextButton.icon(
                            onPressed: isBusy ? null : ctrl.clearReferenceImages,
                            icon: const Icon(Icons.delete_sweep, size: 18),
                            label: const Text('全解除'),
                          ),
                        );
                      }
                      final item = ctrl.referenceImages[index];
                      return Padding(
                        padding: const EdgeInsets.only(top: 10, right: 10),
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
                                  child: const Icon(
                                    Icons.broken_image,
                                    size: 20,
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              top: -10,
                              right: -10,
                              child: Semantics(
                                button: true,
                                enabled: !isBusy,
                                label: '参照画像${index + 1}を削除',
                                child: Tooltip(
                                  message: '参照画像を削除',
                                  child: Material(
                                    type: MaterialType.transparency,
                                    child: InkWell(
                                      customBorder: const CircleBorder(),
                                      onTap: isBusy
                                          ? null
                                          : () => ctrl.removeReferenceImageAt(
                                              index,
                                            ),
                                      child: SizedBox(
                                        width: 32,
                                        height: 32,
                                        child: Center(
                                          child: CircleAvatar(
                                            radius: 10,
                                            backgroundColor: isBusy
                                                ? theme.colorScheme.outline
                                                : theme.colorScheme.error,
                                            child: Icon(
                                              Icons.close,
                                              size: 12,
                                              color: theme.colorScheme.onError,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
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
                  child: Row(
                    children: [
                      if (showTargetChips) ...[
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Text(
                            '送信対象',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        for (var i = 0; i < ctrl.activePaneCount; i++)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: Tooltip(
                              message: ctrl.targetPanes[i]
                                  ? '画面${i + 1} を送信対象から外す'
                                  : '画面${i + 1} を送信対象に含める',
                              child: FilterChip(
                                showCheckmark: false,
                                label: Text(
                                  !isApi &&
                                          ctrl
                                              .settings
                                              .webViewAccountMode
                                              .isMultiAccount
                                      ? '画面${i + 1} (A${ctrl.accountIndexForPane(i) + 1})'
                                      : '画面${i + 1}',
                                ),
                                selected: ctrl.targetPanes[i],
                                onSelected: isBusy
                                    ? null
                                    : (_) => ctrl.toggleTargetPane(i),
                                visualDensity: VisualDensity.compact,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                              ),
                            ),
                          ),
                      ],
                      if (showCompactStaggerNotice)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Container(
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
                                    color:
                                        theme.colorScheme.onSecondaryContainer,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (showVariationChip)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Tooltip(
                            message: '{案1|案2|案3|案4} 構文を対象画面ごとに展開して送信します',
                            child: FilterChip(
                              key: const ValueKey('prompt_variation_toggle'),
                              avatar: const Icon(Icons.alt_route, size: 15),
                              label: const Text('{a|b} 展開'),
                              selected: ctrl.promptVariationMode,
                              onSelected: isBusy
                                  ? null
                                  : (v) => ctrl.setPromptVariationMode(v),
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                        ),
                      if (showOptimizeChip)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Tooltip(
                            message: '送信前に Gemini API でプロンプトを自動最適化します（要 API キー）',
                            child: FilterChip(
                              key: const ValueKey('prompt_optimization_toggle'),
                              avatar: const Icon(Icons.auto_fix_high, size: 15),
                              label: const Text('自動最適化'),
                              selected: ctrl.settings.promptOptimizationEnabled,
                              onSelected: isBusy
                                  ? null
                                  : (v) => runGuardedUiAction(
                                      context,
                                      () => ctrl.setPromptOptimization(
                                        enabled: v,
                                      ),
                                      errorPrefix: 'プロンプト自動最適化設定の変更に失敗しました',
                                    ),
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                        ),
                      if (!isApi && !ctrl.isWebViewImageMode)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Tooltip(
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
                        ),
                      if (isAdvanced && !isApi) ...[
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: FilterChip(
                            label: const Text('自動送信'),
                            selected: _autoSubmitWebview,
                            onSelected: isBusy
                                ? null
                                : (v) => setState(() => _autoSubmitWebview = v),
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                        if (ctrl.isWebViewImageMode)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: OutlinedButton.icon(
                              onPressed: isBusy
                                  ? null
                                  : () => runGuardedUiAction(
                                      context,
                                      ctrl.manualCaptureFromVisiblePanes,
                                      errorPrefix: '画像回収に失敗しました',
                                    ),
                              icon: const Icon(
                                Icons.photo_camera_back,
                                size: 15,
                              ),
                              label: const Text('画像回収'),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                            ),
                          ),
                      ],
                      if (isAdvanced) ...[
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Tooltip(
                            message: 'エラー・レート制限対策として画面ごとに待機時間を空けて一斉送信します',
                            child: FilterChip(
                              avatar: const Icon(
                                Icons.timer_outlined,
                                size: 15,
                              ),
                              label: const Text('タイムラグ'),
                              selected: ctrl.settings.broadcastStaggerEnabled,
                              onSelected: isBusy
                                  ? null
                                  : (v) => runGuardedUiAction(
                                      context,
                                      () => ctrl.setBroadcastStagger(
                                        enabled: v,
                                      ),
                                      errorPrefix: 'タイムラグ設定の変更に失敗しました',
                                    ),
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                        ),
                        PopupMenuButton<int>(
                          tooltip: 'タイムラグ間隔を選択（選択すると自動で有効になります）',
                          enabled: !isBusy,
                          initialValue:
                              ctrl.settings.broadcastStaggerIntervalMs,
                          onSelected: (ms) => runGuardedUiAction(
                            context,
                            () => ctrl.setBroadcastStagger(
                              enabled: true,
                              intervalMs: ms,
                            ),
                            errorPrefix: 'タイムラグ設定の変更に失敗しました',
                          ),
                          itemBuilder: (context) => [
                            for (final ms
                                in AppSettings.broadcastStaggerPresetsMs)
                              PopupMenuItem<int>(
                                value: ms,
                                child: Row(
                                  children: [
                                    if (ctrl
                                            .settings
                                            .broadcastStaggerIntervalMs ==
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
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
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
                                        ctrl
                                            .settings
                                            .broadcastStaggerIntervalMs,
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
              if (ctrl.promptVariationMode)
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: widget.promptController,
                  builder: (context, value, _) {
                    final expandedVariations = PromptVariationUtils.expand(
                      value.text,
                    );
                    final hasSyntax = expandedVariations.length > 1;
                    final expandedMap = hasSyntax
                        ? ctrl.previewExpandedPrompts(
                            value.text,
                            preExpanded: expandedVariations,
                          )
                        : const <int, String>{};
                    return Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.secondaryContainer.withValues(
                          alpha: 0.65,
                        ),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: hasSyntax && expandedMap.isNotEmpty
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '展開プレビュー (${expandedMap.length}画面)',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color:
                                        theme.colorScheme.onSecondaryContainer,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  children: [
                                    for (final entry in expandedMap.entries)
                                      Text(
                                        '画面${entry.key + 1}: ${entry.value}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.labelSmall
                                            ?.copyWith(
                                              color: theme
                                                  .colorScheme
                                                  .onSecondaryContainer,
                                            ),
                                      ),
                                  ],
                                ),
                              ],
                            )
                          : Text(
                              'バリエーション展開 ON: 例「{アニメ調|写実的|油絵|水彩} の猫」と入力すると選択画面へ順番に割り当てられます',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: theme.colorScheme.onSecondaryContainer,
                              ),
                            ),
                    );
                  },
                ),
                      ],
                    ),
                  ),
                ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  IconButton.filledTonal(
                    tooltip: ctrl.isWebViewTextMode
                        ? '添付画像を追加（最大14枚）'
                        : '参照画像を追加（最大14枚 / D&D・Ctrl+V可）',
                    visualDensity: isCompact ? VisualDensity.compact : null,
                    constraints: isCompact
                        ? const BoxConstraints.tightFor(width: 34, height: 34)
                        : null,
                    padding: isCompact ? EdgeInsets.zero : null,
                    onPressed: (_isPickingImages || isBusy)
                        ? null
                        : _pickReferenceImages,
                    icon: Badge(
                      isLabelVisible: ctrl.referenceImages.isNotEmpty,
                      label: Text('${ctrl.referenceImages.length}'),
                      child: Icon(
                        Icons.add_photo_alternate_outlined,
                        size: isCompact ? 18 : 22,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('prompt_templates_button'),
                    tooltip: 'プロンプトテンプレート',
                    visualDensity: VisualDensity.compact,
                    constraints: BoxConstraints.tightFor(
                      width: isCompact ? 32 : 36,
                      height: isCompact ? 34 : 38,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: () => safeUnawaited(
                      showPromptTemplatesModal(
                        context,
                        controller: ctrl,
                        promptController: widget.promptController,
                      ),
                    ),
                    icon: Icon(
                      Icons.bookmarks_outlined,
                      size: isCompact ? 18 : 20,
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('prompt_history_button'),
                    tooltip: 'プロンプト履歴',
                    visualDensity: VisualDensity.compact,
                    constraints: BoxConstraints.tightFor(
                      width: isCompact ? 32 : 36,
                      height: isCompact ? 34 : 38,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: () => safeUnawaited(
                      showPromptHistoryModal(
                        context,
                        controller: ctrl,
                        promptController: widget.promptController,
                      ),
                    ),
                    icon: Icon(Icons.history, size: isCompact ? 18 : 20),
                  ),
                  if (useCompactTargetToggle) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message:
                          '送信対象画面を選択 ($selectedTargetCount/${ctrl.activePaneCount})',
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () => setState(
                            () => _showCompactTargets = !_showCompactTargets,
                          ),
                          child: Ink(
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
                  if (isCompact) ...[
                    if (ctrl.canCancelApiGeneration) ...[
                      IconButton.filledTonal(
                        key: const ValueKey('api_cancel_button'),
                        tooltip: 'Gemini API 生成を中止',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints.tightFor(
                          width: 34,
                          height: 34,
                        ),
                        padding: EdgeInsets.zero,
                        style: IconButton.styleFrom(
                          backgroundColor: theme.colorScheme.errorContainer,
                          foregroundColor: theme.colorScheme.onErrorContainer,
                        ),
                        onPressed: ctrl.cancelApiGeneration,
                        icon: const Icon(Icons.stop, size: 18),
                      ),
                      const SizedBox(width: 4),
                    ],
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
                    ),
                  ] else ...[
                    if (ctrl.canCancelApiGeneration) ...[
                      FilledButton.tonalIcon(
                        key: const ValueKey('api_cancel_button'),
                        onPressed: ctrl.cancelApiGeneration,
                        style: FilledButton.styleFrom(
                          backgroundColor: theme.colorScheme.errorContainer,
                          foregroundColor: theme.colorScheme.onErrorContainer,
                        ),
                        icon: const Icon(Icons.stop, size: 16),
                        label: const Text('中止'),
                      ),
                      const SizedBox(width: 6),
                    ],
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
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Icon(isApi ? Icons.auto_awesome : Icons.send),
                        label: Text(isApi ? '並列生成' : '一斉送信'),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _formatPendingCostLabel(
    ({int paneCount, double totalUsd, bool hasUnknownCustomModel}) estimate,
  ) {
    if (estimate.paneCount == 0) {
      return '概算コスト: 送信対象 0 枚 (${formatUsdCost(0)})';
    }
    final safeTotal = estimate.totalUsd.isFinite && estimate.totalUsd >= 0
        ? estimate.totalUsd
        : 0.0;
    final totalStr = formatUsdCost(safeTotal);
    if (estimate.hasUnknownCustomModel) {
      if (safeTotal <= 0) {
        return '概算コスト: カスタムモデルのため不明 (${estimate.paneCount}枚)';
      }
      return '概算コスト: ${estimate.paneCount}枚 ≒ 約 $totalStr + カスタム分';
    }
    final avgUnit = safeTotal / estimate.paneCount;
    return '概算コスト: ${estimate.paneCount}枚 × 約 ${formatUsdCost(avgUnit, minDecimals: 3)} ≒ $totalStr';
  }
}
