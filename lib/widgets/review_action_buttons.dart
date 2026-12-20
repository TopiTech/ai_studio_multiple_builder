import 'package:material_ui/material_ui.dart';

import '../models/generation_models.dart';

/// Review and utility actions for a generated image.
///
/// Renders icon buttons when there is enough horizontal room, and folds
/// them into one compact overflow menu inside narrow panes or tiles.
class ReviewActionButtons extends StatelessWidget {
  const ReviewActionButtons({
    super.key,
    required this.record,
    required this.onTogglePicked,
    required this.onToggleRejected,
    required this.onToggleFavorite,
    this.onEditNote,
    this.onAddToReference,
    this.onCopyOrShare,
    this.onDownload,
    this.usesShareSheet = false,
    this.onRegenerate,
    this.regenerateEnabled = true,
    this.regenerateTooltip = '再生成',
    this.compact = false,
    this.foldUtilityActions = false,
  });

  final GeneratedImageRecord record;
  final VoidCallback onTogglePicked;
  final VoidCallback onToggleRejected;
  final VoidCallback onToggleFavorite;
  final VoidCallback? onEditNote;
  final VoidCallback? onAddToReference;
  final VoidCallback? onCopyOrShare;
  final VoidCallback? onDownload;
  final bool usesShareSheet;
  final VoidCallback? onRegenerate;
  final bool regenerateEnabled;
  final String regenerateTooltip;
  final bool compact;
  final bool foldUtilityActions;

  bool get _isPicked => record.status == ReviewStatus.picked;
  bool get _isRejected => record.status == ReviewStatus.rejected;

  String get _copyOrShareLabel =>
      usesShareSheet ? '画像を共有' : 'クリップボードにコピー';
  IconData get _copyOrShareIcon =>
      usesShareSheet ? Icons.share_outlined : Icons.content_copy_outlined;

