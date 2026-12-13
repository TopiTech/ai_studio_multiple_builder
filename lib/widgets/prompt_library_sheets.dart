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
    return AlertDialog(
      title: Text(widget.existing == null ? 'テンプレートを保存' : 'テンプレートを編集'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('template_title_field'),
              controller: _titleCtrl,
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
    );
  }
}

Future<void> showPromptTemplatesModal(
  BuildContext context, {
  required WorkspaceController controller,
  required TextEditingController promptController,
}) async {
  safeUnawaited(controller.refreshPromptLibrary());
  var selectedCategory = '';
  var searchQuery = '';

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      return StatefulBuilder(
        builder: (context, setSheetState) {
          return ListenableBuilder(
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
              if (selectedCategory.isNotEmpty &&
                  !categories.contains(selectedCategory)) {
                selectedCategory = '';
              }
              final q = searchQuery.trim().toLowerCase();
              final filtered = templates.where((t) {
                if (selectedCategory.isNotEmpty &&
                    t.category.trim() != selectedCategory) {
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
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * 0.78,
                  ),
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
                              onPressed: () => showPromptSaveTemplateDialog(
                                context,
                                controller: controller,
                                initialContent: promptController.text,
                              ),
                              icon: const Icon(Icons.add, size: 16),
                              label: const Text('現在の入力を保存'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.search, size: 18),
                            hintText: 'タイトル・本文・カテゴリを検索',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (v) =>
                              setSheetState(() => searchQuery = v),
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
                                    selected: selectedCategory.isEmpty,
                                    onSelected: (_) => setSheetState(
                                      () => selectedCategory = '',
                                    ),
                                  ),
                                ),
                                for (final category in categories)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: ChoiceChip(
                                      label: Text(category),
                                      selected: selectedCategory == category,
                                      onSelected: (_) => setSheetState(
                                        () => selectedCategory = category,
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
                              separatorBuilder: (_, _) =>
                                  const Divider(height: 1),
                              itemBuilder: (context, index) {
                                final item = filtered[index];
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
                                              borderRadius:
                                                  BorderRadius.circular(6),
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
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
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
                                              Navigator.of(sheetContext).pop();
                                            },
                                            style: FilledButton.styleFrom(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              tapTargetSize:
                                                  MaterialTapTargetSize
                                                      .shrinkWrap,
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
                                              Navigator.of(sheetContext).pop();
                                            },
                                            style: OutlinedButton.styleFrom(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              tapTargetSize:
                                                  MaterialTapTargetSize
                                                      .shrinkWrap,
                                            ),
                                            child: const Text('追記'),
                                          ),
                                          IconButton(
                                            tooltip: '編集',
                                            iconSize: 18,
                                            visualDensity:
                                                VisualDensity.compact,
                                            onPressed: () =>
                                                showPromptSaveTemplateDialog(
                                                  context,
                                                  controller: controller,
                                                  existing: item,
                                                ),
                                            icon: const Icon(
                                              Icons.edit_outlined,
                                            ),
                                          ),
                                          IconButton(
                                            tooltip: '削除',
                                            iconSize: 18,
                                            visualDensity:
                                                VisualDensity.compact,
                                            onPressed: () => runGuardedUiAction(
                                              context,
                                              () => controller
                                                  .deletePromptTemplate(
                                                    item.id,
                                                  ),
                                              errorPrefix: 'テンプレートの削除に失敗しました',
                                            ),
                                            icon: const Icon(
                                              Icons.delete_outline,
                                            ),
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
          );
        },
      );
    },
  );
}

Future<void> showPromptHistoryModal(
  BuildContext context, {
  required WorkspaceController controller,
  required TextEditingController promptController,
}) async {
  safeUnawaited(controller.refreshPromptLibrary());
  final formatter = DateFormat('MM/dd HH:mm');

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      return ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final theme = Theme.of(context);
          final entries = controller.promptHistory;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.72,
              ),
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
                            onPressed: () => runGuardedUiAction(
                              context,
                              controller.clearPromptHistory,
                              errorPrefix: '履歴の削除に失敗しました',
                            ),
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
                                      formatter.format(item.usedAt),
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
                                        Navigator.of(sheetContext).pop();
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
                                        Navigator.of(sheetContext).pop();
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
                                onPressed: () => runGuardedUiAction(
                                  context,
                                  () => controller.deletePromptHistoryEntry(
                                    item.id,
                                  ),
                                  errorPrefix: '履歴の削除に失敗しました',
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
      );
    },
  );
}
