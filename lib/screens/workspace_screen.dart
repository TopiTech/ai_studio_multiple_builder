import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../widgets/api_pane_grid.dart';
import '../widgets/generation_settings_bar.dart';
import '../widgets/master_prompt_bar.dart';
import '../widgets/synchronized_compare_view.dart';
import '../widgets/ui_helpers.dart';
import '../widgets/webview_pane_widget.dart';

class WorkspaceScreen extends StatefulWidget {
  const WorkspaceScreen({
    super.key,
    required this.controller,
    required this.onOpenSettings,
  });

  final WorkspaceController controller;
  final VoidCallback onOpenSettings;

  @override
  State<WorkspaceScreen> createState() => _WorkspaceScreenState();
}

class _WorkspaceScreenState extends State<WorkspaceScreen> {
  final TextEditingController _promptController = TextEditingController();
  final List<GlobalKey> _webviewKeys = List.generate(4, (_) => GlobalKey());

  @override
  void dispose() {
    _promptController.dispose();
    super.dispose();
  }

  void _openSessionCompare(String sessionId) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SynchronizedCompareView(
          sessionId: sessionId,
          controller: widget.controller,
        ),
      ),
    );
  }

  void _openLatestSessionCompare() {
    final latest = widget.controller.latestSession;
    if (latest == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('まだ保存された画像セッションがありません。')));
      return;
    }
    _openSessionCompare(latest.id);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final theme = Theme.of(context);
    final isCompactWidth = MediaQuery.sizeOf(context).width < 760;

    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        return Column(
          children: [
            _buildHeader(ctrl, isCompactWidth: isCompactWidth),
            if (ctrl.lastGlobalNotice != null)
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
                      child: Text(
                        ctrl.lastGlobalNotice!,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSecondaryContainer,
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
              child: ctrl.mode == WorkspaceMode.api
                  ? ApiPaneGrid(
                      controller: ctrl,
                      promptController: _promptController,
                      onInspectSession: _openSessionCompare,
                    )
                  : _buildWebviewArea(isCompactWidth),
            ),
            GenerationSettingsBar(controller: ctrl),
            MasterPromptBar(
              controller: ctrl,
              promptController: _promptController,
              onOpenSettings: widget.onOpenSettings,
            ),
          ],
        );
      },
    );
  }

  ButtonStyle _compactSegmentStyle() {
    return SegmentedButton.styleFrom(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
    );
  }

  Widget _buildHeader(
    WorkspaceController ctrl, {
    required bool isCompactWidth,
  }) {
    final theme = Theme.of(context);
    final style = _compactSegmentStyle();

    final modeSelector = SegmentedButton<WorkspaceMode>(
      showSelectedIcon: false,
      style: style,
      segments: [
        const ButtonSegment(
          value: WorkspaceMode.webview,
          icon: Icon(Icons.web, size: 15),
          label: Text('WebView'),
        ),
        ButtonSegment(
          value: WorkspaceMode.api,
          icon: const Icon(Icons.bolt, size: 15),
          label: Text(isCompactWidth ? 'API' : '有料 API'),
        ),
      ],
      selected: {ctrl.mode},
      onSelectionChanged: (set) => ctrl.setMode(set.first),
    );

    final contentSelector = SegmentedButton<WebViewContentMode>(
      showSelectedIcon: false,
      style: style,
      segments: [
        const ButtonSegment(
          value: WebViewContentMode.text,
          icon: Icon(Icons.chat_outlined, size: 15),
          label: Text('テキスト'),
        ),
        ButtonSegment(
          value: WebViewContentMode.image,
          icon: const Icon(Icons.image_outlined, size: 15),
          label: Text(isCompactWidth ? '画像' : '画像生成'),
        ),
      ],
      selected: {ctrl.webViewContentMode},
      onSelectionChanged: (set) => runGuardedUiAction(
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
      onSelectionChanged: (set) => ctrl.setLayout(set.first),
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
        onSelected: ctrl.isBroadcasting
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
    final tabGridChip =
        isCompactWidth &&
            ctrl.mode == WorkspaceMode.webview &&
            !ctrl.headlessMode &&
            ctrl.layout != PaneLayout.single
        ? FilterChip(
            label: Text(ctrl.forceGridOnCompact ? 'グリッド表示' : 'タブ表示'),
            avatar: Icon(
              ctrl.forceGridOnCompact ? Icons.grid_view : Icons.tab_outlined,
              size: 15,
            ),
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            selected: ctrl.forceGridOnCompact,
            onSelected: (_) => ctrl.toggleForceGridOnCompact(),
          )
        : null;

    final accountModeSelector = isAdvanced && ctrl.mode == WorkspaceMode.webview
        ? SegmentedButton<WebViewAccountMode>(
            showSelectedIcon: false,
            style: style,
            segments: const [
              ButtonSegment(
                value: WebViewAccountMode.single,
                icon: Icon(Icons.person_outline, size: 15),
                label: Text('1アカウント'),
              ),
              ButtonSegment(
                value: WebViewAccountMode.dual,
                icon: Icon(Icons.people_outline, size: 15),
                label: Text('2アカウント'),
              ),
            ],
            selected: {ctrl.settings.webViewAccountMode},
            onSelectionChanged: (set) => runGuardedUiAction(
              context,
              () => ctrl.setWebViewAccountMode(set.first),
              errorPrefix: 'アカウントモードの切替に失敗しました',
            ),
          )
        : null;

    final refreshAllButton = isAdvanced && ctrl.mode == WorkspaceMode.webview
        ? Tooltip(
            message: ctrl.isWebViewImageMode
                ? '全画面を ${ctrl.selectedImageModelPreset.shortLabel} (画像生成) の初期画面へ移動'
                : '全画面をテキストモードの初期画面へ移動',
            child: OutlinedButton.icon(
              onPressed: () => runGuardedUiAction(
                context,
                ctrl.openAllPanesToAiStudio,
                errorPrefix: '画面の更新に失敗しました',
              ),
              icon: const Icon(Icons.open_in_browser, size: 15),
              label: Text(ctrl.isWebViewImageMode ? '全画面 画像生成' : '全画面 テキスト'),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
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
        padding: isCompactWidth
            ? const EdgeInsets.fromLTRB(10, 4, 6, 4)
            : const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: isCompactWidth
            ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      modeSelector,
                      const Spacer(),
                      if (ctrl.mode == WorkspaceMode.webview) headlessChip,
                    ],
                  ),
                  const SizedBox(height: 2),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        if (ctrl.mode == WorkspaceMode.webview) ...[
                          contentSelector,
                          const SizedBox(width: 6),
                        ],
                        if (ctrl.mode == WorkspaceMode.api ||
                            !ctrl.headlessMode) ...[
                          layoutSelector,
                          const SizedBox(width: 6),
                        ],
                        if (tabGridChip != null) ...[
                          tabGridChip,
                          const SizedBox(width: 6),
                        ],
                        if (accountModeSelector != null) ...[
                          accountModeSelector,
                          const SizedBox(width: 6),
                        ],
                        if (accountMenu != null) ...[
                          accountMenu,
                          const SizedBox(width: 6),
                        ],
                        if (refreshAllButton != null) ...[
                          refreshAllButton,
                          const SizedBox(width: 6),
                        ],
                        if (compareButton != null) compareButton,
                      ],
                    ),
                  ),
                ],
              )
            : Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  modeSelector,
                  if (ctrl.mode == WorkspaceMode.webview) contentSelector,
                  if (ctrl.mode == WorkspaceMode.api || !ctrl.headlessMode)
                    layoutSelector,
                  if (ctrl.mode == WorkspaceMode.webview) headlessChip,
                  if (tabGridChip != null) tabGridChip,
                  if (accountModeSelector != null) accountModeSelector,
                  if (accountMenu != null) accountMenu,
                  if (refreshAllButton != null) refreshAllButton,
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
    final isDual = ctrl.settings.webViewAccountMode == WebViewAccountMode.dual;
    final acc1 = ctrl.settings.accountLabel(0);
    final acc2 = ctrl.settings.accountLabel(1);

    return PopupMenuButton<String>(
      tooltip: includePaneReset ? 'アカウント・画面操作' : 'アカウントログイン・ログアウト管理',
      onSelected: (value) {
        final Future<void> Function() action;
        switch (value) {
          case 'reset_all':
            action = ctrl.openAllPanesToAiStudio;
          case 'login_0':
            action = () => ctrl.openAccountLogin(0);
          case 'reload_0':
            action = () => ctrl.reloadAccountPanes(0);
          case 'logout_0':
            action = () => ctrl.logoutAccount(0);
          case 'login_1':
            action = () => ctrl.openAccountLogin(1);
          case 'reload_1':
            action = () => ctrl.reloadAccountPanes(1);
          case 'logout_1':
            action = () => ctrl.logoutAccount(1);
          case 'split_lr':
            action = () => ctrl.setPaneAccountAssignments(const [0, 1, 0, 1]);
          case 'split_tb':
            action = () => ctrl.setPaneAccountAssignments(const [0, 0, 1, 1]);
          default:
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
        PopupMenuItem(value: 'login_0', child: Text('$acc1: ログイン / アカウント切替')),
        PopupMenuItem(value: 'reload_0', child: Text('$acc1: AI Studio へ更新')),
        PopupMenuItem(
          value: 'logout_0',
          child: Text('$acc1: ログアウト (Cookie削除)'),
        ),
        if (isDual) ...[
          const PopupMenuDivider(),
          PopupMenuItem(value: 'login_1', child: Text('$acc2: ログイン / アカウント切替')),
          PopupMenuItem(value: 'reload_1', child: Text('$acc2: AI Studio へ更新')),
          PopupMenuItem(
            value: 'logout_1',
            child: Text('$acc2: ログアウト (Cookie削除)'),
          ),
          const PopupMenuDivider(),
          const PopupMenuItem(
            value: 'split_lr',
            child: Text('配置: 左右分割 (1・3=A1 / 2・4=A2)'),
          ),
          const PopupMenuItem(
            value: 'split_tb',
            child: Text('配置: 上下分割 (1・2=A1 / 3・4=A2)'),
          ),
        ],
      ],
      child: Focus(
        canRequestFocus: false,
        descendantsAreFocusable: false,
        child: IgnorePointer(
          child: OutlinedButton.icon(
            onPressed: () {},
            icon: Icon(
              isDual ? Icons.people_outline : Icons.manage_accounts_outlined,
              size: 15,
            ),
            label: Text(isDual ? 'アカウント (2)' : 'アカウント'),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWebviewArea(bool isCompactWidth) {
    final ctrl = widget.controller;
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

    if (isCompactWidth && !ctrl.forceGridOnCompact) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 2),
            child: Align(
              alignment: Alignment.centerLeft,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: List.generate(count, (i) {
                    final selected = ctrl.focusedPaneIndex == i;
                    return Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: ChoiceChip(
                        showCheckmark: false,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: Text('画面 ${i + 1}'),
                        selected: selected,
                        onSelected: (_) => ctrl.setFocusedPaneIndex(i),
                      ),
                    );
                  }),
                ),
              ),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: IndexedStack(
                index: ctrl.focusedPaneIndex.clamp(0, count - 1),
                children: panes,
              ),
            ),
          ),
        ],
      );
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
              children: panes,
            ),
          ),
        ),
      ],
    );
  }
}
