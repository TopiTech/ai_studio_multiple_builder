import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FailingWriteSecureStorage implements SecureStorage {
  @override
  Future<String?> read({required String key}) async => null;

  @override
  Future<void> write({required String key, required String? value}) async {
    throw StateError('Simulated secure storage write failure');
  }

  @override
  Future<void> delete({required String key}) async {}
}


class _ThrowingReadSecureStorage implements SecureStorage {
  _ThrowingReadSecureStorage(this.secret);

  final String secret;

  @override
  Future<String?> read({required String key}) async {
    throw StateError(secret);
  }

  @override
  Future<void> write({required String key, required String? value}) async {}

  @override
  Future<void> delete({required String key}) async {}
}

class _ThrowingWriteSecureStorage implements SecureStorage {
  _ThrowingWriteSecureStorage(this.secret);

  final String secret;

  @override
  Future<String?> read({required String key}) async => null;

  @override
  Future<void> write({required String key, required String? value}) async {
    throw StateError(secret);
  }

  @override
  Future<void> delete({required String key}) async {}
}

void main() {
  group('Phase 1: SecureStorage API key persistence & migration', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('saves and clears geminiApiKey in SecureStorage without plaintext SharedPreferences', () async {
      final secure = InMemorySecureStorage();
      final service = SettingsService(secureStorage: secure);

      await service.save(
        const AppSettings(geminiApiKey: 'AIzaSecureKey123'),
      );

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get('gemini_api_key'), isNull);
      expect(secure.values['gemini_api_key'], 'AIzaSecureKey123');

      final loaded = await service.load();
      expect(loaded.geminiApiKey, 'AIzaSecureKey123');

      await service.save(const AppSettings(geminiApiKey: ''));
      expect(secure.values.containsKey('gemini_api_key'), isFalse);
      final cleared = await service.load();
      expect(cleared.geminiApiKey, isEmpty);
    });

    test('automatically migrates legacy SharedPreferences gemini_api_key to SecureStorage', () async {
      SharedPreferences.setMockInitialValues({
        'gemini_api_key': 'AIzaLegacyPlaintextKey',
      });
      final secure = InMemorySecureStorage();
      final service = SettingsService(secureStorage: secure);

      final loaded = await service.load();
      expect(loaded.geminiApiKey, 'AIzaLegacyPlaintextKey');
      expect(secure.values['gemini_api_key'], 'AIzaLegacyPlaintextKey');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('gemini_api_key'), isFalse);

      // Subsequent load continues reading from SecureStorage.
      final reloaded = await SettingsService(secureStorage: secure).load();
      expect(reloaded.geminiApiKey, 'AIzaLegacyPlaintextKey');
    });

    test('prefers existing SecureStorage key and purges residual plaintext key', () async {
      SharedPreferences.setMockInitialValues({
        'gemini_api_key': 'AIzaStalePlaintextKey',
      });
      final secure = InMemorySecureStorage({
        'gemini_api_key': 'AIzaCurrentSecureKey',
      });
      final service = SettingsService(secureStorage: secure);

      final loaded = await service.load();
      expect(loaded.geminiApiKey, 'AIzaCurrentSecureKey');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('gemini_api_key'), isFalse);
    });

    test('preserves legacy key in SharedPreferences when migration write fails', () async {
      SharedPreferences.setMockInitialValues({
        'gemini_api_key': 'AIzaKeepSafeOnError',
      });
      final service = SettingsService(
        secureStorage: _FailingWriteSecureStorage(),
      );

      final loaded = await service.load();
      expect(loaded.geminiApiKey, 'AIzaKeepSafeOnError');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('gemini_api_key'), 'AIzaKeepSafeOnError');
    });

    test('does not log exception message bodies for secure API key failures', () async {
      const secretInException = 'AIzaLEAKED_FROM_EXCEPTION';
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      final service = SettingsService(
        secureStorage: _ThrowingReadSecureStorage(secretInException),
      );
      await service.load();

      final secureLog = logs.firstWhere(
        (line) => line.contains('failed to read secure API key'),
        orElse: () => '',
      );
      expect(secureLog, contains('read secure API key'));
      expect(secureLog, isNot(contains(secretInException)));
      expect(secureLog, isNot(contains('Exception')));
    });

    test('does not log exception message bodies when migration write fails', () async {
      const secretInException = 'AIzaLEAKED_FROM_MIGRATION';
      SharedPreferences.setMockInitialValues({
        'gemini_api_key': 'AIzaLegacyPlaintextKey',
      });
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      final service = SettingsService(
        secureStorage: _ThrowingWriteSecureStorage(secretInException),
      );
      final loaded = await service.load();
      expect(loaded.geminiApiKey, 'AIzaLegacyPlaintextKey');

      final migrationLog = logs.firstWhere(
        (line) => line.contains('failed to migrate API key'),
        orElse: () => '',
      );
      expect(migrationLog, isNotEmpty);
      expect(migrationLog, isNot(contains(secretInException)));
      expect(migrationLog, isNot(contains('Exception')));
    });

    test('UserAgentPreset exposes shared chromeSpoofVersion constant', () {
      expect(UserAgentPreset.chromeSpoofVersion, isNotEmpty);
      expect(
        UserAgentPreset.desktopChrome.resolve(''),
        contains('Chrome/${UserAgentPreset.chromeSpoofVersion}'),
      );
      expect(
        UserAgentPreset.androidChrome.resolve(''),
        contains('Chrome/${UserAgentPreset.chromeSpoofVersion}'),
      );
    });

    test('save trims whitespace-only geminiApiKey and handles non-finite apiTemperature safely', () async {
      final secure = InMemorySecureStorage({'gemini_api_key': 'AIzaExisting'});
      final service = SettingsService(secureStorage: secure);

      await service.save(
        const AppSettings(
          geminiApiKey: '   ',
          apiTemperature: double.nan,
        ),
      );
      expect(secure.values.containsKey('gemini_api_key'), isFalse);

      await service.save(
        const AppSettings(
          geminiApiKey: '  AIzaTrimmed  ',
          apiTemperature: double.infinity,
        ),
      );
      expect(secure.values['gemini_api_key'], 'AIzaTrimmed');
      final loaded = await service.load();
      expect(loaded.apiTemperature, isNull);
    });

    test('does not migrate whitespace-only legacy API key and removes it from SharedPreferences', () async {
      SharedPreferences.setMockInitialValues({
        'gemini_api_key': '   \t\n ',
      });
      final secure = InMemorySecureStorage();
      final service = SettingsService(secureStorage: secure);

      final loaded = await service.load();
      expect(loaded.geminiApiKey, isEmpty);
      expect(secure.values.containsKey('gemini_api_key'), isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('gemini_api_key'), isFalse);
    });

    test('load() aligns unpersisted UserAgentPreset with AppSettings.forCurrentPlatform()', () async {
      final loaded = await SettingsService(secureStorage: InMemorySecureStorage()).load();
      expect(loaded.userAgentPreset, AppSettings.defaultUserAgentPresetForPlatform());
      expect(
        loaded.userAgentPreset,
        AppSettings.forCurrentPlatform().userAgentPreset,
      );
    });

    test('save() preserves unreadable secure API key when load() failed to read keyring', () async {
      final lockedStore = _TemporarilyLockedSecureStorage('AIzaLockedSecret');
      final service = SettingsService(secureStorage: lockedStore);

      // Keyring is locked on load(): read throws, returned key is empty.
      final loaded = await service.load();
      expect(loaded.geminiApiKey, isEmpty);

      // Saving an unrelated setting with empty geminiApiKey must NOT delete the unreadable key.
      lockedStore.locked = false;
      await service.save(
        loaded.copyWith(defaultMode: WorkspaceMode.api),
      );
      expect(lockedStore.storedKey, 'AIzaLockedSecret');

      // Once reloaded while unlocked, the secret is readable again; an explicit clear removes it.
      final unlockedLoad = await service.load();
      expect(unlockedLoad.geminiApiKey, 'AIzaLockedSecret');
      await service.save(unlockedLoad.copyWith(geminiApiKey: ''));
      expect(lockedStore.storedKey, isNull);
    });
  });
}

class _TemporarilyLockedSecureStorage implements SecureStorage {
  _TemporarilyLockedSecureStorage(this.storedKey);

  String? storedKey;
  bool locked = true;

  @override
  Future<String?> read({required String key}) async {
    if (locked) throw StateError('Keyring locked');
    return storedKey;
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    storedKey = value;
  }

  @override
  Future<void> delete({required String key}) async {
    storedKey = null;
  }
}
