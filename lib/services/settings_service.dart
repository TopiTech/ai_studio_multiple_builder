import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_settings.dart';

abstract interface class SecureStorage {
  Future<String?> read({required String key});
  Future<void> write({required String key, required String? value});
  Future<void> delete({required String key});
}

class FlutterSecureStorageAdapter implements SecureStorage {
  const FlutterSecureStorageAdapter({
    this.storage = const FlutterSecureStorage(),
  });

  final FlutterSecureStorage storage;

  @override
  Future<String?> read({required String key}) => storage.read(key: key);

  @override
  Future<void> write({required String key, required String? value}) =>
      storage.write(key: key, value: value);

  @override
  Future<void> delete({required String key}) => storage.delete(key: key);
}

class InMemorySecureStorage implements SecureStorage {
  InMemorySecureStorage([Map<String, String>? initialValues])
    : _store = Map<String, String>.from(initialValues ?? const {});

  final Map<String, String> _store;

  Map<String, String> get values => Map<String, String>.unmodifiable(_store);

  @override
  Future<String?> read({required String key}) async => _store[key];

  @override
  Future<void> write({required String key, required String? value}) async {
    if (value == null) {
      _store.remove(key);
    } else {
      _store[key] = value;
    }
  }

  @override
  Future<void> delete({required String key}) async {
    _store.remove(key);
  }
}

class SettingsService {
  SettingsService({SecureStorage? secureStorage})
    : _secureStorage =
          secureStorage ??
          ((!kReleaseMode &&
                  !kIsWeb &&
                  Platform.environment.containsKey('FLUTTER_TEST'))
              ? InMemorySecureStorage()
              : const FlutterSecureStorageAdapter());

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
  static const _kAccount3Label = 'account3_label';
  static const _kAccount4Label = 'account4_label';
  static const _kBroadcastStaggerEnabled = 'broadcast_stagger_enabled';
  static const _kBroadcastStaggerIntervalMs = 'broadcast_stagger_interval_ms';
  static const _kAdvancedMode = 'advanced_mode';
  static const _kImageResolution = 'image_resolution';
  static const _kThinkingLevel = 'thinking_level';
  static const _kHeadlessMode = 'headless_mode';
  static const _kPaneGenerationOverrides = 'pane_generation_overrides_json';
  static const _kAutoResizeReferenceImages = 'auto_resize_reference_images';
  static const _kApiSystemInstruction = 'api_system_instruction';
  static const _kApiTemperature = 'api_temperature';
  static const _kPromptOptimizationEnabled = 'prompt_optimization_enabled';
  static const _kPromptOptimizationModelId =
      'prompt_optimization_model_id';

  static const int _maxAccountLabelLength = 64;
  static const int _maxApiSystemInstructionLength = 16000;

  final SecureStorage _secureStorage;
  Future<void>? _opTail;
  bool _lastSecureReadFailed = false;

  Future<T> _enqueueOp<T>(Future<T> Function() action) {
    final prev = _opTail;
    final next = prev == null
        ? action()
        : prev.catchError((_) {}).then((_) => action());
    final tail = next.then((_) {}, onError: (_) {});
    _opTail = tail;
    unawaited(
      tail.whenComplete(() {
        if (identical(_opTail, tail)) {
          _opTail = null;
        }
      }),
    );
    return next;
  }

  static String _truncateSafely(String value, int maxCodeUnits) {
    if (value.length <= maxCodeUnits) return value;
    var end = maxCodeUnits;
    if (end > 0) {
      final last = value.codeUnitAt(end - 1);
      if (last >= 0xD800 && last <= 0xDBFF) {
        end--;
      }
    }
    return value.substring(0, end);
  }

  static bool _prefValuesEqual(Object? a, Object? b) {
    if (a == null && b == null) return true;
    if (a == null || b == null) return false;
    if (a.runtimeType != b.runtimeType) return false;
    if (a is List<String> && b is List<String>) {
      return listEquals(a, b);
    }
    if (a is double && b is double) {
      if (a.isNaN && b.isNaN) return true;
      return a == b;
    }
    return a == b;
  }

