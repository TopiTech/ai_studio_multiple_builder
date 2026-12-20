import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../services/library_repository.dart';
import '../widgets/api_pane_grid.dart';
import '../widgets/generation_settings_bar.dart';
import '../widgets/image_export_actions.dart';
import '../widgets/master_prompt_bar.dart';
import '../widgets/pane_override_dialog.dart';
import '../widgets/synchronized_compare_view.dart';
import '../widgets/ui_helpers.dart';
import '../widgets/webview_pane_widget.dart';

class WorkspaceScreen extends StatefulWidget {
  const WorkspaceScreen({
    super.key,
    required this.controller,
    required this.onOpenSettings,
    this.isActive = true,
    this.isFocusMode = false,
    this.onToggleFocusMode,
    this.onRegisterExitFocusMode,
    this.pickDirectoryOverride,
    this.safWriterOverride,
  });

  /// Below this width the workspace switches to its compact tabbed layout and
  /// focus mode is available.
  static const double compactWidthBreakpoint = 760;

  /// At and above this screen width the home shell shows the navigation rail
  /// instead of the compact bottom navigation bar.
  static const double desktopRailBreakpoint = 820;

  final WorkspaceController controller;
  final VoidCallback onOpenSettings;
  final bool isActive;
  final bool isFocusMode;
  final VoidCallback? onToggleFocusMode;
  final ValueChanged<VoidCallback?>? onRegisterExitFocusMode;
  final PickDirectoryCallback? pickDirectoryOverride;
  final SafFileWriter? safWriterOverride;

  @override
  State<WorkspaceScreen> createState() => _WorkspaceScreenState();
}

class _WorkspaceScreenState extends State<WorkspaceScreen> {
  final TextEditingController _promptController = TextEditingController();
  final List<GlobalKey> _webviewKeys = List.generate(4, (_) => GlobalKey());
  bool _localFocusMode = false;
  bool _pendingLocalFocusResetScheduled = false;
  bool _hasMountedWebview = false;
  bool _isExporting = false;
  late int _lastPromptRestoreSeq;

  @override
  void initState() {
    super.initState();
    _lastPromptRestoreSeq = widget.controller.promptRestoreSeq;
    if (_lastPromptRestoreSeq > 0 &&
        widget.controller.lastRestoredPrompt.isNotEmpty) {
      _promptController.text = widget.controller.lastRestoredPrompt;
    }
    widget.onRegisterExitFocusMode?.call(_exitFocusMode);
    widget.controller.addListener(_handlePromptRestoreSync);
  }

