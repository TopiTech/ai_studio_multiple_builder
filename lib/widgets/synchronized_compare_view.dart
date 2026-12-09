import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/generation_models.dart';
import 'review_action_buttons.dart';
import 'safe_file_image.dart';
import 'ui_helpers.dart';

enum CompareViewMode { quad, sideBySide, single }

class SynchronizedCompareView extends StatefulWidget {
  const SynchronizedCompareView({
    super.key,
    required this.sessionId,
    required this.controller,
  });

  final String sessionId;
  final WorkspaceController controller;

  @override
  State<SynchronizedCompareView> createState() =>
      _SynchronizedCompareViewState();
}

class _SynchronizedCompareViewState extends State<SynchronizedCompareView> {
  final FocusNode _focusNode = FocusNode();
  bool _syncZoom = true;
  CompareViewMode _viewMode = CompareViewMode.quad;
  int _selectedSingleIndex = 0;
  int _compareIndexA = 0;
  int _compareIndexB = 1;

  final List<TransformationController> _transformControllers = List.generate(
    4,
    (_) => TransformationController(),
  );
  bool _isPropagatingTransform = false;
  bool _isLoadingSession = false;
  int _loadSeq = 0;
  bool _isExporting = false;

  @override
  void initState() {
    super.initState();
    for (var i = 0; i < _transformControllers.length; i++) {
      final sourceIndex = i;
      _transformControllers[i].addListener(() {
        if (!_syncZoom || _isPropagatingTransform) return;
        _propagateTransformFrom(sourceIndex);
      });
    }
    _loadSessionIfNeeded();
  }

