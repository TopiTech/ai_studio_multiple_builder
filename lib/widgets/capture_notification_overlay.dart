import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../services/library_repository.dart';
import 'image_export_actions.dart';
import 'safe_file_image.dart';

/// Top-right popup notification shown when images are captured from WebView.
///
/// Aggregates bursts of captured images from the active session into a single
/// card with thumbnail preview, direct download/save actions, and a one-tap
/// shortcut to the synchronized compare view.
class CaptureNotificationOverlay extends StatefulWidget {
  const CaptureNotificationOverlay({
    super.key,
    required this.controller,
    required this.onInspectSession,
    this.autoDismissDuration = const Duration(seconds: 8),
    this.pickDirectoryOverride,
    this.safWriterOverride,
    this.applyHorizontalSafeArea = true,
  });

  final WorkspaceController controller;
  final void Function(String sessionId) onInspectSession;
  final Duration autoDismissDuration;
  final PickDirectoryCallback? pickDirectoryOverride;
  final SafFileWriter? safWriterOverride;
  final bool applyHorizontalSafeArea;

  @override
  State<CaptureNotificationOverlay> createState() =>
      _CaptureNotificationOverlayState();
}

class _CaptureNotificationOverlayState
    extends State<CaptureNotificationOverlay> {
  static const int _maxBurstEvents = 20;

  late int _lastHandledSeq;
  final List<CapturedImageEvent> _activeEvents = [];
  bool _visible = false;
  bool _isExporting = false;
  bool _isCurrentRoute = true;
  Timer? _dismissTimer;
  int _appearKey = 0;

  @override
  void initState() {
    super.initState();
    _lastHandledSeq = widget.controller.latestCapturedImage?.seq ?? 0;
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isCurrentRoute = ModalRoute.of(context)?.isCurrent ?? true;
  }

  @override
  void didUpdateWidget(covariant CaptureNotificationOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    _isCurrentRoute = ModalRoute.of(context)?.isCurrent ?? true;
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _dismissTimer?.cancel();
      _dismissTimer = null;
      _activeEvents.clear();
      _visible = false;
      _isExporting = false;
      _lastHandledSeq = widget.controller.latestCapturedImage?.seq ?? 0;
      widget.controller.addListener(_onControllerChanged);
    } else if (oldWidget.autoDismissDuration != widget.autoDismissDuration &&
        _visible &&
        !_isExporting) {
      _scheduleDismissTimer();
    }
  }

  @override
  void dispose() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _scheduleDismissTimer() {
    _dismissTimer?.cancel();
    if (widget.autoDismissDuration <= Duration.zero) return;
    _dismissTimer = Timer(widget.autoDismissDuration, () {
      if (!mounted || _isExporting) return;
      _dismiss();
    });
  }

  void _dismiss() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    if (!mounted) return;
    setState(() {
      _visible = false;
      _activeEvents.clear();
    });
  }

  void _onControllerChanged() {
    if (!mounted) return;

    var pruned = false;
    var activeChanged = false;
    if (_activeEvents.isNotEmpty) {
      final beforeCount = _activeEvents.length;
      _activeEvents.removeWhere((e) {
        final session = widget.controller.findSessionById(e.sessionId);
        return session == null ||
            !session.images.any((img) => img.id == e.record.id);
      });
      if (_activeEvents.length != beforeCount) {
        activeChanged = true;
      }
      if (_activeEvents.isEmpty && _visible) {
        pruned = true;
      }
    }

    final latest = widget.controller.latestCapturedImage;
    if (latest != null && latest.seq > _lastHandledSeq) {
      _lastHandledSeq = latest.seq;
      if (!_isCurrentRoute) {
        if (pruned) _dismiss();
        return;
      }
      setState(() {
        if (!_visible ||
            (_activeEvents.isNotEmpty &&
                _activeEvents.last.sessionId != latest.sessionId)) {
          _activeEvents.clear();
          _appearKey++;
        }
        _activeEvents.removeWhere((e) => e.record.id == latest.record.id);
        _activeEvents.add(latest);
        if (_activeEvents.length > _maxBurstEvents) {
          _activeEvents.removeAt(0);
        }
        _visible = true;
      });
      if (!_isExporting) {
        _scheduleDismissTimer();
      }
      return;
    }

    if (pruned) {
      _dismiss();
    } else if (_visible && activeChanged) {
      setState(() {});
    }
  }

  Future<void> _downloadLatestSingle() async {
    if (_isExporting || _activeEvents.isEmpty) return;
    final target = _activeEvents.last.record;
    final targetController = widget.controller;
    _dismissTimer?.cancel();
    setState(() => _isExporting = true);
    try {
      await saveSingleGeneratedImage(context, targetController, target);
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isExporting = false);
          if (_visible) {
            _scheduleDismissTimer();
          }
        }
      } else {
        _isExporting = false;
      }
    }
  }

  Future<void> _downloadBurstAll() async {
    if (_isExporting || _activeEvents.isEmpty) return;
    final targetController = widget.controller;
    final latest = _activeEvents.last;
    final session = targetController.findSessionById(latest.sessionId);
    if (session == null) {
      _dismiss();
      return;
    }
    final records = _activeEvents
        .where((e) => e.sessionId == latest.sessionId)
        .map((e) => e.record)
        .toList();
    if (records.length <= 1) {
      await _downloadLatestSingle();
      return;
    }
    _dismissTimer?.cancel();
    setState(() => _isExporting = true);
    try {
      await exportRecordsWithPicker(
        context,
        targetController,
        session,
        records,
        pickDirectoryOverride: widget.pickDirectoryOverride,
        safWriterOverride: widget.safWriterOverride,
      );
    } finally {
      if (mounted) {
        if (identical(widget.controller, targetController)) {
          setState(() => _isExporting = false);
          if (_visible) {
            _scheduleDismissTimer();
          }
        }
      } else {
        _isExporting = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible || _activeEvents.isEmpty) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final horizontalPadding = widget.applyHorizontalSafeArea
        ? MediaQuery.paddingOf(context)
        : EdgeInsets.zero;
    final latest = _activeEvents.last;
    final count = _activeEvents.length;

    return Padding(
      padding: EdgeInsets.only(
        left: horizontalPadding.left,
        right: horizontalPadding.right,
      ),
      child: TweenAnimationBuilder<double>(
      key: ValueKey('capture_popup_anim_$_appearKey'),
      tween: Tween(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      builder: (context, value, child) {
        return Transform.translate(
          offset: Offset(18 * (1 - value), -6 * (1 - value)),
          child: Opacity(opacity: value, child: child),
        );
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Material(
          key: const ValueKey('capture_notification_popup'),
          elevation: 8,
          shadowColor: scheme.shadow.withValues(alpha: 0.3),
          color: scheme.surfaceContainerHigh,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: scheme.primary.withValues(alpha: 0.45)),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Stack(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: SizedBox(
                            width: 48,
                            height: 48,
                            child: Image(
                              image: SafeFileImage.thumbnail(
                                File(latest.record.filePath),
                                cacheWidth: 160,
                              ),
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => Container(
                                color: scheme.surfaceContainerHighest,
                                child: const Icon(Icons.image_outlined, size: 22),
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          left: 3,
                          top: 3,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.68),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '#${latest.record.paneIndex + 1}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.check_circle,
                                size: 15,
                                color: scheme.primary,
                              ),
                              const SizedBox(width: 4),
                              Expanded(
                                child: Text(
                                  count == 1
                                      ? '画像を回収しました'
                                      : '$count枚の画像を回収しました',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onSurface,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            count == 1
                                ? '${latest.isAutoCapture ? '自動回収' : '手動回収'} • 画面${latest.record.paneIndex + 1} • ライブラリに保存済み'
                                : '最新: 画面${latest.record.paneIndex + 1} • ライブラリに保存済み',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('capture_notification_close'),
                      tooltip: '通知を閉じる',
                      icon: const Icon(Icons.close, size: 18),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      onPressed: _isExporting ? null : _dismiss,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('capture_notification_inspect'),
                      onPressed: _isExporting
                          ? null
                          : () {
                              final sessionId = latest.sessionId;
                              _dismiss();
                              widget.onInspectSession(sessionId);
                            },
                      icon: const Icon(Icons.compare, size: 15),
                      label: const Text('精査比較'),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                    ),
                    if (count > 1)
                      IconButton.outlined(
                        key: const ValueKey('capture_notification_save_single'),
                        tooltip: '最新の1枚を保存',
                        onPressed: _isExporting ? null : _downloadLatestSingle,
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        icon: const Icon(Icons.save_alt, size: 16),
                      ),
                    FilledButton.tonalIcon(
                      key: const ValueKey('capture_notification_download'),
                      onPressed: _isExporting
                          ? null
                          : (count > 1
                                ? _downloadBurstAll
                                : _downloadLatestSingle),
                      icon: _isExporting
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.download, size: 16),
                      label: Text(
                        count > 1 ? 'すべて保存 ($count枚)' : 'ダウンロード',
                      ),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }
}
