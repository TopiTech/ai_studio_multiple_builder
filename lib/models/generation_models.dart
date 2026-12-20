import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'app_settings.dart';

class ImageMediaUtils {
  static final RegExp _singleWhitespacePattern = RegExp(r'\s');
  static final RegExp _allWhitespacePattern = RegExp(r'\s+');
  static final RegExp _trailingDotsOrSpaces = RegExp(r'[. ]+$');

  static const Set<String> allowedRasterMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/webp',
    'image/gif',
    'image/bmp',
    'image/heic',
    'image/heif',
    'image/avif',
    'image/tiff',
  };

  static const Set<String> _heicBrands = {
    'heic',
    'heix',
    'hevc',
    'hevx',
    'heim',
    'heis',
    'hevm',
    'hevs',
  };

  static const Set<String> _heifContainerBrands = {'mif1', 'msf1'};
  static const Set<String> _avifBrands = {'avif', 'avis'};
  static const Set<int> _validBmpDibHeaderSizes = {12, 40, 52, 56, 108, 124};

  static String? _normalizeAllowedRasterMimeOrNull(String? raw) {
    if (raw == null) return null;
    final normalized = raw.trim().toLowerCase();
    if (!normalized.startsWith('image/')) return null;
    final subtype = normalized.substring(6).split(';').first.trim();
    if (subtype.isEmpty || subtype.contains('svg')) return null;
    final canonical = switch (subtype) {
      'jpg' || 'jpeg' || 'jpe' || 'jfif' || 'pjpeg' => 'image/jpeg',
      'tif' || 'tiff' => 'image/tiff',
      'x-png' || 'png' => 'image/png',
      'x-ms-bmp' || 'bmp' => 'image/bmp',
      _ => 'image/$subtype',
    };
    return allowedRasterMimeTypes.contains(canonical) ? canonical : null;
  }

  static bool _isAsciiFourCC(Uint8List bytes, int offset, String code) {
    if (offset + 4 > bytes.length) return false;
    return bytes[offset] == code.codeUnitAt(0) &&
        bytes[offset + 1] == code.codeUnitAt(1) &&
        bytes[offset + 2] == code.codeUnitAt(2) &&
        bytes[offset + 3] == code.codeUnitAt(3);
  }

  static String _readAsciiFourCC(Uint8List bytes, int offset) {
    return String.fromCharCodes(bytes.sublist(offset, offset + 4)).toLowerCase();
  }

  /// Detects a supported raster image MIME type strictly from binary magic bytes.
  /// Returns `null` for SVG, XML, HTML, arbitrary data, or unsupported formats.
  static String? detectImageMimeFromBytes(Uint8List bytes) {
    if (bytes.length < 3) return null;

    // PNG: 89 50 4E 47 0D 0A 1A 0A
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return 'image/png';
    }

    // JPEG: FF D8 FF
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
      return 'image/jpeg';
    }

    // GIF: GIF87a or GIF89a
    if (bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38 &&
        (bytes[4] == 0x37 || bytes[4] == 0x39) &&
        bytes[5] == 0x61) {
      return 'image/gif';
    }

    // WebP: RIFF....WEBP
    if (bytes.length >= 12 &&
        _isAsciiFourCC(bytes, 0, 'RIFF') &&
        _isAsciiFourCC(bytes, 8, 'WEBP')) {
      return 'image/webp';
    }

    // TIFF: II*\0 (little-endian) or MM\0* (big-endian)
    if (bytes.length >= 4 &&
        ((bytes[0] == 0x49 &&
                bytes[1] == 0x49 &&
                bytes[2] == 0x2A &&
                bytes[3] == 0x00) ||
            (bytes[0] == 0x4D &&
                bytes[1] == 0x4D &&
                bytes[2] == 0x00 &&
                bytes[3] == 0x2A))) {
      return 'image/tiff';
    }

    // BMP: 'BM' + 4 reserved zero bytes + valid DIB header size.
    if (bytes.length >= 18 &&
        bytes[0] == 0x42 &&
        bytes[1] == 0x4D &&
        bytes[6] == 0x00 &&
        bytes[7] == 0x00 &&
        bytes[8] == 0x00 &&
        bytes[9] == 0x00) {
      final dibSize = bytes[14] |
          (bytes[15] << 8) |
          (bytes[16] << 16) |
          (bytes[17] << 24);
      if (_validBmpDibHeaderSizes.contains(dibSize)) {
        return 'image/bmp';
      }
      return null;
    }

    // ISO BMFF (HEIC / HEIF / AVIF): ....ftyp<major_brand>...
    if (bytes.length >= 12 && _isAsciiFourCC(bytes, 4, 'ftyp')) {
      final boxSize = (bytes[0] << 24) |
          (bytes[1] << 16) |
          (bytes[2] << 8) |
          bytes[3];
      final majorBrand = _readAsciiFourCC(bytes, 8);
      if (_heicBrands.contains(majorBrand)) return 'image/heic';
      if (_avifBrands.contains(majorBrand)) return 'image/avif';
      if (_heifContainerBrands.contains(majorBrand)) {
        if (boxSize > 0 && boxSize < 16) {
          return 'image/heif';
        }
        final limit = boxSize >= 16 && boxSize < bytes.length
            ? (boxSize < 64 ? boxSize : 64)
            : (bytes.length < 64 ? bytes.length : 64);
        for (var offset = 16; offset + 4 <= limit; offset += 4) {
          final compat = _readAsciiFourCC(bytes, offset);
          if (_heicBrands.contains(compat)) return 'image/heic';
          if (_avifBrands.contains(compat)) return 'image/avif';
        }
        return 'image/heif';
      }
      return null;
    }

    return null;
  }

  /// Returns `true` when [bytes] match a supported raster signature compatible
  /// with [declaredMime]. `image/heic` and `image/heif` are treated as compatible.
  static bool isMatchingRasterMime(String declaredMime, Uint8List bytes) {
    final normalized = _normalizeAllowedRasterMimeOrNull(declaredMime);
    if (normalized == null) return false;
    final detected = detectImageMimeFromBytes(bytes);
    if (detected == null) return false;
    if (normalized == detected) return true;
    return (normalized == 'image/heic' && detected == 'image/heif') ||
        (normalized == 'image/heif' && detected == 'image/heic');
  }

  /// Returns `true` when [bytes] have a valid supported raster magic-byte header
  /// (and match [declaredMime] when provided and non-blank).
  static bool hasValidImageMagicBytes(Uint8List bytes, {String? declaredMime}) {
    if (declaredMime != null && declaredMime.trim().isNotEmpty) {
      return isMatchingRasterMime(declaredMime, bytes);
    }
    return detectImageMimeFromBytes(bytes) != null;
  }

  /// Strips an optional case-insensitive `data:` URI prefix while validating that
  /// any declared media type (in the URI header or [declaredMime]) is an allowed
  /// raster image type (rejecting SVG, HTML, non-image data URIs, etc.).
  static ({String base64Data, String? mimeType})? tryStripDataUriAndValidate(
    String raw, {
    String? declaredMime,
  }) {
    String? normalizedDeclared;
    if (declaredMime != null && declaredMime.trim().isNotEmpty) {
      normalizedDeclared = _normalizeAllowedRasterMimeOrNull(declaredMime);
      if (normalizedDeclared == null) return null;
    }

    var trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    String? headerMime;
    final isDataUri =
        trimmed.length >= 5 && trimmed.substring(0, 5).toLowerCase() == 'data:';
    if (isDataUri) {
      final commaIdx = trimmed.indexOf(',');
      if (commaIdx == -1) return null;
      final header = trimmed.substring(5, commaIdx).trim();
      final parts = header.split(';');
      final mediaType = parts.first.trim();
      final hasBase64Token = parts
          .skip(1)
          .any((part) => part.trim().toLowerCase() == 'base64');
      if (!hasBase64Token) return null;
      headerMime = _normalizeAllowedRasterMimeOrNull(mediaType);
      if (headerMime == null) return null;
      if (normalizedDeclared != null && headerMime != normalizedDeclared) {
        final compatibleHeif =
            (headerMime == 'image/heic' && normalizedDeclared == 'image/heif') ||
            (headerMime == 'image/heif' && normalizedDeclared == 'image/heic');
        if (!compatibleHeif) return null;
      }
      trimmed = trimmed.substring(commaIdx + 1).trim();
    }

    if (_singleWhitespacePattern.hasMatch(trimmed)) {
      trimmed = trimmed.replaceAll(_allWhitespacePattern, '');
    }
    if (trimmed.isEmpty) return null;
    return (base64Data: trimmed, mimeType: headerMime ?? normalizedDeclared);
  }

  /// Strips an optional `data:` URI prefix (case-insensitive) and removes embedded
  /// whitespace without recompiling regular expressions on large Base64 payloads.
  /// Returns an empty string when a `data:` URI declares a non-raster or SVG type.
  static String normalizeBase64Data(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length >= 5 && trimmed.substring(0, 5).toLowerCase() == 'data:') {
      final validated = tryStripDataUriAndValidate(trimmed);
      return validated?.base64Data ?? '';
    }
    var cleaned = trimmed;
    if (_singleWhitespacePattern.hasMatch(cleaned)) {
      cleaned = cleaned.replaceAll(_allWhitespacePattern, '');
    }
    return cleaned;
  }

  static String sanitizeMimeType(String? raw) {
    return _normalizeAllowedRasterMimeOrNull(raw) ?? 'image/png';
  }

  static String extensionForMime(String mimeType) {
    final normalized = sanitizeMimeType(mimeType);
    return switch (normalized) {
      'image/jpeg' => '.jpg',
      'image/webp' => '.webp',
      'image/gif' => '.gif',
      'image/bmp' => '.bmp',
      'image/heic' => '.heic',
      'image/heif' => '.heif',
      'image/avif' => '.avif',
      'image/tiff' => '.tiff',
      _ => '.png',
    };
  }

  static const Set<String> supportedImageExtensions = {
    '.png',
    '.jpg',
    '.jpeg',
    '.jpe',
    '.jfif',
    '.webp',
    '.gif',
    '.bmp',
    '.heic',
    '.heif',
    '.avif',
    '.tif',
    '.tiff',
  };

  static String _normalizedExtension(String filePath) {
    final cleaned = filePath.trimRight().replaceFirst(_trailingDotsOrSpaces, '');
    return p.extension(cleaned).toLowerCase();
  }

  static bool isSupportedImagePath(String filePath) {
    final ext = _normalizedExtension(filePath);
    return supportedImageExtensions.contains(ext);
  }

  static String inferMimeTypeFromPath(String filePath) {
    final ext = _normalizedExtension(filePath);
    return switch (ext) {
      '.jpg' || '.jpeg' || '.jpe' || '.jfif' => 'image/jpeg',
      '.webp' => 'image/webp',
      '.gif' => 'image/gif',
      '.bmp' => 'image/bmp',
      '.heic' => 'image/heic',
      '.heif' => 'image/heif',
      '.avif' => 'image/avif',
      '.tif' || '.tiff' => 'image/tiff',
      _ => 'image/png',
    };
  }
}

