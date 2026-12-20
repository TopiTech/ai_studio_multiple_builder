import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

class CompressedReferencePayload {
  const CompressedReferencePayload({
    required this.bytes,
    required this.mimeType,
    required this.wasModified,
  });

  final Uint8List bytes;
  final String mimeType;
  final bool wasModified;
}

/// API 送信前に大きな参照画像を長辺上限 [maxDimension]px・JPEG 圧縮してサイズを削減する。
/// デコード不能な形式（HEIC など）や既に十分小さい画像はそのまま返す。
class ReferenceImageCompressor {
  const ReferenceImageCompressor._();

  static const int defaultMaxDimension = 2048;
  static const int defaultJpegQuality = 88;
  static const int _recompressThresholdBytes = 1024 * 1024;
  static const int _maxDecodePixels = 40000000;
  static const int _maxHighDepthDecodePixels = 16000000;
  static const Duration _compressionTimeout = Duration(seconds: 30);

  static Future<CompressedReferencePayload?> _runInKillableIsolate(
    _CompressArgs args, {
    required Duration timeout,
  }) async {
    final resultPort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final completer = Completer<CompressedReferencePayload?>();
    Isolate? isolate;
    Timer? timer;
    StreamSubscription<Object?>? resultSub;
    StreamSubscription<Object?>? errorSub;
    StreamSubscription<Object?>? exitSub;

    void finish(CompressedReferencePayload? value) {
      if (!completer.isCompleted) {
        completer.complete(value);
      }
    }

    void finishError(Object error, StackTrace stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }

    resultSub = resultPort.listen((message) {
      if (message is CompressedReferencePayload || message == null) {
        finish(message is CompressedReferencePayload ? message : null);
      } else {
        finish(null);
      }
    });
    errorSub = errorPort.listen((message) {
      if (message is List && message.isNotEmpty) {
        finishError(
          StateError(message.first?.toString() ?? 'Isolate error'),
          StackTrace.current,
        );
      } else {
        finishError(StateError('Isolate error'), StackTrace.current);
      }
    });
    exitSub = exitPort.listen((_) {
      finish(null);
    });

    try {
      isolate = await Isolate.spawn<_IsolateRequest>(
        _compressIsolateEntry,
        _IsolateRequest(sendPort: resultPort.sendPort, args: args),
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
        errorsAreFatal: true,
      );
      timer = Timer(timeout, () {
        isolate?.kill(priority: Isolate.immediate);
        finishError(
          TimeoutException('Reference image compression timed out', timeout),
          StackTrace.current,
        );
      });
      return await completer.future;
    } finally {
      timer?.cancel();
      await resultSub.cancel();
      await errorSub.cancel();
      await exitSub.cancel();
      resultPort.close();
      errorPort.close();
      exitPort.close();
      if (!completer.isCompleted) {
        isolate?.kill(priority: Isolate.immediate);
      }
    }
  }

  static void _compressIsolateEntry(_IsolateRequest request) {
    final result = _compressInIsolate(request.args);
    request.sendPort.send(result);
  }

  static Future<CompressedReferencePayload> maybeCompress({
    required Uint8List bytes,
    required String mimeType,
    int maxDimension = defaultMaxDimension,
    int jpegQuality = defaultJpegQuality,
    Duration? timeoutOverride,
  }) async {
    if (bytes.isEmpty || maxDimension < 1) {
      return CompressedReferencePayload(
        bytes: bytes,
        mimeType: mimeType,
        wasModified: false,
      );
    }
    final args = _CompressArgs(
      bytes: bytes,
      maxDimension: maxDimension,
      jpegQuality: jpegQuality,
    );
    CompressedReferencePayload? result;
    try {
      result = await _runInKillableIsolate(
        args,
        timeout: timeoutOverride ?? _compressionTimeout,
      );
    } on TimeoutException {
      debugPrint('ReferenceImageCompressor: compression timed out');
      result = null;
    } catch (e) {
      debugPrint('ReferenceImageCompressor: isolate failed (${e.runtimeType})');
      result = null;
    }
    if (result != null) {
      return result;
    }
    return CompressedReferencePayload(
      bytes: bytes,
      mimeType: mimeType,
      wasModified: false,
    );
  }

