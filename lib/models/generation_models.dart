import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'app_settings.dart';

class ImageMediaUtils {
  static final RegExp _subtypePattern = RegExp(r'^[a-z0-9.+_-]+$');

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

  static String inferMimeTypeFromPath(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
    return switch (ext) {
      '.jpg' || '.jpeg' => 'image/jpeg',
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
