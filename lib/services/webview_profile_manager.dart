import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Manages isolated WebView environments for up to 4 simultaneous Google accounts.
///
/// On Windows (Edge WebView2), each account uses a distinct `userDataFolder`
/// so cookies, localStorage, and Google login sessions remain completely
/// isolated while persisting across app restarts.
class WebViewProfileManager {
  WebViewProfileManager({
    Map<int, WebViewEnvironment?>? initialEnvironments,
    bool? supportsMultiAccountOverride,
    Future<WebViewEnvironment?> Function(int accountIndex)?
    environmentFactoryOverride,
    Future<bool> Function(int accountIndex, WebViewEnvironment? env)?
    clearCookiesOverride,
  }) : this._(
         initialEnvironments,
         supportsMultiAccountOverride,
         environmentFactoryOverride,
         clearCookiesOverride,
       );

  WebViewProfileManager._(
    Map<int, WebViewEnvironment?>? initialEnvironments,
    this._supportsMultiAccountOverride,
    this._environmentFactoryOverride,
    this._clearCookiesOverride,
  ) {
    if (initialEnvironments != null) {
      for (final entry in initialEnvironments.entries) {
        _environments[entry.key.clamp(0, maxAccounts - 1)] = entry.value;
      }
    }
  }

  static const int maxAccounts = 4;

  final bool? _supportsMultiAccountOverride;
  final Future<WebViewEnvironment?> Function(int accountIndex)?
  _environmentFactoryOverride;
  final Future<bool> Function(int accountIndex, WebViewEnvironment? env)?
  _clearCookiesOverride;

  final Map<int, WebViewEnvironment?> _environments = {};
  final Map<int, Future<WebViewEnvironment?>> _inFlight = {};
  final Map<int, String> _initErrors = {};
  final Set<WebViewEnvironment> _disposedEnvs = {};
  bool _isDisposed = false;
  Future<void>? _disposeFuture;

  String? get lastInitError =>
      _initErrors.isEmpty ? null : _initErrors.values.last;

  String? lastInitErrorForAccount(int accountIndex) =>
      _initErrors[accountIndex.clamp(0, maxAccounts - 1)];

  Map<int, String> get initErrors => Map.unmodifiable(_initErrors);

  void _setInitError(int accountIndex, String message) {
    final normalized = accountIndex.clamp(0, maxAccounts - 1);
    _initErrors.remove(normalized);
    _initErrors[normalized] = message;
  }

  bool get supportsMultiAccount =>
      _supportsMultiAccountOverride ?? (!kIsWeb && Platform.isWindows);

  static String profileFolderName(int accountIndex) {
    final normalized = accountIndex.clamp(0, maxAccounts - 1);
    return switch (normalized) {
      1 => 'webview2_account_2_profile',
      2 => 'webview2_account_3_profile',
      3 => 'webview2_account_4_profile',
      _ => 'webview2_shared_profile',
    };
  }

  WebViewEnvironment? environmentForAccount(int accountIndex) {
    return _environments[accountIndex.clamp(0, maxAccounts - 1)];
  }

  Future<WebViewEnvironment?> _createAndRegisterEnvironment(
    int normalized,
  ) async {
    final env = await _createEnvironment(normalized);
    if (env != null) {
      if (_isDisposed) {
        if (_disposedEnvs.add(env)) {
          try {
            await env.dispose();
          } catch (_) {}
        }
        return null;
      }
      _environments[normalized] = env;
      _initErrors.remove(normalized);
    }
    return env;
  }

  Future<WebViewEnvironment?> ensureEnvironment(int accountIndex) async {
    if (_isDisposed) return null;
    final normalized = accountIndex.clamp(0, maxAccounts - 1);
    if (_environments.containsKey(normalized) &&
        _environments[normalized] != null) {
      return _environments[normalized];
    }

    final existing = _inFlight[normalized];
    if (existing != null) {
      return existing;
    }

    late final Future<WebViewEnvironment?> future;
    future = _createAndRegisterEnvironment(normalized).whenComplete(() {
      // dispose() may already have cleared the in-flight entry.
      if (identical(_inFlight[normalized], future)) {
        _inFlight.remove(normalized);
      }
    });
    _inFlight[normalized] = future;
    return future;
  }

