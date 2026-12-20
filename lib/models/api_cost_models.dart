import 'package:flutter/foundation.dart';

import 'app_settings.dart';

/// SQLite に記録する Gemini API 画像生成の概算コストログ。
class ApiCostLogEntry {
  const ApiCostLogEntry({
    required this.id,
    required this.modelId,
    required this.resolution,
    required this.imageCount,
    required this.estimatedUsd,
    required this.createdAt,
  });

  final String id;
  final String modelId;
  final String resolution;
  final int imageCount;
  final double estimatedUsd;
  final DateTime createdAt;

  Map<String, Object?> toMap() {
    final trimmedResolution = resolution.trim();
    final safeImageCount = imageCount > 0 ? imageCount : 0;
    final safeEstimatedUsd =
        (!estimatedUsd.isFinite || estimatedUsd < 0) ? 0.0 : estimatedUsd;
    return {
      'id': id,
      'model_id': modelId.trim(),
      'resolution': trimmedResolution.isEmpty ? '1K' : trimmedResolution,
      'image_count': safeImageCount,
      'estimated_usd': safeEstimatedUsd,
      'created_at': createdAt.millisecondsSinceEpoch,
    };
  }

  factory ApiCostLogEntry.fromMap(Map<String, Object?> map) {
    final rawCreated = map['created_at'];
    final safeImageCount = ModelParseUtils.tryFiniteInt(map['image_count']);
    final rawEstimatedObj = map['estimated_usd'];
    final parsedEstimated = ModelParseUtils.tryFiniteDouble(rawEstimatedObj);
    final double safeEstimated;
    if (parsedEstimated == null || parsedEstimated < 0) {
      if (rawEstimatedObj != null) {
        debugPrint(
          'ApiCostLogEntry: normalized invalid estimated_usd '
          '(${rawEstimatedObj.runtimeType})',
        );
      }
      safeEstimated = 0.0;
    } else {
      safeEstimated = parsedEstimated;
    }
    final rawResolution = ModelParseUtils.tryString(map['resolution'])?.trim();
    return ApiCostLogEntry(
      id: ModelParseUtils.tryString(map['id']) ?? '',
      modelId: (ModelParseUtils.tryString(map['model_id']) ?? '').trim(),
      resolution:
          (rawResolution == null || rawResolution.isEmpty) ? '1K' : rawResolution,
      imageCount:
          (safeImageCount != null && safeImageCount > 0) ? safeImageCount : 0,
      estimatedUsd: safeEstimated,
      createdAt: ModelParseUtils.dateTimeFromEpochMs(rawCreated),
    );
  }
}

/// 今日・今月・累計の API コストと生成枚数集計。
class ApiCostSummary {
  const ApiCostSummary({
    required this.todayUsd,
    required this.todayImages,
    required this.monthUsd,
    required this.monthImages,
    required this.totalUsd,
    required this.totalImages,
  });

  static const ApiCostSummary empty = ApiCostSummary(
    todayUsd: 0,
    todayImages: 0,
    monthUsd: 0,
    monthImages: 0,
    totalUsd: 0,
    totalImages: 0,
  );

  final double todayUsd;
  final int todayImages;
  final double monthUsd;
  final int monthImages;
  final double totalUsd;
  final int totalImages;
}
