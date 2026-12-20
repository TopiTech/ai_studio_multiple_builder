import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// Delegates to the in-memory store installed by [SharedPreferences.setMockInitialValues],
/// but reports the first write of a key as failed so a transient storage error can
/// be reproduced deterministically.
class _FlakyWritePrefsStore extends SharedPreferencesStorePlatform {
  _FlakyWritePrefsStore(
    this._delegate, {
    this.failKeys = const <String>{},
    this.throwKeys = const <String>{},
  });

  final SharedPreferencesStorePlatform _delegate;
  final Set<String> failKeys;
  final Set<String> throwKeys;
  final Set<String> _failedOnce = <String>{};

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (throwKeys.contains(key) && _failedOnce.add(key)) {
      throw StateError('Simulated prefs exception on $key');
    }
    if (failKeys.contains(key) && _failedOnce.add(key)) {
      return false;
    }
    return _delegate.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) => _delegate.remove(key);

  @override
  Future<bool> clear() => _delegate.clear();

  @override
  Future<Map<String, Object>> getAll() => _delegate.getAll();
}

class _ThrowingSecureWrite implements SecureStorage {
  @override
  Future<String?> read({required String key}) async => null;

  @override
  Future<void> write({required String key, required String? value}) async {
    throw StateError('Simulated secure storage write failure');
  }

  @override
  Future<void> delete({required String key}) async {}
}

void _installStore(SharedPreferencesStorePlatform store) {
  SharedPreferencesStorePlatform.instance = store;
  SharedPreferences.resetStatic();
}

