import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Defensive parsing helpers shared across data models.
class ModelParseUtils {
  const ModelParseUtils._();

  static const int minEpochMs = -8640000000000000;
  static const int maxEpochMs = 8640000000000000;

  static int? tryFiniteInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite) {
      return raw.clamp(-9223372036854774784.0, 9223372036854774784.0).toInt();
    }
    return null;
  }

  static String? tryString(Object? raw) => raw is String ? raw : null;

  static double? tryFiniteDouble(Object? raw) {
    if (raw is num && raw.isFinite) {
      return raw.toDouble();
    }
    return null;
  }

  static DateTime dateTimeFromEpochMs(Object? raw) {
    if (raw is int) {
      return DateTime.fromMillisecondsSinceEpoch(
        raw.clamp(minEpochMs, maxEpochMs),
      );
    }
    if (raw is num && raw.isFinite) {
      final clamped = raw.clamp(minEpochMs.toDouble(), maxEpochMs.toDouble());
      return DateTime.fromMillisecondsSinceEpoch(clamped.toInt());
    }
    return DateTime.fromMillisecondsSinceEpoch(0);
  }
}

enum WorkspaceMode {
  webview,
  api;

  String get label => switch (this) {
    WorkspaceMode.webview => 'AI Studio (WebView)',
    WorkspaceMode.api => 'Gemini API (有料)',
  };
}

enum WebViewContentMode {
  text('テキスト', 'テキスト生成・チャット向け'),
  image('画像生成', 'Nano Banana 3 等の画像生成向け');

  const WebViewContentMode(this.label, this.description);
  final String label;
  final String description;
}

enum PaneLayout {
  single(1, '1画面'),
  dual(2, '2画面'),
  quad(4, '4画面');

  const PaneLayout(this.count, this.label);
  final int count;
  final String label;
}

enum ImageResolution {
  oneK('1K', '1K'),
  twoK('2K', '2K'),
  fourK('4K', '4K'),
  eightK('8K', '8K');

  const ImageResolution(this.apiValue, this.label);
  final String apiValue;
  final String label;

  static ImageResolution? tryFromApiValue(String? raw) {
    final normalized = raw?.trim().toUpperCase() ?? '';
    if (normalized.isEmpty) return null;
    for (final value in values) {
      if (value.apiValue == normalized) return value;
    }
    return null;
  }

  static ImageResolution fromApiValue(String? raw) {
    return tryFromApiValue(raw) ?? ImageResolution.oneK;
  }
}

enum ThinkingLevel {
  minimal('minimal', '最小 (最速)'),
  medium('medium', '標準'),
  high('high', '高 (最高精度)');

  const ThinkingLevel(this.apiValue, this.label);
  final String apiValue;
  final String label;

  static ThinkingLevel? tryFromApiValue(String? raw) {
    final normalized = raw?.trim().toLowerCase() ?? '';
    if (normalized.isEmpty) return null;
    for (final value in values) {
      if (value.apiValue == normalized) return value;
    }
    return null;
  }

  static ThinkingLevel fromApiValue(String? raw) {
    return tryFromApiValue(raw) ?? ThinkingLevel.medium;
  }
}

enum WebViewAccountMode {
  single('1アカウント', '全画面で1つのアカウントを共有', maxAccountCount: 1),
  dual('2アカウント', '2つのアカウントに同時ログイン', maxAccountCount: 2),
  multi('最大4アカウント', '最大4つのアカウントに同時ログイン', maxAccountCount: 4);

  const WebViewAccountMode(
    this.label,
    this.description, {
    required this.maxAccountCount,
  });

  final String label;
  final String description;
  final int maxAccountCount;

  bool get isMultiAccount => maxAccountCount > 1;
}

class PaneGenerationOverride {
  const PaneGenerationOverride({
    this.modelId,
    this.imageResolution,
    this.thinkingLevel,
  });

  final String? modelId;
  final ImageResolution? imageResolution;
  final ThinkingLevel? thinkingLevel;

  bool get isEmpty {
    final trimmedModel = modelId?.trim() ?? '';
    return trimmedModel.isEmpty &&
        imageResolution == null &&
        thinkingLevel == null;
  }

  PaneGenerationOverride copyWith({
    String? modelId,
    bool clearModelId = false,
    ImageResolution? imageResolution,
    bool clearImageResolution = false,
    ThinkingLevel? thinkingLevel,
    bool clearThinkingLevel = false,
  }) {
    return PaneGenerationOverride(
      modelId: clearModelId ? null : (modelId ?? this.modelId),
      imageResolution: clearImageResolution
          ? null
          : (imageResolution ?? this.imageResolution),
      thinkingLevel: clearThinkingLevel
          ? null
          : (thinkingLevel ?? this.thinkingLevel),
    );
  }

  Map<String, Object?> toMap() {
    final normalizedModel = _normalizedModelIdForEquality;
    return {
      if (normalizedModel != null) 'modelId': normalizedModel,
      if (imageResolution != null)
        'imageResolution': imageResolution!.apiValue,
      if (thinkingLevel != null) 'thinkingLevel': thinkingLevel!.apiValue,
    };
  }

  static PaneGenerationOverride? fromMap(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final rawModelObj = raw['modelId'];
    final rawModel = rawModelObj is String ? rawModelObj.trim() : '';
    final normalizedModel = rawModel.isEmpty
        ? null
        : AppSettings.normalizeModelId(rawModel);
    final validModel =
        normalizedModel != null &&
            normalizedModel.isNotEmpty &&
            AppSettings.isValidModelId(normalizedModel)
        ? normalizedModel
        : null;
    final rawRes = raw['imageResolution'];
    final ImageResolution? res = rawRes is String
        ? ImageResolution.tryFromApiValue(rawRes)
        : null;
    final rawThink = raw['thinkingLevel'];
    final ThinkingLevel? think = rawThink is String
        ? ThinkingLevel.tryFromApiValue(rawThink)
        : null;
    final result = PaneGenerationOverride(
      modelId: validModel,
      imageResolution: res,
      thinkingLevel: think,
    );
    return result.isEmpty ? null : result;
  }

  String? get _normalizedModelIdForEquality {
    final raw = modelId?.trim() ?? '';
    if (raw.isEmpty) return null;
    final normalized = AppSettings.normalizeModelId(raw);
    if (normalized.isEmpty || !AppSettings.isValidModelId(normalized)) {
      return null;
    }
    return normalized;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PaneGenerationOverride &&
        _normalizedModelIdForEquality == other._normalizedModelIdForEquality &&
        imageResolution == other.imageResolution &&
        thinkingLevel == other.thinkingLevel;
  }

  @override
  int get hashCode => Object.hash(
    _normalizedModelIdForEquality,
    imageResolution,
    thinkingLevel,
  );
}

enum UserAgentPreset {
  systemDefault('デフォルト'),
  desktopChrome('Desktop Chrome (ログイン回避試行)'),
  androidChrome('Android Chrome (ログイン回避試行)'),
  custom('カスタム');

