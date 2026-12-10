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
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  LibraryRepository.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Phase 5.1: SQLite migration, Prompt Templates & Prompt History', () {
    test('upgrades v1 DB to v2 creating prompt tables while keeping sessions',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('p5_db_upgrade_');
      final dbPath = p.join(tempDir.path, 'legacy_v1.db');
      try {
        final legacyDb = await databaseFactoryFfi.openDatabase(
          dbPath,
          options: OpenDatabaseOptions(
            version: 1,
            onCreate: (db, version) async {
              await db.execute('''
                CREATE TABLE sessions (
                  id TEXT PRIMARY KEY,
                  prompt TEXT NOT NULL,
                  reference_image_paths TEXT NOT NULL,
                  source_mode TEXT NOT NULL,
                  model_id TEXT NOT NULL,
                  aspect_ratio TEXT NOT NULL,
                  created_at INTEGER NOT NULL
                )
              ''');
              await db.execute('''
                CREATE TABLE images (
                  id TEXT PRIMARY KEY,
                  session_id TEXT NOT NULL,
                  pane_index INTEGER NOT NULL,
                  file_path TEXT NOT NULL,
                  mime_type TEXT NOT NULL,
                  status TEXT NOT NULL,
                  is_favorite INTEGER NOT NULL DEFAULT 0,
                  note TEXT NOT NULL DEFAULT '',
                  source_mode TEXT NOT NULL,
                  model_id TEXT NOT NULL,
                  created_at INTEGER NOT NULL,
                  duration_ms INTEGER,
                  caption_text TEXT,
                  FOREIGN KEY (session_id) REFERENCES sessions (id) ON DELETE CASCADE
                )
              ''');
            },
          ),
        );
        await legacyDb.insert('sessions', {
          'id': 'legacy-1',
          'prompt': 'legacy prompt',
          'reference_image_paths': '[]',
          'source_mode': 'api',
          'model_id': 'gemini-nano-banana-3',
          'aspect_ratio': '1:1',
          'created_at': 1000,
        });
        await legacyDb.close();

        final repo = LibraryRepository(
          databasePathOverride: dbPath,
          storageDirOverride: Directory(p.join(tempDir.path, 'images')),
        );
        final sessions = await repo.listSessions();
        expect(sessions.map((s) => s.id), ['legacy-1']);

        final tpl = await repo.savePromptTemplate(
          title: 'Product',
          content: 'Studio shot of perfume',
          category: 'Ad',
        );
        await repo.recordPromptHistory('legacy prompt');
        expect((await repo.listPromptTemplates()).single.id, tpl.id);
        expect((await repo.listPromptHistory()).single.prompt, 'legacy prompt');
        await repo.close();
      } finally {
        await deleteTempDirWithRetry(tempDir);
      }
    });

    test('manages templates filtering/editing and deduplicates history',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('p5_prompt_repo_');
      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      try {
        final t1 = await repo.savePromptTemplate(
          title: 'Portrait',
          content: 'Soft rim lighting portrait',
          category: 'People',
          updatedAt: DateTime(2026, 1, 1),
        );
        final t2 = await repo.savePromptTemplate(
          title: 'Cyberpunk',
          content: 'Neon rain street',
          category: 'Scene',
          updatedAt: DateTime(2026, 1, 2),
        );

        final all = await repo.listPromptTemplates();
        expect(all.map((e) => e.id), [t2.id, t1.id]);

        final people = await repo.listPromptTemplates(category: 'People');
        expect(people.single.id, t1.id);

        final searched = await repo.listPromptTemplates(query: 'Neon');
        expect(searched.single.id, t2.id);

        final updated = await repo.savePromptTemplate(
          id: t1.id,
          title: 'Portrait Pro',
          content: '85mm studio portrait',
          category: 'People',
          updatedAt: DateTime(2026, 1, 3),
        );
        expect(updated.id, t1.id);
        expect((await repo.listPromptTemplates()).first.title, 'Portrait Pro');

        await repo.deletePromptTemplate(t2.id);
        expect((await repo.listPromptTemplates()).length, 1);

        await repo.recordPromptHistory(
          'prompt A',
          usedAt: DateTime(2026, 1, 1, 10, 0),
        );
        await repo.recordPromptHistory(
          'prompt B',
          usedAt: DateTime(2026, 1, 1, 10, 1),
        );
        await repo.recordPromptHistory(
          'prompt A',
          usedAt: DateTime(2026, 1, 1, 10, 2),
        );

        var history = await repo.listPromptHistory();
        expect(history.map((e) => e.prompt), ['prompt A', 'prompt B']);

        await repo.recordPromptHistory(
          'prompt C',
          maxEntries: 2,
          usedAt: DateTime(2026, 1, 1, 10, 3),
        );
        history = await repo.listPromptHistory();
        expect(history.map((e) => e.prompt), ['prompt C', 'prompt A']);

        await repo.deletePromptHistoryEntry(history.first.id);
        expect(
          (await repo.listPromptHistory()).map((e) => e.prompt),
          ['prompt A'],
        );

        await repo.clearPromptHistory();
        expect(await repo.listPromptHistory(), isEmpty);
      } finally {
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      }
    });
  });

  group('Phase 5.2: Brace prompt variations & per-pane generation overrides',
      () {
    test('PromptVariationUtils expands choices, escapes, and assigns round-robin',
        () {
      expect(
        PromptVariationUtils.expand('plain prompt'),
        ['plain prompt'],
      );
      expect(
        PromptVariationUtils.expand('{案1|案2|案3|案4} の風景'),
        ['案1 の風景', '案2 の風景', '案3 の風景', '案4 の風景'],
      );
      expect(
        PromptVariationUtils.expand('{dog|cat} in {day|night}'),
        ['dog in day', 'dog in night', 'cat in day', 'cat in night'],
      );
      expect(
        PromptVariationUtils.expand(r'keep \{a|b\} literal and {x|y}'),
        ['keep {a|b} literal and x', 'keep {a|b} literal and y'],
      );
      expect(
        PromptVariationUtils.expand(r'\{a\|b\}'),
        ['{a|b}'],
      );
      expect(
        PromptVariationUtils.expand(r'hello \{world\}'),
        ['hello {world}'],
      );
      expect(
        PromptVariationUtils.containsVariationSyntax('{"not": "choice"}'),
        isFalse,
      );
      expect(
        PromptVariationUtils.expand('{"not": "choice"}'),
        ['{"not": "choice"}'],
      );

      // Cross-product expansion is capped so a large template cannot explode
      // into thousands of pane prompts, and the cap is exact.
      final capped = PromptVariationUtils.expand(
        '{a|b|c|d} {w|x|y|z} {1|2|3}',
        maxCombinations: 5,
      );
      expect(capped, hasLength(5));
      expect(capped.toSet(), hasLength(5));
      expect(
        PromptVariationUtils.expand('{a|b} {c|d}', maxCombinations: 2),
        ['a c', 'a d'],
      );
      expect(
        PromptVariationUtils.expand('{a|b}', maxCombinations: 0),
        hasLength(1),
      );

      final mapped = PromptVariationUtils.assignPromptsToPanes(
        template: 'style {anime|oil}',
        targets: const [0, 1, 2, 3],
        enabled: true,
      );
      expect(mapped, {
        0: 'style anime',
        1: 'style oil',
        2: 'style anime',
        3: 'style oil',
      });
    });

    test(
        'AppSettings & SettingsService persist PaneGenerationOverride and normalize per pane',
        () async {
      final service = SettingsService();
      const input = AppSettings(
        apiModelId: 'gemini-nano-banana-3',
        imageResolution: ImageResolution.oneK,
        thinkingLevel: ThinkingLevel.medium,
        paneGenerationOverrides: [
          PaneGenerationOverride(
            modelId: 'gemini-3-pro-image',
            imageResolution: ImageResolution.twoK,
            thinkingLevel: ThinkingLevel.high,
          ),
          null,
          PaneGenerationOverride(
            modelId: 'gemini-3.1-flash-image',
            imageResolution: ImageResolution.fourK,
            thinkingLevel: ThinkingLevel.minimal,
          ),
          null,
        ],
      );
      await service.save(input);
      final loaded = await service.load();

      expect(loaded.paneGenerationOverrides, input.paneGenerationOverrides);
      expect(loaded.effectiveModelIdForPane(0), 'gemini-3-pro-image');
      expect(loaded.effectiveResolutionForPane(0), ImageResolution.twoK);
      expect(loaded.effectiveThinkingLevelApiValueForPane(0), isNull);
      expect(loaded.effectiveModelIdForPane(1), 'gemini-nano-banana-3');
      expect(loaded.effectiveModelIdForPane(2), 'gemini-3.1-flash-image');
      expect(loaded.effectiveResolutionForPane(2), ImageResolution.fourK);
      expect(loaded.effectiveThinkingLevelForPane(2), ThinkingLevel.minimal);
      expect(loaded.effectiveThinkingLevelApiValueForPane(2), 'minimal');
    });

    test(
        'WorkspaceController sends per-pane prompts and overrides to Gemini API and records history',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('p5_api_var_');
      final requests = <({String model, String prompt, String? imageSize})>[];
      final mockClient = MockClient((request) async {
        final decoded = jsonDecode(request.body) as Map<String, dynamic>;
        final contents = decoded['contents'] as List<dynamic>;
        final parts = (contents.first as Map<String, dynamic>)['parts']
            as List<dynamic>;
        final prompt = (parts.first as Map<String, dynamic>)['text'] as String;
        final genConfig = decoded['generationConfig'] as Map<String, dynamic>;
        final imageConfig = genConfig['imageConfig'] as Map<String, dynamic>;
        final pathSeg = request.url.pathSegments.last.split(':').first;
        requests.add((
          model: pathSeg,
          prompt: prompt,
          imageSize: imageConfig['imageSize'] as String?,
        ));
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
      });

      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final apiService = GeminiApiService(httpClient: mockClient);
      final settingsService = SettingsService();
      await settingsService.save(
        const AppSettings(
          defaultMode: WorkspaceMode.api,
          defaultLayout: PaneLayout.dual,
          geminiApiKey: 'AIzaTestKey12345',
          apiModelId: 'gemini-nano-banana-3',
          imageResolution: ImageResolution.oneK,
          paneGenerationOverrides: [
            null,
            PaneGenerationOverride(
              modelId: 'gemini-3-pro-image',
              imageResolution: ImageResolution.twoK,
            ),
            null,
            null,
          ],
        ),
      );
      final controller = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: apiService,
      );
      try {
        await controller.initialize();
        controller.setPromptVariationMode(true);
        await controller.broadcastPromptAndImages(
          prompt: 'portrait {red|blue}',
        );
        // Allow unawaited history write to complete before querying.
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(requests.length, 2);
        final byPrompt = {for (final r in requests) r.prompt: r};
        expect(byPrompt.keys, containsAll(['portrait red', 'portrait blue']));
        expect(byPrompt['portrait red']!.model, 'gemini-nano-banana-3');
        expect(byPrompt['portrait red']!.imageSize, '1K');
        expect(
          byPrompt['portrait blue']!.model,
          'gemini-3-pro-image',
        );
        expect(byPrompt['portrait blue']!.imageSize, '2K');

        final savedImages = controller.latestSession?.images ?? const [];
        expect(
          savedImages.map((i) => (i.paneIndex, i.modelId)).toSet(),
          {
            (0, 'gemini-nano-banana-3'),
            (1, 'gemini-3-pro-image'),
          },
        );
        expect(
          controller.promptHistory.map((h) => h.prompt),
          contains('portrait {red|blue}'),
        );
      } finally {
        controller.dispose();
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      }
    });
  });

  group('Phase 5.3: Windows D&D validation & clipboard image temp lifecycle',
      () {
    test('attachReferencePaths validates SVG/missing/duplicates and 14 limit',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('p5_attach_');
      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(httpClient: MockClient((_) async => http.Response('{}', 200))),
      );
      try {
        await controller.initialize();
        final validPaths = <String>[];
        for (var i = 0; i < 16; i++) {
          final file = File(p.join(tempDir.path, 'ref_$i.png'));
          await file.writeAsBytes(valid1x1Png);
          validPaths.add(file.path);
        }
        final svgFile = File(p.join(tempDir.path, 'icon.svg'));
        await svgFile.writeAsString('<svg></svg>');

        final result = controller.attachReferencePaths([
          svgFile.path,
          p.join(tempDir.path, 'missing.png'),
          validPaths.first,
          ...validPaths,
        ]);

        expect(result.addedCount, 14);
        expect(result.skippedUnsupportedCount, 1);
        expect(result.skippedMissingCount, 1);
        expect(result.skippedDuplicateCount, 1);
        expect(result.skippedLimitCount, 2);
        expect(controller.referenceImages.length, 14);
      } finally {
        controller.dispose();
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      }
    });

    test(
        'pasteReferenceImagesFromClipboard creates PNG temp file and deletes it on remove/clear/dispose',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('p5_clip_');
      final clipboardTempRoot = Directory(p.join(tempDir.path, 'clip_root'));
      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      var returnBytes = true;
      final actions = ImagePlatformActions(
        clipboardFilesReader: () async => const [],
        clipboardImageReader: () async => returnBytes ? valid1x1Png : null,
      );
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(httpClient: MockClient((_) async => http.Response('{}', 200))),
        imagePlatformActions: actions,
        tempDirectoryProvider: () => clipboardTempRoot,
      );
      try {
        await controller.initialize();
        final paste1 = await controller.pasteReferenceImagesFromClipboard();
        expect(paste1.addedCount, 1);
        expect(paste1.clipboardHadImage, isTrue);
        final path1 = controller.referenceImages.single.filePath;
        expect(File(path1).existsSync(), isTrue);

        controller.removeReferenceImageAt(0);
        expect(controller.referenceImages, isEmpty);
        expect(File(path1).existsSync(), isFalse);

        final paste2 = await controller.pasteReferenceImagesFromClipboard();
        expect(paste2.addedCount, 1);
        final path2 = controller.referenceImages.single.filePath;
        expect(File(path2).existsSync(), isTrue);

        controller.clearReferenceImages();
        expect(File(path2).existsSync(), isFalse);

        returnBytes = false;
        final noImg = await controller.pasteReferenceImagesFromClipboard();
        expect(noImg.addedCount, 0);
        expect(noImg.clipboardHadImage, isFalse);

        returnBytes = true;
        await controller.pasteReferenceImagesFromClipboard();
        final path3 = controller.referenceImages.single.filePath;
        expect(File(path3).existsSync(), isTrue);
        controller.dispose();
        expect(File(path3).existsSync(), isFalse);
      } finally {
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      }
    });
  });

  group('Phase 5.4: Multi-account expansion (max 2 -> 4)', () {
    test('WebViewProfileManager supports 4 accounts and preserves folder names',
        () {
      expect(WebViewProfileManager.maxAccounts, 4);
      expect(
        WebViewProfileManager.profileFolderName(0),
        'webview2_shared_profile',
      );
      expect(
        WebViewProfileManager.profileFolderName(1),
        'webview2_account_2_profile',
      );
      expect(
        WebViewProfileManager.profileFolderName(2),
        'webview2_account_3_profile',
      );
      expect(
        WebViewProfileManager.profileFolderName(3),
        'webview2_account_4_profile',
      );
    });

    test(
        'AppSettings & SettingsService persist 4 accounts and cycle panes 0..3',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('p5_acct4_');
      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final settingsService = SettingsService();
      final ensured = <int>[];
      final manager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        initialEnvironments: {0: null},
        environmentFactoryOverride: (acct) async {
          ensured.add(acct);
          return null; // Wait: test non-null via FakePlatformWebViewEnvironment? Wait WebViewEnvironment wraps platform!
        },
      );
      // Use direct settings persistence test + controller with failure handling:
      await settingsService.save(
        const AppSettings(
          webViewAccountMode: WebViewAccountMode.multi,
          paneAccountAssignments: [0, 1, 2, 3],
          account1Label: 'A1',
          account2Label: 'A2',
          account3Label: 'A3',
          account4Label: 'A4',
        ),
      );
      final loaded = await settingsService.load();
      expect(loaded.webViewAccountMode, WebViewAccountMode.multi);
      expect(loaded.paneAccountAssignments, [0, 1, 2, 3]);
      expect(loaded.accountLabel(2), 'A3');
      expect(loaded.accountLabel(3), 'A4');
      expect(loaded.accountIndexForPane(2), 2);
      expect(loaded.accountIndexForPane(3), 3);

      // Dual mode clamps assignments >=2 cleanly without losing list
      final dualView = loaded.copyWith(
        webViewAccountMode: WebViewAccountMode.dual,
      );
      expect(dualView.accountIndexForPane(2), 1);
      expect(dualView.accountIndexForPane(3), 1);

      // When secondary profile creation fails for account 3, controller downgrades cleanly.
      final controller = WorkspaceController(
        settingsService: settingsService,
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: manager,
      );
      try {
        await controller.initialize();
        expect(ensured, containsAll([1, 2, 3]));
        expect(
          controller.settings.webViewAccountMode,
          WebViewAccountMode.single,
        );
      } finally {
        controller.dispose();
        await manager.dispose();
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      }
    });

    test(
        'WorkspaceController cycles pane accounts 0..3 when multi environments succeed',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('p5_acct4_ok_');
      final repo = LibraryRepository(
        databasePathOverride: p.join(tempDir.path, 'repo.db'),
        storageDirOverride: Directory(p.join(tempDir.path, 'images')),
      );
      final ensured = <int>[];
      final fakeEnvs = {
        for (var i = 0; i < 4; i++)
          i: WebViewEnvironment.fromPlatform(
            platform: FakePlatformWebViewEnvironment('env-$i'),
          ),
      };
      final manager = WebViewProfileManager(
        supportsMultiAccountOverride: true,
        initialEnvironments: {0: fakeEnvs[0]},
        environmentFactoryOverride: (acct) async {
          ensured.add(acct);
          return fakeEnvs[acct];
        },
      );
      final controller = WorkspaceController(
        settingsService: SettingsService(),
        libraryRepository: repo,
        geminiApiService: GeminiApiService(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        profileManager: manager,
      );
      try {
        await controller.initialize();
        await controller.setWebViewAccountMode(WebViewAccountMode.multi);
        expect(
          controller.settings.webViewAccountMode,
          WebViewAccountMode.multi,
        );
        expect(
          controller.settings.paneAccountAssignments,
          AppSettings.defaultMultiAccountPaneAssignments,
        );
        expect(controller.accountIndexForPane(0), 0);
        expect(controller.accountIndexForPane(1), 1);
        expect(controller.accountIndexForPane(2), 2);
        expect(controller.accountIndexForPane(3), 3);

        await controller.togglePaneAccount(0);
        expect(controller.accountIndexForPane(0), 1);
        await controller.togglePaneAccount(0);
        expect(controller.accountIndexForPane(0), 2);
        await controller.togglePaneAccount(0);
        expect(controller.accountIndexForPane(0), 3);
        await controller.togglePaneAccount(0);
        expect(controller.accountIndexForPane(0), 0);
        expect(ensured, containsAll([1, 2, 3]));
      } finally {
        controller.dispose();
        await manager.dispose();
        await repo.close();
        await deleteTempDirWithRetry(tempDir);
      }
    });
  });
}
