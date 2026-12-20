import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../utils/reference_image_compressor.dart';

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
  });

  final int paneIndex;
  final int durationMs;
  final Uint8List? imageBytes;
  final String mimeType;
  final List<({Uint8List bytes, String mimeType})> extraImages;
  final String? captionText;
  final String? errorMessage;
  final bool isCancelled;

  List<({Uint8List bytes, String mimeType})> get allImages {
    final primary = imageBytes;
    if (primary == null) return const [];
    if (extraImages.isEmpty) {
      return [(bytes: primary, mimeType: mimeType)];
    }
    return [(bytes: primary, mimeType: mimeType), ...extraImages];
  }

  bool get isSuccess => imageBytes != null && errorMessage == null && !isCancelled;
}

class GeminiPromptOptimizationResult {
  const GeminiPromptOptimizationResult({
    this.optimizedPrompt,
    this.errorMessage,
    this.isCancelled = false,
    this.durationMs = 0,
  });

  final String? optimizedPrompt;
  final String? errorMessage;
  final bool isCancelled;
  final int durationMs;

  bool get isSuccess =>
      optimizedPrompt != null && errorMessage == null && !isCancelled;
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
  DateTime? _rateLimitCooldownUntil;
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

  /// Test visibility for the shared 429 cooldown state.
  @visibleForTesting
  bool get hasActiveRateLimitCooldown {
    final until = _rateLimitCooldownUntil;
    return until != null && until.isAfter(DateTime.now());
  }

  // Gemini inline image requests are limited to a 20MB total request body
  // (prompt + base64 data). Base64 expands raw bytes by ~4/3, so keep the
  // inline reference budget near 14MB; larger inputs can fall back to the
  // Gemini Files API upload flow when useFilesApiFallback is enabled.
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
  static const int _computeBase64ThresholdLength = 1024 * 1024;
  static const int _maxRetryDelayMs = 60000;
  static const Set<int> _retryableStatusCodes = {429, 500, 502, 503, 504};
  static const String _baseUrl =
      'https://generativelanguage.googleapis.com/v1beta/models';
  static const String _filesUploadUrl =
      'https://generativelanguage.googleapis.com/upload/v1beta/files';
  static const String _filesBaseUrl =
      'https://generativelanguage.googleapis.com/v1beta';
  static final RegExp _validFileNamePattern = RegExp(r'^files/[a-zA-Z0-9._-]+$');
  static const Set<String> _supportedImageSizes = {'512', '1K', '2K', '4K', '8K'};
  static final RegExp _aspectRatioPattern = RegExp(r'^[1-9][0-9]?:[1-9][0-9]?$');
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

  /// Accepts only well-formed `W:H` ratios (1-2 digits per side, no zeros).
  /// `auto` and malformed values return null so the request omits
  /// `imageConfig.aspectRatio` instead of failing with HTTP 400.
  static String? _sanitizeAspectRatio(String? raw) {
    final normalized = raw?.trim() ?? '';
    if (normalized.isEmpty) return null;
    return _aspectRatioPattern.hasMatch(normalized) ? normalized : null;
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

  Future<http.Response> _sendGetCancellable({
    required Uri uri,
    required Map<String, String> headers,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (_isDisposed) {
      throw const _CancelledException();
    }
    final acquired = _acquireClient();
    final bool useTransient = acquired.isTransient;
    final http.Client client = acquired.client;

    final completer = Completer<http.Response>();
    final timeoutTimer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(
          TimeoutException('Request timed out after ${timeout.inSeconds}s'),
        );
      }
    });
    _activeTimers.add(timeoutTimer);

    void onAbort() {
      if (useTransient) {
        try {
          client.close();
        } catch (_) {}
      }
      if (!completer.isCompleted) {
        completer.completeError(const _CancelledException());
      }
    }

    _cancelWaiters.add(onAbort);

