import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// An [ImageProvider] that reads file bytes and closes the OS file handle
/// immediately via [File.readAsBytesSync] instead of memory-mapping the path
/// (`ui.ImmutableBuffer.fromFilePath`), offloading large reads to a worker
/// [Isolate] so high-resolution images do not block the UI isolate while still
/// preventing Windows file locks and async open-handle races.
@immutable
class SafeFileImage extends ImageProvider<SafeFileImage> {
  const SafeFileImage(this.file, {this.scale = 1.0, this.cacheSalt});

  static const int offThreadReadThresholdBytes = 256 * 1024;

  final File file;
  final double scale;
  final int? cacheSalt;

  /// Returns a memory-bounded thumbnail provider preserving aspect ratio.
  static ImageProvider<Object> thumbnail(
    File file, {
    int cacheWidth = 512,
    int? cacheSalt,
  }) {
    return ResizeImage.resizeIfNeeded(
      cacheWidth,
      null,
      SafeFileImage(file, cacheSalt: cacheSalt),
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
      final length = file.lengthSync();
      if (length == 0) {
        throw StateError('$file is empty and cannot be loaded as an image.');
      }
      final Uint8List bytes;
      if (length >= offThreadReadThresholdBytes) {
        final filePath = file.path;
        bytes = await Isolate.run(() => File(filePath).readAsBytesSync());
      } else {
        bytes = file.readAsBytesSync();
      }
      if (bytes.isEmpty) {
        throw StateError('$file is empty and cannot be loaded as an image.');
      }
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      try {
        return await decode(buffer);
      } catch (_) {
        buffer.dispose();
        rethrow;
      }
    } catch (_) {
      PaintingBinding.instance.imageCache.evict(key);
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
