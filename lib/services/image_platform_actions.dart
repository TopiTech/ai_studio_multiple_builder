import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:share_plus/share_plus.dart';

enum ImagePlatformActionKind {
  copyToClipboard,
  shareSheet,
}

typedef ClipboardImageWriter = Future<void> Function(Uint8List bytes);
typedef ClipboardImageReader = Future<Uint8List?> Function();
typedef ClipboardFilesReader = Future<List<String>> Function();
typedef ShareFileLauncher = Future<void> Function({
  required String filePath,
  required String mimeType,
  String? text,
});

class ImagePlatformActions {
  ImagePlatformActions({
    ImagePlatformActionKind? actionKindOverride,
    ClipboardImageWriter? clipboardImageWriter,
    ClipboardImageReader? clipboardImageReader,
    ClipboardFilesReader? clipboardFilesReader,
    ShareFileLauncher? shareFileLauncher,
  }) : this._(
         actionKindOverride,
         clipboardImageWriter,
         clipboardImageReader,
         clipboardFilesReader,
         shareFileLauncher,
       );

  ImagePlatformActions._(
    this._actionKindOverride,
    this._clipboardImageWriter,
    this._clipboardImageReader,
    this._clipboardFilesReader,
    this._shareFileLauncher,
  );

  final ImagePlatformActionKind? _actionKindOverride;
  final ClipboardImageWriter? _clipboardImageWriter;
  final ClipboardImageReader? _clipboardImageReader;
  final ClipboardFilesReader? _clipboardFilesReader;
  final ShareFileLauncher? _shareFileLauncher;

  ImagePlatformActionKind get primaryActionKind {
    final override = _actionKindOverride;
    if (override != null) return override;
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      return ImagePlatformActionKind.shareSheet;
    }
    return ImagePlatformActionKind.copyToClipboard;
  }

  bool get usesShareSheet =>
      primaryActionKind == ImagePlatformActionKind.shareSheet;

  Future<void> copyImageFileToClipboard(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw FileSystemException('画像ファイルが見つかりません', filePath);
    }
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) {
      throw StateError('画像ファイルが空です');
    }
    final writer = _clipboardImageWriter;
    if (writer != null) {
      await writer(bytes);
      return;
    }
    await Pasteboard.writeImage(bytes);
  }

  Future<void> shareImageFile(
    String filePath, {
    required String mimeType,
    String? text,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw FileSystemException('画像ファイルが見つかりません', filePath);
    }
    final launcher = _shareFileLauncher;
    if (launcher != null) {
      await launcher(filePath: filePath, mimeType: mimeType, text: text);
      return;
    }
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(filePath, mimeType: mimeType)],
        text: (text != null && text.trim().isNotEmpty) ? text.trim() : null,
      ),
    );
  }

  Future<Uint8List?> readClipboardImageBytes() async {
    final reader = _clipboardImageReader;
    if (reader != null) {
      return reader();
    }
    return Pasteboard.image;
  }

  Future<List<String>> readClipboardFilePaths() async {
    final reader = _clipboardFilesReader;
    if (reader != null) {
      return reader();
    }
    return Pasteboard.files();
  }
}