enum ReviewStatus {
  unreviewed('保留'),
  picked('採用'),
  rejected('却下');

  const ReviewStatus(this.label);
  final String label;

  static ReviewStatus fromName(String? value) {
    return ReviewStatus.values.firstWhere(
      (e) => e.name == value,
      orElse: () => ReviewStatus.unreviewed,
    );
  }
}

class ReferenceImageItem {
  const ReferenceImageItem({
    required this.filePath,
    required this.fileName,
    required this.mimeType,
  });

  final String filePath;
  final String fileName;
  final String mimeType;

  /// Returns the normalized raw [mimeType] or falls back to extension-based
  /// inference from [filePath] / [fileName] when [mimeType] is blank or does
  /// not start with `image/`.
  String get resolvedMimeType {
    final raw = mimeType.trim().toLowerCase();
    if (raw.isNotEmpty && raw.startsWith('image/')) {
      return raw;
    }
    return ImageMediaUtils.inferMimeTypeFromPath(
      ImageMediaUtils._normalizedExtension(filePath).isNotEmpty
          ? filePath
          : fileName,
    );
  }

  /// Returns a sanitized image MIME type with extension fallback when
  /// [mimeType] is blank.
  String get effectiveMimeType =>
      ImageMediaUtils.sanitizeMimeType(resolvedMimeType);

