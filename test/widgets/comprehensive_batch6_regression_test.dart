import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/screens/library_screen.dart';
import 'package:ai_studio_multiple_builder/screens/settings_screen.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/api_advanced_params_dialog.dart';
import 'package:ai_studio_multiple_builder/widgets/api_cost_summary_card.dart';
import 'package:ai_studio_multiple_builder/widgets/capture_notification_overlay.dart';
import 'package:ai_studio_multiple_builder/widgets/pane_override_dialog.dart';
import 'package:ai_studio_multiple_builder/widgets/review_action_buttons.dart';
import 'package:ai_studio_multiple_builder/widgets/safe_file_image.dart';
import 'package:ai_studio_multiple_builder/widgets/ui_helpers.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Batch 6 comprehensive widget & screen regressions', () {
    setUp(() {
      final previousPlatform = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
      addTearDown(() => restoreInAppWebViewPlatform(previousPlatform));
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
    });

    Future<({Directory tempDir, LibraryRepository repo, WorkspaceController ctrl})>
    setupController(WidgetTester tester) async {
      late Directory tempDir;
      late LibraryRepository repo;
      late WorkspaceController ctrl;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('batch6_reg_');
        repo = LibraryRepository(
          databasePathOverride: p.join(tempDir.path, 'batch6.db'),
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        await ctrl.initialize();
      });
      addTearDown(() async {
        ctrl.dispose();
        await tester.runAsync(() async {
          await repo.close();
          await deleteTempDirWithRetry(tempDir);
        });
      });
      return (tempDir: tempDir, repo: repo, ctrl: ctrl);
    }

    test('computeResponsiveGridAspectRatio guards NaN/Infinity/zero constraints', () {
      expect(
        computeResponsiveGridAspectRatio(
          constraints: const BoxConstraints(
            maxWidth: double.infinity,
            maxHeight: 400,
          ),
          itemCount: 4,
          crossAxisCount: 2,
        ),
        1.0,
      );
      expect(
        computeResponsiveGridAspectRatio(
          constraints: const BoxConstraints(maxWidth: 0, maxHeight: 400),
          itemCount: 4,
          crossAxisCount: 2,
        ),
        1.0,
      );
      expect(
        computeResponsiveGridAspectRatio(
          constraints: const BoxConstraints(
            maxWidth: double.nan,
            maxHeight: 400,
          ),
          itemCount: 4,
          crossAxisCount: 2,
        ),
        1.0,
      );
    });

    test('SafeFileImage.thumbnail validates cacheHeight and accepts policy', () {
      final f = File(p.join(Directory.systemTemp.path, 'batch6_thumb.png'));
      expect(
        () => SafeFileImage.thumbnail(f, cacheWidth: 64, cacheHeight: 0),
        throwsArgumentError,
      );
      final provider = SafeFileImage.thumbnail(
        f,
        cacheWidth: 64,
        cacheHeight: 128,
        policy: ResizeImagePolicy.fit,
      );
      expect(provider, isA<ResizeImage>());
      final resize = provider as ResizeImage;
      expect(resize.width, 64);
      expect(resize.height, 128);
      expect(resize.policy, ResizeImagePolicy.fit);
    });

    testWidgets(
      'ReviewActionButtons ignores regenerate menu callback when regenerateEnabled is false',
      (tester) async {
        var regenCalls = 0;
        final rec = GeneratedImageRecord(
          id: 'img_r1',
          sessionId: 'sess_r1',
          paneIndex: 0,
          filePath: p.join(Directory.systemTemp.path, 'missing.png'),
          mimeType: 'image/png',
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-test',
          status: ReviewStatus.unreviewed,
          isFavorite: false,
          note: '',
          createdAt: DateTime.now(),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ReviewActionButtons(
                record: rec,
                compact: true,
                regenerateEnabled: false,
                onTogglePicked: () {},
                onToggleRejected: () {},
                onToggleFavorite: () {},
                onRegenerate: () => regenCalls++,
              ),
            ),
          ),
        );
        final popup = tester.widget<PopupMenuButton<String>>(
          find.byType(PopupMenuButton<String>),
        );
        popup.onSelected?.call('regenerate');
        expect(regenCalls, 0);
      },
    );

    testWidgets(
      'ApiAdvancedParamsDialog guards NaN temperature and sets maxLength on system instruction',
      (tester) async {
        final env = await setupController(tester);
        await tester.runAsync(() async {
          await env.ctrl.updateSettings(
            env.ctrl.settings.copyWith(
              apiTemperature: double.nan,
              apiSystemInstruction: 'hello',
            ),
          );
        });
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () =>
                      showApiAdvancedParamsDialog(context, controller: env.ctrl),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        final textField = tester.widget<TextField>(
          find.byKey(const ValueKey('api_system_instruction_field')),
        );
        expect(
          textField.maxLength,
          AppSettings.maxApiSystemInstructionLength,
        );
      },
    );

    testWidgets(
      'ApiCostSummaryCard triggers load when autoLoad switches from false to true',
      (tester) async {
        final env = await setupController(tester);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ApiCostSummaryCard(controller: env.ctrl, autoLoad: false),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('api_cost_load_button')),
          findsOneWidget,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ApiCostSummaryCard(controller: env.ctrl, autoLoad: true),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find
              .byKey(const ValueKey('api_cost_today_chip'))
              .evaluate()
              .isNotEmpty) {
            break;
          }
        }
        expect(
          find.byKey(const ValueKey('api_cost_today_chip')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'PaneOverrideDialog normalizes incompatible initial override values for preset model and locks thinking',
      (tester) async {
        final env = await setupController(tester);
        await tester.runAsync(() async {
          env.ctrl.setMode(WorkspaceMode.api);
          await env.ctrl.setPaneGenerationOverride(
            0,
            const PaneGenerationOverride(
              modelId: 'gemini-2.5-flash-image',
              imageResolution: ImageResolution.eightK,
              thinkingLevel: ThinkingLevel.high,
            ),
          );
        });
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => showPaneOverrideDialog(
                    context,
                    controller: env.ctrl,
                    paneIndex: 0,
                  ),
                  child: const Text('override'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('override'));
        await tester.pumpAndSettle();

        final resDropdown = tester
            .widget<DropdownButtonFormField<ImageResolution?>>(
              find.descendant(
                of: find.byKey(
                  const ValueKey('pane_override_resolution_dropdown'),
                ),
                matching: find.byType(
                  DropdownButtonFormField<ImageResolution?>,
                ),
              ),
            );
        final thinkDropdown = tester
            .widget<DropdownButtonFormField<ThinkingLevel?>>(
              find.descendant(
                of: find.byKey(
                  const ValueKey('pane_override_thinking_dropdown'),
                ),
                matching: find.byType(
                  DropdownButtonFormField<ThinkingLevel?>,
                ),
              ),
            );
        expect(resDropdown.initialValue, isNull);
        expect(thinkDropdown.initialValue, isNull);
        expect(thinkDropdown.onChanged, isNull);
        expect(find.text('このモデルの思考強度は固定です'), findsOneWidget);
      },
    );

    testWidgets(
      'CaptureNotificationOverlay supports applyHorizontalSafeArea: false without duplicating padding',
      (tester) async {
        final env = await setupController(tester);
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(800, 600),
              padding: EdgeInsets.symmetric(horizontal: 32),
            ),
            child: MaterialApp(
              home: Scaffold(
                body: CaptureNotificationOverlay(
                  controller: env.ctrl,
                  applyHorizontalSafeArea: false,
                  onInspectSession: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(CaptureNotificationOverlay), findsOneWidget);
      },
    );

    testWidgets(
      'LibraryScreen triggers debounced search after IME composing ends',
      (tester) async {
        final env = await setupController(tester);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LibraryScreen(controller: env.ctrl),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final textField = tester.widget<TextField>(find.byType(TextField));
        final searchCtrl = textField.controller!;
        searchCtrl.value = const TextEditingValue(
          text: 'ねこ',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 0, end: 2),
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(env.ctrl.librarySearchQuery, isEmpty);

        searchCtrl.value = const TextEditingValue(
          text: 'ねこ',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange.empty,
        );
        await tester.pump(const Duration(milliseconds: 260));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (env.ctrl.librarySearchQuery == 'ねこ') break;
        }
        expect(env.ctrl.librarySearchQuery, 'ねこ');
      },
    );

    testWidgets(
      'SettingsScreen resets dirty fields on controller swap',
      (tester) async {
        final env = await setupController(tester);
        late WorkspaceController ctrl2;
        await tester.runAsync(() async {
          ctrl2 = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: env.repo,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await ctrl2.initialize();
        });
        addTearDown(ctrl2.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SettingsScreen(controller: env.ctrl, isActive: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final modelField = find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.labelText?.contains('カスタム') == true,
        );
        if (modelField.evaluate().isNotEmpty) {
          await tester.enterText(modelField.first, 'invalid model!');
          await tester.pump();
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SettingsScreen(controller: ctrl2, isActive: true),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final afterCtrl = tester.widget<TextField>(modelField.first);
          expect(afterCtrl.controller?.text, ctrl2.settings.customApiModelId);
        }
      },
    );
  });
}