  const UserAgentPreset(this.label);
  final String label;

  static const String chromeSpoofVersion = '143.0.0.0';

  String? resolve(String customUserAgent) {
    return switch (this) {
      UserAgentPreset.systemDefault => null,
      UserAgentPreset.desktopChrome =>
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/$chromeSpoofVersion Safari/537.36',
      UserAgentPreset.androidChrome =>
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/$chromeSpoofVersion Mobile Safari/537.36',
      UserAgentPreset.custom => AppSettings.isValidCustomUserAgent(
        customUserAgent,
      )
          ? customUserAgent.trim()
          : null,
    };
  }
}

class GeminiImageModelPreset {
  const GeminiImageModelPreset({
    required this.id,
    required this.displayName,
    required this.shortLabel,
    required this.description,
    required this.approxUsdPer1kImage,
    required this.supportedResolutions,
    required this.supportedThinkingLevels,
    this.approxUsdByResolution = const {},
    this.thinkingAdjustable = true,
  });

  final String id;
  final String displayName;
  final String shortLabel;
  final String description;
  final double approxUsdPer1kImage;
  final Map<ImageResolution, double> approxUsdByResolution;
  final List<ImageResolution> supportedResolutions;
  final List<ThinkingLevel> supportedThinkingLevels;
  final bool thinkingAdjustable;

  bool get supportsThinking =>
      thinkingAdjustable && supportedThinkingLevels.isNotEmpty;

  double approxUsdForResolution(ImageResolution resolution) {
    final normalized = normalizeResolution(resolution);
    return approxUsdByResolution[normalized] ?? approxUsdPer1kImage;
  }

  static double estimateApproxUsdForModel({
    required String modelId,
    required ImageResolution resolution,
  }) {
    final preset = findByModelId(modelId);
    if (preset == null) return 0.0;
    return preset.approxUsdForResolution(resolution);
  }

  ImageResolution normalizeResolution(ImageResolution value) {
    if (supportedResolutions.isEmpty) return ImageResolution.oneK;
    return supportedResolutions.contains(value)
        ? value
        : supportedResolutions.first;
  }

  ThinkingLevel normalizeThinkingLevel(ThinkingLevel value) {
    if (supportedThinkingLevels.isEmpty) return ThinkingLevel.high;
    return supportedThinkingLevels.contains(value)
        ? value
        : supportedThinkingLevels.first;
  }

  String? thinkingApiValue(ThinkingLevel value) {
    if (!supportsThinking) return null;
    return normalizeThinkingLevel(value).apiValue;
  }

  static GeminiImageModelPreset? findByModelId(String? rawModelId) {
    final normalized = AppSettings.normalizeModelId(rawModelId ?? '');
    for (final preset in presets) {
      if (preset.id == normalized) return preset;
    }
    return null;
  }

  static const List<GeminiImageModelPreset> presets = [
    GeminiImageModelPreset(
      id: 'gemini-nano-banana-3',
      displayName: 'Nano Banana 3 (推奨)',
      shortLabel: 'Nano Banana 3',
      description: '最新の画像生成/編集モデル（8K・透過・レイヤー分解・参照画像最大14枚）',
      approxUsdPer1kImage: 0.0336,
      approxUsdByResolution: {
        ImageResolution.oneK: 0.0336,
        ImageResolution.twoK: 0.0504,
        ImageResolution.fourK: 0.075,
        ImageResolution.eightK: 0.134,
      },
      supportedResolutions: [
        ImageResolution.oneK,
        ImageResolution.twoK,
        ImageResolution.fourK,
        ImageResolution.eightK,
      ],
      supportedThinkingLevels: [
        ThinkingLevel.minimal,
        ThinkingLevel.medium,
        ThinkingLevel.high,
      ],
    ),
    GeminiImageModelPreset(
      id: 'gemini-nano-banana-2.1',
      displayName: 'Nano Banana 2.1',
      shortLabel: 'Nano Banana 2.1',
      description: '前世代・高効率の画像生成/編集モデル（参照画像最大14枚）',
      approxUsdPer1kImage: 0.0336,
      approxUsdByResolution: {
        ImageResolution.oneK: 0.0336,
        ImageResolution.twoK: 0.0504,
        ImageResolution.fourK: 0.075,
      },
      supportedResolutions: [
        ImageResolution.oneK,
        ImageResolution.twoK,
        ImageResolution.fourK,
      ],
      supportedThinkingLevels: [
        ThinkingLevel.minimal,
        ThinkingLevel.medium,
        ThinkingLevel.high,
      ],
    ),
    GeminiImageModelPreset(
      id: 'gemini-3-pro-image',
      displayName: 'Nano Banana Pro (4K対応)',
      shortLabel: 'Nano Banana Pro',
      description: '高精度な推論・文字描画向けの上位モデル',
      approxUsdPer1kImage: 0.134,
      approxUsdByResolution: {
        ImageResolution.oneK: 0.134,
        ImageResolution.twoK: 0.134,
        ImageResolution.fourK: 0.240,
      },
      supportedResolutions: [
        ImageResolution.oneK,
        ImageResolution.twoK,
        ImageResolution.fourK,
      ],
      supportedThinkingLevels: [ThinkingLevel.high],
      thinkingAdjustable: false,
    ),
    GeminiImageModelPreset(
      id: 'gemini-3.1-flash-image',
      displayName: 'Nano Banana 2 (Flash Image)',
      shortLabel: 'Nano Banana 2',
      description: '前世代の高効率マルチモーダル画像生成モデル',
      approxUsdPer1kImage: 0.067,
      approxUsdByResolution: {
        ImageResolution.oneK: 0.067,
        ImageResolution.twoK: 0.100,
        ImageResolution.fourK: 0.150,
      },
      supportedResolutions: [
        ImageResolution.oneK,
        ImageResolution.twoK,
        ImageResolution.fourK,
      ],
      supportedThinkingLevels: [ThinkingLevel.minimal, ThinkingLevel.high],
    ),
    GeminiImageModelPreset(
      id: 'gemini-2.5-flash-image',
      displayName: 'Gemini 2.5 Flash Image',
      shortLabel: 'Gemini 2.5 Flash',
      description: '互換用途の旧世代画像生成モデル',
      approxUsdPer1kImage: 0.039,
      approxUsdByResolution: {ImageResolution.oneK: 0.039},
      supportedResolutions: [ImageResolution.oneK],
      supportedThinkingLevels: [],
      thinkingAdjustable: false,
    ),
  ];
}

class SelectorConfig {
  const SelectorConfig({
    required this.promptInputSelectors,
    required this.submitButtonSelectors,
    required this.fileInputSelectors,
    required this.dropTargetSelectors,
    required this.generatedImageSelectors,
    required this.minImageDimension,
    required this.submitDelayMs,
    this.runSettingsPanelSelectors = defaultRunSettingsPanelSelectors,
    this.runSettingsToggleSelectors = defaultRunSettingsToggleSelectors,
    this.resolutionControlSelectors = const [],
    this.thinkingControlSelectors = const [],
    this.aspectRatioControlSelectors = const [],
  });