  /// Reads only metadata so callers can reject oversized files before
  /// allocating their entire contents in memory.
  Future<int> length() => File(filePath).length();

  Future<Uint8List> readBytes() => File(filePath).readAsBytes();

  Future<String> readBase64() async {
    final bytes = await readBytes();
    return base64Encode(bytes);
  }

  static String inferMimeType(String filePath) =>
      ImageMediaUtils.inferMimeTypeFromPath(filePath);

  /// Validates existence, non-empty size, and per-file/total size limits for
  /// [items] using file metadata only, before reading bytes into memory.
  static Future<void> validateMetadataList(
    List<ReferenceImageItem> items, {
    required int maxSingleBytes,
    required int maxTotalBytes,
    required String singleLimitLabel,
    required String totalLimitLabel,
    bool Function()? isCancelled,
  }) async {
    var estimatedTotalBytes = 0;
    for (final ref in items) {
      if (isCancelled?.call() ?? false) return;
      final lowerMime = ref.mimeType.trim().toLowerCase();
      final lowerPathExt = ImageMediaUtils._normalizedExtension(ref.filePath);
      final lowerNameExt = ImageMediaUtils._normalizedExtension(ref.fileName);
      if (lowerMime.contains('svg') ||
          lowerPathExt == '.svg' ||
          lowerPathExt == '.svgz' ||
          lowerNameExt == '.svg' ||
          lowerNameExt == '.svgz') {
        throw FormatException(
          'SVG は参照画像として使用できません: ${ref.fileName}',
        );
      }
      final int declaredLength;
      try {
        declaredLength = await ref.length();
      } on PathNotFoundException {
        throw FormatException('参照画像ファイルが見つかりません: ${ref.fileName}');
      } on FileSystemException catch (e) {
        throw FormatException(
          '参照画像ファイルを読み込めません: ${ref.fileName} (${e.message})',
        );
      }
      if (isCancelled?.call() ?? false) return;
      if (declaredLength <= 0) {
        throw FormatException('参照画像「${ref.fileName}」が空です。');
      }
      if (declaredLength > maxSingleBytes) {
        throw FormatException(
          '参照画像「${ref.fileName}」が$singleLimitLabelを超えています。',
        );
      }
      estimatedTotalBytes += declaredLength;
      if (estimatedTotalBytes > maxTotalBytes) {
        throw FormatException('参照画像の合計サイズが$totalLimitLabelを超えています。');
      }
    }
  }