  @override
  void didUpdateWidget(covariant SynchronizedCompareView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId != widget.sessionId ||
        !identical(oldWidget.controller, widget.controller)) {
      if (oldWidget.sessionId != widget.sessionId) {
        _resetZoom();
        _selectedSingleIndex = 0;
        _compareIndexA = 0;
        _compareIndexB = 1;
      }
      _loadSessionIfNeeded();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) {
          _focusNode.requestFocus();
        }
      });
    }
  }

  void _loadSessionIfNeeded() {
    final seq = ++_loadSeq;
    if (widget.controller.findSessionById(widget.sessionId) == null) {
      _isLoadingSession = true;
      unawaited(_loadSessionAsync(seq));
    } else {
      _isLoadingSession = false;
    }
  }

  Future<void> _loadSessionAsync(int seq) async {
    try {
      await widget.controller.loadSessionById(widget.sessionId);
    } catch (e) {
      if (mounted && seq == _loadSeq) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text('セッションの読み込みに失敗しました: $e')));
      }
    } finally {
      if (mounted && seq == _loadSeq) {
        setState(() => _isLoadingSession = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) {
            _focusNode.requestFocus();
          }
        });
      }
    }
  }

  void _propagateTransformFrom(int sourceIndex) {
    _isPropagatingTransform = true;
    try {
      final matrix = _transformControllers[sourceIndex].value.clone();
      for (var j = 0; j < _transformControllers.length; j++) {
        if (j != sourceIndex) {
          _transformControllers[j].value = matrix.clone();
        }
      }
    } finally {
      _isPropagatingTransform = false;
    }
  }

  void _toggleSyncZoom() {
    setState(() {
      _syncZoom = !_syncZoom;
      if (_syncZoom) {
        _propagateTransformFrom(0);
      }
    });
  }

  @override
  void dispose() {
    _focusNode.dispose();
    for (final c in _transformControllers) {
      c.dispose();
    }
    super.dispose();
  }

  void _resetZoom() {
    _isPropagatingTransform = true;
    try {
      for (final c in _transformControllers) {
        c.value = Matrix4.identity();
      }
    } finally {
      _isPropagatingTransform = false;
    }
  }

  GenerationSession? _findSession() {
    return widget.controller.findSessionById(widget.sessionId);
  }

  Future<void> _exportSession(
    GenerationSession session, {
    required bool pickedOnly,
  }) async {
    if (_isExporting) return;
    if (pickedOnly && session.pickedCount == 0) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('採用ステータスの画像がありません。')),
      );
      return;
    }
    if (!pickedOnly && session.images.isEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('エクスポート対象の画像がありません。')),
      );
      return;
    }
    setState(() => _isExporting = true);
    try {
      final dirUri = await FilePicker.pickDirectory(
        dialogTitle: pickedOnly ? '採用画像の出力先フォルダを選択' : '全画像の出力先フォルダを選択',
      );
      if (!mounted || dirUri == null) return;
      final latestSession = _findSession();
      if (latestSession == null) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('対象のセッションは既に削除されています。')),
        );
        return;
      }
      if (pickedOnly && latestSession.pickedCount == 0) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('採用ステータスの画像がありません。')),
        );
        return;
      }

      final int count;
      final String destinationLabel;
      if (dirUri.isScheme('file')) {
        final dirPath = dirUri.toFilePath();
        if (dirPath.isEmpty) return;
        count = await widget.controller.exportSession(
          session: latestSession,
          targetDirectoryPath: dirPath,
          pickedOnly: pickedOnly,
        );
        destinationLabel = dirPath;
      } else if (dirUri.isScheme('content')) {
        count = await widget.controller.exportSessionToSaf(
          session: latestSession,
          treeUri: dirUri,
          pickedOnly: pickedOnly,
        );
        destinationLabel = '選択したフォルダ';
      } else {
        if (!mounted) return;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('未対応の出力先スキームです: ${dirUri.scheme}'),
          ),
        );
        return;
      }

      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            count > 0
                ? '$count 枚の画像とメタデータを書き出しました ($destinationLabel)'
                : '対象の画像がありませんでした。',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text('エクスポートに失敗しました: $e')));
    } finally {
      if (mounted) {
        setState(() => _isExporting = false);
        _focusNode.requestFocus();
      } else {
        _isExporting = false;
      }
    }
  }

  Future<void> _editNote(GeneratedImageRecord record) async {
    try {
      final saved = await showDialog<String>(
        context: context,
        builder: (context) => _NoteEditDialog(
          paneIndex: record.paneIndex,
          initialNote: record.note,
        ),
      );
      if (saved != null && mounted) {
        await runGuardedUiAction(
          context,
          () => widget.controller.updateImageReview(
            imageId: record.id,
            note: saved,
          ),
          errorPrefix: 'メモの保存に失敗しました',
        );
      }
    } finally {
      if (mounted) {
        _focusNode.requestFocus();
      }
    }
  }

  void _handleAddToReference(GeneratedImageRecord record) {
    final result = widget.controller.addGeneratedImageToReferences(record);
    final msg = switch (result) {
      AddToReferenceResult.added =>
        '参照画像に追加しました（${widget.controller.referenceImages.length}/14枚）。',
      AddToReferenceResult.duplicate => 'この画像は既に参照画像に追加されています。',
      AddToReferenceResult.limitReached => '参照画像は最大14枚までです。',
      AddToReferenceResult.missingFile => '元画像ファイルが見つかりませんでした。',
    };
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _handleCopyOrShare(
    GeneratedImageRecord record, {
    String? promptText,
  }) async {
    final usesShare = widget.controller.imagePlatformActions.usesShareSheet;
    await runGuardedUiAction(
      context,
      () async {
        await widget.controller.copyOrShareGeneratedImage(
          record,
          promptText: promptText,
        );
        if (!usesShare && mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('画像をクリップボードにコピーしました。')),
          );
        }
      },
      errorPrefix: usesShare ? '画像の共有に失敗しました' : 'クリップボードへのコピーに失敗しました',
    );
  }

  Future<void> _restoreToWorkspace(GenerationSession session) async {
    await runGuardedUiAction(
      context,
      () async {
        final result = await widget.controller.restoreSessionToWorkspace(
          session,
        );
        if (!mounted) return;
        if (result == null) {
          final notice = widget.controller.lastGlobalNotice;
          if (notice != null && notice.isNotEmpty) {
            ScaffoldMessenger.maybeOf(
              context,
            )?.showSnackBar(SnackBar(content: Text(notice)));
          }
          return;
        }
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text(result.message)));
        if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      },
      errorPrefix: 'ワークスペースへの復元に失敗しました',
    );
  }

  void _handleKeyEvent(KeyEvent event, List<GeneratedImageRecord> images) {
    if (event is! KeyDownEvent) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    final hardware = HardwareKeyboard.instance;
    if (hardware.isControlPressed ||
        hardware.isAltPressed ||
        hardware.isMetaPressed) {
      return;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.keyZ) {
      _resetZoom();
      return;
    }
    if (key == LogicalKeyboardKey.keyS) {
      _toggleSyncZoom();
      return;
    }
    final digitIndex = switch (key) {
      LogicalKeyboardKey.digit1 || LogicalKeyboardKey.numpad1 => 0,
      LogicalKeyboardKey.digit2 || LogicalKeyboardKey.numpad2 => 1,
      LogicalKeyboardKey.digit3 || LogicalKeyboardKey.numpad3 => 2,
      LogicalKeyboardKey.digit4 || LogicalKeyboardKey.numpad4 => 3,
      _ => -1,
    };
    if (digitIndex >= 0 && digitIndex < images.length) {
      final target = images[digitIndex];
      runGuardedUiAction(
        context,
        () => widget.controller.updateImageReview(
          imageId: target.id,
          status: target.status == ReviewStatus.picked
              ? ReviewStatus.unreviewed
              : ReviewStatus.picked,
        ),
        errorPrefix: '採用状態の更新に失敗しました',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final session = _findSession();
        if (session == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('精査ビュー')),
            body: Center(
              child: _isLoadingSession
                  ? const CircularProgressIndicator()
                  : const Text('セッションが見つかりません。'),
            ),
          );
        }

        final images = session.images;
        final theme = Theme.of(context);

        return KeyboardListener(
          focusNode: _focusNode,
          autofocus: true,
          onKeyEvent: (event) => _handleKeyEvent(event, images),
          child: Scaffold(
            appBar: AppBar(
              title: Text(
                session.prompt.isEmpty ? '生成バッチ精査' : session.prompt,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              actions: [
                IconButton(
                  tooltip: 'ワークスペースへ復元',
                  icon: const Icon(Icons.settings_backup_restore),
                  onPressed: () => _restoreToWorkspace(session),
                ),
                IconButton(
                  tooltip: 'ズームをリセット (Z)',
                  icon: const Icon(Icons.center_focus_strong),
                  onPressed: _resetZoom,
                ),
                PopupMenuButton<String>(
                  tooltip: 'エクスポート',
                  enabled: !_isExporting,
                  icon: _isExporting
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.file_download_outlined),
                  onSelected: (value) {
                    if (value == 'picked') {
                      _exportSession(session, pickedOnly: true);
                    } else if (value == 'all') {
                      _exportSession(session, pickedOnly: false);
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'picked',
                      child: Text('採用画像のみ書き出し (${session.pickedCount}枚)'),
                    ),
                    PopupMenuItem(
                      value: 'all',
                      child: Text('バッチ全画像を書き出し (${images.length}枚)'),
                    ),
                  ],
                ),
              ],
            ),
            body: Column(
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  color: theme.colorScheme.surfaceContainerLow,
                  child: Wrap(
                    spacing: 10,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      SegmentedButton<CompareViewMode>(
                        segments: const [
                          ButtonSegment(
                            value: CompareViewMode.quad,
                            icon: Icon(Icons.grid_view, size: 16),
                            label: Text('4枚'),
                          ),
                          ButtonSegment(
                            value: CompareViewMode.sideBySide,
                            icon: Icon(Icons.compare, size: 16),
                            label: Text('A/B'),
                          ),
                          ButtonSegment(
                            value: CompareViewMode.single,
                            icon: Icon(Icons.crop_square, size: 16),
                            label: Text('単体'),
                          ),
                        ],
                        selected: {_viewMode},
                        onSelectionChanged: (s) =>
                            setState(() => _viewMode = s.first),
                      ),
                      FilterChip(
                        label: const Text('同期ズーム'),
                        selected: _syncZoom,
                        onSelected: (_) => _toggleSyncZoom(),
                      ),
                      Chip(
                        label: Text(session.sourceMode.label),
                        visualDensity: VisualDensity.compact,
                      ),
                      Text(
                        'モデル: ${session.modelId}',
                        style: theme.textTheme.labelMedium,
                      ),
                      Text(
                        '採用: ${session.pickedCount}/${images.length}',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: Colors.green,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        'ショートカット: [1-4] 採用切替 / [Z] ズーム解除 / [S] 同期切替',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.outline,
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: images.isEmpty
                      ? const Center(child: Text('このセッションにはまだ画像がありません。'))
                      : _buildComparisonBody(images),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildComparisonBody(List<GeneratedImageRecord> images) {
    switch (_viewMode) {
      case CompareViewMode.quad:
        final displayList = images.take(4).toList();
        return Column(
          children: [
            if (images.length > 4)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '先頭4枚を表示中（全${images.length}枚:「A/B」「単体」タブですべて確認できます）',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.outline,
                    ),
                  ),
                ),
              ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final cols = displayList.length == 1 ? 1 : 2;
                    final aspectRatio = computeResponsiveGridAspectRatio(
                      constraints: constraints,
                      itemCount: displayList.length,
                      crossAxisCount: cols,
                    );
                    return GridView.builder(
                      physics: const ClampingScrollPhysics(),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: cols,
                        crossAxisSpacing: 8,
                        mainAxisSpacing: 8,
                        childAspectRatio: aspectRatio,
                      ),
                      itemCount: displayList.length,
                      itemBuilder: (context, idx) => _buildInspectTile(
                        record: displayList[idx],
                        transformController: _transformControllers[idx],
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        );

      case CompareViewMode.sideBySide:
        final idxA = _compareIndexA.clamp(0, images.length - 1);
        final idxB = _compareIndexB.clamp(0, images.length - 1);
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Wrap(
                spacing: 16,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('左 (A): '),
                      DropdownButton<int>(
                        value: idxA,
                        items: List.generate(
                          images.length,
                          (i) => DropdownMenuItem(
                            value: i,
                            child: Text(
                              '画面 ${images[i].paneIndex + 1} (#${i + 1})',
                            ),
                          ),
                        ),
                        onChanged: (v) {
                          if (v != null) setState(() => _compareIndexA = v);
                        },
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('右 (B): '),
                      DropdownButton<int>(
                        value: idxB,
                        items: List.generate(
                          images.length,
                          (i) => DropdownMenuItem(
                            value: i,
                            child: Text(
                              '画面 ${images[i].paneIndex + 1} (#${i + 1})',
                            ),
                          ),
                        ),
                        onChanged: (v) {
                          if (v != null) setState(() => _compareIndexB = v);
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Row(
                  children: [
                    Expanded(
                      child: _buildInspectTile(
                        record: images[idxA],
                        transformController: _transformControllers[0],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _buildInspectTile(
                        record: images[idxB],
                        transformController: _transformControllers[1],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );

      case CompareViewMode.single:
        final idx = _selectedSingleIndex.clamp(0, images.length - 1);
        return Column(
          children: [
            SizedBox(
              height: 44,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                itemCount: images.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, i) => ChoiceChip(
                  label: Text(
                    '画面 ${images[i].paneIndex + 1} (${images[i].status.label})',
                  ),
                  selected: idx == i,
                  onSelected: (_) => setState(() => _selectedSingleIndex = i),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: _buildInspectTile(
                  record: images[idx],
                  transformController: _transformControllers[0],
                ),
              ),
            ),
          ],
        );
    }
  }

  Widget _buildInspectTile({
    required GeneratedImageRecord record,
    required TransformationController transformController,
  }) {
    final theme = Theme.of(context);
    Color borderColor = theme.dividerColor;
    if (record.status == ReviewStatus.picked) {
      borderColor = Colors.green;
    } else if (record.status == ReviewStatus.rejected) {
      borderColor = theme.colorScheme.error;
    }

    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLowest,
        border: Border.all(color: borderColor, width: 2),
        borderRadius: BorderRadius.circular(10),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            color: theme.colorScheme.surfaceContainerHighest,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final compactActions = constraints.maxWidth < 280;
                final foldUtilityActions =
                    !compactActions && constraints.maxWidth < 360;
                final durationSuffix = record.durationMs == null
                    ? ''
                    : ' ・ ${(record.durationMs! / 1000).toStringAsFixed(1)}s';
                return Row(
                  children: [
                    Expanded(
                      child: Text(
                        '画面 ${record.paneIndex + 1}$durationSuffix',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    ReviewActionButtons(
                      record: record,
                      compact: compactActions,
                      foldUtilityActions: foldUtilityActions,
                      usesShareSheet: widget
                          .controller
                          .imagePlatformActions
                          .usesShareSheet,
                      onTogglePicked: () => runGuardedUiAction(
                        context,
                        () => widget.controller.updateImageReview(
                          imageId: record.id,
                          status: record.status == ReviewStatus.picked
                              ? ReviewStatus.unreviewed
                              : ReviewStatus.picked,
                        ),
                        errorPrefix: '採用状態の更新に失敗しました',
                      ),
                      onToggleRejected: () => runGuardedUiAction(
                        context,
                        () => widget.controller.updateImageReview(
                          imageId: record.id,
                          status: record.status == ReviewStatus.rejected
                              ? ReviewStatus.unreviewed
                              : ReviewStatus.rejected,
                        ),
                        errorPrefix: '却下状態の更新に失敗しました',
                      ),
                      onToggleFavorite: () => runGuardedUiAction(
                        context,
                        () => widget.controller.updateImageReview(
                          imageId: record.id,
                          isFavorite: !record.isFavorite,
                        ),
                        errorPrefix: 'お気に入り更新に失敗しました',
                      ),
                      onEditNote: () => _editNote(record),
                      onAddToReference: () => _handleAddToReference(record),
                      onCopyOrShare: () => _handleCopyOrShare(record),
                    ),
                  ],
                );
              },
            ),
          ),
          Expanded(
            child: InteractiveViewer(
              transformationController: transformController,
              minScale: 1.0,
              maxScale: 8.0,
              child: Center(
                child: Image(
                  image: SafeFileImage(File(record.filePath)),
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) =>
                      const Icon(Icons.broken_image, size: 40),
                ),
              ),
            ),
          ),
          if (record.note.isNotEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              color: theme.colorScheme.surfaceContainerLow,
              child: Text(
                record.note,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall,
              ),
            ),
        ],
      ),
    );
  }
}

class _NoteEditDialog extends StatefulWidget {
  const _NoteEditDialog({
    required this.paneIndex,
    required this.initialNote,
  });

  final int paneIndex;
  final String initialNote;

  @override
  State<_NoteEditDialog> createState() => _NoteEditDialogState();
}

class _NoteEditDialogState extends State<_NoteEditDialog> {
  late final TextEditingController _textCtrl;

  @override
  void initState() {
    super.initState();
    _textCtrl = TextEditingController(text: widget.initialNote);
  }

  @override
  void dispose() {
    _textCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('画面 ${widget.paneIndex + 1} の精査メモ'),
      content: TextField(
        controller: _textCtrl,
        maxLines: 4,
        decoration: const InputDecoration(
          hintText: '例: 指の描写が自然、ロゴ文字に軽微な崩れあり 等',
          border: OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('キャンセル'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _textCtrl.text.trim()),
          child: const Text('保存'),
        ),
      ],
    );
  }
}
