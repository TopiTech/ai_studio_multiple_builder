import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/app_settings.dart';

class JsCallPayload {
  const JsCallPayload({
    required this.functionBody,
    required this.arguments,
  });

  final String functionBody;
  final Map<String, dynamic> arguments;
}

class AiStudioJsBridge {
  static const int minApplyRunSettingsReadyTimeoutMs = 500;
  static const int maxApplyRunSettingsReadyTimeoutMs = 10000;
  static const int applyRunSettingsJsOverheadMs = 8500;
  static const int applyRunSettingsDartOverheadMs = 10000;

  static Duration recommendedApplyRunSettingsTimeout(int readyTimeoutMs) {
    final clamped = readyTimeoutMs.clamp(
      minApplyRunSettingsReadyTimeoutMs,
      maxApplyRunSettingsReadyTimeoutMs,
    );
    return Duration(milliseconds: clamped + applyRunSettingsDartOverheadMs);
  }

  static const String domUtilsAssetPath = 'assets/js/dom_utils.js';
  static const String broadcastAssetPath = 'assets/js/broadcast.js';
  static const String imageObserverAssetPath = 'assets/js/image_observer.js';
  static const String applyRunSettingsAssetPath =
      'assets/js/apply_run_settings.js';
  static const String paneStatusCheckAssetPath =
      'assets/js/pane_status_check.js';

  static const List<String> _allAssetPaths = [
    domUtilsAssetPath,
    broadcastAssetPath,
    imageObserverAssetPath,
    applyRunSettingsAssetPath,
    paneStatusCheckAssetPath,
  ];

  static final Map<String, String> _assetCache = {};

  static bool get _canUseLocalFileFallback =>
      !kReleaseMode &&
      !kIsWeb &&
      Platform.environment['FLUTTER_TEST'] == 'true';

