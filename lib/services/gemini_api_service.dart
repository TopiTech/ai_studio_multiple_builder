import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/app_settings.dart';
import '../models/generation_models.dart';

class GeminiImageGenerationResult {
  const GeminiImageGenerationResult({
    required this.paneIndex,
    required this.durationMs,
    this.imageBytes,
    this.mimeType = 'image/png',
    this.captionText,
    this.errorMessage,
  });

  final int paneIndex;
  final int durationMs;
  final Uint8List? imageBytes;
  final String mimeType;
  final String? captionText;
  final String? errorMessage;

  bool get isSuccess => imageBytes != null && errorMessage == null;
}

class GeminiApiService {
  GeminiApiService({
    http.Client? httpClient,
    int maxRetries = 3,
    int baseRetryDelayMs = 1000,
    Random? random,
  }) : _client = httpClient ?? http.Client(),
       _ownsClient = httpClient == null,
       _maxRetries = maxRetries.clamp(0, 6),
       _baseRetryDelayMs = baseRetryDelayMs.clamp(50, 30000),
       _random = random ?? Random();

  final http.Client _client;
  final bool _ownsClient;
  final int _maxRetries;
  final int _baseRetryDelayMs;
  final Random _random;
  bool _isDisposed = false;
  DateTime? _rateLimitCooldownUntil;
  final Set<Timer> _activeTimers = {};
  final Set<void Function()> _cancelWaiters = {};

  /// Test visibility for the shared 429 cooldown state.
  @visibleForTesting
  bool get hasActiveRateLimitCooldown {
    final until = _rateLimitCooldownUntil;
    return until != null && until.isAfter(DateTime.now());
  }

