import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

const Object _outerResizeKeyZoneToken = Object();

/// An [ImageProvider] that reads file bytes and closes the OS file handle
/// immediately instead of memory-mapping the path (`ui.ImmutableBuffer.fromFilePath`),
/// using synchronous single-shot reads for small files (<256KB) and offloading
/// large reads to a worker [Isolate] with [TransferableTypedData] so
/// high-resolution images do not block the UI isolate while preventing Windows
/// file locks and open-handle races.
@immutable
class SafeFileImage extends ImageProvider<SafeFileImage> {
  const SafeFileImage(this.file, {this.scale = 1.0, this.cacheSalt})
    : assert(
        scale > 0 && scale < double.infinity,
        'scale must be finite and positive',
      );

  static const int offThreadReadThresholdBytes = 256 * 1024;

  final File file;
  final double scale;
  final int? cacheSalt;

  /// Returns a memory-bounded thumbnail provider preserving aspect ratio.
  static ImageProvider<Object> thumbnail(
    File file, {
    int cacheWidth = 512,
    int? cacheHeight,
    ResizeImagePolicy policy = ResizeImagePolicy.fit,
    int? cacheSalt,
  }) {
    if (cacheWidth <= 0) {
      throw ArgumentError.value(
        cacheWidth,
        'cacheWidth',
        'cacheWidth must be positive.',
      );
    }
    final resolvedHeight = cacheHeight ?? cacheWidth;
    if (resolvedHeight <= 0) {
      throw ArgumentError.value(
        resolvedHeight,
        'cacheHeight',
        'cacheHeight must be positive.',
      );
    }
    return _EvictingResizeImage(
      SafeFileImage(file, cacheSalt: cacheSalt),
      width: cacheWidth,
      height: resolvedHeight,
      policy: policy,
    );
  }

  @override
  Future<SafeFileImage> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<SafeFileImage>(this);
  }

  @override
  @protected
  ImageStreamCompleter loadImage(
    SafeFileImage key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: key.scale,
      debugLabel: key.file.path,
      informationCollector: () => <DiagnosticsNode>[
        ErrorDescription('Path: ${file.path}'),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(
    SafeFileImage key,
    ImageDecoderCallback decode,
  ) async {
    assert(key == this);
    try {
      if (!key.scale.isFinite || key.scale <= 0) {
        throw ArgumentError.value(
          key.scale,
          'scale',
          'scale must be finite and positive.',
        );
      }
      final length = file.lengthSync();
      if (length == 0) {
        throw StateError('$file is empty and cannot be loaded as an image.');
      }
      final Uint8List bytes;
      if (length >= offThreadReadThresholdBytes) {
        final filePath = file.path;
        final transferable = await Isolate.run(() {
          final f = File(filePath);
          final currentLength = f.lengthSync();
          if (currentLength == 0) {
            throw StateError('$f is empty and cannot be loaded as an image.');
          }
          final data = f.readAsBytesSync();
          if (data.isEmpty) {
            throw StateError('$f is empty and cannot be loaded as an image.');
          }
          return TransferableTypedData.fromList(<Uint8List>[data]);
        });
        bytes = transferable.materialize().asUint8List();
      } else {
        bytes = file.readAsBytesSync();
      }
      if (bytes.isEmpty) {
        throw StateError('$file is empty and cannot be loaded as an image.');
      }
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      return await decode(buffer);
    } catch (_) {
      final cache = PaintingBinding.instance.imageCache;
      final Object? outerKey = Zone.current[_outerResizeKeyZoneToken];
      scheduleMicrotask(() {
        cache.evict(key);
        if (outerKey != null) {
          cache.evict(outerKey);
        }
      });
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) {
    if (other.runtimeType != runtimeType) {
      return false;
    }
    return other is SafeFileImage &&
        other.file.path == file.path &&
        other.scale == scale &&
        other.cacheSalt == cacheSalt;
  }

  @override
  int get hashCode => Object.hash(file.path, scale, cacheSalt);

  @override
  String toString() =>
      '${objectRuntimeType(this, 'SafeFileImage')}("${file.path}", scale: ${scale.toStringAsFixed(1)})';
}

/// A [ResizeImage] that shares its cache key via the current [Zone] so
/// [SafeFileImage] load failures evict both the inner and resized cache keys
/// without attaching extra stream listeners that could alter error reporting.
@immutable
class _EvictingResizeImage extends ResizeImage {
  const _EvictingResizeImage(
    super.imageProvider, {
    required int super.width,
    super.height,
    super.policy = ResizeImagePolicy.fit,
  });

  @override
  ImageStreamCompleter loadImage(
    ResizeImageKey key,
    ImageDecoderCallback decode,
  ) {
    return runZoned(
      () => super.loadImage(key, decode),
      zoneValues: <Object, Object>{_outerResizeKeyZoneToken: key},
    );
  }
}
