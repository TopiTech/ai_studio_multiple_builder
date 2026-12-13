import 'dart:io';

import 'package:ai_studio_multiple_builder/controllers/workspace_controller.dart';
import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/services/webview_profile_manager.dart';
import 'package:ai_studio_multiple_builder/widgets/synchronized_compare_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers.dart';

void main() {
  group('Phase 4: SynchronizedCompareView pagination and A/B wipe/flicker modes', () {
    late Directory tempDir;
    late LibraryRepository repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('phase4_test_');
      repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'phase4.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
    });

    tearDown(() async {
      await repo.close();
      await deleteTempDirWithRetry(tempDir);
    });

    testWidgets('Quad mode paginates >4 images and maps [1-4] shortcuts to the active page', (tester) async {
      late GenerationSession session;
      late WorkspaceController ctrl;

      await tester.runAsync(() async {
        session = await repo.createSession(
          prompt: 'Six-image headless batch',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.webview,
          modelId: 'ai-studio-web',
          aspectRatio: '1:1',
        );
        for (var i = 0; i < 6; i++) {
          await repo.saveImageBytes(
            sessionId: session.id,
            paneIndex: i % 4,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.webview,
            modelId: 'ai-studio-web',
          );
        }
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
      addTearDown(ctrl.dispose);

      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: session.id,
            controller: ctrl,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Page 1 shows images 1..4 of 6
      expect(find.textContaining('ページ 1 / 2（全6枚・1〜4枚目を表示中）'), findsOneWidget);
      expect(find.textContaining('[1] 画面'), findsOneWidget);
      expect(find.textContaining('[4] 画面'), findsOneWidget);

      // Navigate to Page 2 using ']' keyboard shortcut
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
      await tester.pumpAndSettle();
      expect(find.textContaining('ページ 2 / 2（全6枚・5〜6枚目を表示中）'), findsOneWidget);
      expect(find.textContaining('[1] 画面'), findsOneWidget);
      expect(find.textContaining('[2] 画面'), findsOneWidget);
      expect(find.textContaining('[3] 画面'), findsNothing);

      // Pressing [2] on Page 2 toggles the 6th image (index 5), leaving images[1] untouched!
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        final current = ctrl.findSessionById(session.id);
        if (current != null &&
            current.images[5].status == ReviewStatus.picked &&
            !ctrl.isRefreshingLibrary) {
          break;
        }
      }
      final updated = ctrl.findSessionById(session.id)!;
      expect(updated.images[1].status, ReviewStatus.unreviewed);
      expect(updated.images[5].status, ReviewStatus.picked);

      // Navigate back to Page 1 using '[' shortcut and verify button pagination too
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
      await tester.pumpAndSettle();
      expect(find.textContaining('ページ 1 / 2'), findsOneWidget);

      await tester.tap(find.byTooltip('次のページ (])'));
      await tester.pumpAndSettle();
      expect(find.textContaining('ページ 2 / 2'), findsOneWidget);
    });

    testWidgets('A/B mode supports Wipe slider/drag and Flicker tap & Spacebar hold', (tester) async {
      late GenerationSession session;
      late WorkspaceController ctrl;

      await tester.runAsync(() async {
        session = await repo.createSession(
          prompt: 'AB compare batch',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
        );
        for (var i = 0; i < 2; i++) {
          await repo.saveImageBytes(
            sessionId: session.id,
            paneIndex: i,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
          );
        }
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
      addTearDown(ctrl.dispose);

      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: session.id,
            controller: ctrl,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to A/B tab
      await tester.tap(find.text('A/B'));
      await tester.pumpAndSettle();
      expect(find.text('並列'), findsOneWidget);
      expect(find.text('ワイプ'), findsOneWidget);
      expect(find.text('フリッカー'), findsOneWidget);

      // Switch to Wipe sub-mode
      await tester.tap(find.text('ワイプ'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('wipe_divider_handle')), findsOneWidget);
      expect(find.byType(Slider), findsOneWidget);

      final initialSlider = tester.widget<Slider>(find.byType(Slider));
      expect(initialSlider.value, closeTo(0.5, 0.01));

      await tester.drag(
        find.byKey(const ValueKey('wipe_divider_handle')),
        const Offset(120, 0),
      );
      await tester.pumpAndSettle();
      final draggedSlider = tester.widget<Slider>(find.byType(Slider));
      expect(draggedSlider.value, greaterThan(0.5));

      // Switch to Flicker sub-mode
      await tester.tap(find.text('フリッカー'));
      await tester.pumpAndSettle();
      expect(find.text('表示中: A (画面 1)'), findsOneWidget);

      // Tap surface to toggle A -> B
      await tester.tap(find.byKey(const ValueKey('flicker_tap_surface')));
      await tester.pumpAndSettle();
      expect(find.text('表示中: B (画面 2)'), findsOneWidget);

      // Tap back to A
      await tester.tap(find.text('A/B 切替'));
      await tester.pumpAndSettle();
      expect(find.text('表示中: A (画面 1)'), findsOneWidget);

      // Hold Spacebar -> temporarily flips to B, release Spacebar -> flips back to A
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(find.text('表示中: B (画面 2)'), findsOneWidget);

      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(find.text('表示中: A (画面 1)'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Shortcut hints match active compare mode and Side-by-Side download picks image A even after Flicker toggled to B', (tester) async {
      late GenerationSession session;
      late WorkspaceController ctrl;
      final savedFileNames = <String>[];

      await tester.runAsync(() async {
        session = await repo.createSession(
          prompt: 'Mode hint and download test',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: AppSettings.defaultApiModelId,
          aspectRatio: '1:1',
        );
        for (var i = 0; i < 2; i++) {
          await repo.saveImageBytes(
            sessionId: session.id,
            paneIndex: i,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: AppSettings.defaultApiModelId,
          );
        }
        ctrl = WorkspaceController(
          settingsService: SettingsService(),
          libraryRepository: repo,
          geminiApiService: GeminiApiService(),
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
              savedFileNames.add(fileName);
              return Uri.file(p.join(tempDir.path, fileName));
            },
          ),
        );
        await ctrl.initialize();
      });
      addTearDown(ctrl.dispose);

      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: session.id,
            controller: ctrl,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Quad mode hint
      expect(
        find.text('ショートカット: [1-4] 採用切替 / [Z] ズーム解除 / [S] 同期切替'),
        findsOneWidget,
      );

      // Single mode hint
      await tester.tap(find.text('単体'));
      await tester.pumpAndSettle();
      expect(
        find.text('ショートカット: [1] 採用切替 / [Z] ズーム解除'),
        findsOneWidget,
      );

      // Side-by-Side -> Flicker toggled to B -> back to 並列 -> single download must pick pane 1 (A), not pane 2 (B)
      await tester.tap(find.text('A/B'));
      await tester.pumpAndSettle();
      expect(
        find.text('ショートカット: [1-2] A/B採用切替 / [Z] ズーム解除 / [S] 同期切替'),
        findsOneWidget,
      );

      await tester.tap(find.text('フリッカー'));
      await tester.pumpAndSettle();
      expect(
        find.text('ショートカット: [Space長押し/タップ] A/B切替 / [Z] ズーム解除 / [1-2] 採用切替'),
        findsOneWidget,
      );
      await tester.tap(find.text('A/B 切替'));
      await tester.pumpAndSettle();
      expect(find.text('表示中: B (画面 2)'), findsOneWidget);

      await tester.tap(find.text('並列'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('エクスポート'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('表示中の1枚をダウンロード'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (savedFileNames.isNotEmpty &&
            find.textContaining('画像を保存しました').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();

      expect(savedFileNames, hasLength(1));
      expect(savedFileNames.single, contains('_pane1.'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('A/B compare decodes images through bounded ResizeImage providers', (tester) async {
      late GenerationSession session;
      late WorkspaceController ctrl;

      await tester.runAsync(() async {
        session = await repo.createSession(
          prompt: 'bounded compare images',
          referenceImagePaths: const [],
          sourceMode: WorkspaceMode.api,
          modelId: 'gemini-nano-banana-3',
          aspectRatio: '1:1',
        );
        for (var i = 0; i < 2; i++) {
          await repo.saveImageBytes(
            sessionId: session.id,
            paneIndex: i,
            bytes: valid1x1Png,
            mimeType: 'image/png',
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
          );
        }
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
      addTearDown(ctrl.dispose);

      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: SynchronizedCompareView(
            sessionId: session.id,
            controller: ctrl,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Side-by-side / quad inspect tiles must also use ResizeImage.
      var images = tester.widgetList<Image>(find.byType(Image)).toList();
      expect(images, hasLength(2));
      expect(
        images.every((image) => image.image is ResizeImage),
        isTrue,
        reason: 'Inspect grid tiles must not decode full-resolution files',
      );

      await tester.tap(find.text('A/B'));
      await tester.pumpAndSettle();

      // Wipe uses both A and B providers, so both must be bounded.
      await tester.tap(find.text('ワイプ'));
      await tester.pumpAndSettle();
      images = tester.widgetList<Image>(find.byType(Image)).toList();
      expect(images, isNotEmpty);
      expect(
        images.every((image) => image.image is ResizeImage),
        isTrue,
        reason: 'Wipe comparison must not decode full-resolution files',
      );

      // Flicker also renders both A/B images in its IndexedStack.
      await tester.tap(find.text('フリッカー'));
      await tester.pumpAndSettle();
      images = tester.widgetList<Image>(find.byType(Image)).toList();
      expect(images, isNotEmpty);
      expect(
        images.every((image) => image.image is ResizeImage),
        isTrue,
        reason: 'Flicker comparison must not decode full-resolution files',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'ISSUE-010: clicking review action in Flicker mode keeps keyboard focus on compare view so Space toggles A/B instead of re-activating button',
      (tester) async {
        late GenerationSession session;
        late WorkspaceController ctrl;

        await tester.runAsync(() async {
          session = await repo.createSession(
            prompt: 'flicker focus restore',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
            aspectRatio: '1:1',
          );
          for (var i = 0; i < 2; i++) {
            await repo.saveImageBytes(
              sessionId: session.id,
              paneIndex: i,
              bytes: valid1x1Png,
              mimeType: 'image/png',
              sourceMode: WorkspaceMode.api,
              modelId: 'gemini-nano-banana-3',
            );
          }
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
        addTearDown(ctrl.dispose);

        await tester.binding.setSurfaceSize(const Size(1200, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            home: SynchronizedCompareView(
              sessionId: session.id,
              controller: ctrl,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('A/B'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('フリッカー'));
        await tester.pumpAndSettle();
        expect(find.text('表示中: A (画面 1)'), findsOneWidget);

        // Clicking 採用 steals focus unless compare view reclaims focus.
        await tester.tap(find.byTooltip('採用').first);
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (ctrl.findSessionById(session.id)?.images.first.status ==
              ReviewStatus.picked) {
            break;
          }
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pumpAndSettle();
        expect(
          ctrl.findSessionById(session.id)!.images.first.status,
          ReviewStatus.picked,
        );

        // Holding Space must switch Flicker A/B without re-triggering 採用 button.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(find.text('表示中: B (画面 2)'), findsOneWidget);

        await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(find.text('表示中: A (画面 1)'), findsOneWidget);
        expect(
          ctrl.findSessionById(session.id)!.images.first.status,
          ReviewStatus.picked,
        );

        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'Batch5: Flicker mode header and hint overlay badge do not overflow on narrow 340px viewport',
      (tester) async {
        late GenerationSession session;
        late WorkspaceController ctrl;

        await tester.runAsync(() async {
          session = await repo.createSession(
            prompt: 'narrow flicker overflow check',
            referenceImagePaths: const [],
            sourceMode: WorkspaceMode.api,
            modelId: 'gemini-nano-banana-3',
            aspectRatio: '1:1',
          );
          for (var i = 0; i < 2; i++) {
            await repo.saveImageBytes(
              sessionId: session.id,
              paneIndex: i,
              bytes: valid1x1Png,
              mimeType: 'image/png',
              sourceMode: WorkspaceMode.api,
              modelId: 'gemini-nano-banana-3',
            );
          }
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
        addTearDown(ctrl.dispose);

        await tester.binding.setSurfaceSize(const Size(340, 640));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final errors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = errors.add;
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: SynchronizedCompareView(
                sessionId: session.id,
                controller: ctrl,
              ),
            ),
          );
          await tester.pumpAndSettle();

          await tester.tap(find.text('A/B'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('フリッカー'));
          await tester.pumpAndSettle();

          expect(find.text('A/B 切替'), findsOneWidget);
          expect(errors, isEmpty);
        } finally {
          FlutterError.onError = prevOnError;
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });
}