  // Gemini inline image requests are limited to a 20MB total request body
  // (prompt + base64 data). Base64 expands raw bytes by ~4/3, so keep the raw
  // reference budget near 14MB; larger inputs would require a Files API upload
  // flow, which this app does not implement.
  static const int maxSingleReferenceBytes = 14 * 1024 * 1024;
  static const int maxTotalReferenceBytes = 14 * 1024 * 1024;
  static const int maxReferenceImageCount = 14;
  static const Set<String> supportedReferenceMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/webp',
    'image/heic',
    'image/heif',
  };
  static const int _computeBase64ThresholdLength = 1024 * 1024;
  static const int _maxRetryDelayMs = 60000;
  static const Set<int> _retryableStatusCodes = {429, 500, 502, 503, 504};
  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';
  static const Set<String> _supportedImageSizes = {'512', '1K', '2K', '4K', '8K'};
  static const Set<String> _supportedThinkingLevels = {
    'minimal',
    'low',
    'medium',
    'high',
  };

  /// generateContent uses protobuf enum names (uppercase) for thinkingLevel,
  /// while the app and the WebView bridge keep the lower-case UI value.
  static const Map<String, String> _thinkingLevelWireValues = {
    'minimal': 'MINIMAL',
    'low': 'LOW',
    'medium': 'MEDIUM',
    'high': 'HIGH',
  };

  static String? _sanitizeImageSize(String? raw) {
    final normalized = raw?.trim().toUpperCase() ?? '';
    return _supportedImageSizes.contains(normalized) ? normalized : null;
  }

  static String? _sanitizeThinkingLevel(String? raw) {
    final normalized = raw?.trim().toLowerCase() ?? '';
    return _supportedThinkingLevels.contains(normalized) ? normalized : null;
  }

  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    for (final timer in _activeTimers.toList()) {
      timer.cancel();
    }
    _activeTimers.clear();
    for (final cancel in _cancelWaiters.toList()) {
      cancel();
    }
    _cancelWaiters.clear();
    if (_ownsClient) {
      _client.close();
    }
  }

  Future<bool> _delayCancellable(int delayMs) {
    if (delayMs <= 0) return Future<bool>.value(!_isDisposed);
    if (_isDisposed) return Future<bool>.value(false);
    final done = Completer<bool>();
    late final Timer timer;
    void onDisposeCancel() {
      _cancelWaiters.remove(onDisposeCancel);
      _activeTimers.remove(timer);
      timer.cancel();
      if (!done.isCompleted) done.complete(false);
    }

    timer = Timer(Duration(milliseconds: delayMs), () {
      _activeTimers.remove(timer);
      _cancelWaiters.remove(onDisposeCancel);
      if (!done.isCompleted) done.complete(!_isDisposed);
    });
    _activeTimers.add(timer);
    _cancelWaiters.add(onDisposeCancel);
    return done.future;
  }

  Future<List<Map<String, dynamic>>> _encodeReferenceParts(
    List<ReferenceImageItem> referenceImages,
  ) async {
    final unsupportedInputs = <String>[];
    for (final ref in referenceImages) {
      final inferredMime = ref.resolvedMimeType;
      final normalizedMime = ref.effectiveMimeType;
      if (!inferredMime.startsWith('image/') ||
          inferredMime.contains('svg') ||
          !supportedReferenceMimeTypes.contains(normalizedMime)) {
        unsupportedInputs.add(ref.fileName);
      }
    }
    if (unsupportedInputs.isNotEmpty) {
      throw FormatException(
        '未対応の参照画像形式です: ${unsupportedInputs.join(', ')}'
        '（PNG / JPEG / WebP / HEIC / HEIF に対応）',
      );
    }
    final validated = await ReferenceImageItem.readValidatedList(
      referenceImages,
      maxSingleBytes: maxSingleReferenceBytes,
      maxTotalBytes: maxTotalReferenceBytes,
      singleLimitLabel: 'サイズ上限 (14MB)',
      totalLimitLabel: '上限 (14MB)',
      isCancelled: () => _isDisposed,
    );
    final unsupported = validated
        .where(
          (entry) => !supportedReferenceMimeTypes.contains(entry.mimeType),
        )
        .map((entry) => entry.item.fileName)
        .toList();
    if (unsupported.isNotEmpty) {
      throw FormatException(
        '未対応の参照画像形式です: ${unsupported.join(', ')}'
        '（PNG / JPEG / WebP / HEIC / HEIF に対応）',
      );
    }
    final parts = <Map<String, dynamic>>[];
    for (final entry in validated) {
      if (_isDisposed) break;
      final data = entry.bytes.length >= _computeBase64ThresholdLength
          ? await compute(base64Encode, entry.bytes)
          : base64Encode(entry.bytes);
      parts.add({
        'inlineData': {'mimeType': entry.mimeType, 'data': data},
      });
    }
    return parts;
  }

  static int? parseRetryAfterMs(String? headerValue, {DateTime? now}) {
    if (headerValue == null) return null;
    final trimmed = headerValue.trim();
    if (trimmed.isEmpty) return null;
    final seconds = int.tryParse(trimmed);
    if (seconds != null) {
      if (seconds <= 0) return 0;
      if (seconds >= _maxRetryDelayMs ~/ 1000) return _maxRetryDelayMs;
      return seconds * 1000;
    }
    try {
      final retryAt = HttpDate.parse(trimmed);
      final diffMs = retryAt.difference(now ?? DateTime.now()).inMilliseconds;
      return diffMs <= 0 ? 0 : diffMs.clamp(0, _maxRetryDelayMs);
    } catch (_) {
      return null;
    }
  }

  int _computeRetryDelayMs({
    required int attempt,
    String? retryAfterHeader,
  }) {
    final retryAfterMs = parseRetryAfterMs(retryAfterHeader);
    final exponentialMs = (_baseRetryDelayMs * (1 << attempt)).clamp(
      _baseRetryDelayMs,
      _maxRetryDelayMs,
    );
    final jitterRange = max(1, (exponentialMs * 0.25).round());
    final jitterMs = _random.nextInt(jitterRange);
    final backoffWithJitter = (exponentialMs + jitterMs).clamp(
      0,
      _maxRetryDelayMs,
    );
    if (retryAfterMs != null && retryAfterMs > backoffWithJitter) {
      return retryAfterMs;
    }
    return backoffWithJitter;
  }

  void _recordRateLimitCooldown(int delayMs) {
    if (delayMs <= 0) return;
    final candidate = DateTime.now().add(Duration(milliseconds: delayMs));
    final current = _rateLimitCooldownUntil;
    if (current == null || candidate.isAfter(current)) {
      _rateLimitCooldownUntil = candidate;
    }
  }

  Future<bool> _waitForSharedCooldownIfNeeded({
    void Function(String status)? onStatusUpdate,
  }) async {
    while (!_isDisposed) {
      final until = _rateLimitCooldownUntil;
      if (until == null) return true;
      final remainingMs = until.difference(DateTime.now()).inMilliseconds;
      if (remainingMs <= 0) return true;
      final clampedMs = remainingMs.clamp(0, _maxRetryDelayMs);
      onStatusUpdate?.call(
        'レート制限クールダウン中 (${(clampedMs / 1000).toStringAsFixed(1)}s)...',
      );
      final ok = await _delayCancellable(clampedMs);
      if (!ok) return false;
    }
    return false;
  }

  Future<GeminiImageGenerationResult> generateSingleImage({
    required int paneIndex,
    required String apiKey,
    required String modelId,
    required String prompt,
    required List<ReferenceImageItem> referenceImages,
    required String aspectRatio,
    String? imageSize,
    String? thinkingLevel,
    void Function(String status)? onStatusUpdate,
  }) async {
    return _generateSingleImageInternal(
      paneIndex: paneIndex,
      apiKey: apiKey,
      modelId: modelId,
      prompt: prompt,
      referenceImages: referenceImages,
      aspectRatio: aspectRatio,
      imageSize: imageSize,
      thinkingLevel: thinkingLevel,
      onStatusUpdate: onStatusUpdate,
    );
  }

  String? _validateInputs({
    required String apiKey,
    required String modelId,
    required String prompt,
    required List<ReferenceImageItem> referenceImages,
  }) {
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) {
      return 'Gemini API キーが未設定です。設定画面から入力してください。';
    }
    if (!AppSettings.isValidApiKey(trimmedKey)) {
      return 'Gemini API キーに無効な制御文字が含まれているか、長すぎます。';
    }
    final normalizedModelId = AppSettings.normalizeModelId(modelId);
    if (normalizedModelId.isEmpty) {
      return 'モデル ID が未設定です。設定画面から指定してください。';
    }
    if (!AppSettings.isValidModelId(normalizedModelId)) {
      return 'モデル ID に無効な文字が含まれています。';
    }
    if (prompt.trim().isEmpty && referenceImages.isEmpty) {
      return 'プロンプトまたは参照画像を入力してください。';
    }
    if (referenceImages.length > maxReferenceImageCount) {
      return '参照画像は最大$maxReferenceImageCount枚までです。';
    }
    return null;
  }

  String _buildRequestBodyJson({
    required String prompt,
    required List<Map<String, dynamic>> referenceParts,
    required String aspectRatio,
    String? imageSize,
    String? thinkingLevel,
  }) {
    final parts = <Map<String, dynamic>>[];
    if (prompt.trim().isNotEmpty) {
      parts.add({'text': prompt.trim()});
    }
    parts.addAll(referenceParts);

    final trimmedAspectRatio = aspectRatio.trim();
    final hasExplicitAspectRatio =
        trimmedAspectRatio.isNotEmpty &&
        trimmedAspectRatio.toLowerCase() != 'auto';
    final safeImageSize = _sanitizeImageSize(imageSize);
    final safeThinkingLevel = _sanitizeThinkingLevel(thinkingLevel);
    final thinkingLevelWireValue = safeThinkingLevel == null
        ? null
        : _thinkingLevelWireValues[safeThinkingLevel];
    final hasImageConfig = hasExplicitAspectRatio || safeImageSize != null;
    final body = <String, dynamic>{
      'contents': [
        {
          'role': 'user',
          'parts': parts,
        },
      ],
      'generationConfig': {
        'responseModalities': ['TEXT', 'IMAGE'],
        if (hasImageConfig)
          'imageConfig': {
            if (hasExplicitAspectRatio) 'aspectRatio': trimmedAspectRatio,
            if (safeImageSize != null) 'imageSize': safeImageSize,
          },
        if (thinkingLevelWireValue != null)
          'thinkingConfig': {'thinkingLevel': thinkingLevelWireValue},
      },
    };
    return jsonEncode(body);
  }

  Future<GeminiImageGenerationResult> _generateSingleImageInternal({
    required int paneIndex,
    required String apiKey,
    required String modelId,
    required String prompt,
    required List<ReferenceImageItem> referenceImages,
    required String aspectRatio,
    String? imageSize,
    String? thinkingLevel,
    List<Map<String, dynamic>>? preEncodedReferenceParts,
    String? preEncodedBody,
    void Function(String status)? onStatusUpdate,
  }) async {
    final stopwatch = Stopwatch()..start();
    if (_isDisposed) {
      stopwatch.stop();
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: '処理がキャンセルされました。',
      );
    }

    final validationError = _validateInputs(
      apiKey: apiKey,
      modelId: modelId,
      prompt: prompt,
      referenceImages: referenceImages,
    );
    if (validationError != null) {
      stopwatch.stop();
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: validationError,
      );
    }

    final normalizedModelId = AppSettings.normalizeModelId(modelId);

    try {
      final String encodedBody;
      if (preEncodedBody != null) {
        encodedBody = preEncodedBody;
      } else {
        final referenceParts =
            preEncodedReferenceParts ??
            await _encodeReferenceParts(referenceImages);
        if (_isDisposed) {
          stopwatch.stop();
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            errorMessage: '処理がキャンセルされました。',
          );
        }
        encodedBody = _buildRequestBodyJson(
          prompt: prompt,
          referenceParts: referenceParts,
          aspectRatio: aspectRatio,
          imageSize: imageSize,
          thinkingLevel: thinkingLevel,
        );
      }

      final uri = Uri.parse(
        '$_baseUrl/${Uri.encodeComponent(normalizedModelId)}:generateContent',
      );
      final headers = {
        'Content-Type': 'application/json',
        'x-goog-api-key': apiKey.trim(),
      };

      http.Response? response;
      Object? lastTransportError;
      for (var attempt = 0; attempt <= _maxRetries; attempt++) {
        if (_isDisposed) {
          stopwatch.stop();
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            errorMessage: '処理がキャンセルされました。',
          );
        }

        final cooldownOk = await _waitForSharedCooldownIfNeeded(
          onStatusUpdate: onStatusUpdate,
        );
        if (!cooldownOk || _isDisposed) {
          stopwatch.stop();
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            errorMessage: '処理がキャンセルされました。',
          );
        }

        if (attempt > 0) {
          onStatusUpdate?.call('リトライ送信中 ($attempt/$_maxRetries)...');
        }

        try {
          response = await _client
              .post(uri, headers: headers, body: encodedBody)
              .timeout(const Duration(seconds: 120));
          lastTransportError = null;
        } on TimeoutException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries && !_isDisposed) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            onStatusUpdate?.call(
              'タイムアウト: ${(delayMs / 1000).toStringAsFixed(1)}s後に再試行 (${attempt + 1}/$_maxRetries)',
            );
            final ok = await _delayCancellable(delayMs);
            if (!ok) {
              stopwatch.stop();
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                errorMessage: '処理がキャンセルされました。',
              );
            }
            continue;
          }
          rethrow;
        } on http.ClientException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries && !_isDisposed) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            onStatusUpdate?.call(
              '通信エラー: ${(delayMs / 1000).toStringAsFixed(1)}s後に再試行 (${attempt + 1}/$_maxRetries)',
            );
            final ok = await _delayCancellable(delayMs);
            if (!ok) {
              stopwatch.stop();
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                errorMessage: '処理がキャンセルされました。',
              );
            }
            continue;
          }
          rethrow;
        } on IOException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries && !_isDisposed) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            onStatusUpdate?.call(
              '通信エラー: ${(delayMs / 1000).toStringAsFixed(1)}s後に再試行 (${attempt + 1}/$_maxRetries)',
            );
            final ok = await _delayCancellable(delayMs);
            if (!ok) {
              stopwatch.stop();
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                errorMessage: '処理がキャンセルされました。',
              );
            }
            continue;
          }
          rethrow;
        }

        if (_isDisposed) {
          stopwatch.stop();
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            errorMessage: '処理がキャンセルされました。',
          );
        }

        if (_retryableStatusCodes.contains(response.statusCode)) {
          final delayMs = _computeRetryDelayMs(
            attempt: attempt,
            retryAfterHeader: response.headers['retry-after'],
          );
          if (response.statusCode == 429 && attempt < _maxRetries) {
            _recordRateLimitCooldown(delayMs);
          }
          if (attempt < _maxRetries) {
            final reason = response.statusCode == 429
                ? 'レート制限(429)'
                : 'サーバー混雑(${response.statusCode})';
            onStatusUpdate?.call(
              '$reason: ${(delayMs / 1000).toStringAsFixed(1)}s後に再試行 (${attempt + 1}/$_maxRetries)',
            );
            final ok = await _delayCancellable(delayMs);
            if (!ok) {
              stopwatch.stop();
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                errorMessage: '処理がキャンセルされました。',
              );
            }
            continue;
          }
        }
        break;
      }

      if (response == null) {
        stopwatch.stop();
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: '通信エラー: ${lastTransportError ?? '不明なエラー'}',
        );
      }

      stopwatch.stop();
      if (_isDisposed) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: '処理がキャンセルされました。',
        );
      }

      final responseText = utf8.decode(
        response.bodyBytes,
        allowMalformed: true,
      );
      final decoded = _tryDecodeJson(responseText);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final errorObj = decoded?['error'];
        final apiMsg = (errorObj is Map ? errorObj['message'] : null)
                ?.toString() ??
            'HTTP ${response.statusCode}';
        final prefix = switch (response.statusCode) {
          429 => 'レート制限 (429)',
          401 || 403 => 'アクセス制限/権限エラー (${response.statusCode})',
          _ => 'API エラー (${response.statusCode})',
        };
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: '$prefix: $apiMsg',
        );
      }
      // A successful request only proves the cooldown is over for this pane.
      // Do not clear a fresher 429 cooldown recorded by another parallel pane,
      // otherwise the remaining panes retry immediately and amplify the limit.
      final cooldownUntil = _rateLimitCooldownUntil;
      if (cooldownUntil == null || !cooldownUntil.isAfter(DateTime.now())) {
        _rateLimitCooldownUntil = null;
      }

      if (decoded == null) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: 'API レスポンスの JSON 解析に失敗しました。',
        );
      }

      final candidates = decoded['candidates'];
      if (candidates is! List || candidates.isEmpty) {
        final feedback = decoded['promptFeedback'];
        final blockReason = (feedback is Map ? feedback['blockReason'] : null)
            ?.toString();
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: blockReason != null
              ? '安全フィルタによりブロックされました ($blockReason)'
              : 'レスポンスに候補が含まれていませんでした。',
        );
      }

      final firstCandidate = candidates.first;
      final content = firstCandidate is Map ? firstCandidate['content'] : null;
      final rawParts = content is Map ? content['parts'] : null;
      final responseParts = rawParts is List ? rawParts : const <dynamic>[];

      Uint8List? imageBytes;
      String mimeType = 'image/png';
      final textBuffer = StringBuffer();

      for (final part in responseParts) {
        if (part is! Map) continue;
        // Skip model intermediate thinking parts (rough drafts / thought logs)
        // returned by Gemini 3 / Nano Banana thinking models.
        if (part['thought'] == true) continue;

        final inlineData = part['inlineData'] ?? part['inline_data'];
        if (inlineData is Map &&
            inlineData['data'] is String &&
            imageBytes == null) {
          final rawMime =
              (inlineData['mimeType'] ?? inlineData['mime_type'])?.toString();
          final trimmedMime = rawMime?.trim().toLowerCase() ?? '';
          final isSupportedImageMime =
              trimmedMime.isEmpty ||
              (trimmedMime.startsWith('image/') &&
                  !trimmedMime.contains('svg'));
          if (isSupportedImageMime) {
            try {
              final rawData = ImageMediaUtils.normalizeBase64Data(
                inlineData['data'] as String,
              );
              final decodedBytes =
                  rawData.length >= _computeBase64ThresholdLength
                  ? await compute(base64Decode, rawData)
                  : base64Decode(rawData);
              if (_isDisposed) {
                return GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: stopwatch.elapsedMilliseconds,
                  errorMessage: '処理がキャンセルされました。',
                );
              }
              if (decodedBytes.isEmpty) {
                return GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: stopwatch.elapsedMilliseconds,
                  errorMessage: 'API レスポンスの画像データが空でした。',
                );
              }
              imageBytes = decodedBytes;
            } on FormatException {
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                errorMessage: 'API レスポンスの画像データ（Base64）が破損しています。',
              );
            }
            mimeType = ImageMediaUtils.sanitizeMimeType(rawMime);
          }
        }
        if (part['text'] is String) {
          if (textBuffer.isNotEmpty) textBuffer.writeln();
          textBuffer.write(part['text']);
        }
      }

      if (imageBytes == null) {
        final finishReason = firstCandidate is Map
            ? firstCandidate['finishReason']?.toString()
            : null;
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          captionText: textBuffer.isEmpty ? null : textBuffer.toString(),
          errorMessage: textBuffer.isNotEmpty
              ? '画像が返されませんでした（テキスト応答: ${textBuffer.toString()}）'
              : (finishReason != null && finishReason != 'STOP'
                    ? '画像が返されませんでした (finishReason: $finishReason)'
                    : 'レスポンスに画像データが含まれていませんでした。'),
        );
      }

      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        imageBytes: imageBytes,
        mimeType: mimeType,
        captionText: textBuffer.isEmpty ? null : textBuffer.toString(),
      );
    } on FormatException catch (e) {
      stopwatch.stop();
      if (_isDisposed) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: '処理がキャンセルされました。',
        );
      }
      // Reference/size/format validation errors are user-facing, not
      // transport failures.
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: e.message,
      );
    } catch (e) {
      stopwatch.stop();
      if (_isDisposed) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: '処理がキャンセルされました。',
        );
      }
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: '通信エラー: $e',
      );
    }
  }

  Future<List<GeminiImageGenerationResult>> generateParallel({
    required List<int> paneIndices,
    required String apiKey,
    required String modelId,
    required String prompt,
    required List<ReferenceImageItem> referenceImages,
    required String aspectRatio,
    String? imageSize,
    String? thinkingLevel,
    Map<int, String>? perPanePrompts,
    Map<int, String>? perPaneModelIds,
    Map<int, String?>? perPaneImageSizes,
    Map<int, String?>? perPaneThinkingLevels,
    int staggerIntervalMs = 0,
    void Function(int paneIndex)? onPaneStarted,
    void Function(int paneIndex, String status)? onPaneStatusUpdate,
    FutureOr<void> Function(GeminiImageGenerationResult result)? onPaneCompleted,
  }) async {
    if (paneIndices.isEmpty) {
      return const [];
    }
    if (_isDisposed) {
      final results = <GeminiImageGenerationResult>[];
      for (final paneIndex in paneIndices) {
        final cancelled = GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: 0,
          errorMessage: '処理がキャンセルされました。',
        );
        await onPaneCompleted?.call(cancelled);
        results.add(cancelled);
      }
      return results;
    }

    String resolvePanePrompt(int paneIndex) =>
        (perPanePrompts?[paneIndex] ?? prompt).trim();
    String resolvePaneModelId(int paneIndex) =>
        AppSettings.normalizeModelId(perPaneModelIds?[paneIndex] ?? modelId);
    String? resolvePaneImageSize(int paneIndex) {
      if (perPaneImageSizes != null &&
          perPaneImageSizes.containsKey(paneIndex)) {
        return perPaneImageSizes[paneIndex];
      }
      return imageSize;
    }

    String? resolvePaneThinkingLevel(int paneIndex) {
      if (perPaneThinkingLevels != null &&
          perPaneThinkingLevels.containsKey(paneIndex)) {
        return perPaneThinkingLevels[paneIndex];
      }
      return thinkingLevel;
    }

    final paneValidationErrors = <int, String>{};
    for (final paneIndex in paneIndices) {
      final err = _validateInputs(
        apiKey: apiKey,
        modelId: resolvePaneModelId(paneIndex),
        prompt: resolvePanePrompt(paneIndex),
        referenceImages: referenceImages,
      );
      if (err != null) {
        paneValidationErrors[paneIndex] = err;
      }
    }
    if (paneValidationErrors.length == paneIndices.length) {
      final results = <GeminiImageGenerationResult>[];
      for (final paneIndex in paneIndices) {
        final result = GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: 0,
          errorMessage: paneValidationErrors[paneIndex]!,
        );
        await onPaneCompleted?.call(result);
        results.add(result);
      }
      return results;
    }

    List<Map<String, dynamic>> preEncodedReferenceParts = const [];
    if (referenceImages.isNotEmpty) {
      try {
        preEncodedReferenceParts = await _encodeReferenceParts(referenceImages);
      } on FormatException catch (e) {
        final msg = _isDisposed ? '処理がキャンセルされました。' : e.message;
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in paneIndices) {
          final result = GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: 0,
            errorMessage: msg,
          );
          await onPaneCompleted?.call(result);
          results.add(result);
        }
        return results;
      } catch (e) {
        final msg = _isDisposed
            ? '処理がキャンセルされました。'
            : '参照画像の読み込みに失敗しました: $e';
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in paneIndices) {
          final result = GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: 0,
            errorMessage: msg,
          );
          await onPaneCompleted?.call(result);
          results.add(result);
        }
        return results;
      }
    }

    if (_isDisposed) {
      final results = <GeminiImageGenerationResult>[];
      for (final paneIndex in paneIndices) {
        final cancelled = GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: 0,
          errorMessage: '処理がキャンセルされました。',
        );
        await onPaneCompleted?.call(cancelled);
        results.add(cancelled);
      }
      return results;
    }

    final basePrompt = prompt.trim();
    final baseModelId = AppSettings.normalizeModelId(modelId);
    final sharedEncodedBody = _buildRequestBodyJson(
      prompt: basePrompt,
      referenceParts: preEncodedReferenceParts,
      aspectRatio: aspectRatio,
      imageSize: imageSize,
      thinkingLevel: thinkingLevel,
    );

    final safeStaggerMs = staggerIntervalMs < 0 ? 0 : staggerIntervalMs;
    final futures = <Future<GeminiImageGenerationResult>>[];
    for (var order = 0; order < paneIndices.length; order++) {
      final paneIndex = paneIndices[order];
      final delayMs = order * safeStaggerMs;
      futures.add(() async {
        final paneValidationErr = paneValidationErrors[paneIndex];
        if (paneValidationErr != null) {
          final errResult = GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: 0,
            errorMessage: paneValidationErr,
          );
          await onPaneCompleted?.call(errResult);
          return errResult;
        }
        if (delayMs > 0) {
          final shouldProceed = await _delayCancellable(delayMs);
          if (!shouldProceed) {
            final cancelled = GeminiImageGenerationResult(
              paneIndex: paneIndex,
              durationMs: 0,
              errorMessage: '処理がキャンセルされました。',
            );
            await onPaneCompleted?.call(cancelled);
            return cancelled;
          }
        }
        if (_isDisposed) {
          final cancelled = GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: 0,
            errorMessage: '処理がキャンセルされました。',
          );
          await onPaneCompleted?.call(cancelled);
          return cancelled;
        }
        final panePrompt = resolvePanePrompt(paneIndex);
        final paneModelId = resolvePaneModelId(paneIndex);
        final paneImageSize = resolvePaneImageSize(paneIndex);
        final paneThinkingLevel = resolvePaneThinkingLevel(paneIndex);
        final matchesSharedBody =
            panePrompt == basePrompt &&
            paneModelId == baseModelId &&
            paneImageSize == imageSize &&
            paneThinkingLevel == thinkingLevel;
        final bodyForPane = matchesSharedBody
            ? sharedEncodedBody
            : _buildRequestBodyJson(
                prompt: panePrompt,
                referenceParts: preEncodedReferenceParts,
                aspectRatio: aspectRatio,
                imageSize: paneImageSize,
                thinkingLevel: paneThinkingLevel,
              );
        onPaneStarted?.call(paneIndex);
        final result = await _generateSingleImageInternal(
          paneIndex: paneIndex,
          apiKey: apiKey,
          modelId: paneModelId,
          prompt: panePrompt,
          referenceImages: referenceImages,
          aspectRatio: aspectRatio,
          imageSize: paneImageSize,
          thinkingLevel: paneThinkingLevel,
          preEncodedReferenceParts: preEncodedReferenceParts,
          preEncodedBody: bodyForPane,
          onStatusUpdate: onPaneStatusUpdate == null
              ? null
              : (status) => onPaneStatusUpdate(paneIndex, status),
        );
        await onPaneCompleted?.call(result);
        return result;
      }());
    }
    return Future.wait(futures);
  }

  Future<(bool ok, String message)> testConnection({
    required String apiKey,
    required String modelId,
  }) async {
    if (_isDisposed) {
      return (false, '接続テストはキャンセルされました。');
    }
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) {
      return (false, 'API キーを入力してください。');
    }
    if (!AppSettings.isValidApiKey(trimmedKey)) {
      return (false, 'API キーに無効な制御文字が含まれているか、長すぎます。');
    }
    final normalizedModelId = AppSettings.normalizeModelId(modelId);
    if (normalizedModelId.isEmpty) {
      return (false, 'モデル ID を入力してください。');
    }
    if (!AppSettings.isValidModelId(normalizedModelId)) {
      return (false, 'モデル ID に無効な文字が含まれています。');
    }
    try {
      final uri = Uri.parse(
        '$_baseUrl/${Uri.encodeComponent(normalizedModelId)}',
      );
      final response = await _client
          .get(
            uri,
            headers: {'x-goog-api-key': trimmedKey},
          )
          .timeout(const Duration(seconds: 20));
      if (_isDisposed) {
        return (false, '接続テストはキャンセルされました。');
      }
      final responseText = utf8.decode(
        response.bodyBytes,
        allowMalformed: true,
      );
      final decoded = _tryDecodeJson(responseText);
      if (response.statusCode == 200) {
        if (decoded == null) {
          return (false, '接続失敗: API レスポンスの JSON 解析に失敗しました。');
        }
        final displayName =
            decoded['displayName']?.toString() ?? normalizedModelId;
        return (true, '接続成功: $displayName');
      }
      final errorObj = decoded?['error'];
      final msg = (errorObj is Map ? errorObj['message'] : null)?.toString() ??
          'HTTP ${response.statusCode}';
      return (false, '接続失敗 (${response.statusCode}): $msg');
    } catch (e) {
      if (_isDisposed) {
        return (false, '接続テストはキャンセルされました。');
      }
      return (false, '接続エラー: $e');
    }
  }

  Map<String, dynamic>? _tryDecodeJson(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }
}