  /// Validates and reads all [items] against per-file and total byte limits,
  /// checking metadata length before allocating file contents in memory.
  static Future<List<({ReferenceImageItem item, Uint8List bytes, String mimeType})>>
      readValidatedList(
    List<ReferenceImageItem> items, {
    required int maxSingleBytes,
    required int maxTotalBytes,
    required String singleLimitLabel,
    required String totalLimitLabel,
    bool Function()? isCancelled,
  }) async {
    await validateMetadataList(
      items,
      maxSingleBytes: maxSingleBytes,
      maxTotalBytes: maxTotalBytes,
      singleLimitLabel: singleLimitLabel,
      totalLimitLabel: totalLimitLabel,
      isCancelled: isCancelled,
    );
    if (isCancelled?.call() ?? false) return const [];
    final result =
        <({ReferenceImageItem item, Uint8List bytes, String mimeType})>[];
    var totalBytes = 0;
    for (final ref in items) {
      if (isCancelled?.call() ?? false) return const [];
      final Uint8List bytes;
      try {
        bytes = await ref.readBytes();
      } on PathNotFoundException {
        throw FormatException('参照画像ファイルが見つかりません: ${ref.fileName}');
      } on FileSystemException catch (e) {
        throw FormatException(
          '参照画像ファイルを読み込めません: ${ref.fileName} (${e.message})',
        );
      }
      if (isCancelled?.call() ?? false) return const [];
      if (bytes.isEmpty) {
        throw FormatException('参照画像「${ref.fileName}」が空です。');
      }
      if (bytes.length > maxSingleBytes) {
        throw FormatException(
          '参照画像「${ref.fileName}」が$singleLimitLabelを超えています。',
        );
      }
      final detectedMime = ImageMediaUtils.detectImageMimeFromBytes(bytes);
      if (detectedMime == null) {
        throw FormatException(
          '参照画像「${ref.fileName}」のファイル形式が不正か、非対応の画像形式です。',
        );
      }
      final effectiveMime = ref.effectiveMimeType;
      if (!ImageMediaUtils.isMatchingRasterMime(effectiveMime, bytes)) {
        throw FormatException(
          '参照画像「${ref.fileName}」の内容（$detectedMime）が'
          '申告された形式（$effectiveMime）と一致しません。',
        );
      }
      totalBytes += bytes.length;
      if (totalBytes > maxTotalBytes) {
        throw FormatException('参照画像の合計サイズが$totalLimitLabelを超えています。');
      }
      result.add((
        item: ref,
        bytes: bytes,
        mimeType: effectiveMime,
      ));
    }
    return result;
  }
}

