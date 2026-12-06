import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// An [ImageProvider] that reads file bytes directly via [File.readAsBytes]
/// instead of memory-mapping the file path, avoiding Windows file locks
/// from `ui.ImmutableBuffer.fromFilePath` that block file deletion.
@immutable
class SafeFileImage extends ImageProvider<SafeFileImage> {
  const SafeFileImage(this.file, {this.scale = 1.0});

  final File file;
  final double scale;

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
    final bytes = file.readAsBytesSync();
    if (bytes.isEmpty) {
      PaintingBinding.instance.imageCache.evict(key);
      throw StateError('$file is empty and cannot be loaded as an image.');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      return await decode(buffer);
    } catch (_) {
      buffer.dispose();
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
        other.scale == scale;
  }

  @override
  int get hashCode => Object.hash(file.path, scale);

  @override
  String toString() =>
      '${objectRuntimeType(this, 'SafeFileImage')}("${file.path}", scale: ${scale.toStringAsFixed(1)})';
}
