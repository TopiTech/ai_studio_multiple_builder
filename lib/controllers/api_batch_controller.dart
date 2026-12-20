import 'dart:async';

import 'package:flutter/foundation.dart';

/// API モードで目標枚数を達成するまで並列生成を自動で繰り返すコントローラ。
/// 途中停止と概算コスト上限ガードを備える。
class ApiBatchController extends ChangeNotifier {
  static const int minTargetCount = 1;
  static const int maxTargetCount = 100;
  static const List<int> presets = [4, 8, 12, 16, 24, 32, 48];
  static const List<double?> costLimitPresetsUsd = [
    null,
    0.50,
    1.00,
    2.00,
    5.00,
    10.00,
  ];

  static const int _maxErrorNoticeLength = 240;
  static final RegExp _controlCharsPattern = RegExp(r'[\x00-\x1F\x7F]+');
  static final RegExp _multiSpacePattern = RegExp(r' {2,}');

  static String _sanitizeErrorNotice(Object error) {
    final flattened = error
        .toString()
        .replaceAll(_controlCharsPattern, ' ')
        .replaceAll(_multiSpacePattern, ' ')
        .trim();
    if (flattened.isEmpty) return '不明なエラー';
    if (flattened.length <= _maxErrorNoticeLength) return flattened;
    return '${flattened.substring(0, _maxErrorNoticeLength)}...';
  }

  bool _isRunning = false;
  bool get isRunning => _isRunning;

  bool _stopRequested = false;
  bool get stopRequested => _stopRequested;

  int _targetCount = 8;
  int get targetCount => _targetCount;

  double? _maxCostUsd;
  double? get maxCostUsd => _maxCostUsd;

  int _generatedCount = 0;
  int get generatedCount => _generatedCount;

  double _spentUsd = 0.0;
  double get spentUsd => _spentUsd;

  int _round = 0;
  int get round => _round;

  bool _isStarting = false;
  bool get isStarting => _isStarting;
  bool _isDisposed = false;

