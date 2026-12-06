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
    : _client = httpClient ?? http.Client();

  final http.Client _client;

  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';

  Future<GeminiImageGenerationResult> generateSingleImage({
    required int paneIndex,
    required String apiKey,
    required String modelId,
    required String prompt,
    required List<ReferenceImageItem> referenceImages,
    required String aspectRatio,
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

    try {
      final parts = <Map<String, dynamic>>[];
      if (prompt.trim().isNotEmpty) {
        parts.add({'text': prompt.trim()});
      }

      for (final ref in referenceImages) {
        final base64Data = await ref.readBase64();
        parts.add({
          'inlineData': {
            'mimeType': ref.mimeType,
            'data': base64Data,
          },
        });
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

      final decoded = _tryDecodeJson(response.body);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final apiMsg =
            decoded?['error']?['message']?.toString() ??
            'HTTP ${response.statusCode}';
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: 'API エラー (${response.statusCode}): $apiMsg',
        );
      }

      final candidates = decoded?['candidates'];
      if (candidates is! List || candidates.isEmpty) {
        final blockReason =
            decoded?['promptFeedback']?['blockReason']?.toString();
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: blockReason != null
              ? '安全フィルタによりブロックされました ($blockReason)'
              : 'レスポンスに候補が含まれていませんでした。',
        );
      }

      final responseParts =
          candidates.first['content']?['parts'] as List<dynamic>? ?? const [];

      Uint8List? imageBytes;
      String mimeType = 'image/png';
      final textBuffer = StringBuffer();

      for (final part in responseParts) {
        if (part is! Map<String, dynamic>) continue;
        final inlineData = part['inlineData'] ?? part['inline_data'];
        if (inlineData is Map<String, dynamic> &&
            inlineData['data'] is String &&
            imageBytes == null) {
          imageBytes = base64Decode(inlineData['data'] as String);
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
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          captionText: textBuffer.isEmpty ? null : textBuffer.toString(),
          errorMessage: textBuffer.isNotEmpty
              ? '画像が返されませんでした（テキスト応答: ${textBuffer.toString()}）'
              : 'レスポンスに画像データが含まれていませんでした。',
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
    void Function(GeminiImageGenerationResult result)? onPaneCompleted,
  }) async {
    final futures = paneIndices.map((paneIndex) async {
      final result = await generateSingleImage(
        paneIndex: paneIndex,
        apiKey: apiKey,
        modelId: modelId,
        prompt: prompt,
        referenceImages: referenceImages,
        aspectRatio: aspectRatio,
      );
      onPaneCompleted?.call(result);
      return result;
    });
    return Future.wait(futures);
  }

  Future<(bool ok, String message)> testConnection({
    required String apiKey,
    required String modelId,
  }) async {
    if (apiKey.trim().isEmpty) {
      return (false, 'API キーを入力してください。');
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
      final decoded = _tryDecodeJson(response.body);
      if (response.statusCode == 200) {
        final displayName =
            decoded?['displayName']?.toString() ?? modelId.trim();
        return (true, '接続成功: $displayName');
      }
      final msg =
          decoded?['error']?['message']?.toString() ??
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