  Future<WebViewEnvironment?> _createEnvironment(int accountIndex) async {
    if (_isDisposed) return null;
    if (_environmentFactoryOverride != null) {
      try {
        return await _environmentFactoryOverride(accountIndex);
      } catch (e) {
        if (!_isDisposed) {
          _setInitError(accountIndex, e.toString());
        }
        return null;
      }
    }
    if (!supportsMultiAccount) {
      return null;
    }
    try {
      final version = await WebViewEnvironment.getAvailableVersion();
      if (_isDisposed) return null;
      if (version == null) {
        _setInitError(
          accountIndex,
          'Microsoft Edge WebView2 Runtime が検出できませんでした。WebView2 Runtime をインストールしてください。',
        );
        return null;
      }
      final supportDir = await getApplicationSupportDirectory();
      if (_isDisposed) return null;
      final userDataDir = p.join(
        supportDir.path,
        profileFolderName(accountIndex),
      );
      final dirType = await FileSystemEntity.type(
        userDataDir,
        followLinks: false,
      );
      if (_isDisposed) return null;
      if (dirType == FileSystemEntityType.link) {
        throw FileSystemException(
          'WebView2 プロファイルディレクトリにシンボリックリンクは使用できません',
          userDataDir,
        );
      }
      await Directory(userDataDir).create(recursive: true);
      if (_isDisposed) return null;
      return await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(
          userDataFolder: userDataDir,
          additionalBrowserArguments:
              '--disable-background-timer-throttling --disable-features=Translate',
        ),
      );
    } catch (e) {
      if (!_isDisposed) {
        _setInitError(accountIndex, e.toString());
      }
      return null;
    }
  }

  Future<bool> clearAccountCookies(int accountIndex) async {
    if (_isDisposed) return false;
    final normalized = accountIndex.clamp(0, maxAccounts - 1);
    var env = _environments[normalized];
    if (supportsMultiAccount && env == null) {
      env = await ensureEnvironment(normalized);
    }
    if (_isDisposed) return false;
    if (_clearCookiesOverride != null) {
      return _clearCookiesOverride(normalized, env);
    }
    if (supportsMultiAccount && env == null) {
      return false;
    }
    try {
      final manager = (supportsMultiAccount && env != null)
          ? CookieManager.instance(webViewEnvironment: env)
          : CookieManager.instance();
      return await manager.deleteAllCookies();
    } catch (e) {
      debugPrint(
        'WebViewProfileManager.clearAccountCookies($normalized) failed: ${e.runtimeType}',
      );
      return false;
    }
  }

  Future<void> dispose() {
    final existing = _disposeFuture;
    if (existing != null) return existing;
    _isDisposed = true;
    final future = _performDispose();
    _disposeFuture = future;
    return future;
  }

  Future<void> _performDispose() async {
    final inFlightFutures = _inFlight.values.toList();
    _inFlight.clear();
    final envs = _environments.values.whereType<WebViewEnvironment>().toList();
    _environments.clear();
    for (final env in envs) {
      if (_disposedEnvs.add(env)) {
        try {
          await env.dispose();
        } catch (_) {}
      }
    }
    // Do not block dispose() indefinitely on hung environment creation;
    // attach asynchronous teardown for any in-flight future that finishes later.
    for (final pending in inFlightFutures) {
      unawaited(
        pending.then(
          (env) async {
            if (env != null && _disposedEnvs.add(env)) {
              try {
                await env.dispose();
              } catch (_) {}
            }
          },
          onError: (_) {},
        ),
      );
    }
  }
}