  /// Preloads all JS bridge templates via Flutter's [AssetBundle] (defaults to
  /// [rootBundle]) so Android/Windows packaged assets are ready synchronously.
  static Future<void> preloadAssets({AssetBundle? bundle}) async {
    final effectiveBundle = bundle ?? rootBundle;
    for (final assetPath in _allAssetPaths) {
      if (_assetCache.containsKey(assetPath)) continue;
      try {
        _assetCache[assetPath] = (await effectiveBundle.loadString(
          assetPath,
        )).replaceAll('\r\n', '\n');
      } catch (error, stackTrace) {
        if (_canUseLocalFileFallback &&
            _tryLoadFromLocalFileSync(assetPath) != null) {
          continue;
        }
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
  }

  @visibleForTesting
  static void clearAssetCacheForTesting() {
    _assetCache.clear();
  }

  static String? _tryLoadFromLocalFileSync(String assetPath) {
    final cached = _assetCache[assetPath];
    if (cached != null) return cached;
    if (_canUseLocalFileFallback) {
      final file = File(assetPath);
      if (file.existsSync()) {
        final content = file.readAsStringSync().replaceAll('\r\n', '\n');
        _assetCache[assetPath] = content;
        return content;
      }
    }
    return null;
  }

  static String _loadFromLocalFileSync(String assetPath) {
    final loaded = _tryLoadFromLocalFileSync(assetPath);
    if (loaded != null) return loaded;
    throw StateError(
      'JS アセット "$assetPath" がプリロードされていません。AiStudioJsBridge.preloadAssets() を先に呼び出してください。',
    );
  }

  static String _template(String assetPath) =>
      _assetCache[assetPath] ?? _loadFromLocalFileSync(assetPath);

  static String _encodeJsonForJs(Object? value) {
    final encoded = jsonEncode(value)
        .replaceAll('\u2028', r'\u2028')
        .replaceAll('\u2029', r'\u2029');
    final buffer = StringBuffer();
    for (var i = 0; i < encoded.length; i++) {
      final unit = encoded.codeUnitAt(i);
      if (unit >= 0xD800 && unit <= 0xDBFF) {
        if (i + 1 < encoded.length) {
          final next = encoded.codeUnitAt(i + 1);
          if (next >= 0xDC00 && next <= 0xDFFF) {
            buffer.writeCharCode(unit);
            buffer.writeCharCode(next);
            i++;
            continue;
          }
        }
        buffer.write(r'\u');
        buffer.write(unit.toRadixString(16).padLeft(4, '0'));
      } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
        buffer.write(r'\u');
        buffer.write(unit.toRadixString(16).padLeft(4, '0'));
      } else {
        buffer.writeCharCode(unit);
      }
    }
    return buffer.toString();
  }

  /// `callAsyncJavaScript` の `functionBody` と `arguments` を返す。
  /// 大容量の base64 参照画像を JS ソース本文へ直埋めせず渡し、
  /// [preEncodedFilesJson] 指定時は事前シリアライズ済み JSON を再利用できる。
  static JsCallPayload buildBroadcastCall({
    required String prompt,
    List<Map<String, String>> referenceFiles = const [],
    String? preEncodedFilesJson,
    required SelectorConfig selectors,
    required bool autoSubmit,
    int extraSubmitDelayMs = 0,
    int? submitEpoch,
    bool isBatch = false,
  }) {
    final payload = <String, dynamic>{
      'prompt': prompt,
      if (preEncodedFilesJson != null)
        'filesJson': preEncodedFilesJson
      else
        'files': referenceFiles,
      'selectors': selectors.toJson(),
      'autoSubmit': autoSubmit,
      'extraSubmitDelayMs': extraSubmitDelayMs < 0 ? 0 : extraSubmitDelayMs,
      if (submitEpoch != null) 'submitEpoch': submitEpoch,
      if (isBatch) 'isBatch': true,
    };
    final utilsTemplate = _template(domUtilsAssetPath);
    final template = _template(broadcastAssetPath);
    return JsCallPayload(
      functionBody:
          '$utilsTemplate\n$template\nreturn await aiStudioBroadcast(payload);\n',
      arguments: {'payload': payload},
    );
  }

  /// `callAsyncJavaScript` の `functionBody` として渡せる、
  /// Trusted Types に抵触しない DOM 注入・送信スクリプト本体を生成する。
  static String buildBroadcastFunctionBody({
    required String prompt,
    required List<Map<String, String>> referenceFiles,
    required SelectorConfig selectors,
    required bool autoSubmit,
    int extraSubmitDelayMs = 0,
    bool inlinePayload = true,
    String? preEncodedFilesJson,
    int? submitEpoch,
    bool isBatch = false,
  }) {
    final utilsTemplate = _template(domUtilsAssetPath);
    final template = _template(broadcastAssetPath);
    if (!inlinePayload) {
      return '$utilsTemplate\n$template\nreturn await aiStudioBroadcast(payload);\n';
    }
    final payloadJson = _encodeJsonForJs({
      'prompt': prompt,
      if (preEncodedFilesJson != null)
        'filesJson': preEncodedFilesJson
      else
        'files': referenceFiles,
      'selectors': selectors.toJson(),
      'autoSubmit': autoSubmit,
      'extraSubmitDelayMs': extraSubmitDelayMs < 0 ? 0 : extraSubmitDelayMs,
      if (submitEpoch != null) 'submitEpoch': submitEpoch,
      if (isBatch) 'isBatch': true,
    });
    return '$utilsTemplate\n$template\nreturn await aiStudioBroadcast($payloadJson);\n';
  }

  /// Trusted Types (require-trusted-types-for 'script') に抵触しない
  /// DOM API のみを用いてプロンプト・参照画像を注入し送信するスクリプトを生成する。
  static String buildBroadcastScript({
    required String prompt,
    required List<Map<String, String>> referenceFiles,
    required SelectorConfig selectors,
    required bool autoSubmit,
    int extraSubmitDelayMs = 0,
  }) {
    final body = buildBroadcastFunctionBody(
      prompt: prompt,
      referenceFiles: referenceFiles,
      selectors: selectors,
      autoSubmit: autoSubmit,
      extraSubmitDelayMs: extraSubmitDelayMs,
    );
    return '(async function() {\n$body\n})();\n';
  }

  /// 生成された画像を MutationObserver で監視し、新規画像を Flutter 側へ転送するスクリプト。
  static String buildImageObserverScript({
    required int paneIndex,
    required SelectorConfig selectors,
    bool autoCaptureEnabled = true,
    bool requirePostSubmit = false,
    bool resetPostSubmit = false,
    String? captureNonce,
  }) {
    final configJson = _encodeJsonForJs({
      'paneIndex': paneIndex,
      'selectors': selectors.generatedImageSelectors,
      'minDim': selectors.minImageDimension,
      'autoCaptureEnabled': autoCaptureEnabled,
      'requirePostSubmit': requirePostSubmit,
      'resetPostSubmit': resetPostSubmit,
      'settleMs': 1200,
      'maxIdleWaitMs': 9000,
      if (captureNonce != null && captureNonce.isNotEmpty)
        'captureNonce': captureNonce,
    });
    final utilsTemplate = _template(domUtilsAssetPath);
    final template = _template(imageObserverAssetPath);
    final resetLines = resetPostSubmit
        ? '  window.__aiStudioMultiLastSubmitAt = null;\n'
              '  window.__aiStudioMultiCapturedSinceSubmit = 0;\n'
              '  window.__aiStudioMultiRetryCounts = new Map();\n'
              '  if (window.__aiStudioMultiRetryTimer) {\n'
              '    clearTimeout(window.__aiStudioMultiRetryTimer);\n'
              '    window.__aiStudioMultiRetryTimer = null;\n'
              '  }\n'
              '  if (window.__aiStudioMultiDebounceTimer) {\n'
              '    clearTimeout(window.__aiStudioMultiDebounceTimer);\n'
              '    window.__aiStudioMultiDebounceTimer = null;\n'
              '  }\n'
              '  window.__aiStudioMultiDebounceFirstAt = null;\n'
              '  window.__aiStudioMultiDebouncePending = false;\n'
        : '';
    return '(function() {\n'
        '$utilsTemplate\n'
        '$template\n'
        '$resetLines'
        '  return aiStudioInstallImageObserver($configJson);\n'
        '})();\n';
  }

  /// `callAsyncJavaScript` の `functionBody` として渡せる、
  /// AI Studio の Run Settings パネル（解像度・思考強度・アスペクト比）を一括設定する
  /// Trusted Types 準拠の DOM 操作スクリプトを生成する。
  static String buildApplyRunSettingsFunctionBody({
    required SelectorConfig selectors,
    String? resolution,
    String? thinkingLevel,
    String? aspectRatio,
    int readyTimeoutMs = 4000,
  }) {
    final clampedReadyTimeoutMs = readyTimeoutMs.clamp(
      minApplyRunSettingsReadyTimeoutMs,
      maxApplyRunSettingsReadyTimeoutMs,
    );
    final payloadJson = _encodeJsonForJs({
      'selectors': selectors.toJson(),
      'resolution': resolution,
      'thinkingLevel': thinkingLevel,
      'aspectRatio': aspectRatio,
      'readyTimeoutMs': clampedReadyTimeoutMs,
      'totalTimeoutMs': clampedReadyTimeoutMs + applyRunSettingsJsOverheadMs,
    });
    final utilsTemplate = _template(domUtilsAssetPath);
    final template = _template(applyRunSettingsAssetPath);
    return '$utilsTemplate\n$template\nreturn await aiStudioApplyRunSettings($payloadJson);\n';
  }

  static String buildApplyRunSettingsScript({
    required SelectorConfig selectors,
    String? resolution,
    String? thinkingLevel,
    String? aspectRatio,
    int readyTimeoutMs = 4000,
  }) {
    final body = buildApplyRunSettingsFunctionBody(
      selectors: selectors,
      resolution: resolution,
      thinkingLevel: thinkingLevel,
      aspectRatio: aspectRatio,
      readyTimeoutMs: readyTimeoutMs,
    );
    return '(async function() {\n$body\n})();\n';
  }

  /// ペインの現在の生成状態（生成中・レートリミット/エラーバナー・表示画像数）を検査する
  /// `callAsyncJavaScript` 用スクリプト本体を生成する。
  static String buildPaneStatusCheckFunctionBody({
    required SelectorConfig selectors,
  }) {
    final configJson = _encodeJsonForJs({
      'generatedImageSelectors': selectors.generatedImageSelectors,
      'minDim': selectors.minImageDimension,
    });
    final utilsTemplate = _template(domUtilsAssetPath);
    final template = _template(paneStatusCheckAssetPath);
    return '$utilsTemplate\n$template\nreturn aiStudioCheckPaneStatus($configJson);\n';
  }
}
