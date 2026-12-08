import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_settings.dart';

class SettingsService {
  static const _kDefaultMode = 'default_mode';
  static const _kDefaultWebViewContentMode = 'default_webview_content_mode';
  static const _kDefaultLayout = 'default_layout';
  static const _kAiStudioUrl = 'ai_studio_url';
  static const _kAiStudioImageUrl = 'ai_studio_image_url';
  static const _kGeminiApiKey = 'gemini_api_key';
  static const _kApiModelId = 'api_model_id';
  static const _kCustomApiModelId = 'custom_api_model_id';
  static const _kAspectRatio = 'aspect_ratio';
  static const _kUserAgentPreset = 'user_agent_preset';
  static const _kCustomUserAgent = 'custom_user_agent';
  static const _kAutoCapture = 'auto_capture_webview_images';
  static const _kSelectorJson = 'selector_config_json';
  static const _kWebViewAccountMode = 'webview_account_mode';
  static const _kPaneAccountAssignments = 'pane_account_assignments';
  static const _kAccount1Label = 'account1_label';
  static const _kAccount2Label = 'account2_label';
  static const _kBroadcastStaggerEnabled = 'broadcast_stagger_enabled';
  static const _kBroadcastStaggerIntervalMs = 'broadcast_stagger_interval_ms';
  static const _kAdvancedMode = 'advanced_mode';
  static const _kImageResolution = 'image_resolution';
  static const _kThinkingLevel = 'thinking_level';
  static const _kHeadlessMode = 'headless_mode';

