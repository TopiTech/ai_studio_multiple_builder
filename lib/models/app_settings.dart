import 'dart:convert';

enum WorkspaceMode {
  webview,
  api;

  String get label => switch (this) {
    WorkspaceMode.webview => 'AI Studio (WebView)',
    WorkspaceMode.api => 'Gemini API (有料)',
  };
}

enum PaneLayout {
  single(1, '1画面'),
  dual(2, '2画面'),
  quad(4, '4画面');

  const PaneLayout(this.count, this.label);
  final int count;
  final String label;
}

enum UserAgentPreset {
  systemDefault('デフォルト'),
  desktopChrome('Desktop Chrome (ログイン回避試行)'),
  androidChrome('Android Chrome (ログイン回避試行)'),
  custom('カスタム');

  const UserAgentPreset(this.label);
  final String label;

  String? resolve(String customUserAgent) {
    return switch (this) {
      UserAgentPreset.systemDefault => null,
      UserAgentPreset.desktopChrome =>
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
      UserAgentPreset.androidChrome =>
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
      UserAgentPreset.custom =>
        customUserAgent.trim().isEmpty ? null : customUserAgent.trim(),
    };
  }
}

class GeminiImageModelPreset {
  const GeminiImageModelPreset({
    required this.id,
    required this.displayName,
    required this.description,
    required this.approxUsdPer1kImage,
  });

  final String id;
  final String displayName;
  final String description;
  final double approxUsdPer1kImage;

  static const List<GeminiImageModelPreset> presets = [
    GeminiImageModelPreset(
      id: 'gemini-nano-banana-2.1',
      displayName: 'Nano Banana 2.1 (推奨)',
      description: '最新・高効率の画像生成/編集モデル（参照画像最大14枚）',
      approxUsdPer1kImage: 0.0336,
    ),
    GeminiImageModelPreset(
      id: 'gemini-3-pro-image',
      displayName: 'Nano Banana Pro (4K対応)',
      description: '高精度な推論・文字描画向けの上位モデル',
      approxUsdPer1kImage: 0.134,
    ),
    GeminiImageModelPreset(
      id: 'gemini-3.1-flash-image',
      displayName: 'Nano Banana 2 (Flash Image)',
      description: '前世代の高効率マルチモーダル画像生成モデル',
      approxUsdPer1kImage: 0.067,
    ),
    GeminiImageModelPreset(
      id: 'gemini-2.5-flash-image',
      displayName: 'Gemini 2.5 Flash Image',
      description: '互換用途の旧世代画像生成モデル',
      approxUsdPer1kImage: 0.039,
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
  });

  final List<String> promptInputSelectors;
  final List<String> submitButtonSelectors;
  final List<String> fileInputSelectors;
  final List<String> dropTargetSelectors;
  final List<String> generatedImageSelectors;
  final int minImageDimension;
  final int submitDelayMs;

  static const SelectorConfig defaults = SelectorConfig(
    promptInputSelectors: [
      'textarea[aria-label*="prompt" i]',
      'textarea[placeholder*="Type something" i]',
      'textarea[placeholder*="prompt" i]',
      'ms-autosize-textarea textarea',
      'div[contenteditable="true"][role="textbox"]',
      'textarea',
    ],
    submitButtonSelectors: [
      'button[aria-label="Run" i]',
      'button[aria-label*="Run" i]',
      'button.run-button',
      'run-button button',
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
  );

  Map<String, dynamic> toJson() => {
    'promptInputSelectors': promptInputSelectors,
    'submitButtonSelectors': submitButtonSelectors,
    'fileInputSelectors': fileInputSelectors,
    'dropTargetSelectors': dropTargetSelectors,
    'generatedImageSelectors': generatedImageSelectors,
    'minImageDimension': minImageDimension,
    'submitDelayMs': submitDelayMs,
  };

  String toPrettyJson() => const JsonEncoder.withIndent('  ').convert(toJson());

  factory SelectorConfig.fromJson(Map<String, dynamic> json) {
    List<String> parseList(String key, List<String> fallback) {
      final raw = json[key];
      if (raw is List) {
        final items = raw
            .whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
        if (items.isNotEmpty) return items;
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
      minImageDimension: (json['minImageDimension'] is int)
          ? (json['minImageDimension'] as int).clamp(32, 4096)
          : defaults.minImageDimension,
      submitDelayMs: (json['submitDelayMs'] is int)
          ? (json['submitDelayMs'] as int).clamp(100, 5000)
          : defaults.submitDelayMs,
    );
  }

  static SelectorConfig tryParseJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Root JSON must be an object');
    }
    return SelectorConfig.fromJson(decoded);
  }
}

class AppSettings {
  const AppSettings({
    this.defaultMode = WorkspaceMode.webview,
    this.defaultLayout = PaneLayout.quad,
    this.aiStudioUrl = 'https://aistudio.google.com/prompts/new_chat',
    this.geminiApiKey = '',
    this.apiModelId = 'gemini-nano-banana-2.1',
    this.customApiModelId = '',
    this.aspectRatio = '1:1',
    this.userAgentPreset = UserAgentPreset.desktopChrome,
    this.customUserAgent = '',
    this.autoCaptureWebviewImages = true,
    this.selectorConfig = SelectorConfig.defaults,
  });

  final WorkspaceMode defaultMode;
  final PaneLayout defaultLayout;
  final String aiStudioUrl;
  final String geminiApiKey;
  final String apiModelId;
  final String customApiModelId;
  final String aspectRatio;
  final UserAgentPreset userAgentPreset;
  final String customUserAgent;
  final bool autoCaptureWebviewImages;
  final SelectorConfig selectorConfig;

  String get effectiveApiModelId => customApiModelId.trim().isNotEmpty
      ? customApiModelId.trim()
      : apiModelId;

  String? get effectiveUserAgent => userAgentPreset.resolve(customUserAgent);

  AppSettings copyWith({
    WorkspaceMode? defaultMode,
    PaneLayout? defaultLayout,
    String? aiStudioUrl,
    String? geminiApiKey,
    String? apiModelId,
    String? customApiModelId,
    String? aspectRatio,
    UserAgentPreset? userAgentPreset,
    String? customUserAgent,
    bool? autoCaptureWebviewImages,
    SelectorConfig? selectorConfig,
  }) {
    return AppSettings(
      defaultMode: defaultMode ?? this.defaultMode,
      defaultLayout: defaultLayout ?? this.defaultLayout,
      aiStudioUrl: aiStudioUrl ?? this.aiStudioUrl,
      geminiApiKey: geminiApiKey ?? this.geminiApiKey,
      apiModelId: apiModelId ?? this.apiModelId,
      customApiModelId: customApiModelId ?? this.customApiModelId,
      aspectRatio: aspectRatio ?? this.aspectRatio,
      userAgentPreset: userAgentPreset ?? this.userAgentPreset,
      customUserAgent: customUserAgent ?? this.customUserAgent,
      autoCaptureWebviewImages:
          autoCaptureWebviewImages ?? this.autoCaptureWebviewImages,
      selectorConfig: selectorConfig ?? this.selectorConfig,
    );
  }
}
