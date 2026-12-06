import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../widgets/api_pane_grid.dart';
import '../widgets/master_prompt_bar.dart';
import '../widgets/synchronized_compare_view.dart';
import '../widgets/webview_pane_widget.dart';

class WorkspaceScreen extends StatefulWidget {
  const WorkspaceScreen({
    super.key,
    required this.controller,
    required this.onOpenSettings,
    this.webViewEnvironment,
  });

  final WorkspaceController controller;
  final VoidCallback onOpenSettings;
  final WebViewEnvironment? webViewEnvironment;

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

  void _openLatestSessionCompare() {
    final sessions = widget.controller.sessions;
    if (sessions.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('まだ保存された画像セッションがありません。')),
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SynchronizedCompareView(
          sessionId: sessions.first.id,
          controller: widget.controller,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final theme = Theme.of(context);
    final isCompactWidth = MediaQuery.of(context).size.width < 760;

    return Column(
      children: [
        Material(
          color: theme.colorScheme.surfaceContainerLow,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Wrap(
              spacing: 10,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SegmentedButton<WorkspaceMode>(
                  segments: const [
                    ButtonSegment(
                      value: WorkspaceMode.webview,
                      icon: Icon(Icons.web, size: 16),
                      label: Text('WebView'),
                    ),
                    ButtonSegment(
                      value: WorkspaceMode.api,
                      icon: Icon(Icons.bolt, size: 16),
                      label: Text('有料 API'),
                    ),
                  ],
                  selected: {ctrl.mode},
                  onSelectionChanged: (set) => ctrl.setMode(set.first),
                ),
                SegmentedButton<PaneLayout>(
                  segments: PaneLayout.values
                      .map(
                        (layout) => ButtonSegment(
                          value: layout,
                          label: Text(layout.label),
                        ),
                      )
                      .toList(),
                  selected: {ctrl.layout},
                  onSelectionChanged: (set) => ctrl.setLayout(set.first),
                ),
                if (isCompactWidth &&
                    ctrl.mode == WorkspaceMode.webview &&
                    ctrl.layout != PaneLayout.single)
                  FilterChip(
                    label: Text(ctrl.forceGridOnCompact ? 'グリッド表示' : 'タブ表示'),
                    avatar: Icon(
                      ctrl.forceGridOnCompact
                          ? Icons.grid_view
                          : Icons.tab_outlined,
                      size: 16,
                    ),
                    selected: ctrl.forceGridOnCompact,
                    onSelected: (_) => ctrl.toggleForceGridOnCompact(),
                  ),
                if (ctrl.mode == WorkspaceMode.webview)
                  OutlinedButton.icon(
                    onPressed: ctrl.openAllPanesToAiStudio,
                    icon: const Icon(Icons.open_in_browser, size: 16),
                    label: const Text('全画面 AI Studio'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                FilledButton.tonalIcon(
                  onPressed: _openLatestSessionCompare,
                  icon: const Icon(Icons.compare, size: 16),
                  label: const Text('最新バッチを精査'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (ctrl.lastGlobalNotice != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            color: theme.colorScheme.secondaryContainer,
            child: Text(
              ctrl.lastGlobalNotice!,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSecondaryContainer,
              ),
            ),
          ),
        Expanded(
          child: ctrl.mode == WorkspaceMode.api
              ? ApiPaneGrid(
                  controller: ctrl,
                  promptController: _promptController,
                  onInspectLatestSession: _openLatestSessionCompare,
                )
              : _buildWebviewArea(isCompactWidth),
        ),
        MasterPromptBar(
          controller: ctrl,
          promptController: _promptController,
          onOpenSettings: widget.onOpenSettings,
        ),
      ],
    );
  }

  Widget _buildWebviewArea(bool isCompactWidth) {
    final ctrl = widget.controller;
    final count = ctrl.layout.count;
    final panes = List.generate(
      count,
      (i) => WebviewPaneWidget(
        key: _webviewKeys[i],
        paneIndex: i,
        controller: ctrl,
        webViewEnvironment: widget.webViewEnvironment,
      ),
    );

    if (count == 1) {
      return Padding(
        padding: const EdgeInsets.all(8),
        child: panes.first,
      );
    }

    if (isCompactWidth && !ctrl.forceGridOnCompact) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 2),
            child: Row(
              children: List.generate(count, (i) {
                final selected = ctrl.focusedPaneIndex == i;
                return Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: ChoiceChip(
                      label: Text('画面 ${i + 1}'),
                      selected: selected,
                      onSelected: (_) => ctrl.setFocusedPaneIndex(i),
                    ),
                  ),
                );
              }),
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
}
