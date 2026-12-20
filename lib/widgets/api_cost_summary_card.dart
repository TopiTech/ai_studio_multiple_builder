import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import 'ui_helpers.dart';

/// Displays today / this month / total estimated Gemini API usage cost
/// recorded in SQLite, with a confirmation-guarded reset action.
class ApiCostSummaryCard extends StatefulWidget {
  const ApiCostSummaryCard({
    super.key,
    required this.controller,
    this.autoLoad = true,
  });

  final WorkspaceController controller;
  final bool autoLoad;

  @override
  State<ApiCostSummaryCard> createState() => _ApiCostSummaryCardState();
}

class _ApiCostSummaryCardState extends State<ApiCostSummaryCard> {
  ApiCostSummary? _summary;
  bool _isLoading = false;
  bool _isClearing = false;
  String? _error;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    if (widget.autoLoad) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.autoLoad) {
          safeUnawaited(_refreshSummary());
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant ApiCostSummaryCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controllerChanged = !identical(oldWidget.controller, widget.controller);
    final autoLoadEnabled = !oldWidget.autoLoad && widget.autoLoad;
    if (controllerChanged) {
      _loadSeq++;
      _summary = null;
      _error = null;
      _isLoading = false;
      _isClearing = false;
    }
    if ((controllerChanged || autoLoadEnabled) &&
        widget.autoLoad &&
        (_summary == null || controllerChanged)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.autoLoad) {
          safeUnawaited(_refreshSummary());
        }
      });
    }
  }

  Future<void> _refreshSummary({bool force = false}) async {
    if (_isLoading && !force) return;
    final seq = ++_loadSeq;
    final controller = widget.controller;
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final summary = await controller.getApiCostSummary();
      if (mounted && seq == _loadSeq) {
        setState(() => _summary = summary);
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

  Future<void> _confirmClearLogs() async {
    final summary = _summary;
    if (summary == null || summary.totalImages == 0 || _isClearing) return;
    final clearingController = widget.controller;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('API コスト履歴をリセット'),
        content: Text(
          '累計 ${summary.totalImages} 枚（概算 ${_formatUsd(summary.totalUsd)}）の'
          'コストログをすべて削除しますか？\n'
          '※生成済み画像やセッション履歴自体は削除されません。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('リセット'),
          ),
        ],
      ),
    );
    if (confirmed != true ||
        !mounted ||
        !identical(widget.controller, clearingController) ||
        _isClearing) {
      return;
    }
    setState(() => _isClearing = true);
    try {
      await clearingController.clearApiCostLogs();
      if (!mounted || !identical(widget.controller, clearingController)) {
        return;
      }
      setState(() => _summary = null);
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('API コストログをリセットしました。')));
      await _refreshSummary(force: true);
    } catch (e) {
      if (!mounted || !identical(widget.controller, clearingController)) {
        return;
      }
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text('コストログの削除に失敗しました: $e')));
    } finally {
      if (mounted && identical(widget.controller, clearingController)) {
        setState(() => _isClearing = false);
      }
    }
  }

  static String _formatUsd(double usd) {
    final minDecimals = (usd.isFinite && usd > 0 && usd < 1.0) ? 3 : null;
    return formatUsdCost(usd, minDecimals: minDecimals);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final summary = _summary;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.payments_outlined, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Gemini API 概算コスト集計',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: 'コスト集計を再読み込み',
                  onPressed: (_isLoading || _isClearing)
                      ? null
                      : _refreshSummary,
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
            if (summary != null) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  Chip(
                    key: const ValueKey('api_cost_today_chip'),
                    avatar: const Icon(Icons.today_outlined, size: 16),
                    label: Text(
                      '今日: ${_formatUsd(summary.todayUsd)} (${summary.todayImages}枚)',
                    ),
                  ),
                  Chip(
                    key: const ValueKey('api_cost_month_chip'),
                    avatar: const Icon(Icons.calendar_month_outlined, size: 16),
                    label: Text(
                      '今月: ${_formatUsd(summary.monthUsd)} (${summary.monthImages}枚)',
                    ),
                  ),
                  Chip(
                    key: const ValueKey('api_cost_total_chip'),
                    avatar: const Icon(Icons.summarize_outlined, size: 16),
                    label: Text(
                      '累計: ${_formatUsd(summary.totalUsd)} (${summary.totalImages}枚)',
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '※ モデル・解像度単価に基づく概算値です。実際の Google Cloud / Gemini API 請求額とは異なる場合があります。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                key: const ValueKey('api_cost_clear_button'),
                onPressed:
                    (_isClearing || _isLoading || summary.totalImages == 0)
                    ? null
                    : _confirmClearLogs,
                icon: const Icon(Icons.delete_outline, size: 18),
                label: const Text('コスト履歴をリセット'),
              ),
            ] else if (_isLoading) ...[
              const SizedBox(height: 8),
              const Text('API コスト集計を読み込み中...'),
            ] else ...[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('api_cost_load_button'),
                onPressed: _isClearing ? null : _refreshSummary,
                icon: const Icon(Icons.analytics_outlined, size: 18),
                label: const Text('API コスト集計を表示'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