class GeneratedImageRecord {
  const GeneratedImageRecord({
    required this.id,
    required this.sessionId,
    required this.paneIndex,
    required this.filePath,
    required this.mimeType,
    required this.status,
    required this.isFavorite,
    required this.note,
    required this.sourceMode,
    required this.modelId,
    required this.createdAt,
    this.durationMs,
    this.captionText,
  });

  final String id;
  final String sessionId;
  final int paneIndex;
  final String filePath;
  final String mimeType;
  final ReviewStatus status;
  final bool isFavorite;
  final String note;
  final WorkspaceMode sourceMode;
  final String modelId;
  final DateTime createdAt;
  final int? durationMs;
  final String? captionText;

  GeneratedImageRecord copyWith({
    ReviewStatus? status,
    bool? isFavorite,
    String? note,
  }) {
    return GeneratedImageRecord(
      id: id,
      sessionId: sessionId,
      paneIndex: paneIndex,
      filePath: filePath,
      mimeType: mimeType,
      status: status ?? this.status,
      isFavorite: isFavorite ?? this.isFavorite,
      note: note ?? this.note,
      sourceMode: sourceMode,
      modelId: modelId,
      createdAt: createdAt,
      durationMs: durationMs,
      captionText: captionText,
    );
  }

  Map<String, dynamic> toDbMap() => {
    'id': id,
    'session_id': sessionId,
    'pane_index': paneIndex,
    'file_path': filePath,
    'mime_type': mimeType,
    'status': status.name,
    'is_favorite': isFavorite ? 1 : 0,
    'note': note,
    'source_mode': sourceMode.name,
    'model_id': modelId,
    'created_at': createdAt.millisecondsSinceEpoch,
    'duration_ms': durationMs,
    'caption_text': captionText,
  };

  factory GeneratedImageRecord.fromDbMap(Map<String, dynamic> map) {
    final rawPaneIndex = ModelParseUtils.tryFiniteInt(map['pane_index']) ?? 0;
    final paneIndex = rawPaneIndex < 0 ? 0 : rawPaneIndex;
    final favValue = ModelParseUtils.tryFiniteInt(map['is_favorite']) ?? 0;
    final rawDuration = ModelParseUtils.tryFiniteInt(map['duration_ms']);
    final durationMs =
        (rawDuration != null && rawDuration >= 0) ? rawDuration : null;
    final sourceModeName = ModelParseUtils.tryString(map['source_mode']);

    return GeneratedImageRecord(
      id: ModelParseUtils.tryString(map['id']) ?? '',
      sessionId: ModelParseUtils.tryString(map['session_id']) ?? '',
      paneIndex: paneIndex,
      filePath: ModelParseUtils.tryString(map['file_path']) ?? '',
      mimeType: ImageMediaUtils.sanitizeMimeType(
        ModelParseUtils.tryString(map['mime_type']),
      ),
      status: ReviewStatus.fromName(ModelParseUtils.tryString(map['status'])),
      isFavorite: favValue == 1,
      note: ModelParseUtils.tryString(map['note']) ?? '',
      sourceMode: WorkspaceMode.values.firstWhere(
        (e) => e.name == sourceModeName,
        orElse: () => WorkspaceMode.webview,
      ),
      modelId: ModelParseUtils.tryString(map['model_id']) ?? '',
      createdAt: ModelParseUtils.dateTimeFromEpochMs(map['created_at']),
      durationMs: durationMs,
      captionText: ModelParseUtils.tryString(map['caption_text']),
    );
  }

