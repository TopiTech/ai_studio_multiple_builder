import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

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
  GeminiApiService({http.Client? httpClient})
    : _client = httpClient ?? http.Client(),
      _ownsClient = httpClient == null;

  final http.Client _client;
  final bool _ownsClient;
  bool _isDisposed = false;
  final Set<Timer> _activeTimers = {};
  final Set<void Function()> _cancelWaiters = {};

  static const int maxSingleReferenceBytes = 20 * 1024 * 1024;
  static const int maxTotalReferenceBytes = 50 * 1024 * 1024;
  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';
  static const Set<String> _supportedImageSizes = {'512', '1K', '2K', '4K'};
  static const Set<String> _supportedThinkingLevels = {
    'minimal',
    'low',
    'medium',
    'high',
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
    final encoded = <Map<String, dynamic>>[];
    var totalBytes = 0;
    var estimatedTotalBytes = 0;
    for (final ref in referenceImages) {
      final declaredLength = await ref.length();
      if (declaredLength == 0) {
        throw FormatException('参照画像「${ref.fileName}」が空です。');
      }
      if (declaredLength > maxSingleReferenceBytes) {
        throw FormatException(
          '参照画像「${ref.fileName}」がサイズ上限 (20MB) を超えています。',
        );
      }
      estimatedTotalBytes += declaredLength;
      if (estimatedTotalBytes > maxTotalReferenceBytes) {
        throw const FormatException('参照画像の合計サイズが上限 (50MB) を超えています。');
      }

      final bytes = await ref.readBytes();
      if (bytes.isEmpty) {
        throw FormatException('参照画像「${ref.fileName}」が空です。');
      }
      if (bytes.length > maxSingleReferenceBytes) {
        throw FormatException(
          '参照画像「${ref.fileName}」がサイズ上限 (20MB) を超えています。',
        );
      }
      totalBytes += bytes.length;
      if (totalBytes > maxTotalReferenceBytes) {
        throw const FormatException('参照画像の合計サイズが上限 (50MB) を超えています。');
      }
      encoded.add({
        'inlineData': {
          'mimeType': ImageMediaUtils.sanitizeMimeType(ref.mimeType),
          'data': base64Encode(bytes),
        },
      });
    }
    return encoded;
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
      return 'Gemini API キーに無効な制御文字が含まれています。';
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
    return null;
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
      final parts = <Map<String, dynamic>>[];
      if (prompt.trim().isNotEmpty) {
        parts.add({'text': prompt.trim()});
      }

      if (preEncodedReferenceParts != null) {
        parts.addAll(preEncodedReferenceParts);
      } else {
        parts.addAll(await _encodeReferenceParts(referenceImages));
      }

      if (_isDisposed) {
        stopwatch.stop();
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: '処理がキャンセルされました。',
        );
      }

      final uri = Uri.parse(
        '$_baseUrl/${Uri.encodeComponent(normalizedModelId)}:generateContent',
      );

      final trimmedAspectRatio = aspectRatio.trim();
      final hasExplicitAspectRatio =
          trimmedAspectRatio.isNotEmpty &&
          trimmedAspectRatio.toLowerCase() != 'auto';
      final safeImageSize = _sanitizeImageSize(imageSize);
      final safeThinkingLevel = _sanitizeThinkingLevel(thinkingLevel);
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
          if (safeThinkingLevel != null)
            'thinkingConfig': {'thinkingLevel': safeThinkingLevel},
        },
      };

      final response = await _client
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'x-goog-api-key': apiKey.trim(),
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 120));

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
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: 'API エラー (${response.statusCode}): $apiMsg',
        );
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
              var rawData = (inlineData['data'] as String).trim();
              if (rawData.contains(RegExp(r'\s'))) {
                rawData = rawData.replaceAll(RegExp(r'\s+'), '');
              }
              final decodedBytes = base64Decode(rawData);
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
    } catch (e) {
      stopwatch.stop();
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
    int staggerIntervalMs = 0,
    void Function(int paneIndex)? onPaneStarted,
    FutureOr<void> Function(GeminiImageGenerationResult result)? onPaneCompleted,
  }) async {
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

    final validationError = _validateInputs(
      apiKey: apiKey,
      modelId: modelId,
      prompt: prompt,
      referenceImages: referenceImages,
    );
    if (validationError != null) {
      final results = <GeminiImageGenerationResult>[];
      for (final paneIndex in paneIndices) {
        final result = GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: 0,
          errorMessage: validationError,
        );
        await onPaneCompleted?.call(result);
        results.add(result);
      }
      return results;
    }

    List<Map<String, dynamic>>? preEncodedReferenceParts;
    if (referenceImages.isNotEmpty) {
      try {
        preEncodedReferenceParts = await _encodeReferenceParts(referenceImages);
      } catch (e) {
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in paneIndices) {
          final result = GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: 0,
            errorMessage: '参照画像の読み込みに失敗しました: $e',
          );
          await onPaneCompleted?.call(result);
          results.add(result);
        }
        return results;
      }
    }

    final safeStaggerMs = staggerIntervalMs < 0 ? 0 : staggerIntervalMs;
    final futures = <Future<GeminiImageGenerationResult>>[];
    for (var order = 0; order < paneIndices.length; order++) {
      final paneIndex = paneIndices[order];
      final delayMs = order * safeStaggerMs;
      futures.add(() async {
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
        onPaneStarted?.call(paneIndex);
        final result = await _generateSingleImageInternal(
          paneIndex: paneIndex,
          apiKey: apiKey,
          modelId: modelId,
          prompt: prompt,
          referenceImages: referenceImages,
          aspectRatio: aspectRatio,
          imageSize: imageSize,
          thinkingLevel: thinkingLevel,
          preEncodedReferenceParts: preEncodedReferenceParts,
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
      return (false, 'API キーに無効な制御文字が含まれています。');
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
