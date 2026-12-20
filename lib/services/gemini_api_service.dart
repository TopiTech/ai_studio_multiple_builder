import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../utils/reference_image_compressor.dart';

String _encodeJsonPayload(Object? value) => jsonEncode(value);

Uint8List _encodeUtf8Payload(String value) => utf8.encode(value);

Map<String, dynamic>? _decodeJsonUtf8Object(Uint8List bytes) {
  try {
    final text = utf8.decode(bytes, allowMalformed: true);
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

({Uint8List bytes, String? mimeType})? _validateStripAndDecodeBase64(
  ({String raw, String? declaredMime}) args,
) {
  final validated = ImageMediaUtils.tryStripDataUriAndValidate(
    args.raw,
    declaredMime: args.declaredMime,
  );
  if (validated == null) return null;
  final decodedBytes = base64Decode(validated.base64Data);
  return (bytes: decodedBytes, mimeType: validated.mimeType);
}

class GeminiCancelToken {
  bool _isCancelled = false;
  final Set<void Function()> _listeners = {};
  final Set<http.Client> _attachedClients = {};

  bool get isCancelled => _isCancelled;

  void addListener(void Function() listener) {
    if (_isCancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void attachClient(http.Client client) {
    if (_isCancelled) {
      try {
        client.close();
      } catch (_) {}
      return;
    }
    _attachedClients.add(client);
  }

  void detachClient(http.Client client) {
    _attachedClients.remove(client);
  }

  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    for (final client in _attachedClients.toList()) {
      try {
        client.close();
      } catch (_) {}
    }
    _attachedClients.clear();
    for (final listener in _listeners.toList()) {
      try {
        listener();
      } catch (_) {}
    }
    _listeners.clear();
  }
}

class _CancelledException implements Exception {
  const _CancelledException();
}

class _ResumableSessionRestartException implements Exception {
  const _ResumableSessionRestartException(this.reason);
  final String reason;
}

class _BoundedHttpResponse {
  const _BoundedHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
}

class _PreparedReference {
  _PreparedReference({
    required this.fileName,
    required this.bytes,
    required this.mimeType,
  }) : length = bytes!.length;

  final String fileName;
  Uint8List? bytes;
  final String mimeType;
  final int length;
}

class _BraceFrame {
  _BraceFrame(this.start);

  final int start;
  bool hasPipe = false;
}

/// Defensively parsed token usage metadata from Gemini API responses.
class GeminiUsageMetadata {
  const GeminiUsageMetadata({
    this.promptTokenCount,
    this.candidatesTokenCount,
    this.thoughtsTokenCount,
    this.totalTokenCount,
  });

  final int? promptTokenCount;
  final int? candidatesTokenCount;
  final int? thoughtsTokenCount;
  final int? totalTokenCount;

  static const double _maxSafeDoubleInt = 9007199254740991.0;

  static int? _parseNonNegativeInt(Object? raw) {
    if (raw == null || raw is bool) return null;
    if (raw is int) return raw >= 0 ? raw : null;
    if (raw is double) {
      if (!raw.isFinite ||
          raw < 0 ||
          raw != raw.truncateToDouble() ||
          raw > _maxSafeDoubleInt) {
        return null;
      }
      return raw.toInt();
    }
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return null;
      final parsedInt = int.tryParse(trimmed);
      if (parsedInt != null) return parsedInt >= 0 ? parsedInt : null;
      final parsedDouble = double.tryParse(trimmed);
      if (parsedDouble != null &&
          parsedDouble.isFinite &&
          parsedDouble >= 0 &&
          parsedDouble == parsedDouble.truncateToDouble() &&
          parsedDouble <= _maxSafeDoubleInt) {
        return parsedDouble.toInt();
      }
    }
    return null;
  }

  static GeminiUsageMetadata? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final prompt = _parseNonNegativeInt(raw['promptTokenCount']);
    final candidates = _parseNonNegativeInt(raw['candidatesTokenCount']);
    final thoughts = _parseNonNegativeInt(raw['thoughtsTokenCount']);
    final total = _parseNonNegativeInt(raw['totalTokenCount']);
    if (prompt == null &&
        candidates == null &&
        thoughts == null &&
        total == null) {
      return null;
    }
    return GeminiUsageMetadata(
      promptTokenCount: prompt,
      candidatesTokenCount: candidates,
      thoughtsTokenCount: thoughts,
      totalTokenCount: total,
    );
  }
}

class GeminiImageGenerationResult {
  const GeminiImageGenerationResult({
    required this.paneIndex,
    required this.durationMs,
    this.imageBytes,
    this.mimeType = 'image/png',
    this.extraImages = const [],
    this.captionText,
    this.errorMessage,
    this.isCancelled = false,
    this.usageMetadata,
  });

  final int paneIndex;
  final int durationMs;
  final Uint8List? imageBytes;
  final String mimeType;
  final List<({Uint8List bytes, String mimeType})> extraImages;
  final String? captionText;
  final String? errorMessage;
  final bool isCancelled;
  final GeminiUsageMetadata? usageMetadata;

  List<({Uint8List bytes, String mimeType})> get allImages {
    final primary = imageBytes;
    if (primary == null) return const [];
    if (extraImages.isEmpty) {
      return [(bytes: primary, mimeType: mimeType)];
    }
    return [(bytes: primary, mimeType: mimeType), ...extraImages];
  }

  bool get isSuccess =>
      imageBytes != null &&
      imageBytes!.isNotEmpty &&
      errorMessage == null &&
      !isCancelled;
}

class GeminiPromptOptimizationResult {
  const GeminiPromptOptimizationResult({
    this.optimizedPrompt,
    this.errorMessage,
    this.isCancelled = false,
    this.durationMs = 0,
    this.usageMetadata,
  });

  final String? optimizedPrompt;
  final String? errorMessage;
  final bool isCancelled;
  final int durationMs;
  final GeminiUsageMetadata? usageMetadata;

  bool get isSuccess =>
      optimizedPrompt != null &&
      optimizedPrompt!.trim().isNotEmpty &&
      errorMessage == null &&
      !isCancelled;
}

class GeminiApiService {
  GeminiApiService({
    http.Client? httpClient,
    this.transientClientFactory,
    int maxRetries = 3,
    int baseRetryDelayMs = 1000,
    Random? random,
  }) : _injectedClient = httpClient,
       _maxRetries = maxRetries.clamp(0, 6),
       _baseRetryDelayMs = baseRetryDelayMs.clamp(50, 30000),
       _random = random ?? Random();

  final http.Client? _injectedClient;
  final http.Client Function()? transientClientFactory;
  final int _maxRetries;
  final int _baseRetryDelayMs;
  final Random _random;
  bool _isDisposed = false;
  final Map<String, DateTime> _rateLimitCooldownUntilByScope = {};
  final Set<Timer> _activeTimers = {};
  final Set<void Function()> _cancelWaiters = {};

  ({http.Client client, bool isTransient}) _acquireClient() {
    final factory = transientClientFactory;
    if (factory != null) {
      return (client: factory(), isTransient: true);
    }
    final injected = _injectedClient;
    if (injected != null) {
      return (client: injected, isTransient: false);
    }
    return (client: http.Client(), isTransient: true);
  }

  /// Test visibility for whether any scoped 429 cooldown is currently active.
  @visibleForTesting
  bool get hasActiveRateLimitCooldown {
    final now = DateTime.now();
    _rateLimitCooldownUntilByScope.removeWhere((_, until) => !until.isAfter(now));
    return _rateLimitCooldownUntilByScope.isNotEmpty;
  }

  // Gemini inline image requests have traditionally been limited to a 20MB total
  // request body (prompt + base64 data). Keep the inline reference budget near
  // 14MB to protect mobile memory; larger inputs can fall back to the Gemini
  // Files API upload flow when useFilesApiFallback is enabled.
  static const int maxSingleReferenceBytes = 14 * 1024 * 1024;
  static const int maxTotalReferenceBytes = 14 * 1024 * 1024;
  static const int maxFilesApiSingleBytes = 100 * 1024 * 1024;
  static const int maxFilesApiTotalBytes = 250 * 1024 * 1024;
  static const int maxReferenceImageCount = 14;
  static const Set<String> supportedReferenceMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/webp',
    'image/heic',
    'image/heif',
  };
  static const int _computeThresholdBytes = 512 * 1024;
  static const int _maxMetadataResponseBytes = 1 * 1024 * 1024;
  static const int _maxGenerateImageResponseBytes = 96 * 1024 * 1024;
  static const int _maxPromptInputLength = 16000;
  static const int _maxPromptOutputLength = 16000;
  static const int _maxOptimizeOutputTokens = 2048;
  static const int _maxSanitizedErrorLength = 500;
  static const int _maxRetryDelayMs = 60000;
  static const int _maxFileStatePollAttempts = 5;
  static const int _fileStatePollDelayMs = 1000;
  static const Set<int> _idempotentRetryableStatusCodes = {
    429,
    500,
    502,
    503,
    504,
  };
  static const Set<int> _nonIdempotentRetryableStatusCodes = {429, 503};
  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';
  static const String _filesUploadUrl =
      'https://generativelanguage.googleapis.com/upload/v1beta/files';
  static const String _filesBaseUrl =
      'https://generativelanguage.googleapis.com/v1beta';
  static const String _filesUploadHost = 'generativelanguage.googleapis.com';
  static const String _filesUploadCooldownScope = 'files_upload';
  static final RegExp _validFileIdPattern = RegExp(r'^[a-zA-Z0-9._-]+$');
  static const int _maxUploadedFileIdLength = 128;

  static String? _extractValidUploadedFileId(String rawName) {
    final trimmed = rawName.trim();
    if (!trimmed.startsWith('files/')) return null;
    final fileId = trimmed.substring('files/'.length);
    if (fileId.isEmpty ||
        fileId.length > _maxUploadedFileIdLength ||
        fileId == '.' ||
        fileId == '..' ||
        !_validFileIdPattern.hasMatch(fileId)) {
      return null;
    }
    return fileId;
  }
  static const Set<String> _supportedImageSizes = {'512', '1K', '2K', '4K', '8K'};
  static final Set<String> _supportedExplicitAspectRatios = {
    for (final ratio in AppSettings.supportedAspectRatios)
      if (ratio != 'auto') ratio,
  };
  static const Set<String> _supportedThinkingLevels = {
    'minimal',
    'low',
    'medium',
    'high',
  };
  static final RegExp _controlOrWhitespacePattern = RegExp(
    r'[\x00-\x20\x7F\u0080-\u009F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]',
  );
  static final RegExp _controlCharsPattern = RegExp(
    r'[\x00-\x1F\x7F\u0080-\u009F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]',
  );
  static final RegExp _retryAfterSecondsPattern = RegExp(
    r'^([+-]?)(\d+)(?:\.(\d+))?$',
  );
  static final RegExp _querySecretPattern = RegExp(
    r'''([?&](?:key|api_key|upload_id|access_token)=)[^&\s"'<>]+''',
    caseSensitive: false,
  );
  static final RegExp _fencedBlockOpenPattern = RegExp(
    r'^```[a-zA-Z0-9_-]*\r?\n',
  );
  static final RegExp _fencedBlockClosePattern = RegExp(r'\r?\n```$');

  /// generateContent uses protobuf enum names (uppercase) for thinkingLevel,
  /// while the app and the WebView bridge keep the lower-case UI value.
  static const Map<String, String> _thinkingLevelWireValues = {
    'minimal': 'MINIMAL',
    'low': 'LOW',
    'medium': 'MEDIUM',
    'high': 'HIGH',
  };

  static String _modelCooldownScope(String normalizedModelId) =>
      'model:$normalizedModelId';

  static String? _sanitizeImageSize(String? raw) {
    final normalized = raw?.trim().toUpperCase() ?? '';
    return _supportedImageSizes.contains(normalized) ? normalized : null;
  }

  static String? _sanitizeThinkingLevel(String? raw) {
    final normalized = raw?.trim().toLowerCase() ?? '';
    return _supportedThinkingLevels.contains(normalized) ? normalized : null;
  }

  /// Accepts only aspect ratios declared in [AppSettings.supportedAspectRatios]
  /// (excluding `auto`). Malformed or unsupported values return null so the
  /// request omits `imageConfig.aspectRatio` instead of failing with HTTP 400.
  static String? _sanitizeAspectRatio(String? raw) {
    final normalized = raw?.trim() ?? '';
    if (normalized.isEmpty || normalized.toLowerCase() == 'auto') {
      return null;
    }
    return _supportedExplicitAspectRatios.contains(normalized)
        ? normalized
        : null;
  }

  static String _classifyHttpErrorPrefix(int statusCode) {
    if (statusCode >= 300 && statusCode < 400) {
      return 'リダイレクト拒否 ($statusCode)';
    }
    return switch (statusCode) {
      400 => 'リクエスト不正 (400)',
      401 => '認証エラー (401)',
      403 => 'アクセス制限/権限エラー (403)',
      404 => 'モデル/リソース未検出 (404)',
      429 => 'レート制限 (429)',
      499 => 'リクエスト中断 (499)',
      500 || 502 || 503 || 504 => 'サーバーエラー ($statusCode)',
      _ => 'API エラー ($statusCode)',
    };
  }

  static bool _isRedirectStatus(int statusCode) =>
      statusCode >= 300 && statusCode < 400;

  static String _sanitizeErrorMessage(
    String raw, {
    String? apiKey,
    int maxLength = _maxSanitizedErrorLength,
  }) {
    var text = raw;
    final trimmedKey = apiKey?.trim() ?? '';
    if (trimmedKey.isNotEmpty) {
      text = text.replaceAll(trimmedKey, '[REDACTED]');
      final queryEncoded = Uri.encodeQueryComponent(trimmedKey);
      if (queryEncoded.isNotEmpty && queryEncoded != trimmedKey) {
        text = text.replaceAll(queryEncoded, '[REDACTED]');
      }
      final componentEncoded = Uri.encodeComponent(trimmedKey);
      if (componentEncoded.isNotEmpty &&
          componentEncoded != trimmedKey &&
          componentEncoded != queryEncoded) {
        text = text.replaceAll(componentEncoded, '[REDACTED]');
      }
    }
    text = text.replaceAll(_querySecretPattern, r'$1[REDACTED]');
    text = text.replaceAll(_controlCharsPattern, ' ').trim();
    if (maxLength > 0 && text.length > maxLength) {
      return '${text.substring(0, maxLength)}...';
    }
    return text;
  }

  static Uri _stripUriSecrets(Uri uri) => Uri(
    scheme: uri.scheme.isEmpty ? null : uri.scheme,
    host: uri.host.isEmpty ? null : uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
  );

  static String _formatTransportError(Object error, {String? apiKey}) {
    String raw;
    if (error is http.ClientException) {
      final uri = error.uri;
      if (uri != null &&
          (uri.hasQuery || uri.fragment.isNotEmpty || uri.userInfo.isNotEmpty)) {
        raw = 'ClientException: ${error.message}, uri=${_stripUriSecrets(uri)}';
      } else {
        raw = error.toString();
      }
    } else if (error is HttpException) {
      final uri = error.uri;
      if (uri != null &&
          (uri.hasQuery || uri.fragment.isNotEmpty || uri.userInfo.isNotEmpty)) {
        raw = 'HttpException: ${error.message}, uri=${_stripUriSecrets(uri)}';
      } else {
        raw = error.toString();
      }
    } else {
      raw = error.toString();
    }
    return _sanitizeErrorMessage(raw, apiKey: apiKey);
  }

  static bool _isPreSendConnectionError(Object error) {
    if (error is! SocketException) return false;
    final msg = error.message.toLowerCase();
    // Exclude post-send / ambiguous disconnection messages to prevent duplicate
    // billed generations on non-idempotent POST requests.
    if (msg.contains('reset') ||
        msg.contains('broken pipe') ||
        msg.contains('aborted')) {
      return false;
    }
    final osCode = error.osError?.errorCode;
    // Common errno / Winsock codes for pre-connection failures:
    // ECONNREFUSED (61/111/10061), ENETUNREACH (51/101/10051),
    // EHOSTUNREACH (65/113/10065).
    if (osCode == 61 ||
        osCode == 111 ||
        osCode == 10061 ||
        osCode == 51 ||
        osCode == 101 ||
        osCode == 10051 ||
        osCode == 65 ||
        osCode == 113 ||
        osCode == 10065) {
      return true;
    }
    return msg.contains('failed host lookup') ||
        msg.contains('connection refused') ||
        msg.contains('network is unreachable') ||
        msg.contains('host is unreachable') ||
        msg.contains('no route to host') ||
        msg.contains('cannot assign requested address') ||
        msg.contains('remote computer refused') ||
        msg.contains('socket is not connected');
  }

  static bool _isValidResumableUploadUrl(String rawHeaderValue) {
    if (rawHeaderValue.isEmpty || _controlCharsPattern.hasMatch(rawHeaderValue)) {
      return false;
    }
    final trimmed = rawHeaderValue.trim();
    if (trimmed.isEmpty ||
        trimmed.length > AppSettings.maxAiStudioUrlLength ||
        trimmed.contains('\\') ||
        _controlOrWhitespacePattern.hasMatch(trimmed)) {
      return false;
    }
    final uploadUri = Uri.tryParse(trimmed);
    if (uploadUri == null) return false;
    if (uploadUri.scheme.toLowerCase() != 'https') return false;
    if (uploadUri.userInfo.isNotEmpty || uploadUri.authority.contains('@')) {
      return false;
    }
    if (uploadUri.host.contains('%')) return false;
    if (uploadUri.hasPort && uploadUri.port != 443) return false;
    final uploadHost = AppSettings.canonicalHost(uploadUri.host);
    return uploadHost == _filesUploadHost;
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
  }

  bool _isCancelled(
    GeminiCancelToken? token, [
    GeminiCancelToken? secondaryToken,
  ]) =>
      _isDisposed ||
      (token?.isCancelled ?? false) ||
      (secondaryToken?.isCancelled ?? false);

  Future<bool> _delayCancellable(
    int delayMs, {
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
  }) {
    if (delayMs <= 0) {
      return Future<bool>.value(!_isCancelled(cancelToken, secondaryToken));
    }
    if (_isCancelled(cancelToken, secondaryToken)) {
      return Future<bool>.value(false);
    }
    final done = Completer<bool>();
    late final Timer timer;
    void cancelAll() {
      _cancelWaiters.remove(cancelAll);
      cancelToken?.removeListener(cancelAll);
      secondaryToken?.removeListener(cancelAll);
      _activeTimers.remove(timer);
      timer.cancel();
      if (!done.isCompleted) done.complete(false);
    }

    timer = Timer(Duration(milliseconds: delayMs), () {
      _activeTimers.remove(timer);
      _cancelWaiters.remove(cancelAll);
      cancelToken?.removeListener(cancelAll);
      secondaryToken?.removeListener(cancelAll);
      if (!done.isCompleted) {
        done.complete(!_isCancelled(cancelToken, secondaryToken));
      }
    });
    _activeTimers.add(timer);
    _cancelWaiters.add(cancelAll);
    cancelToken?.addListener(cancelAll);
    secondaryToken?.addListener(cancelAll);
    return done.future;
  }

  static void _discardStream(Stream<List<int>> stream) {
    final sub = stream.listen(
      (_) {},
      onError: (Object _) {},
      cancelOnError: true,
    );
    unawaited(sub.cancel().catchError((Object _) {}));
  }

  static int? _parseContentLengthHeader(Map<String, String> headers) {
    final raw = _headerValueIgnoreCaseStatic(headers, 'content-length')?.trim();
    if (raw == null || raw.isEmpty) return null;
    final parsed = BigInt.tryParse(raw);
    if (parsed == null || parsed.isNegative) return null;
    return parsed > BigInt.from(0x7FFFFFFFFFFFFFFF)
        ? 0x7FFFFFFFFFFFFFFF
        : parsed.toInt();
  }

  Future<_BoundedHttpResponse> _sendRequestCancellable({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    Object? body,
    required Duration timeout,
    required int maxResponseBytes,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    bool ignoreDisposed = false,
    http.Client? detachedClient,
  }) async {
    bool isAborted() => ignoreDisposed
        ? ((cancelToken?.isCancelled ?? false) ||
            (secondaryToken?.isCancelled ?? false))
        : _isCancelled(cancelToken, secondaryToken);

    if (isAborted()) {
      throw const _CancelledException();
    }

    final Uint8List? encodedBodyBytes;
    if (body == null) {
      encodedBodyBytes = null;
    } else if (body is Uint8List) {
      encodedBodyBytes = body;
    } else if (body is List<int>) {
      encodedBodyBytes = Uint8List.fromList(body);
    } else if (body is String) {
      encodedBodyBytes = body.length >= _computeThresholdBytes
          ? await compute(_encodeUtf8Payload, body)
          : utf8.encode(body);
    } else {
      throw ArgumentError.value(body, 'body', 'Unsupported request body type');
    }

    if (isAborted()) {
      throw const _CancelledException();
    }

    final bool useTransient;
    final http.Client client;
    if (detachedClient != null) {
      useTransient = false;
      client = detachedClient;
    } else {
      final acquired = _acquireClient();
      useTransient = acquired.isTransient;
      client = acquired.client;
    }

    if (useTransient && !ignoreDisposed) {
      cancelToken?.attachClient(client);
      secondaryToken?.attachClient(client);
    }

    final completer = Completer<_BoundedHttpResponse>();
    StreamSubscription<List<int>>? subscription;

    void cancelStream() {
      final sub = subscription;
      subscription = null;
      if (sub != null) {
        unawaited(sub.cancel().catchError((Object _) {}));
      }
    }

    void closeTransientClient() {
      if (useTransient) {
        try {
          client.close();
        } catch (_) {}
      }
    }

    final timeoutTimer = Timer(timeout, () {
      cancelStream();
      closeTransientClient();
      if (!completer.isCompleted) {
        completer.completeError(
          TimeoutException('Request timed out after ${timeout.inSeconds}s'),
        );
      }
    });
    if (!ignoreDisposed) {
      _activeTimers.add(timeoutTimer);
    }

    void onAbort() {
      cancelStream();
      closeTransientClient();
      if (!completer.isCompleted) {
        completer.completeError(const _CancelledException());
      }
    }

    if (!ignoreDisposed) {
      _cancelWaiters.add(onAbort);
    }
    cancelToken?.addListener(onAbort);
    secondaryToken?.addListener(onAbort);

    try {
      final request = http.Request(method, uri);
      request.headers.addAll(headers);
      if (encodedBodyBytes != null) {
        request.bodyBytes = encodedBodyBytes;
      }
      request.followRedirects = false;

      final sendFuture = client.send(request);
      unawaited(
        sendFuture.then<void>(
          (streamed) {
            if (completer.isCompleted) {
              _discardStream(streamed.stream);
              return;
            }
            if (isAborted()) {
              _discardStream(streamed.stream);
              completer.completeError(const _CancelledException());
              return;
            }
            if (_isRedirectStatus(streamed.statusCode)) {
              _discardStream(streamed.stream);
              completer.complete(
                _BoundedHttpResponse(
                  statusCode: streamed.statusCode,
                  headers: streamed.headers,
                  bodyBytes: Uint8List(0),
                ),
              );
              return;
            }
            final declaredLength =
                _parseContentLengthHeader(streamed.headers) ??
                streamed.contentLength;
            if (declaredLength != null && declaredLength > maxResponseBytes) {
              _discardStream(streamed.stream);
              final limitMb = (maxResponseBytes / (1024 * 1024)).toStringAsFixed(0);
              completer.completeError(
                FormatException('API レスポンスサイズが上限 (${limitMb}MB) を超えています。'),
              );
              return;
            }

            final builder = BytesBuilder(copy: false);
            var totalBytes = 0;
            subscription = streamed.stream.listen(
              (chunk) {
                if (completer.isCompleted) return;
                if (chunk.length > maxResponseBytes - totalBytes) {
                  cancelStream();
                  final limitMb =
                      (maxResponseBytes / (1024 * 1024)).toStringAsFixed(0);
                  completer.completeError(
                    FormatException('API レスポンスサイズが上限 (${limitMb}MB) を超えています。'),
                  );
                  return;
                }
                totalBytes += chunk.length;
                builder.add(chunk);
              },
              onError: (Object err, StackTrace st) {
                cancelStream();
                if (!completer.isCompleted) {
                  completer.completeError(err, st);
                }
              },
              onDone: () {
                subscription = null;
                if (!completer.isCompleted) {
                  completer.complete(
                    _BoundedHttpResponse(
                      statusCode: streamed.statusCode,
                      headers: streamed.headers,
                      bodyBytes: builder.takeBytes(),
                    ),
                  );
                }
              },
              cancelOnError: true,
            );
          },
          onError: (Object err, StackTrace st) {
            if (!completer.isCompleted) {
              completer.completeError(err, st);
            }
          },
        ),
      );

      final response = await completer.future;
      if (isAborted()) {
        throw const _CancelledException();
      }
      return response;
    } finally {
      timeoutTimer.cancel();
      if (!ignoreDisposed) {
        _activeTimers.remove(timeoutTimer);
        _cancelWaiters.remove(onAbort);
      }
      cancelToken?.removeListener(onAbort);
      secondaryToken?.removeListener(onAbort);
      if (subscription != null) {
        unawaited(subscription!.cancel().catchError((Object _) {}));
        subscription = null;
      }
      if (useTransient && !ignoreDisposed) {
        cancelToken?.detachClient(client);
        secondaryToken?.detachClient(client);
      }
      closeTransientClient();
    }
  }

  Future<Map<String, dynamic>?> _decodeResponseJson(
    Uint8List bodyBytes,
  ) async {
    if (bodyBytes.isEmpty) return null;
    if (bodyBytes.length >= _computeThresholdBytes) {
      return compute(_decodeJsonUtf8Object, bodyBytes);
    }
    return _decodeJsonUtf8Object(bodyBytes);
  }

  Future<({List<Map<String, dynamic>> parts, List<String> uploadedFileNames})>
  _prepareReferenceParts({
    required List<ReferenceImageItem> referenceImages,
    required String apiKey,
    bool autoResizeReferenceImages = false,
    bool useFilesApiFallback = false,
    int maxResizeDimension = ReferenceImageCompressor.defaultMaxDimension,
    int compressionQuality = ReferenceImageCompressor.defaultJpegQuality,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    if (referenceImages.isEmpty) {
      return (
        parts: const <Map<String, dynamic>>[],
        uploadedFileNames: const <String>[],
      );
    }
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

    final preReadMaxSingle = useFilesApiFallback
        ? maxFilesApiSingleBytes
        : (autoResizeReferenceImages
              ? 50 * 1024 * 1024
              : maxSingleReferenceBytes);
    final preReadMaxTotal = useFilesApiFallback
        ? maxFilesApiTotalBytes
        : (autoResizeReferenceImages
              ? 150 * 1024 * 1024
              : maxTotalReferenceBytes);

    final singleLimitLabel = useFilesApiFallback
        ? 'Files API 上限 (100MB)'
        : (autoResizeReferenceImages
              ? 'リサイズ前サイズ上限 (50MB)'
              : 'サイズ上限 (14MB)');
    final totalLimitLabel = useFilesApiFallback
        ? 'Files API 合計上限 (250MB)'
        : (autoResizeReferenceImages
              ? 'リサイズ前合計上限 (150MB)'
              : '上限 (14MB)');

    await ReferenceImageItem.validateMetadataList(
      referenceImages,
      maxSingleBytes: preReadMaxSingle,
      maxTotalBytes: preReadMaxTotal,
      singleLimitLabel: singleLimitLabel,
      totalLimitLabel: totalLimitLabel,
      isCancelled: () => _isCancelled(cancelToken, secondaryToken),
    );
    if (_isCancelled(cancelToken, secondaryToken)) {
      throw const _CancelledException();
    }

    final prepared = <_PreparedReference>[];
    var runningRawTotal = 0;
    for (final ref in referenceImages) {
      if (_isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      final effectiveMime = ref.effectiveMimeType;
      final resolvedMime = ref.resolvedMimeType;
      if (!resolvedMime.startsWith('image/') ||
          resolvedMime.contains('svg') ||
          !supportedReferenceMimeTypes.contains(effectiveMime)) {
        throw FormatException(
          '未対応の参照画像形式です: ${ref.fileName}'
          '（PNG / JPEG / WebP / HEIC / HEIF に対応）',
        );
      }
      final Uint8List rawBytes;
      try {
        rawBytes = await ref.readBytes();
      } on PathNotFoundException {
        throw FormatException('参照画像ファイルが見つかりません: ${ref.fileName}');
      } on FileSystemException catch (e) {
        throw FormatException(
          '参照画像ファイルを読み込めません: ${ref.fileName} (${e.message})',
        );
      }
      if (_isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      if (rawBytes.isEmpty) {
        throw FormatException('参照画像「${ref.fileName}」が空です。');
      }
      if (rawBytes.length > preReadMaxSingle) {
        throw FormatException(
          '参照画像「${ref.fileName}」が$singleLimitLabelを超えています。',
        );
      }
      final detectedMime = ImageMediaUtils.detectImageMimeFromBytes(rawBytes);
      if (detectedMime == null ||
          !supportedReferenceMimeTypes.contains(detectedMime) ||
          !ImageMediaUtils.isMatchingRasterMime(effectiveMime, rawBytes)) {
        throw FormatException(
          '参照画像「${ref.fileName}」の内容が宣言された画像形式と一致しないか、未対応の形式です。',
        );
      }
      runningRawTotal += rawBytes.length;
      if (runningRawTotal > preReadMaxTotal) {
        throw FormatException('参照画像の合計サイズが$totalLimitLabelを超えています。');
      }
      var finalBytes = rawBytes;
      var finalMime = effectiveMime;
      if (autoResizeReferenceImages) {
        final compressed = await ReferenceImageCompressor.maybeCompress(
          bytes: rawBytes,
          mimeType: effectiveMime,
          maxDimension: maxResizeDimension,
          jpegQuality: compressionQuality,
        );
        finalBytes = compressed.bytes;
        finalMime = compressed.mimeType;
        final postDetected = ImageMediaUtils.detectImageMimeFromBytes(finalBytes);
        if (postDetected == null ||
            !supportedReferenceMimeTypes.contains(postDetected) ||
            !ImageMediaUtils.isMatchingRasterMime(finalMime, finalBytes)) {
          throw FormatException(
            '参照画像「${ref.fileName}」の変換結果が有効な画像形式ではありません。',
          );
        }
      }
      prepared.add(
        _PreparedReference(
          fileName: ref.fileName,
          bytes: finalBytes,
          mimeType: finalMime,
        ),
      );
    }

    var totalBytes = 0;
    var exceedsSingle = false;
    for (final entry in prepared) {
      totalBytes += entry.length;
      if (entry.length > maxSingleReferenceBytes) {
        exceedsSingle = true;
      }
    }
    final exceedsTotal = totalBytes > maxTotalReferenceBytes;

    if (!exceedsSingle && !exceedsTotal) {
      final parts = <Map<String, dynamic>>[];
      try {
        for (final entry in prepared) {
          if (_isCancelled(cancelToken, secondaryToken)) {
            throw const _CancelledException();
          }
          final bytes = entry.bytes!;
          final data = bytes.length >= _computeThresholdBytes
              ? await compute(base64Encode, bytes)
              : base64Encode(bytes);
          // Release raw byte buffer immediately after base64 encoding.
          entry.bytes = null;
          parts.add({
            'inlineData': {'mimeType': entry.mimeType, 'data': data},
          });
        }
      } finally {
        for (final entry in prepared) {
          entry.bytes = null;
        }
        prepared.clear();
      }
      return (parts: parts, uploadedFileNames: const <String>[]);
    }

    if (!useFilesApiFallback) {
      for (final entry in prepared) {
        entry.bytes = null;
      }
      prepared.clear();
      throw FormatException(
        '参照画像のサイズ（約 ${(totalBytes / (1024 * 1024)).toStringAsFixed(1)}MB）がインライン送信上限 (14MB) を超えています。',
      );
    }

    final uploadIndices = <int>{};
    var inlineSum = 0;
    for (var i = 0; i < prepared.length; i++) {
      if (prepared[i].length > maxSingleReferenceBytes) {
        uploadIndices.add(i);
      } else {
        inlineSum += prepared[i].length;
      }
    }
    if (inlineSum > maxTotalReferenceBytes) {
      final candidates = [
        for (var i = 0; i < prepared.length; i++)
          if (!uploadIndices.contains(i)) i,
      ]..sort((a, b) => prepared[b].length.compareTo(prepared[a].length));
      for (final idx in candidates) {
        if (inlineSum <= maxTotalReferenceBytes) break;
        uploadIndices.add(idx);
        inlineSum -= prepared[idx].length;
      }
    }

    onStatusUpdate?.call(
      '参照画像が14MBを超過しているため Gemini Files API へアップロード中 (${uploadIndices.length}件)...',
    );
    final uploadedNames = <String>[];
    final parts = List<Map<String, dynamic>?>.filled(prepared.length, null);

    try {
      for (var i = 0; i < prepared.length; i++) {
        if (_isCancelled(cancelToken, secondaryToken)) {
          throw const _CancelledException();
        }
        final entry = prepared[i];
        final bytes = entry.bytes!;
        if (uploadIndices.contains(i)) {
          final uploaded = await _uploadToGeminiFilesApi(
            apiKey: apiKey,
            fileName: entry.fileName,
            mimeType: entry.mimeType,
            bytes: bytes,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
            onStatusUpdate: onStatusUpdate,
          );
          entry.bytes = null;
          uploadedNames.add(uploaded.name);
          parts[i] = {
            'fileData': {
              'mimeType': uploaded.mimeType,
              'fileUri': uploaded.uri,
            },
          };
        } else {
          final data = bytes.length >= _computeThresholdBytes
              ? await compute(base64Encode, bytes)
              : base64Encode(bytes);
          entry.bytes = null;
          parts[i] = {
            'inlineData': {'mimeType': entry.mimeType, 'data': data},
          };
        }
      }
      return (
        parts: parts.cast<Map<String, dynamic>>(),
        uploadedFileNames: uploadedNames,
      );
    } catch (_) {
      await _cleanupUploadedFiles(uploadedNames, apiKey: apiKey);
      rethrow;
    } finally {
      for (final entry in prepared) {
        entry.bytes = null;
      }
      prepared.clear();
    }
  }

  Future<({
    _BoundedHttpResponse? response,
    Object? lastTransportError,
    bool cancelled,
  })> _executePostWithRetry({
    required Uri uri,
    required Map<String, String> headers,
    required Object body,
    required Duration timeout,
    required int maxResponseBytes,
    required String cooldownScope,
    required bool isIdempotent,
    bool retryOnTimeout = false,
    String? retryAttemptLabel,
    String? apiKey,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    final retryableStatuses = isIdempotent
        ? _idempotentRetryableStatusCodes
        : _nonIdempotentRetryableStatusCodes;
    _BoundedHttpResponse? response;
    Object? lastTransportError;

    for (var attempt = 0; attempt <= _maxRetries; attempt++) {
      if (_isCancelled(cancelToken, secondaryToken)) {
        return (response: null, lastTransportError: null, cancelled: true);
      }
      final cooldownOk = await _waitForSharedCooldownIfNeeded(
        cooldownScope: cooldownScope,
        onStatusUpdate: onStatusUpdate,
        cancelToken: cancelToken,
        secondaryToken: secondaryToken,
      );
      if (!cooldownOk || _isCancelled(cancelToken, secondaryToken)) {
        return (response: null, lastTransportError: null, cancelled: true);
      }
      if (attempt > 0 && retryAttemptLabel != null) {
        onStatusUpdate?.call('$retryAttemptLabel ($attempt/$_maxRetries)...');
      }

      response = null;
      try {
        response = await _sendRequestCancellable(
          method: 'POST',
          uri: uri,
          headers: headers,
          body: body,
          timeout: timeout,
          maxResponseBytes: maxResponseBytes,
          cancelToken: cancelToken,
          secondaryToken: secondaryToken,
        );
        lastTransportError = null;
      } on _CancelledException {
        return (response: null, lastTransportError: null, cancelled: true);
      } on TimeoutException catch (e) {
        lastTransportError = e;
        final canRetry =
            (isIdempotent || retryOnTimeout) &&
            attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken);
        if (canRetry) {
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          onStatusUpdate?.call(
            'タイムアウト: ${(delayMs / 1000).toStringAsFixed(1)}s後に再試行 (${attempt + 1}/$_maxRetries)',
          );
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) {
            return (response: null, lastTransportError: null, cancelled: true);
          }
          continue;
        }
        break;
      } on IOException catch (e) {
        lastTransportError = e;
        final canRetry =
            (isIdempotent || _isPreSendConnectionError(e)) &&
            attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken);
        if (canRetry) {
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          onStatusUpdate?.call(
            '通信エラー: ${(delayMs / 1000).toStringAsFixed(1)}s後に再試行 (${attempt + 1}/$_maxRetries)',
          );
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) {
            return (response: null, lastTransportError: null, cancelled: true);
          }
          continue;
        }
        break;
      } on http.ClientException catch (e) {
        lastTransportError = e;
        final canRetry =
            isIdempotent &&
            attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken);
        if (canRetry) {
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          onStatusUpdate?.call(
            '通信エラー: ${(delayMs / 1000).toStringAsFixed(1)}s後に再試行 (${attempt + 1}/$_maxRetries)',
          );
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) {
            return (response: null, lastTransportError: null, cancelled: true);
          }
          continue;
        }
        break;
      }

      if (_isCancelled(cancelToken, secondaryToken)) {
        return (response: null, lastTransportError: null, cancelled: true);
      }

      final status = response.statusCode;
      if (retryableStatuses.contains(status)) {
        final delayMs = _computeRetryDelayMs(
          attempt: attempt,
          retryAfterHeader: _headerValueIgnoreCase(
            response.headers,
            'retry-after',
          ),
        );
        if (status == 429 && attempt < _maxRetries) {
          _recordRateLimitCooldown(cooldownScope, delayMs);
        }
        if (attempt < _maxRetries) {
          final reason = status == 429
              ? 'レート制限(429)'
              : 'サーバー混雑($status)';
          onStatusUpdate?.call(
            '$reason: ${(delayMs / 1000).toStringAsFixed(1)}s後に再試行 (${attempt + 1}/$_maxRetries)',
          );
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) {
            return (response: null, lastTransportError: null, cancelled: true);
          }
          continue;
        }
      }
      break;
    }

    return (
      response: response,
      lastTransportError: lastTransportError,
      cancelled: false,
    );
  }

  Future<String> _formatApiErrorBody(
    _BoundedHttpResponse response, {
    required String prefix,
    required String apiKey,
  }) async {
    if (_isRedirectStatus(response.statusCode)) {
      return '$prefix: リダイレクト応答 (${response.statusCode}) はセキュリティ保護のため拒否されました。';
    }
    final decoded = await _decodeResponseJson(response.bodyBytes);
    final errorObj = decoded?['error'];
    final rawMsg = (errorObj is Map ? errorObj['message'] : null)?.toString();
    final safeMsg = rawMsg != null && rawMsg.trim().isNotEmpty
        ? _sanitizeErrorMessage(rawMsg, apiKey: apiKey)
        : 'HTTP ${response.statusCode}';
    return '$prefix (${_classifyHttpErrorPrefix(response.statusCode)}): $safeMsg';
  }

  Future<_BoundedHttpResponse> _sendUploadStartWithRetry({
    required Uri uri,
    required Map<String, String> headers,
    required Object body,
    required String apiKey,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    final outcome = await _executePostWithRetry(
      uri: uri,
      headers: headers,
      body: body,
      timeout: const Duration(seconds: 30),
      maxResponseBytes: _maxMetadataResponseBytes,
      cooldownScope: _filesUploadCooldownScope,
      isIdempotent: true,
      retryAttemptLabel: 'Files API アップロード開始を再試行中',
      apiKey: apiKey,
      cancelToken: cancelToken,
      secondaryToken: secondaryToken,
      onStatusUpdate: onStatusUpdate,
    );
    if (outcome.cancelled) throw const _CancelledException();
    final response = outcome.response;
    if (response == null) {
      throw FormatException(
        'Files API アップロード開始エラー (${_formatTransportError(outcome.lastTransportError ?? '不明なエラー', apiKey: apiKey)})',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw FormatException(
        await _formatApiErrorBody(
          response,
          prefix: 'Files API アップロード開始エラー',
          apiKey: apiKey,
        ),
      );
    }
    _clearExpiredCooldown(_filesUploadCooldownScope);
    return response;
  }

  Future<_BoundedHttpResponse> _sendUploadFinalizeWithResume({
    required Uri uploadUri,
    required Uint8List bytes,
    required String apiKey,
    required Duration timeout,
    required String errorPrefix,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    var currentOffset = 0;
    var needsQuery = false;
    _BoundedHttpResponse? lastResponse;
    Object? lastTransportError;

    for (var attempt = 0; attempt <= _maxRetries; attempt++) {
      if (_isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      final cooldownOk = await _waitForSharedCooldownIfNeeded(
        cooldownScope: _filesUploadCooldownScope,
        onStatusUpdate: onStatusUpdate,
        cancelToken: cancelToken,
        secondaryToken: secondaryToken,
      );
      if (!cooldownOk || _isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }

      if (needsQuery) {
        onStatusUpdate?.call(
          'Files API アップロード状態を確認中 ($attempt/$_maxRetries)...',
        );
        _BoundedHttpResponse queryResp;
        lastResponse = null;
        try {
          queryResp = await _sendRequestCancellable(
            method: 'POST',
            uri: uploadUri,
            headers: const {
              'X-Goog-Upload-Command': 'query',
              'Content-Length': '0',
            },
            timeout: const Duration(seconds: 15),
            maxResponseBytes: _maxMetadataResponseBytes,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          lastTransportError = null;
        } on _CancelledException {
          rethrow;
        } on TimeoutException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
              secondaryToken: secondaryToken,
            );
            if (!ok) throw const _CancelledException();
            continue;
          }
          break;
        } on http.ClientException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
              secondaryToken: secondaryToken,
            );
            if (!ok) throw const _CancelledException();
            continue;
          }
          break;
        } on IOException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
              secondaryToken: secondaryToken,
            );
            if (!ok) throw const _CancelledException();
            continue;
          }
          break;
        }

        lastResponse = queryResp;
        if (_isRedirectStatus(queryResp.statusCode)) {
          throw FormatException(
            '$errorPrefix: リダイレクト応答 (${queryResp.statusCode}) はセキュリティ保護のため拒否されました。',
          );
        }
        if (queryResp.statusCode == 404 || queryResp.statusCode == 410) {
          throw const _ResumableSessionRestartException(
            'Upload session expired',
          );
        }
        if (_idempotentRetryableStatusCodes.contains(queryResp.statusCode)) {
          final delayMs = _computeRetryDelayMs(
            attempt: attempt,
            retryAfterHeader: _headerValueIgnoreCase(
              queryResp.headers,
              'retry-after',
            ),
          );
          if (queryResp.statusCode == 429 && attempt < _maxRetries) {
            _recordRateLimitCooldown(_filesUploadCooldownScope, delayMs);
          }
          if (attempt < _maxRetries) {
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
              secondaryToken: secondaryToken,
            );
            if (!ok) throw const _CancelledException();
            continue;
          }
          break;
        }
        if (queryResp.statusCode < 200 || queryResp.statusCode >= 300) {
          throw FormatException(
            await _formatApiErrorBody(
              queryResp,
              prefix: errorPrefix,
              apiKey: apiKey,
            ),
          );
        }

        final uploadStatus =
            _headerValueIgnoreCase(queryResp.headers, 'x-goog-upload-status')
                ?.trim()
                .toLowerCase() ??
            '';
        if (uploadStatus == 'final') {
          final decoded = await _decodeResponseJson(queryResp.bodyBytes);
          final rawFile = decoded?['file'];
          final fileMap = rawFile is Map<String, dynamic> ? rawFile : decoded;
          final uri = fileMap?['uri']?.toString().trim() ?? '';
          if (uri.isNotEmpty) {
            _clearExpiredCooldown(_filesUploadCooldownScope);
            return queryResp;
          }
          throw FormatException(
            '$errorPrefix: アップロードは完了しましたがファイル情報を取得できませんでした。',
          );
        }
        if (uploadStatus == 'cancelled') {
          throw const _ResumableSessionRestartException(
            'Upload session cancelled',
          );
        }
        if (uploadStatus != 'active') {
          throw FormatException(
            '$errorPrefix: サーバーから有効な再開状態を取得できませんでした。',
          );
        }
        final receivedRaw = _headerValueIgnoreCase(
          queryResp.headers,
          'x-goog-upload-size-received',
        )?.trim();
        final receivedOffset = int.tryParse(receivedRaw ?? '');
        if (receivedOffset == null ||
            receivedOffset < 0 ||
            receivedOffset > bytes.length) {
          throw FormatException(
            '$errorPrefix: サーバーから有効な受信オフセットを取得できませんでした。',
          );
        }
        currentOffset = receivedOffset;
        needsQuery = false;
      }

      if (attempt > 0) {
        onStatusUpdate?.call(
          'Files API アップロードを再開中 (offset=$currentOffset, $attempt/$_maxRetries)...',
        );
      }

      final remainingBytes = currentOffset == 0
          ? bytes
          : Uint8List.sublistView(bytes, currentOffset);
      final command = currentOffset == bytes.length
          ? 'finalize'
          : 'upload, finalize';
      lastResponse = null;

      try {
        final response = await _sendRequestCancellable(
          method: 'POST',
          uri: uploadUri,
          headers: {
            'Content-Length': '${remainingBytes.length}',
            'X-Goog-Upload-Offset': '$currentOffset',
            'X-Goog-Upload-Command': command,
          },
          body: remainingBytes,
          timeout: timeout,
          maxResponseBytes: _maxMetadataResponseBytes,
          cancelToken: cancelToken,
          secondaryToken: secondaryToken,
        );
        lastResponse = response;
        lastTransportError = null;
      } on _CancelledException {
        rethrow;
      } on TimeoutException catch (e) {
        lastTransportError = e;
        if (attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken)) {
          needsQuery = true;
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) throw const _CancelledException();
          continue;
        }
        break;
      } on http.ClientException catch (e) {
        lastTransportError = e;
        if (attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken)) {
          needsQuery = true;
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) throw const _CancelledException();
          continue;
        }
        break;
      } on IOException catch (e) {
        lastTransportError = e;
        if (attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken)) {
          needsQuery = true;
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) throw const _CancelledException();
          continue;
        }
        break;
      }

      if (_isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      final resp = lastResponse;
      if (resp.statusCode == 404 || resp.statusCode == 410) {
        throw const _ResumableSessionRestartException(
          'Upload session expired',
        );
      }
      if (_idempotentRetryableStatusCodes.contains(resp.statusCode)) {
        final delayMs = _computeRetryDelayMs(
          attempt: attempt,
          retryAfterHeader: _headerValueIgnoreCase(resp.headers, 'retry-after'),
        );
        if (resp.statusCode == 429 && attempt < _maxRetries) {
          _recordRateLimitCooldown(_filesUploadCooldownScope, delayMs);
        }
        if (attempt < _maxRetries) {
          needsQuery = true;
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) throw const _CancelledException();
          continue;
        }
      }
      break;
    }

    final finalResp = lastResponse;
    if (finalResp == null) {
      throw FormatException(
        '$errorPrefix (${_formatTransportError(lastTransportError ?? '不明なエラー', apiKey: apiKey)})',
      );
    }
    if (finalResp.statusCode < 200 || finalResp.statusCode >= 300) {
      throw FormatException(
        await _formatApiErrorBody(
          finalResp,
          prefix: errorPrefix,
          apiKey: apiKey,
        ),
      );
    }
    _clearExpiredCooldown(_filesUploadCooldownScope);
    return finalResp;
  }

  Future<({String name, String uri, String mimeType})>
  _waitForUploadedFileActive({
    required String name,
    required String uri,
    required String mimeType,
    required String apiKey,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    final fileId = _extractValidUploadedFileId(name);
    if (fileId == null) {
      throw const FormatException('Files API レスポンスのファイル名が不正です。');
    }
    final pollUri = Uri.parse(
      '$_filesBaseUrl/files/${Uri.encodeComponent(fileId)}',
    );
    var currentUri = uri;
    var currentMime = mimeType;
    var transientRetries = 0;
    final maxTransientRetries = _maxRetries < 1 ? 1 : _maxRetries;
    for (var attempt = 1; attempt <= _maxFileStatePollAttempts; attempt++) {
      onStatusUpdate?.call(
        'Files API ファイル処理を待機中 ($attempt/$_maxFileStatePollAttempts)...',
      );
      final ok = await _delayCancellable(
        _fileStatePollDelayMs,
        cancelToken: cancelToken,
        secondaryToken: secondaryToken,
      );
      if (!ok) throw const _CancelledException();
      final cooldownOk = await _waitForSharedCooldownIfNeeded(
        cooldownScope: _filesUploadCooldownScope,
        cancelToken: cancelToken,
        secondaryToken: secondaryToken,
      );
      if (!cooldownOk || _isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      _BoundedHttpResponse pollResp;
      try {
        pollResp = await _sendRequestCancellable(
          method: 'GET',
          uri: pollUri,
          headers: {'x-goog-api-key': apiKey},
          timeout: const Duration(seconds: 15),
          maxResponseBytes: _maxMetadataResponseBytes,
          cancelToken: cancelToken,
          secondaryToken: secondaryToken,
        );
      } on _CancelledException {
        rethrow;
      } on TimeoutException {
        if (transientRetries < maxTransientRetries) {
          transientRetries++;
          final delayMs = _computeRetryDelayMs(attempt: transientRetries - 1);
          final waitOk = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!waitOk) throw const _CancelledException();
          attempt--;
          continue;
        }
        rethrow;
      } on IOException {
        if (transientRetries < maxTransientRetries) {
          transientRetries++;
          final delayMs = _computeRetryDelayMs(attempt: transientRetries - 1);
          final waitOk = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!waitOk) throw const _CancelledException();
          attempt--;
          continue;
        }
        rethrow;
      } on http.ClientException {
        if (transientRetries < maxTransientRetries) {
          transientRetries++;
          final delayMs = _computeRetryDelayMs(attempt: transientRetries - 1);
          final waitOk = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!waitOk) throw const _CancelledException();
          attempt--;
          continue;
        }
        rethrow;
      }
      if (_idempotentRetryableStatusCodes.contains(pollResp.statusCode) &&
          transientRetries < maxTransientRetries) {
        final delayMs = _computeRetryDelayMs(
          attempt: transientRetries,
          retryAfterHeader: _headerValueIgnoreCase(
            pollResp.headers,
            'retry-after',
          ),
        );
        if (pollResp.statusCode == 429 || pollResp.statusCode == 503) {
          _recordRateLimitCooldown(_filesUploadCooldownScope, delayMs);
        }
        transientRetries++;
        final waitOk = await _delayCancellable(
          delayMs,
          cancelToken: cancelToken,
          secondaryToken: secondaryToken,
        );
        if (!waitOk) throw const _CancelledException();
        attempt--;
        continue;
      }
      if (pollResp.statusCode < 200 || pollResp.statusCode >= 300) {
        throw FormatException(
          await _formatApiErrorBody(
            pollResp,
            prefix: 'Files API 状態確認エラー',
            apiKey: apiKey,
          ),
        );
      }
      transientRetries = 0;
      final decoded = await _decodeResponseJson(pollResp.bodyBytes);
      final rawFile = decoded?['file'];
      final fileMap = rawFile is Map<String, dynamic> ? rawFile : decoded;
      final state = fileMap?['state']?.toString().trim().toUpperCase() ?? '';
      final updatedUri = fileMap?['uri']?.toString().trim() ?? '';
      final updatedMime = fileMap?['mimeType']?.toString().trim() ?? '';
      if (updatedUri.isNotEmpty) currentUri = updatedUri;
      if (updatedMime.isNotEmpty) currentMime = updatedMime;
      if (state == 'ACTIVE') {
        if (currentUri.isEmpty) {
          throw const FormatException('Files API レスポンスに file URI が含まれていませんでした。');
        }
        return (name: name, uri: currentUri, mimeType: currentMime);
      }
      if (state != 'PROCESSING') {
        throw FormatException(
          'Files API ファイルの準備に失敗しました (state: ${_sanitizeErrorMessage(state.isEmpty ? 'UNKNOWN' : state, apiKey: apiKey)})。',
        );
      }
    }
    throw const FormatException('Files API ファイルの処理がタイムアウトしました (PROCESSING)。');
  }

  Future<({String name, String uri, String mimeType})>
  _uploadToGeminiFilesApi({
    required String apiKey,
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    final trimmedKey = apiKey.trim();
    const maxSessionRestarts = 1;
    for (var sessionAttempt = 0;
        sessionAttempt <= maxSessionRestarts;
        sessionAttempt++) {
      final startResp = await _sendUploadStartWithRetry(
        uri: Uri.parse(_filesUploadUrl),
        headers: {
          'x-goog-api-key': trimmedKey,
          'X-Goog-Upload-Protocol': 'resumable',
          'X-Goog-Upload-Command': 'start',
          'X-Goog-Upload-Header-Content-Length': '${bytes.length}',
          'X-Goog-Upload-Header-Content-Type': mimeType,
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'file': {'display_name': fileName},
        }),
        apiKey: trimmedKey,
        cancelToken: cancelToken,
        secondaryToken: secondaryToken,
        onStatusUpdate: onStatusUpdate,
      );
      final rawUploadUrl =
          _headerValueIgnoreCase(startResp.headers, 'x-goog-upload-url') ?? '';
      if (!_isValidResumableUploadUrl(rawUploadUrl)) {
        throw const FormatException('Files API から有効なアップロード URI を取得できませんでした。');
      }
      final uploadUri = Uri.parse(rawUploadUrl.trim());

      final _BoundedHttpResponse uploadResp;
      try {
        uploadResp = await _sendUploadFinalizeWithResume(
          uploadUri: uploadUri,
          bytes: bytes,
          apiKey: trimmedKey,
          timeout: const Duration(seconds: 120),
          errorPrefix: 'Files API ファイル送信エラー',
          cancelToken: cancelToken,
          secondaryToken: secondaryToken,
          onStatusUpdate: onStatusUpdate,
        );
      } on _ResumableSessionRestartException {
        if (sessionAttempt < maxSessionRestarts &&
            !_isCancelled(cancelToken, secondaryToken)) {
          onStatusUpdate?.call(
            'Files API アップロードセッションをやり直しています...',
          );
          continue;
        }
        throw const FormatException('Files API アップロードセッションが失効しました。');
      }

      final uploadStatus =
          _headerValueIgnoreCase(uploadResp.headers, 'x-goog-upload-status')
              ?.trim()
              .toLowerCase() ??
          '';
      if (uploadStatus.isNotEmpty && uploadStatus != 'final') {
        throw FormatException(
          'Files API アップロードが完了状態ではありません (status: ${_sanitizeErrorMessage(uploadStatus, apiKey: trimmedKey)})。',
        );
      }

      final decoded = await _decodeResponseJson(uploadResp.bodyBytes);
      final rawFile = decoded?['file'];
      final fileMap = rawFile is Map<String, dynamic> ? rawFile : decoded;
      final name = fileMap?['name']?.toString().trim() ?? '';
      final uri = fileMap?['uri']?.toString().trim() ?? '';
      final state = fileMap?['state']?.toString().trim().toUpperCase() ?? '';
      final serverMime =
          fileMap?['mimeType']?.toString().trim() ?? mimeType;
      final effectiveMime = serverMime.isEmpty ? mimeType : serverMime;
      if (state == 'PROCESSING') {
        try {
          return await _waitForUploadedFileActive(
            name: name,
            uri: uri,
            mimeType: effectiveMime,
            apiKey: trimmedKey,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
            onStatusUpdate: onStatusUpdate,
          );
        } catch (_) {
          if (name.isNotEmpty) {
            await _cleanupUploadedFiles([name], apiKey: trimmedKey);
          }
          rethrow;
        }
      }
      if (uri.isEmpty) {
        if (name.isNotEmpty) {
          await _cleanupUploadedFiles([name], apiKey: trimmedKey);
        }
        throw const FormatException('Files API レスポンスに file URI が含まれていませんでした。');
      }
      if (state.isNotEmpty && state != 'ACTIVE') {
        if (name.isNotEmpty) {
          await _cleanupUploadedFiles([name], apiKey: trimmedKey);
        }
        throw FormatException(
          'Files API ファイルが使用可能状態ではありません (state: ${_sanitizeErrorMessage(state, apiKey: trimmedKey)})。',
        );
      }
      return (name: name, uri: uri, mimeType: effectiveMime);
    }
    throw const FormatException('Files API アップロードセッションが失効しました。');
  }

  Future<void> _cleanupUploadedFiles(
    List<String> fileNames, {
    required String apiKey,
  }) async {
    if (fileNames.isEmpty) return;
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) return;
    final validFileIds = [
      for (final rawName in fileNames)
        if (_extractValidUploadedFileId(rawName) case final id?) id,
    ];
    if (validFileIds.isEmpty) return;

    // Deliberately detached from _isDisposed / _cancelWaiters so remote Files API
    // objects are still cleaned up when the service is disposed mid-flight.
    final acquired = _acquireClient();
    final useTransient = acquired.isTransient;
    final client = acquired.client;
    final done = Completer<void>();

    void closeClient() {
      if (useTransient) {
        try {
          client.close();
        } catch (_) {}
      }
    }

    final totalTimeoutTimer = Timer(const Duration(seconds: 15), () {
      closeClient();
      if (!done.isCompleted) done.complete();
    });

    try {
      unawaited(
        Future.wait(
          validFileIds.map((fileId) async {
            try {
              await _sendRequestCancellable(
                method: 'DELETE',
                uri: Uri.parse(
                  '$_filesBaseUrl/files/${Uri.encodeComponent(fileId)}',
                ),
                headers: {'x-goog-api-key': trimmedKey},
                timeout: const Duration(seconds: 6),
                maxResponseBytes: _maxMetadataResponseBytes,
                ignoreDisposed: true,
                detachedClient: client,
              );
            } catch (_) {}
          }),
        ).whenComplete(() {
          if (!done.isCompleted) done.complete();
        }),
      );
      await done.future;
    } finally {
      totalTimeoutTimer.cancel();
      closeClient();
    }
  }

  static int? parseRetryAfterMs(String? headerValue, {DateTime? now}) {
    if (headerValue == null) return null;
    final trimmed = headerValue.trim();
    if (trimmed.isEmpty) return null;
    final match = _retryAfterSecondsPattern.firstMatch(trimmed);
    if (match != null) {
      final sign = match.group(1) ?? '';
      if (sign == '-') return null;
      final intPart = match.group(2)!;
      final fracPart = match.group(3);
      final wholeSeconds = BigInt.tryParse(intPart);
      if (wholeSeconds == null) return null;
      final maxSeconds = BigInt.from(_maxRetryDelayMs ~/ 1000);
      if (wholeSeconds >= maxSeconds) return _maxRetryDelayMs;
      var totalMs = wholeSeconds.toInt() * 1000;
      if (fracPart != null && fracPart.isNotEmpty) {
        final padded = fracPart.length >= 3
            ? fracPart.substring(0, 3)
            : fracPart.padRight(3, '0');
        var extraMs = int.parse(padded);
        if (fracPart.length > 3) {
          for (var i = 3; i < fracPart.length; i++) {
            if (fracPart.codeUnitAt(i) != 0x30) {
              extraMs += 1;
              break;
            }
          }
        }
        totalMs += extraMs;
      }
      return totalMs.clamp(0, _maxRetryDelayMs);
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
    if (retryAfterMs != null && retryAfterMs > 0) {
      final raJitterRange = max(1, min(1000, (retryAfterMs * 0.1).round()));
      final retryAfterWithJitter = (retryAfterMs + _random.nextInt(raJitterRange))
          .clamp(0, _maxRetryDelayMs);
      if (retryAfterWithJitter > backoffWithJitter) {
        return retryAfterWithJitter;
      }
    }
    return backoffWithJitter;
  }

  void _recordRateLimitCooldown(String scope, int delayMs) {
    if (delayMs <= 0) return;
    final candidate = DateTime.now().add(Duration(milliseconds: delayMs));
    final current = _rateLimitCooldownUntilByScope[scope];
    if (current == null || candidate.isAfter(current)) {
      _rateLimitCooldownUntilByScope[scope] = candidate;
    }
  }

  void _clearExpiredCooldown(String scope) {
    final cooldownUntil = _rateLimitCooldownUntilByScope[scope];
    if (cooldownUntil == null || !cooldownUntil.isAfter(DateTime.now())) {
      _rateLimitCooldownUntilByScope.remove(scope);
    }
  }

  Future<bool> _waitForSharedCooldownIfNeeded({
    required String cooldownScope,
    void Function(String status)? onStatusUpdate,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
  }) async {
    while (!_isCancelled(cancelToken, secondaryToken)) {
      final until = _rateLimitCooldownUntilByScope[cooldownScope];
      if (until == null) return true;
      final remainingMs = until.difference(DateTime.now()).inMilliseconds;
      if (remainingMs <= 0) return true;
      final baseWaitMs = remainingMs.clamp(0, _maxRetryDelayMs);
      final wakeupJitterRange = max(1, min(250, baseWaitMs ~/ 10));
      final waitMs = (baseWaitMs + _random.nextInt(wakeupJitterRange)).clamp(
        0,
        _maxRetryDelayMs,
      );
      onStatusUpdate?.call(
        'レート制限クールダウン中 (${(waitMs / 1000).toStringAsFixed(1)}s)...',
      );
      final ok = await _delayCancellable(
        waitMs,
        cancelToken: cancelToken,
        secondaryToken: secondaryToken,
      );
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
    String? systemInstruction,
    double? temperature,
    bool autoResizeReferenceImages = false,
    bool useFilesApiFallback = false,
    bool retryOnTimeout = false,
    GeminiCancelToken? cancelToken,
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
      systemInstruction: systemInstruction,
      temperature: temperature,
      autoResizeReferenceImages: autoResizeReferenceImages,
      useFilesApiFallback: useFilesApiFallback,
      retryOnTimeout: retryOnTimeout,
      cancelToken: cancelToken,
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

  static int _estimateRequestBodySize({
    required String prompt,
    required List<Map<String, dynamic>> referenceParts,
    String? systemInstruction,
  }) {
    var estimate = prompt.length + (systemInstruction?.length ?? 0);
    for (final part in referenceParts) {
      final inline = part['inlineData'];
      if (inline is Map) {
        final data = inline['data'];
        if (data is String) estimate += data.length;
      }
    }
    return estimate;
  }

  Future<String> _buildRequestBodyJsonAsync({
    required String prompt,
    required List<Map<String, dynamic>> referenceParts,
    required String aspectRatio,
    String? imageSize,
    String? thinkingLevel,
    String? systemInstruction,
    double? temperature,
  }) async {
    final parts = <Map<String, dynamic>>[];
    if (prompt.trim().isNotEmpty) {
      parts.add({'text': prompt.trim()});
    }
    parts.addAll(referenceParts);

    final safeAspectRatio = _sanitizeAspectRatio(aspectRatio);
    final hasExplicitAspectRatio = safeAspectRatio != null;
    final safeImageSize = _sanitizeImageSize(imageSize);
    final safeThinkingLevel = _sanitizeThinkingLevel(thinkingLevel);
    final thinkingLevelWireValue = safeThinkingLevel == null
        ? null
        : _thinkingLevelWireValues[safeThinkingLevel];
    final trimmedSystem = systemInstruction?.trim() ?? '';
    final safeTemp = AppSettings.normalizeApiTemperature(temperature);
    final hasImageConfig = hasExplicitAspectRatio || safeImageSize != null;
    final body = <String, dynamic>{
      if (trimmedSystem.isNotEmpty)
        'systemInstruction': {
          'parts': [
            {'text': trimmedSystem},
          ],
        },
      'contents': [
        {
          'role': 'user',
          'parts': parts,
        },
      ],
      'generationConfig': {
        'responseModalities': ['TEXT', 'IMAGE'],
        if (safeTemp != null) 'temperature': safeTemp,
        if (hasImageConfig)
          'imageConfig': {
            if (safeAspectRatio != null) 'aspectRatio': safeAspectRatio,
            if (safeImageSize != null) 'imageSize': safeImageSize,
          },
        if (thinkingLevelWireValue != null)
          'thinkingConfig': {'thinkingLevel': thinkingLevelWireValue},
      },
    };
    final estimatedSize = _estimateRequestBodySize(
      prompt: prompt,
      referenceParts: referenceParts,
      systemInstruction: systemInstruction,
    );
    if (estimatedSize >= _computeThresholdBytes) {
      return compute(_encodeJsonPayload, body);
    }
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
    String? systemInstruction,
    double? temperature,
    bool autoResizeReferenceImages = false,
    bool useFilesApiFallback = false,
    bool retryOnTimeout = false,
    List<Map<String, dynamic>>? preEncodedReferenceParts,
    String? preEncodedBody,
    bool ownsUploads = true,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    final stopwatch = Stopwatch()..start();
    final trimmedKey = apiKey.trim();
    if (_isCancelled(cancelToken, secondaryToken)) {
      stopwatch.stop();
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        isCancelled: true,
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
    final cooldownScope = _modelCooldownScope(normalizedModelId);
    final uploadedFilesOwnedHere = <String>[];
    final canCleanupUploadsHere = ownsUploads && preEncodedReferenceParts == null;

    try {
      final String encodedBody;
      if (preEncodedBody != null) {
        encodedBody = preEncodedBody;
      } else {
        final List<Map<String, dynamic>> referenceParts;
        if (preEncodedReferenceParts != null) {
          referenceParts = preEncodedReferenceParts;
        } else {
          final prepared = await _prepareReferenceParts(
            referenceImages: referenceImages,
            apiKey: trimmedKey,
            autoResizeReferenceImages: autoResizeReferenceImages,
            useFilesApiFallback: useFilesApiFallback,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
            onStatusUpdate: onStatusUpdate,
          );
          uploadedFilesOwnedHere.addAll(prepared.uploadedFileNames);
          referenceParts = prepared.parts;
        }
        if (_isCancelled(cancelToken, secondaryToken)) {
          stopwatch.stop();
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            isCancelled: true,
            errorMessage: '処理がキャンセルされました。',
          );
        }
        encodedBody = await _buildRequestBodyJsonAsync(
          prompt: prompt,
          referenceParts: referenceParts,
          aspectRatio: aspectRatio,
          imageSize: imageSize,
          thinkingLevel: thinkingLevel,
          systemInstruction: systemInstruction,
          temperature: temperature,
        );
      }

      final uri = Uri.parse(
        '$_baseUrl/${Uri.encodeComponent(normalizedModelId)}:generateContent',
      );
      final headers = {
        'Content-Type': 'application/json',
        'x-goog-api-key': trimmedKey,
      };

      final outcome = await _executePostWithRetry(
        uri: uri,
        headers: headers,
        body: encodedBody,
        timeout: const Duration(seconds: 120),
        maxResponseBytes: _maxGenerateImageResponseBytes,
        cooldownScope: cooldownScope,
        isIdempotent: false,
        retryOnTimeout: retryOnTimeout,
        retryAttemptLabel: 'リトライ送信中',
        apiKey: trimmedKey,
        cancelToken: cancelToken,
        secondaryToken: secondaryToken,
        onStatusUpdate: onStatusUpdate,
      );

      stopwatch.stop();
      if (outcome.cancelled || _isCancelled(cancelToken, secondaryToken)) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          isCancelled: true,
          errorMessage: '処理がキャンセルされました。',
        );
      }
      final response = outcome.response;
      if (response == null) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage:
              '通信エラー: ${outcome.lastTransportError != null ? _formatTransportError(outcome.lastTransportError!, apiKey: trimmedKey) : '不明なエラー'}',
        );
      }

      if (_isRedirectStatus(response.statusCode)) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage:
              'リダイレクト応答 (${response.statusCode}) はセキュリティ保護のため拒否されました。',
        );
      }

      final decoded = await _decodeResponseJson(response.bodyBytes);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final errorObj = decoded?['error'];
        final rawApiMsg =
            (errorObj is Map ? errorObj['message'] : null)?.toString();
        final apiMsg = rawApiMsg != null && rawApiMsg.trim().isNotEmpty
            ? _sanitizeErrorMessage(rawApiMsg, apiKey: trimmedKey)
            : 'HTTP ${response.statusCode}';
        final prefix = _classifyHttpErrorPrefix(response.statusCode);
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: '$prefix: $apiMsg',
        );
      }

      // A successful request only proves the cooldown is over for this scope.
      // Do not clear a fresher 429 cooldown recorded by another parallel pane.
      _clearExpiredCooldown(cooldownScope);

      if (decoded == null) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: 'API レスポンスの JSON 解析に失敗しました。',
        );
      }

      final usageMetadata = GeminiUsageMetadata.tryParse(decoded['usageMetadata']);
      final candidates = decoded['candidates'];
      if (candidates is! List || candidates.isEmpty) {
        final feedback = decoded['promptFeedback'];
        final blockReason = feedback is Map
            ? feedback['blockReason']?.toString().trim()
            : null;
        final blockReasonMessage = feedback is Map
            ? feedback['blockReasonMessage']?.toString().trim()
            : null;
        if ((blockReason != null && blockReason.isNotEmpty) ||
            (blockReasonMessage != null && blockReasonMessage.isNotEmpty)) {
          final safeReason = blockReason != null && blockReason.isNotEmpty
              ? _sanitizeErrorMessage(blockReason, apiKey: trimmedKey)
              : 'UNKNOWN';
          final safeDetail =
              blockReasonMessage != null && blockReasonMessage.isNotEmpty
                  ? ' - ${_sanitizeErrorMessage(blockReasonMessage, apiKey: trimmedKey)}'
                  : '';
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            errorMessage: '安全フィルタによりブロックされました ($safeReason)$safeDetail',
            usageMetadata: usageMetadata,
          );
        }
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          errorMessage: 'レスポンスに候補が含まれていませんでした。',
          usageMetadata: usageMetadata,
        );
      }

      final firstCandidate = candidates.first;
      final content = firstCandidate is Map ? firstCandidate['content'] : null;
      final rawParts = content is Map ? content['parts'] : null;
      final responseParts = rawParts is List ? rawParts : const <dynamic>[];

      Uint8List? imageBytes;
      String mimeType = 'image/png';
      final extraImages = <({Uint8List bytes, String mimeType})>[];
      final textBuffer = StringBuffer();
      var sawEmptyImageData = false;
      var sawCorruptBase64 = false;
      var sawInvalidImageData = false;

      for (final part in responseParts) {
        if (part is! Map) continue;
        // Skip model intermediate thinking parts (rough drafts / thought logs)
        // returned by Gemini 3 / Nano Banana thinking models.
        if (part['thought'] == true) continue;

        final inlineData = part['inlineData'] ?? part['inline_data'];
        if (inlineData is Map && inlineData['data'] is String) {
          final rawMime =
              (inlineData['mimeType'] ?? inlineData['mime_type'])?.toString();
          final rawDataString = inlineData['data'] as String;
          final hasDeclaredMime =
              rawMime != null && rawMime.trim().isNotEmpty;
          final normalizedDeclaredMime = hasDeclaredMime
              ? ImageMediaUtils.tryStripDataUriAndValidate(
                  'AA==',
                  declaredMime: rawMime,
                )?.mimeType
              : null;
          if (hasDeclaredMime && normalizedDeclaredMime == null) {
            sawInvalidImageData = true;
          } else if (rawDataString.trim().isEmpty) {
            sawEmptyImageData = true;
          } else {
            try {
              final args = (
                raw: rawDataString,
                declaredMime: normalizedDeclaredMime,
              );
              final validated = rawDataString.length >= _computeThresholdBytes
                  ? await compute(_validateStripAndDecodeBase64, args)
                  : _validateStripAndDecodeBase64(args);
              if (_isCancelled(cancelToken, secondaryToken)) {
                return GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: stopwatch.elapsedMilliseconds,
                  isCancelled: true,
                  errorMessage: '処理がキャンセルされました。',
                );
              }
              if (validated == null) {
                if (rawDataString.trim().toLowerCase().startsWith('data:') &&
                    rawDataString.trim().endsWith(',')) {
                  sawEmptyImageData = true;
                } else {
                  sawInvalidImageData = true;
                }
              } else if (validated.bytes.isEmpty) {
                sawEmptyImageData = true;
              } else {
                final detectedMime =
                    ImageMediaUtils.detectImageMimeFromBytes(validated.bytes);
                final effectiveMime = validated.mimeType;
                if (detectedMime == null ||
                    (effectiveMime != null &&
                        !ImageMediaUtils.isMatchingRasterMime(
                          effectiveMime,
                          validated.bytes,
                        ))) {
                  sawInvalidImageData = true;
                } else {
                  final safeMime = effectiveMime ?? detectedMime;
                  if (imageBytes == null) {
                    imageBytes = validated.bytes;
                    mimeType = safeMime;
                  } else {
                    extraImages.add((bytes: validated.bytes, mimeType: safeMime));
                  }
                }
              }
            } on FormatException {
              sawCorruptBase64 = true;
            }
          }
        }
        if (part['text'] is String) {
          textBuffer.write(part['text'] as String);
        }
      }

      if (imageBytes == null) {
        final finishReason = firstCandidate is Map
            ? firstCandidate['finishReason']?.toString().trim()
            : null;
        final safeCaption = textBuffer.isEmpty ? null : textBuffer.toString();
        final finishSuffix =
            finishReason != null &&
                    finishReason.isNotEmpty &&
                    finishReason != 'STOP'
                ? ' (finishReason: ${_sanitizeErrorMessage(finishReason, apiKey: trimmedKey)})'
                : '';
        if (sawCorruptBase64) {
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            captionText: safeCaption,
            errorMessage: 'API レスポンスの画像データ（Base64）が破損しています。$finishSuffix',
            usageMetadata: usageMetadata,
          );
        }
        if (sawInvalidImageData) {
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            captionText: safeCaption,
            errorMessage: 'API レスポンスの画像データ形式が不正または未対応です。$finishSuffix',
            usageMetadata: usageMetadata,
          );
        }
        if (sawEmptyImageData) {
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            captionText: safeCaption,
            errorMessage: 'API レスポンスの画像データが空でした。$finishSuffix',
            usageMetadata: usageMetadata,
          );
        }
        final sanitizedText = textBuffer.isNotEmpty
            ? _sanitizeErrorMessage(textBuffer.toString(), apiKey: trimmedKey)
            : '';
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          captionText: safeCaption,
          errorMessage: sanitizedText.isNotEmpty
              ? '画像が返されませんでした（テキスト応答: $sanitizedText）$finishSuffix'
              : (finishSuffix.isNotEmpty
                    ? '画像が返されませんでした$finishSuffix'
                    : 'レスポンスに画像データが含まれていませんでした。'),
          usageMetadata: usageMetadata,
        );
      }

      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        imageBytes: imageBytes,
        mimeType: mimeType,
        extraImages: List<({Uint8List bytes, String mimeType})>.unmodifiable(
          extraImages,
        ),
        captionText: textBuffer.isEmpty ? null : textBuffer.toString(),
        usageMetadata: usageMetadata,
      );
    } on _CancelledException {
      stopwatch.stop();
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        isCancelled: true,
        errorMessage: '処理がキャンセルされました。',
      );
    } on FormatException catch (e) {
      stopwatch.stop();
      if (_isCancelled(cancelToken, secondaryToken)) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          isCancelled: true,
          errorMessage: '処理がキャンセルされました。',
        );
      }
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: _sanitizeErrorMessage(e.message, apiKey: trimmedKey),
      );
    } catch (e) {
      stopwatch.stop();
      if (_isCancelled(cancelToken, secondaryToken)) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          isCancelled: true,
          errorMessage: '処理がキャンセルされました。',
        );
      }
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: '通信エラー: ${_formatTransportError(e, apiKey: trimmedKey)}',
      );
    } finally {
      if (canCleanupUploadsHere && uploadedFilesOwnedHere.isNotEmpty) {
        await _cleanupUploadedFiles(uploadedFilesOwnedHere, apiKey: trimmedKey);
      }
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
    String? systemInstruction,
    double? temperature,
    bool autoResizeReferenceImages = false,
    bool useFilesApiFallback = false,
    bool retryOnTimeout = false,
    Map<int, String>? perPanePrompts,
    Map<int, String>? perPaneModelIds,
    Map<int, String?>? perPaneImageSizes,
    Map<int, String?>? perPaneThinkingLevels,
    GeminiCancelToken? cancelToken,
    Map<int, GeminiCancelToken>? perPaneCancelTokens,
    int staggerIntervalMs = 0,
    void Function(int paneIndex)? onPaneStarted,
    void Function(int paneIndex, String status)? onPaneStatusUpdate,
    FutureOr<void> Function(GeminiImageGenerationResult result)? onPaneCompleted,
  }) async {
    if (paneIndices.isEmpty) {
      return const [];
    }
    final uniquePaneIndices = <int>[];
    final seenPaneIndices = <int>{};
    for (final idx in paneIndices) {
      if (seenPaneIndices.add(idx)) {
        uniquePaneIndices.add(idx);
      }
    }

    if (_isCancelled(cancelToken)) {
      final results = <GeminiImageGenerationResult>[];
      for (final paneIndex in uniquePaneIndices) {
        final cancelled = GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: 0,
          isCancelled: true,
          errorMessage: '処理がキャンセルされました。',
        );
        await onPaneCompleted?.call(cancelled);
        results.add(cancelled);
      }
      return results;
    }

    final trimmedKey = apiKey.trim();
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
    for (final paneIndex in uniquePaneIndices) {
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
    if (paneValidationErrors.length == uniquePaneIndices.length) {
      final results = <GeminiImageGenerationResult>[];
      for (final paneIndex in uniquePaneIndices) {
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

    List<Map<String, dynamic>>? preEncodedReferenceParts;
    final uploadedFileNames = <String>[];
    if (referenceImages.isNotEmpty) {
      final activePrepPanes = [
        for (final p in uniquePaneIndices)
          if (!paneValidationErrors.containsKey(p)) p,
      ];
      final prepCancelToken = GeminiCancelToken();
      void Function()? rootCancelListener;
      if (cancelToken != null) {
        rootCancelListener = prepCancelToken.cancel;
        cancelToken.addListener(rootCancelListener);
      }
      final perPanePrepListeners = <GeminiCancelToken, void Function()>{};
      if (perPaneCancelTokens != null &&
          activePrepPanes.isNotEmpty &&
          activePrepPanes.every((p) => perPaneCancelTokens[p] != null)) {
        for (final pane in activePrepPanes) {
          final pToken = perPaneCancelTokens[pane]!;
          if (perPanePrepListeners.containsKey(pToken)) continue;
          void checkAllCancelled() {
            if (activePrepPanes.every(
              (p) => perPaneCancelTokens[p]!.isCancelled,
            )) {
              prepCancelToken.cancel();
            }
          }

          perPanePrepListeners[pToken] = checkAllCancelled;
          pToken.addListener(checkAllCancelled);
        }
      }
      try {
        final prepared = await _prepareReferenceParts(
          referenceImages: referenceImages,
          apiKey: trimmedKey,
          autoResizeReferenceImages: autoResizeReferenceImages,
          useFilesApiFallback: useFilesApiFallback,
          cancelToken: prepCancelToken,
          onStatusUpdate: onPaneStatusUpdate == null
              ? null
              : (status) {
                  for (final pane in activePrepPanes) {
                    if (_isCancelled(cancelToken, perPaneCancelTokens?[pane])) {
                      continue;
                    }
                    onPaneStatusUpdate(pane, status);
                  }
                },
        );
        preEncodedReferenceParts = List<Map<String, dynamic>>.of(prepared.parts);
        uploadedFileNames.addAll(prepared.uploadedFileNames);
      } on _CancelledException {
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in uniquePaneIndices) {
          final existingErr = paneValidationErrors[paneIndex];
          final result = existingErr != null
              ? GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  errorMessage: existingErr,
                )
              : GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  isCancelled: true,
                  errorMessage: '処理がキャンセルされました。',
                );
          await onPaneCompleted?.call(result);
          results.add(result);
        }
        return results;
      } on FormatException catch (e) {
        final globalCancelled = _isCancelled(cancelToken, prepCancelToken);
        final safeMsg = _sanitizeErrorMessage(e.message, apiKey: trimmedKey);
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in uniquePaneIndices) {
          final existingErr = paneValidationErrors[paneIndex];
          final paneCancelled =
              globalCancelled ||
              (perPaneCancelTokens?[paneIndex]?.isCancelled ?? false);
          final result = existingErr != null
              ? GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  errorMessage: existingErr,
                )
              : GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  isCancelled: paneCancelled,
                  errorMessage: paneCancelled ? '処理がキャンセルされました。' : safeMsg,
                );
          await onPaneCompleted?.call(result);
          results.add(result);
        }
        return results;
      } catch (e) {
        final globalCancelled = _isCancelled(cancelToken, prepCancelToken);
        final safeMsg =
            '参照画像の読み込みに失敗しました: ${_formatTransportError(e, apiKey: trimmedKey)}';
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in uniquePaneIndices) {
          final existingErr = paneValidationErrors[paneIndex];
          final paneCancelled =
              globalCancelled ||
              (perPaneCancelTokens?[paneIndex]?.isCancelled ?? false);
          final result = existingErr != null
              ? GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  errorMessage: existingErr,
                )
              : GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  isCancelled: paneCancelled,
                  errorMessage: paneCancelled ? '処理がキャンセルされました。' : safeMsg,
                );
          await onPaneCompleted?.call(result);
          results.add(result);
        }
        return results;
      } finally {
        if (rootCancelListener != null) {
          cancelToken?.removeListener(rootCancelListener);
        }
        for (final entry in perPanePrepListeners.entries) {
          entry.key.removeListener(entry.value);
        }
      }
    }

    Object? firstError;
    StackTrace? firstStack;
    final resultsBySlot = List<GeminiImageGenerationResult?>.filled(
      uniquePaneIndices.length,
      null,
    );

    try {
      if (_isCancelled(cancelToken)) {
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in uniquePaneIndices) {
          final existingErr = paneValidationErrors[paneIndex];
          final result = existingErr != null
              ? GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  errorMessage: existingErr,
                )
              : GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  isCancelled: true,
                  errorMessage: '処理がキャンセルされました。',
                );
          await onPaneCompleted?.call(result);
          results.add(result);
        }
        return results;
      }

      final basePrompt = prompt.trim();
      final baseModelId = AppSettings.normalizeModelId(modelId);
      Future<String>? sharedEncodedBodyFuture;
      final activePaneCount = uniquePaneIndices
          .where((p) => !paneValidationErrors.containsKey(p))
          .length;
      var remainingBodyBuilders = activePaneCount;

      void releaseSharedRefPartsIfDone() {
        remainingBodyBuilders--;
        if (remainingBodyBuilders <= 0) {
          preEncodedReferenceParts?.clear();
          preEncodedReferenceParts = null;
          sharedEncodedBodyFuture = null;
        }
      }

      final safeStaggerMs = staggerIntervalMs < 0 ? 0 : staggerIntervalMs;
      var activeOrder = 0;
      final futures = <Future<void>>[];

      for (var slot = 0; slot < uniquePaneIndices.length; slot++) {
        final paneIndex = uniquePaneIndices[slot];
        final paneCancelToken = perPaneCancelTokens?[paneIndex];
        final hasValidationErr = paneValidationErrors.containsKey(paneIndex);
        final delayMs = hasValidationErr ? 0 : (activeOrder++) * safeStaggerMs;

        futures.add(() async {
          try {
            final paneValidationErr = paneValidationErrors[paneIndex];
            if (paneValidationErr != null) {
              final errResult = GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: 0,
                errorMessage: paneValidationErr,
              );
              resultsBySlot[slot] = errResult;
              await onPaneCompleted?.call(errResult);
              return;
            }
            if (delayMs > 0) {
              final shouldProceed = await _delayCancellable(
                delayMs,
                cancelToken: cancelToken,
                secondaryToken: paneCancelToken,
              );
              if (!shouldProceed) {
                releaseSharedRefPartsIfDone();
                final cancelled = GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: 0,
                  isCancelled: true,
                  errorMessage: '処理がキャンセルされました。',
                );
                resultsBySlot[slot] = cancelled;
                await onPaneCompleted?.call(cancelled);
                return;
              }
            }
            if (_isCancelled(cancelToken, paneCancelToken)) {
              releaseSharedRefPartsIfDone();
              final cancelled = GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: 0,
                isCancelled: true,
                errorMessage: '処理がキャンセルされました。',
              );
              resultsBySlot[slot] = cancelled;
              await onPaneCompleted?.call(cancelled);
              return;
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
            final refParts = preEncodedReferenceParts ?? const [];
            final String bodyForPane;
            if (matchesSharedBody) {
              bodyForPane = await (sharedEncodedBodyFuture ??=
                  _buildRequestBodyJsonAsync(
                    prompt: basePrompt,
                    referenceParts: refParts,
                    aspectRatio: aspectRatio,
                    imageSize: imageSize,
                    thinkingLevel: thinkingLevel,
                    systemInstruction: systemInstruction,
                    temperature: temperature,
                  ));
            } else {
              bodyForPane = await _buildRequestBodyJsonAsync(
                prompt: panePrompt,
                referenceParts: refParts,
                aspectRatio: aspectRatio,
                imageSize: paneImageSize,
                thinkingLevel: paneThinkingLevel,
                systemInstruction: systemInstruction,
                temperature: temperature,
              );
            }
            releaseSharedRefPartsIfDone();
            if (_isCancelled(cancelToken, paneCancelToken)) {
              final cancelled = GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: 0,
                isCancelled: true,
                errorMessage: '処理がキャンセルされました。',
              );
              resultsBySlot[slot] = cancelled;
              await onPaneCompleted?.call(cancelled);
              return;
            }

            onPaneStarted?.call(paneIndex);
            final result = await _generateSingleImageInternal(
              paneIndex: paneIndex,
              apiKey: trimmedKey,
              modelId: paneModelId,
              prompt: panePrompt,
              referenceImages: referenceImages,
              aspectRatio: aspectRatio,
              imageSize: paneImageSize,
              thinkingLevel: paneThinkingLevel,
              systemInstruction: systemInstruction,
              temperature: temperature,
              autoResizeReferenceImages: autoResizeReferenceImages,
              useFilesApiFallback: useFilesApiFallback,
              retryOnTimeout: retryOnTimeout,
              preEncodedBody: bodyForPane,
              ownsUploads: false,
              cancelToken: cancelToken,
              secondaryToken: paneCancelToken,
              onStatusUpdate: onPaneStatusUpdate == null
                  ? null
                  : (status) => onPaneStatusUpdate(paneIndex, status),
            );
            resultsBySlot[slot] = result;
            await onPaneCompleted?.call(result);
          } catch (e, st) {
            if (firstError == null) {
              firstError = e;
              firstStack = st;
            }
          }
        }());
      }
      // Wait for every sibling pane to settle before finally deletes shared
      // Gemini Files API URIs.
      await Future.wait(futures);
    } finally {
      preEncodedReferenceParts?.clear();
      preEncodedReferenceParts = null;
      if (uploadedFileNames.isNotEmpty) {
        await _cleanupUploadedFiles(uploadedFileNames, apiKey: trimmedKey);
      }
    }

    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
    return resultsBySlot.whereType<GeminiImageGenerationResult>().toList(
      growable: false,
    );
  }

  static const String promptOptimizationSystemInstruction =
      'You are an expert prompt optimizer for AI image generation and '
      'multimodal chat tasks.\n'
      "Rewrite the user's prompt so it is clearer, more specific, and more "
      'effective for the target model, while preserving the original intent, '
      'subject, style, constraints, and language.\n'
      'Add concrete visual details (composition, lighting, camera angle, '
      'materials, color palette) only when they do not contradict the '
      "user's intent.\n"
      'Keep any {...|...} variation placeholders intact, and do not add '
      'unsafe content.\n'
      'Output only the optimized prompt text. Do not include explanations, '
      'quotes, prefixes, or markdown fences.';

  static Map<String, int> _extractVariationGroupCounts(String input) {
    final counts = <String, int>{};
    final stack = <_BraceFrame>[];
    for (var i = 0; i < input.length; i++) {
      final ch = input.codeUnitAt(i);
      if (ch == 0x5C && i + 1 < input.length) {
        // Skip escaped character.
        i++;
        continue;
      }
      if (ch == 0x7B) {
        // '{'
        stack.add(_BraceFrame(i));
      } else if (ch == 0x7C) {
        // '|'
        if (stack.isNotEmpty) {
          stack.last.hasPipe = true;
        }
      } else if (ch == 0x7D) {
        // '}'
        if (stack.isNotEmpty) {
          final frame = stack.removeLast();
          if (frame.hasPipe) {
            if (stack.isEmpty) {
              final group = input.substring(frame.start, i + 1);
              counts[group] = (counts[group] ?? 0) + 1;
            } else {
              stack.last.hasPipe = true;
            }
          }
        }
      }
    }
    return counts;
  }

  static bool _preservesAllVariationGroups({
    required String originalPrompt,
    required String optimizedPrompt,
  }) {
    final expected = _extractVariationGroupCounts(originalPrompt);
    if (expected.isEmpty) return true;
    final actual = _extractVariationGroupCounts(optimizedPrompt);
    for (final entry in expected.entries) {
      if ((actual[entry.key] ?? 0) < entry.value) {
        return false;
      }
    }
    return true;
  }

  /// Rewrites [prompt] into a clearer, more specific prompt using a Gemini
  /// text model. Returns a failed result (never throws) for validation,
  /// transport, API, or empty-response errors.
  Future<GeminiPromptOptimizationResult> optimizePrompt({
    required String apiKey,
    required String prompt,
    String? modelId,
    bool retryOnTimeout = false,
    GeminiCancelToken? cancelToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    final stopwatch = Stopwatch()..start();
    GeminiPromptOptimizationResult cancelledResult() {
      stopwatch.stop();
      return GeminiPromptOptimizationResult(
        durationMs: stopwatch.elapsedMilliseconds,
        isCancelled: true,
        errorMessage: 'プロンプトの最適化がキャンセルされました。',
      );
    }

    GeminiPromptOptimizationResult failure(
      String message, {
      GeminiUsageMetadata? usageMetadata,
    }) {
      stopwatch.stop();
      return GeminiPromptOptimizationResult(
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: message,
        usageMetadata: usageMetadata,
      );
    }

    if (_isCancelled(cancelToken)) return cancelledResult();

    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) {
      return failure('Gemini API キーが未設定です。設定画面から入力してください。');
    }
    if (!AppSettings.isValidApiKey(trimmedKey)) {
      return failure('Gemini API キーに無効な制御文字が含まれているか、長すぎます。');
    }
    final normalizedModelId = AppSettings.normalizeModelId(
      modelId ?? AppSettings.defaultPromptOptimizationModelId,
    );
    if (normalizedModelId.isEmpty) {
      return failure('プロンプト最適化モデル ID が未設定です。設定画面から指定してください。');
    }
    if (!AppSettings.isValidModelId(normalizedModelId)) {
      return failure('プロンプト最適化モデル ID に無効な文字が含まれています。');
    }
    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty) {
      return failure('最適化するプロンプトを入力してください。');
    }
    if (trimmedPrompt.length > _maxPromptInputLength) {
      return failure(
        '最適化するプロンプトが長すぎます（最大$_maxPromptInputLength文字）。',
      );
    }

    final cooldownScope = _modelCooldownScope(normalizedModelId);
    try {
      final generationConfig = <String, dynamic>{
        'temperature': 0.2,
        'maxOutputTokens': _maxOptimizeOutputTokens,
        if (normalizedModelId.startsWith('gemini-2.5-flash'))
          'thinkingConfig': {'thinkingBudget': 0},
      };
      final body = jsonEncode({
        'systemInstruction': {
          'parts': [
            {'text': promptOptimizationSystemInstruction},
          ],
        },
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': trimmedPrompt},
            ],
          },
        ],
        'generationConfig': generationConfig,
      });
      final uri = Uri.parse(
        '$_baseUrl/${Uri.encodeComponent(normalizedModelId)}:generateContent',
      );
      final headers = {
        'Content-Type': 'application/json',
        'x-goog-api-key': trimmedKey,
      };

      final outcome = await _executePostWithRetry(
        uri: uri,
        headers: headers,
        body: body,
        timeout: const Duration(seconds: 60),
        maxResponseBytes: _maxMetadataResponseBytes,
        cooldownScope: cooldownScope,
        isIdempotent: false,
        retryOnTimeout: retryOnTimeout,
        retryAttemptLabel: 'プロンプト最適化を再試行中',
        apiKey: trimmedKey,
        cancelToken: cancelToken,
        onStatusUpdate: onStatusUpdate,
      );

      if (outcome.cancelled || _isCancelled(cancelToken)) {
        return cancelledResult();
      }
      final response = outcome.response;
      if (response == null) {
        return failure(
          '通信エラー: ${outcome.lastTransportError != null ? _formatTransportError(outcome.lastTransportError!, apiKey: trimmedKey) : '不明なエラー'}',
        );
      }
      if (_isRedirectStatus(response.statusCode)) {
        return failure(
          'リダイレクト応答 (${response.statusCode}) はセキュリティ保護のため拒否されました。',
        );
      }

      final decoded = await _decodeResponseJson(response.bodyBytes);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final errorObj = decoded?['error'];
        final rawApiMsg =
            (errorObj is Map ? errorObj['message'] : null)?.toString();
        final apiMsg = rawApiMsg != null && rawApiMsg.trim().isNotEmpty
            ? _sanitizeErrorMessage(rawApiMsg, apiKey: trimmedKey)
            : 'HTTP ${response.statusCode}';
        final prefix = _classifyHttpErrorPrefix(response.statusCode);
        return failure('$prefix: $apiMsg');
      }
      _clearExpiredCooldown(cooldownScope);

      if (decoded == null) {
        return failure('API レスポンスの JSON 解析に失敗しました。');
      }

      final usageMetadata = GeminiUsageMetadata.tryParse(decoded['usageMetadata']);
      final candidates = decoded['candidates'];
      if (candidates is! List || candidates.isEmpty) {
        final feedback = decoded['promptFeedback'];
        final blockReason = feedback is Map
            ? feedback['blockReason']?.toString().trim()
            : null;
        final blockReasonMessage = feedback is Map
            ? feedback['blockReasonMessage']?.toString().trim()
            : null;
        if ((blockReason != null && blockReason.isNotEmpty) ||
            (blockReasonMessage != null && blockReasonMessage.isNotEmpty)) {
          final safeReason = blockReason != null && blockReason.isNotEmpty
              ? _sanitizeErrorMessage(blockReason, apiKey: trimmedKey)
              : 'UNKNOWN';
          final safeDetail =
              blockReasonMessage != null && blockReasonMessage.isNotEmpty
                  ? ' - ${_sanitizeErrorMessage(blockReasonMessage, apiKey: trimmedKey)}'
                  : '';
          return failure(
            '安全フィルタによりブロックされました ($safeReason)$safeDetail',
            usageMetadata: usageMetadata,
          );
        }
        return failure(
          'レスポンスに候補が含まれていませんでした。',
          usageMetadata: usageMetadata,
        );
      }

      final firstCandidate = candidates.first;
      final content = firstCandidate is Map ? firstCandidate['content'] : null;
      final rawParts = content is Map ? content['parts'] : null;
      final responseParts = rawParts is List ? rawParts : const <dynamic>[];
      final textBuffer = StringBuffer();
      for (final part in responseParts) {
        if (part is! Map || part['thought'] == true) continue;
        if (part['text'] is String) {
          textBuffer.write(part['text'] as String);
        }
      }
      final finishReason = firstCandidate is Map
          ? firstCandidate['finishReason']?.toString().trim() ?? ''
          : '';
      final optimized = _cleanOptimizedPrompt(
        textBuffer.toString(),
        originalPrompt: trimmedPrompt,
      );
      if (finishReason.isNotEmpty && finishReason != 'STOP') {
        final safeReason = _sanitizeErrorMessage(
          finishReason,
          apiKey: trimmedKey,
        );
        return failure(
          optimized.isEmpty
              ? '最適化結果が空でした (finishReason: $safeReason)'
              : 'プロンプト最適化が途中で終了したため、元のプロンプトを維持しました (finishReason: $safeReason)。',
          usageMetadata: usageMetadata,
        );
      }
      if (optimized.isEmpty) {
        return failure(
          '最適化結果が空でした。',
          usageMetadata: usageMetadata,
        );
      }
      if (optimized.length > _maxPromptOutputLength) {
        return failure(
          '最適化結果が長すぎるため破棄されました（最大$_maxPromptOutputLength文字）。',
          usageMetadata: usageMetadata,
        );
      }
      if (!_preservesAllVariationGroups(
        originalPrompt: trimmedPrompt,
        optimizedPrompt: optimized,
      )) {
        return failure(
          'プロンプト最適化でバリエーション構文（{...|...}）が保持されなかったため、元のプロンプトを維持しました。',
          usageMetadata: usageMetadata,
        );
      }
      stopwatch.stop();
      return GeminiPromptOptimizationResult(
        optimizedPrompt: optimized,
        durationMs: stopwatch.elapsedMilliseconds,
        usageMetadata: usageMetadata,
      );
    } on FormatException catch (e) {
      if (_isCancelled(cancelToken)) return cancelledResult();
      return failure(_sanitizeErrorMessage(e.message, apiKey: trimmedKey));
    } catch (e) {
      if (_isCancelled(cancelToken)) return cancelledResult();
      return failure('通信エラー: ${_formatTransportError(e, apiKey: trimmedKey)}');
    } finally {
      stopwatch.stop();
    }
  }

  static String _cleanOptimizedPrompt(String raw, {String? originalPrompt}) {
    var text = raw.trim();
    final openMatch = _fencedBlockOpenPattern.firstMatch(text);
    final closeMatch = _fencedBlockClosePattern.firstMatch(text);
    if (openMatch != null &&
        closeMatch != null &&
        openMatch.end <= closeMatch.start) {
      final inner = text.substring(openMatch.end, closeMatch.start);
      if (!inner.contains('```')) {
        text = inner.trim();
      }
    } else if (text.length >= 6 &&
        text.startsWith('```') &&
        text.endsWith('```')) {
      final inner = text.substring(3, text.length - 3);
      if (!inner.contains('```')) {
        text = inner.trim();
      }
    }
    if (text.length >= 2) {
      final first = text[0];
      final last = text[text.length - 1];
      if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
        final orig = originalPrompt?.trim() ?? '';
        final originalHadMatchingQuotes =
            orig.length >= 2 && orig[0] == first && orig[orig.length - 1] == first;
        if (!originalHadMatchingQuotes) {
          final inner = text.substring(1, text.length - 1).trim();
          if (!inner.contains(first)) text = inner;
        }
      }
    }
    return text;
  }

  Future<(bool ok, String message)> testConnection({
    required String apiKey,
    required String modelId,
    GeminiCancelToken? cancelToken,
  }) async {
    if (_isCancelled(cancelToken)) {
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
      final response = await _sendRequestCancellable(
        method: 'GET',
        uri: uri,
        headers: {'x-goog-api-key': trimmedKey},
        timeout: const Duration(seconds: 20),
        maxResponseBytes: _maxMetadataResponseBytes,
        cancelToken: cancelToken,
      );
      if (_isCancelled(cancelToken)) {
        return (false, '接続テストはキャンセルされました。');
      }
      if (_isRedirectStatus(response.statusCode)) {
        return (
          false,
          '接続失敗 (${_classifyHttpErrorPrefix(response.statusCode)}): リダイレクト応答はセキュリティ保護のため拒否されました。',
        );
      }
      final decoded = await _decodeResponseJson(response.bodyBytes);
      if (response.statusCode == 200) {
        if (decoded == null) {
          return (false, '接続失敗: API レスポンスの JSON 解析に失敗しました。');
        }
        final rawDisplayName = decoded['displayName']?.toString();
        final displayName =
            rawDisplayName != null && rawDisplayName.trim().isNotEmpty
                ? _sanitizeErrorMessage(
                    rawDisplayName,
                    apiKey: trimmedKey,
                    maxLength: 120,
                  )
                : normalizedModelId;
        return (true, '接続成功: $displayName');
      }
      final errorObj = decoded?['error'];
      final rawMsg = (errorObj is Map ? errorObj['message'] : null)?.toString();
      final msg = rawMsg != null && rawMsg.trim().isNotEmpty
          ? _sanitizeErrorMessage(rawMsg, apiKey: trimmedKey)
          : 'HTTP ${response.statusCode}';
      return (
        false,
        '接続失敗 (${_classifyHttpErrorPrefix(response.statusCode)}): $msg',
      );
    } on _CancelledException {
      return (false, '接続テストはキャンセルされました。');
    } on FormatException catch (e) {
      if (_isCancelled(cancelToken)) {
        return (false, '接続テストはキャンセルされました。');
      }
      return (false, '接続失敗: ${_sanitizeErrorMessage(e.message, apiKey: trimmedKey)}');
    } catch (e) {
      if (_isCancelled(cancelToken)) {
        return (false, '接続テストはキャンセルされました。');
      }
      return (false, '接続エラー: ${_formatTransportError(e, apiKey: trimmedKey)}');
    }
  }

  static String? _headerValueIgnoreCaseStatic(
    Map<String, String> headers,
    String lowerKey,
  ) {
    final direct = headers[lowerKey];
    if (direct != null) return direct;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lowerKey) {
        return entry.value;
      }
    }
    return null;
  }

  String? _headerValueIgnoreCase(Map<String, String> headers, String lowerKey) =>
      _headerValueIgnoreCaseStatic(headers, lowerKey);
}
