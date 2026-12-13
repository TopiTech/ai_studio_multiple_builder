import 'dart:convert';
import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/screens/settings_screen.dart';
import 'package:ai_studio_multiple_builder/screens/workspace_screen.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/pane_override_dialog.dart';
import 'package:ai_studio_multiple_builder/widgets/prompt_library_sheets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  LibraryRepository.ensureInitialized();

  setUp(() {
    InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
      'MasterPromptBar supports templates, history, and variation preview',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final requests = <String>[];
    late Directory tempDir;
    late LibraryRepository repo;
    late WorkspaceController controller;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('p5_ui_prompt_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final settingsService = SettingsService();
      await settingsService.save(
        const AppSettings(
          defaultMode: WorkspaceMode.api,
          defaultLayout: PaneLayout.dual,
          geminiApiKey: 'AIzaTestKey',
        ),
      );
      controller = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((request) async {
            final decoded = jsonDecode(request.body) as Map<String, dynamic>;
            final contents = decoded['contents'] as List<dynamic>;
            final parts = (contents.first as Map<String, dynamic>)['parts']
                as List<dynamic>;
            requests.add(
              (parts.first as Map<String, dynamic>)['text'] as String,
            );
            return http.Response(
              jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {
                          'inlineData': {
                            'mimeType': 'image/png',
                            'data': base64Encode(valid1x1Png),
                          },
                        },
                      ],
                    },
                  },
                ],
              }),
              200,
            );
          }),
        ),
      );
      await controller.initialize();
    });

    addTearDown(() async {
      controller.dispose();
      await tester.runAsync(() async {
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      });
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkspaceScreen(
            controller: controller,
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Enter prompt and open Templates modal to save & apply
    final promptField = find.byType(TextField).first;
    await tester.enterText(promptField, 'A {sunny|rainy} street');
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('prompt_templates_button')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('現在の入力を保存'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('template_title_field')),
      'Street Weather',
    );
    await tester.enterText(
      find.byKey(const ValueKey('template_category_field')),
      'Scene',
    );
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 50; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (controller.promptTemplates.isNotEmpty) break;
    }
    await tester.pumpAndSettle();

    expect(controller.promptTemplates, hasLength(1));
    expect(find.text('Street Weather'), findsOneWidget);
    expect(find.text('Scene'), findsNWidgets(2));

    await tester.tap(find.text('置換'));
    await tester.pumpAndSettle();
    ScaffoldMessenger.maybeOf(
      tester.element(find.byType(WorkspaceScreen)),
    )?.clearSnackBars();
    await tester.pumpAndSettle();

    // Enable variation toggle and check live preview
    await tester.tap(find.byKey(const ValueKey('prompt_variation_toggle')));
    await tester.pumpAndSettle();

    expect(find.textContaining('画面1: A sunny street'), findsOneWidget);
    expect(find.textContaining('画面2: A rainy street'), findsOneWidget);

    // Broadcast and verify history records original template
    await tester.ensureVisible(find.text('並列生成'));
    await tester.tap(find.text('並列生成'));
    for (var i = 0; i < 50; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (requests.length >= 2 &&
          controller.promptHistory.isNotEmpty &&
          !controller.isBroadcasting &&
          !controller.isRefreshingLibrary) {
        break;
      }
    }
    await tester.pumpAndSettle();

    expect(requests.toSet(), {'A sunny street', 'A rainy street'});

    await tester.tap(find.byKey(const ValueKey('prompt_history_button')));
    await tester.pumpAndSettle();
    expect(find.text('A {sunny|rainy} street'), findsNWidgets(2));
    await tester.tap(find.text('挿入'));
    await tester.pumpAndSettle();
  });

  testWidgets(
      'Ctrl+V attaches clipboard PNG and ApiPaneGrid edits per-pane override',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempDir;
    late LibraryRepository repo;
    late WorkspaceController controller;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('p5_ui_ctrlv_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final settingsService = SettingsService();
      await settingsService.save(
        const AppSettings(
          defaultMode: WorkspaceMode.api,
          defaultLayout: PaneLayout.dual,
          advancedMode: true,
        ),
      );
      controller = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        imagePlatformActions: ImagePlatformActions(
          clipboardFilesReader: () async => const [],
          clipboardImageReader: () async => valid1x1Png,
        ),
        tempDirectoryProvider: () => Directory(p.join(tempDir.path, 'clip')),
      );
      await controller.initialize();
    });

    addTearDown(() async {
      controller.dispose();
      await tester.runAsync(() async {
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      });
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkspaceScreen(
            controller: controller,
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Focus prompt input and send Ctrl+V
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    await tester.runAsync(() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    expect(controller.referenceImages.length, 1);

    // Open pane 2 override dialog
    await tester.tap(find.byKey(const ValueKey('api_pane_override_button_1')));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey('pane_override_model_dropdown')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Nano Banana Pro').last);
    await tester.pumpAndSettle();

    await tester.runAsync(() async {
      await tester.tap(find.text('適用'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    expect(
      controller.paneOverrideForPane(1)?.modelId,
      'gemini-3-pro-image',
    );
  });

  testWidgets('SettingsScreen supports 4 account labels when multi mode active',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempDir;
    late LibraryRepository repo;
    late WorkspaceController controller;
    late WebViewProfileManager profileManager;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('p5_ui_acct4_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final fakeEnvs = {
        for (var i = 0; i < 4; i++)
          i: WebViewEnvironment.fromPlatform(
            platform: FakePlatformWebViewEnvironment('ui-env-$i'),
          ),
      };
      profileManager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        initialEnvironments: {0: fakeEnvs[0]},
        environmentFactoryOverride: (acct) async => fakeEnvs[acct],
        clearCookiesOverride: (_, _) async => true,
      );
      final settingsService = SettingsService();
      controller = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: profileManager,
      );
      await controller.initialize();
    });

    addTearDown(() async {
      controller.dispose();
      await profileManager.dispose();
      await tester.runAsync(() async {
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      });
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SettingsScreen(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('最大4アカウント'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.text('最大4アカウント'));
    await tester.pumpAndSettle();
    expect(find.text('最大4アカウント'), findsOneWidget);
    await tester.tap(find.text('最大4アカウント'));
    await tester.pump();
    await tester.runAsync(() async {
      for (
        var i = 0;
        i < 40 &&
            controller.settings.webViewAccountMode != WebViewAccountMode.multi;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    });
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.widgetWithText(TextField, 'アカウント3 表示名'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'アカウント3 表示名'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'アカウント4 表示名'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(TextField, 'アカウント3 表示名'),
      'Sub3',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'アカウント4 表示名'),
      'Sub4',
    );
    await tester.scrollUntilVisible(
      find.text('設定を保存'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.text('設定を保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('設定を保存'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 40 && controller.settings.account3Label != 'Sub3'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    });
    await tester.pumpAndSettle();

    expect(controller.settings.account3Label, 'Sub3');
    expect(controller.settings.account4Label, 'Sub4');
  });

  testWidgets(
      'showPaneOverrideDialog resets resolution and thinking FormFields cleanly across incompatible model switches',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempDir;
    late LibraryRepository repo;
    late WorkspaceController controller;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('p5_ui_override_reset_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final settingsService = SettingsService();
      await settingsService.save(
        const AppSettings(
          defaultMode: WorkspaceMode.api,
          defaultLayout: PaneLayout.dual,
          geminiApiKey: 'AIzaTestKey',
          advancedMode: true,
        ),
      );
      controller = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
    });

    addTearDown(() async {
      controller.dispose();
      await tester.runAsync(() async {
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      });
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkspaceScreen(
            controller: controller,
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('api_pane_override_button_0')));
    await tester.pumpAndSettle();

    // Select Nano Banana 3, then 8K resolution and medium thinking.
    await tester.tap(find.byKey(const ValueKey('pane_override_model_dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nano Banana 3 (推奨)').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('pane_override_resolution_dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('8K').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('pane_override_thinking_dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('標準').last);
    await tester.pumpAndSettle();

    // Switch to Nano Banana 2 (Flash Image): 8K & medium are unsupported -> both reset cleanly.
    await tester.tap(find.byKey(const ValueKey('pane_override_model_dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nano Banana 2 (Flash Image)').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final resDropdown = tester.widget<DropdownButtonFormField<ImageResolution?>>(
      find.descendant(
        of: find.byKey(const ValueKey('pane_override_resolution_dropdown')),
        matching: find.byType(DropdownButtonFormField<ImageResolution?>),
      ),
    );
    expect(resDropdown.initialValue, isNull);

    // Also switch to Gemini 2.5 Flash Image (thinking unsupported) and pick minimal first? Wait: verify 2.5 Flash locks cleanly.
    await tester.tap(find.byKey(const ValueKey('pane_override_model_dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gemini 2.5 Flash Image').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('このモデルの思考強度は固定です'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.text('適用'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    final saved = controller.paneOverrideForPane(0);
    expect(saved?.modelId, 'gemini-2.5-flash-image');
    expect(saved?.imageResolution, isNull);
    expect(saved?.thinkingLevel, isNull);
  });

  testWidgets(
      'Batch5: PromptTemplatesModal handles narrow 320px width and long category badge without overflow, and PaneOverrideDialog normalizes empty modelId',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tempDir;
    late LibraryRepository repo;
    late WorkspaceController controller;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('p5_batch5_ui_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final settingsService = SettingsService();
      await settingsService.save(
        const AppSettings(
          defaultMode: WorkspaceMode.api,
          defaultLayout: PaneLayout.dual,
          geminiApiKey: 'AIzaTestKey',
          advancedMode: true,
        ),
      );
      controller = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: WebViewProfileManager(
          supportsMultiAccountOverride: false,
        ),
      );
      await controller.initialize();
      await controller.savePromptTemplate(
        title: 'Narrow Viewport Template',
        content: 'prompt content',
        category: 'VeryLongCategoryNameThatShouldBeEllipsizedSafelyWithoutOverflow',
      );
      // Inject an override with empty-string modelId alongside non-null resolution.
      await controller.updateSettings(
        controller.settings.copyWith(
          paneGenerationOverrides: const [
            PaneGenerationOverride(
              modelId: '',
              imageResolution: ImageResolution.twoK,
            ),
            null,
            null,
            null,
          ],
        ),
      );
    });

    addTearDown(() async {
      controller.dispose();
      await tester.runAsync(() async {
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      });
    });

    final promptCtrl = TextEditingController();
    addTearDown(promptCtrl.dispose);

    final errors = <FlutterErrorDetails>[];
    final prevOnError = FlutterError.onError;
    FlutterError.onError = errors.add;
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  TextButton(
                    onPressed: () => showPromptTemplatesModal(
                      ctx,
                      controller: controller,
                      promptController: promptCtrl,
                    ),
                    child: const Text('open_templates'),
                  ),
                  TextButton(
                    onPressed: () => showPaneOverrideDialog(
                      ctx,
                      controller: controller,
                      paneIndex: 0,
                    ),
                    child: const Text('open_override'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('open_templates'));
      await tester.pumpAndSettle();
      expect(find.text('Narrow Viewport Template'), findsOneWidget);

      Navigator.of(tester.element(find.text('Narrow Viewport Template'))).pop();
      await tester.pumpAndSettle();

      await tester.tap(find.text('open_override'));
      await tester.pumpAndSettle();
      expect(find.text('画面1 の個別設定'), findsOneWidget);

      expect(errors, isEmpty);
    } finally {
      FlutterError.onError = prevOnError;
    }
  });
}
