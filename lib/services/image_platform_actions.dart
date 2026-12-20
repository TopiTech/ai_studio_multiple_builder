import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/generation_models.dart';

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
typedef SaveFileLauncher = Future<Uri?> Function({
  required String fileName,
  required Uint8List bytes,
  required String mimeType,
  String? dialogTitle,
  String? initialDirectory,
});

class ImagePlatformActions {
  ImagePlatformActions({
    ImagePlatformActionKind? actionKindOverride,
    ClipboardImageWriter? clipboardImageWriter,
    ClipboardImageReader? clipboardImageReader,
    ClipboardFilesReader? clipboardFilesReader,
    ShareFileLauncher? shareFileLauncher,
    SaveFileLauncher? saveFileLauncher,
    Future<Directory?> Function()? downloadsDirectoryProvider,
  }) : this._(
         actionKindOverride,
         clipboardImageWriter,
         clipboardImageReader,
         clipboardFilesReader,
         shareFileLauncher,
         saveFileLauncher,
         downloadsDirectoryProvider,
       );

  ImagePlatformActions._(
    this._actionKindOverride,
    this._clipboardImageWriter,
    this._clipboardImageReader,
    this._clipboardFilesReader,
    this._shareFileLauncher,
    this._saveFileLauncher,
    this._downloadsDirectoryProvider,
  );

  final ImagePlatformActionKind? _actionKindOverride;
  final ClipboardImageWriter? _clipboardImageWriter;
  final ClipboardImageReader? _clipboardImageReader;
  final ClipboardFilesReader? _clipboardFilesReader;
  final ShareFileLauncher? _shareFileLauncher;
  final SaveFileLauncher? _saveFileLauncher;
  final Future<Directory?> Function()? _downloadsDirectoryProvider;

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

  static const int maxImageFileBytes = 50 * 1024 * 1024;

  Future<Uint8List> _readValidatedImageBytes(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw FileSystemException('画像ファイルが見つかりません', filePath);
    }
    final fileSize = await file.length();
    if (fileSize <= 0) {
      throw StateError('画像ファイルが空です');
    }
    if (fileSize > maxImageFileBytes) {
      throw StateError('画像サイズが上限 (50MB) を超えています');
    }
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) {
      throw StateError('画像ファイルが空です');
    }
    if (bytes.length > maxImageFileBytes) {
      throw StateError('画像サイズが上限 (50MB) を超えています');
    }
    return bytes;
  }

  Future<void> copyImageFileToClipboard(String filePath) async {
    final bytes = await _readValidatedImageBytes(filePath);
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
    if (await file.length() <= 0) {
      throw StateError('画像ファイルが空です');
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

  Future<String?> _resolveDefaultDownloadsDirectory() async {
    final provider = _downloadsDirectoryProvider;
    if (provider != null) {
      try {
        return (await provider())?.path;
      } catch (_) {
        return null;
      }
    }
    if (!kIsWeb &&
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      try {
        final dir = await getDownloadsDirectory();
        if (dir != null && await dir.exists()) {
          return dir.path;
        }
      } catch (_) {}
    }
    return null;
  }

  static final RegExp _invalidFileNameChars = RegExp(
    r'[\x00-\x1F\x7F-\x9F\u202A-\u202E\u2066-\u2069<>:"/\\|?*]',
  );
  static final RegExp _trailingDotsOrSpaces = RegExp(r'[. ]+$');
  static final RegExp _safeExtensionPattern = RegExp(r'^\.[A-Za-z0-9]{1,8}$');
  static final RegExp _windowsReservedDeviceName = RegExp(
    r'^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9\u00B9\u00B2\u00B3]|LPT[0-9\u00B9\u00B2\u00B3])$',
  );

  static String sanitizeFileName(
    String rawName, {
    String fallback = 'image.png',
  }) {
    final lastSegment = rawName.split(RegExp(r'[/\\]')).last.trim();
    var sanitized = lastSegment
        .replaceAll(_invalidFileNameChars, '_')
        .replaceFirst(_trailingDotsOrSpaces, '')
        .trim();
    if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
      return fallback;
    }
    if (sanitized.length > 200) {
      sanitized = _truncateFileName(sanitized, 200);
    }
    if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
      return fallback;
    }
    final stem = sanitized.split('.').first.trim().toUpperCase();
    if (_windowsReservedDeviceName.hasMatch(stem)) {
      sanitized = '_$sanitized';
      if (sanitized.length > 200) {
        sanitized = _truncateFileName(sanitized, 200);
      }
      if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
        return fallback;
      }
    }
    return sanitized;
  }

  static String _truncateFileName(String value, int maxLength) {
    if (value.length <= maxLength) return value;
    var extension = '';
    final dotIndex = value.lastIndexOf('.');
    if (dotIndex > 0) {
      final candidate = value.substring(dotIndex);
      if (_safeExtensionPattern.hasMatch(candidate)) {
        extension = candidate;
      }
    }
    var maxBaseLength = maxLength - extension.length;
    if (maxBaseLength < 1) {
      extension = '';
      maxBaseLength = maxLength;
    }
    var base = value.substring(0, maxBaseLength);
    if (base.isNotEmpty) {
      final lastUnit = base.codeUnitAt(base.length - 1);
      if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF) {
        base = base.substring(0, base.length - 1);
      }
    }
    base = base.replaceFirst(_trailingDotsOrSpaces, '');
    if (base.isEmpty) {
      var raw = value.substring(0, maxLength);
      if (raw.isNotEmpty) {
        final lastUnit = raw.codeUnitAt(raw.length - 1);
        if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF) {
          raw = raw.substring(0, raw.length - 1);
        }
      }
      return raw.replaceFirst(_trailingDotsOrSpaces, '');
    }
    return '$base$extension';
  }

  /// Saves an image file via the platform save dialog (native Save As on desktop
  /// or Storage Access Framework on Android), returning `null` if canceled.
  Future<Uri?> saveImageFile(
    String filePath, {
    required String fileName,
    required String mimeType,
    String? dialogTitle,
  }) async {
    final bytes = await _readValidatedImageBytes(filePath);
    final safeFileName = sanitizeFileName(fileName);
    final safeMimeType = ImageMediaUtils.sanitizeMimeType(mimeType);
    final initialDirectory = await _resolveDefaultDownloadsDirectory();
    final launcher = _saveFileLauncher;
    if (launcher != null) {
      return launcher(
        fileName: safeFileName,
        bytes: bytes,
        mimeType: safeMimeType,
        dialogTitle: dialogTitle,
        initialDirectory: initialDirectory,
      );
    }
    return FilePicker.saveFile(
      fileName: safeFileName,
      bytes: bytes,
      mimeType: safeMimeType,
      dialogTitle: dialogTitle ?? '画像を保存',
      initialDirectory: initialDirectory,
      windowsOptions: const WindowsOptions(lockParentWindow: true),
    );
  }
}
