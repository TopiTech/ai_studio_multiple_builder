import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/generation_models.dart';
import '../services/library_repository.dart';
import 'image_export_actions.dart';
import 'review_action_buttons.dart';
import 'safe_file_image.dart';
import 'ui_helpers.dart';

enum CompareViewMode { quad, sideBySide, single }

enum AbCompareSubMode {
  sideBySide('並列', Icons.view_column),
  wipe('ワイプ', Icons.compare),
  flicker('フリッカー', Icons.flaky);

  const AbCompareSubMode(this.label, this.icon);
  final String label;
  final IconData icon;
}

/// 2K/4K/8K の生成画像を比較画面でもフル解像度デコードしないための上限。
/// ズーム（最大8x）でもある程度耐えられるよう一覧サムネイルより大きめに取る。
const int _compareImageCacheWidth = 1600;

ImageProvider<Object> _compareImageProvider(String filePath) {
  return SafeFileImage.thumbnail(
    File(filePath),
    cacheWidth: _compareImageCacheWidth,
  );
}

class _WipeRightClipper extends CustomClipper<Rect> {
  const _WipeRightClipper(this.fraction);

  final double fraction;

  @override
  Rect getClip(Size size) {
    final left = (size.width * fraction).clamp(0.0, size.width);
    return Rect.fromLTRB(left, 0, size.width, size.height);
  }

  @override
  bool shouldReclip(covariant _WipeRightClipper oldClipper) =>
      oldClipper.fraction != fraction;
}

class SynchronizedCompareView extends StatefulWidget {
  const SynchronizedCompareView({
    super.key,
    required this.sessionId,
    required this.controller,
    this.pickDirectoryOverride,
    this.safWriterOverride,
  });

  final String sessionId;
  final WorkspaceController controller;
  final PickDirectoryCallback? pickDirectoryOverride;
  final SafFileWriter? safWriterOverride;

  @override
  State<SynchronizedCompareView> createState() =>
      _SynchronizedCompareViewState();
}

class _SynchronizedCompareViewState extends State<SynchronizedCompareView> {
  final FocusNode _focusNode = FocusNode();
  bool _syncZoom = true;
  CompareViewMode _viewMode = CompareViewMode.quad;
  AbCompareSubMode _abSubMode = AbCompareSubMode.sideBySide;
  double _wipeFraction = 0.5;
  bool _flickerToggledB = false;
  bool _flickerSpaceHeld = false;
  int _quadPageIndex = 0;
  int _selectedSingleIndex = 0;
  String? _selectedSingleImageId;
  int _compareIndexA = 0;
  String? _compareImageIdA;
  int _compareIndexB = 1;
  String? _compareImageIdB;

  final List<TransformationController> _transformControllers = List.generate(
    4,
    (_) => TransformationController(),
  );
  bool _isPropagatingTransform = false;
  int _lastInteractedPaneIndex = 0;
  bool _isLoadingSession = false;
  int _loadSeq = 0;
  bool _isExporting = false;
  bool _isRestoring = false;
  bool _isCopyingOrSharing = false;
  final Set<String> _pendingReviewIds = <String>{};

  @override
  void initState() {
    super.initState();
    for (var i = 0; i < _transformControllers.length; i++) {
      final sourceIndex = i;
      _transformControllers[i].addListener(() {
        if (_isPropagatingTransform) return;
        _lastInteractedPaneIndex = sourceIndex;
        if (!_syncZoom) return;
        _propagateTransformFrom(sourceIndex);
      });
    }
    _focusNode.addListener(_onFocusChanged);
    _loadSessionIfNeeded();
  }

  void _onFocusChanged() {
    if (!_focusNode.hasFocus && _flickerSpaceHeld && mounted) {
      setState(() => _flickerSpaceHeld = false);
    }
  }

