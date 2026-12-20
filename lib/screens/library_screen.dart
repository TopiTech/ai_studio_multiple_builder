import 'dart:async';
import 'dart:io';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../services/library_repository.dart';
import '../widgets/api_cost_summary_card.dart';
import '../widgets/image_export_actions.dart';
import '../widgets/library_storage_card.dart';
import '../widgets/safe_file_image.dart';
import '../widgets/synchronized_compare_view.dart';
import '../widgets/ui_helpers.dart';

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({
    super.key,
    required this.controller,
    this.pickDirectoryOverride,
    this.safWriterOverride,
  });

  final WorkspaceController controller;
  final PickDirectoryCallback? pickDirectoryOverride;
  final SafFileWriter? safWriterOverride;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final DateFormat _dateFormat = DateFormat('yyyy/MM/dd HH:mm');
  Timer? _searchDebounce;

  bool _isSelectionMode = false;
  final Set<String> _selectedSessionIds = {};
  final Set<String> _deletingSessionIds = {};
  bool _isBulkExporting = false;

  @override
  void initState() {
    super.initState();
    _searchController.text = widget.controller.librarySearchQuery;
    _scrollController.addListener(_onScroll);
    widget.controller.library.addListener(_onLibraryChanged);
  }

  @override
  void didUpdateWidget(covariant LibraryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.library.removeListener(_onLibraryChanged);
      _searchDebounce?.cancel();
      _selectedSessionIds.clear();
      _deletingSessionIds.clear();
      _isSelectionMode = false;
      _isBulkExporting = false;
      if (_searchController.text != widget.controller.librarySearchQuery) {
        _searchController.text = widget.controller.librarySearchQuery;
      }
      widget.controller.library.addListener(_onLibraryChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.library.removeListener(_onLibraryChanged);
    _searchDebounce?.cancel();
    _scrollController
      ..removeListener(_onScroll)
      ..dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onLibraryChanged() {
    if (_selectedSessionIds.isEmpty) return;
    final lib = widget.controller.library;
    final loadedIds = {for (final s in widget.controller.sessions) s.id};
    final beforeCount = _selectedSessionIds.length;
    _selectedSessionIds.removeWhere(
      (id) => lib.isSessionDeleted(id) || !loadedIds.contains(id),
    );
    if (_selectedSessionIds.length != beforeCount && mounted) {
      setState(() {});
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 240 &&
        widget.controller.hasMoreLibrarySessions &&
        !widget.controller.isLoadingMoreLibrarySessions &&
        !widget.controller.isRefreshingLibrary) {
      safeUnawaited(widget.controller.loadMoreLibrarySessions());
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      runGuardedUiAction(
        context,
        () => widget.controller.setLibraryFilters(searchQuery: value),
        errorPrefix: '検索の実行に失敗しました',
      );
    });
  }

  void _clearAllFilters() {
    _searchDebounce?.cancel();
    _searchController.clear();
    runGuardedUiAction(
      context,
      () => widget.controller.setLibraryFilters(
        searchQuery: '',
        clearModeFilter: true,
        clearStatusFilter: true,
        favoritesOnly: false,
      ),
      errorPrefix: 'フィルタ解除に失敗しました',
    );
  }

  Future<void> _confirmDelete(GenerationSession session) async {
    if (_deletingSessionIds.contains(session.id)) return;
    final targetController = widget.controller;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('セッションを削除'),
        content: Text(
          'このセッションと紐づく ${session.images.length} 枚の画像をローカルから削除しますか？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('削除'),
          ),
        ],
      ),
    );
    if (ok == true &&
        mounted &&
        identical(widget.controller, targetController) &&
        !_deletingSessionIds.contains(session.id)) {
      setState(() => _deletingSessionIds.add(session.id));
      try {
        await targetController.deleteSession(session.id);
        if (mounted && identical(widget.controller, targetController)) {
          setState(() => _selectedSessionIds.remove(session.id));
        }
      } catch (e) {
        if (!mounted || !identical(widget.controller, targetController)) return;
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text('セッションの削除に失敗しました: $e')));
      } finally {
        if (mounted && identical(widget.controller, targetController)) {
          setState(() => _deletingSessionIds.remove(session.id));
        } else if (!mounted) {
          _deletingSessionIds.remove(session.id);
        }
      }
    }
  }

  Future<void> _restoreSession(GenerationSession session) async {
    final targetController = widget.controller;
    await runGuardedUiAction(
      context,
      () async {
        final result = await targetController.restoreSessionToWorkspace(
          session,
        );
        if (!mounted || !identical(widget.controller, targetController)) {
          return;
        }
        final msg =
            result?.message ?? targetController.lastGlobalNotice;
        if (msg != null && msg.isNotEmpty) {
          ScaffoldMessenger.maybeOf(
            context,
          )?.showSnackBar(SnackBar(content: Text(msg)));
        }
      },
      errorPrefix: 'ワークスペースへの復元に失敗しました',
    );
  }

  void _openStorageDialog() {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('ストレージ管理'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: SingleChildScrollView(
            child: LibraryStorageCard(controller: widget.controller),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('閉じる'),
          ),
        ],
      ),
    );
  }

  void _openApiCostDialog() {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('API コスト集計'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: SingleChildScrollView(
            child: ApiCostSummaryCard(controller: widget.controller),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('閉じる'),
          ),
        ],
      ),
    );
  }

  Future<void> _exportSessionsList(
    List<GenerationSession> targetSessions, {
    required bool pickedOnly,
  }) async {
    if (_isBulkExporting) return;
    final targetController = widget.controller;
    setState(() => _isBulkExporting = true);
    try {
      await _performBulkExport(
        targetController,
        targetSessions,
        pickedOnly: pickedOnly,
      );
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isBulkExporting = false);
        }
      } else {
        _isBulkExporting = false;
      }
    }
  }

  Future<void> _performBulkExport(
    WorkspaceController targetController,
    List<GenerationSession> targetSessions, {
    required bool pickedOnly,
  }) async {
    await exportMultipleSessionsWithPicker(
      context,
      targetController,
      targetSessions,
      pickedOnly: pickedOnly,
      pickDirectoryOverride: widget.pickDirectoryOverride,
      safWriterOverride: widget.safWriterOverride,
    );
  }

  Future<void> _downloadSingleFromSession(GenerationSession session) async {
    final target = session.latestImageByCreatedAt;
    if (_isBulkExporting || target == null) return;
    final targetController = widget.controller;
    setState(() => _isBulkExporting = true);
    try {
      await saveSingleGeneratedImage(
        context,
        targetController,
        target,
      );
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isBulkExporting = false);
        }
      } else {
        _isBulkExporting = false;
      }
    }
  }

  Future<void> _exportSingleSession(
    GenerationSession session, {
    required bool pickedOnly,
  }) async {
    if (_isBulkExporting) return;
    final targetController = widget.controller;
    setState(() => _isBulkExporting = true);
    try {
      await exportSessionWithPicker(
        context,
        targetController,
        session,
        pickedOnly: pickedOnly,
        pickDirectoryOverride: widget.pickDirectoryOverride,
        safWriterOverride: widget.safWriterOverride,
      );
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isBulkExporting = false);
        }
      } else {
        _isBulkExporting = false;
      }
    }
  }

  Future<void> _exportFilteredResults({required bool pickedOnly}) async {
    if (_isBulkExporting) return;
    final targetController = widget.controller;
    setState(() => _isBulkExporting = true);
    try {
      final List<GenerationSession> allFiltered;
      try {
        allFiltered =
            await targetController.listAllFilteredLibrarySessions();
      } catch (e) {
        if (!mounted || !identical(widget.controller, targetController)) {
          return;
        }
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text('対象セッションの取得に失敗しました: $e')));
        return;
      }
      if (!mounted || !identical(widget.controller, targetController)) return;
      await _performBulkExport(
        targetController,
        allFiltered,
        pickedOnly: pickedOnly,
      );
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isBulkExporting = false);
        }
      } else {
        _isBulkExporting = false;
      }
    }
  }

  Future<void> _exportSelectedSessions({required bool pickedOnly}) async {
    final sessions = widget.controller.sessions
        .where((s) => _selectedSessionIds.contains(s.id))
        .toList();
    await _exportSessionsList(sessions, pickedOnly: pickedOnly);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final theme = Theme.of(context);

    return ListenableBuilder(
      listenable: ctrl.library,
      builder: (context, _) {
        final sessions = ctrl.sessions;
        final hasActiveFilter =
            ctrl.librarySearchQuery.trim().isNotEmpty ||
            ctrl.libraryModeFilter != null ||
            ctrl.libraryStatusFilter != null ||
            ctrl.libraryFavoritesOnly;
        final selectedInLoaded = sessions
            .where((s) => _selectedSessionIds.contains(s.id))
            .length;

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: ValueListenableBuilder<TextEditingValue>(
                          valueListenable: _searchController,
                          builder: (context, value, _) => TextField(
                            controller: _searchController,
                            decoration: InputDecoration(
                              prefixIcon: const Icon(Icons.search),
                              hintText: 'プロンプトで履歴を検索...',
                              isDense: true,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              suffixIcon: value.text.isNotEmpty
                                  ? IconButton(
                                      icon: const Icon(Icons.clear),
                                      onPressed: () {
                                        _searchDebounce?.cancel();
                                        _searchController.clear();
                                        runGuardedUiAction(
                                          context,
                                          () => ctrl.setLibraryFilters(
                                            searchQuery: '',
                                          ),
                                          errorPrefix: '検索解除に失敗しました',
                                        );
                                      },
                                    )
                                  : null,
                            ),
                            onChanged: _onSearchChanged,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      IconButton.filledTonal(
                        tooltip: _isSelectionMode ? '複数選択を終了' : '複数選択モード',
                        isSelected: _isSelectionMode,
                        icon: Icon(
                          _isSelectionMode
                              ? Icons.checklist_rtl
                              : Icons.checklist,
                        ),
                        onPressed: sessions.isEmpty && !_isSelectionMode
                            ? null
                            : () => setState(() {
                                _isSelectionMode = !_isSelectionMode;
                                if (!_isSelectionMode) {
                                  _selectedSessionIds.clear();
                                }
                              }),
                      ),
                      const SizedBox(width: 4),
                      PopupMenuButton<String>(
                        tooltip: '一括書き出し',
                        enabled: !_isBulkExporting && sessions.isNotEmpty,
                        icon: _isBulkExporting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.file_download_outlined),
                        onSelected: (value) {
                          if (value == 'filter_picked') {
                            safeUnawaited(
                              _exportFilteredResults(pickedOnly: true),
                            );
                          } else if (value == 'filter_all') {
                            safeUnawaited(
                              _exportFilteredResults(pickedOnly: false),
                            );
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(
                            value: 'filter_picked',
                            child: Text('現在のフィルタ結果の採用画像を一括書き出し'),
                          ),
                          PopupMenuItem(
                            value: 'filter_all',
                            child: Text('現在のフィルタ結果の全画像を一括書き出し'),
                          ),
                        ],
                      ),
                      IconButton(
                        key: const ValueKey('library_api_cost_button'),
                        tooltip: 'API コスト集計',
                        icon: const Icon(Icons.payments_outlined),
                        onPressed: _openApiCostDialog,
                      ),
                      IconButton(
                        tooltip: 'ストレージ使用量と整理',
                        icon: const Icon(Icons.storage_outlined),
                        onPressed: _openStorageDialog,
                      ),
                      IconButton.filledTonal(
                        tooltip: '再読み込み',
                        icon: const Icon(Icons.refresh),
                        onPressed: () => runGuardedUiAction(
                          context,
                          ctrl.refreshLibrary,
                          errorPrefix: '再読み込みに失敗しました',
                        ),
                      ),
                    ],
                  ),
                  if (_isSelectionMode) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            '選択中: $selectedInLoaded件',
                            style: theme.textTheme.labelMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: theme.colorScheme.onSecondaryContainer,
                            ),
                          ),
                          TextButton(
                            onPressed: (_isBulkExporting || sessions.isEmpty)
                                ? null
                                : () => setState(() {
                                    for (final s in sessions) {
                                      _selectedSessionIds.add(s.id);
                                    }
                                  }),
                            child: const Text('すべて選択'),
                          ),
                          TextButton(
                            onPressed:
                                (_isBulkExporting || selectedInLoaded == 0)
                                ? null
                                : () => setState(_selectedSessionIds.clear),
                            child: const Text('選択解除'),
                          ),
                          FilledButton.tonalIcon(
                            onPressed:
                                (_isBulkExporting || selectedInLoaded == 0)
                                ? null
                                : () =>
                                      _exportSelectedSessions(pickedOnly: true),
                            icon: const Icon(
                              Icons.check_circle_outline,
                              size: 16,
                            ),
                            label: const Text('採用画像を書き出し'),
                          ),
                          OutlinedButton.icon(
                            onPressed:
                                (_isBulkExporting || selectedInLoaded == 0)
                                ? null
                                : () => _exportSelectedSessions(
                                    pickedOnly: false,
                                  ),
                            icon: const Icon(
                              Icons.file_download_outlined,
                              size: 16,
                            ),
                            label: const Text('全画像を書き出し'),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        ChoiceChip(
                          label: const Text('全モード'),
                          selected: ctrl.libraryModeFilter == null,
                          onSelected: (_) {
                            if (ctrl.libraryModeFilter == null) return;
                            runGuardedUiAction(
                              context,
                              () => ctrl.setLibraryFilters(
                                clearModeFilter: true,
                              ),
                              errorPrefix: 'フィルタ更新に失敗しました',
                            );
                          },
                        ),
                        const SizedBox(width: 6),
                        ChoiceChip(
                          label: const Text('WebView'),
                          selected:
                              ctrl.libraryModeFilter == WorkspaceMode.webview,
                          onSelected: (_) {
                            if (ctrl.libraryModeFilter ==
                                WorkspaceMode.webview) {
                              return;
                            }
                            runGuardedUiAction(
                              context,
                              () => ctrl.setLibraryFilters(
                                modeFilter: WorkspaceMode.webview,
                              ),
                              errorPrefix: 'フィルタ更新に失敗しました',
                            );
                          },
                        ),
                        const SizedBox(width: 6),
                        ChoiceChip(
                          label: const Text('有料 API'),
                          selected: ctrl.libraryModeFilter == WorkspaceMode.api,
                          onSelected: (_) {
                            if (ctrl.libraryModeFilter == WorkspaceMode.api) {
                              return;
                            }
                            runGuardedUiAction(
                              context,
                              () => ctrl.setLibraryFilters(
                                modeFilter: WorkspaceMode.api,
                              ),
                              errorPrefix: 'フィルタ更新に失敗しました',
                            );
                          },
                        ),
                        const SizedBox(width: 12),
                        FilterChip(
                          label: const Text('採用あり'),
                          selected:
                              ctrl.libraryStatusFilter == ReviewStatus.picked,
                          onSelected: (selected) => runGuardedUiAction(
                            context,
                            () => ctrl.setLibraryFilters(
                              statusFilter: selected
                                  ? ReviewStatus.picked
                                  : null,
                              clearStatusFilter: !selected,
                            ),
                            errorPrefix: 'フィルタ更新に失敗しました',
                          ),
                        ),
                        const SizedBox(width: 6),
                        FilterChip(
                          label: const Text('お気に入り'),
                          avatar: const Icon(Icons.star, size: 16),
                          selected: ctrl.libraryFavoritesOnly,
                          onSelected: (selected) => runGuardedUiAction(
                            context,
                            () =>
                                ctrl.setLibraryFilters(favoritesOnly: selected),
                            errorPrefix: 'フィルタ更新に失敗しました',
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: sessions.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              hasActiveFilter
                                  ? Icons.search_off
                                  : Icons.photo_library_outlined,
                              size: 56,
                              color: theme.colorScheme.outline,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              hasActiveFilter
                                  ? '検索・フィルタ条件に一致するバッチが見つかりません'
                                  : '画像ライブラリに保存された生成画像バッチがまだありません',
                              textAlign: TextAlign.center,
                              style: theme.textTheme.titleMedium,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              hasActiveFilter
                                  ? '検索キーワードやフィルタ条件を変更するか、すべて解除してください。'
                                  : 'ワークスペースで画像生成を実行すると、画像ライブラリに自動でグループ保存されます。',
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.outline,
                              ),
                            ),
                            if (hasActiveFilter) ...[
                              const SizedBox(height: 12),
                              OutlinedButton.icon(
                                onPressed: _clearAllFilters,
                                icon: const Icon(Icons.filter_alt_off),
                                label: const Text('フィルタをすべて解除'),
                              ),
                            ],
                          ],
                        ),
                      ),
                    )
                  : ListView.separated(
                      controller: _scrollController,
                      padding: const EdgeInsets.all(12),
                      itemCount:
                          sessions.length +
                          (ctrl.hasMoreLibrarySessions ? 1 : 0),
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                        if (index >= sessions.length) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Center(
                              child: ctrl.isLoadingMoreLibrarySessions
                                  ? const CircularProgressIndicator()
                                  : OutlinedButton.icon(
                                      onPressed: () => runGuardedUiAction(
                                        context,
                                        ctrl.loadMoreLibrarySessions,
                                        errorPrefix: '追加読み込みに失敗しました',
                                      ),
                                      icon: const Icon(Icons.expand_more),
                                      label: const Text('さらに読み込む'),
                                    ),
                            ),
                          );
                        }
                        final session = sessions[index];
                        final isSelected = _selectedSessionIds.contains(
                          session.id,
                        );
                        return _SessionCard(
                          session: session,
                          dateFormat: _dateFormat,
                          selectionMode: _isSelectionMode,
                          isSelected: isSelected,
                          onToggleSelected: () => setState(() {
                            if (isSelected) {
                              _selectedSessionIds.remove(session.id);
                            } else {
                              _selectedSessionIds.add(session.id);
                            }
                          }),
                          onInspect: () {
                            if (_isSelectionMode) {
                              setState(() {
                                if (isSelected) {
                                  _selectedSessionIds.remove(session.id);
                                } else {
                                  _selectedSessionIds.add(session.id);
                                }
                              });
                              return;
                            }
                            Navigator.of(context).push<void>(
                              MaterialPageRoute<void>(
                                builder: (_) => SynchronizedCompareView(
                                  sessionId: session.id,
                                  controller: ctrl,
                                  pickDirectoryOverride:
                                      widget.pickDirectoryOverride,
                                  safWriterOverride: widget.safWriterOverride,
                                ),
                              ),
                            );
                          },
                          onRestore: () => _restoreSession(session),
                          onDownloadSingle: () =>
                              _downloadSingleFromSession(session),
                          onExportPicked: () => _exportSingleSession(
                            session,
                            pickedOnly: true,
                          ),
                          onExportAll: () => _exportSingleSession(
                            session,
                            pickedOnly: false,
                          ),
                          downloadEnabled:
                              !_isBulkExporting && session.images.isNotEmpty,
                          onDelete: () => _confirmDelete(session),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _SessionCard extends StatelessWidget {
  const _SessionCard({
    required this.session,
    required this.dateFormat,
    required this.selectionMode,
    required this.isSelected,
    required this.onToggleSelected,
    required this.onInspect,
    required this.onRestore,
    required this.onDownloadSingle,
    required this.onExportPicked,
    required this.onExportAll,
    required this.downloadEnabled,
    required this.onDelete,
  });

  final GenerationSession session;
  final DateFormat dateFormat;
  final bool selectionMode;
  final bool isSelected;
  final VoidCallback onToggleSelected;
  final VoidCallback onInspect;
  final VoidCallback onRestore;
  final VoidCallback onDownloadSingle;
  final VoidCallback onExportPicked;
  final VoidCallback onExportAll;
  final bool downloadEnabled;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final previews = session.images.take(4).toList();

    return Card(
      clipBehavior: Clip.antiAlias,
      shape: selectionMode && isSelected
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: theme.colorScheme.primary, width: 2),
            )
          : null,
      child: InkWell(
        onTap: onInspect,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (selectionMode)
                    Checkbox(
                      value: isSelected,
                      visualDensity: VisualDensity.compact,
                      onChanged: (_) => onToggleSelected(),
                    ),
                  Chip(
                    label: Text(session.sourceMode.label),
                    visualDensity: VisualDensity.compact,
                  ),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 260),
                    child: Text(
                      '${session.modelId} • ${dateFormat.format(session.createdAt)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                  if (session.pickedCount > 0)
                    Chip(
                      avatar: const Icon(
                        Icons.check_circle,
                        size: 16,
                        color: Colors.green,
                      ),
                      label: Text('採用 ${session.pickedCount}'),
                      visualDensity: VisualDensity.compact,
                    ),
                  FilledButton.tonalIcon(
                    onPressed: onInspect,
                    icon: const Icon(Icons.zoom_in, size: 16),
                    label: const Text('精査比較'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: onRestore,
                    icon: const Icon(Icons.settings_backup_restore, size: 16),
                    label: const Text('復元'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'このセッションの画像をダウンロード',
                    enabled: downloadEnabled,
                    onSelected: (value) {
                      if (value == 'single') {
                        onDownloadSingle();
                      } else if (value == 'picked') {
                        onExportPicked();
                      } else if (value == 'all') {
                        onExportAll();
                      }
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'single',
                        child: Text(
                          session.images.length == 1
                              ? 'この画像をダウンロード (1枚)'
                              : '最新の1枚をダウンロード',
                        ),
                      ),
                      if (session.pickedCount > 0)
                        PopupMenuItem(
                          value: 'picked',
                          child: Text('採用画像を書き出し (${session.pickedCount}枚)'),
                        ),
                      PopupMenuItem(
                        value: 'all',
                        child: Text(
                          session.images.length == 1
                              ? 'フォルダへ書き出し (メタデータ付)'
                              : '全画像を書き出し (${session.images.length}枚)',
                        ),
                      ),
                    ],
                    child: Focus(
                      canRequestFocus: false,
                      descendantsAreFocusable: false,
                      child: IgnorePointer(
                        child: OutlinedButton.icon(
                          onPressed: downloadEnabled ? () {} : null,
                          icon: const Icon(Icons.download_outlined, size: 16),
                          label: const Text('保存'),
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '削除',
                    icon: const Icon(Icons.delete_outline, size: 20),
                    onPressed: onDelete,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                session.prompt.isEmpty ? '(プロンプトなし)' : session.prompt,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w500,
                ),
              ),
              if (previews.isNotEmpty) ...[
                const SizedBox(height: 10),
                SizedBox(
                  height: 130,
                  child: Row(
                    children: List.generate(previews.length, (i) {
                      final img = previews[i];
                      return Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(
                            right: i == previews.length - 1 ? 0 : 6,
                          ),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image(
                                  image: SafeFileImage.thumbnail(
                                    File(img.filePath),
                                    cacheWidth: 320,
                                  ),
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, _, _) => Container(
                                    color: theme
                                        .colorScheme
                                        .surfaceContainerHighest,
                                    child: const Icon(Icons.broken_image),
                                  ),
                                ),
                              ),
                              Positioned(
                                top: 4,
                                left: 4,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.black54,
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    '#${img.paneIndex + 1}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                    ),
                                  ),
                                ),
                              ),
                              if (img.status == ReviewStatus.picked)
                                const Positioned(
                                  top: 4,
                                  right: 4,
                                  child: Icon(
                                    Icons.check_circle,
                                    color: Colors.lightGreenAccent,
                                    size: 20,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      );
                    }),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