  static bool _isHighBitDepthImage(img.Decoder decoder, img.DecodeInfo info) {
    if (decoder is img.ExrDecoder) return true;
    if (info is img.PngInfo && info.bits > 8) return true;
    if (info is img.TiffInfo) {
      for (final image in info.images) {
        if (image.bitsPerSample > 8 ||
            image.sampleFormat == img.TiffFormat.float) {
          return true;
        }
      }
    }
    return false;
  }

  static bool _hasEffectiveTransparency(img.Image image) {
    if (!image.hasAlpha) return false;
    final maxAlpha = image.maxChannelValue;
    for (final pixel in image) {
      if (pixel.a < maxAlpha) {
        return true;
      }
    }
    return false;
  }

  static CompressedReferencePayload? _compressInIsolate(_CompressArgs args) {
    try {
      final decoder = img.findDecoderForData(args.bytes);
      if (decoder == null) {
        return null;
      }
      final info = decoder.startDecode(args.bytes);
      if (info == null || info.width <= 0 || info.height <= 0) {
        return null;
      }
      final pixelCap = _isHighBitDepthImage(decoder, info)
          ? _maxHighDepthDecodePixels
          : _maxDecodePixels;
      if (info.width > pixelCap ||
          info.height > pixelCap ||
          info.width > pixelCap ~/ info.height) {
        return null;
      }

      // Check header dimensions and byte size before decoding full pixel data.
      // EXIF orientation baking only swaps width and height, leaving max side invariant.
      final headerLongestSide =
          info.width > info.height ? info.width : info.height;
      final headerNeedsResize = headerLongestSide > args.maxDimension;
      final needsSizeReduction = args.bytes.length > _recompressThresholdBytes;
      if (!headerNeedsResize && !needsSizeReduction) {
        return null;
      }

      final decoded = decoder.decode(args.bytes, frame: 0);
      if (decoded == null) {
        return null;
      }

      var current = img.bakeOrientation(decoded);
      final longestSide = current.width > current.height
          ? current.width
          : current.height;
      final needsResize = longestSide > args.maxDimension;

      if (!needsResize && !needsSizeReduction) {
        return null;
      }

      if (needsResize) {
        final int targetWidth;
        final int targetHeight;
        if (current.width >= current.height) {
          targetWidth = args.maxDimension;
          targetHeight = ((current.height * args.maxDimension) / current.width)
              .round()
              .clamp(1, args.maxDimension);
        } else {
          targetHeight = args.maxDimension;
          targetWidth = ((current.width * args.maxDimension) / current.height)
              .round()
              .clamp(1, args.maxDimension);
        }
        current = img.copyResize(
          current,
          width: targetWidth,
          height: targetHeight,
          interpolation: img.Interpolation.average,
        );
      }

      final hasAlpha = _hasEffectiveTransparency(current);
      if (!hasAlpha) {
        final jpgBytes = Uint8List.fromList(
          img.encodeJpg(current, quality: args.jpegQuality.clamp(40, 100)),
        );
        if (jpgBytes.length < args.bytes.length) {
          return CompressedReferencePayload(
            bytes: jpgBytes,
            mimeType: 'image/jpeg',
            wasModified: true,
          );
        }
        if (needsResize) {
          // Avoid bloating flat/synthetic PNGs into huge JPEGs when resizing.
          final pngBytes = Uint8List.fromList(img.encodePng(current, level: 6));
          if (pngBytes.length <= jpgBytes.length) {
            return CompressedReferencePayload(
              bytes: pngBytes,
              mimeType: 'image/png',
              wasModified: true,
            );
          }
          return CompressedReferencePayload(
            bytes: jpgBytes,
            mimeType: 'image/jpeg',
            wasModified: true,
          );
        }
      } else if (needsResize) {
        final pngBytes = Uint8List.fromList(img.encodePng(current, level: 6));
        return CompressedReferencePayload(
          bytes: pngBytes,
          mimeType: 'image/png',
          wasModified: true,
        );
      }

      return null;
    } catch (e) {
      debugPrint('ReferenceImageCompressor: failed (${e.runtimeType})');
      return null;
    }
  }
}

class _CompressArgs {
  const _CompressArgs({
    required this.bytes,
    required this.maxDimension,
    required this.jpegQuality,
  });

  final Uint8List bytes;
  final int maxDimension;
  final int jpegQuality;
}

class _IsolateRequest {
  const _IsolateRequest({
    required this.sendPort,
    required this.args,
  });

  final SendPort sendPort;
  final _CompressArgs args;
}