  @override
  void didUpdateWidget(covariant SynchronizedCompareView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId != widget.sessionId ||
        !identical(oldWidget.controller, widget.controller)) {
      if (!identical(oldWidget.controller, widget.controller)) {
        _isExporting = false;
        _isRestoring = false;
        _isCopyingOrSharing = false;
        _pendingReviewIds.clear();
      }
      if (oldWidget.sessionId != widget.sessionId) {
        _resetZoom();
        _lastInteractedPaneIndex = 0;
        _quadPageIndex = 0;
        _selectedSingleIndex = 0;
        _selectedSingleImageId = null;
        _compareIndexA = 0;
        _compareImageIdA = null;
        _compareIndexB = 1;
        _compareImageIdB = null;
        _wipeFraction = 0.5;
        _flickerToggledB = false;
        _flickerSpaceHeld = false;
      }
      _loadSessionIfNeeded();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _requestCompareFocus();
      });
    }
  }

  void _loadSessionIfNeeded() {
    final seq = ++_loadSeq;
    if (widget.controller.findSessionById(widget.sessionId) == null) {
      _isLoadingSession = true;
      safeUnawaited(_loadSessionAsync(seq));
    } else {
      _isLoadingSession = false;
    }
  }

  Future<void> _loadSessionAsync(int seq) async {
    try {
      await widget.controller.loadSessionById(widget.sessionId);
    } catch (e) {
      if (mounted && seq == _loadSeq) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text('セッションの読み込みに失敗しました: $e')));
      }
    } finally {
      if (mounted && seq == _loadSeq) {
        setState(() => _isLoadingSession = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _requestCompareFocus();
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

  void _requestCompareFocus() {
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) {
      _focusNode.requestFocus();
    }
  }

  int _resolveImageIndex(
    List<GeneratedImageRecord> images, {
    required String? imageId,
    required int fallbackIndex,
  }) {
    if (imageId != null) {
      final found = images.indexWhere((img) => img.id == imageId);
      if (found >= 0) return found;
    }
    return fallbackIndex.clamp(0, images.length - 1);
  }

  Future<void> _updateCompareReview(
    GeneratedImageRecord record, {
    ReviewStatus? toggleStatus,
    bool toggleFavorite = false,
    required String errorPrefix,
  }) async {
    final recordId = record.id;
    if (_pendingReviewIds.contains(recordId)) {
      _requestCompareFocus();
      return;
    }
    final targetController = widget.controller;
    final latestSession = targetController.findSessionById(widget.sessionId);
    final latestRecord = latestSession?.images
        .where((img) => img.id == recordId)
        .firstOrNull;
    final base = latestRecord ?? record;
    final nextStatus = toggleStatus == null
        ? null
        : (base.status == toggleStatus
              ? ReviewStatus.unreviewed
              : toggleStatus);
    final nextFavorite = toggleFavorite ? !base.isFavorite : null;

    _pendingReviewIds.add(recordId);
    try {
      await runGuardedUiAction(
        context,
        () => targetController.updateImageReview(
          imageId: recordId,
          status: nextStatus,
          isFavorite: nextFavorite,
        ),
        errorPrefix: errorPrefix,
      );
    } finally {
      if (identical(widget.controller, targetController)) {
        _pendingReviewIds.remove(recordId);
      }
      _requestCompareFocus();
    }
  }

  ReviewActionButtons _buildReviewButtons(
    GeneratedImageRecord record, {
    bool compact = false,
    bool foldUtilityActions = false,
  }) {
    return ReviewActionButtons(
      record: record,
      compact: compact,
      foldUtilityActions: foldUtilityActions,
      usesShareSheet: widget.controller.imagePlatformActions.usesShareSheet,
      onTogglePicked: () => safeUnawaited(
        _updateCompareReview(
          record,
          toggleStatus: ReviewStatus.picked,
          errorPrefix: '採用状態の更新に失敗しました',
        ),
      ),
      onToggleRejected: () => safeUnawaited(
        _updateCompareReview(
          record,
          toggleStatus: ReviewStatus.rejected,
          errorPrefix: '却下状態の更新に失敗しました',
        ),
      ),
      onToggleFavorite: () => safeUnawaited(
        _updateCompareReview(
          record,
          toggleFavorite: true,
          errorPrefix: 'お気に入り更新に失敗しました',
        ),
      ),
      onEditNote: () => _editNote(record),
      onAddToReference: () => _handleAddToReference(record),
      onCopyOrShare: () => _handleCopyOrShare(record),
      onDownload: _isExporting
          ? null
          : () => safeUnawaited(_downloadSingle(record)),
    );
  }

  void _toggleSyncZoom() {
    setState(() {
      _syncZoom = !_syncZoom;
      if (_syncZoom) {
        final sourceIndex = _lastInteractedPaneIndex.clamp(
          0,
          _transformControllers.length - 1,
        );
        _propagateTransformFrom(sourceIndex);
      }
    });
    _requestCompareFocus();
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChanged);
    _focusNode.dispose();
    for (final c in _transformControllers) {
      c.dispose();
    }
    super.dispose();
  }

  void _resetZoom({bool restoreFocus = false}) {
    _isPropagatingTransform = true;
    try {
      for (final c in _transformControllers) {
        c.value = Matrix4.identity();
      }
    } finally {
      _isPropagatingTransform = false;
    }
    if (restoreFocus) {
      _requestCompareFocus();
    }
  }

  GenerationSession? _findSession() {
    return widget.controller.findSessionById(widget.sessionId);
  }

  Future<void> _downloadSingle(GeneratedImageRecord record) async {
    if (_isExporting) return;
    final targetController = widget.controller;
    setState(() => _isExporting = true);
    try {
      await saveSingleGeneratedImage(context, targetController, record);
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isExporting = false);
          _requestCompareFocus();
        }
      } else {
        _isExporting = false;
      }
    }
  }

  Future<void> _exportSession(
    GenerationSession session, {
    required bool pickedOnly,
  }) async {
    if (_isExporting) return;
    final targetController = widget.controller;
    setState(() => _isExporting = true);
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
          setState(() => _isExporting = false);
          _requestCompareFocus();
        }
      } else {
        _isExporting = false;
      }
    }
  }

  Future<void> _editNote(GeneratedImageRecord record) async {
    final targetController = widget.controller;
    try {
      final saved = await showDialog<String>(
        context: context,
        builder: (context) => _NoteEditDialog(
          paneIndex: record.paneIndex,
          initialNote: record.note,
        ),
      );
      if (saved != null &&
          mounted &&
          identical(widget.controller, targetController)) {
        await runGuardedUiAction(
          context,
          () => targetController.updateImageReview(
            imageId: record.id,
            note: saved,
          ),
          errorPrefix: 'メモの保存に失敗しました',
        );
      }
    } finally {
      _requestCompareFocus();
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
      AddToReferenceResult.busy =>
        widget.controller.lastGlobalNotice ?? '生成中は参照画像を追加できません。',
    };
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(msg)));
    _requestCompareFocus();
  }

  Future<void> _handleCopyOrShare(
    GeneratedImageRecord record, {
    String? promptText,
  }) async {
    if (_isCopyingOrSharing) return;
    final targetController = widget.controller;
    final resolvedPrompt =
        promptText ?? targetController.findSessionById(widget.sessionId)?.prompt;
    final usesShare = targetController.imagePlatformActions.usesShareSheet;
    _isCopyingOrSharing = true;
    try {
      await runGuardedUiAction(context, () async {
        await targetController.copyOrShareGeneratedImage(
          record,
          promptText: resolvedPrompt,
        );
        if (!usesShare && mounted) {
          ScaffoldMessenger.maybeOf(
            context,
          )?.showSnackBar(const SnackBar(content: Text('画像をクリップボードにコピーしました。')));
        }
      }, errorPrefix: usesShare ? '画像の共有に失敗しました' : 'クリップボードへのコピーに失敗しました');
    } finally {
      if (identical(widget.controller, targetController)) {
        _isCopyingOrSharing = false;
      }
      _requestCompareFocus();
    }
  }

  Future<void> _restoreToWorkspace(GenerationSession session) async {
    if (_isRestoring) return;
    final targetController = widget.controller;
    final prevNotice = targetController.lastGlobalNotice;
    setState(() => _isRestoring = true);
    try {
      await runGuardedUiAction(context, () async {
        final result = await targetController.restoreSessionToWorkspace(
          session,
        );
        if (!mounted || !identical(widget.controller, targetController)) return;
        if (result == null) {
          final notice = targetController.lastGlobalNotice;
          if (notice != null && notice.isNotEmpty && notice != prevNotice) {
            ScaffoldMessenger.maybeOf(context)
                ?.showSnackBar(SnackBar(content: Text(notice)));
          }
          return;
        }
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(result.message)));
        final route = ModalRoute.of(context);
        if ((route?.isCurrent ?? false) && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      }, errorPrefix: 'ワークスペースへの復元に失敗しました');
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isRestoring = false);
        }
      } else {
        _isRestoring = false;
      }
    }
  }

  int _quadPageCount(int totalImages) =>
      totalImages <= 0 ? 1 : ((totalImages + 3) ~/ 4);

  void _setQuadPage(int nextPage, int pageCount) {
    final clamped = nextPage.clamp(0, pageCount - 1);
    if (clamped == _quadPageIndex) {
      _requestCompareFocus();
      return;
    }
    setState(() => _quadPageIndex = clamped);
    _requestCompareFocus();
  }

  bool get _isFlickerShowingB =>
      _flickerSpaceHeld ? !_flickerToggledB : _flickerToggledB;

  void _handleKeyEvent(KeyEvent event, List<GeneratedImageRecord> images) {
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.space &&
        event is KeyUpEvent &&
        _flickerSpaceHeld) {
      setState(() => _flickerSpaceHeld = false);
      return;
    }
    if (ModalRoute.of(context)?.isCurrent != true) return;

    final hardware = HardwareKeyboard.instance;
    final hasModifier =
        hardware.isControlPressed ||
        hardware.isAltPressed ||
        hardware.isMetaPressed;

    if (_viewMode == CompareViewMode.sideBySide &&
        _abSubMode == AbCompareSubMode.flicker &&
        key == LogicalKeyboardKey.space) {
      if (event is KeyDownEvent && !hasModifier && !_flickerSpaceHeld) {
        setState(() => _flickerSpaceHeld = true);
      }
      return;
    }

    if (event is! KeyDownEvent) return;
    if (hasModifier) {
      return;
    }

    if (key == LogicalKeyboardKey.keyZ) {
      _resetZoom(restoreFocus: true);
      return;
    }
    if (key == LogicalKeyboardKey.keyS) {
      _toggleSyncZoom();
      return;
    }

    final pageCount = _quadPageCount(images.length);
    final safePage = _quadPageIndex.clamp(0, pageCount - 1);
    if (_viewMode == CompareViewMode.quad && pageCount > 1) {
      if (key == LogicalKeyboardKey.bracketLeft || event.character == '[') {
        _setQuadPage(safePage - 1, pageCount);
        return;
      }
      if (key == LogicalKeyboardKey.bracketRight || event.character == ']') {
        _setQuadPage(safePage + 1, pageCount);
        return;
      }
    }

    final digitIndex = switch (key) {
      LogicalKeyboardKey.digit1 || LogicalKeyboardKey.numpad1 => 0,
      LogicalKeyboardKey.digit2 || LogicalKeyboardKey.numpad2 => 1,
      LogicalKeyboardKey.digit3 || LogicalKeyboardKey.numpad3 => 2,
      LogicalKeyboardKey.digit4 || LogicalKeyboardKey.numpad4 => 3,
      _ => -1,
    };
    if (digitIndex < 0 || images.isEmpty) return;

    GeneratedImageRecord? target;
    switch (_viewMode) {
      case CompareViewMode.quad:
        final pageStart = safePage * 4;
        final targetIndex = pageStart + digitIndex;
        if (targetIndex < images.length) {
          target = images[targetIndex];
        }
      case CompareViewMode.sideBySide:
        if (digitIndex == 0) {
          target = images[_resolveImageIndex(
            images,
            imageId: _compareImageIdA,
            fallbackIndex: _compareIndexA,
          )];
        } else if (digitIndex == 1) {
          target = images[_resolveImageIndex(
            images,
            imageId: _compareImageIdB,
            fallbackIndex: _compareIndexB,
          )];
        }
      case CompareViewMode.single:
        if (digitIndex == 0) {
          target = images[_resolveImageIndex(
            images,
            imageId: _selectedSingleImageId,
            fallbackIndex: _selectedSingleIndex,
          )];
        }
    }

    if (target != null) {
      final resolved = target;
      safeUnawaited(
        _updateCompareReview(
          resolved,
          toggleStatus: ReviewStatus.picked,
          errorPrefix: '採用状態の更新に失敗しました',
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller.library,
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
        final shortcutHint = switch (_viewMode) {
          CompareViewMode.quad =>
            images.length > 4
                ? 'ショートカット: [1-4] 表示ページ採用切替 / [[] 前へ / []] 次へ / [Z] ズーム解除 / [S] 同期切替'
                : 'ショートカット: [1-4] 採用切替 / [Z] ズーム解除 / [S] 同期切替',
          CompareViewMode.sideBySide =>
            _abSubMode == AbCompareSubMode.flicker
                ? 'ショートカット: [Space長押し/タップ] A/B切替 / [Z] ズーム解除 / [1-2] 採用切替'
                : 'ショートカット: [1-2] A/B採用切替 / [Z] ズーム解除 / [S] 同期切替',
          CompareViewMode.single => 'ショートカット: [1] 採用切替 / [Z] ズーム解除',
        };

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
                  onPressed: _isRestoring
                      ? null
                      : () => _restoreToWorkspace(session),
                ),
                IconButton(
                  tooltip: 'ズームをリセット (Z)',
                  icon: const Icon(Icons.center_focus_strong),
                  onPressed: () => _resetZoom(restoreFocus: true),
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
                    if (value == 'single' && images.isNotEmpty) {
                      final idx = _viewMode == CompareViewMode.single
                          ? _resolveImageIndex(
                              images,
                              imageId: _selectedSingleImageId,
                              fallbackIndex: _selectedSingleIndex,
                            )
                          : (_viewMode == CompareViewMode.sideBySide
                                ? (_abSubMode == AbCompareSubMode.flicker &&
                                          _isFlickerShowingB
                                      ? _resolveImageIndex(
                                          images,
                                          imageId: _compareImageIdB,
                                          fallbackIndex: _compareIndexB,
                                        )
                                      : _resolveImageIndex(
                                          images,
                                          imageId: _compareImageIdA,
                                          fallbackIndex: _compareIndexA,
                                        ))
                                : (_quadPageIndex.clamp(
                                        0,
                                        _quadPageCount(images.length) - 1,
                                      ) *
                                      4)
                                      .clamp(0, images.length - 1));
                      safeUnawaited(_downloadSingle(images[idx]));
                    } else if (value == 'picked') {
                      _exportSession(session, pickedOnly: true);
                    } else if (value == 'all') {
                      _exportSession(session, pickedOnly: false);
                    }
                  },
                  itemBuilder: (_) => [
                    if (images.isNotEmpty)
                      PopupMenuItem(
                        value: 'single',
                        child: Text(
                          images.length == 1
                              ? 'この画像をダウンロード (1枚)'
                              : '表示中の1枚をダウンロード',
                        ),
                      ),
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
                        onSelectionChanged: (s) {
                          if (_viewMode != s.first) {
                            _resetZoom();
                            _lastInteractedPaneIndex = 0;
                          }
                          setState(() {
                            _viewMode = s.first;
                            _flickerSpaceHeld = false;
                          });
                          _requestCompareFocus();
                        },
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
                          color: theme.brightness == Brightness.dark
                              ? Colors.green.shade400
                              : Colors.green.shade800,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        shortcutHint,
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
        final pageCount = _quadPageCount(images.length);
        final safePage = _quadPageIndex.clamp(0, pageCount - 1);
        final startIdx = safePage * 4;
        final endIdx = min(startIdx + 4, images.length);
        final displayList = images.sublist(startIdx, endIdx);
        return Column(
          children: [
            if (images.length > 4)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    IconButton.outlined(
                      tooltip: '前のページ ([)',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.chevron_left),
                      onPressed: safePage > 0
                          ? () => _setQuadPage(safePage - 1, pageCount)
                          : null,
                    ),
                    Text(
                      'ページ ${safePage + 1} / $pageCount（全${images.length}枚・${startIdx + 1}〜$endIdx枚目を表示中）',
                      style: Theme.of(context).textTheme.labelMedium
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    IconButton.outlined(
                      tooltip: '次のページ (])',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.chevron_right),
                      onPressed: safePage < pageCount - 1
                          ? () => _setQuadPage(safePage + 1, pageCount)
                          : null,
                    ),
                  ],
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
                        badgePrefix: '[${idx + 1}] ',
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        );

      case CompareViewMode.sideBySide:
        final idxA = _resolveImageIndex(
          images,
          imageId: _compareImageIdA,
          fallbackIndex: _compareIndexA,
        );
        final idxB = _resolveImageIndex(
          images,
          imageId: _compareImageIdB,
          fallbackIndex: _compareIndexB,
        );
        final recordA = images[idxA];
        final recordB = images[idxB];
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Wrap(
                spacing: 12,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SegmentedButton<AbCompareSubMode>(
                    showSelectedIcon: false,
                    style: SegmentedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    segments: [
                      for (final mode in AbCompareSubMode.values)
                        ButtonSegment(
                          value: mode,
                          icon: Icon(mode.icon, size: 15),
                          label: Text(mode.label),
                        ),
                    ],
                    selected: {_abSubMode},
                    onSelectionChanged: (s) {
                      if (_abSubMode != s.first) {
                        _resetZoom();
                        _lastInteractedPaneIndex = 0;
                      }
                      setState(() {
                        _abSubMode = s.first;
                        _flickerSpaceHeld = false;
                      });
                      _requestCompareFocus();
                    },
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('A: '),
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
                          if (v != null) {
                            setState(() {
                              _compareIndexA = v;
                              _compareImageIdA = images[v].id;
                            });
                          }
                          _requestCompareFocus();
                        },
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('B: '),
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
                          if (v != null) {
                            setState(() {
                              _compareIndexB = v;
                              _compareImageIdB = images[v].id;
                            });
                          }
                          _requestCompareFocus();
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Expanded(
              child: switch (_abSubMode) {
                AbCompareSubMode.sideBySide => Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(
                    children: [
                      Expanded(
                        child: _buildInspectTile(
                          record: recordA,
                          transformController: _transformControllers[0],
                          badgePrefix: 'A: ',
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _buildInspectTile(
                          record: recordB,
                          transformController: _transformControllers[1],
                          badgePrefix: 'B: ',
                        ),
                      ),
                    ],
                  ),
                ),
                AbCompareSubMode.wipe => _buildWipeComparison(
                  recordA: recordA,
                  recordB: recordB,
                ),
                AbCompareSubMode.flicker => _buildFlickerComparison(
                  recordA: recordA,
                  recordB: recordB,
                ),
              },
            ),
          ],
        );

      case CompareViewMode.single:
        final idx = _resolveImageIndex(
          images,
          imageId: _selectedSingleImageId,
          fallbackIndex: _selectedSingleIndex,
        );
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
                  onSelected: (_) {
                    setState(() {
                      _selectedSingleIndex = i;
                      _selectedSingleImageId = images[i].id;
                    });
                    _requestCompareFocus();
                  },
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

  Widget _buildWipeComparison({
    required GeneratedImageRecord recordA,
    required GeneratedImageRecord recordB,
  }) {
    final theme = Theme.of(context);
    return Column(
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
            child: Container(
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerLowest,
                border: Border.all(color: theme.dividerColor, width: 1.5),
                borderRadius: BorderRadius.circular(10),
              ),
              clipBehavior: Clip.antiAlias,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth;
                  final safeWidth = width.isFinite && width > 0 ? width : 0.0;
                  final splitX = (safeWidth * _wipeFraction).clamp(
                    0.0,
                    safeWidth,
                  );
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      InteractiveViewer(
                        key: ValueKey('wipe_viewer_a_${recordA.id}'),
                        transformationController: _transformControllers[0],
                        minScale: 1.0,
                        maxScale: 8.0,
                        child: SizedBox.expand(
                          child: Center(
                            child: Image(
                              image: _compareImageProvider(recordA.filePath),
                              fit: BoxFit.contain,
                              errorBuilder: (_, _, _) =>
                                  const Icon(Icons.broken_image, size: 40),
                            ),
                          ),
                        ),
                      ),
                      ClipRect(
                        clipper: _WipeRightClipper(_wipeFraction),
                        child: IgnorePointer(
                          child: InteractiveViewer(
                            key: ValueKey('wipe_viewer_b_${recordB.id}'),
                            transformationController: _transformControllers[0],
                            minScale: 1.0,
                            maxScale: 8.0,
                            child: SizedBox.expand(
                              child: Center(
                                child: Image(
                                  image: _compareImageProvider(recordB.filePath),
                                  fit: BoxFit.contain,
                                  errorBuilder: (_, _, _) =>
                                      const Icon(Icons.broken_image, size: 40),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        left: (splitX - 1).clamp(0.0, max(0.0, safeWidth - 2)),
                        top: 0,
                        bottom: 0,
                        width: 2,
                        child: const IgnorePointer(
                          child: ColoredBox(color: Colors.white),
                        ),
                      ),
                      Positioned(
                        left: (splitX - 20).clamp(
                          0.0,
                          max(0.0, safeWidth - 40),
                        ),
                        top: 0,
                        bottom: 0,
                        width: 40,
                        child: Semantics(
                          label: 'ワイプ比較の境界線ハンドル',
                          slider: true,
                          value: '${(_wipeFraction * 100).round()}%',
                          child: GestureDetector(
                            key: const ValueKey('wipe_divider_handle'),
                            behavior: HitTestBehavior.translucent,
                            onHorizontalDragUpdate: (details) {
                              if (!width.isFinite || width <= 0) return;
                              setState(() {
                                _wipeFraction =
                                    ((_wipeFraction * width +
                                                details.delta.dx) /
                                            width)
                                        .clamp(0.0, 1.0);
                              });
                            },
                            onHorizontalDragEnd: (_) => _requestCompareFocus(),
                            child: Center(
                              child: Container(
                                width: 28,
                                height: 44,
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.primary,
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: Colors.white,
                                    width: 2,
                                  ),
                                ),
                                child: Icon(
                                  Icons.compare_arrows,
                                  size: 16,
                                  color: theme.colorScheme.onPrimary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 8,
                        left: 8,
                        child: _OverlayBadge(
                          text: 'A: 画面 ${recordA.paneIndex + 1}',
                        ),
                      ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: _OverlayBadge(
                          text: 'B: 画面 ${recordB.paneIndex + 1}',
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Row(
            children: [
              Text('A', style: theme.textTheme.labelMedium),
              Expanded(
                child: Semantics(
                  label: 'ワイプ比較の位置スライダー',
                  child: Slider(
                    value: _wipeFraction,
                    onChanged: (v) => setState(() => _wipeFraction = v),
                    onChangeEnd: (_) => _requestCompareFocus(),
                  ),
                ),
              ),
              Text('B', style: theme.textTheme.labelMedium),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildFlickerComparison({
    required GeneratedImageRecord recordA,
    required GeneratedImageRecord recordB,
  }) {
    final theme = Theme.of(context);
    final showingB = _isFlickerShowingB;
    final activeRecord = showingB ? recordB : recordA;
    final activeLabel = showingB ? 'B' : 'A';

    return Padding(
      padding: const EdgeInsets.all(8),
      child: Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerLowest,
          border: Border.all(
            color: showingB
                ? theme.colorScheme.secondary
                : theme.colorScheme.primary,
            width: 2,
          ),
          borderRadius: BorderRadius.circular(10),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            Container(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              color: theme.colorScheme.surfaceContainerHighest,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final compactActions = constraints.maxWidth < 440;
                  return Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Chip(
                                visualDensity: VisualDensity.compact,
                                backgroundColor: showingB
                                    ? theme.colorScheme.secondaryContainer
                                    : theme.colorScheme.primaryContainer,
                                label: Text(
                                  '表示中: $activeLabel (画面 ${activeRecord.paneIndex + 1})',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.tonalIcon(
                              onPressed: () {
                                setState(
                                  () => _flickerToggledB = !_flickerToggledB,
                                );
                                _requestCompareFocus();
                              },
                              icon: const Icon(Icons.swap_horiz, size: 16),
                              label: const Text('A/B 切替'),
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 4),
                      _buildReviewButtons(
                        activeRecord,
                        compact: compactActions,
                        foldUtilityActions: true,
                      ),
                    ],
                  );
                },
              ),
            ),
            Expanded(
              child: Semantics(
                button: true,
                label: 'フリッカー表示をA/B切り替え',
                child: GestureDetector(
                  key: const ValueKey('flicker_tap_surface'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    setState(() => _flickerToggledB = !_flickerToggledB);
                    _requestCompareFocus();
                  },
                  child: Stack(
                  fit: StackFit.expand,
                  children: [
                    InteractiveViewer(
                      key: ValueKey(
                        'flicker_viewer_${recordA.id}_${recordB.id}',
                      ),
                      transformationController: _transformControllers[0],
                      minScale: 1.0,
                      maxScale: 8.0,
                      child: SizedBox.expand(
                        child: IndexedStack(
                          index: showingB ? 1 : 0,
                          sizing: StackFit.expand,
                          children: [
                            Center(
                              child: Image(
                                image: _compareImageProvider(recordA.filePath),
                                fit: BoxFit.contain,
                                errorBuilder: (_, _, _) =>
                                    const Icon(Icons.broken_image, size: 40),
                              ),
                            ),
                            Center(
                              child: Image(
                                image: _compareImageProvider(recordB.filePath),
                                fit: BoxFit.contain,
                                errorBuilder: (_, _, _) =>
                                    const Icon(Icons.broken_image, size: 40),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: 10,
                      left: 10,
                      right: 10,
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: _OverlayBadge(
                          text: '画像タップ または スペースキー長押しで A/B 切替（現在: $activeLabel）',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInspectTile({
    required GeneratedImageRecord record,
    required TransformationController transformController,
    String badgePrefix = '',
  }) {
    final theme = Theme.of(context);
    Color borderColor = theme.dividerColor;
    if (record.status == ReviewStatus.picked) {
      borderColor = theme.brightness == Brightness.dark
          ? Colors.green.shade400
          : Colors.green.shade800;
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
                final durationSuffix =
                    (record.durationMs != null && record.durationMs! >= 0)
                    ? ' ・ ${(record.durationMs! / 1000).toStringAsFixed(1)}s'
                    : '';
                return Row(
                  children: [
                    Expanded(
                      child: Text(
                        '$badgePrefix画面 ${record.paneIndex + 1}$durationSuffix',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    _buildReviewButtons(
                      record,
                      compact: compactActions,
                      foldUtilityActions: foldUtilityActions,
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
                  image: _compareImageProvider(record.filePath),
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

class _OverlayBadge extends StatelessWidget {
  const _OverlayBadge({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          text,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _NoteEditDialog extends StatefulWidget {
  const _NoteEditDialog({required this.paneIndex, required this.initialNote});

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