  List<int> _parsePaneAssignments(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return AppSettings.defaultPaneAccountAssignments;
    }
    final parts = raw.split(',').map((e) => int.tryParse(e.trim())).toList();
    if (parts.length != 4 || parts.any((e) => e == null)) {
      return AppSettings.defaultPaneAccountAssignments;
    }
    return AppSettings.normalizePaneAccountAssignments(parts.cast<int>());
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

  Future<String> _loadAndMigrateApiKey(SharedPreferences prefs) async {
    String? secureApiKey;
    var readSucceeded = false;
    try {
      secureApiKey = await _secureStorage.read(key: _kGeminiApiKey);
      readSucceeded = true;
      _lastSecureReadFailed = false;
    } catch (e) {
      _lastSecureReadFailed = true;
      // 例外メッセージに secure storage の内部情報やキーが含まれ得るため、
      // API キー関連の例外本文はログに出力しない。
      debugPrint(
        'SettingsService: failed to read secure API key '
        '(${e.runtimeType})',
      );
    }

    final legacyApiKey = _safeGetString(prefs, _kGeminiApiKey);
    final trimmedLegacy = legacyApiKey?.trim() ?? '';
    if (!readSucceeded) {
      // キーリングのロック等の一時的な読み取り失敗時は、
      // 既存の安全な保存値を旧値で上書きしたり削除したりしない。
      return trimmedLegacy;
    }

    if ((secureApiKey == null || secureApiKey.trim().isEmpty) &&
        trimmedLegacy.isNotEmpty) {
      try {
        await _secureStorage.write(key: _kGeminiApiKey, value: trimmedLegacy);
        final removed = await prefs.remove(_kGeminiApiKey);
        if (!removed) {
          debugPrint(
            'SettingsService: failed to remove migrated legacy API key',
          );
        }
      } catch (e) {
        // 例外メッセージに平文キーやストレージ内部情報が含まれ得るため、
        // API キー関連の例外本文はログに出力しない。
        debugPrint(
          'SettingsService: failed to migrate API key '
          '(${e.runtimeType})',
        );
      }
      return trimmedLegacy;
    }

    if (prefs.containsKey(_kGeminiApiKey)) {
      try {
        final removed = await prefs.remove(_kGeminiApiKey);
        if (!removed) {
          debugPrint(
            'SettingsService: failed to remove residual legacy API key',
          );
        }
      } catch (e) {
        // 例外メッセージにストレージ内部情報やキーが含まれ得るため本文は出力しない。
        debugPrint(
          'SettingsService: failed to remove residual legacy API key '
          '(${e.runtimeType})',
        );
      }
    }
    return secureApiKey?.trim() ?? '';
  }

  Future<AppSettings> load() {
    return _enqueueOp(_loadSerialized);
  }