void main() {
  late SharedPreferencesStorePlatform previousStore;

  setUp(() {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() {
    SharedPreferencesStorePlatform.instance = previousStore;
    SharedPreferences.resetStatic();
  });

  test(
    'prefs write failure keeps the previous API key and rolls settings back',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'default_mode': 'webview',
        'advanced_mode': false,
      });
      _installStore(
        _FlakyWritePrefsStore(
          SharedPreferencesStorePlatform.instance,
          failKeys: const <String>{'flutter.default_mode'},
        ),
      );

      final secure = InMemorySecureStorage(<String, String>{
        'gemini_api_key': 'AIzaOldKey',
      });
      final service = SettingsService(secureStorage: secure);

      await expectLater(
        service.save(
          const AppSettings(
            defaultMode: WorkspaceMode.api,
            advancedMode: true,
            geminiApiKey: 'AIzaNewKey',
          ),
        ),
        throwsA(isA<StateError>()),
      );

      // The secret is only confirmed after every other setting is durable.
      expect(secure.values['gemini_api_key'], 'AIzaOldKey');

      // In-memory cache and the store both go back to the previous values.
      final inMemory = await SharedPreferences.getInstance();
      expect(inMemory.getString('default_mode'), 'webview');
      expect(inMemory.getBool('advanced_mode'), false);

      SharedPreferences.resetStatic();
      final onDisk = await SharedPreferences.getInstance();
      expect(onDisk.getString('default_mode'), 'webview');
      expect(onDisk.getBool('advanced_mode'), false);
    },
  );

  test('secure storage write failure rolls everything back', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'default_mode': 'webview',
    });
    _installStore(_FlakyWritePrefsStore(SharedPreferencesStorePlatform.instance));

    final service = SettingsService(secureStorage: _ThrowingSecureWrite());

    await expectLater(
      service.save(
        const AppSettings(
          defaultMode: WorkspaceMode.api,
          geminiApiKey: 'AIzaNewKey',
        ),
      ),
      throwsA(isA<StateError>()),
    );

    final inMemory = await SharedPreferences.getInstance();
    expect(inMemory.getString('default_mode'), 'webview');

    SharedPreferences.resetStatic();
    final onDisk = await SharedPreferences.getInstance();
    expect(onDisk.getString('default_mode'), 'webview');
  });

  test('successful save commits both settings and API key', () async {
    _installStore(_FlakyWritePrefsStore(SharedPreferencesStorePlatform.instance));

    final secure = InMemorySecureStorage();
    final service = SettingsService(secureStorage: secure);

    await service.save(
      const AppSettings(
        defaultMode: WorkspaceMode.api,
        advancedMode: true,
        geminiApiKey: 'AIzaNewKey',
      ),
    );

    expect(secure.values['gemini_api_key'], 'AIzaNewKey');

    SharedPreferences.resetStatic();
    final onDisk = await SharedPreferences.getInstance();
    expect(onDisk.getString('default_mode'), 'api');
    expect(onDisk.getBool('advanced_mode'), true);
  });

  test('failed save restores the legacy plaintext key instead of losing it', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'gemini_api_key': 'AIzaLegacyKey',
      'default_mode': 'webview',
    });
    _installStore(
      _FlakyWritePrefsStore(
        SharedPreferencesStorePlatform.instance,
        failKeys: const <String>{'flutter.default_mode'},
      ),
    );

    final secure = InMemorySecureStorage();
    final service = SettingsService(secureStorage: secure);

    await expectLater(
      service.save(
        const AppSettings(
          defaultMode: WorkspaceMode.api,
          geminiApiKey: 'AIzaNewKey',
        ),
      ),
      throwsA(isA<StateError>()),
    );

    expect(secure.values.containsKey('gemini_api_key'), isFalse);

    SharedPreferences.resetStatic();
    final onDisk = await SharedPreferences.getInstance();
    expect(onDisk.getString('gemini_api_key'), 'AIzaLegacyKey');
    expect(onDisk.getString('default_mode'), 'webview');
  });

  test('thrown prefs write exception rolls back earlier writes and keeps previous API key', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'default_mode': 'webview',
      'advanced_mode': false,
    });
    _installStore(
      _FlakyWritePrefsStore(
        SharedPreferencesStorePlatform.instance,
        throwKeys: const <String>{'flutter.advanced_mode'},
      ),
    );

    final secure = InMemorySecureStorage(<String, String>{
      'gemini_api_key': 'AIzaOldKey',
    });
    final service = SettingsService(secureStorage: secure);

    await expectLater(
      service.save(
        const AppSettings(
          defaultMode: WorkspaceMode.api,
          advancedMode: true,
          geminiApiKey: 'AIzaNewKey',
        ),
      ),
      throwsA(isA<StateError>()),
    );

    expect(secure.values['gemini_api_key'], 'AIzaOldKey');

    final inMemory = await SharedPreferences.getInstance();
    expect(inMemory.getString('default_mode'), 'webview');
    expect(inMemory.getBool('advanced_mode'), false);

    SharedPreferences.resetStatic();
    final onDisk = await SharedPreferences.getInstance();
    expect(onDisk.getString('default_mode'), 'webview');
    expect(onDisk.getBool('advanced_mode'), false);
  });

  test('concurrent save() calls serialize cleanly without torn state or rollback overwrite', () async {
    _installStore(_FlakyWritePrefsStore(SharedPreferencesStorePlatform.instance));
    final secure = _DelayedSecureStorage();
    final service = SettingsService(secureStorage: secure);

    // Start save 1 (slower secure write) and immediately start save 2.
    final save1 = service.save(
      const AppSettings(
        defaultMode: WorkspaceMode.api,
        advancedMode: true,
        geminiApiKey: 'AIzaFirstKey',
      ),
    );
    final save2 = service.save(
      const AppSettings(
        defaultMode: WorkspaceMode.webview,
        advancedMode: false,
        geminiApiKey: 'AIzaSecondKey',
      ),
    );
    await Future.wait([save1, save2]);

    final finalLoaded = await service.load();
    expect(finalLoaded.defaultMode, WorkspaceMode.webview);
    expect(finalLoaded.advancedMode, isFalse);
    expect(finalLoaded.geminiApiKey, 'AIzaSecondKey');
  });
}

class _DelayedSecureStorage implements SecureStorage {
  final Map<String, String> _store = {};
  int _writeCount = 0;

  @override
  Future<String?> read({required String key}) async => _store[key];

  @override
  Future<void> write({required String key, required String? value}) async {
    final call = ++_writeCount;
    // First write takes longer than second to catch unserialized race conditions.
    await Future<void>.delayed(Duration(milliseconds: call == 1 ? 40 : 5));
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
