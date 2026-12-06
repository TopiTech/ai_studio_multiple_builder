import 'dart:io';

import 'package:flutter/foundation.dart';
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
  static const _kWebViewAccountMode = 'webview_account_mode';
  static const _kPaneAccountAssignments = 'pane_account_assignments';
  static const _kAccount1Label = 'account1_label';
  static const _kAccount2Label = 'account2_label';
  static const _kBroadcastStaggerEnabled = 'broadcast_stagger_enabled';
  static const _kBroadcastStaggerIntervalMs = 'broadcast_stagger_interval_ms';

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

    final defaultUaPreset = (!kIsWeb && Platform.isWindows)
        ? UserAgentPreset.systemDefault
        : UserAgentPreset.desktopChrome;

    return AppSettings(
      defaultMode: WorkspaceMode.values.firstWhere(
        (e) => e.name == prefs.getString(_kDefaultMode),
        orElse: () => WorkspaceMode.webview,
      ),
      defaultLayout: PaneLayout.values.firstWhere(
        (e) => e.name == prefs.getString(_kDefaultLayout),
        orElse: () => PaneLayout.quad,
      ),
      aiStudioUrl: AppSettings.normalizeAiStudioUrl(
        prefs.getString(_kAiStudioUrl),
      ),
      geminiApiKey: prefs.getString(_kGeminiApiKey) ?? '',
      apiModelId: prefs.getString(_kApiModelId) ?? 'gemini-nano-banana-2.1',
      customApiModelId: prefs.getString(_kCustomApiModelId) ?? '',
      aspectRatio: prefs.getString(_kAspectRatio) ?? '1:1',
      userAgentPreset: UserAgentPreset.values.firstWhere(
        (e) => e.name == prefs.getString(_kUserAgentPreset),
        orElse: () => defaultUaPreset,
      ),
      customUserAgent: prefs.getString(_kCustomUserAgent) ?? '',
      autoCaptureWebviewImages: prefs.getBool(_kAutoCapture) ?? true,
      selectorConfig: selectorConfig,
      webViewAccountMode: WebViewAccountMode.values.firstWhere(
        (e) => e.name == prefs.getString(_kWebViewAccountMode),
        orElse: () => WebViewAccountMode.single,
      ),
      paneAccountAssignments: _parsePaneAssignments(
        prefs.getString(_kPaneAccountAssignments),
      ),
      account1Label: prefs.getString(_kAccount1Label) ?? 'アカウント1',
      account2Label: prefs.getString(_kAccount2Label) ?? 'アカウント2',
      broadcastStaggerEnabled: prefs.getBool(_kBroadcastStaggerEnabled) ?? false,
      broadcastStaggerIntervalMs: AppSettings.normalizeBroadcastStaggerIntervalMs(
        prefs.getInt(_kBroadcastStaggerIntervalMs) ??
            AppSettings.defaultBroadcastStaggerIntervalMs,
      ),
    );
  }

  Future<void> save(AppSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setString(_kDefaultMode, settings.defaultMode.name),
      prefs.setString(_kDefaultLayout, settings.defaultLayout.name),
      prefs.setString(
        _kAiStudioUrl,
        AppSettings.normalizeAiStudioUrl(settings.aiStudioUrl),
      ),
      prefs.setString(_kGeminiApiKey, settings.geminiApiKey),
      prefs.setString(_kApiModelId, settings.apiModelId),
      prefs.setString(_kCustomApiModelId, settings.customApiModelId),
      prefs.setString(_kAspectRatio, settings.aspectRatio),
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
    ]);
  }
}