  List<int> _parsePaneAssignments(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return AppSettings.defaultPaneAccountAssignments;
    }
    final parts = raw.split(',').map((e) => int.tryParse(e.trim())).toList();
    if (parts.length != 4 || parts.any((e) => e == null)) {
      return AppSettings.defaultPaneAccountAssignments;
    }
    return parts.map((e) => e!.clamp(0, 1)).toList();
  }

  String? _safeGetString(SharedPreferences prefs, String key) {
    final value = prefs.get(key);
    return value is String ? value : null;
  }

  bool? _safeGetBool(SharedPreferences prefs, String key) {
    final value = prefs.get(key);
    return value is bool ? value : null;
  }

  int? _safeGetInt(SharedPreferences prefs, String key) {
    final value = prefs.get(key);
    return value is int ? value : null;
  }

  Future<AppSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    SelectorConfig selectorConfig = SelectorConfig.defaults;
    final rawJson = _safeGetString(prefs, _kSelectorJson);
    if (rawJson != null && rawJson.trim().isNotEmpty) {
      try {
        selectorConfig = SelectorConfig.tryParseJson(rawJson);
      } catch (_) {
        selectorConfig = SelectorConfig.defaults;
      }
    }

    final defaultUaPreset = (!kIsWeb && Platform.isWindows)
        ? UserAgentPreset.systemDefault
        : UserAgentPreset.desktopChrome;

    final rawModelId = _safeGetString(prefs, _kApiModelId) ?? '';
    final normalizedModelId = AppSettings.normalizeModelId(rawModelId);
    final safeModelId = AppSettings.isValidModelId(normalizedModelId)
        ? normalizedModelId
        : AppSettings.defaultApiModelId;
    final rawCustomModelId = _safeGetString(prefs, _kCustomApiModelId) ?? '';
    final normalizedCustomModelId = AppSettings.normalizeModelId(
      rawCustomModelId,
    );
    final safeCustomModelId =
        AppSettings.isValidModelId(normalizedCustomModelId)
        ? normalizedCustomModelId
        : '';

    return AppSettings(
      defaultMode: WorkspaceMode.values.firstWhere(
        (e) => e.name == _safeGetString(prefs, _kDefaultMode),
        orElse: () => WorkspaceMode.webview,
      ),
      defaultWebViewContentMode: WebViewContentMode.values.firstWhere(
        (e) => e.name == _safeGetString(prefs, _kDefaultWebViewContentMode),
        orElse: () => WebViewContentMode.text,
      ),
      defaultLayout: PaneLayout.values.firstWhere(
        (e) => e.name == _safeGetString(prefs, _kDefaultLayout),
        orElse: () => PaneLayout.quad,
      ),
      aiStudioUrl: AppSettings.normalizeAiStudioUrl(
        _safeGetString(prefs, _kAiStudioUrl),
      ),
      aiStudioImageUrl: AppSettings.normalizeAiStudioImageUrl(
        _safeGetString(prefs, _kAiStudioImageUrl),
      ),
      geminiApiKey: _safeGetString(prefs, _kGeminiApiKey) ?? '',
      apiModelId: safeModelId,
      customApiModelId: safeCustomModelId,
      aspectRatio: AppSettings.normalizeAspectRatio(
        _safeGetString(prefs, _kAspectRatio),
      ),
      userAgentPreset: UserAgentPreset.values.firstWhere(
        (e) => e.name == _safeGetString(prefs, _kUserAgentPreset),
        orElse: () => defaultUaPreset,
      ),
      customUserAgent: _safeGetString(prefs, _kCustomUserAgent) ?? '',
      autoCaptureWebviewImages: _safeGetBool(prefs, _kAutoCapture) ?? true,
      selectorConfig: selectorConfig,
      webViewAccountMode: WebViewAccountMode.values.firstWhere(
        (e) => e.name == _safeGetString(prefs, _kWebViewAccountMode),
        orElse: () => WebViewAccountMode.single,
      ),
      paneAccountAssignments: _parsePaneAssignments(
        _safeGetString(prefs, _kPaneAccountAssignments),
      ),
      account1Label: _safeGetString(prefs, _kAccount1Label) ?? 'アカウント1',
      account2Label: _safeGetString(prefs, _kAccount2Label) ?? 'アカウント2',
      broadcastStaggerEnabled:
          _safeGetBool(prefs, _kBroadcastStaggerEnabled) ?? false,
      broadcastStaggerIntervalMs: AppSettings.normalizeBroadcastStaggerIntervalMs(
        _safeGetInt(prefs, _kBroadcastStaggerIntervalMs) ??
            AppSettings.defaultBroadcastStaggerIntervalMs,
      ),
      advancedMode: _safeGetBool(prefs, _kAdvancedMode) ?? false,
      imageResolution: ImageResolution.fromApiValue(
        _safeGetString(prefs, _kImageResolution),
      ),
      thinkingLevel: ThinkingLevel.fromApiValue(
        _safeGetString(prefs, _kThinkingLevel),
      ),
      headlessMode: _safeGetBool(prefs, _kHeadlessMode) ?? false,
    );
  }

  Future<void> save(AppSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    final normalizedModelId = AppSettings.normalizeModelId(settings.apiModelId);
    final safeModelId = AppSettings.isValidModelId(normalizedModelId)
        ? normalizedModelId
        : AppSettings.defaultApiModelId;
    final normalizedCustomModelId = AppSettings.normalizeModelId(
      settings.customApiModelId,
    );
    final safeCustomModelId =
        AppSettings.isValidModelId(normalizedCustomModelId)
        ? normalizedCustomModelId
        : '';
    final writeResults = await Future.wait([
      prefs.setString(_kDefaultMode, settings.defaultMode.name),
      prefs.setString(
        _kDefaultWebViewContentMode,
        settings.defaultWebViewContentMode.name,
      ),
      prefs.setString(_kDefaultLayout, settings.defaultLayout.name),
      prefs.setString(
        _kAiStudioUrl,
        AppSettings.normalizeAiStudioUrl(settings.aiStudioUrl),
      ),
      prefs.setString(
        _kAiStudioImageUrl,
        AppSettings.normalizeAiStudioImageUrl(settings.aiStudioImageUrl),
      ),
      prefs.setString(_kGeminiApiKey, settings.geminiApiKey),
      prefs.setString(_kApiModelId, safeModelId),
      prefs.setString(_kCustomApiModelId, safeCustomModelId),
      prefs.setString(
        _kAspectRatio,
        AppSettings.normalizeAspectRatio(settings.aspectRatio),
      ),
      prefs.setString(_kUserAgentPreset, settings.userAgentPreset.name),
      prefs.setString(_kCustomUserAgent, settings.customUserAgent),
      prefs.setBool(_kAutoCapture, settings.autoCaptureWebviewImages),
      prefs.setString(_kSelectorJson, settings.selectorConfig.toPrettyJson()),
      prefs.setString(_kWebViewAccountMode, settings.webViewAccountMode.name),
      prefs.setString(
        _kPaneAccountAssignments,
        AppSettings.normalizePaneAccountAssignments(
          settings.paneAccountAssignments,
        ).join(','),
      ),
      prefs.setString(_kAccount1Label, settings.account1Label),
      prefs.setString(_kAccount2Label, settings.account2Label),
      prefs.setBool(
        _kBroadcastStaggerEnabled,
        settings.broadcastStaggerEnabled,
      ),
      prefs.setInt(
        _kBroadcastStaggerIntervalMs,
        AppSettings.normalizeBroadcastStaggerIntervalMs(
          settings.broadcastStaggerIntervalMs,
        ),
      ),
      prefs.setBool(_kAdvancedMode, settings.advancedMode),
      prefs.setString(_kImageResolution, settings.imageResolution.apiValue),
      prefs.setString(_kThinkingLevel, settings.thinkingLevel.apiValue),
      prefs.setBool(_kHeadlessMode, settings.headlessMode),
    ]);
    if (writeResults.any((saved) => !saved)) {
      throw StateError('設定の一部を永続化できませんでした。');
    }
  }
}