  Future<AppSettings> _loadSerialized() async {
    final prefs = await SharedPreferences.getInstance();
    final geminiApiKey = await _loadAndMigrateApiKey(prefs);

    SelectorConfig selectorConfig = SelectorConfig.defaults;
    final rawJson = _safeGetString(prefs, _kSelectorJson);
    if (rawJson != null && rawJson.trim().isNotEmpty) {
      try {
        selectorConfig = SelectorConfig.tryParseJson(rawJson);
      } catch (e) {
        debugPrint(
          'SettingsService: failed to parse selector_config_json '
          '(${e.runtimeType})',
        );
        selectorConfig = SelectorConfig.defaults;
      }
    }

    final defaultUaPreset = AppSettings.defaultUserAgentPresetForPlatform();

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
      geminiApiKey: geminiApiKey,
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
      account3Label: _safeGetString(prefs, _kAccount3Label) ?? 'アカウント3',
      account4Label: _safeGetString(prefs, _kAccount4Label) ?? 'アカウント4',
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
      paneGenerationOverrides: AppSettings.decodePaneGenerationOverrides(
        _safeGetString(prefs, _kPaneGenerationOverrides),
      ),
      autoResizeReferenceImages:
          _safeGetBool(prefs, _kAutoResizeReferenceImages) ?? true,
      apiSystemInstruction: _safeGetString(prefs, _kApiSystemInstruction) ?? '',
      apiTemperature: AppSettings.normalizeApiTemperature(
        _safeGetDouble(prefs, _kApiTemperature),
      ),
      promptOptimizationEnabled:
          _safeGetBool(prefs, _kPromptOptimizationEnabled) ?? false,
      promptOptimizationModelId: AppSettings.normalizePromptOptimizationModelId(
        _safeGetString(prefs, _kPromptOptimizationModelId),
      ),
    );
  }

  double? _safeGetDouble(SharedPreferences prefs, String key) {
    final value = prefs.get(key);
    return value is num ? value.toDouble() : null;
  }

  /// Keys written by [save]. Residual plaintext `_kGeminiApiKey` is excluded
  /// so rollback can never write a plaintext API key back to SharedPreferences.
  static const List<String> _snapshotPrefKeys = [
    _kDefaultMode,
    _kDefaultWebViewContentMode,
    _kDefaultLayout,
    _kAiStudioUrl,
    _kAiStudioImageUrl,
    _kApiModelId,
    _kCustomApiModelId,
    _kAspectRatio,
    _kUserAgentPreset,
    _kCustomUserAgent,
    _kAutoCapture,
    _kSelectorJson,
    _kWebViewAccountMode,
    _kPaneAccountAssignments,
    _kAccount1Label,
    _kAccount2Label,
    _kAccount3Label,
    _kAccount4Label,
    _kBroadcastStaggerEnabled,
    _kBroadcastStaggerIntervalMs,
    _kAdvancedMode,
    _kImageResolution,
    _kThinkingLevel,
    _kHeadlessMode,
    _kPaneGenerationOverrides,
    _kAutoResizeReferenceImages,
    _kApiSystemInstruction,
    _kApiTemperature,
    _kPromptOptimizationEnabled,
    _kPromptOptimizationModelId,
  ];

  Future<({bool known, String? value})> _readApiKeyForRollback() async {
    try {
      final value = await _secureStorage.read(key: _kGeminiApiKey);
      return (known: true, value: value);
    } catch (e) {
      // 例外メッセージに secure storage の内部情報やキーが含まれ得るため、
      // API キー関連の例外本文はログに出力しない。
      debugPrint(
        'SettingsService: failed to read previous API key '
        '(${e.runtimeType})',
      );
      return (known: false, value: null);
    }
  }

  Future<void> _restoreApiKey(
    ({bool known, String? value}) previous, {
    required String causeLabel,
  }) async {
    if (!previous.known) return;
    try {
      final value = previous.value;
      if (value == null || value.trim().isEmpty) {
        await _secureStorage.delete(key: _kGeminiApiKey);
      } else {
        await _secureStorage.write(key: _kGeminiApiKey, value: value);
      }
    } catch (e) {
      throw StateError(
        '設定の保存に失敗し、API キーの復元にも失敗しました '
        '($causeLabel / ${e.runtimeType})',
      );
    }
  }

  Future<void> _restorePrefsSnapshot(
    SharedPreferences prefs,
    Map<String, Object?> snapshot, {
    required String causeLabel,
  }) async {
    final failures = <String>[];
    for (final entry in snapshot.entries) {
      // Never write a plaintext API key back into SharedPreferences.
      if (entry.key == _kGeminiApiKey) continue;
      final target = entry.value;
      if (target is double && !target.isFinite) continue;
      try {
        final current = prefs.get(entry.key);
        if (_prefValuesEqual(current, target)) continue;
        final bool restored;
        if (target == null) {
          restored = await prefs.remove(entry.key);
        } else if (target is String) {
          restored = await prefs.setString(entry.key, target);
        } else if (target is bool) {
          restored = await prefs.setBool(entry.key, target);
        } else if (target is int) {
          restored = await prefs.setInt(entry.key, target);
        } else if (target is double) {
          restored = await prefs.setDouble(entry.key, target);
        } else if (target is List<String>) {
          restored = await prefs.setStringList(entry.key, target);
        } else {
          restored = false;
        }
        if (!restored) failures.add(entry.key);
      } catch (e) {
        failures.add('${entry.key}(${e.runtimeType})');
      }
    }
    if (failures.isNotEmpty) {
      throw StateError(
        '設定の保存に失敗し、以前の設定への復元にも失敗しました '
        '($causeLabel): ${failures.join(', ')}',
      );
    }
  }

  Future<void> save(AppSettings settings, {bool clearApiKey = false}) {
    return _enqueueOp(() => _saveSerialized(settings, clearApiKey: clearApiKey));
  }

  Future<void> _saveSerialized(
    AppSettings settings, {
    bool clearApiKey = false,
  }) async {
    final trimmedApiKey = settings.geminiApiKey.trim();
    if (trimmedApiKey.isNotEmpty && !AppSettings.isValidApiKey(trimmedApiKey)) {
      throw const FormatException('API キーの形式が不正です。');
    }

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

    final normalizedTemperature = AppSettings.normalizeApiTemperature(
      settings.apiTemperature,
    );
    // Snapshot both stores before any mutation so a failure can be rolled
    // back. The API key is confirmed last, after every other setting is
    // durable, so a SharedPreferences failure can never leave a newer key
    // stored next to older settings.
    final previousPrefs = <String, Object?>{
      for (final key in _snapshotPrefKeys) key: prefs.get(key),
    };
    final previousApiKey = await _readApiKeyForRollback();

    final targetPrefEntries = <MapEntry<String, Object?>>[
      MapEntry(_kDefaultMode, settings.defaultMode.name),
      MapEntry(
        _kDefaultWebViewContentMode,
        settings.defaultWebViewContentMode.name,
      ),
      MapEntry(_kDefaultLayout, settings.defaultLayout.name),
      MapEntry(
        _kAiStudioUrl,
        AppSettings.normalizeAiStudioUrl(settings.aiStudioUrl),
      ),
      MapEntry(
        _kAiStudioImageUrl,
        AppSettings.normalizeAiStudioImageUrl(settings.aiStudioImageUrl),
      ),
      MapEntry(_kApiModelId, safeModelId),
      MapEntry(_kCustomApiModelId, safeCustomModelId),
      MapEntry(
        _kAspectRatio,
        AppSettings.normalizeAspectRatio(settings.aspectRatio),
      ),
      MapEntry(_kUserAgentPreset, settings.userAgentPreset.name),
      MapEntry(_kCustomUserAgent, settings.customUserAgent),
      MapEntry(_kAutoCapture, settings.autoCaptureWebviewImages),
      MapEntry(_kSelectorJson, settings.selectorConfig.toPrettyJson()),
      MapEntry(_kWebViewAccountMode, settings.webViewAccountMode.name),
      MapEntry(
        _kPaneAccountAssignments,
        AppSettings.normalizePaneAccountAssignments(
          settings.paneAccountAssignments,
        ).join(','),
      ),
      MapEntry(
        _kAccount1Label,
        _truncateSafely(settings.account1Label, _maxAccountLabelLength),
      ),
      MapEntry(
        _kAccount2Label,
        _truncateSafely(settings.account2Label, _maxAccountLabelLength),
      ),
      MapEntry(
        _kAccount3Label,
        _truncateSafely(settings.account3Label, _maxAccountLabelLength),
      ),
      MapEntry(
        _kAccount4Label,
        _truncateSafely(settings.account4Label, _maxAccountLabelLength),
      ),
      MapEntry(_kBroadcastStaggerEnabled, settings.broadcastStaggerEnabled),
      MapEntry(
        _kBroadcastStaggerIntervalMs,
        AppSettings.normalizeBroadcastStaggerIntervalMs(
          settings.broadcastStaggerIntervalMs,
        ),
      ),
      MapEntry(_kAdvancedMode, settings.advancedMode),
      MapEntry(_kImageResolution, settings.imageResolution.apiValue),
      MapEntry(_kThinkingLevel, settings.thinkingLevel.apiValue),
      MapEntry(_kHeadlessMode, settings.headlessMode),
      MapEntry(
        _kPaneGenerationOverrides,
        AppSettings.encodePaneGenerationOverrides(
          settings.paneGenerationOverrides,
        ),
      ),
      MapEntry(
        _kAutoResizeReferenceImages,
        settings.autoResizeReferenceImages,
      ),
      MapEntry(
        _kApiSystemInstruction,
        _truncateSafely(
          settings.apiSystemInstruction,
          _maxApiSystemInstructionLength,
        ),
      ),
      MapEntry(_kApiTemperature, normalizedTemperature),
      MapEntry(
        _kPromptOptimizationEnabled,
        settings.promptOptimizationEnabled,
      ),
      MapEntry(
        _kPromptOptimizationModelId,
        AppSettings.normalizePromptOptimizationModelId(
          settings.promptOptimizationModelId,
        ),
      ),
    ];

    // Write changed SharedPreferences keys sequentially to avoid concurrent
    // file-lock contention on Windows, and roll back on either false returns
    // or thrown platform/IO exceptions.
    try {
      for (final entry in targetPrefEntries) {
        final prev = previousPrefs[entry.key];
        final target = entry.value;
        if (_prefValuesEqual(prev, target)) continue;
        final bool saved;
        if (target == null) {
          saved = await prefs.remove(entry.key);
        } else if (target is String) {
          saved = await prefs.setString(entry.key, target);
        } else if (target is bool) {
          saved = await prefs.setBool(entry.key, target);
        } else if (target is int) {
          saved = await prefs.setInt(entry.key, target);
        } else if (target is double) {
          saved = await prefs.setDouble(entry.key, target);
        } else {
          saved = false;
        }
        if (!saved) {
          throw StateError('設定の一部を永続化できませんでした。');
        }
      }
      if (prefs.containsKey(_kGeminiApiKey)) {
        // Legacy plaintext key removal happens only after secure storage commit.
      }
    } catch (error) {
      await _restorePrefsSnapshot(
        prefs,
        previousPrefs,
        causeLabel: error.runtimeType.toString(),
      );
      rethrow;
    }

    // 機密値はここで初めて確定する。
    var secureStorageMutated = false;
    try {
      if (trimmedApiKey.isEmpty) {
        if (clearApiKey || (!_lastSecureReadFailed && previousApiKey.known)) {
          await _secureStorage.delete(key: _kGeminiApiKey);
          _lastSecureReadFailed = false;
          secureStorageMutated = true;
        } else if (!_lastSecureReadFailed && !previousApiKey.known) {
          throw StateError(
            'セキュアストレージの状態を確認できないため API キーを変更できませんでした。',
          );
        }
      } else {
        await _secureStorage.write(key: _kGeminiApiKey, value: trimmedApiKey);
        _lastSecureReadFailed = false;
        secureStorageMutated = true;
      }
    } catch (error) {
      final causeLabel = error.runtimeType.toString();
      Object? prefsRollbackError;
      StackTrace? prefsRollbackStack;
      Object? apiKeyRollbackError;
      StackTrace? apiKeyRollbackStack;
      try {
        await _restorePrefsSnapshot(
          prefs,
          previousPrefs,
          causeLabel: causeLabel,
        );
      } catch (e, st) {
        prefsRollbackError = e;
        prefsRollbackStack = st;
      }
      try {
        await _restoreApiKey(previousApiKey, causeLabel: causeLabel);
      } catch (e, st) {
        apiKeyRollbackError = e;
        apiKeyRollbackStack = st;
      }
      if (prefsRollbackError != null && apiKeyRollbackError != null) {
        throw StateError(
          '設定の保存に失敗し、SharedPreferences と API キーの両方の復元に失敗しました '
          '($causeLabel): [$prefsRollbackError] / [$apiKeyRollbackError]',
        );
      }
      if (prefsRollbackError != null) {
        Error.throwWithStackTrace(prefsRollbackError, prefsRollbackStack!);
      }
      if (apiKeyRollbackError != null) {
        Error.throwWithStackTrace(apiKeyRollbackError, apiKeyRollbackStack!);
      }
      rethrow;
    }

    if (secureStorageMutated && prefs.containsKey(_kGeminiApiKey)) {
      try {
        final removed = await prefs.remove(_kGeminiApiKey);
        if (!removed) {
          debugPrint(
            'SettingsService: failed to remove residual legacy API key',
          );
        }
      } catch (e) {
        debugPrint(
          'SettingsService: residual legacy API key removal error '
          '(${e.runtimeType})',
        );
      }
    }
  }
}