  void _handleMenuSelection(String value) {
    if (value == 'picked') {
      onTogglePicked();
    } else if (value == 'rejected') {
      onToggleRejected();
    } else if (value == 'favorite') {
      onToggleFavorite();
    } else if (value == 'note') {
      onEditNote?.call();
    } else if (value == 'add_reference') {
      onAddToReference?.call();
    } else if (value == 'copy_or_share') {
      onCopyOrShare?.call();
    } else if (value == 'download') {
      onDownload?.call();
    } else if (value == 'regenerate' && regenerateEnabled) {
      onRegenerate?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final pickedColor = isDark ? Colors.green.shade400 : Colors.green.shade800;
    final favoriteColor = isDark
        ? Colors.amber.shade300
        : const Color(0xFF9A5B00);
    if (compact) {
      return PopupMenuButton<String>(
        tooltip: '画像の操作',
        padding: EdgeInsets.zero,
        onSelected: _handleMenuSelection,
        itemBuilder: (context) => [
          PopupMenuItem(
            value: 'picked',
            child: Row(
              children: [
                Icon(
                  _isPicked ? Icons.check_circle : Icons.check_circle_outline,
                  size: 18,
                  color: _isPicked ? pickedColor : null,
                ),
                const SizedBox(width: 8),
                Text(_isPicked ? '採用解除' : '採用'),
              ],
            ),
          ),
          PopupMenuItem(
            value: 'rejected',
            child: Row(
              children: [
                Icon(
                  _isRejected ? Icons.cancel : Icons.cancel_outlined,
                  size: 18,
                  color: _isRejected ? theme.colorScheme.error : null,
                ),
                const SizedBox(width: 8),
                Text(_isRejected ? '却下解除' : '却下'),
              ],
            ),
          ),
          PopupMenuItem(
            value: 'favorite',
            child: Row(
              children: [
                Icon(
                  record.isFavorite ? Icons.star : Icons.star_border,
                  size: 18,
                  color: record.isFavorite ? favoriteColor : null,
                ),
                const SizedBox(width: 8),
                Text(record.isFavorite ? 'お気に入り解除' : 'お気に入り'),
              ],
            ),
          ),
          if (onEditNote != null)
            const PopupMenuItem(
              value: 'note',
              child: Row(
                children: [
                  Icon(Icons.edit_note, size: 18),
                  SizedBox(width: 8),
                  Text('メモを編集'),
                ],
              ),
            ),
          if (onAddToReference != null)
            const PopupMenuItem(
              value: 'add_reference',
              child: Row(
                children: [
                  Icon(Icons.add_photo_alternate_outlined, size: 18),
                  SizedBox(width: 8),
                  Text('参照画像に追加'),
                ],
              ),
            ),
          if (onCopyOrShare != null)
            PopupMenuItem(
              value: 'copy_or_share',
              child: Row(
                children: [
                  Icon(_copyOrShareIcon, size: 18),
                  const SizedBox(width: 8),
                  Text(_copyOrShareLabel),
                ],
              ),
            ),
          if (onDownload != null)
            const PopupMenuItem(
              value: 'download',
              child: Row(
                children: [
                  Icon(Icons.download_outlined, size: 18),
                  SizedBox(width: 8),
                  Text('画像をダウンロード'),
                ],
              ),
            ),
          if (onRegenerate != null)
            PopupMenuItem(
              value: 'regenerate',
              enabled: regenerateEnabled,
              child: Row(
                children: [
                  const Icon(Icons.refresh, size: 18),
                  const SizedBox(width: 8),
                  Text(regenerateTooltip),
                ],
              ),
            ),
        ],
        child: const SizedBox(
          width: 32,
          height: 32,
          child: Icon(Icons.more_horiz, size: 18),
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _IconAction(
          tooltip: _isPicked ? '採用解除' : '採用',
          icon: _isPicked ? Icons.check_circle : Icons.check_circle_outline,
          color: _isPicked ? pickedColor : null,
          onPressed: onTogglePicked,
        ),
        _IconAction(
          tooltip: _isRejected ? '却下解除' : '却下',
          icon: _isRejected ? Icons.cancel : Icons.cancel_outlined,
          color: _isRejected ? theme.colorScheme.error : null,
          onPressed: onToggleRejected,
        ),
        _IconAction(
          tooltip: record.isFavorite ? 'お気に入り解除' : 'お気に入り',
          icon: record.isFavorite ? Icons.star : Icons.star_border,
          color: record.isFavorite ? favoriteColor : null,
          onPressed: onToggleFavorite,
        ),
        if (onEditNote != null)
          _IconAction(
            tooltip: 'メモ',
            icon: record.note.isNotEmpty
                ? Icons.sticky_note_2
                : Icons.sticky_note_2_outlined,
            onPressed: onEditNote!,
          ),
        if (!foldUtilityActions && onAddToReference != null)
          _IconAction(
            tooltip: '参照画像に追加',
            icon: Icons.add_photo_alternate_outlined,
            onPressed: onAddToReference!,
          ),
        if (!foldUtilityActions && onCopyOrShare != null)
          _IconAction(
            tooltip: _copyOrShareLabel,
            icon: _copyOrShareIcon,
            onPressed: onCopyOrShare!,
          ),
        if (!foldUtilityActions && onDownload != null)
          _IconAction(
            tooltip: '画像をダウンロード',
            icon: Icons.download_outlined,
            onPressed: onDownload!,
          ),
        if (onRegenerate != null)
          _IconAction(
            tooltip: regenerateTooltip,
            icon: Icons.refresh,
            onPressed: regenerateEnabled ? onRegenerate : null,
          ),
        if (foldUtilityActions &&
            (onAddToReference != null ||
                onCopyOrShare != null ||
                onDownload != null))
          PopupMenuButton<String>(
            tooltip: 'その他の操作',
            padding: EdgeInsets.zero,
            onSelected: _handleMenuSelection,
            itemBuilder: (_) => [
              if (onAddToReference != null)
                const PopupMenuItem(
                  value: 'add_reference',
                  child: Row(
                    children: [
                      Icon(Icons.add_photo_alternate_outlined, size: 18),
                      SizedBox(width: 8),
                      Text('参照画像に追加'),
                    ],
                  ),
                ),
              if (onCopyOrShare != null)
                PopupMenuItem(
                  value: 'copy_or_share',
                  child: Row(
                    children: [
                      Icon(_copyOrShareIcon, size: 18),
                      const SizedBox(width: 8),
                      Text(_copyOrShareLabel),
                    ],
                  ),
                ),
              if (onDownload != null)
                const PopupMenuItem(
                  value: 'download',
                  child: Row(
                    children: [
                      Icon(Icons.download_outlined, size: 18),
                      SizedBox(width: 8),
                      Text('画像をダウンロード'),
                    ],
                  ),
                ),
            ],
            child: const SizedBox(
              width: 28,
              height: 28,
              child: Icon(Icons.more_vert, size: 18),
            ),
          ),
      ],
    );
  }
}

class _IconAction extends StatelessWidget {
  const _IconAction({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.color,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      iconSize: 18,
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      color: color,
      icon: Icon(icon),
      onPressed: onPressed,
    );
  }
}
