import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/screens/settings_screen.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/capture_notification_overlay.dart';
import 'package:flutter/rendering.dart' show HitTestResult;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 6 audit regressions (ISSUE-66 .. ISSUE-79)', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
      addTearDown(() => restoreInAppWebViewPlatform(previousPlatform));
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('audit_p6_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'audit_p6.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('ISSUE-66 & ISSUE-79: SettingsScreen disables IME personalized learning on API key and keeps Save bar clickable above floating SnackBar', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeEnvs = {
        for (var i = 0; i < 4; i++)
          i: WebViewEnvironment.fromPlatform(
            platform: FakePlatformWebViewEnvironment('p6-env-$i'),
          ),
      };
      final profileManager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        initialEnvironments: {0: fakeEnvs[0]},
        environmentFactoryOverride: (acct) async => fakeEnvs[acct],
        clearCookiesOverride: (_, _) async => true,
      );
      addTearDown(profileManager.dispose);

      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: profileManager,
      );
      addTearDown(ctrl.dispose);
      await tester.runAsync(() => ctrl.initialize());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsScreen(controller: ctrl)),
        ),
      );
      await tester.pumpAndSettle();

      final apiKeyField = tester.widget<TextField>(
        find.widgetWithText(TextField, 'Gemini API キー'),
      );
      expect(apiKeyField.enableIMEPersonalizedLearning, isFalse);

      // Trigger a notice SnackBar via switching account mode and immediately tap Save.
      await tester.scrollUntilVisible(
        find.text('最大4アカウント'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('最大4アカウント'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('最大4アカウント'));
      await tester.pumpAndSettle();

      // Hit-test must directly reach Save button without being blocked by the SnackBar.
      final saveFinder = find.text('設定を保存');
      final saveRenderObj = tester.renderObject(saveFinder);
      final hitResult = HitTestResult();
      tester.binding.hitTestInView(
        hitResult,
        tester.getCenter(saveFinder),
        tester.view.viewId,
      );
      expect(
        hitResult.path.any((entry) => identical(entry.target, saveRenderObj)),
        isTrue,
      );
      await tester.tap(saveFinder);
      await tester.pumpAndSettle();
      expect(find.text('設定を保存しました。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('ISSUE-79: CaptureNotificationOverlay respects custom autoDismissDuration', (tester) async {
      final ctrl = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(),
        profileManager: WebViewProfileManager(supportsMultiAccountOverride: false),
      );
      addTearDown(ctrl.dispose);
      await tester.runAsync(() => ctrl.initialize());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CaptureNotificationOverlay(
              controller: ctrl,
              autoDismissDuration: const Duration(milliseconds: 500),
              onInspectSession: (_) {},
            ),
          ),
        ),
      );

      await tester.runAsync(() async {
        await ctrl.setWebViewContentMode(WebViewContentMode.image);
        await ctrl.updateSettings(
          ctrl.settings.copyWith(autoCaptureWebviewImages: true),
        );
        final fakeWebCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(ctrl.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
          ),
        );
        ctrl.registerWebController(0, fakeWebCtrl);
        ctrl.updateWebPaneVisitedUrl(0, ctrl.activeAiStudioUrl);
        final captured = await ctrl.handleWebviewCapturedImage(
          paneIndex: 0,
          base64Data: base64Encode(
            Uint8List(2048)..setRange(0, valid1x1Png.length, valid1x1Png),
          ),
          mimeType: 'image/png',
          isAutoCapture: true,
        );
        expect(captured, isTrue);
      });
      await tester.pump();
      expect(find.text('精査比較'), findsOneWidget);

      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 650)),
      );
      await tester.pumpAndSettle();
      expect(find.text('精査比較'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
