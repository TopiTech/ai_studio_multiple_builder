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
    return {
      'id': id,
      'model_id': modelId,
      'resolution': resolution,
      'image_count': imageCount,
      'estimated_usd': estimatedUsd,
      'created_at': createdAt.millisecondsSinceEpoch,
    };
  }

  factory ApiCostLogEntry.fromMap(Map<String, Object?> map) {
    final rawCreated = map['created_at'];
    final rawImageCount = map['image_count'];
    final rawEstimated = (map['estimated_usd'] as num?)?.toDouble() ?? 0.0;
    final safeEstimated =
        (!rawEstimated.isFinite || rawEstimated < 0) ? 0.0 : rawEstimated;
    return ApiCostLogEntry(
      id: map['id'] as String? ?? '',
      modelId: map['model_id'] as String? ?? '',
      resolution: map['resolution'] as String? ?? '1K',
      imageCount: (rawImageCount is num && rawImageCount.isFinite && rawImageCount > 0)
          ? rawImageCount.toInt()
          : 0,
      estimatedUsd: safeEstimated,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        (rawCreated is num && rawCreated.isFinite) ? rawCreated.toInt() : 0,
      ),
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
