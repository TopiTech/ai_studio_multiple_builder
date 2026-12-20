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
  bool _isRestoring = false;
  String? _restoringSessionId;
  bool _isOpeningCompare = false;
  bool _loadMoreFailed = false;
  Object? _loadMoreError;
  bool _isAutoLoadingMore = false;
  late String _lastObservedSearchQuery;
  late String _lastScheduledSearchQuery;
  bool _wasSearchComposing = false;

  @override
  void initState() {
    super.initState();
    _lastObservedSearchQuery = widget.controller.librarySearchQuery;
    _lastScheduledSearchQuery = _lastObservedSearchQuery;
    _searchController.text = _lastObservedSearchQuery;
    _searchController.addListener(_onSearchValueChanged);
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
      _isRestoring = false;
      _restoringSessionId = null;
      _isOpeningCompare = false;
      _loadMoreFailed = false;
      _loadMoreError = null;
      _isAutoLoadingMore = false;
      _lastObservedSearchQuery = widget.controller.librarySearchQuery;
      _lastScheduledSearchQuery = _lastObservedSearchQuery;
      _wasSearchComposing = false;
      if (_searchController.text != _lastObservedSearchQuery) {
        _searchController.text = _lastObservedSearchQuery;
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
    _searchController
      ..removeListener(_onSearchValueChanged)
      ..dispose();
    super.dispose();
  }

  void _onSearchValueChanged() {
    final value = _searchController.value;
    final isComposing = value.isComposingRangeValid;
    final endedComposing = _wasSearchComposing && !isComposing;
    _wasSearchComposing = isComposing;
    if (endedComposing && value.text != _lastScheduledSearchQuery) {
      _scheduleSearchDebounce(value.text);
    }
  }

  void _scheduleSearchDebounce(String value) {
    _searchDebounce?.cancel();
    _lastScheduledSearchQuery = value;
    final targetController = widget.controller;
    _searchDebounce = Timer(const Duration(milliseconds: 200), () {
      if (!mounted || !identical(widget.controller, targetController)) return;
      if (_searchController.value.isComposingRangeValid) return;
      safeUnawaited(_applySearchQuery(targetController, value));
    });
  }

  void _onLibraryChanged() {
    var shouldRebuild = false;
    final lib = widget.controller.library;
    final nextQuery = widget.controller.librarySearchQuery;
    if (nextQuery != _lastObservedSearchQuery) {
      _lastObservedSearchQuery = nextQuery;
      final isComposing = _searchController.value.isComposingRangeValid;
      final debounceActive = _searchDebounce?.isActive ?? false;
      if (!isComposing && !debounceActive && _searchController.text != nextQuery) {
        _searchController.value = TextEditingValue(
          text: nextQuery,
          selection: TextSelection.collapsed(offset: nextQuery.length),
        );
      }
    }
    if (_selectedSessionIds.isNotEmpty) {
      final loadedIds = {for (final s in widget.controller.sessions) s.id};
      final beforeCount = _selectedSessionIds.length;
      _selectedSessionIds.removeWhere(
        (id) => lib.isSessionDeleted(id) || !loadedIds.contains(id),
      );
      if (_selectedSessionIds.length != beforeCount) {
        shouldRebuild = true;
      }
    }
    if (shouldRebuild && mounted) {
      setState(() {});
    }
  }

  void _resetLoadMoreFailure() {
    if (_loadMoreFailed || _loadMoreError != null) {
      if (mounted) {
        setState(() {
          _loadMoreFailed = false;
          _loadMoreError = null;
        });
      } else {
        _loadMoreFailed = false;
        _loadMoreError = null;
      }
    }
  }

  Future<void> _loadMoreSafely() async {
    if (_isAutoLoadingMore) return;
    final targetController = widget.controller;
    _isAutoLoadingMore = true;
    try {
      await targetController.loadMoreLibrarySessions();
      if (mounted && identical(widget.controller, targetController)) {
        _resetLoadMoreFailure();
      }
    } catch (e) {
      if (!mounted || !identical(widget.controller, targetController)) return;
      setState(() {
        _loadMoreFailed = true;
        _loadMoreError = e;
      });
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('追加読み込みに失敗しました: $e')),
      );
    } finally {
      if (!mounted || identical(widget.controller, targetController)) {
        _isAutoLoadingMore = false;
      }
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 240 &&
        !_loadMoreFailed &&
        !_isAutoLoadingMore &&
        widget.controller.hasMoreLibrarySessions &&
        !widget.controller.isLoadingMoreLibrarySessions &&
        !widget.controller.isRefreshingLibrary) {
      safeUnawaited(_loadMoreSafely());
    }
  }

  Future<void> _applySearchQuery(
    WorkspaceController targetController,
    String value,
  ) async {
    _resetLoadMoreFailure();
    _lastObservedSearchQuery = value;
    _lastScheduledSearchQuery = value;
    await runGuardedUiAction(
      context,
      () => targetController.setLibraryFilters(searchQuery: value),
      errorPrefix: '検索の実行に失敗しました',
    );
  }

  Future<void> _flushPendingSearch(
    WorkspaceController targetController,
  ) async {
    final hadPending = _searchDebounce?.isActive ?? false;
    _searchDebounce?.cancel();
    if (_searchController.value.isComposingRangeValid) return;
    final text = _searchController.text;
    if (hadPending || text != targetController.librarySearchQuery) {
      _resetLoadMoreFailure();
      _lastObservedSearchQuery = text;
      _lastScheduledSearchQuery = text;
      await targetController.setLibraryFilters(searchQuery: text);
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    if (_searchController.value.isComposingRangeValid) {
      return;
    }
    _scheduleSearchDebounce(value);
  }

  void _onSearchSubmitted(String value) {
    _searchDebounce?.cancel();
    if (_searchController.value.isComposingRangeValid) return;
    safeUnawaited(_applySearchQuery(widget.controller, value));
  }

  Future<void> _refreshLibraryAction() async {
    final targetController = widget.controller;
    _resetLoadMoreFailure();
    await runGuardedUiAction(
      context,
      () async {
        await _flushPendingSearch(targetController);
        if (!mounted || !identical(widget.controller, targetController)) return;
        await targetController.refreshLibrary();
      },
      errorPrefix: '再読み込みに失敗しました',
    );
  }

  void _clearAllFilters() {
    _searchDebounce?.cancel();
    _searchController.clear();
    _lastObservedSearchQuery = '';
    _lastScheduledSearchQuery = '';
    _resetLoadMoreFailure();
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

  void _toggleSessionSelection(String sessionId) {
    setState(() {
      if (!_selectedSessionIds.remove(sessionId)) {
        _selectedSessionIds.add(sessionId);
      }
    });
  }

  Future<void> _openCompareView(String sessionId) async {
    if (_isOpeningCompare) return;
    _isOpeningCompare = true;
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => SynchronizedCompareView(
            sessionId: sessionId,
            controller: widget.controller,
            pickDirectoryOverride: widget.pickDirectoryOverride,
            safWriterOverride: widget.safWriterOverride,
          ),
        ),
      );
    } finally {
      _isOpeningCompare = false;
    }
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
    if (_isRestoring) return;
    final targetController = widget.controller;
    final prevNotice = targetController.lastGlobalNotice;
    setState(() {
      _isRestoring = true;
      _restoringSessionId = session.id;
    });
    try {
      await runGuardedUiAction(
        context,
        () async {
          final result = await targetController.restoreSessionToWorkspace(
            session,
          );
          if (!mounted || !identical(widget.controller, targetController)) {
            return;
          }
          final notice = targetController.lastGlobalNotice;
          final changedNotice =
              notice != null && notice.isNotEmpty && notice != prevNotice
              ? notice
              : null;
          final msg = result?.message ?? changedNotice;
          if (msg != null && msg.isNotEmpty) {
            ScaffoldMessenger.maybeOf(
              context,
            )?.showSnackBar(SnackBar(content: Text(msg)));
          }
        },
        errorPrefix: 'ワークスペースへの復元に失敗しました',
      );
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() {
            _isRestoring = false;
            _restoringSessionId = null;
          });
        }
      } else {
        _isRestoring = false;
        _restoringSessionId = null;
      }
    }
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
        await _flushPendingSearch(targetController);
        if (!mounted || !identical(widget.controller, targetController)) {
          return;
        }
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
        final refreshError = ctrl.library.lastRefreshError;
        final isRefreshing = ctrl.isRefreshingLibrary;

        final searchField = ValueListenableBuilder<TextEditingValue>(
          valueListenable: _searchController,
          builder: (context, value, _) => TextField(
            controller: _searchController,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: 'プロンプトで履歴を検索...',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              suffixIcon: value.text.isNotEmpty
                  ? IconButton(
                      tooltip: '検索をクリア',
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _searchDebounce?.cancel();
                        _searchController.clear();
                        _lastObservedSearchQuery = '';
                        _lastScheduledSearchQuery = '';
                        _resetLoadMoreFailure();
                        runGuardedUiAction(
                          context,
                          () => ctrl.setLibraryFilters(searchQuery: ''),
                          errorPrefix: '検索解除に失敗しました',
                        );
                      },
                    )
                  : null,
            ),
            onChanged: _onSearchChanged,
            onSubmitted: _onSearchSubmitted,
          ),
        );

        final multiSelectButton = IconButton.filledTonal(
          tooltip: _isSelectionMode ? '複数選択を終了' : '複数選択モード',
          isSelected: _isSelectionMode,
          icon: Icon(
            _isSelectionMode ? Icons.checklist_rtl : Icons.checklist,
          ),
          onPressed: sessions.isEmpty && !_isSelectionMode
              ? null
              : () => setState(() {
                  _isSelectionMode = !_isSelectionMode;
                  if (!_isSelectionMode) {
                    _selectedSessionIds.clear();
                  }
                }),
        );

        final bulkExportButton = PopupMenuButton<String>(
          tooltip: '一括書き出し',
          enabled: !_isBulkExporting && sessions.isNotEmpty,
          icon: _isBulkExporting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.file_download_outlined),
          onSelected: (value) {
            if (value == 'filter_picked') {
              safeUnawaited(_exportFilteredResults(pickedOnly: true));
            } else if (value == 'filter_all') {
              safeUnawaited(_exportFilteredResults(pickedOnly: false));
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
        );

        final apiCostButton = IconButton(
          key: const ValueKey('library_api_cost_button'),
          tooltip: 'API コスト集計',
          icon: const Icon(Icons.payments_outlined),
          onPressed: _openApiCostDialog,
        );

        final storageButton = IconButton(
          tooltip: 'ストレージ使用量と整理',
          icon: const Icon(Icons.storage_outlined),
          onPressed: _openStorageDialog,
        );

        final refreshButton = IconButton.filledTonal(
          tooltip: '再読み込み',
          icon: isRefreshing
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.refresh),
          onPressed: isRefreshing ? null : _refreshLibraryAction,
        );

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  LayoutBuilder(
                    builder: (context, constraints) {
                      if (constraints.maxWidth < 480) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Expanded(child: searchField),
                                const SizedBox(width: 6),
                                refreshButton,
                              ],
                            ),
                            const SizedBox(height: 6),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  multiSelectButton,
                                  const SizedBox(width: 4),
                                  bulkExportButton,
                                  apiCostButton,
                                  storageButton,
                                ],
                              ),
                            ),
                          ],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(child: searchField),
                          const SizedBox(width: 6),
                          multiSelectButton,
                          const SizedBox(width: 4),
                          bulkExportButton,
                          apiCostButton,
                          storageButton,
                          refreshButton,
                        ],
                      );
                    },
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
                            child: const Text('表示中をすべて選択'),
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
                            _resetLoadMoreFailure();
                            final pendingQuery =
                                _searchController.value.isComposingRangeValid
                                ? null
                                : _searchController.text;
                            _searchDebounce?.cancel();
                            if (pendingQuery != null) {
                              _lastObservedSearchQuery = pendingQuery;
                              _lastScheduledSearchQuery = pendingQuery;
                            }
                            runGuardedUiAction(
                              context,
                              () => ctrl.setLibraryFilters(
                                searchQuery: pendingQuery,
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
                            _resetLoadMoreFailure();
                            final pendingQuery =
                                _searchController.value.isComposingRangeValid
                                ? null
                                : _searchController.text;
                            _searchDebounce?.cancel();
                            if (pendingQuery != null) {
                              _lastObservedSearchQuery = pendingQuery;
                              _lastScheduledSearchQuery = pendingQuery;
                            }
                            runGuardedUiAction(
                              context,
                              () => ctrl.setLibraryFilters(
                                searchQuery: pendingQuery,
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
                            _resetLoadMoreFailure();
                            final pendingQuery =
                                _searchController.value.isComposingRangeValid
                                ? null
                                : _searchController.text;
                            _searchDebounce?.cancel();
                            if (pendingQuery != null) {
                              _lastObservedSearchQuery = pendingQuery;
                              _lastScheduledSearchQuery = pendingQuery;
                            }
                            runGuardedUiAction(
                              context,
                              () => ctrl.setLibraryFilters(
                                searchQuery: pendingQuery,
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
                          onSelected: (selected) {
                            _resetLoadMoreFailure();
                            final pendingQuery =
                                _searchController.value.isComposingRangeValid
                                ? null
                                : _searchController.text;
                            _searchDebounce?.cancel();
                            if (pendingQuery != null) {
                              _lastObservedSearchQuery = pendingQuery;
                              _lastScheduledSearchQuery = pendingQuery;
                            }
                            runGuardedUiAction(
                              context,
                              () => ctrl.setLibraryFilters(
                                searchQuery: pendingQuery,
                                statusFilter: selected
                                    ? ReviewStatus.picked
                                    : null,
                                clearStatusFilter: !selected,
                              ),
                              errorPrefix: 'フィルタ更新に失敗しました',
                            );
                          },
                        ),
                        const SizedBox(width: 6),
                        FilterChip(
                          label: const Text('お気に入り'),
                          avatar: const Icon(Icons.star, size: 16),
                          selected: ctrl.libraryFavoritesOnly,
                          onSelected: (selected) {
                            _resetLoadMoreFailure();
                            final pendingQuery =
                                _searchController.value.isComposingRangeValid
                                ? null
                                : _searchController.text;
                            _searchDebounce?.cancel();
                            if (pendingQuery != null) {
                              _lastObservedSearchQuery = pendingQuery;
                              _lastScheduledSearchQuery = pendingQuery;
                            }
                            runGuardedUiAction(
                              context,
                              () => ctrl.setLibraryFilters(
                                searchQuery: pendingQuery,
                                favoritesOnly: selected,
                              ),
                              errorPrefix: 'フィルタ更新に失敗しました',
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (isRefreshing && sessions.isNotEmpty)
              const LinearProgressIndicator(minHeight: 2),
            if (refreshError != null)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.error_outline,
                      size: 18,
                      color: theme.colorScheme.onErrorContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'ライブラリの更新に失敗しました: $refreshError',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: isRefreshing ? null : _refreshLibraryAction,
                      child: Text(
                        '再試行',
                        style: TextStyle(
                          color: theme.colorScheme.onErrorContainer,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: isRefreshing && sessions.isEmpty
                  ? const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(),
                          SizedBox(height: 12),
                          Text('ライブラリを読み込み中...'),
                        ],
                      ),
                    )
                  : sessions.isEmpty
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
                                  : _loadMoreFailed
                                  ? Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          '追加読み込みに失敗しました${_loadMoreError != null ? ': $_loadMoreError' : ''}',
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                color: theme.colorScheme.error,
                                              ),
                                        ),
                                        const SizedBox(height: 6),
                                        OutlinedButton.icon(
                                          onPressed: () {
                                            _resetLoadMoreFailure();
                                            safeUnawaited(_loadMoreSafely());
                                          },
                                          icon: const Icon(Icons.refresh),
                                          label: const Text('再試行'),
                                        ),
                                      ],
                                    )
                                  : OutlinedButton.icon(
                                      onPressed: () {
                                        _resetLoadMoreFailure();
                                        safeUnawaited(_loadMoreSafely());
                                      },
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
                        final isDeleting = _deletingSessionIds.contains(
                          session.id,
                        );
                        final isRestoringThis =
                            _isRestoring && _restoringSessionId == session.id;
                        return _SessionCard(
                          key: ValueKey(session.id),
                          session: session,
                          dateFormat: _dateFormat,
                          selectionMode: _isSelectionMode,
                          isSelected: isSelected,
                          onToggleSelected: () =>
                              _toggleSessionSelection(session.id),
                          onInspect: () {
                            if (_isSelectionMode) {
                              _toggleSessionSelection(session.id);
                              return;
                            }
                            safeUnawaited(_openCompareView(session.id));
                          },
                          onRestore: () => _restoreSession(session),
                          restoreEnabled: !_isRestoring,
                          isRestoring: isRestoringThis,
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
                          isDeleting: isDeleting,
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
    super.key,
    required this.session,
    required this.dateFormat,
    required this.selectionMode,
    required this.isSelected,
    required this.onToggleSelected,
    required this.onInspect,
    required this.onRestore,
    required this.restoreEnabled,
    required this.isRestoring,
    required this.onDownloadSingle,
    required this.onExportPicked,
    required this.onExportAll,
    required this.downloadEnabled,
    required this.isDeleting,
    required this.onDelete,
  });

  final GenerationSession session;
  final DateFormat dateFormat;
  final bool selectionMode;
  final bool isSelected;
  final VoidCallback onToggleSelected;
  final VoidCallback onInspect;
  final VoidCallback onRestore;
  final bool restoreEnabled;
  final bool isRestoring;
  final VoidCallback onDownloadSingle;
  final VoidCallback onExportPicked;
  final VoidCallback onExportAll;
  final bool downloadEnabled;
  final bool isDeleting;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final previews = session.images.take(4).toList();
    final extraImageCount = session.images.length - previews.length;
    final pickedColor = theme.brightness == Brightness.dark
        ? Colors.lightGreenAccent.shade400
        : Colors.green.shade800;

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
                    Semantics(
                      label: 'セッションを選択',
                      checked: isSelected,
                      child: Checkbox(
                        value: isSelected,
                        visualDensity: VisualDensity.compact,
                        onChanged: (_) => onToggleSelected(),
                      ),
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
                      avatar: Icon(
                        Icons.check_circle,
                        size: 16,
                        color: pickedColor,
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
                    onPressed: restoreEnabled ? onRestore : null,
                    icon: isRestoring
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.settings_backup_restore, size: 16),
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
                    icon: isDeleting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.delete_outline, size: 20),
                    onPressed: isDeleting ? null : onDelete,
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
                      final showMoreOverlay =
                          i == previews.length - 1 && extraImageCount > 0;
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
                                Positioned(
                                  top: 4,
                                  right: 4,
                                  child: Container(
                                    padding: const EdgeInsets.all(2),
                                    decoration: const BoxDecoration(
                                      color: Colors.black54,
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Icon(
                                      Icons.check_circle,
                                      color: Colors.lightGreenAccent,
                                      size: 18,
                                    ),
                                  ),
                                ),
                              if (showMoreOverlay)
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(8),
                                  child: ColoredBox(
                                    color: Colors.black54,
                                    child: Center(
                                      child: Text(
                                        '+$extraImageCount',
                                        style: theme.textTheme.titleMedium
                                            ?.copyWith(
                                              color: Colors.white,
                                              fontWeight: FontWeight.w700,
                                            ),
                                      ),
                                    ),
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