  static const int maxSelectorsPerList = 64;
  static const int maxSelectorLength = 512;

  static const List<String> defaultRunSettingsPanelSelectors = [
    'ms-run-settings:not(button):not([role="button"])',
    '[class*="run-settings" i]:not(button):not([role="button"])',
  ];

  static const List<String> defaultRunSettingsToggleSelectors = [
    'button[aria-label*="Run settings" i]',
    'button[aria-label*="実行設定"]',
    'button[mattooltip*="Run settings" i]',
    'button[title*="Run settings" i]',
  ];

  final List<String> promptInputSelectors;
  final List<String> submitButtonSelectors;
  final List<String> fileInputSelectors;
  final List<String> dropTargetSelectors;
  final List<String> generatedImageSelectors;
  final int minImageDimension;
  final int submitDelayMs;
  final List<String> runSettingsPanelSelectors;
  final List<String> runSettingsToggleSelectors;
  final List<String> resolutionControlSelectors;
  final List<String> thinkingControlSelectors;
  final List<String> aspectRatioControlSelectors;

  static const SelectorConfig defaults = SelectorConfig(
    promptInputSelectors: [
      'ms-prompt-input-wrapper textarea',
      'ms-prompt-box textarea',
      'ms-chat-input textarea',
      'textarea[aria-label*="prompt" i]',
      'textarea[placeholder*="Type something" i]',
      'textarea[placeholder*="prompt" i]',
      'textarea[aria-label*="Type something" i]',
      'ms-autosize-textarea textarea',
      'div[contenteditable="true"][role="textbox"]',
      'textarea',
    ],
    submitButtonSelectors: [
      'ms-run-button button',
      'run-button button',
      'button.run-button',
      'button[aria-label="Run" i]',
      'button[aria-label="実行"]',
      'ms-prompt-input-wrapper button[type="submit"]',
      'ms-prompt-box button[type="submit"]',
      'button[type="submit"]',
    ],
    fileInputSelectors: [
      'input[type="file"]',
    ],
    dropTargetSelectors: [
      'ms-prompt-input-wrapper',
      'ms-autosize-textarea',
      'textarea',
      'main',
    ],
    generatedImageSelectors: [
      'ms-chat-turn img[src^="blob:"]',
      'ms-chat-turn img[src^="data:image/"]',
      'ms-image-chunk img',
      'img[src^="blob:"]',
      'img[src^="data:image/"]',
    ],
    minImageDimension: 200,
    submitDelayMs: 650,
    runSettingsPanelSelectors: defaultRunSettingsPanelSelectors,
    runSettingsToggleSelectors: defaultRunSettingsToggleSelectors,
    resolutionControlSelectors: [],
    thinkingControlSelectors: [],
    aspectRatioControlSelectors: [],
  );

  Map<String, dynamic> toJson() => {
    'promptInputSelectors': promptInputSelectors,
    'submitButtonSelectors': submitButtonSelectors,
    'fileInputSelectors': fileInputSelectors,
    'dropTargetSelectors': dropTargetSelectors,
    'generatedImageSelectors': generatedImageSelectors,
    'minImageDimension': minImageDimension,
    'submitDelayMs': submitDelayMs,
    'runSettingsPanelSelectors': runSettingsPanelSelectors,
    'runSettingsToggleSelectors': runSettingsToggleSelectors,
    'resolutionControlSelectors': resolutionControlSelectors,
    'thinkingControlSelectors': thinkingControlSelectors,
    'aspectRatioControlSelectors': aspectRatioControlSelectors,
  };

  String toPrettyJson() => const JsonEncoder.withIndent('  ').convert(toJson());

  factory SelectorConfig.fromJson(Map<String, dynamic> json) {
    List<String> parseList(
      String key,
      List<String> fallback, {
      bool allowEmpty = false,
    }) {
      final raw = json[key];
      if (raw is List) {
        final items = List<String>.unmodifiable(
          raw
              .whereType<String>()
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty && e.length <= maxSelectorLength)
              .take(maxSelectorsPerList),
        );
        if (items.isNotEmpty || allowEmpty) return items;
      }
      return fallback;
    }

    int parseIntClamped(String key, int fallback, int min, int max) {
      final raw = json[key];
      if (raw is num && raw.isFinite) {
        return raw.toDouble().clamp(min.toDouble(), max.toDouble()).round();
      }
      return fallback;
    }

