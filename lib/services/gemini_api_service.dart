import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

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

  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';

  void dispose() {
    if (_ownsClient) {
      _client.close();
    }
  }

  Future<GeminiImageGenerationResult> generateSingleImage({
    required int paneIndex,
    required String apiKey,
    required String modelId,
    required String prompt,
    required List<ReferenceImageItem> referenceImages,
    required String aspectRatio,
  }) async {
    return _generateSingleImageInternal(
      paneIndex: paneIndex,
      apiKey: apiKey,
      modelId: modelId,
      prompt: prompt,
      referenceImages: referenceImages,
      aspectRatio: aspectRatio,
    );
  }

  Future<GeminiImageGenerationResult> _generateSingleImageInternal({
    required int paneIndex,
    required String apiKey,
    required String modelId,
    required String prompt,
    required List<ReferenceImageItem> referenceImages,
    required String aspectRatio,
    List<Map<String, dynamic>>? preEncodedReferenceParts,
  }) async {
    final stopwatch = Stopwatch()..start();
    if (apiKey.trim().isEmpty) {
      stopwatch.stop();
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: 'Gemini API キーが未設定です。設定画面から入力してください。',
      );
    }
    if (modelId.trim().isEmpty) {
      stopwatch.stop();
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: 'モデル ID が未設定です。設定画面から指定してください。',
      );
    }

    try {
      final parts = <Map<String, dynamic>>[];
      if (prompt.trim().isNotEmpty) {
        parts.add({'text': prompt.trim()});
      }

      if (preEncodedReferenceParts != null) {
        parts.addAll(preEncodedReferenceParts);
      } else {
        for (final ref in referenceImages) {
          final base64Data = await ref.readBase64();
          parts.add({
            'inlineData': {
              'mimeType': ref.mimeType,
              'data': base64Data,
            },
          });
        }
      }

      if (parts.isEmpty) {
        stopwatch.stop();
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: 'プロンプトまたは参照画像を入力してください。',
        );
      }

      final uri = Uri.parse(
        '$_baseUrl/${Uri.encodeComponent(modelId.trim())}:generateContent',
      );

      final body = <String, dynamic>{
        'contents': [
          {
            'role': 'user',
            'parts': parts,
          },
        ],
        'generationConfig': {
          'responseModalities': ['TEXT', 'IMAGE'],
          if (aspectRatio.trim().isNotEmpty && aspectRatio != 'auto')
            'imageConfig': {
              'aspectRatio': aspectRatio,
            },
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
        final inlineData = part['inlineData'] ?? part['inline_data'];
        if (inlineData is Map &&
            inlineData['data'] is String &&
            imageBytes == null) {
          try {
            final decodedBytes = base64Decode(inlineData['data'] as String);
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
          mimeType =
              (inlineData['mimeType'] ?? inlineData['mime_type'])?.toString() ??
              'image/png';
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
    int staggerIntervalMs = 0,
    void Function(int paneIndex)? onPaneStarted,
    FutureOr<void> Function(GeminiImageGenerationResult result)? onPaneCompleted,
  }) async {
    List<Map<String, dynamic>>? preEncodedReferenceParts;
    if (referenceImages.isNotEmpty &&
        apiKey.trim().isNotEmpty &&
        modelId.trim().isNotEmpty) {
      try {
        final encoded = <Map<String, dynamic>>[];
        for (final ref in referenceImages) {
          final base64Data = await ref.readBase64();
          encoded.add({
            'inlineData': {
              'mimeType': ref.mimeType,
              'data': base64Data,
            },
          });
        }
        preEncodedReferenceParts = encoded;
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
          await Future<void>.delayed(Duration(milliseconds: delayMs));
        }
        onPaneStarted?.call(paneIndex);
        final result = await _generateSingleImageInternal(
          paneIndex: paneIndex,
          apiKey: apiKey,
          modelId: modelId,
          prompt: prompt,
          referenceImages: referenceImages,
          aspectRatio: aspectRatio,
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
    if (apiKey.trim().isEmpty) {
      return (false, 'API キーを入力してください。');
    }
    if (modelId.trim().isEmpty) {
      return (false, 'モデル ID を入力してください。');
    }
    try {
      final uri = Uri.parse(
        '$_baseUrl/${Uri.encodeComponent(modelId.trim())}',
      );
      final response = await _client
          .get(
            uri,
            headers: {'x-goog-api-key': apiKey.trim()},
          )
          .timeout(const Duration(seconds: 20));
      final responseText = utf8.decode(
        response.bodyBytes,
        allowMalformed: true,
      );
      final decoded = _tryDecodeJson(responseText);
      if (response.statusCode == 200) {
        final displayName =
            decoded?['displayName']?.toString() ?? modelId.trim();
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
