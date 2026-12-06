import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:intl/intl.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../widgets/safe_file_image.dart';
import '../widgets/synchronized_compare_view.dart';

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key, required this.controller});

  final WorkspaceController controller;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final TextEditingController _searchController = TextEditingController();
  final DateFormat _dateFormat = DateFormat('yyyy/MM/dd HH:mm');
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    _searchController.text = widget.controller.librarySearchQuery;
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      widget.controller.setLibraryFilters(searchQuery: value);
    });
  }

  Future<void> _confirmDelete(GenerationSession session) async {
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
    if (ok == true) {
      try {
        await widget.controller.deleteSession(session.id);
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('セッションの削除に失敗しました: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final theme = Theme.of(context);
    final sessions = ctrl.sessions;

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
                                    ctrl.setLibraryFilters(searchQuery: '');
                                  },
                                )
                              : null,
                        ),
                        onChanged: _onSearchChanged,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: '再読み込み',
                    icon: const Icon(Icons.refresh),
                    onPressed: ctrl.refreshLibrary,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    ChoiceChip(
                      label: const Text('全モード'),
                      selected: ctrl.libraryModeFilter == null,
                      onSelected: (_) =>
                          ctrl.setLibraryFilters(clearModeFilter: true),
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: const Text('WebView'),
                      selected: ctrl.libraryModeFilter == WorkspaceMode.webview,
                      onSelected: (_) => ctrl.setLibraryFilters(
                        modeFilter: WorkspaceMode.webview,
                      ),
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: const Text('有料 API'),
                      selected: ctrl.libraryModeFilter == WorkspaceMode.api,
                      onSelected: (_) =>
                          ctrl.setLibraryFilters(modeFilter: WorkspaceMode.api),
                    ),
                    const SizedBox(width: 12),
                    FilterChip(
                      label: const Text('採用あり'),
                      selected: ctrl.libraryStatusFilter == ReviewStatus.picked,
                      onSelected: (selected) => ctrl.setLibraryFilters(
                        statusFilter: selected ? ReviewStatus.picked : null,
                        clearStatusFilter: !selected,
                      ),
                    ),
                    const SizedBox(width: 6),
                    FilterChip(
                      label: const Text('お気に入り'),
                      avatar: const Icon(Icons.star, size: 16),
                      selected: ctrl.libraryFavoritesOnly,
                      onSelected: (selected) =>
                          ctrl.setLibraryFilters(favoritesOnly: selected),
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
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.photo_library_outlined,
                        size: 56,
                        color: theme.colorScheme.outline,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '画像ライブラリに保存された生成画像バッチがまだありません',
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'ワークスペースで画像生成を実行すると、画像ライブラリに自動でグループ保存されます。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.outline,
                        ),
                      ),
                    ],
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: sessions.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (context, index) => _SessionCard(
                    session: sessions[index],
                    dateFormat: _dateFormat,
                    onInspect: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => SynchronizedCompareView(
                            sessionId: sessions[index].id,
                            controller: ctrl,
                          ),
                        ),
                      );
                    },
                    onDelete: () => _confirmDelete(sessions[index]),
                  ),
                ),
        ),
      ],
    );
  }
}

class _SessionCard extends StatelessWidget {
  const _SessionCard({
    required this.session,
    required this.dateFormat,
    required this.onInspect,
    required this.onDelete,
  });

  final GenerationSession session;
  final DateFormat dateFormat;
  final VoidCallback onInspect;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final previews = session.images.take(4).toList();

    return Card(
      clipBehavior: Clip.antiAlias,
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
                                  image: SafeFileImage(File(img.filePath)),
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
