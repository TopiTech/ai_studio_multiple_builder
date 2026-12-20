import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/screens/library_screen.dart';
import 'package:ai_studio_multiple_builder/screens/settings_screen.dart';
import 'package:ai_studio_multiple_builder/screens/workspace_screen.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/api_cost_summary_card.dart';
import 'package:ai_studio_multiple_builder/widgets/api_pane_grid.dart';
import 'package:ai_studio_multiple_builder/widgets/master_prompt_bar.dart';
import 'package:ai_studio_multiple_builder/widgets/pane_override_dialog.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

http.Response _okApiImage() {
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
}

Future<void> _pumpUntilIdle(
  WidgetTester tester,
  bool Function() isDone,
) async {
  for (var i = 0; i < 60 && !isDone(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  LibraryRepository.ensureInitialized();

  setUp(() {
    final previousPlatform = InAppWebViewPlatform.instance;
    InAppWebViewPlatform.instance = FakeInAppWebViewPlatform();
    addTearDown(() => restoreInAppWebViewPlatform(previousPlatform));
    SharedPreferences.setMockInitialValues({});
  });

  group('Phase 6 UI tests', () {
    testWidgets(
      'MasterPromptBar shows live cost estimate and aborts hanging generation via cancel button',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late LibraryRepository repo;
        late WorkspaceController controller;
        final requestStarted = Completer<void>();

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_ui_cancel_');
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
              apiModelId: 'gemini-nano-banana-3',
              imageResolution: ImageResolution.oneK,
            ),
          );
          controller = WorkspaceController(
            settingsService: settingsService,
            libraryRepository: repo,
            geminiApiService: GeminiApiService(
              maxRetries: 0,
              transientClientFactory: () => MockClient((request) async {
                if (!requestStarted.isCompleted) requestStarted.complete();
                return Completer<http.Response>().future;
              }),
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

        final estLabel = tester.widget<Text>(
          find.byKey(const ValueKey('api_cost_estimate_label')),
        );
        expect(estLabel.data, contains('2枚'));
        expect(estLabel.data, contains('0.034'));
        expect(estLabel.data, contains('0.07'));

        await tester.enterText(find.byType(TextField).first, 'cancel test');
        await tester.pump();
        await tester.tap(find.text('並列生成'));
        await tester.runAsync(() => requestStarted.future);
        await tester.pump();

        expect(find.byKey(const ValueKey('api_cancel_button')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('api_pane_cancel_button_0')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('api_cancel_button')));
        await _pumpUntilIdle(tester, () => !controller.isBroadcasting);
        await tester.pumpAndSettle();

        expect(controller.paneStates[0].apiError, isNull);
        expect(controller.paneStates[0].lastStatusMessage, '中止済み');
      },
    );

    testWidgets(
      'GenerationSettingsBar opens advanced parameters dialog and saves systemInstruction & temperature',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late LibraryRepository repo;
        late WorkspaceController controller;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_ui_adv_');
          repo = LibraryRepository(
            databasePathOverride: p.join(tempDir.path, 'repo.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'images')),
          );
          final settingsService = SettingsService();
          await settingsService.save(
            const AppSettings(
              defaultMode: WorkspaceMode.api,
              defaultLayout: PaneLayout.single,
              geminiApiKey: 'AIzaTestKey',
              advancedMode: true,
            ),
          );
          controller = WorkspaceController(
            settingsService: settingsService,
            libraryRepository: repo,
            geminiApiService: GeminiApiService(
              httpClient: MockClient((_) async => _okApiImage()),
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

        await tester.tap(
          find.byKey(const ValueKey('api_advanced_params_button')),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const ValueKey('api_system_instruction_field')),
          'Use pastel watercolor',
        );
        await tester.tap(find.byKey(const ValueKey('api_temperature_switch')));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey('api_advanced_params_save_button')),
        );
        await _pumpUntilIdle(
          tester,
          () => controller.settings.apiSystemInstruction == 'Use pastel watercolor',
        );
        await tester.pumpAndSettle();

        expect(
          controller.settings.apiSystemInstruction,
          'Use pastel watercolor',
        );
        expect(controller.settings.apiTemperature, closeTo(1.0, 1e-6));
        expect(find.text('System/Temp 適用中'), findsOneWidget);
      },
    );

    testWidgets(
      'WorkspaceScreen API continuous batch bar executes rounds with target & cost limit',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late LibraryRepository repo;
        late WorkspaceController controller;
        var apiCalls = 0;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_ui_batch_');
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
              maxRetries: 0,
              transientClientFactory: () => MockClient((_) async {
                apiCalls++;
                return _okApiImage();
              }),
            ),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await controller.initialize();
          controller.setApiAutoBatchTargetCount(2);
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

        expect(find.byKey(const ValueKey('api_auto_batch_bar')), findsOneWidget);

        await tester.enterText(find.byType(TextField).first, 'continuous test');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('api_batch_start_button')));

        await _pumpUntilIdle(
          tester,
          () => !controller.isApiAutoBatchRunning && !controller.isBroadcasting,
        );
        await tester.pumpAndSettle();

        expect(apiCalls, 2);
        expect(controller.apiAutoBatchGeneratedCount, 2);
      },
    );

    testWidgets(
      'SettingsScreen & LibraryScreen display ApiCostSummaryCard, toggle autoResize, and clear logs',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late LibraryRepository repo;
        late WorkspaceController controller;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_ui_cost_');
          repo = LibraryRepository(
            databasePathOverride: p.join(tempDir.path, 'repo.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'images')),
          );
          await repo.recordApiCostLog(
            modelId: 'gemini-nano-banana-3',
            resolution: '1K',
            imageCount: 4,
            estimatedUsd: 0.136,
          );
          controller = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo,
            geminiApiService: GeminiApiService(),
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
              body: SettingsScreen(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('settings_auto_resize_switch')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(
          find.byKey(const ValueKey('settings_auto_resize_switch')),
        );
        await tester.tap(
          find.byKey(const ValueKey('settings_auto_resize_switch')),
        );
        await _pumpUntilIdle(
          tester,
          () => controller.settings.autoResizeReferenceImages == false,
        );
        expect(controller.settings.autoResizeReferenceImages, isFalse);

        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('api_cost_load_button')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(
          find.byKey(const ValueKey('api_cost_load_button')),
        );
        await tester.tap(find.byKey(const ValueKey('api_cost_load_button')));
        await _pumpUntilIdle(
          tester,
          () => find.byKey(const ValueKey('api_cost_today_chip')).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('4枚'), findsWidgets);

        await tester.ensureVisible(
          find.byKey(const ValueKey('api_cost_clear_button')),
        );
        await tester.tap(find.byKey(const ValueKey('api_cost_clear_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('リセット'));
        await _pumpUntilIdle(
          tester,
          () => find.text('API コストログをリセットしました。').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        final summaryAfterClear = await tester.runAsync(
          controller.getApiCostSummary,
        );
        expect(summaryAfterClear?.totalImages, 0);

        // LibraryScreen toolbar opens ApiCostSummaryCard modal as well.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LibraryScreen(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('library_api_cost_button')));
        await _pumpUntilIdle(
          tester,
          () => find.byKey(const ValueKey('api_cost_today_chip')).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.text('Gemini API 概算コスト集計'), findsOneWidget);
      },
    );

    testWidgets(
      'showPaneOverrideDialog renders custom model override without crashing and applies update',
      (tester) async {
        late Directory tempDir;
        late LibraryRepository repo;
        late WorkspaceController controller;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_override_ui_');
          repo = LibraryRepository(
            databasePathOverride: p.join(tempDir.path, 'override.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'images')),
          );
          final settingsService = SettingsService();
          await settingsService.save(
            const AppSettings(
              defaultMode: WorkspaceMode.api,
              paneGenerationOverrides: [
                PaneGenerationOverride(modelId: 'custom-experimental-img'),
                null,
                null,
                null,
              ],
            ),
          );
          controller = WorkspaceController(
            settingsService: settingsService,
            libraryRepository: repo,
            geminiApiService: GeminiApiService(),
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
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => showPaneOverrideDialog(
                    context,
                    controller: controller,
                    paneIndex: 0,
                  ),
                  child: const Text('Open Override'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open Override'));
        await tester.pumpAndSettle();

        expect(find.text('custom-experimental-img (カスタム)'), findsOneWidget);
        await tester.tap(find.text('共通に戻す'));
        await _pumpUntilIdle(
          tester,
          () => controller.paneOverrideForPane(0) == null,
        );
        expect(controller.paneOverrideForPane(0), isNull);
      },
    );

    testWidgets(
      'ApiCostSummaryCard reloads and discards stale results when controller changes',
      (tester) async {
        final gate1 = Completer<ApiCostSummary>();
        late Directory tempDir;
        late _StubCostRepo repo1;
        late _StubCostRepo repo2;
        late WorkspaceController c1;
        late WorkspaceController c2;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_cost_card_swap_');
          repo1 = _StubCostRepo(
            databasePathOverride: p.join(tempDir.path, 'r1.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'i1')),
            onGetSummary: () => gate1.future,
          );
          repo2 = _StubCostRepo(
            databasePathOverride: p.join(tempDir.path, 'r2.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'i2')),
            onGetSummary: () async => const ApiCostSummary(
              todayImages: 2,
              todayUsd: 0.05,
              monthImages: 2,
              monthUsd: 0.05,
              totalImages: 2,
              totalUsd: 0.05,
            ),
          );
          c1 = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo1,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          c2 = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo2,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await c1.initialize();
          await c2.initialize();
        });
        addTearDown(() async {
          if (!gate1.isCompleted) {
            gate1.complete(
              const ApiCostSummary(
                todayImages: 0,
                todayUsd: 0,
                monthImages: 0,
                monthUsd: 0,
                totalImages: 0,
                totalUsd: 0,
              ),
            );
          }
          c1.dispose();
          c2.dispose();
          await tester.runAsync(() async {
            await repo1.close();
            await repo2.close();
            await deleteTempDirWithRetry(tempDir);
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ApiCostSummaryCard(controller: c1)),
          ),
        );
        await tester.pump();

        // Swap controller before c1 completes.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ApiCostSummaryCard(controller: c2)),
          ),
        );
        await _pumpUntilIdle(
          tester,
          () => find.textContaining('2枚').evaluate().isNotEmpty,
        );
        expect(find.textContaining('2枚'), findsWidgets);

        // Completing stale c1 with 99 images must not overwrite c2's 2 images.
        gate1.complete(
          const ApiCostSummary(
            todayImages: 99,
            todayUsd: 9.9,
            monthImages: 99,
            monthUsd: 9.9,
            totalImages: 99,
            totalUsd: 9.9,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('99枚'), findsNothing);
        expect(find.textContaining('2枚'), findsWidgets);
      },
    );

    testWidgets(
      'ApiCostSummaryCard resets _isClearing cleanly when controller swaps mid-clear and refreshes after clear',
      (tester) async {
        final clearGate1 = Completer<void>();
        var calls1 = 0;
        var calls2 = 0;
        late Directory tempDir;
        late _StubCostRepo repo1;
        late _StubCostRepo repo2;
        late WorkspaceController c1;
        late WorkspaceController c2;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_cost_force_ref_');
          repo1 = _StubCostRepo(
            databasePathOverride: p.join(tempDir.path, 'force1.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'images1')),
            onGetSummary: () async {
              calls1++;
              return const ApiCostSummary(
                todayImages: 3,
                todayUsd: 0.12,
                monthImages: 3,
                monthUsd: 0.12,
                totalImages: 3,
                totalUsd: 0.12,
              );
            },
            onClear: () => clearGate1.future,
          );
          repo2 = _StubCostRepo(
            databasePathOverride: p.join(tempDir.path, 'force2.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'images2')),
            onGetSummary: () async {
              calls2++;
              if (calls2 == 1) {
                return const ApiCostSummary(
                  todayImages: 5,
                  todayUsd: 0.25,
                  monthImages: 5,
                  monthUsd: 0.25,
                  totalImages: 5,
                  totalUsd: 0.25,
                );
              }
              return ApiCostSummary.empty;
            },
          );
          c1 = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo1,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          c2 = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: repo2,
            geminiApiService: GeminiApiService(),
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
          );
          await c1.initialize();
          await c2.initialize();
        });
        addTearDown(() async {
          if (!clearGate1.isCompleted) {
            clearGate1.complete();
          }
          c1.dispose();
          c2.dispose();
          await tester.runAsync(() async {
            await repo1.close();
            await repo2.close();
            await deleteTempDirWithRetry(tempDir);
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ApiCostSummaryCard(controller: c1)),
          ),
        );
        await _pumpUntilIdle(
          tester,
          () => find.textContaining('3枚').evaluate().isNotEmpty,
        );

        // Start clearing on c1 while gate holds.
        await tester.tap(find.byKey(const ValueKey('api_cost_clear_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('リセット'));
        await tester.pump();

        // Swap controller to c2 mid-clear: c2 must load and enable its clear button.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ApiCostSummaryCard(controller: c2)),
          ),
        );
        await _pumpUntilIdle(
          tester,
          () => find.textContaining('5枚').evaluate().isNotEmpty,
        );
        final clearBtnOnC2 = tester.widget<OutlinedButton>(
          find.byKey(const ValueKey('api_cost_clear_button')),
        );
        expect(clearBtnOnC2.onPressed, isNotNull);

        // Late completion of c1 clear must not show stale SnackBar on c2.
        clearGate1.complete();
        await tester.pump();
        expect(find.text('API コストログをリセットしました。'), findsNothing);

        // Clear on c2 refreshes cleanly to 0枚.
        await tester.tap(find.byKey(const ValueKey('api_cost_clear_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('リセット'));
        await _pumpUntilIdle(
          tester,
          () => find.text('API コストログをリセットしました。').evaluate().isNotEmpty,
        );
        await _pumpUntilIdle(tester, () => calls2 >= 2);
        await tester.pumpAndSettle();
        expect(find.textContaining('0枚'), findsWidgets);
        expect(calls1, 1);
      },
    );

    testWidgets(
      'ISSUE-009: PaneOverrideDialog unlocks resolution & thinking for custom model, ApiPaneGrid deduplicates downloads & locks busy overrides, WorkspaceScreen locks layout, and MasterPromptBar locks busy chips',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1400, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final saveStarted = Completer<void>();
        final saveGate = Completer<Uri?>();
        var saveCalls = 0;

        final reqStarted = Completer<void>();
        final reqGate = Completer<void>();
        final service = GeminiApiService(
          maxRetries: 0,
          transientClientFactory: () => MockClient((_) async {
            if (!reqStarted.isCompleted) reqStarted.complete();
            await reqGate.future;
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
        );

        late Directory tempDir;
        late LibraryRepository localRepo;
        late WorkspaceController ctrl;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_issue009_');
          localRepo = LibraryRepository(
            databasePathOverride: p.join(tempDir.path, 'issue009.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'images')),
          );
          ctrl = WorkspaceController(
            settingsService: SettingsService(),
            libraryRepository: localRepo,
            geminiApiService: service,
            profileManager: WebViewProfileManager(
              supportsMultiAccountOverride: false,
            ),
            imagePlatformActions: ImagePlatformActions(
              saveFileLauncher: ({
                required fileName,
                required bytes,
                required mimeType,
                dialogTitle,
                initialDirectory,
              }) async {
                saveCalls++;
                if (!saveStarted.isCompleted) saveStarted.complete();
                return saveGate.future;
              },
            ),
          );
          await ctrl.initialize();
          await ctrl.updateSettings(
            ctrl.settings.copyWith(
              geminiApiKey: 'AIzaIssue009UiKey',
              advancedMode: true,
            ),
          );
          await ctrl.setPaneGenerationOverride(
            0,
            const PaneGenerationOverride(
              modelId: 'gemini-custom-model-v9',
              imageResolution: ImageResolution.eightK,
              thinkingLevel: ThinkingLevel.high,
            ),
          );
          ctrl.setMode(WorkspaceMode.api);

          // Seed a session so ApiPaneGrid has a downloadable image on pane 0.
          final session = await localRepo.createSession(
            prompt: 'seed pane 0 image',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-custom-model-v9',
            aspectRatio: '1:1',
          );
          await localRepo.saveImageBytes(
            sessionId: session.id,
            paneIndex: 0,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-custom-model-v9',
          );
          await ctrl.refreshLibrary();
          await ctrl.restoreSessionToWorkspace(ctrl.sessions.single);
        });
        addTearDown(() async {
          if (!reqGate.isCompleted) reqGate.complete();
          if (!saveGate.isCompleted) saveGate.complete(null);
          ctrl.dispose();
          service.dispose();
          await tester.runAsync(() async {
            await localRepo.close();
            await deleteTempDirWithRetry(tempDir);
          });
        });

        // 1. Custom model in PaneOverrideDialog keeps all resolutions and thinking levels unlocked.
        final overridePromptCtrl = TextEditingController();
        addTearDown(overridePromptCtrl.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ApiPaneGrid(
                controller: ctrl,
                promptController: overridePromptCtrl,
                onInspectSession: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('api_pane_override_button_0')));
        await tester.pumpAndSettle();

        final resDropdown = tester.widget<DropdownButtonFormField<ImageResolution?>>(
          find.descendant(
            of: find.byKey(const ValueKey('pane_override_resolution_dropdown')),
            matching: find.byType(DropdownButtonFormField<ImageResolution?>),
          ),
        );
        final thinkDropdown = tester.widget<DropdownButtonFormField<ThinkingLevel?>>(
          find.descendant(
            of: find.byKey(const ValueKey('pane_override_thinking_dropdown')),
            matching: find.byType(DropdownButtonFormField<ThinkingLevel?>),
          ),
        );
        expect(resDropdown.initialValue, ImageResolution.eightK);
        expect(thinkDropdown.initialValue, ThinkingLevel.high);
        expect(thinkDropdown.onChanged, isNotNull);

        await tester.tap(find.text('キャンセル'));
        await tester.pumpAndSettle();

        // 2. WorkspaceScreen disables layoutSelector (wide) & apiLayoutButton (compact) & ApiPaneGrid disables override button during single-pane API regen.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(
                controller: ctrl,
                onOpenSettings: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final regenFuture = ctrl.regenerateSingleApiPane(
          paneIndex: 0,
          prompt: 'wide layout busy guard',
        );
        await tester.runAsync(() => reqStarted.future);
        await tester.pump();

        final wideLayoutSelector = tester.widget<SegmentedButton<PaneLayout>>(
          find.byType(SegmentedButton<PaneLayout>),
        );
        expect(wideLayoutSelector.onSelectionChanged, isNull);

        final busyOverrideBtn = tester.widget<IconButton>(
          find.byKey(const ValueKey('api_pane_override_button_0')),
        );
        expect(busyOverrideBtn.onPressed, isNull);

        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(700, 900);
        addTearDown(tester.view.reset);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final compactLayoutMenu = tester.widget<PopupMenuButton<PaneLayout>>(
          find.byType(PopupMenuButton<PaneLayout>),
        );
        expect(compactLayoutMenu.enabled, isFalse);

        tester.view.physicalSize = const Size(1400, 900);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        reqGate.complete();
        for (var i = 0; i < 60 && ctrl.hasActiveApiGeneration; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await regenFuture;
        await tester.pumpAndSettle();

        // 3. Overlapping clicks on ApiPaneGrid download button do not start a second export.
        ctrl.setLayout(PaneLayout.single);
        final downloadPromptCtrl = TextEditingController();
        addTearDown(downloadPromptCtrl.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ApiPaneGrid(
                controller: ctrl,
                promptController: downloadPromptCtrl,
                onInspectSession: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final downloadBtn = find.byTooltip('画像をダウンロード').first;
        await tester.tap(downloadBtn);
        for (var i = 0; i < 40 && !saveStarted.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(saveStarted.isCompleted, isTrue);
        // While exporting, ApiPaneGrid removes/disables download trigger so overlapping exports cannot fire.
        expect(find.byTooltip('画像をダウンロード'), findsNothing);
        expect(saveCalls, 1);

        saveGate.complete(Uri.file(p.join(tempDir.path, 'exported.png')));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
        expect(find.byTooltip('画像をダウンロード'), findsOneWidget);

        // 4. MasterPromptBar disables pane target & 自動送信 chips while busy.
        final webBroadcastGate = Completer<void>();
        final fakeCtrl = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(ctrl.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (_) async {
              await webBroadcastGate.future;
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'filesInjected': 0,
                  'promptInjected': true,
                  'submitted': true,
                  'submitMethod': 'button.click',
                  'rateLimited': false,
                  'error': null,
                }),
              );
            },
          ),
        );
        addTearDown(() {
          if (!webBroadcastGate.isCompleted) webBroadcastGate.complete();
        });
        ctrl.setMode(WorkspaceMode.webview);
        ctrl.setLayout(PaneLayout.quad);
        ctrl.registerWebController(0, fakeCtrl);
        ctrl.updateWebPaneVisitedUrl(0, ctrl.activeAiStudioUrl);
        final busyPromptCtrl = TextEditingController();
        addTearDown(busyPromptCtrl.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListenableBuilder(
                listenable: ctrl,
                builder: (_, _) => MasterPromptBar(
                  controller: ctrl,
                  promptController: busyPromptCtrl,
                  onOpenSettings: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final webBroadcastFuture = ctrl.broadcastPromptAndImages(
          prompt: 'busy webview chip check',
        );
        await tester.pump();

        final pane1Chip = tester.widget<FilterChip>(
          find.widgetWithText(FilterChip, '画面1'),
        );
        final autoSubmitChip = tester.widget<FilterChip>(
          find.widgetWithText(FilterChip, '自動送信'),
        );
        expect(pane1Chip.onSelected, isNull);
        expect(autoSubmitChip.onSelected, isNull);

        webBroadcastGate.complete();
        for (var i = 0; i < 60 && ctrl.isAnyBatchOrBroadcastRunning; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await webBroadcastFuture;
        await tester.pumpAndSettle();

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'Batch5: confirmation dialogs abort when widget.controller changes mid-dialog, SettingsScreen ignores stale testConnection, and compact WebView bar disables busy controls',
      (tester) async {
        tester.view.physicalSize = const Size(500, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory tempDir;
        late _StubCostRepo repoA;
        late _StubCostRepo repoB;
        var clearBCount = 0;
        final testConnGate = Completer<http.Response>();

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('p6_batch5_swap_');
          repoA = _StubCostRepo(
            databasePathOverride: p.join(tempDir.path, 'a.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'a_imgs')),
            onGetSummary: () async => const ApiCostSummary(
              todayUsd: 0.1,
              todayImages: 1,
              monthUsd: 0.1,
              monthImages: 1,
              totalUsd: 0.2,
              totalImages: 2,
            ),
          );
          repoB = _StubCostRepo(
            databasePathOverride: p.join(tempDir.path, 'b.db'),
            storageDirOverride: Directory(p.join(tempDir.path, 'b_imgs')),
            onGetSummary: () async => const ApiCostSummary(
              todayUsd: 0.5,
              todayImages: 5,
              monthUsd: 0.5,
              monthImages: 5,
              totalUsd: 1.0,
              totalImages: 10,
            ),
            onClear: () async {
              clearBCount++;
            },
          );
        });

        final ctrlA = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repoA,
          geminiApiService: GeminiApiService(
            httpClient: MockClient((_) => testConnGate.future),
          ),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        final ctrlB = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repoB,
          geminiApiService: GeminiApiService(
            httpClient: MockClient((_) async => http.Response('{}', 200)),
          ),
          profileManager: WebViewProfileManager(
            supportsMultiAccountOverride: false,
          ),
        );
        await tester.runAsync(() async {
          await ctrlA.initialize();
          await ctrlB.initialize();
          await ctrlA.updateSettings(
            ctrlA.settings.copyWith(geminiApiKey: 'AIzaTestKeyA'),
          );
        });
        addTearDown(() async {
          if (!testConnGate.isCompleted) {
            testConnGate.complete(http.Response('{"displayName":"ModelA"}', 200));
          }
          ctrlA.dispose();
          ctrlB.dispose();
          await tester.runAsync(() async {
            await repoA.close();
            await repoB.close();
            await deleteTempDirWithRetry(tempDir);
          });
        });

        // 1. ApiCostSummaryCard aborts clear when controller swaps while confirmation dialog is open.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ApiCostSummaryCard(controller: ctrlA)),
          ),
        );
        await _pumpUntilIdle(
          tester,
          () => find
              .byKey(const ValueKey('api_cost_clear_button'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('api_cost_clear_button')));
        await tester.pumpAndSettle();
        expect(find.text('API コスト履歴をリセット'), findsOneWidget);

        // Swap controller behind the open dialog.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ApiCostSummaryCard(controller: ctrlB)),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('リセット'));
        await tester.pumpAndSettle();
        expect(clearBCount, 0);

        // 2. SettingsScreen resets _testingConnection and ignores stale result when controller swaps.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SettingsScreen(controller: ctrlA)),
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('API 接続テスト'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(find.text('API 接続テスト'));
        await tester.tap(find.text('API 接続テスト'));
        await tester.pump();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SettingsScreen(controller: ctrlB)),
          ),
        );
        await tester.pump();
        testConnGate.complete(
          http.Response('{"displayName":"StaleModelA"}', 200),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('StaleModelA'), findsNothing);

        // 3. Compact tabbed WebView bar disables reload/home/capture buttons while busy.
        final webBroadcastGate = Completer<void>();
        final fakeWeb = InAppWebViewController.fromPlatform(
          platform: RecordingPlatformInAppWebViewController(
            initialUrl: WebUri(ctrlB.activeAiStudioUrl),
            onLoadUrl: (_) {},
            onEvaluateJavascript: (_) {},
            onCallAsyncJavaScript: (_) async {
              await webBroadcastGate.future;
              return CallAsyncJavaScriptResult(
                value: jsonEncode({
                  'filesInjected': 0,
                  'promptInjected': true,
                  'submitted': true,
                  'submitMethod': 'button.click',
                  'rateLimited': false,
                  'error': null,
                }),
              );
            },
          ),
        );
        addTearDown(() {
          if (!webBroadcastGate.isCompleted) webBroadcastGate.complete();
        });
        ctrlB.setMode(WorkspaceMode.webview);
        ctrlB.setLayout(PaneLayout.dual);
        ctrlB.registerWebController(0, fakeWeb);
        ctrlB.updateWebPaneVisitedUrl(0, ctrlB.activeAiStudioUrl);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkspaceScreen(controller: ctrlB, onOpenSettings: () {}),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final reloadButtonFinder = find.ancestor(
          of: find.byTooltip('リロード'),
          matching: find.byType(IconButton),
        );
        final reloadBefore = tester.widget<IconButton>(
          reloadButtonFinder.first,
        );
        expect(reloadBefore.onPressed, isNotNull);

        final broadcastFuture = ctrlB.broadcastPromptAndImages(
          prompt: 'compact bar busy check',
        );
        await tester.pump();
        expect(ctrlB.isAnyBatchOrBroadcastRunning, isTrue);

        final reloadDuring = tester.widget<IconButton>(
          reloadButtonFinder.first,
        );
        expect(reloadDuring.onPressed, isNull);

        webBroadcastGate.complete();
        for (var i = 0; i < 60 && ctrlB.isAnyBatchOrBroadcastRunning; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await broadcastFuture;
        await tester.pumpAndSettle();

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });
}

class _StubCostRepo extends LibraryRepository {
  _StubCostRepo({
    required super.databasePathOverride,
    required super.storageDirOverride,
    required this.onGetSummary,
    this.onClear,
  });

  final Future<ApiCostSummary> Function() onGetSummary;
  final Future<void> Function()? onClear;

  @override
  Future<ApiCostSummary> getApiCostSummary({DateTime? now}) => onGetSummary();

  @override
  Future<void> clearApiCostLogs() =>
      onClear != null ? onClear!() : super.clearApiCostLogs();
}
