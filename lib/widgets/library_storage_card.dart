import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import 'ui_helpers.dart';

class LibraryStorageCard extends StatefulWidget {
  const LibraryStorageCard({
    super.key,
    required this.controller,
    this.autoLoad = true,
  });

  final WorkspaceController controller;
  final bool autoLoad;

  @override
  State<LibraryStorageCard> createState() => _LibraryStorageCardState();
}

class _LibraryStorageCardState extends State<LibraryStorageCard> {
  LibraryStorageStats? _stats;
  bool _isLoading = false;
  bool _isConfirming = false;
  bool _isMutating = false;
  String? _error;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    if (widget.autoLoad) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.autoLoad) {
          safeUnawaited(_refreshStats());
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant LibraryStorageCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controllerChanged = !identical(oldWidget.controller, widget.controller);
    final autoLoadEnabled = !oldWidget.autoLoad && widget.autoLoad;
    if (controllerChanged) {
      _loadSeq++;
      _stats = null;
      _error = null;
      _isLoading = false;
      _isConfirming = false;
      _isMutating = false;
    }
    if ((controllerChanged || autoLoadEnabled) &&
        widget.autoLoad &&
        (_stats == null || controllerChanged)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.autoLoad) {
          safeUnawaited(_refreshStats());
        }
      });
    }
  }

  Future<void> _refreshStats({bool force = false}) async {
    if (_isLoading && !force) return;
    final seq = ++_loadSeq;
    final controller = widget.controller;
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final stats = await controller.getLibraryStorageStats();
      if (mounted && seq == _loadSeq) {
        setState(() => _stats = stats);
      }
    } catch (e) {
      if (mounted && seq == _loadSeq) {
        setState(() => _error = '集計エラー: $e');
      }
    } finally {
      if (mounted && seq == _loadSeq) {
        setState(() => _isLoading = false);
      } else if (seq == _loadSeq) {
        _isLoading = false;
      }
    }
  }

  Future<void> _confirmPurgeRejected() async {
    final stats = _stats;
    if (stats == null ||
        stats.rejectedImageCount == 0 ||
        _isConfirming ||
        _isMutating) {
      return;
    }
    final mutatingController = widget.controller;
    _isConfirming = true;
    final bool? confirmed;
    try {
      confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('却下画像を一括削除'),
          content: Text(
            'ステータスが「却下」の画像 ${stats.rejectedImageCount} 枚'
            '（約 ${LibraryStorageStats.formatBytes(stats.rejectedBytes)}）を完全に削除しますか？\n'
            '※画像が0枚になった空セッションもあわせて整理されます。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('キャンセル'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('一括削除'),
            ),
          ],
        ),
      );
    } finally {
      _isConfirming = false;
    }
    if (confirmed != true ||
        !mounted ||
        !identical(widget.controller, mutatingController) ||
        _isMutating) {
      return;
    }
    setState(() => _isMutating = true);
    try {
      final res = await mutatingController.purgeRejectedLibraryImages();
      if (!mounted || !identical(widget.controller, mutatingController)) {
        return;
      }
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            '却下画像 ${res.deletedImages} 枚（空セッション ${res.deletedSessions} 件・'
            '${LibraryStorageStats.formatBytes(res.freedBytes)}）を削除しました。',
          ),
        ),
      );
      await _refreshStats(force: true);
    } catch (e) {
      if (!mounted || !identical(widget.controller, mutatingController)) {
        return;
      }
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text('却下画像の削除に失敗しました: $e')));
    } finally {
      if (mounted && identical(widget.controller, mutatingController)) {
        setState(() => _isMutating = false);
      }
    }
  }

  Future<void> _confirmCleanupOrphans() async {
    final stats = _stats;
    if (stats == null ||
        (stats.orphanFileCount == 0 && stats.emptyDirectoryCount == 0) ||
        _isConfirming ||
        _isMutating) {
      return;
    }
    final mutatingController = widget.controller;
    _isConfirming = true;
    final bool? confirmed;
    try {
      confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('孤立ファイル・空フォルダのクリーンアップ'),
          content: Text(
            'DB に紐づかない孤立ファイル ${stats.orphanFileCount} 件'
            '（${LibraryStorageStats.formatBytes(stats.orphanBytes)}）および'
            '空フォルダ ${stats.emptyDirectoryCount} 件を削除しますか？',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('キャンセル'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('クリーンアップ'),
            ),
          ],
        ),
      );
    } finally {
      _isConfirming = false;
    }
    if (confirmed != true ||
        !mounted ||
        !identical(widget.controller, mutatingController) ||
        _isMutating) {
      return;
    }
    setState(() => _isMutating = true);
    try {
      final res = await mutatingController.cleanupOrphanLibraryFiles();
      if (!mounted || !identical(widget.controller, mutatingController)) {
        return;
      }
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            '孤立ファイル ${res.deletedFiles} 件・空フォルダ ${res.deletedDirectories} 件'
            '（${LibraryStorageStats.formatBytes(res.freedBytes)}）を削除しました。',
          ),
        ),
      );
      await _refreshStats(force: true);
    } catch (e) {
      if (!mounted || !identical(widget.controller, mutatingController)) {
        return;
      }
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text('クリーンアップに失敗しました: $e')));
    } finally {
      if (mounted && identical(widget.controller, mutatingController)) {
        setState(() => _isMutating = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final stats = _stats;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.storage_outlined, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'ローカル画像ストレージ状況',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: 'ストレージ使用量を再計算',
                  onPressed: (_isLoading || _isMutating) ? null : _refreshStats,
                  icon: Icon(
                    _isLoading ? Icons.hourglass_top : Icons.refresh,
                    size: 20,
                  ),
                ),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 6),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
            if (stats != null) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  Chip(
                    avatar: const Icon(Icons.folder_outlined, size: 16),
                    label: Text(
                      '合計容量: ${LibraryStorageStats.formatBytes(stats.totalBytes)}',
                    ),
                  ),
                  Chip(
                    avatar: const Icon(Icons.image_outlined, size: 16),
                    label: Text(
                      '保存画像: ${stats.totalImageCount}枚 (${stats.sessionCount}セッション)',
                    ),
                  ),
                  Chip(
                    avatar: Icon(
                      Icons.cancel_outlined,
                      size: 16,
                      color: theme.colorScheme.error,
                    ),
                    label: Text(
                      '却下画像: ${stats.rejectedImageCount}枚 (${LibraryStorageStats.formatBytes(stats.rejectedBytes)})',
                    ),
                  ),
                  if (stats.orphanFileCount > 0 ||
                      stats.emptyDirectoryCount > 0)
                    Chip(
                      avatar: const Icon(
                        Icons.cleaning_services_outlined,
                        size: 16,
                      ),
                      label: Text(
                        '孤立: ${stats.orphanFileCount}件 / 空フォルダ: ${stats.emptyDirectoryCount}件',
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed:
                        (_isMutating ||
                            _isLoading ||
                            stats.rejectedImageCount == 0)
                        ? null
                        : _confirmPurgeRejected,
                    icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                    label: Text('却下画像を一括削除 (${stats.rejectedImageCount}枚)'),
                  ),
                  OutlinedButton.icon(
                    onPressed:
                        (_isMutating ||
                            _isLoading ||
                            (stats.orphanFileCount == 0 &&
                                stats.emptyDirectoryCount == 0))
                        ? null
                        : _confirmCleanupOrphans,
                    icon: const Icon(
                      Icons.cleaning_services_outlined,
                      size: 18,
                    ),
                    label: Text(
                      '孤立ファイル・空フォルダを整理 (${stats.orphanFileCount + stats.emptyDirectoryCount}件)',
                    ),
                  ),
                ],
              ),
            ] else if (_isLoading) ...[
              const SizedBox(height: 8),
              const Text('ストレージ使用量を集計中...'),
            ] else ...[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: _isMutating ? null : _refreshStats,
                icon: const Icon(Icons.analytics_outlined, size: 18),
                label: const Text('ストレージ使用量を集計'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