    return SelectorConfig(
      promptInputSelectors: parseList(
        'promptInputSelectors',
        defaults.promptInputSelectors,
      ),
      submitButtonSelectors: parseList(
        'submitButtonSelectors',
        defaults.submitButtonSelectors,
      ),
      fileInputSelectors: parseList(
        'fileInputSelectors',
        defaults.fileInputSelectors,
      ),
      dropTargetSelectors: parseList(
        'dropTargetSelectors',
        defaults.dropTargetSelectors,
      ),
      generatedImageSelectors: parseList(
        'generatedImageSelectors',
        defaults.generatedImageSelectors,
      ),
      minImageDimension: parseIntClamped(
        'minImageDimension',
        defaults.minImageDimension,
        32,
        4096,
      ),
      submitDelayMs: parseIntClamped(
        'submitDelayMs',
        defaults.submitDelayMs,
        100,
        5000,
      ),
      runSettingsPanelSelectors: parseList(
        'runSettingsPanelSelectors',
        defaults.runSettingsPanelSelectors,
      ),
      runSettingsToggleSelectors: parseList(
        'runSettingsToggleSelectors',
        defaults.runSettingsToggleSelectors,
      ),
      resolutionControlSelectors: parseList(
        'resolutionControlSelectors',
        defaults.resolutionControlSelectors,
        allowEmpty: true,
      ),
      thinkingControlSelectors: parseList(
        'thinkingControlSelectors',
        defaults.thinkingControlSelectors,
        allowEmpty: true,
      ),
      aspectRatioControlSelectors: parseList(
        'aspectRatioControlSelectors',
        defaults.aspectRatioControlSelectors,
        allowEmpty: true,
      ),
    );
  }

  static SelectorConfig tryParseJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Root JSON must be an object');
    }
    return SelectorConfig.fromJson(decoded);
  }

  static const Set<String> _knownKeys = {
    'promptInputSelectors',
    'submitButtonSelectors',
    'fileInputSelectors',
    'dropTargetSelectors',
    'generatedImageSelectors',
    'minImageDimension',
    'submitDelayMs',
    'runSettingsPanelSelectors',
    'runSettingsToggleSelectors',
    'resolutionControlSelectors',
    'thinkingControlSelectors',
    'aspectRatioControlSelectors',
  };

  static SelectorConfig tryParseStrictJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('ルート JSON はオブジェクト ({...}) である必要があります。');
    }
    for (final key in decoded.keys) {
      if (!_knownKeys.contains(key)) {
        throw FormatException('不明なキーが含まれています: "$key"');
      }
    }

    List<String> requireStringList(
      String key, {
      List<String>? defaultIfAbsent,
      bool allowEmpty = false,
    }) {
      if (!decoded.containsKey(key)) {
        if (defaultIfAbsent != null) return defaultIfAbsent;
        throw FormatException('必須キー "$key" が不足しています。');
      }
      final value = decoded[key];
      if (value is! List) {
        throw FormatException('"$key" は文字列の配列である必要があります。');
      }
      if (value.length > maxSelectorsPerList) {
        throw FormatException('"$key" のセレクタ数は最大 $maxSelectorsPerList 件までです。');
      }
      final items = <String>[];
      for (final item in value) {
        if (item is! String || item.trim().isEmpty) {
          throw FormatException('"$key" には空でない文字列のみ指定してください。');
        }
        final trimmed = item.trim();
        if (trimmed.length > maxSelectorLength) {
          throw FormatException(
            '"$key" の各セレクタは最大 $maxSelectorLength 文字までです。',
          );
        }
        items.add(trimmed);
      }
      if (items.isEmpty && !allowEmpty) {
        throw FormatException('"$key" は1つ以上のセレクタを指定してください。');
      }
      return List<String>.unmodifiable(items);
    }

    int requireIntInRange(String key, int min, int max) {
      if (!decoded.containsKey(key)) {
        throw FormatException('必須キー "$key" が不足しています。');
      }
      final value = decoded[key];
      if (value is! num || !value.isFinite) {
        throw FormatException('"$key" は有効な数値である必要があります。');
      }
      final asDouble = value.toDouble();
      if (asDouble != asDouble.roundToDouble()) {
        throw FormatException('"$key" は整数値である必要があります。');
      }
      if (asDouble < min.toDouble() || asDouble > max.toDouble()) {
        throw FormatException('"$key" は $min〜$max の範囲で指定してください。');
      }
      return asDouble.toInt();
    }

    return SelectorConfig(
      promptInputSelectors: requireStringList('promptInputSelectors'),
      submitButtonSelectors: requireStringList('submitButtonSelectors'),
      fileInputSelectors: requireStringList('fileInputSelectors'),
      dropTargetSelectors: requireStringList('dropTargetSelectors'),
      generatedImageSelectors: requireStringList('generatedImageSelectors'),
      minImageDimension: requireIntInRange('minImageDimension', 32, 4096),
      submitDelayMs: requireIntInRange('submitDelayMs', 100, 5000),
      runSettingsPanelSelectors: requireStringList(
        'runSettingsPanelSelectors',
        defaultIfAbsent: defaults.runSettingsPanelSelectors,
      ),
      runSettingsToggleSelectors: requireStringList(
        'runSettingsToggleSelectors',
        defaultIfAbsent: defaults.runSettingsToggleSelectors,
      ),
      resolutionControlSelectors: requireStringList(
        'resolutionControlSelectors',
        defaultIfAbsent: defaults.resolutionControlSelectors,
        allowEmpty: true,
      ),
      thinkingControlSelectors: requireStringList(
        'thinkingControlSelectors',
        defaultIfAbsent: defaults.thinkingControlSelectors,
        allowEmpty: true,
      ),
      aspectRatioControlSelectors: requireStringList(
        'aspectRatioControlSelectors',
        defaultIfAbsent: defaults.aspectRatioControlSelectors,
        allowEmpty: true,
      ),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is SelectorConfig &&
        listEquals(promptInputSelectors, other.promptInputSelectors) &&
        listEquals(submitButtonSelectors, other.submitButtonSelectors) &&
        listEquals(fileInputSelectors, other.fileInputSelectors) &&
        listEquals(dropTargetSelectors, other.dropTargetSelectors) &&
        listEquals(generatedImageSelectors, other.generatedImageSelectors) &&
        minImageDimension == other.minImageDimension &&
        submitDelayMs == other.submitDelayMs &&
        listEquals(
          runSettingsPanelSelectors,
          other.runSettingsPanelSelectors,
        ) &&
        listEquals(
          runSettingsToggleSelectors,
          other.runSettingsToggleSelectors,
        ) &&
        listEquals(
          resolutionControlSelectors,
          other.resolutionControlSelectors,
        ) &&
        listEquals(thinkingControlSelectors, other.thinkingControlSelectors) &&
        listEquals(
          aspectRatioControlSelectors,
          other.aspectRatioControlSelectors,
        );
  }

  @override
  int get hashCode => Object.hash(
    Object.hashAll(promptInputSelectors),
    Object.hashAll(submitButtonSelectors),
    Object.hashAll(fileInputSelectors),
    Object.hashAll(dropTargetSelectors),
    Object.hashAll(generatedImageSelectors),
    minImageDimension,
    submitDelayMs,
    Object.hashAll(runSettingsPanelSelectors),
    Object.hashAll(runSettingsToggleSelectors),
    Object.hashAll(resolutionControlSelectors),
    Object.hashAll(thinkingControlSelectors),
    Object.hashAll(aspectRatioControlSelectors),
  );
}

class AppSettings {
  static const String defaultAiStudioUrl =
      'https://aistudio.google.com/prompts/new_chat';
  static const String defaultAiStudioImageUrl =
      'https://aistudio.google.com/prompts/new_chat?model=gemini-nano-banana-3';
  static const String defaultApiModelId = 'gemini-nano-banana-3';
  static const String defaultPromptOptimizationModelId = 'gemini-2.5-flash';
  static const List<String> supportedAspectRatios = [
    '1:1',
    '16:9',
    '9:16',
    '4:3',
    '3:4',
    '3:2',
    '2:3',
    '4:5',
    '5:4',
    '21:9',
    '1:4',
    '4:1',
    '1:8',
    '8:1',
    'auto',
  ];
  static const List<int> defaultPaneAccountAssignments = [0, 1, 0, 1];
  static const List<int> defaultMultiAccountPaneAssignments = [0, 1, 2, 3];
  static const List<PaneGenerationOverride?> defaultPaneGenerationOverrides = [
    null,
    null,
    null,
    null,
  ];
  static const int defaultBroadcastStaggerIntervalMs = 2000;
  static const int minBroadcastStaggerIntervalMs = 500;
  static const int maxBroadcastStaggerIntervalMs = 30000;
  static const List<int> broadcastStaggerPresetsMs = [
    500,
    1000,
    1500,
    2000,
    3000,
    5000,
    10000,
    15000,
  ];

