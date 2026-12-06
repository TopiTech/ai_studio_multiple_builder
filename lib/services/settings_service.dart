import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_settings.dart';

class SettingsService {
  static const _kDefaultMode = 'default_mode';
  static const _kDefaultLayout = 'default_layout';
  static const _kAiStudioUrl = 'ai_studio_url';
  static const _kGeminiApiKey = 'gemini_api_key';
  static const _kApiModelId = 'api_model_id';
  static const _kCustomApiModelId = 'custom_api_model_id';
  static const _kAspectRatio = 'aspect_ratio';
  static const _kUserAgentPreset = 'user_agent_preset';
  static const _kCustomUserAgent = 'custom_user_agent';
  static const _kAutoCapture = 'auto_capture_webview_images';
  static const _kSelectorJson = 'selector_config_json';

  Future<AppSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    SelectorConfig selectorConfig = SelectorConfig.defaults;
    final rawJson = prefs.getString(_kSelectorJson);
    if (rawJson != null && rawJson.trim().isNotEmpty) {
      try {
        selectorConfig = SelectorConfig.tryParseJson(rawJson);
      } catch (_) {
        selectorConfig = SelectorConfig.defaults;
      }
    }

    return AppSettings(
      defaultMode: WorkspaceMode.values.firstWhere(
        (e) => e.name == prefs.getString(_kDefaultMode),
        orElse: () => WorkspaceMode.webview,
      ),
      defaultLayout: PaneLayout.values.firstWhere(
        (e) => e.name == prefs.getString(_kDefaultLayout),
        orElse: () => PaneLayout.quad,
      ),
      aiStudioUrl:
          prefs.getString(_kAiStudioUrl) ??
          'https://aistudio.google.com/prompts/new_chat',
      geminiApiKey: prefs.getString(_kGeminiApiKey) ?? '',
      apiModelId: prefs.getString(_kApiModelId) ?? 'gemini-nano-banana-2.1',
      customApiModelId: prefs.getString(_kCustomApiModelId) ?? '',
      aspectRatio: prefs.getString(_kAspectRatio) ?? '1:1',
      userAgentPreset: UserAgentPreset.values.firstWhere(
        (e) => e.name == prefs.getString(_kUserAgentPreset),
        orElse: () => UserAgentPreset.desktopChrome,
      ),
      customUserAgent: prefs.getString(_kCustomUserAgent) ?? '',
      autoCaptureWebviewImages: prefs.getBool(_kAutoCapture) ?? true,
      selectorConfig: selectorConfig,
    );
  }

  Future<void> save(AppSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setString(_kDefaultMode, settings.defaultMode.name),
      prefs.setString(_kDefaultLayout, settings.defaultLayout.name),
      prefs.setString(_kAiStudioUrl, settings.aiStudioUrl),
      prefs.setString(_kGeminiApiKey, settings.geminiApiKey),
      prefs.setString(_kApiModelId, settings.apiModelId),
      prefs.setString(_kCustomApiModelId, settings.customApiModelId),
      prefs.setString(_kAspectRatio, settings.aspectRatio),
      prefs.setString(_kUserAgentPreset, settings.userAgentPreset.name),
      prefs.setString(_kCustomUserAgent, settings.customUserAgent),
      prefs.setBool(_kAutoCapture, settings.autoCaptureWebviewImages),
      prefs.setString(_kSelectorJson, settings.selectorConfig.toPrettyJson()),
    ]);
  }
}
