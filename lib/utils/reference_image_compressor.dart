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
  static const int _maxDecodePixels = 100000000;

  static Future<CompressedReferencePayload> maybeCompress({
    required Uint8List bytes,
    required String mimeType,
    int maxDimension = defaultMaxDimension,
    int jpegQuality = defaultJpegQuality,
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
      mimeType: mimeType,
      maxDimension: maxDimension,
      jpegQuality: jpegQuality,
    );
    final result = await compute(_compressInIsolate, args);
    if (result != null) {
      return result;
    }
    return CompressedReferencePayload(
      bytes: bytes,
      mimeType: mimeType,
      wasModified: false,
    );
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
      if (info == null ||
          info.width <= 0 ||
          info.height <= 0 ||
          info.width > _maxDecodePixels ||
          info.height > _maxDecodePixels ||
          info.width > _maxDecodePixels ~/ info.height) {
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
      final needsSizeReduction = args.bytes.length > _recompressThresholdBytes;

      if (!needsResize && !needsSizeReduction) {
        return null;
      }

      if (needsResize) {
        if (current.width >= current.height) {
          current = img.copyResize(
            current,
            width: args.maxDimension,
            interpolation: img.Interpolation.average,
          );
        } else {
          current = img.copyResize(
            current,
            height: args.maxDimension,
            interpolation: img.Interpolation.average,
          );
        }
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
    } catch (_) {
      return null;
    }
  }
}

class _CompressArgs {
  const _CompressArgs({
    required this.bytes,
    required this.mimeType,
    required this.maxDimension,
    required this.jpegQuality,
  });

  final Uint8List bytes;
  final String mimeType;
  final int maxDimension;
  final int jpegQuality;
}
