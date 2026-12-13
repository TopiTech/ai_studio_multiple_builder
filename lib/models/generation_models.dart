import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'app_settings.dart';

class ImageMediaUtils {
  static final RegExp _subtypePattern = RegExp(r'^[a-z0-9.+_-]+$');
  static final RegExp _singleWhitespacePattern = RegExp(r'\s');
  static final RegExp _allWhitespacePattern = RegExp(r'\s+');

  /// Strips an optional `data:` URI prefix and removes embedded whitespace
  /// without recompiling regular expressions on large Base64 payloads.
  static String normalizeBase64Data(String raw) {
    var trimmed = raw.trim();
    if (trimmed.startsWith('data:')) {
      final commaIdx = trimmed.indexOf(',');
      if (commaIdx != -1) {
        trimmed = trimmed.substring(commaIdx + 1).trim();
      }
    }
    if (_singleWhitespacePattern.hasMatch(trimmed)) {
      trimmed = trimmed.replaceAll(_allWhitespacePattern, '');
    }
    return trimmed;
  }

  static String sanitizeMimeType(String? raw) {
    if (raw == null) return 'image/png';
    final normalized = raw.trim().toLowerCase();
    if (normalized.startsWith('image/')) {
      final subtype = normalized.substring(6).split(';').first.trim();
      if (subtype.length <= 58 &&
          !subtype.contains('svg') &&
          _subtypePattern.hasMatch(subtype)) {
        if (subtype == 'jpg') return 'image/jpeg';
        return 'image/$subtype';
      }
    }
    return 'image/png';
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

  static bool isSupportedImagePath(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
    return supportedImageExtensions.contains(ext);
  }

  static String inferMimeTypeFromPath(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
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
  /// inference from [filePath] / [fileName] when [mimeType] is blank.
  String get resolvedMimeType {
    final raw = mimeType.trim().toLowerCase();
    if (raw.isNotEmpty) {
      return raw;
    }
    return ImageMediaUtils.inferMimeTypeFromPath(
      p.extension(filePath).isNotEmpty ? filePath : fileName,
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
      final lowerPathExt = p.extension(ref.filePath).toLowerCase();
      final lowerNameExt = p.extension(ref.fileName).toLowerCase();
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
      if (declaredLength == 0) {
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
    final result =
        <({ReferenceImageItem item, Uint8List bytes, String mimeType})>[];
    var totalBytes = 0;
    for (final ref in items) {
      if (isCancelled?.call() ?? false) break;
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
      if (isCancelled?.call() ?? false) break;
      if (bytes.isEmpty) {
        throw FormatException('参照画像「${ref.fileName}」が空です。');
      }
      if (bytes.length > maxSingleBytes) {
        throw FormatException(
          '参照画像「${ref.fileName}」が$singleLimitLabelを超えています。',
        );
      }
      totalBytes += bytes.length;
      if (totalBytes > maxTotalBytes) {
        throw FormatException('参照画像の合計サイズが$totalLimitLabelを超えています。');
      }
      result.add((
        item: ref,
        bytes: bytes,
        mimeType: ref.effectiveMimeType,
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
    final paneIndexRaw = map['pane_index'];
    final createdAtRaw = map['created_at'];
    final durationRaw = map['duration_ms'];
    final favRaw = map['is_favorite'];

    return GeneratedImageRecord(
      id: map['id'] as String,
      sessionId: map['session_id'] as String,
      paneIndex: paneIndexRaw is num ? paneIndexRaw.toInt() : 0,
      filePath: map['file_path'] as String,
      mimeType: ImageMediaUtils.sanitizeMimeType(map['mime_type'] as String?),
      status: ReviewStatus.fromName(map['status'] as String?),
      isFavorite: (favRaw is num ? favRaw.toInt() : 0) == 1,
      note: (map['note'] as String?) ?? '',
      sourceMode: WorkspaceMode.values.firstWhere(
        (e) => e.name == map['source_mode'],
        orElse: () => WorkspaceMode.webview,
      ),
      modelId: (map['model_id'] as String?) ?? '',
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        createdAtRaw is num ? createdAtRaw.toInt() : 0,
      ),
      durationMs: durationRaw is num ? durationRaw.toInt() : null,
      captionText: map['caption_text'] as String?,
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
    'createdAt': createdAt.toIso8601String(),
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
      images: images ?? this.images,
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
    final rawRefs = map['reference_image_paths'] as String?;
    if (rawRefs != null && rawRefs.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawRefs);
        if (decoded is List) {
          refs = decoded
              .whereType<String>()
              .where((e) => e.trim().isNotEmpty)
              .toList();
        }
      } catch (_) {}
    }

    final createdAtRaw = map['created_at'];
    return GenerationSession(
      id: map['id'] as String,
      prompt: (map['prompt'] as String?) ?? '',
      referenceImagePaths: refs,
      sourceMode: WorkspaceMode.values.firstWhere(
        (e) => e.name == map['source_mode'],
        orElse: () => WorkspaceMode.webview,
      ),
      modelId: (map['model_id'] as String?) ?? '',
      aspectRatio: (map['aspect_ratio'] as String?) ?? '1:1',
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        createdAtRaw is num ? createdAtRaw.toInt() : 0,
      ),
      images: images,
    );
  }
}