  void _safeNotifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }

  void setTargetCount(int count) {
    if (_isRunning || _isStarting) return;
    final normalized = count.clamp(minTargetCount, maxTargetCount);
    if (_targetCount == normalized) return;
    _targetCount = normalized;
    _safeNotifyListeners();
  }

  void setMaxCostUsd(double? limitUsd) {
    if (_isRunning || _isStarting) return;
    final normalized = (limitUsd != null && limitUsd > 0 && limitUsd.isFinite)
        ? limitUsd
        : null;
    if (_maxCostUsd == normalized) return;
    _maxCostUsd = normalized;
    _safeNotifyListeners();
  }

  void requestStop({void Function(String? notice)? onNotice}) {
    if ((!_isRunning && !_isStarting) || _stopRequested) return;
    _stopRequested = true;
    onNotice?.call('API 連続生成の停止をリクエストしました...');
    _safeNotifyListeners();
  }

  Future<void> startAutoBatch({
    required int? targetCountOverride,
    double? maxCostUsdOverride,
    bool clearMaxCostUsd = false,
    Future<void> Function()? prepareBeforeStart,
    required bool Function() isBroadcasting,
    required bool Function() isApiMode,
    required List<int> Function() selectedTargets,
    required String? Function() validateBeforeStart,
    required double Function(List<int> roundTargets) estimateRoundCostUsd,
    bool Function(List<int> roundTargets)? hasUnknownModelCost,
    required Future<({int successCount, double estimatedCostUsd, bool cancelled})>
    Function(List<int> roundTargets)
    runRound,
    Future<void> Function()? prepareRound,
    required void Function(String? notice, {bool notify}) setGlobalNotice,
  }) async {
    if (_isDisposed || _isStarting || _isRunning || isBroadcasting()) return;
    if (!isApiMode()) {
      setGlobalNotice('API 連続生成は Gemini API モードで利用できます。', notify: true);
      return;
    }

    _stopRequested = false;
    _isStarting = true;
    _safeNotifyListeners();
    try {
      if (prepareBeforeStart != null) {
        await prepareBeforeStart();
        if (_isDisposed) return;
      }
      if (_stopRequested) {
        _stopRequested = false;
        final displayTarget =
            targetCountOverride?.clamp(minTargetCount, maxTargetCount) ??
            _targetCount;
        setGlobalNotice(
          'API 連続生成を停止しました（0 / $displayTarget 枚, ユーザー操作により停止しました。）。',
          notify: false,
        );
        return;
      }
      if (_isRunning || isBroadcasting()) {
        if (!_isRunning) {
          setGlobalNotice(
            '別の生成処理が開始されたため API 連続生成を開始できませんでした。',
            notify: false,
          );
        }
        return;
      }
      if (!isApiMode()) {
        setGlobalNotice('API 連続生成は Gemini API モードで利用できます。', notify: false);
        return;
      }

      final validationError = validateBeforeStart();
      if (validationError != null) {
        setGlobalNotice(validationError, notify: false);
        return;
      }

      final initialTargets = selectedTargets();
      if (initialTargets.isEmpty) {
        setGlobalNotice('送信対象の画面を1つ以上選択してください。', notify: false);
        return;
      }

      if (targetCountOverride != null) {
        _targetCount = targetCountOverride.clamp(minTargetCount, maxTargetCount);
      }
      if (clearMaxCostUsd) {
        _maxCostUsd = null;
      } else if (maxCostUsdOverride != null) {
        _maxCostUsd = (maxCostUsdOverride > 0 && maxCostUsdOverride.isFinite)
            ? maxCostUsdOverride
            : null;
      }

      _isRunning = true;
      _stopRequested = false;
      _generatedCount = 0;
      _spentUsd = 0.0;
      _round = 0;
    } catch (e) {
      if (!_isDisposed) {
        setGlobalNotice(
          'API 連続生成を開始できませんでした: ${_sanitizeErrorNotice(e)}',
          notify: false,
        );
      }
      return;
    } finally {
      _isStarting = false;
      if (!_isRunning) {
        _stopRequested = false;
        _safeNotifyListeners();
      }
    }

    setGlobalNotice(
      'API 連続生成を開始しました（目標 $_targetCount 枚）。',
      notify: false,
    );
    _safeNotifyListeners();

    var stopReason = '';
    try {
      while (!_isDisposed && !_stopRequested && _generatedCount < _targetCount) {
        if (prepareRound != null) {
          await prepareRound();
          if (_isDisposed || _stopRequested) break;
        }
        final targets = selectedTargets();
        if (targets.isEmpty) {
          stopReason = '送信対象の画面が選択されていないため停止しました。';
          break;
        }
        final remaining = _targetCount - _generatedCount;
        var roundTargets = targets.length > remaining
            ? targets.take(remaining).toList()
            : List<int>.of(targets);

        final budget = _maxCostUsd;
        if (budget != null) {
          if (hasUnknownModelCost?.call(roundTargets) ?? false) {
            stopReason =
                'カスタムモデルは概算単価が不明なためコスト上限ガードを適用できません（上限なしを選択するかプリセットモデルを使用してください）。';
            break;
          }
          final nextRoundCost = estimateRoundCostUsd(roundTargets);
          if (!nextRoundCost.isFinite || nextRoundCost < 0) {
            stopReason = '推定コストの計算値が不正なため安全のため停止しました。';
            break;
          }
          final remainingBudget = budget - _spentUsd;
          if (nextRoundCost > remainingBudget + 1e-9) {
            final fitted = <int>[];
            var runningCost = 0.0;
            var cheapestOneCost = double.infinity;
            var abortInvalidCost = false;
            for (final pane in roundTargets) {
              final oneCost = estimateRoundCostUsd([pane]);
              if (!oneCost.isFinite || oneCost < 0) {
                stopReason = '推定コストの計算値が不正なため安全のため停止しました。';
                abortInvalidCost = true;
                break;
              }
              if (oneCost < cheapestOneCost) {
                cheapestOneCost = oneCost;
              }
              if (runningCost + oneCost <= remainingBudget + 1e-9) {
                fitted.add(pane);
                runningCost += oneCost;
              }
            }
            if (abortInvalidCost) break;
            if (fitted.isEmpty) {
              final minCost = cheapestOneCost.isFinite
                  ? cheapestOneCost
                  : nextRoundCost;
              final safeRemaining =
                  remainingBudget > 0 && remainingBudget.isFinite
                  ? remainingBudget
                  : 0.0;
              stopReason = _generatedCount == 0
                  ? '最小構成の推定コスト (\$${minCost.toStringAsFixed(3)}) でもコスト上限 (\$${budget.toStringAsFixed(3)}) を超えているため開始できませんでした。'
                  : 'コスト上限 (\$${budget.toStringAsFixed(3)}) に到達するため停止しました（確定累計 約 \$${_spentUsd.toStringAsFixed(3)} / 最小構成の推定 約 \$${minCost.toStringAsFixed(3)} / 残り \$${safeRemaining.toStringAsFixed(3)}）。';
              break;
            }
            roundTargets = fitted;
          }
        }

        _round++;
        setGlobalNotice(
          'API 連続生成中 (ラウンド $_round: $_generatedCount / $_targetCount 枚)...',
          notify: false,
        );
        _safeNotifyListeners();

        final res = await runRound(roundTargets);
        if (_isDisposed) return;

        final safeSuccess = res.successCount < 0 ? 0 : res.successCount;
        final nextSpent = _spentUsd + res.estimatedCostUsd;
        final invalidCost =
            !res.estimatedCostUsd.isFinite ||
            res.estimatedCostUsd < 0 ||
            !nextSpent.isFinite ||
            nextSpent < 0;
        _generatedCount += safeSuccess;
        if (!invalidCost) {
          _spentUsd = nextSpent;
        }
        _safeNotifyListeners();

        if (res.cancelled || _stopRequested) {
          stopReason = 'ユーザー操作により停止しました。';
          break;
        }
        if (invalidCost) {
          stopReason = '確定コストの計算値が不正なため安全のため停止しました。';
          break;
        }
        if (safeSuccess <= 0) {
          stopReason = 'このラウンドで画像を生成できなかったため自動停止しました。';
          break;
        }
      }
    } catch (e) {
      if (stopReason.isEmpty) {
        stopReason = 'エラーが発生しました: ${_sanitizeErrorNotice(e)}';
      }
    } finally {
      _isRunning = false;
      final finalStopRequested = _stopRequested;
      _stopRequested = false;
      if (!_isDisposed) {
        if (stopReason.isNotEmpty) {
          setGlobalNotice(
            'API 連続生成を停止しました（$_generatedCount / $_targetCount 枚, $stopReason）。',
            notify: false,
          );
        } else if (finalStopRequested) {
          setGlobalNotice(
            'API 連続生成を停止しました（$_generatedCount / $_targetCount 枚）。',
            notify: false,
          );
        } else {
          setGlobalNotice(
            'API 連続生成が完了しました（合計 $_generatedCount 枚, 概算約 \$${_spentUsd.toStringAsFixed(3)}）。',
            notify: false,
          );
        }
        _safeNotifyListeners();
      }
    }
  }
}