  static final RegExp _controlOrWhitespacePattern = RegExp(
    r'[\x00-\x20\x7F\u0080-\u009F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]',
  );
  static final RegExp _trailingDotsPattern = RegExp(r'\.+$');
  static final RegExp _printableAsciiPattern = RegExp(r'^[\x20-\x7E]+$');
  static final RegExp _printableAsciiNoSpacePattern = RegExp(r'^[\x21-\x7E]+$');
  static final RegExp _validModelIdPattern = RegExp(r'^[a-zA-Z0-9._-]+$');
  static const int maxCustomUserAgentLength = 1024;
  static const int maxApiKeyLength = 1024;
  static const int maxModelIdLength = 128;
  static const int maxAiStudioUrlLength = 2048;
  static const int maxAccountLabelLength = 64;
  static const int maxApiSystemInstructionLength = 8000;

  static String _truncateUtf16Safely(String raw, int maxCodeUnits) {
    if (raw.length <= maxCodeUnits) return raw;
    var end = maxCodeUnits;
    // Do not split a UTF-16 surrogate pair.
    if (end > 0 && end < raw.length) {
      final prev = raw.codeUnitAt(end - 1);
      if (prev >= 0xD800 && prev <= 0xDBFF) {
        end -= 1;
      }
    }
    return raw.substring(0, end);
  }

  static String normalizeAccountLabel(String raw) =>
      _truncateUtf16Safely(raw, maxAccountLabelLength);

  static String normalizeApiSystemInstruction(String raw) =>
      _truncateUtf16Safely(raw, maxApiSystemInstructionLength);

  static String canonicalHost(String host) =>
      host.trim().toLowerCase().replaceFirst(_trailingDotsPattern, '');

  /// Rejects empty, overlong, non-ASCII, or control-character User-Agent overrides.
  /// Leading and trailing whitespace is trimmed before validation.
  /// Control characters (especially CR/LF) and non-ASCII bytes can corrupt HTTP request headers.
  static bool isValidCustomUserAgent(String raw) {
    final trimmed = raw.trim();
    return trimmed.isNotEmpty &&
        trimmed.length <= maxCustomUserAgentLength &&
        _printableAsciiPattern.hasMatch(trimmed);
  }

  /// Validates a Gemini API key against whitespace, non-ASCII, and control characters
  /// that could corrupt HTTP headers. Leading and trailing whitespace is trimmed first.
  static bool isValidApiKey(String raw) {
    final trimmed = raw.trim();
    return trimmed.isNotEmpty &&
        trimmed.length <= maxApiKeyLength &&
        _printableAsciiNoSpacePattern.hasMatch(trimmed);
  }

  /// Validates a Gemini model identifier against path traversal and unexpected characters.
  static bool isValidModelId(String raw) {
    final normalized = normalizeModelId(raw);
    if (normalized.isEmpty ||
        normalized.length > maxModelIdLength ||
        normalized == '.' ||
        normalized == '..') {
      return false;
    }
    return _validModelIdPattern.hasMatch(normalized);
  }

  static int normalizeBroadcastStaggerIntervalMs(int raw) {
    return raw.clamp(minBroadcastStaggerIntervalMs, maxBroadcastStaggerIntervalMs);
  }

  static String normalizeAspectRatio(String? raw) {
    final trimmed = raw?.trim() ?? '';
    return supportedAspectRatios.contains(trimmed) ? trimmed : '1:1';
  }

  static String normalizeModelId(String raw) {
    var trimmed = raw.trim();
    if (trimmed.startsWith('models/')) {
      trimmed = trimmed.substring('models/'.length).trim();
    }
    return trimmed;
  }

  static String normalizePromptOptimizationModelId(String? raw) {
    final normalized = normalizeModelId(raw ?? '');
    return isValidModelId(normalized)
        ? normalized
        : defaultPromptOptimizationModelId;
  }

  static String formatBroadcastStaggerLabel(int ms) {
    if (ms % 1000 == 0) {
      return '${ms ~/ 1000}秒';
    }
    return '${(ms / 1000).toStringAsFixed(1)}秒';
  }