  @override
  void didUpdateWidget(covariant WorkspaceScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(
      oldWidget.onRegisterExitFocusMode,
      widget.onRegisterExitFocusMode,
    )) {
      oldWidget.onRegisterExitFocusMode?.call(null);
      widget.onRegisterExitFocusMode?.call(_exitFocusMode);
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_handlePromptRestoreSync);
      _isExporting = false;
      _hasMountedWebview = false;
      _lastPromptRestoreSeq = widget.controller.promptRestoreSeq;
      if (_lastPromptRestoreSeq > 0) {
        final restored = widget.controller.lastRestoredPrompt;
        _promptController.value = TextEditingValue(
          text: restored,
          selection: TextSelection.collapsed(offset: restored.length),
        );
      } else {
        _promptController.clear();
      }
      widget.controller.addListener(_handlePromptRestoreSync);
    }
  }

  void _handlePromptRestoreSync() {
    if (!mounted) return;
    final nextSeq = widget.controller.promptRestoreSeq;
    if (nextSeq != _lastPromptRestoreSeq) {
      _lastPromptRestoreSeq = nextSeq;
      final restored = widget.controller.lastRestoredPrompt;
      _promptController.value = TextEditingValue(
        text: restored,
        selection: TextSelection.collapsed(offset: restored.length),
      );
    }
  }

  bool get _effectiveFocusMode =>
      widget.onToggleFocusMode != null ? widget.isFocusMode : _localFocusMode;

  void _toggleFocusMode() {
    if (widget.onToggleFocusMode != null) {
      widget.onToggleFocusMode!();
    } else {
      setState(() => _localFocusMode = !_localFocusMode);
    }
  }

  void _exitFocusMode() {
    if (!mounted || !_effectiveFocusMode) return;
    _toggleFocusMode();
  }

  bool _isTextOrWebViewFocused() {
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null) return false;
    if (primary.debugLabel == 'master_prompt_input') return true;
    final focusContext = primary.context;
    if (focusContext == null) return false;
    final focusedWidget = focusContext.widget;
    if (focusedWidget is EditableText ||
        focusedWidget is InAppWebView ||
        focusedWidget is AndroidView ||
        focusedWidget is PlatformViewLink ||
        focusedWidget is UiKitView) {
      return true;
    }
    var blocked = false;
    focusContext.visitAncestorElements((element) {
      final w = element.widget;
      if (w is EditableText ||
          w is InAppWebView ||
          w is AndroidView ||
          w is PlatformViewLink ||
          w is UiKitView) {
        blocked = true;
        return false;
      }
      return true;
    });
    return blocked;
  }

  void _showFullNoticeDialog(String notice) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('通知詳細'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520, maxHeight: 360),
          child: SingleChildScrollView(child: SelectableText(notice)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('閉じる'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    widget.onRegisterExitFocusMode?.call(null);
    widget.controller.removeListener(_handlePromptRestoreSync);
    _promptController.dispose();
    super.dispose();
  }

  bool _isOpeningCompare = false;

  void _openSessionCompare(String sessionId) {
    if (_isOpeningCompare) return;
    _isOpeningCompare = true;
    safeUnawaited(
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute<void>(
              builder: (_) => SynchronizedCompareView(
                sessionId: sessionId,
                controller: widget.controller,
                pickDirectoryOverride: widget.pickDirectoryOverride,
                safWriterOverride: widget.safWriterOverride,
              ),
            ),
          )
          .whenComplete(() {
            _isOpeningCompare = false;
          }),
    );
  }

  void _openLatestSessionCompare() {
    final latest = widget.controller.latestSession;
    if (latest == null) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('まだ保存された画像セッションがありません。')));
      return;
    }
    _openSessionCompare(latest.id);
  }

  Widget? _buildLatestDownloadMenu(
    WorkspaceController ctrl, {
    required bool compact,
  }) {
    if (ctrl.mode != WorkspaceMode.api && !ctrl.isWebViewImageMode) {
      return null;
    }
    final latest = ctrl.latestSession;
    if (latest == null || latest.images.isEmpty) {
      return null;
    }
    return PopupMenuButton<String>(
      key: const ValueKey('workspace_latest_download_menu'),
      enabled: !_isExporting,
      tooltip: '最新画像をダウンロード',
      onSelected: (value) async {
        if (!mounted || !identical(widget.controller, ctrl)) return;
        final targetController = ctrl;
        final currentSession =
            targetController.findSessionById(latest.id) ??
            targetController.latestSession;
        if (currentSession == null || currentSession.images.isEmpty) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('対象のセッションが見つからないか、削除されました。')),
          );
          return;
        }
        if (value == 'compare') {
          _openSessionCompare(currentSession.id);
          return;
        }
        if (_isExporting) return;
        setState(() => _isExporting = true);
        try {
          if (value == 'single') {
            final latestImage = currentSession.latestImageByCreatedAt;
            if (latestImage != null) {
              await saveSingleGeneratedImage(
                context,
                targetController,
                latestImage,
              );
            }
          } else if (value == 'picked') {
            await exportSessionWithPicker(
              context,
              targetController,
              currentSession,
              pickedOnly: true,
              pickDirectoryOverride: widget.pickDirectoryOverride,
              safWriterOverride: widget.safWriterOverride,
            );
          } else if (value == 'all') {
            await exportSessionWithPicker(
              context,
              targetController,
              currentSession,
              pickedOnly: false,
              pickDirectoryOverride: widget.pickDirectoryOverride,
              safWriterOverride: widget.safWriterOverride,
            );
          }
        } finally {
          if (mounted) {
            if (identical(widget.controller, targetController)) {
              setState(() => _isExporting = false);
            }
          } else {
            _isExporting = false;
          }
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'single',
          child: Text(
            latest.images.length == 1
                ? '最新の画像を保存 (1枚)'
                : '最新の1枚をダウンロード',
          ),
        ),
        if (latest.pickedCount > 0)
          PopupMenuItem(
            value: 'picked',
            child: Text('最新バッチの採用画像を書き出し (${latest.pickedCount}枚)'),
          ),
        PopupMenuItem(
          value: 'all',
          child: Text(
            latest.images.length == 1
                ? 'フォルダへ書き出し (メタデータ付)'
                : '最新バッチの全画像を書き出し (${latest.images.length}枚)',
          ),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: 'compare',
          child: Text('精査ビューを開く'),
        ),
      ],
      child: compact
          ? SizedBox(
              width: 32,
              height: 32,
              child: _isExporting
                  ? const Center(
                      child: SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : const Icon(Icons.download_outlined, size: 19),
            )
          : Focus(
              canRequestFocus: false,
              descendantsAreFocusable: false,
              child: IgnorePointer(
                child: OutlinedButton.icon(
                  onPressed: _isExporting ? null : () {},
                  icon: _isExporting
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.download_outlined, size: 15),
                  label: Text('保存 (${latest.images.length})'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final theme = Theme.of(context);
    final isCompactWidth =
        MediaQuery.sizeOf(context).width <
        WorkspaceScreen.compactWidthBreakpoint;
    if (!isCompactWidth &&
        widget.onToggleFocusMode == null &&
        _localFocusMode &&
        !_pendingLocalFocusResetScheduled) {
      _pendingLocalFocusResetScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _pendingLocalFocusResetScheduled = false;
        if (mounted && _localFocusMode) {
          setState(() => _localFocusMode = false);
        }
      });
    }
    final isFocusMode = isCompactWidth && _effectiveFocusMode;

    return Focus(
      canRequestFocus: false,
      onKeyEvent: (node, event) {
        if (widget.isActive &&
            event is KeyDownEvent &&
            HardwareKeyboard.instance.isControlPressed &&
            !HardwareKeyboard.instance.isAltPressed &&
            !HardwareKeyboard.instance.isShiftPressed &&
            !HardwareKeyboard.instance.isMetaPressed &&
            event.logicalKey == LogicalKeyboardKey.keyV &&
            !ctrl.isAnyBatchOrBroadcastRunning &&
            (ModalRoute.of(context)?.isCurrent ?? true) &&
            !_isTextOrWebViewFocused()) {
          safeUnawaited(
            runGuardedUiAction(
              context,
              () => ctrl.pasteReferenceImagesFromClipboard(),
              errorPrefix: 'クリップボード貼り付けに失敗しました',
            ),
          );
        }
        return KeyEventResult.ignored;
      },
      child: ListenableBuilder(
        listenable: ctrl,
        builder: (context, _) {
          if (ctrl.mode == WorkspaceMode.webview && !_hasMountedWebview) {
            _hasMountedWebview = true;
          }
          final usesCompactTabbedBar =
              isCompactWidth &&
              (ctrl.isHeadlessActive || !ctrl.forceGridOnCompact);
          final globalNotice = ctrl.lastGlobalNotice;
          final activeStackIndex = ctrl.mode == WorkspaceMode.api ? 1 : 0;
          return Column(
            children: [
              if (!isFocusMode)
                isCompactWidth
                    ? _buildCompactHeader(ctrl)
                    : _buildWideHeader(ctrl),
              if (isFocusMode &&
                  (ctrl.mode == WorkspaceMode.api || !usesCompactTabbedBar))
                _buildFocusExitStrip(ctrl),
              if (globalNotice != null && globalNotice.isNotEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  color: theme.colorScheme.secondaryContainer,
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline,
                        size: 15,
                        color: theme.colorScheme.onSecondaryContainer,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: InkWell(
                          onTap: () => _showFullNoticeDialog(globalNotice),
                          child: Text(
                            globalNotice,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '閉じる',
                        iconSize: 16,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        icon: Icon(
                          Icons.close,
                          color: theme.colorScheme.onSecondaryContainer,
                        ),
                        onPressed: ctrl.clearGlobalNotice,
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: IndexedStack(
                  index: activeStackIndex,
                  children: [
                    ExcludeFocus(
                      excluding: activeStackIndex != 0,
                      child: _hasMountedWebview
                          ? _buildWebviewArea(
                              isCompactWidth,
                              isFocusMode: isFocusMode,
                            )
                          : const SizedBox.shrink(),
                    ),
                    ExcludeFocus(
                      excluding: activeStackIndex != 1,
                      child: Column(
                        children: [
                          Expanded(
                            child: ApiPaneGrid(
                              controller: ctrl,
                              promptController: _promptController,
                              onInspectSession: _openSessionCompare,
                            ),
                          ),
                          if (!isFocusMode) _buildApiContinuousBatchBar(ctrl),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              if (!isFocusMode) ...[
                GenerationSettingsBar(controller: ctrl),
                MasterPromptBar(
                  controller: ctrl,
                  promptController: _promptController,
                  onOpenSettings: widget.onOpenSettings,
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  ButtonStyle _compactSegmentStyle({double horizontalPadding = 10}) {
    return SegmentedButton.styleFrom(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: Size.zero,
      padding: EdgeInsets.symmetric(horizontal: horizontalPadding, vertical: 0),
    );
  }

  Widget _buildFocusExitStrip(WorkspaceController ctrl) {
    final theme = Theme.of(context);
    return Container(
      constraints: const BoxConstraints(minHeight: 34),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(
          bottom: BorderSide(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.fullscreen, size: 15, color: theme.colorScheme.primary),
          const SizedBox(width: 6),
          Text(
            '集中表示中',
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          TextButton.icon(
            onPressed: _toggleFocusMode,
            icon: const Icon(Icons.fullscreen_exit, size: 16),
            label: const Text('戻る'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCompactHeader(WorkspaceController ctrl) {
    final theme = Theme.of(context);
    final tightStyle = _compactSegmentStyle(horizontalPadding: 8);
    final showFocusControl =
        MediaQuery.sizeOf(context).width <
        WorkspaceScreen.compactWidthBreakpoint;
    final isLayoutBusy =
        ctrl.isAnyBatchOrBroadcastRunning || ctrl.hasActiveApiGeneration;

    final modeSelector = SegmentedButton<WorkspaceMode>(
      showSelectedIcon: false,
      style: tightStyle,
      segments: const [
        ButtonSegment(
          value: WorkspaceMode.webview,
          icon: Icon(Icons.web, size: 14),
          label: Text('Web', style: TextStyle(fontSize: 12)),
        ),
        ButtonSegment(
          value: WorkspaceMode.api,
          icon: Icon(Icons.bolt, size: 14),
          label: Text('API', style: TextStyle(fontSize: 12)),
        ),
      ],
      selected: {ctrl.mode},
      onSelectionChanged: isLayoutBusy
          ? null
          : (set) => ctrl.setMode(set.first),
    );

    final contentSelector = SegmentedButton<WebViewContentMode>(
      showSelectedIcon: false,
      style: tightStyle,
      segments: const [
        ButtonSegment(
          value: WebViewContentMode.text,
          icon: Icon(Icons.chat_outlined, size: 14),
          label: Text('テキスト', style: TextStyle(fontSize: 12)),
        ),
        ButtonSegment(
          value: WebViewContentMode.image,
          icon: Icon(Icons.image_outlined, size: 14),
          label: Text('画像', style: TextStyle(fontSize: 12)),
        ),
      ],
      selected: {ctrl.webViewContentMode},
      onSelectionChanged: isLayoutBusy
          ? null
          : (set) => runGuardedUiAction(
              context,
              () => ctrl.setWebViewContentMode(set.first),
              errorPrefix: 'WebView モードの切替に失敗しました',
            ),
    );

    final apiLayoutButton = PopupMenuButton<PaneLayout>(
      tooltip: '画面数を選択',
      enabled: !isLayoutBusy,
      initialValue: ctrl.layout,
      onSelected: ctrl.setLayout,
      itemBuilder: (context) => [
        for (final layout in PaneLayout.values)
          PopupMenuItem(
            value: layout,
            child: Row(
              children: [
                if (ctrl.layout == layout)
                  Icon(Icons.check, size: 16, color: theme.colorScheme.primary)
                else
                  const SizedBox(width: 16),
                const SizedBox(width: 8),
                Text(layout.label),
              ],
            ),
          ),
      ],
      child: Opacity(
        opacity: isLayoutBusy ? 0.45 : 1.0,
        child: Container(
          constraints: const BoxConstraints(minHeight: 32),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: theme.colorScheme.outlineVariant),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.grid_view,
                size: 14,
                color: isLayoutBusy
                    ? theme.disabledColor
                    : theme.colorScheme.primary,
              ),
              const SizedBox(width: 4),
              Text(ctrl.layout.label, style: theme.textTheme.labelMedium),
              const Icon(Icons.arrow_drop_down, size: 16),
            ],
          ),
        ),
      ),
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(
          bottom: BorderSide(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          children: [
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    modeSelector,
                    const SizedBox(width: 6),
                    if (ctrl.mode == WorkspaceMode.webview)
                      contentSelector
                    else
                      apiLayoutButton,
                  ],
                ),
              ),
            ),
            const SizedBox(width: 4),
            if (_buildLatestDownloadMenu(ctrl, compact: true)
                case final downloadMenu?)
              downloadMenu,
            if (ctrl.isAdvancedMode &&
                (ctrl.mode == WorkspaceMode.api || ctrl.isWebViewImageMode))
              IconButton(
                tooltip: '最新バッチを精査',
                iconSize: 19,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.compare),
                onPressed: _openLatestSessionCompare,
              ),
            IconButton(
              tooltip: '表示・アカウント設定',
              iconSize: 19,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.tune),
              onPressed: () => _showCompactControlsSheet(ctrl),
            ),
            if (showFocusControl)
              IconButton(
                tooltip: '集中表示（全画面拡大）',
                iconSize: 20,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.fullscreen),
                onPressed: _toggleFocusMode,
              ),
          ],
        ),
      ),
    );
  }

  void _showCompactControlsSheet(WorkspaceController ctrl) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        return ListenableBuilder(
          listenable: ctrl,
          builder: (context, _) {
            final theme = Theme.of(context);
            final isWebView = ctrl.mode == WorkspaceMode.webview;
            final accountMode = ctrl.settings.webViewAccountMode;
            final isMultiAccount = accountMode.isMultiAccount;
            final accountCount = accountMode.maxAccountCount;
            final isBusy = ctrl.isAnyBatchOrBroadcastRunning;
            final isLayoutBusy = isBusy || ctrl.hasActiveApiGeneration;

            void popSheetSafely() {
              if (sheetContext.mounted &&
                  (ModalRoute.of(sheetContext)?.isCurrent ?? false)) {
                Navigator.of(sheetContext).pop();
              }
            }

            void runSheetAction(
              Future<void> Function() action, {
              required String errorPrefix,
              bool closeSheet = true,
            }) {
              if (closeSheet) popSheetSafely();
              runGuardedUiAction(
                this.context,
                action,
                errorPrefix: errorPrefix,
              );
            }

            final acct0Label = ctrl.settings.accountLabel(0);
            final acct1Label = ctrl.settings.accountLabel(1);
            final focusedPaneIdx = ctrl.focusedPaneIndex.clamp(
              0,
              ctrl.activePaneCount - 1,
            );

            return SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'ワークスペース設定',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text('画面数', style: theme.textTheme.labelMedium),
                    const SizedBox(height: 6),
                    SegmentedButton<PaneLayout>(
                      showSelectedIcon: false,
                      segments: PaneLayout.values
                          .map(
                            (layout) => ButtonSegment(
                              value: layout,
                              label: Text(layout.label),
                            ),
                          )
                          .toList(),
                      selected: {ctrl.layout},
                      onSelectionChanged: isLayoutBusy
                          ? null
                          : (set) {
                              if (ctrl.isHeadlessActive) {
                                runSheetAction(
                                  () async {
                                    await ctrl.setHeadlessMode(false);
                                    if (!ctrl.isHeadlessActive) {
                                      ctrl.setLayout(set.first);
                                    }
                                  },
                                  errorPrefix: 'レイアウト変更に失敗しました',
                                  closeSheet: false,
                                );
                              } else {
                                ctrl.setLayout(set.first);
                              }
                            },
                    ),
                    if (isWebView &&
                        !ctrl.isHeadlessActive &&
                        ctrl.activePaneCount > 1) ...[
                      const SizedBox(height: 14),
                      Text('表示形式', style: theme.textTheme.labelMedium),
                      const SizedBox(height: 6),
                      SegmentedButton<bool>(
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(
                            value: false,
                            icon: Icon(Icons.tab_outlined, size: 16),
                            label: Text('タブ表示 (推奨)'),
                          ),
                          ButtonSegment(
                            value: true,
                            icon: Icon(Icons.grid_view, size: 16),
                            label: Text('グリッド表示'),
                          ),
                        ],
                        selected: {ctrl.forceGridOnCompact},
                        onSelectionChanged: isBusy
                            ? null
                            : (set) {
                                if (set.first != ctrl.forceGridOnCompact) {
                                  ctrl.toggleForceGridOnCompact();
                                }
                              },
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'タブ表示は1画面を大きく表示しながら、全画面へバックグラウンド同時送信します。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                    if (isWebView) ...[
                      const SizedBox(height: 14),
                      const Divider(height: 1),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        enabled: !isBusy,
                        leading: const Icon(Icons.open_in_browser),
                        title: Text(
                          ctrl.isWebViewImageMode
                              ? '全画面を画像生成の初期画面へ移動'
                              : '全画面をテキストの初期画面へ移動',
                        ),
                        onTap: isBusy
                            ? null
                            : () => runSheetAction(
                                ctrl.openAllPanesToAiStudio,
                                errorPrefix: '画面の更新に失敗しました',
                              ),
                      ),
                      if (ctrl.isAdvancedMode && ctrl.isWebViewImageMode) ...[
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          enabled: !isBusy,
                          leading: const Icon(Icons.tune),
                          title: Text('画面${focusedPaneIdx + 1} の個別設定'),
                          onTap: isBusy
                              ? null
                              : () {
                                  popSheetSafely();
                                  if (!mounted) return;
                                  safeUnawaited(
                                    showPaneOverrideDialog(
                                      this.context,
                                      controller: ctrl,
                                      paneIndex: focusedPaneIdx,
                                    ),
                                  );
                                },
                        ),
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.compare),
                          title: const Text('最新バッチを精査'),
                          onTap: () {
                            popSheetSafely();
                            if (!mounted) return;
                            _openLatestSessionCompare();
                          },
                        ),
                      ],
                      const Divider(height: 1),
                      const SizedBox(height: 12),
                      Text('アカウント管理', style: theme.textTheme.labelMedium),
                      if (ctrl.isAdvancedMode) ...[
                        const SizedBox(height: 8),
                        SegmentedButton<WebViewAccountMode>(
                          showSelectedIcon: false,
                          segments: [
                            for (final mode in WebViewAccountMode.values)
                              ButtonSegment(
                                value: mode,
                                icon: Icon(
                                  mode.isMultiAccount
                                      ? Icons.people_outline
                                      : Icons.person_outline,
                                  size: 16,
                                ),
                                label: Text(
                                  mode == WebViewAccountMode.multi
                                      ? '最大4'
                                      : mode.label,
                                ),
                                enabled:
                                    !mode.isMultiAccount ||
                                    ctrl.supportsMultiAccount,
                              ),
                          ],
                          selected: {ctrl.settings.webViewAccountMode},
                          onSelectionChanged: isBusy
                              ? null
                              : (set) => runSheetAction(
                                  () => ctrl.setWebViewAccountMode(set.first),
                                  errorPrefix: 'アカウントモードの切替に失敗しました',
                                  closeSheet: false,
                                ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      for (var acct = 0; acct < accountCount; acct++) ...[
                        if (acct > 0) const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            OutlinedButton(
                              onPressed: isBusy
                                  ? null
                                  : () => runSheetAction(
                                      () => ctrl.openAccountLogin(acct),
                                      errorPrefix: 'アカウント操作に失敗しました',
                                    ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.login, size: 16),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      '${ctrl.settings.accountLabel(acct)} ログイン',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            OutlinedButton(
                              onPressed: isBusy
                                  ? null
                                  : () => runSheetAction(
                                      () => ctrl.reloadAccountPanes(acct),
                                      errorPrefix: 'アカウント操作に失敗しました',
                                    ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.refresh, size: 16),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      '${ctrl.settings.accountLabel(acct)} 更新',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            OutlinedButton(
                              onPressed: isBusy
                                  ? null
                                  : () => runSheetAction(
                                      () => ctrl.logoutAccount(acct),
                                      errorPrefix: 'アカウント操作に失敗しました',
                                    ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.logout, size: 16),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      '${ctrl.settings.accountLabel(acct)} ログアウト',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                      if (isMultiAccount) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            if (accountMode == WebViewAccountMode.multi)
                              OutlinedButton(
                                onPressed: isBusy
                                    ? null
                                    : () => runSheetAction(
                                        () => ctrl.setPaneAccountAssignments(
                                          AppSettings
                                              .defaultMultiAccountPaneAssignments,
                                        ),
                                        errorPrefix: 'アカウント配置の変更に失敗しました',
                                      ),
                                child: const Text('4アカウント分割 (1・2・3・4)'),
                              ),
                            OutlinedButton(
                              onPressed: isBusy
                                  ? null
                                  : () => runSheetAction(
                                      () => ctrl.setPaneAccountAssignments(
                                        const [0, 1, 0, 1],
                                      ),
                                      errorPrefix: 'アカウント配置の変更に失敗しました',
                                    ),
                              child: Text(
                                '左右分割 (1・3=$acct0Label / 2・4=$acct1Label)',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            OutlinedButton(
                              onPressed: isBusy
                                  ? null
                                  : () => runSheetAction(
                                      () => ctrl.setPaneAccountAssignments(
                                        const [0, 0, 1, 1],
                                      ),
                                      errorPrefix: 'アカウント配置の変更に失敗しました',
                                    ),
                              child: Text(
                                '上下分割 (1・2=$acct0Label / 3・4=$acct1Label)',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildWideHeader(WorkspaceController ctrl) {
    final theme = Theme.of(context);
    final style = _compactSegmentStyle();
    final isLayoutBusy =
        ctrl.isAnyBatchOrBroadcastRunning || ctrl.hasActiveApiGeneration;

    final modeSelector = SegmentedButton<WorkspaceMode>(
      showSelectedIcon: false,
      style: style,
      segments: const [
        ButtonSegment(
          value: WorkspaceMode.webview,
          icon: Icon(Icons.web, size: 15),
          label: Text('WebView'),
        ),
        ButtonSegment(
          value: WorkspaceMode.api,
          icon: Icon(Icons.bolt, size: 15),
          label: Text('有料 API'),
        ),
      ],
      selected: {ctrl.mode},
      onSelectionChanged: isLayoutBusy
          ? null
          : (set) => ctrl.setMode(set.first),
    );

    final contentSelector = SegmentedButton<WebViewContentMode>(
      showSelectedIcon: false,
      style: style,
      segments: const [
        ButtonSegment(
          value: WebViewContentMode.text,
          icon: Icon(Icons.chat_outlined, size: 15),
          label: Text('テキスト'),
        ),
        ButtonSegment(
          value: WebViewContentMode.image,
          icon: Icon(Icons.image_outlined, size: 15),
          label: Text('画像生成'),
        ),
      ],
      selected: {ctrl.webViewContentMode},
      onSelectionChanged: isLayoutBusy
          ? null
          : (set) => runGuardedUiAction(
              context,
              () => ctrl.setWebViewContentMode(set.first),
              errorPrefix: 'WebView モードの切替に失敗しました',
            ),
    );

    final layoutSelector = SegmentedButton<PaneLayout>(
      showSelectedIcon: false,
      style: style,
      segments: PaneLayout.values
          .map(
            (layout) => ButtonSegment(value: layout, label: Text(layout.label)),
          )
          .toList(),
      selected: {ctrl.layout},
      onSelectionChanged: isLayoutBusy
          ? null
          : (set) => ctrl.setLayout(set.first),
    );

    final headlessChip = Tooltip(
      message: ctrl.headlessMode
          ? 'ヘッドレス解除: レイアウト選択に戻す'
          : 'ヘッドレス: 画面には1ページのみ表示し、4画面へ同時送信',
      child: FilterChip(
        avatar: Icon(
          ctrl.headlessMode ? Icons.layers : Icons.layers_outlined,
          size: 15,
        ),
        label: const Text('ヘッドレス'),
        selected: ctrl.headlessMode,
        onSelected: isLayoutBusy
            ? null
            : (value) => runGuardedUiAction(
                context,
                () => ctrl.setHeadlessMode(value),
                errorPrefix: 'ヘッドレスモードの切替に失敗しました',
              ),
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );

    final isAdvanced = ctrl.isAdvancedMode;
    final accountModeSelector = isAdvanced && ctrl.mode == WorkspaceMode.webview
        ? SegmentedButton<WebViewAccountMode>(
            showSelectedIcon: false,
            style: style,
            segments: [
              for (final mode in WebViewAccountMode.values)
                ButtonSegment(
                  value: mode,
                  icon: Icon(
                    mode.isMultiAccount
                        ? Icons.people_outline
                        : Icons.person_outline,
                    size: 15,
                  ),
                  label: Text(
                    mode == WebViewAccountMode.multi ? '4アカウント' : mode.label,
                  ),
                  enabled: !mode.isMultiAccount || ctrl.supportsMultiAccount,
                ),
            ],
            selected: {ctrl.settings.webViewAccountMode},
            onSelectionChanged: isLayoutBusy
                ? null
                : (set) => runGuardedUiAction(
                    context,
                    () => ctrl.setWebViewAccountMode(set.first),
                    errorPrefix: 'アカウントモードの切替に失敗しました',
                  ),
          )
        : null;

    final compareButton =
        isAdvanced &&
            (ctrl.mode == WorkspaceMode.api || ctrl.isWebViewImageMode)
        ? FilledButton.tonalIcon(
            onPressed: _openLatestSessionCompare,
            icon: const Icon(Icons.compare, size: 15),
            label: const Text('最新バッチを精査'),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          )
        : null;

    final accountMenu = ctrl.mode == WorkspaceMode.webview
        ? _buildAccountMenu(ctrl, includePaneReset: !isAdvanced)
        : null;
    final latestDownloadMenu = _buildLatestDownloadMenu(ctrl, compact: false);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(
          bottom: BorderSide(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            modeSelector,
            if (ctrl.mode == WorkspaceMode.webview) contentSelector,
            if (ctrl.mode == WorkspaceMode.api || !ctrl.headlessMode)
              layoutSelector,
            if (ctrl.mode == WorkspaceMode.webview) headlessChip,
            if (accountModeSelector != null) accountModeSelector,
            if (accountMenu != null) accountMenu,
            if (latestDownloadMenu != null) latestDownloadMenu,
            if (compareButton != null) compareButton,
          ],
        ),
      ),
    );
  }

  Widget _buildAccountMenu(
    WorkspaceController ctrl, {
    required bool includePaneReset,
  }) {
    final accountMode = ctrl.settings.webViewAccountMode;
    final isMultiAccount = accountMode.isMultiAccount;
    final accountCount = accountMode.maxAccountCount;
    final isAccountMenuBusy =
        ctrl.isAnyBatchOrBroadcastRunning || ctrl.hasActiveApiGeneration;

    return PopupMenuButton<String>(
      enabled: !isAccountMenuBusy,
      tooltip: includePaneReset ? 'アカウント・画面操作' : 'アカウントログイン・ログアウト管理',
      onSelected: (value) {
        final Future<void> Function() action;
        if (value == 'reset_all') {
          action = ctrl.openAllPanesToAiStudio;
        } else if (value == 'split_lr') {
          action = () => ctrl.setPaneAccountAssignments(const [0, 1, 0, 1]);
        } else if (value == 'split_tb') {
          action = () => ctrl.setPaneAccountAssignments(const [0, 0, 1, 1]);
        } else if (value == 'split_quad') {
          action = () => ctrl.setPaneAccountAssignments(
            AppSettings.defaultMultiAccountPaneAssignments,
          );
        } else if (value.startsWith('login_')) {
          final acct = int.tryParse(value.substring(6));
          if (acct == null) return;
          action = () => ctrl.openAccountLogin(acct);
        } else if (value.startsWith('reload_')) {
          final acct = int.tryParse(value.substring(7));
          if (acct == null) return;
          action = () => ctrl.reloadAccountPanes(acct);
        } else if (value.startsWith('logout_')) {
          final acct = int.tryParse(value.substring(7));
          if (acct == null) return;
          action = () => ctrl.logoutAccount(acct);
        } else {
          return;
        }
        runGuardedUiAction(context, action, errorPrefix: 'アカウント操作に失敗しました');
      },
      itemBuilder: (context) => [
        if (includePaneReset) ...[
          PopupMenuItem(
            value: 'reset_all',
            child: Text(
              ctrl.isWebViewImageMode ? '全画面を画像生成の初期画面へ移動' : '全画面をテキストの初期画面へ移動',
            ),
          ),
          const PopupMenuDivider(),
        ],
        for (var acct = 0; acct < accountCount; acct++) ...[
          if (acct > 0) const PopupMenuDivider(),
          PopupMenuItem(
            value: 'login_$acct',
            child: Text('${ctrl.settings.accountLabel(acct)}: ログイン / アカウント切替'),
          ),
          PopupMenuItem(
            value: 'reload_$acct',
            child: Text('${ctrl.settings.accountLabel(acct)}: AI Studio へ更新'),
          ),
          PopupMenuItem(
            value: 'logout_$acct',
            child: Text(
              '${ctrl.settings.accountLabel(acct)}: ログアウト (Cookie削除)',
            ),
          ),
        ],
        if (isMultiAccount) ...[
          const PopupMenuDivider(),
          if (accountMode == WebViewAccountMode.multi)
            const PopupMenuItem(
              value: 'split_quad',
              child: Text('配置: 4アカウント分割 (1・2・3・4)'),
            ),
          PopupMenuItem(
            value: 'split_lr',
            child: Text(
              '配置: 左右分割 (1・3=${ctrl.settings.accountLabel(0)} / 2・4=${ctrl.settings.accountLabel(1)})',
            ),
          ),
          PopupMenuItem(
            value: 'split_tb',
            child: Text(
              '配置: 上下分割 (1・2=${ctrl.settings.accountLabel(0)} / 3・4=${ctrl.settings.accountLabel(1)})',
            ),
          ),
        ],
      ],
      child: Focus(
        canRequestFocus: false,
        descendantsAreFocusable: false,
        child: IgnorePointer(
          child: OutlinedButton.icon(
            onPressed: isAccountMenuBusy ? null : () {},
            icon: Icon(
              isMultiAccount
                  ? Icons.people_outline
                  : Icons.manage_accounts_outlined,
              size: 15,
            ),
            label: Text(isMultiAccount ? 'アカウント ($accountCount)' : 'アカウント'),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWebviewArea(bool isCompactWidth, {required bool isFocusMode}) {
    final ctrl = widget.controller;

    // On compact screens (e.g. Android), Tab view already displays 1 pane at a
    // time while broadcasting to all mounted panes in the background. Unify
    // single-pane, tabbed multi-pane, and any persisted headless setting into
    // one sleek integrated bar + edge-to-edge WebView unless grid is forced.
    if (isCompactWidth && (ctrl.isHeadlessActive || !ctrl.forceGridOnCompact)) {
      return _buildCompactTabbedWebviewArea(
        paneCount: ctrl.activePaneCount,
        isFocusMode: isFocusMode,
      );
    }

    if (ctrl.isHeadlessActive) {
      return _buildHeadlessWebviewArea();
    }

    final count = ctrl.layout.count;
    final panes = List.generate(
      count,
      (i) => WebviewPaneWidget(
        key: _webviewKeys[i],
        paneIndex: i,
        controller: ctrl,
      ),
    );

    if (count == 1) {
      return Padding(padding: const EdgeInsets.all(8), child: panes.first);
    }

    if (count == 2) {
      return Padding(
        padding: const EdgeInsets.all(8),
        child: Row(
          children: [
            Expanded(child: panes[0]),
            const SizedBox(width: 8),
            Expanded(child: panes[1]),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.all(8),
      child: Column(
        children: [
          Expanded(
            child: Row(
              children: [
                Expanded(child: panes[0]),
                const SizedBox(width: 8),
                Expanded(child: panes[1]),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: Row(
              children: [
                Expanded(child: panes[2]),
                const SizedBox(width: 8),
                Expanded(child: panes[3]),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Unified mobile/compact WebView layout: merges pane switcher tabs and
  /// active-pane controls into a single 34dp strip and renders the WebView
  /// edge-to-edge without a duplicate internal header.
  Widget _buildCompactTabbedWebviewArea({
    required int paneCount,
    required bool isFocusMode,
  }) {
    final ctrl = widget.controller;
    final theme = Theme.of(context);
    final focusedIndex = ctrl.focusedPaneIndex.clamp(0, paneCount - 1);
    final focusedState = ctrl.paneStates[focusedIndex];
    final isMultiAccount = ctrl.settings.webViewAccountMode.isMultiAccount;
    final focusedAccountIndex = ctrl.accountIndexForPane(focusedIndex);
    final focusedAccountColors = accountAccentColors(
      theme.colorScheme,
      focusedAccountIndex,
    );
    final focusedAccountLabel = ctrl.settings.accountLabel(focusedAccountIndex);
    final showCapture = ctrl.isWebViewImageMode && ctrl.isAdvancedMode;
    final showOverride = ctrl.isWebViewImageMode && ctrl.isAdvancedMode;
    final hasFocusedOverride = ctrl.paneOverrideForPane(focusedIndex) != null;
    final isLoginPage = WorkspaceController.isGoogleLoginUrl(
      focusedState.currentUrl,
    );

    final panes = List.generate(
      paneCount,
      (i) => WebviewPaneWidget(
        key: _webviewKeys[i],
        paneIndex: i,
        controller: ctrl,
        showHeader: false,
        edgeToEdge: true,
      ),
    );
    final isBusy = ctrl.isAnyBatchOrBroadcastRunning;

    return Column(
      children: [
        Container(
          constraints: const BoxConstraints(minHeight: 34),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest.withValues(
              alpha: 0.75,
            ),
            border: Border(
              bottom: BorderSide(
                color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
              ),
            ),
          ),
          child: Row(
            children: [
              if (paneCount > 1)
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: List.generate(paneCount, (i) {
                        final selected = focusedIndex == i;
                        final state = ctrl.paneStates[i];
                        final isTarget = ctrl.targetPanes[i];
                        final accountIndex = ctrl.accountIndexForPane(i);
                        final accent = accountAccentColors(
                          theme.colorScheme,
                          accountIndex,
                        ).accent;

                        return Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Tooltip(
                            message: '画面${i + 1}を表示（長押しで送信対象を切替）',
                            child: Material(
                              color: selected
                                  ? accent.withValues(alpha: 0.16)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(14),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(14),
                                onTap: () => ctrl.setFocusedPaneIndex(i),
                                onLongPress: isBusy
                                    ? null
                                    : () => ctrl.toggleTargetPane(i),
                                child: Container(
                                  constraints: const BoxConstraints(
                                    minHeight: 26,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: selected
                                          ? accent.withValues(alpha: 0.75)
                                          : theme.colorScheme.outlineVariant
                                                .withValues(alpha: 0.65),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (state.isWebLoading)
                                        const SizedBox(
                                          width: 10,
                                          height: 10,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 1.5,
                                          ),
                                        )
                                      else
                                        Container(
                                          width: 7,
                                          height: 7,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: isTarget
                                                ? accent
                                                : theme.colorScheme.outline
                                                      .withValues(alpha: 0.45),
                                          ),
                                        ),
                                      const SizedBox(width: 5),
                                      Text(
                                        '${i + 1}',
                                        style: theme.textTheme.labelMedium
                                            ?.copyWith(
                                              fontWeight: selected
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                              color: selected
                                                  ? accent
                                                  : theme
                                                        .colorScheme
                                                        .onSurfaceVariant,
                                            ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      }),
                    ),
                  ),
                )
              else
                Expanded(
                  child: Row(
                    children: [
                      if (focusedState.isWebLoading)
                        const Padding(
                          padding: EdgeInsets.only(right: 6),
                          child: SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 1.8),
                          ),
                        ),
                      Expanded(
                        child: Text(
                          focusedState.lastStatusMessage ??
                              (isLoginPage ? 'ログイン待ち' : 'Google AI Studio'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall,
                        ),
                      ),
                    ],
                  ),
                ),
              if (isMultiAccount)
                Padding(
                  padding: const EdgeInsets.only(right: 2),
                  child: Semantics(
                    button: true,
                    enabled: !isBusy,
                    label: '$focusedAccountLabel アカウントを切替',
                    child: Tooltip(
                      message: '$focusedAccountLabel（タップでアカウントを切替）',
                      child: Opacity(
                        opacity: isBusy ? 0.5 : 1.0,
                        child: Material(
                          color: Colors.transparent,
                          borderRadius: BorderRadius.circular(6),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: isBusy
                                ? null
                                : () => runGuardedUiAction(
                                    context,
                                    () => ctrl.togglePaneAccount(focusedIndex),
                                    errorPrefix: 'アカウント切替に失敗しました',
                                  ),
                            child: Ink(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: focusedAccountColors.container,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 64),
                                child: Text(
                                  focusedAccountLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: focusedAccountColors.onContainer,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (paneCount > 1 &&
                  (focusedState.lastStatusMessage != null || isLoginPage))
                Tooltip(
                  message: focusedState.lastStatusMessage ?? 'ログイン待ち',
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: Icon(
                      isLoginPage
                          ? Icons.lock_outline
                          : Icons.check_circle_outline,
                      size: 14,
                      color: isLoginPage
                          ? theme.colorScheme.tertiary
                          : theme.colorScheme.primary,
                    ),
                  ),
                ),
              if (showOverride)
                IconButton(
                  tooltip: hasFocusedOverride
                      ? '個別設定（適用中）を変更'
                      : 'この画面だけモデル・解像度・思考強度を設定',
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  iconSize: 16,
                  icon: Icon(
                    Icons.tune,
                    color: hasFocusedOverride
                        ? theme.colorScheme.primary
                        : null,
                  ),
                  onPressed: isBusy
                      ? null
                      : () => safeUnawaited(
                          showPaneOverrideDialog(
                            context,
                            controller: ctrl,
                            paneIndex: focusedIndex,
                          ),
                        ),
                ),
              IconButton(
                tooltip: ctrl.isWebViewImageMode
                    ? '${ctrl.selectedImageModelPreset.shortLabel} (画像生成) へ'
                    : 'AI Studio テキスト新規チャットへ',
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                iconSize: 16,
                icon: const Icon(Icons.home_outlined),
                onPressed: isBusy
                    ? null
                    : () => runGuardedUiAction(
                        context,
                        () => ctrl.openUrlInPane(
                          focusedIndex,
                          ctrl.webView.targetUrlForPane(focusedIndex),
                        ),
                        errorPrefix: 'ページの移動に失敗しました',
                      ),
              ),
              if (showCapture)
                IconButton(
                  tooltip: 'この画面の画像をライブラリへ回収',
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  iconSize: 16,
                  icon: const Icon(Icons.download_for_offline_outlined),
                  onPressed: isBusy
                      ? null
                      : () => runGuardedUiAction(
                          context,
                          () => ctrl.manualCaptureFromPane(focusedIndex),
                          errorPrefix: '画像回収に失敗しました',
                        ),
                ),
              IconButton(
                tooltip: 'リロード',
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                iconSize: 16,
                icon: const Icon(Icons.refresh),
                onPressed: isBusy
                    ? null
                    : () => runGuardedUiAction(
                        context,
                        () => ctrl.reloadPane(focusedIndex),
                        errorPrefix: 'リロードに失敗しました',
                      ),
              ),
              if (isFocusMode)
                IconButton(
                  tooltip: '集中表示を終了',
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  iconSize: 17,
                  color: theme.colorScheme.primary,
                  icon: const Icon(Icons.fullscreen_exit),
                  onPressed: _toggleFocusMode,
                ),
            ],
          ),
        ),
        Expanded(
          child: IndexedStack(
            index: focusedIndex,
            children: [
              for (var i = 0; i < panes.length; i++)
                ExcludeFocus(excluding: i != focusedIndex, child: panes[i]),
            ],
          ),
        ),
        if (ctrl.isHeadlessActive && ctrl.isWebViewImageMode && !isFocusMode)
          _buildHeadlessAutoBatchBar(ctrl),
      ],
    );
  }

  /// Headless-only bar for continuously generating images with the same prompt
  /// and reference images until a target count is reached.
  Widget _buildHeadlessAutoBatchBar(WorkspaceController ctrl) {
    final theme = Theme.of(context);
    final running = ctrl.isHeadlessAutoBatchRunning;
    final target = ctrl.headlessAutoBatchTargetCount;
    final generated = ctrl.headlessAutoBatchGeneratedCount;
    final round = ctrl.headlessAutoBatchRound;
    final busyOther = ctrl.isAnyBatchOrBroadcastRunning;

    return Container(
      key: const ValueKey('headless_auto_batch_bar'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: running
            ? theme.colorScheme.primaryContainer.withValues(alpha: 0.45)
            : theme.colorScheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            Icon(Icons.repeat, size: 16, color: theme.colorScheme.primary),
            const SizedBox(width: 6),
            Text(
              'ヘッドレス連続生成',
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: theme.colorScheme.onSurface,
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: '目標枚数を1減らす',
              icon: const Icon(Icons.remove_circle_outline, size: 18),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              onPressed:
                  (running ||
                      target <= WorkspaceController.minHeadlessAutoBatchTarget)
                  ? null
                  : () => ctrl.setHeadlessAutoBatchTargetCount(target - 1),
            ),
            PopupMenuButton<int>(
              tooltip: '目標枚数を選択',
              enabled: !running,
              initialValue: target,
              onSelected: ctrl.setHeadlessAutoBatchTargetCount,
              itemBuilder: (context) => [
                for (final preset
                    in WorkspaceController.headlessAutoBatchPresets)
                  PopupMenuItem<int>(
                    value: preset,
                    child: Row(
                      children: [
                        SizedBox(
                          width: 20,
                          child: target == preset
                              ? Icon(
                                  Icons.check,
                                  size: 16,
                                  color: theme.colorScheme.primary,
                                )
                              : null,
                        ),
                        Text('$preset 枚'),
                      ],
                    ),
                  ),
              ],
              child: Opacity(
                opacity: running ? 0.45 : 1.0,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: theme.colorScheme.outlineVariant),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '目標 $target枚',
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Icon(Icons.arrow_drop_down, size: 16),
                    ],
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: '目標枚数を1増やす',
              icon: const Icon(Icons.add_circle_outline, size: 18),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              onPressed:
                  (running ||
                      target >= WorkspaceController.maxHeadlessAutoBatchTarget)
                  ? null
                  : () => ctrl.setHeadlessAutoBatchTargetCount(target + 1),
            ),
            const SizedBox(width: 8),
            if (running) ...[
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 6),
              Text(
                (generated == 0 && round == 0)
                    ? '開始準備中...'
                    : '$generated / $target枚 (周回$round)',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 10),
              FilledButton.tonalIcon(
                onPressed: ctrl.headlessAutoBatchStopRequested
                    ? null
                    : ctrl.stopHeadlessAutoBatch,
                icon: const Icon(Icons.stop, size: 16),
                label: Text(
                  ctrl.headlessAutoBatchStopRequested ? '停止中...' : '停止',
                ),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  backgroundColor: theme.colorScheme.errorContainer,
                  foregroundColor: theme.colorScheme.onErrorContainer,
                ),
              ),
            ] else
              FilledButton.icon(
                onPressed: busyOther
                    ? null
                    : () => runGuardedUiAction(
                        context,
                        () => ctrl.startHeadlessAutoBatch(
                          prompt: _promptController.text,
                        ),
                        errorPrefix: 'ヘッドレス自動生成の開始に失敗しました',
                      ),
                icon: const Icon(Icons.play_arrow, size: 16),
                label: Text(busyOther ? '処理中...' : '指定枚数まで自動生成'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Continuous API generation bar shown in Gemini API mode with target
  /// count, optional USD cost cap guard, progress display, and stop/abort.
  Widget _buildApiContinuousBatchBar(WorkspaceController ctrl) {
    final theme = Theme.of(context);
    final running = ctrl.isApiAutoBatchRunning;
    final starting = ctrl.isApiAutoBatchStarting;
    final batchActive = running || starting;
    final target = ctrl.apiAutoBatchTargetCount;
    final generated = ctrl.apiAutoBatchGeneratedCount;
    final spent = ctrl.apiAutoBatchSpentUsd;
    final maxCostUsd = ctrl.apiAutoBatchMaxCostUsd;
    final busyOther =
        ctrl.isAnyBatchOrBroadcastRunning || ctrl.hasActiveApiGeneration;
    final selectedCostLimitCents = maxCostUsd == null
        ? -1
        : (maxCostUsd * 100).round();

    return Container(
      key: const ValueKey('api_auto_batch_bar'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: batchActive
            ? theme.colorScheme.primaryContainer.withValues(alpha: 0.45)
            : theme.colorScheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            Icon(Icons.bolt, size: 16, color: theme.colorScheme.primary),
            const SizedBox(width: 6),
            Text(
              'API 連続生成',
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: theme.colorScheme.onSurface,
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: '目標枚数を1減らす',
              icon: const Icon(Icons.remove_circle_outline, size: 18),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              onPressed:
                  (batchActive || target <= ApiBatchController.minTargetCount)
                  ? null
                  : () => ctrl.setApiAutoBatchTargetCount(target - 1),
            ),
            PopupMenuButton<int>(
              tooltip: '目標枚数を選択',
              enabled: !batchActive,
              initialValue: target,
              onSelected: ctrl.setApiAutoBatchTargetCount,
              itemBuilder: (context) => [
                for (final preset in ApiBatchController.presets)
                  PopupMenuItem<int>(
                    value: preset,
                    child: Row(
                      children: [
                        SizedBox(
                          width: 20,
                          child: target == preset
                              ? Icon(
                                  Icons.check,
                                  size: 16,
                                  color: theme.colorScheme.primary,
                                )
                              : null,
                        ),
                        Text('$preset 枚'),
                      ],
                    ),
                  ),
              ],
              child: Opacity(
                opacity: batchActive ? 0.45 : 1.0,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: theme.colorScheme.outlineVariant),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '目標 $target枚',
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Icon(Icons.arrow_drop_down, size: 16),
                    ],
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: '目標枚数を1増やす',
              icon: const Icon(Icons.add_circle_outline, size: 18),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              onPressed:
                  (batchActive || target >= ApiBatchController.maxTargetCount)
                  ? null
                  : () => ctrl.setApiAutoBatchTargetCount(target + 1),
            ),
            const SizedBox(width: 6),
            PopupMenuButton<int>(
              key: const ValueKey('api_batch_cost_limit_button'),
              tooltip: '連続生成のコスト上限を設定',
              enabled: !batchActive,
              initialValue: selectedCostLimitCents,
              onSelected: (cents) => ctrl.setApiAutoBatchMaxCostUsd(
                cents < 0 ? null : cents / 100.0,
              ),
              itemBuilder: (context) => [
                for (final preset in ApiBatchController.costLimitPresetsUsd)
                  PopupMenuItem<int>(
                    value: preset == null ? -1 : (preset * 100).round(),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 20,
                          child:
                              (preset == null
                                  ? selectedCostLimitCents == -1
                                  : selectedCostLimitCents ==
                                        (preset * 100).round())
                              ? Icon(
                                  Icons.check,
                                  size: 16,
                                  color: theme.colorScheme.primary,
                                )
                              : null,
                        ),
                        Text(
                          preset == null
                              ? '上限なし'
                              : '上限 ${formatUsdCost(preset, minDecimals: 2)}',
                        ),
                      ],
                    ),
                  ),
              ],
              child: Opacity(
                opacity: batchActive ? 0.45 : 1.0,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: maxCostUsd != null
                        ? theme.colorScheme.secondaryContainer
                        : theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: theme.colorScheme.outlineVariant),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.shield_outlined,
                        size: 14,
                        color: maxCostUsd != null
                            ? theme.colorScheme.onSecondaryContainer
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        maxCostUsd == null
                            ? '上限なし'
                            : '上限 ${formatUsdCost(maxCostUsd, minDecimals: 2)}',
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: maxCostUsd != null
                              ? theme.colorScheme.onSecondaryContainer
                              : null,
                        ),
                      ),
                      const Icon(Icons.arrow_drop_down, size: 16),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (batchActive) ...[
              SizedBox(
                width: 72,
                child: LinearProgressIndicator(
                  value: target > 0
                      ? (generated / target).clamp(0.0, 1.0)
                      : null,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '進捗: $generated/$target枚 (約 ${formatUsdCost(spent, minDecimals: 2)})',
                key: const ValueKey('api_batch_progress_label'),
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonalIcon(
                key: const ValueKey('api_batch_stop_button'),
                onPressed: ctrl.apiAutoBatchStopRequested
                    ? null
                    : ctrl.stopApiAutoBatch,
                icon: const Icon(Icons.pause, size: 16),
                label: Text(ctrl.apiAutoBatchStopRequested ? '停止中...' : '停止'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
              const SizedBox(width: 6),
              FilledButton.tonalIcon(
                key: const ValueKey('api_batch_abort_button'),
                onPressed: ctrl.cancelApiGeneration,
                icon: const Icon(Icons.stop, size: 16),
                label: const Text('即中止'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  backgroundColor: theme.colorScheme.errorContainer,
                  foregroundColor: theme.colorScheme.onErrorContainer,
                ),
              ),
            ] else
              FilledButton.icon(
                key: const ValueKey('api_batch_start_button'),
                onPressed: busyOther
                    ? null
                    : () => runGuardedUiAction(
                        context,
                        () => ctrl.startApiAutoBatch(
                          prompt: _promptController.text,
                        ),
                        errorPrefix: 'API 連続生成の開始に失敗しました',
                      ),
                icon: const Icon(Icons.play_arrow, size: 16),
                label: const Text('開始'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Headless mode keeps all four WebViews mounted in an [IndexedStack] while
  /// painting only the focused pane, so broadcasts reach every pane.
  Widget _buildHeadlessWebviewArea() {
    final ctrl = widget.controller;
    final theme = Theme.of(context);
    const paneCount = 4;
    final panes = List.generate(
      paneCount,
      (i) => WebviewPaneWidget(
        key: _webviewKeys[i],
        paneIndex: i,
        controller: ctrl,
      ),
    );

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 2),
          child: Row(
            children: [
              Icon(Icons.layers, size: 16, color: theme.colorScheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: List.generate(paneCount, (i) {
                      final selected = ctrl.focusedPaneIndex == i;
                      final state = ctrl.paneStates[i];
                      final busy = state.isWebLoading;
                      return Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: Tooltip(
                          message: '画面 ${i + 1} を表示',
                          child: ChoiceChip(
                            showCheckmark: false,
                            selected: selected,
                            onSelected: (_) => ctrl.setFocusedPaneIndex(i),
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            avatar: busy
                                ? const SizedBox(
                                    width: 12,
                                    height: 12,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.5,
                                    ),
                                  )
                                : Container(
                                    width: 8,
                                    height: 8,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: ctrl.targetPanes[i]
                                          ? theme.colorScheme.primary
                                          : theme.colorScheme.outline,
                                    ),
                                  ),
                            label: Text('画面 ${i + 1}'),
                          ),
                        ),
                      );
                    }),
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: IndexedStack(
              index: ctrl.focusedPaneIndex.clamp(0, paneCount - 1),
              children: [
                for (var i = 0; i < panes.length; i++)
                  ExcludeFocus(
                    excluding: i != ctrl.focusedPaneIndex.clamp(0, paneCount - 1),
                    child: panes[i],
                  ),
              ],
            ),
          ),
        ),
        if (ctrl.isWebViewImageMode) _buildHeadlessAutoBatchBar(ctrl),
      ],
    );
  }
}