    try {
      final getFuture = client.get(uri, headers: headers);
      unawaited(
        getFuture.then<void>(
          (resp) {
            if (!completer.isCompleted) {
              completer.complete(resp);
            }
          },
          onError: (Object err, StackTrace st) {
            if (!completer.isCompleted) {
              completer.completeError(err, st);
            }
          },
        ),
      );
      final response = await completer.future;
      if (_isDisposed) {
        throw const _CancelledException();
      }
      return response;
    } finally {
      _activeTimers.remove(timeoutTimer);
      timeoutTimer.cancel();
      _cancelWaiters.remove(onAbort);
      if (useTransient) {
        try {
          client.close();
        } catch (_) {}
      }
    }
  }

  Future<http.Response> _sendPostCancellable({
    required Uri uri,
    required Map<String, String> headers,
    required Object body,
    Duration timeout = const Duration(seconds: 120),
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
  }) async {
    if (_isCancelled(cancelToken, secondaryToken)) {
      throw const _CancelledException();
    }
    final acquired = _acquireClient();
    final bool useTransient = acquired.isTransient;
    final http.Client client = acquired.client;
    if (useTransient) {
      cancelToken?.attachClient(client);
      secondaryToken?.attachClient(client);
    }

    final completer = Completer<http.Response>();
    final timeoutTimer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(
          TimeoutException('Request timed out after ${timeout.inSeconds}s'),
        );
      }
    });
    _activeTimers.add(timeoutTimer);

    void onAbort() {
      if (useTransient) {
        try {
          client.close();
        } catch (_) {}
      }
      if (!completer.isCompleted) {
        completer.completeError(const _CancelledException());
      }
    }

    _cancelWaiters.add(onAbort);
    cancelToken?.addListener(onAbort);
    secondaryToken?.addListener(onAbort);

    try {
      final postFuture = client.post(uri, headers: headers, body: body);
      unawaited(
        postFuture.then<void>(
          (resp) {
            if (!completer.isCompleted) {
              completer.complete(resp);
            }
          },
          onError: (Object err, StackTrace st) {
            if (!completer.isCompleted) {
              completer.completeError(err, st);
            }
          },
        ),
      );
      final response = await completer.future;
      if (_isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      return response;
    } finally {
      _activeTimers.remove(timeoutTimer);
      timeoutTimer.cancel();
      _cancelWaiters.remove(onAbort);
      cancelToken?.removeListener(onAbort);
      secondaryToken?.removeListener(onAbort);
      if (useTransient) {
        cancelToken?.detachClient(client);
        secondaryToken?.detachClient(client);
        try {
          client.close();
        } catch (_) {}
      }
    }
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

    // Read and compress one image at a time so raw uncompressed byte buffers
    // can be garbage-collected before processing the next reference image.
    final prepared = <({String fileName, Uint8List bytes, String mimeType})>[];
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
      }
      prepared.add((
        fileName: ref.fileName,
        bytes: finalBytes,
        mimeType: finalMime,
      ));
    }

    var totalBytes = 0;
    var exceedsSingle = false;
    for (final entry in prepared) {
      totalBytes += entry.bytes.length;
      if (entry.bytes.length > maxSingleReferenceBytes) {
        exceedsSingle = true;
      }
    }
    final exceedsTotal = totalBytes > maxTotalReferenceBytes;

    if (!exceedsSingle && !exceedsTotal) {
      final parts = <Map<String, dynamic>>[];
      for (final entry in prepared) {
        if (_isCancelled(cancelToken, secondaryToken)) {
          throw const _CancelledException();
        }
        final data = entry.bytes.length >= _computeBase64ThresholdLength
            ? await compute(base64Encode, entry.bytes)
            : base64Encode(entry.bytes);
        parts.add({
          'inlineData': {'mimeType': entry.mimeType, 'data': data},
        });
      }
      return (parts: parts, uploadedFileNames: const <String>[]);
    }

    if (!useFilesApiFallback) {
      throw FormatException(
        '参照画像のサイズ（約 ${(totalBytes / (1024 * 1024)).toStringAsFixed(1)}MB）がインライン送信上限 (14MB) を超えています。',
      );
    }

    final uploadIndices = <int>{};
    var inlineSum = 0;
    for (var i = 0; i < prepared.length; i++) {
      if (prepared[i].bytes.length > maxSingleReferenceBytes) {
        uploadIndices.add(i);
      } else {
        inlineSum += prepared[i].bytes.length;
      }
    }
    if (inlineSum > maxTotalReferenceBytes) {
      final candidates = [
        for (var i = 0; i < prepared.length; i++)
          if (!uploadIndices.contains(i)) i,
      ]..sort((a, b) => prepared[b].bytes.length.compareTo(prepared[a].bytes.length));
      for (final idx in candidates) {
        if (inlineSum <= maxTotalReferenceBytes) break;
        uploadIndices.add(idx);
        inlineSum -= prepared[idx].bytes.length;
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
        if (uploadIndices.contains(i)) {
          final uploaded = await _uploadToGeminiFilesApi(
            apiKey: apiKey,
            fileName: entry.fileName,
            mimeType: entry.mimeType,
            bytes: entry.bytes,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          uploadedNames.add(uploaded.name);
          parts[i] = {
            'fileData': {
              'mimeType': uploaded.mimeType,
              'fileUri': uploaded.uri,
            },
          };
        } else {
          final data = entry.bytes.length >= _computeBase64ThresholdLength
              ? await compute(base64Encode, entry.bytes)
              : base64Encode(entry.bytes);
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
    }
  }

  Future<http.Response> _sendUploadPostWithRetry({
    required Uri uri,
    required Map<String, String> headers,
    required Object body,
    required Duration timeout,
    required String errorPrefix,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
  }) async {
    http.Response? response;
    Object? lastTransportError;
    for (var attempt = 0; attempt <= _maxRetries; attempt++) {
      if (_isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      final cooldownOk = await _waitForSharedCooldownIfNeeded(
        cancelToken: cancelToken,
        secondaryToken: secondaryToken,
      );
      if (!cooldownOk || _isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      try {
        response = await _sendPostCancellable(
          uri: uri,
          headers: headers,
          body: body,
          timeout: timeout,
          cancelToken: cancelToken,
          secondaryToken: secondaryToken,
        );
        lastTransportError = null;
      } on _CancelledException {
        rethrow;
      } on TimeoutException catch (e) {
        lastTransportError = e;
        if (attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken)) {
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) throw const _CancelledException();
          continue;
        }
        rethrow;
      } on http.ClientException catch (e) {
        lastTransportError = e;
        if (attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken)) {
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) throw const _CancelledException();
          continue;
        }
        rethrow;
      } on IOException catch (e) {
        lastTransportError = e;
        if (attempt < _maxRetries &&
            !_isCancelled(cancelToken, secondaryToken)) {
          final delayMs = _computeRetryDelayMs(attempt: attempt);
          final ok = await _delayCancellable(
            delayMs,
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          if (!ok) throw const _CancelledException();
          continue;
        }
        rethrow;
      }

      if (_isCancelled(cancelToken, secondaryToken)) {
        throw const _CancelledException();
      }
      if (_retryableStatusCodes.contains(response.statusCode)) {
        final delayMs = _computeRetryDelayMs(
          attempt: attempt,
          retryAfterHeader: _headerValueIgnoreCase(
            response.headers,
            'retry-after',
          ),
        );
        if (response.statusCode == 429 && attempt < _maxRetries) {
          _recordRateLimitCooldown(delayMs);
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
      }
      break;
    }
    if (response == null) {
      throw FormatException(
        '$errorPrefix (${_formatTransportError(lastTransportError ?? '不明なエラー')})',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw FormatException('$errorPrefix (${response.statusCode})');
    }
    return response;
  }

  Future<({String name, String uri, String mimeType})>
  _uploadToGeminiFilesApi({
    required String apiKey,
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
  }) async {
    final trimmedKey = apiKey.trim();
    final startResp = await _sendUploadPostWithRetry(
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
      timeout: const Duration(seconds: 30),
      errorPrefix: 'Files API アップロード開始エラー',
      cancelToken: cancelToken,
      secondaryToken: secondaryToken,
    );
    final rawUploadUrl =
        _headerValueIgnoreCase(startResp.headers, 'x-goog-upload-url')
            ?.trim() ??
        '';
    final uploadUri = Uri.tryParse(rawUploadUrl);
    final uploadHost = uploadUri == null
        ? ''
        : AppSettings.canonicalHost(uploadUri.host);
    final isAllowedUploadHost =
        uploadHost == 'generativelanguage.googleapis.com' ||
        uploadHost.endsWith('.googleapis.com');
    if (uploadUri == null ||
        uploadUri.scheme.toLowerCase() != 'https' ||
        uploadUri.userInfo.isNotEmpty ||
        (uploadUri.hasPort && uploadUri.port != 443) ||
        !isAllowedUploadHost) {
      throw const FormatException('Files API から有効なアップロード URI を取得できませんでした。');
    }

    final uploadResp = await _sendUploadPostWithRetry(
      uri: uploadUri,
      headers: {
        'Content-Length': '${bytes.length}',
        'X-Goog-Upload-Offset': '0',
        'X-Goog-Upload-Command': 'upload, finalize',
      },
      body: bytes,
      timeout: const Duration(seconds: 120),
      errorPrefix: 'Files API ファイル送信エラー',
      cancelToken: cancelToken,
      secondaryToken: secondaryToken,
    );
    final respText = utf8.decode(uploadResp.bodyBytes, allowMalformed: true);
    final decoded = _tryDecodeJson(respText);
    final rawFile = decoded?['file'];
    final fileMap = rawFile is Map<String, dynamic> ? rawFile : decoded;
    final name = fileMap?['name']?.toString().trim() ?? '';
    final uri = fileMap?['uri']?.toString().trim() ?? '';
    final serverMime =
        fileMap?['mimeType']?.toString().trim() ?? mimeType;
    if (uri.isEmpty) {
      if (name.isNotEmpty) {
        await _cleanupUploadedFiles([name], apiKey: trimmedKey);
      }
      throw const FormatException('Files API レスポンスに file URI が含まれていませんでした。');
    }
    return (
      name: name,
      uri: uri,
      mimeType: serverMime.isEmpty ? mimeType : serverMime,
    );
  }

  Future<void> _cleanupUploadedFiles(
    List<String> fileNames, {
    required String apiKey,
  }) async {
    if (_isDisposed || fileNames.isEmpty) return;
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) return;
    final validNames = [
      for (final rawName in fileNames)
        if (_validFileNamePattern.hasMatch(rawName.trim())) rawName.trim(),
    ];
    if (validNames.isEmpty) return;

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

    void onAbort() {
      closeClient();
      if (!done.isCompleted) done.complete();
    }

    final timeoutTimer = Timer(const Duration(seconds: 15), onAbort);
    _activeTimers.add(timeoutTimer);
    _cancelWaiters.add(onAbort);
    try {
      unawaited(
        Future.wait(
          validNames.map((name) async {
            if (_isDisposed) return;
            try {
              await client.delete(
                Uri.parse('$_filesBaseUrl/$name'),
                headers: {'x-goog-api-key': trimmedKey},
              );
            } catch (_) {}
          }),
        ).whenComplete(() {
          if (!done.isCompleted) done.complete();
        }),
      );
      await done.future;
    } finally {
      _activeTimers.remove(timeoutTimer);
      timeoutTimer.cancel();
      _cancelWaiters.remove(onAbort);
      closeClient();
    }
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
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
  }) async {
    while (!_isCancelled(cancelToken, secondaryToken)) {
      final until = _rateLimitCooldownUntil;
      if (until == null) return true;
      final remainingMs = until.difference(DateTime.now()).inMilliseconds;
      if (remainingMs <= 0) return true;
      final clampedMs = remainingMs.clamp(0, _maxRetryDelayMs);
      onStatusUpdate?.call(
        'レート制限クールダウン中 (${(clampedMs / 1000).toStringAsFixed(1)}s)...',
      );
      final ok = await _delayCancellable(
        clampedMs,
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

  String _buildRequestBodyJson({
    required String prompt,
    required List<Map<String, dynamic>> referenceParts,
    required String aspectRatio,
    String? imageSize,
    String? thinkingLevel,
    String? systemInstruction,
    double? temperature,
  }) {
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
    List<Map<String, dynamic>>? preEncodedReferenceParts,
    String? preEncodedBody,
    GeminiCancelToken? cancelToken,
    GeminiCancelToken? secondaryToken,
    void Function(String status)? onStatusUpdate,
  }) async {
    final stopwatch = Stopwatch()..start();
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
    final uploadedFilesOwnedHere = <String>[];
    // In parallel mode the caller uploads once, so this pane must not delete
    // files that later panes still reference.
    final canCleanupUploadsHere = preEncodedReferenceParts == null;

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
            apiKey: apiKey,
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
        encodedBody = _buildRequestBodyJson(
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
        'x-goog-api-key': apiKey.trim(),
      };

      http.Response? response;
      Object? lastTransportError;
      for (var attempt = 0; attempt <= _maxRetries; attempt++) {
        if (_isCancelled(cancelToken, secondaryToken)) {
          stopwatch.stop();
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            isCancelled: true,
            errorMessage: '処理がキャンセルされました。',
          );
        }

        final cooldownOk = await _waitForSharedCooldownIfNeeded(
          onStatusUpdate: onStatusUpdate,
          cancelToken: cancelToken,
          secondaryToken: secondaryToken,
        );
        if (!cooldownOk || _isCancelled(cancelToken, secondaryToken)) {
          stopwatch.stop();
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            isCancelled: true,
            errorMessage: '処理がキャンセルされました。',
          );
        }

        if (attempt > 0) {
          onStatusUpdate?.call('リトライ送信中 ($attempt/$_maxRetries)...');
        }

        try {
          response = await _sendPostCancellable(
            uri: uri,
            headers: headers,
            body: encodedBody,
            timeout: const Duration(seconds: 120),
            cancelToken: cancelToken,
            secondaryToken: secondaryToken,
          );
          lastTransportError = null;
        } on _CancelledException {
          rethrow;
        } on TimeoutException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries &&
              !_isCancelled(cancelToken, secondaryToken)) {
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
              stopwatch.stop();
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                isCancelled: true,
                errorMessage: '処理がキャンセルされました。',
              );
            }
            continue;
          }
          rethrow;
        } on http.ClientException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries &&
              !_isCancelled(cancelToken, secondaryToken)) {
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
              stopwatch.stop();
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                isCancelled: true,
                errorMessage: '処理がキャンセルされました。',
              );
            }
            continue;
          }
          rethrow;
        } on IOException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries &&
              !_isCancelled(cancelToken, secondaryToken)) {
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
              stopwatch.stop();
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                isCancelled: true,
                errorMessage: '処理がキャンセルされました。',
              );
            }
            continue;
          }
          rethrow;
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

        if (_retryableStatusCodes.contains(response.statusCode)) {
          final delayMs = _computeRetryDelayMs(
            attempt: attempt,
            retryAfterHeader: _headerValueIgnoreCase(
              response.headers,
              'retry-after',
            ),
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
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
              secondaryToken: secondaryToken,
            );
            if (!ok) {
              stopwatch.stop();
              return GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: stopwatch.elapsedMilliseconds,
                isCancelled: true,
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
          errorMessage:
              '通信エラー: ${lastTransportError != null ? _formatTransportError(lastTransportError) : '不明なエラー'}',
        );
      }

      stopwatch.stop();
      if (_isCancelled(cancelToken, secondaryToken)) {
        return GeminiImageGenerationResult(
          paneIndex: paneIndex,
          durationMs: stopwatch.elapsedMilliseconds,
          isCancelled: true,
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
      final extraImages = <({Uint8List bytes, String mimeType})>[];
      final textBuffer = StringBuffer();
      var sawEmptyImageData = false;
      var sawCorruptBase64 = false;

      for (final part in responseParts) {
        if (part is! Map) continue;
        // Skip model intermediate thinking parts (rough drafts / thought logs)
        // returned by Gemini 3 / Nano Banana thinking models.
        if (part['thought'] == true) continue;

        final inlineData = part['inlineData'] ?? part['inline_data'];
        if (inlineData is Map && inlineData['data'] is String) {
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
              if (_isCancelled(cancelToken, secondaryToken)) {
                return GeminiImageGenerationResult(
                  paneIndex: paneIndex,
                  durationMs: stopwatch.elapsedMilliseconds,
                  isCancelled: true,
                  errorMessage: '処理がキャンセルされました。',
                );
              }
              if (decodedBytes.isEmpty) {
                sawEmptyImageData = true;
                continue;
              }
              final safeMime = ImageMediaUtils.sanitizeMimeType(rawMime);
              if (imageBytes == null) {
                imageBytes = decodedBytes;
                mimeType = safeMime;
              } else {
                extraImages.add((bytes: decodedBytes, mimeType: safeMime));
              }
            } on FormatException {
              sawCorruptBase64 = true;
            }
          }
        }
        if (part['text'] is String) {
          if (textBuffer.isNotEmpty) textBuffer.writeln();
          textBuffer.write(part['text']);
        }
      }

      if (imageBytes == null) {
        if (sawCorruptBase64) {
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            captionText: textBuffer.isEmpty ? null : textBuffer.toString(),
            errorMessage: 'API レスポンスの画像データ（Base64）が破損しています。',
          );
        }
        if (sawEmptyImageData) {
          return GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: stopwatch.elapsedMilliseconds,
            captionText: textBuffer.isEmpty ? null : textBuffer.toString(),
            errorMessage: 'API レスポンスの画像データが空でした。',
          );
        }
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
        extraImages: List<({Uint8List bytes, String mimeType})>.unmodifiable(
          extraImages,
        ),
        captionText: textBuffer.isEmpty ? null : textBuffer.toString(),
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
      // Reference/size/format validation errors are user-facing, not
      // transport failures.
      return GeminiImageGenerationResult(
        paneIndex: paneIndex,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: e.message,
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
        errorMessage: '通信エラー: ${_formatTransportError(e)}',
      );
    } finally {
      if (canCleanupUploadsHere && uploadedFilesOwnedHere.isNotEmpty) {
        await _cleanupUploadedFiles(uploadedFilesOwnedHere, apiKey: apiKey);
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
    if (_isCancelled(cancelToken)) {
      final results = <GeminiImageGenerationResult>[];
      for (final paneIndex in paneIndices) {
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
    final uploadedFileNames = <String>[];
    if (referenceImages.isNotEmpty) {
      final activePrepPanes = [
        for (final p in paneIndices)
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
          apiKey: apiKey,
          autoResizeReferenceImages: autoResizeReferenceImages,
          useFilesApiFallback: useFilesApiFallback,
          cancelToken: prepCancelToken,
          onStatusUpdate: onPaneStatusUpdate == null
              ? null
              : (status) {
                  for (final pane in activePrepPanes) {
                    onPaneStatusUpdate(pane, status);
                  }
                },
        );
        preEncodedReferenceParts = prepared.parts;
        uploadedFileNames.addAll(prepared.uploadedFileNames);
      } on _CancelledException {
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in paneIndices) {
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
      } on FormatException catch (e) {
        final cancelled = _isCancelled(cancelToken, prepCancelToken);
        final msg = cancelled ? '処理がキャンセルされました。' : e.message;
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in paneIndices) {
          final result = GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: 0,
            isCancelled: cancelled,
            errorMessage: msg,
          );
          await onPaneCompleted?.call(result);
          results.add(result);
        }
        return results;
      } catch (e) {
        final cancelled = _isCancelled(cancelToken, prepCancelToken);
        final msg = cancelled
            ? '処理がキャンセルされました。'
            : '参照画像の読み込みに失敗しました: ${_formatTransportError(e)}';
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in paneIndices) {
          final result = GeminiImageGenerationResult(
            paneIndex: paneIndex,
            durationMs: 0,
            isCancelled: cancelled,
            errorMessage: msg,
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

    try {
      if (_isCancelled(cancelToken)) {
        final results = <GeminiImageGenerationResult>[];
        for (final paneIndex in paneIndices) {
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

      final basePrompt = prompt.trim();
      final baseModelId = AppSettings.normalizeModelId(modelId);
      String? sharedEncodedBody;

      final safeStaggerMs = staggerIntervalMs < 0 ? 0 : staggerIntervalMs;
      final futures = <Future<GeminiImageGenerationResult>>[];
      for (var order = 0; order < paneIndices.length; order++) {
        final paneIndex = paneIndices[order];
        final paneCancelToken = perPaneCancelTokens?[paneIndex];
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
            final shouldProceed = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
              secondaryToken: paneCancelToken,
            );
            if (!shouldProceed) {
              final cancelled = GeminiImageGenerationResult(
                paneIndex: paneIndex,
                durationMs: 0,
                isCancelled: true,
                errorMessage: '処理がキャンセルされました。',
              );
              await onPaneCompleted?.call(cancelled);
              return cancelled;
            }
          }
          if (_isCancelled(cancelToken, paneCancelToken)) {
            final cancelled = GeminiImageGenerationResult(
              paneIndex: paneIndex,
              durationMs: 0,
              isCancelled: true,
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
              ? (sharedEncodedBody ??= _buildRequestBodyJson(
                  prompt: basePrompt,
                  referenceParts: preEncodedReferenceParts,
                  aspectRatio: aspectRatio,
                  imageSize: imageSize,
                  thinkingLevel: thinkingLevel,
                  systemInstruction: systemInstruction,
                  temperature: temperature,
                ))
              : _buildRequestBodyJson(
                  prompt: panePrompt,
                  referenceParts: preEncodedReferenceParts,
                  aspectRatio: aspectRatio,
                  imageSize: paneImageSize,
                  thinkingLevel: paneThinkingLevel,
                  systemInstruction: systemInstruction,
                  temperature: temperature,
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
            systemInstruction: systemInstruction,
            temperature: temperature,
            autoResizeReferenceImages: autoResizeReferenceImages,
            useFilesApiFallback: useFilesApiFallback,
            preEncodedReferenceParts: preEncodedReferenceParts,
            preEncodedBody: bodyForPane,
            cancelToken: cancelToken,
            secondaryToken: paneCancelToken,
            onStatusUpdate: onPaneStatusUpdate == null
                ? null
                : (status) => onPaneStatusUpdate(paneIndex, status),
          );
          await onPaneCompleted?.call(result);
          return result;
        }());
      }
      return await Future.wait(futures);
    } finally {
      if (uploadedFileNames.isNotEmpty) {
        await _cleanupUploadedFiles(uploadedFileNames, apiKey: apiKey);
      }
    }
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

  /// Rewrites [prompt] into a clearer, more specific prompt using a Gemini
  /// text model. Returns a failed result (never throws) for validation,
  /// transport, API, or empty-response errors.
  Future<GeminiPromptOptimizationResult> optimizePrompt({
    required String apiKey,
    required String prompt,
    String? modelId,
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

    GeminiPromptOptimizationResult failure(String message) {
      stopwatch.stop();
      return GeminiPromptOptimizationResult(
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: message,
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

    try {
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
        'generationConfig': {'temperature': 0.2},
      });
      final uri = Uri.parse(
        '$_baseUrl/${Uri.encodeComponent(normalizedModelId)}:generateContent',
      );
      final headers = {
        'Content-Type': 'application/json',
        'x-goog-api-key': trimmedKey,
      };

      http.Response? response;
      Object? lastTransportError;
      for (var attempt = 0; attempt <= _maxRetries; attempt++) {
        if (_isCancelled(cancelToken)) return cancelledResult();
        final cooldownOk = await _waitForSharedCooldownIfNeeded(
          onStatusUpdate: onStatusUpdate,
          cancelToken: cancelToken,
        );
        if (!cooldownOk || _isCancelled(cancelToken)) {
          return cancelledResult();
        }
        if (attempt > 0) {
          onStatusUpdate?.call(
            'プロンプト最適化を再試行中 ($attempt/$_maxRetries)...',
          );
        }
        response = null;
        try {
          response = await _sendPostCancellable(
            uri: uri,
            headers: headers,
            body: body,
            timeout: const Duration(seconds: 60),
            cancelToken: cancelToken,
          );
          lastTransportError = null;
        } on _CancelledException {
          return cancelledResult();
        } on TimeoutException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries && !_isCancelled(cancelToken)) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
            );
            if (!ok) return cancelledResult();
            continue;
          }
          break;
        } on http.ClientException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries && !_isCancelled(cancelToken)) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
            );
            if (!ok) return cancelledResult();
            continue;
          }
          break;
        } on IOException catch (e) {
          lastTransportError = e;
          if (attempt < _maxRetries && !_isCancelled(cancelToken)) {
            final delayMs = _computeRetryDelayMs(attempt: attempt);
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
            );
            if (!ok) return cancelledResult();
            continue;
          }
          break;
        }

        if (_isCancelled(cancelToken)) return cancelledResult();
        final status = response.statusCode;
        if (_retryableStatusCodes.contains(status)) {
          final delayMs = _computeRetryDelayMs(
            attempt: attempt,
            retryAfterHeader: _headerValueIgnoreCase(
              response.headers,
              'retry-after',
            ),
          );
          if (status == 429 && attempt < _maxRetries) {
            _recordRateLimitCooldown(delayMs);
          }
          if (attempt < _maxRetries) {
            final ok = await _delayCancellable(
              delayMs,
              cancelToken: cancelToken,
            );
            if (!ok) return cancelledResult();
            continue;
          }
        }
        break;
      }

      if (response == null) {
        return failure(
          '通信エラー: ${lastTransportError != null ? _formatTransportError(lastTransportError) : '不明なエラー'}',
        );
      }
      if (_isCancelled(cancelToken)) return cancelledResult();

      final responseText = utf8.decode(
        response.bodyBytes,
        allowMalformed: true,
      );
      final decoded = _tryDecodeJson(responseText);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final errorObj = decoded?['error'];
        final apiMsg =
            (errorObj is Map ? errorObj['message'] : null)?.toString() ??
            'HTTP ${response.statusCode}';
        final prefix = switch (response.statusCode) {
          429 => 'レート制限 (429)',
          401 || 403 => 'アクセス制限/権限エラー (${response.statusCode})',
          _ => 'API エラー (${response.statusCode})',
        };
        return failure('$prefix: $apiMsg');
      }
      if (decoded == null) {
        return failure('API レスポンスの JSON 解析に失敗しました。');
      }

      final candidates = decoded['candidates'];
      if (candidates is! List || candidates.isEmpty) {
        final feedback = decoded['promptFeedback'];
        final blockReason = (feedback is Map ? feedback['blockReason'] : null)
            ?.toString();
        return failure(
          blockReason != null
              ? '安全フィルタによりブロックされました ($blockReason)'
              : 'レスポンスに候補が含まれていませんでした。',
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
          if (textBuffer.isNotEmpty) textBuffer.writeln();
          textBuffer.write(part['text']);
        }
      }
      final optimized = _cleanOptimizedPrompt(textBuffer.toString());
      if (optimized.isEmpty) {
        final finishReason = firstCandidate is Map
            ? firstCandidate['finishReason']?.toString()
            : null;
        return failure(
          finishReason != null && finishReason != 'STOP'
              ? '最適化結果が空でした (finishReason: $finishReason)'
              : '最適化結果が空でした。',
        );
      }
      stopwatch.stop();
      return GeminiPromptOptimizationResult(
        optimizedPrompt: optimized,
        durationMs: stopwatch.elapsedMilliseconds,
      );
    } catch (e) {
      if (_isCancelled(cancelToken)) return cancelledResult();
      return failure('通信エラー: ${_formatTransportError(e)}');
    } finally {
      stopwatch.stop();
    }
  }

  static String _cleanOptimizedPrompt(String raw) {
    var text = raw.trim();
    final fenced = RegExp(
      r'^```[a-zA-Z0-9_-]*\r?\n([\s\S]*?)\r?\n```$',
    ).firstMatch(text);
    if (fenced != null) {
      text = fenced.group(1)!.trim();
    } else if (text.length >= 6 &&
        text.startsWith('```') &&
        text.endsWith('```')) {
      text = text.substring(3, text.length - 3).trim();
    }
    if (text.length >= 2) {
      final first = text[0];
      final last = text[text.length - 1];
      if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
        final inner = text.substring(1, text.length - 1).trim();
        if (!inner.contains(first)) text = inner;
      }
    }
    return text;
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
      final response = await _sendGetCancellable(
        uri: uri,
        headers: {'x-goog-api-key': trimmedKey},
        timeout: const Duration(seconds: 20),
      );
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
    } on _CancelledException {
      return (false, '接続テストはキャンセルされました。');
    } catch (e) {
      if (_isDisposed) {
        return (false, '接続テストはキャンセルされました。');
      }
      return (false, '接続エラー: ${_formatTransportError(e)}');
    }
  }

  static String _formatTransportError(Object error) {
    if (error is http.ClientException) {
      final uri = error.uri;
      if (uri != null && (uri.hasQuery || uri.fragment.isNotEmpty)) {
        final cleanUri = Uri(
          scheme: uri.scheme.isEmpty ? null : uri.scheme,
          userInfo: uri.userInfo.isEmpty ? null : uri.userInfo,
          host: uri.host.isEmpty ? null : uri.host,
          port: uri.hasPort ? uri.port : null,
          path: uri.path,
        );
        return 'ClientException: ${error.message}, uri=$cleanUri';
      }
    }
    return error.toString();
  }

  String? _headerValueIgnoreCase(Map<String, String> headers, String lowerKey) {
    final direct = headers[lowerKey];
    if (direct != null) return direct;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lowerKey) {
        return entry.value;
      }
    }
    return null;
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
