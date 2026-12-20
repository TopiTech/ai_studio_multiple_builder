import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 5 audit regressions (ISSUE-45 .. ISSUE-62)', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
      addTearDown(() => restoreInAppWebViewPlatform(previousPlatform));
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('audit_p5_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'audit_p5.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    test('ISSUE-45 & ISSUE-54: ApiBatchController normalizes NaN/Infinity/negative maxCostUsd to null and clears cap with clearMaxCostUsd', () async {
      final batch = ApiBatchController();
      addTearDown(batch.dispose);

      var runs = 0;
      for (final invalid in [double.nan, double.infinity, -1.0]) {
        batch.setMaxCostUsd(0.50);
        expect(batch.maxCostUsd, 0.50);
        batch.setMaxCostUsd(invalid);
        expect(batch.maxCostUsd, isNull);
        await batch.startAutoBatch(
          targetCountOverride: 1,
          maxCostUsdOverride: invalid,
          isBroadcasting: () => false,
          isApiMode: () => true,
          selectedTargets: () => [0],
          validateBeforeStart: () => null,
          estimateRoundCostUsd: (_) => 0.04,
          setGlobalNotice: (_, {notify = true}) {},
          runRound: (_) async {
            runs++;
            return (
              successCount: 1,
              estimatedCostUsd: 0.04,
              cancelled: false,
            );
          },
        );
        expect(batch.maxCostUsd, isNull);
      }
      expect(runs, 3);

      // Set cap = 0.50, then clear via clearMaxCostUsd: true.
      await batch.startAutoBatch(
        targetCountOverride: 1,
        maxCostUsdOverride: 0.50,
        isBroadcasting: () => false,
        isApiMode: () => true,
        selectedTargets: () => [0],
        validateBeforeStart: () => null,
        estimateRoundCostUsd: (_) => 0.04,
        setGlobalNotice: (_, {notify = true}) {},
        runRound: (_) async {
          runs++;
          return (
            successCount: 1,
            estimatedCostUsd: 0.04,
            cancelled: false,
          );
        },
      );
      expect(batch.maxCostUsd, 0.50);

      await batch.startAutoBatch(
        targetCountOverride: 1,
        maxCostUsdOverride: null,
        clearMaxCostUsd: true,
        isBroadcasting: () => false,
        isApiMode: () => true,
        selectedTargets: () => [0],
        validateBeforeStart: () => null,
        estimateRoundCostUsd: (_) => 0.04,
        setGlobalNotice: (_, {notify = true}) {},
        runRound: (_) async {
          runs++;
          return (
            successCount: 1,
            estimatedCostUsd: 0.04,
            cancelled: false,
          );
        },
      );
      expect(batch.maxCostUsd, isNull);
      expect(runs, 5);
    });

    test('ISSUE-50: API mode ignores WebView auto-capture images', () async {
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.setMode(WorkspaceMode.api);

      final imgB64 = base64Encode(valid1x1Png);
      final saved = await ctrl.handleWebviewCapturedImage(
        paneIndex: 0,
        base64Data: imgB64,
        mimeType: 'image/png',
        isAutoCapture: true,
      );
      expect(saved, isFalse);
      expect(ctrl.sessions, isEmpty);
    });

    test('ISSUE-51: stopHeadlessAutoBatch cancels in-flight prompt optimization before batch start', () async {
      final optStarted = Completer<void>();
      final optGate = Completer<void>();
      addTearDown(() {
        if (!optGate.isCompleted) optGate.complete();
      });

      final settingsService = SettingsService();
      await settingsService.save(
        const AppSettings(
          geminiApiKey: 'AIzaValidKey',
          promptOptimizationEnabled: true,
          headlessMode: true,
        ),
      );

      final apiService = GeminiApiService(
        httpClient: MockClient((_) async {
          if (!optStarted.isCompleted) optStarted.complete();
          await optGate.future;
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'Optimized prompt'},
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }),
      );

      final ctrl = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: apiService,
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.setWebViewContentMode(WebViewContentMode.image);

      final startFuture = ctrl.startHeadlessAutoBatch(
        prompt: 'Original prompt',
        targetCount: 1,
      );
      await optStarted.future;
      expect(ctrl.isHeadlessAutoBatchRunning, isTrue);

      ctrl.stopHeadlessAutoBatch();
      optGate.complete();
      await startFuture;

      expect(ctrl.isHeadlessAutoBatchRunning, isFalse);
      expect(ctrl.lastGlobalNotice, contains('中止'));
    });

    test('ISSUE-62: consecutive togglePaneAccount calls serialize without losing toggles', () async {
      final fakeEnvs = {
        for (var i = 0; i < 4; i++)
          i: WebViewEnvironment.fromPlatform(
            platform: FakePlatformWebViewEnvironment('env-$i'),
          ),
      };
      final profileManager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        initialEnvironments: {0: fakeEnvs[0]},
        environmentFactoryOverride: (acct) async => fakeEnvs[acct],
        clearCookiesOverride: (_, _) async => true,
      );
      addTearDown(profileManager.dispose);

      final settingsService = SettingsService();
      await settingsService.save(
        const AppSettings(
          webViewAccountMode: WebViewAccountMode.multi,
          paneAccountAssignments: [0, 0, 0, 0],
        ),
      );

      final ctrl = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: profileManager,
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await Future.wait([
        ctrl.togglePaneAccount(0),
        ctrl.togglePaneAccount(0),
      ]);
      // Starting at 0, two sequential toggles in multi (4-account) mode land on 2.
      expect(ctrl.settings.accountIndexForPane(0), 2);
    });
  });
}