  static bool isValidAiStudioUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.length > maxAiStudioUrlLength ||
        trimmed.contains('\\') ||
        _controlOrWhitespacePattern.hasMatch(trimmed) ||
        RegExp(r'%(?![0-9a-fA-F]{2})').hasMatch(trimmed)) {
      return false;
    }
    final schemeSep = trimmed.indexOf('://');
    if (schemeSep > 0) {
      final afterScheme = trimmed.substring(schemeSep + 3);
      final queryOrFrag = afterScheme.indexOf(RegExp(r'[?#]'));
      final authorityAndPath = queryOrFrag == -1
          ? afterScheme
          : afterScheme.substring(0, queryOrFrag);
      final pathStart = authorityAndPath.indexOf('/');
      final rawAuthority = pathStart == -1
          ? authorityAndPath
          : authorityAndPath.substring(0, pathStart);
      if (rawAuthority.contains('@')) return false;
      if (pathStart != -1) {
        final rawPath = authorityAndPath.substring(pathStart + 1);
        if (rawPath.split('/').any((seg) => seg == '.' || seg == '..')) {
          return false;
        }
      }
      if (RegExp(r'%(?:2e|2f|5c)', caseSensitive: false)
          .hasMatch(authorityAndPath)) {
        return false;
      }
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if ((scheme != 'https' && scheme != 'http') || uri.host.isEmpty) {
      return false;
    }
    if (uri.userInfo.isNotEmpty || uri.authority.contains('@')) return false;
    if (uri.host.contains('%')) return false;
    try {
      if (uri.pathSegments.any((seg) => seg == '.' || seg == '..')) {
        return false;
      }
      if (uri.hasQuery) {
        // Force percent-decoding validation so malformed UTF-8 / %ZZ fails here.
        uri.queryParameters;
      }
    } on FormatException {
      return false;
    } on ArgumentError {
      return false;
    }
    if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) return false;
    final host = canonicalHost(uri.host);
    if (host.isEmpty) return false;
    final isGoogleOfficialHost =
        host == 'aistudio.google.com' ||
        host.endsWith('.aistudio.google.com') ||
        host == 'accounts.google.com' ||
        host.endsWith('.accounts.google.com');
    if (isGoogleOfficialHost &&
        (scheme != 'https' || (uri.hasPort && uri.port != 443))) {
      return false;
    }
    return true;
  }

  static String normalizeAiStudioUrl(String? raw) {
    if (raw == null || !isValidAiStudioUrl(raw)) {
      return defaultAiStudioUrl;
    }
    return raw.trim();
  }

  static String normalizeAiStudioImageUrl(String? raw) {
    if (raw == null || !isValidAiStudioUrl(raw)) {
      return defaultAiStudioImageUrl;
    }
    return raw.trim();
  }

  static String? imageModelIdFromUrl(String? rawUrl) {
    final uri = Uri.tryParse(rawUrl?.trim() ?? '');
    if (uri == null) return null;
    final String model;
    try {
      model = uri.queryParameters['model']?.trim() ?? '';
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
    if (model.isEmpty) return null;
    final normalized = normalizeModelId(model);
    return isValidModelId(normalized) ? normalized : null;
  }

  static String aiStudioImageUrlForModel(String? rawUrl, String modelId) {
    final normalizedModelId = normalizeModelId(modelId);
    final base = normalizeAiStudioImageUrl(rawUrl);
    if (normalizedModelId.isEmpty || !isValidModelId(normalizedModelId)) {
      return base;
    }
    final uri = Uri.tryParse(base);
    if (uri == null) return base;
    final Map<String, List<String>> params;
    try {
      params = <String, List<String>>{
        for (final entry in uri.queryParametersAll.entries)
          entry.key: List<String>.from(entry.value),
      };
    } on FormatException {
      return base;
    } on ArgumentError {
      return base;
    }
    params['model'] = [normalizedModelId];
    final rebuilt = uri.replace(queryParameters: params).toString();
    return isValidAiStudioUrl(rebuilt) ? rebuilt : base;
  }

  static List<int> normalizePaneAccountAssignments(List<int> raw) {
    return List<int>.unmodifiable(
      List<int>.generate(
        4,
        (i) => i < raw.length
            ? raw[i].clamp(0, 3)
            : defaultPaneAccountAssignments[i],
        growable: false,
      ),
    );
  }

  static List<PaneGenerationOverride?> normalizePaneGenerationOverrides(
    List<PaneGenerationOverride?>? raw,
  ) {
    if (raw == null || raw.isEmpty) {
      return defaultPaneGenerationOverrides;
    }
    return List<PaneGenerationOverride?>.unmodifiable(
      List<PaneGenerationOverride?>.generate(4, (i) {
        if (i >= raw.length) return null;
        final item = raw[i];
        if (item == null || item.isEmpty) return null;
        final rawModel = item.modelId?.trim() ?? '';
        final normalizedModel = rawModel.isEmpty
            ? null
            : normalizeModelId(rawModel);
        final validModel =
            normalizedModel != null &&
                normalizedModel.isNotEmpty &&
                isValidModelId(normalizedModel)
            ? normalizedModel
            : null;
        final sanitized = PaneGenerationOverride(
          modelId: validModel,
          imageResolution: item.imageResolution,
          thinkingLevel: item.thinkingLevel,
        );
        return sanitized.isEmpty ? null : sanitized;
      }, growable: false),
    );
  }

  static List<PaneGenerationOverride?> decodePaneGenerationOverrides(
    String? rawJson,
  ) {
    if (rawJson == null || rawJson.trim().isEmpty) {
      return defaultPaneGenerationOverrides;
    }
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! List<Object?>) {
        return defaultPaneGenerationOverrides;
      }
      return List<PaneGenerationOverride?>.unmodifiable(
        List<PaneGenerationOverride?>.generate(
          4,
          (i) => i < decoded.length
              ? PaneGenerationOverride.fromMap(decoded[i])
              : null,
          growable: false,
        ),
      );
    } catch (_) {
      return defaultPaneGenerationOverrides;
    }
  }

  static String encodePaneGenerationOverrides(
    List<PaneGenerationOverride?> overrides,
  ) {
    final normalized = normalizePaneGenerationOverrides(overrides);
    return jsonEncode([for (final item in normalized) item?.toMap()]);
  }

  static double? normalizeApiTemperature(double? raw) {
    if (raw == null || !raw.isFinite) return null;
    final clamped = raw.clamp(0.0, 2.0).toDouble();
    return (clamped * 100).round() / 100;
  }

  /// Returns the platform-appropriate default [UserAgentPreset] when no preset
  /// has been persisted yet (Windows WebView2 uses `systemDefault` to match its
  /// Client Hints and avoid Google OAuth / permissions mismatches).
  static UserAgentPreset defaultUserAgentPresetForPlatform() {
    if (!kIsWeb && Platform.isWindows) {
      return UserAgentPreset.systemDefault;
    }
    return UserAgentPreset.desktopChrome;
  }

  /// Creates an [AppSettings] instance populated with platform defaults.
  factory AppSettings.forCurrentPlatform() {
    return AppSettings(userAgentPreset: defaultUserAgentPresetForPlatform());
  }

  const AppSettings({
    this.defaultMode = WorkspaceMode.webview,
    this.defaultWebViewContentMode = WebViewContentMode.text,
    this.defaultLayout = PaneLayout.quad,
    this.aiStudioUrl = defaultAiStudioUrl,
    this.aiStudioImageUrl = defaultAiStudioImageUrl,
    this.geminiApiKey = '',
    this.apiModelId = defaultApiModelId,
    this.customApiModelId = '',
    this.aspectRatio = '1:1',
    this.userAgentPreset = UserAgentPreset.desktopChrome,
    this.customUserAgent = '',
    this.autoCaptureWebviewImages = true,
    this.selectorConfig = SelectorConfig.defaults,
    this.webViewAccountMode = WebViewAccountMode.single,
    this.paneAccountAssignments = defaultPaneAccountAssignments,
    this.account1Label = 'アカウント1',
    this.account2Label = 'アカウント2',
    this.account3Label = 'アカウント3',
    this.account4Label = 'アカウント4',
    this.broadcastStaggerEnabled = false,
    this.broadcastStaggerIntervalMs = defaultBroadcastStaggerIntervalMs,
    this.advancedMode = false,
    this.imageResolution = ImageResolution.oneK,
    this.thinkingLevel = ThinkingLevel.medium,
    this.headlessMode = false,
    this.paneGenerationOverrides = defaultPaneGenerationOverrides,
    this.autoResizeReferenceImages = true,
    this.apiSystemInstruction = '',
    this.apiTemperature,
    this.promptOptimizationEnabled = false,
    this.promptOptimizationModelId = defaultPromptOptimizationModelId,
  });

  final WorkspaceMode defaultMode;
  final WebViewContentMode defaultWebViewContentMode;
  final PaneLayout defaultLayout;
  final String aiStudioUrl;
  final String aiStudioImageUrl;
  final String geminiApiKey;
  final String apiModelId;
  final String customApiModelId;
  final String aspectRatio;
  final UserAgentPreset userAgentPreset;
  final String customUserAgent;
  final bool autoCaptureWebviewImages;
  final SelectorConfig selectorConfig;
  final WebViewAccountMode webViewAccountMode;
  final List<int> paneAccountAssignments;
  final String account1Label;
  final String account2Label;
  final String account3Label;
  final String account4Label;
  final bool broadcastStaggerEnabled;
  final int broadcastStaggerIntervalMs;
  final bool advancedMode;
  final ImageResolution imageResolution;
  final ThinkingLevel thinkingLevel;
  final bool headlessMode;
  final List<PaneGenerationOverride?> paneGenerationOverrides;
  final bool autoResizeReferenceImages;
  final String apiSystemInstruction;
  final double? apiTemperature;
  final bool promptOptimizationEnabled;
  final String promptOptimizationModelId;

  String get effectiveApiModelId {
    final custom = normalizeModelId(customApiModelId);
    if (custom.isNotEmpty && isValidModelId(custom)) return custom;
    final preset = normalizeModelId(apiModelId);
    return (preset.isNotEmpty && isValidModelId(preset))
        ? preset
        : defaultApiModelId;
  }

  GeminiImageModelPreset? get activeModelPreset =>
      GeminiImageModelPreset.findByModelId(effectiveApiModelId);

  ImageResolution get effectiveImageResolution =>
      activeModelPreset?.normalizeResolution(imageResolution) ?? imageResolution;

  ThinkingLevel get effectiveThinkingLevel =>
      activeModelPreset?.normalizeThinkingLevel(thinkingLevel) ?? thinkingLevel;

  /// Only known presets get an explicit image size; unknown custom models omit
  /// it so the API keeps its model default instead of returning an error.
  String? get effectiveImageSizeApiValue =>
      activeModelPreset?.normalizeResolution(imageResolution).apiValue;

  /// Only models with adjustable thinking receive a thinkingConfig; Nano
  /// Banana Pro is fixed at HIGH and older models reject the field.
  String? get effectiveThinkingLevelApiValue =>
      activeModelPreset?.thinkingApiValue(thinkingLevel);

  PaneGenerationOverride? paneOverrideForPane(int paneIndex) {
    if (paneIndex < 0 || paneIndex >= paneGenerationOverrides.length) {
      return null;
    }
    final entry = paneGenerationOverrides[paneIndex];
    return (entry == null || entry.isEmpty) ? null : entry;
  }

  bool get hasAnyPaneGenerationOverride =>
      paneGenerationOverrides.any((entry) => entry != null && !entry.isEmpty);

  String effectiveModelIdForPane(
    int paneIndex, {
    String? baseModelId,
  }) {
    final overrideModel = paneOverrideForPane(paneIndex)?.modelId?.trim();
    if (overrideModel != null &&
        overrideModel.isNotEmpty &&
        isValidModelId(overrideModel)) {
      return normalizeModelId(overrideModel);
    }
    if (baseModelId != null && baseModelId.trim().isNotEmpty) {
      final normalizedBase = normalizeModelId(baseModelId);
      if (normalizedBase.isNotEmpty && isValidModelId(normalizedBase)) {
        return normalizedBase;
      }
    }
    return effectiveApiModelId;
  }

  ImageResolution effectiveResolutionForPane(
    int paneIndex, {
    String? baseModelId,
  }) {
    final modelId = effectiveModelIdForPane(
      paneIndex,
      baseModelId: baseModelId,
    );
    final preset = GeminiImageModelPreset.findByModelId(modelId);
    final requested =
        paneOverrideForPane(paneIndex)?.imageResolution ?? imageResolution;
    return preset?.normalizeResolution(requested) ?? requested;
  }

  String? effectiveImageSizeApiValueForPane(
    int paneIndex, {
    String? baseModelId,
  }) {
    final modelId = effectiveModelIdForPane(
      paneIndex,
      baseModelId: baseModelId,
    );
    final preset = GeminiImageModelPreset.findByModelId(modelId);
    final requested =
        paneOverrideForPane(paneIndex)?.imageResolution ?? imageResolution;
    return preset?.normalizeResolution(requested).apiValue;
  }

  ThinkingLevel effectiveThinkingLevelForPane(
    int paneIndex, {
    String? baseModelId,
  }) {
    final modelId = effectiveModelIdForPane(
      paneIndex,
      baseModelId: baseModelId,
    );
    final preset = GeminiImageModelPreset.findByModelId(modelId);
    final requested =
        paneOverrideForPane(paneIndex)?.thinkingLevel ?? thinkingLevel;
    return preset?.normalizeThinkingLevel(requested) ?? requested;
  }

  String? effectiveThinkingLevelApiValueForPane(
    int paneIndex, {
    String? baseModelId,
  }) {
    final modelId = effectiveModelIdForPane(
      paneIndex,
      baseModelId: baseModelId,
    );
    final preset = GeminiImageModelPreset.findByModelId(modelId);
    final requested =
        paneOverrideForPane(paneIndex)?.thinkingLevel ?? thinkingLevel;
    return preset?.thinkingApiValue(requested);
  }

  String? get effectiveUserAgent => userAgentPreset.resolve(customUserAgent);

  String aiStudioUrlForMode(WebViewContentMode mode) {
    return mode == WebViewContentMode.image ? aiStudioImageUrl : aiStudioUrl;
  }

  int accountIndexForPane(int paneIndex) {
    if (webViewAccountMode == WebViewAccountMode.single) return 0;
    if (paneIndex < 0 || paneIndex >= paneAccountAssignments.length) return 0;
    final maxIdx = webViewAccountMode.maxAccountCount - 1;
    return paneAccountAssignments[paneIndex].clamp(0, maxIdx);
  }

  String accountLabel(int accountIndex) {
    return switch (accountIndex) {
      1 => account2Label.trim().isEmpty ? 'アカウント2' : account2Label.trim(),
      2 => account3Label.trim().isEmpty ? 'アカウント3' : account3Label.trim(),
      3 => account4Label.trim().isEmpty ? 'アカウント4' : account4Label.trim(),
      _ => account1Label.trim().isEmpty ? 'アカウント1' : account1Label.trim(),
    };
  }

  double estimateCostForPane(int paneIndex) {
    final modelId = effectiveModelIdForPane(paneIndex);
    final res = effectiveResolutionForPane(paneIndex);
    return GeminiImageModelPreset.estimateApproxUsdForModel(
      modelId: modelId,
      resolution: res,
    );
  }

  ({int paneCount, double totalUsd, bool hasUnknownCustomModel})
  estimateBatchCost(List<int> targetPanes) {
    final uniquePanes = <int>{...targetPanes};
    var total = 0.0;
    var hasUnknown = false;
    for (final pane in uniquePanes) {
      final modelId = effectiveModelIdForPane(pane);
      if (GeminiImageModelPreset.findByModelId(modelId) == null) {
        hasUnknown = true;
      } else {
        final cost = estimateCostForPane(pane);
        if (cost.isFinite && cost >= 0) {
          total += cost;
        }
      }
    }
    return (
      paneCount: uniquePanes.length,
      totalUsd: total.isFinite && total >= 0 ? total : 0.0,
      hasUnknownCustomModel: hasUnknown,
    );
  }

  AppSettings copyWith({
    WorkspaceMode? defaultMode,
    WebViewContentMode? defaultWebViewContentMode,
    PaneLayout? defaultLayout,
    String? aiStudioUrl,
    String? aiStudioImageUrl,
    String? geminiApiKey,
    String? apiModelId,
    String? customApiModelId,
    String? aspectRatio,
    UserAgentPreset? userAgentPreset,
    String? customUserAgent,
    bool? autoCaptureWebviewImages,
    SelectorConfig? selectorConfig,
    WebViewAccountMode? webViewAccountMode,
    List<int>? paneAccountAssignments,
    String? account1Label,
    String? account2Label,
    String? account3Label,
    String? account4Label,
    bool? broadcastStaggerEnabled,
    int? broadcastStaggerIntervalMs,
    bool? advancedMode,
    ImageResolution? imageResolution,
    ThinkingLevel? thinkingLevel,
    bool? headlessMode,
    List<PaneGenerationOverride?>? paneGenerationOverrides,
    bool? autoResizeReferenceImages,
    String? apiSystemInstruction,
    double? apiTemperature,
    bool clearApiTemperature = false,
    bool? promptOptimizationEnabled,
    String? promptOptimizationModelId,
  }) {
    return AppSettings(
      defaultMode: defaultMode ?? this.defaultMode,
      defaultWebViewContentMode:
          defaultWebViewContentMode ?? this.defaultWebViewContentMode,
      defaultLayout: defaultLayout ?? this.defaultLayout,
      aiStudioUrl: aiStudioUrl != null
          ? normalizeAiStudioUrl(aiStudioUrl)
          : this.aiStudioUrl,
      aiStudioImageUrl: aiStudioImageUrl != null
          ? normalizeAiStudioImageUrl(aiStudioImageUrl)
          : this.aiStudioImageUrl,
      geminiApiKey: geminiApiKey ?? this.geminiApiKey,
      apiModelId: apiModelId != null
          ? (() {
              final normalized = normalizeModelId(apiModelId);
              return isValidModelId(normalized)
                  ? normalized
                  : defaultApiModelId;
            })()
          : this.apiModelId,
      customApiModelId: customApiModelId ?? this.customApiModelId,
      aspectRatio: aspectRatio != null
          ? normalizeAspectRatio(aspectRatio)
          : this.aspectRatio,
      userAgentPreset: userAgentPreset ?? this.userAgentPreset,
      customUserAgent: customUserAgent ?? this.customUserAgent,
      autoCaptureWebviewImages:
          autoCaptureWebviewImages ?? this.autoCaptureWebviewImages,
      selectorConfig: selectorConfig ?? this.selectorConfig,
      webViewAccountMode: webViewAccountMode ?? this.webViewAccountMode,
      paneAccountAssignments: paneAccountAssignments != null
          ? normalizePaneAccountAssignments(paneAccountAssignments)
          : this.paneAccountAssignments,
      account1Label: account1Label != null
          ? normalizeAccountLabel(account1Label)
          : this.account1Label,
      account2Label: account2Label != null
          ? normalizeAccountLabel(account2Label)
          : this.account2Label,
      account3Label: account3Label != null
          ? normalizeAccountLabel(account3Label)
          : this.account3Label,
      account4Label: account4Label != null
          ? normalizeAccountLabel(account4Label)
          : this.account4Label,
      broadcastStaggerEnabled:
          broadcastStaggerEnabled ?? this.broadcastStaggerEnabled,
      broadcastStaggerIntervalMs: normalizeBroadcastStaggerIntervalMs(
        broadcastStaggerIntervalMs ?? this.broadcastStaggerIntervalMs,
      ),
      advancedMode: advancedMode ?? this.advancedMode,
      imageResolution: imageResolution ?? this.imageResolution,
      thinkingLevel: thinkingLevel ?? this.thinkingLevel,
      headlessMode: headlessMode ?? this.headlessMode,
      paneGenerationOverrides: paneGenerationOverrides != null
          ? normalizePaneGenerationOverrides(paneGenerationOverrides)
          : this.paneGenerationOverrides,
      autoResizeReferenceImages:
          autoResizeReferenceImages ?? this.autoResizeReferenceImages,
      apiSystemInstruction: apiSystemInstruction != null
          ? normalizeApiSystemInstruction(apiSystemInstruction)
          : this.apiSystemInstruction,
      apiTemperature: clearApiTemperature
          ? null
          : normalizeApiTemperature(apiTemperature ?? this.apiTemperature),
      promptOptimizationEnabled:
          promptOptimizationEnabled ?? this.promptOptimizationEnabled,
      promptOptimizationModelId: normalizePromptOptimizationModelId(
        promptOptimizationModelId ?? this.promptOptimizationModelId,
      ),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is AppSettings &&
        defaultMode == other.defaultMode &&
        defaultWebViewContentMode == other.defaultWebViewContentMode &&
        defaultLayout == other.defaultLayout &&
        aiStudioUrl == other.aiStudioUrl &&
        aiStudioImageUrl == other.aiStudioImageUrl &&
        geminiApiKey == other.geminiApiKey &&
        apiModelId == other.apiModelId &&
        customApiModelId == other.customApiModelId &&
        aspectRatio == other.aspectRatio &&
        userAgentPreset == other.userAgentPreset &&
        customUserAgent == other.customUserAgent &&
        autoCaptureWebviewImages == other.autoCaptureWebviewImages &&
        selectorConfig == other.selectorConfig &&
        webViewAccountMode == other.webViewAccountMode &&
        listEquals(paneAccountAssignments, other.paneAccountAssignments) &&
        account1Label == other.account1Label &&
        account2Label == other.account2Label &&
        account3Label == other.account3Label &&
        account4Label == other.account4Label &&
        broadcastStaggerEnabled == other.broadcastStaggerEnabled &&
        broadcastStaggerIntervalMs == other.broadcastStaggerIntervalMs &&
        advancedMode == other.advancedMode &&
        imageResolution == other.imageResolution &&
        thinkingLevel == other.thinkingLevel &&
        headlessMode == other.headlessMode &&
        listEquals(paneGenerationOverrides, other.paneGenerationOverrides) &&
        autoResizeReferenceImages == other.autoResizeReferenceImages &&
        apiSystemInstruction == other.apiSystemInstruction &&
        apiTemperature == other.apiTemperature &&
        promptOptimizationEnabled == other.promptOptimizationEnabled &&
        promptOptimizationModelId == other.promptOptimizationModelId;
  }

  @override
  int get hashCode => Object.hashAll([
    defaultMode,
    defaultWebViewContentMode,
    defaultLayout,
    aiStudioUrl,
    aiStudioImageUrl,
    geminiApiKey,
    apiModelId,
    customApiModelId,
    aspectRatio,
    userAgentPreset,
    customUserAgent,
    autoCaptureWebviewImages,
    selectorConfig,
    webViewAccountMode,
    Object.hashAll(paneAccountAssignments),
    account1Label,
    account2Label,
    account3Label,
    account4Label,
    broadcastStaggerEnabled,
    broadcastStaggerIntervalMs,
    advancedMode,
    imageResolution,
    thinkingLevel,
    headlessMode,
    Object.hashAll(paneGenerationOverrides),
    autoResizeReferenceImages,
    apiSystemInstruction,
    apiTemperature,
    promptOptimizationEnabled,
    promptOptimizationModelId,
  ]);
}