  Map<String, dynamic> toExportJson() => {
    'id': id,
    'sessionId': sessionId,
    'paneIndex': paneIndex,
    'fileName': p.basename(filePath),
    'mimeType': mimeType,
    'status': status.name,
    'isFavorite': isFavorite,
    'note': note,
    'sourceMode': sourceMode.name,
    'modelId': modelId,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'durationMs': durationMs,
    'captionText': captionText,
  };
}

class GenerationSession {
  const GenerationSession({
    required this.id,
    required this.prompt,
    required this.referenceImagePaths,
    required this.sourceMode,
    required this.modelId,
    required this.aspectRatio,
    required this.createdAt,
    this.images = const [],
  });

  final String id;
  final String prompt;
  final List<String> referenceImagePaths;
  final WorkspaceMode sourceMode;
  final String modelId;
  final String aspectRatio;
  final DateTime createdAt;
  final List<GeneratedImageRecord> images;

  int get pickedCount =>
      images.where((img) => img.status == ReviewStatus.picked).length;

  int get favoriteCount => images.where((img) => img.isFavorite).length;

  /// Returns the chronologically newest image in [images], breaking ties in
  /// favor of later entries in [images], or `null` when [images] is empty.
  GeneratedImageRecord? get latestImageByCreatedAt {
    if (images.isEmpty) return null;
    var latest = images.first;
    for (var i = 1; i < images.length; i++) {
      final candidate = images[i];
      if (!candidate.createdAt.isBefore(latest.createdAt)) {
        latest = candidate;
      }
    }
    return latest;
  }

  GenerationSession copyWith({List<GeneratedImageRecord>? images}) {
    return GenerationSession(
      id: id,
      prompt: prompt,
      referenceImagePaths: referenceImagePaths,
      sourceMode: sourceMode,
      modelId: modelId,
      aspectRatio: aspectRatio,
      createdAt: createdAt,
      images: List<GeneratedImageRecord>.unmodifiable(images ?? this.images),
    );
  }

  Map<String, dynamic> toDbMap() => {
    'id': id,
    'prompt': prompt,
    'reference_image_paths': jsonEncode(referenceImagePaths),
    'source_mode': sourceMode.name,
    'model_id': modelId,
    'aspect_ratio': aspectRatio,
    'created_at': createdAt.millisecondsSinceEpoch,
  };

  factory GenerationSession.fromDbMap(
    Map<String, dynamic> map, {
    List<GeneratedImageRecord> images = const [],
  }) {
    List<String> refs = const [];
    final rawRefs = ModelParseUtils.tryString(map['reference_image_paths']);
    if (rawRefs != null && rawRefs.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawRefs);
        if (decoded is List) {
          refs = List<String>.unmodifiable(
            decoded
                .whereType<String>()
                .where((e) => e.trim().isNotEmpty),
          );
        }
      } catch (e) {
        debugPrint(
          'GenerationSession: failed to decode reference_image_paths '
          '(${e.runtimeType})',
        );
      }
    }
    final sourceModeName = ModelParseUtils.tryString(map['source_mode']);

    return GenerationSession(
      id: ModelParseUtils.tryString(map['id']) ?? '',
      prompt: ModelParseUtils.tryString(map['prompt']) ?? '',
      referenceImagePaths: refs,
      sourceMode: WorkspaceMode.values.firstWhere(
        (e) => e.name == sourceModeName,
        orElse: () => WorkspaceMode.webview,
      ),
      modelId: ModelParseUtils.tryString(map['model_id']) ?? '',
      aspectRatio: AppSettings.normalizeAspectRatio(
        ModelParseUtils.tryString(map['aspect_ratio']),
      ),
      createdAt: ModelParseUtils.dateTimeFromEpochMs(map['created_at']),
      images: List<GeneratedImageRecord>.unmodifiable(images),
    );
  }
}
