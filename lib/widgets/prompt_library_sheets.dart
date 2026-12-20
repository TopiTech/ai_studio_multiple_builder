import 'dart:math' as math;

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import 'ui_helpers.dart';

void _applyPromptText(
  TextEditingController promptController,
  String nextContent, {
  required bool append,
}) {
  if (!append) {
    promptController.text = nextContent;
  } else {
    final current = promptController.text.trimRight();
    promptController.text = current.isEmpty
        ? nextContent
        : '$current\n$nextContent';
  }
  promptController.selection = TextSelection.collapsed(
    offset: promptController.text.length,
  );
}

Future<void> showPromptSaveTemplateDialog(
  BuildContext context, {
  required WorkspaceController controller,
  PromptTemplate? existing,
  String initialContent = '',
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _SaveTemplateDialog(
      controller: controller,
      existing: existing,
      initialContent: initialContent,
    ),
  );
}

class _SaveTemplateDialog extends StatefulWidget {
  const _SaveTemplateDialog({
    required this.controller,
    this.existing,
    required this.initialContent,
  });

  final WorkspaceController controller;
  final PromptTemplate? existing;
  final String initialContent;

  @override
  State<_SaveTemplateDialog> createState() => _SaveTemplateDialogState();
}

class _SaveTemplateDialogState extends State<_SaveTemplateDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _categoryCtrl;
  late final TextEditingController _contentCtrl;
  String? _errorText;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.existing?.title ?? '');
    _categoryCtrl = TextEditingController(
      text: widget.existing?.category ?? '',
    );
    _contentCtrl = TextEditingController(
      text: widget.existing?.content ?? widget.initialContent,
    );
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _categoryCtrl.dispose();
    _contentCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final title = _titleCtrl.text.trim();
    final content = _contentCtrl.text.trim();
    if (title.isEmpty || content.isEmpty) {
      setState(() => _errorText = 'タイトルとプロンプト本文を入力してください。');
      return;
    }
    setState(() {
      _saving = true;
      _errorText = null;
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await widget.controller.savePromptTemplate(
        id: widget.existing?.id,
        title: title,
        content: content,
        category: _categoryCtrl.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      messenger?.showSnackBar(
        const SnackBar(content: Text('テンプレートを保存しました。')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _errorText = '保存に失敗しました: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: Text(widget.existing == null ? 'テンプレートを保存' : 'テンプレートを編集'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                key: const ValueKey('template_title_field'),
                controller: _titleCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: 'タイトル',
                  hintText: '例: 商品スタジオ撮影',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('template_category_field'),
                controller: _categoryCtrl,
                enabled: !_saving,
                decoration: const InputDecoration(
                  labelText: 'カテゴリ / タグ（任意）',
                  hintText: '例: 人物, 背景, 広告',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('template_content_field'),
                controller: _contentCtrl,
                enabled: !_saving,
                maxLines: 5,
                minLines: 2,
                decoration: const InputDecoration(
                  labelText: 'プロンプト本文',
                  border: OutlineInputBorder(),
                ),
              ),
              if (_errorText != null) ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _errorText!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            onPressed: _saving ? null : _submit,
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }
}

Future<void> showPromptTemplatesModal(
  BuildContext context, {
  required WorkspaceController controller,
  required TextEditingController promptController,
}) async {
  safeUnawaited(controller.refreshPromptLibrary());
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => _PromptTemplatesSheet(
      sheetContext: sheetContext,
      controller: controller,
      promptController: promptController,
    ),
  );
}

class _PromptTemplatesSheet extends StatefulWidget {
  const _PromptTemplatesSheet({
    required this.sheetContext,
    required this.controller,
    required this.promptController,
  });

  final BuildContext sheetContext;
  final WorkspaceController controller;
  final TextEditingController promptController;

  @override
  State<_PromptTemplatesSheet> createState() => _PromptTemplatesSheetState();
}

class _PromptTemplatesSheetState extends State<_PromptTemplatesSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  final Set<String> _pendingDeleteIds = <String>{};
  String _selectedCategory = '';
  String _searchQuery = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _deleteTemplate(String id) async {
    if (_pendingDeleteIds.contains(id)) return;
    setState(() => _pendingDeleteIds.add(id));
    try {
      await runGuardedUiAction(
        context,
        () => widget.controller.deletePromptTemplate(id),
        errorPrefix: 'テンプレートの削除に失敗しました',
      );
      if (mounted && _selectedCategory.isNotEmpty) {
        final stillExists = widget.controller.promptTemplates.any(
          (t) => t.category.trim() == _selectedCategory,
        );
        if (!stillExists) {
          setState(() => _selectedCategory = '');
        }
      }
    } finally {
      if (mounted) {
        setState(() => _pendingDeleteIds.remove(id));
      } else {
        _pendingDeleteIds.remove(id);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final promptController = widget.promptController;
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final mediaHeight = MediaQuery.sizeOf(context).height;
    final availableHeight = math.max(0.0, mediaHeight - viewInsets.bottom);
    final maxHeight = (availableHeight * 0.78).clamp(0.0, availableHeight);

    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets.bottom),
      child: ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final theme = Theme.of(context);
          final templates = controller.promptTemplates;
          final categories = templates
              .map((t) => t.category.trim())
              .where((c) => c.isNotEmpty)
              .toSet()
              .toList()
            ..sort();
          final effectiveCategory =
              (_selectedCategory.isNotEmpty &&
                  categories.contains(_selectedCategory))
              ? _selectedCategory
              : '';
          final q = _searchQuery.trim().toLowerCase();
          final filtered = templates.where((t) {
            if (effectiveCategory.isNotEmpty &&
                t.category.trim() != effectiveCategory) {
              return false;
            }
            if (q.isNotEmpty) {
              return t.title.toLowerCase().contains(q) ||
                  t.content.toLowerCase().contains(q) ||
                  t.category.toLowerCase().contains(q);
            }
            return true;
          }).toList();

          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'プロンプトテンプレート',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonalIcon(
                          onPressed: () => safeUnawaited(
                            showPromptSaveTemplateDialog(
                              context,
                              controller: controller,
                              initialContent: promptController.text,
                            ),
                          ),
                          icon: const Icon(Icons.add, size: 16),
                          label: const Text('現在の入力を保存'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _searchCtrl,
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.search, size: 18),
                        suffixIcon: _searchQuery.isEmpty
                            ? null
                            : IconButton(
                                tooltip: '検索をクリア',
                                icon: const Icon(Icons.close, size: 18),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  setState(() => _searchQuery = '');
                                },
                              ),
                        hintText: 'タイトル・本文・カテゴリを検索',
                        isDense: true,
                        border: const OutlineInputBorder(),
                      ),
                      onChanged: (v) => setState(() => _searchQuery = v),
                    ),
                    if (categories.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: ChoiceChip(
                                label: const Text('すべて'),
                                selected: effectiveCategory.isEmpty,
                                onSelected: (_) =>
                                    setState(() => _selectedCategory = ''),
                              ),
                            ),
                            for (final category in categories)
                              Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: ChoiceChip(
                                  label: Text(category),
                                  selected: effectiveCategory == category,
                                  onSelected: (_) => setState(
                                    () => _selectedCategory = category,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    if (filtered.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 28),
                        child: Center(
                          child: Text(
                            templates.isEmpty
                                ? '保存済みのテンプレートはありません。\n右上の「現在の入力を保存」から登録できます。'
                                : '条件に一致するテンプレートがありません。',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: filtered.length,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final item = filtered[index];
                            final isDeleting =
                                _pendingDeleteIds.contains(item.id);
                            return ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 4,
                              ),
                              title: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      item.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  if (item.category.trim().isNotEmpty) ...[
                                    const SizedBox(width: 6),
                                    ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 140,
                                      ),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: theme
                                              .colorScheme
                                              .secondaryContainer,
                                          borderRadius: BorderRadius.circular(
                                            6,
                                          ),
                                        ),
                                        child: Text(
                                          item.category,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.labelSmall
                                              ?.copyWith(
                                                color: theme
                                                    .colorScheme
                                                    .onSecondaryContainer,
                                              ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const SizedBox(height: 2),
                                  Text(
                                    item.content,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  const SizedBox(height: 6),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: [
                                      FilledButton.tonal(
                                        onPressed: () {
                                          _applyPromptText(
                                            promptController,
                                            item.content,
                                            append: false,
                                          );
                                          Navigator.of(
                                            widget.sheetContext,
                                          ).pop();
                                        },
                                        style: FilledButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          tapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                        ),
                                        child: const Text('置換'),
                                      ),
                                      OutlinedButton(
                                        onPressed: () {
                                          _applyPromptText(
                                            promptController,
                                            item.content,
                                            append: true,
                                          );
                                          Navigator.of(
                                            widget.sheetContext,
                                          ).pop();
                                        },
                                        style: OutlinedButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          tapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                        ),
                                        child: const Text('追記'),
                                      ),
                                      IconButton(
                                        tooltip: '編集',
                                        iconSize: 18,
                                        visualDensity: VisualDensity.compact,
                                        onPressed: isDeleting
                                            ? null
                                            : () => safeUnawaited(
                                                showPromptSaveTemplateDialog(
                                                  context,
                                                  controller: controller,
                                                  existing: item,
                                                ),
                                              ),
                                        icon: const Icon(Icons.edit_outlined),
                                      ),
                                      IconButton(
                                        tooltip: '削除',
                                        iconSize: 18,
                                        visualDensity: VisualDensity.compact,
                                        onPressed: isDeleting
                                            ? null
                                            : () => safeUnawaited(
                                                _deleteTemplate(item.id),
                                              ),
                                        icon: const Icon(Icons.delete_outline),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

Future<void> showPromptHistoryModal(
  BuildContext context, {
  required WorkspaceController controller,
  required TextEditingController promptController,
}) async {
  safeUnawaited(controller.refreshPromptLibrary());
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => _PromptHistorySheet(
      sheetContext: sheetContext,
      controller: controller,
      promptController: promptController,
    ),
  );
}

class _PromptHistorySheet extends StatefulWidget {
  const _PromptHistorySheet({
    required this.sheetContext,
    required this.controller,
    required this.promptController,
  });

  final BuildContext sheetContext;
  final WorkspaceController controller;
  final TextEditingController promptController;

  @override
  State<_PromptHistorySheet> createState() => _PromptHistorySheetState();
}

class _PromptHistorySheetState extends State<_PromptHistorySheet> {
  final DateFormat _formatter = DateFormat('MM/dd HH:mm');
  final Set<String> _pendingDeleteIds = <String>{};
  bool _isConfirmingClear = false;
  bool _isClearingHistory = false;

  Future<void> _confirmClearHistory() async {
    if (_isConfirmingClear || _isClearingHistory) return;
    _isConfirmingClear = true;
    final bool? confirmed;
    try {
      confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('送信履歴を全削除'),
          content: Text(
            '保存されているプロンプト送信履歴 ${widget.controller.promptHistory.length} 件をすべて削除しますか？',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('キャンセル'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('全削除'),
            ),
          ],
        ),
      );
    } finally {
      _isConfirmingClear = false;
    }
    if (confirmed != true || !mounted || _isClearingHistory) return;
    setState(() => _isClearingHistory = true);
    try {
      await runGuardedUiAction(
        context,
        widget.controller.clearPromptHistory,
        errorPrefix: '履歴の削除に失敗しました',
      );
    } finally {
      if (mounted) {
        setState(() => _isClearingHistory = false);
      } else {
        _isClearingHistory = false;
      }
    }
  }

  Future<void> _deleteEntry(String id) async {
    if (_isClearingHistory || _pendingDeleteIds.contains(id)) return;
    setState(() => _pendingDeleteIds.add(id));
    try {
      await runGuardedUiAction(
        context,
        () => widget.controller.deletePromptHistoryEntry(id),
        errorPrefix: '履歴の削除に失敗しました',
      );
    } finally {
      if (mounted) {
        setState(() => _pendingDeleteIds.remove(id));
      } else {
        _pendingDeleteIds.remove(id);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final promptController = widget.promptController;
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final mediaHeight = MediaQuery.sizeOf(context).height;
    final availableHeight = math.max(0.0, mediaHeight - viewInsets.bottom);
    final maxHeight = (availableHeight * 0.72).clamp(0.0, availableHeight);

    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets.bottom),
      child: ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final theme = Theme.of(context);
          final entries = controller.promptHistory;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          '送信履歴',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const Spacer(),
                        if (entries.isNotEmpty)
                          TextButton.icon(
                            onPressed: _isClearingHistory
                                ? null
                                : () => safeUnawaited(_confirmClearHistory()),
                            icon: const Icon(Icons.delete_sweep, size: 16),
                            label: const Text('全削除'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (entries.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 28),
                        child: Center(
                          child: Text(
                            '送信したプロンプトの履歴はまだありません。',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: entries.length,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final item = entries[index];
                            final isDeleting =
                                _isClearingHistory ||
                                _pendingDeleteIds.contains(item.id);
                            return ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 2,
                              ),
                              title: Text(
                                item.prompt,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Wrap(
                                  spacing: 6,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      _formatter.format(item.usedAt),
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                            color: theme
                                                .colorScheme
                                                .onSurfaceVariant,
                                          ),
                                    ),
                                    FilledButton.tonal(
                                      onPressed: () {
                                        _applyPromptText(
                                          promptController,
                                          item.prompt,
                                          append: false,
                                        );
                                        Navigator.of(widget.sheetContext).pop();
                                      },
                                      style: FilledButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      child: const Text('挿入'),
                                    ),
                                    OutlinedButton(
                                      onPressed: () {
                                        _applyPromptText(
                                          promptController,
                                          item.prompt,
                                          append: true,
                                        );
                                        Navigator.of(widget.sheetContext).pop();
                                      },
                                      style: OutlinedButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      child: const Text('追記'),
                                    ),
                                  ],
                                ),
                              ),
                              trailing: IconButton(
                                tooltip: '履歴から削除',
                                iconSize: 18,
                                onPressed: isDeleting
                                    ? null
                                    : () => safeUnawaited(
                                        _deleteEntry(item.id),
                                      ),
                                icon: const Icon(Icons.close),
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
