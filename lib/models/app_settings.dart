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

enum WebViewAccountMode {
  single('1アカウント', '全画面で1つのアカウントを共有'),
  dual('2アカウント', '2つのアカウントに同時ログイン');

  const WebViewAccountMode(this.label, this.description);
  final String label;
  final String description;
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
            '(KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36',
      UserAgentPreset.androidChrome =>
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/143.0.0.0 Mobile Safari/537.36',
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

    int parseIntClamped(String key, int fallback, int min, int max) {
      final raw = json[key];
      if (raw is num && raw.isFinite) {
        return raw.round().clamp(min, max);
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
  static const String defaultAiStudioUrl =
      'https://aistudio.google.com/prompts/new_chat';
  static const List<int> defaultPaneAccountAssignments = [0, 1, 0, 1];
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

  static int normalizeBroadcastStaggerIntervalMs(int raw) {
    return raw.clamp(minBroadcastStaggerIntervalMs, maxBroadcastStaggerIntervalMs);
  }

  static String formatBroadcastStaggerLabel(int ms) {
    if (ms % 1000 == 0) {
      return '${ms ~/ 1000}秒';
    }
    return '${(ms / 1000).toStringAsFixed(1)}秒';
  }

  static bool isValidAiStudioUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    return (scheme == 'https' || scheme == 'http') && uri.host.isNotEmpty;
  }

  static String normalizeAiStudioUrl(String? raw) {
    if (raw == null || !isValidAiStudioUrl(raw)) {
      return defaultAiStudioUrl;
    }
    return raw.trim();
  }

  static List<int> normalizePaneAccountAssignments(List<int> raw) {
    return List<int>.generate(
      4,
      (i) => i < raw.length
          ? raw[i].clamp(0, 1)
          : defaultPaneAccountAssignments[i],
      growable: false,
    );
  }

  const AppSettings({
    this.defaultMode = WorkspaceMode.webview,
    this.defaultLayout = PaneLayout.quad,
    this.aiStudioUrl = defaultAiStudioUrl,
    this.geminiApiKey = '',
    this.apiModelId = 'gemini-nano-banana-2.1',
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
    this.broadcastStaggerEnabled = false,
    this.broadcastStaggerIntervalMs = defaultBroadcastStaggerIntervalMs,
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
  final WebViewAccountMode webViewAccountMode;
  final List<int> paneAccountAssignments;
  final String account1Label;
  final String account2Label;
  final bool broadcastStaggerEnabled;
  final int broadcastStaggerIntervalMs;

  String get effectiveApiModelId => customApiModelId.trim().isNotEmpty
      ? customApiModelId.trim()
      : apiModelId;

  String? get effectiveUserAgent => userAgentPreset.resolve(customUserAgent);

  int accountIndexForPane(int paneIndex) {
    if (webViewAccountMode == WebViewAccountMode.single) return 0;
    if (paneIndex < 0 || paneIndex >= paneAccountAssignments.length) return 0;
    return paneAccountAssignments[paneIndex].clamp(0, 1);
  }

  String accountLabel(int accountIndex) {
    if (accountIndex == 1) {
      final trimmed = account2Label.trim();
      return trimmed.isEmpty ? 'アカウント2' : trimmed;
    }
    final trimmed = account1Label.trim();
    return trimmed.isEmpty ? 'アカウント1' : trimmed;
  }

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
    WebViewAccountMode? webViewAccountMode,
    List<int>? paneAccountAssignments,
    String? account1Label,
    String? account2Label,
    bool? broadcastStaggerEnabled,
    int? broadcastStaggerIntervalMs,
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
      webViewAccountMode: webViewAccountMode ?? this.webViewAccountMode,
      paneAccountAssignments: paneAccountAssignments ?? this.paneAccountAssignments,
      account1Label: account1Label ?? this.account1Label,
      account2Label: account2Label ?? this.account2Label,
      broadcastStaggerEnabled:
          broadcastStaggerEnabled ?? this.broadcastStaggerEnabled,
      broadcastStaggerIntervalMs: normalizeBroadcastStaggerIntervalMs(
        broadcastStaggerIntervalMs ?? this.broadcastStaggerIntervalMs,
      ),
    );
  }
}
