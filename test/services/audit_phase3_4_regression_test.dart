import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/image_platform_actions.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:ai_studio_multiple_builder/utils/prompt_variation_utils.dart';
import 'package:ai_studio_multiple_builder/utils/reference_image_compressor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helpers.dart';

class _FailFirstReadSecureStorage implements SecureStorage {
  _FailFirstReadSecureStorage(this.storedKey);

  String? storedKey;
  var _reads = 0;

  @override
  Future<String?> read({required String key}) async {
    _reads++;
    if (_reads == 1) {
      throw StateError('Keyring locked');
    }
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 3 & 4 audit regressions (ISSUE-22 .. ISSUE-43)', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryRepository.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('audit_p34_');
    });

    tearDown(() async {
      await deleteTempDirWithRetry(tempDir);
    });

    test('ISSUE-22: SettingsService preserves locked secret on unrelated save and clears only when clearApiKey is true', () async {
      final storage = _FailFirstReadSecureStorage('AIzaInitialSecret');
      final service = SettingsService(secureStorage: storage);

      final loadedWhileLocked = await service.load();
      expect(loadedWhileLocked.geminiApiKey, isEmpty);

      // Unrelated save while previous read failed must not wipe keyring secret.
      await service.save(
        loadedWhileLocked.copyWith(customApiModelId: 'custom-model'),
      );
      expect(storage.storedKey, 'AIzaInitialSecret');

      // Explicit clearApiKey deletes secret even after a failed read.
      await service.save(loadedWhileLocked, clearApiKey: true);
      expect(storage.storedKey, isNull);
    });

    test('ISSUE-24: ReferenceImageCompressor skips oversized PNG header bomb safely', () async {
      // Minimal PNG signature + IHDR declaring 10000 x 5000 (50MP > 40MP limit).
      final header = Uint8List(33);
      header.setRange(0, 8, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
      final bd = ByteData.sublistView(header);
      bd.setUint32(8, 13);
      header.setRange(12, 16, 'IHDR'.codeUnits);
      bd.setUint32(16, 10000);
      bd.setUint32(20, 5000);
      header[24] = 8;
      header[25] = 2;

      final result = await ReferenceImageCompressor.maybeCompress(
        bytes: header,
        mimeType: 'image/png',
      );
      expect(result.wasModified, isFalse);
      expect(result.bytes.length, header.length);
    });

    test('ISSUE-25: PromptVariationUtils handles deeply repeated unmatched braces without hang', () {
      final pathological = '{' * 50000;
      expect(PromptVariationUtils.containsVariationSyntax(pathological), isFalse);
      expect(PromptVariationUtils.expand(pathological), [pathological]);
    });

    test('ISSUE-27: ImageMediaUtils rejects SVG, accepts uppercase DATA URI, and verifies magic bytes', () {
      final svgB64 = base64Encode(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"></svg>'));
      expect(
        ImageMediaUtils.tryStripDataUriAndValidate('data:image/svg+xml;base64,$svgB64'),
        isNull,
      );

      final pngB64 = base64Encode(valid1x1Png);
      final parsed = ImageMediaUtils.tryStripDataUriAndValidate(
        'DATA:IMAGE/PNG;BASE64,$pngB64',
      );
      expect(parsed, isNotNull);
      expect(parsed!.mimeType, 'image/png');
      expect(
        ImageMediaUtils.detectImageMimeFromBytes(valid1x1Png),
        'image/png',
      );
      expect(
        ImageMediaUtils.detectImageMimeFromBytes(Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8])),
        isNull,
      );
    });

    test('ISSUE-28: AppSettings.isValidAiStudioUrl rejects ambiguous authority, dot segments, backslashes, and oversized URLs', () {
      expect(
        AppSettings.isValidAiStudioUrl('https://@aistudio.google.com/'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl('https://aistudio.google.com/%2e%2e/evil'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl(r'https://aistudio.google.com\evil.com'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl('https://aistudio.google.com/${'a' * 2100}'),
        isFalse,
      );
      expect(
        AppSettings.isValidAiStudioUrl(AppSettings.defaultAiStudioImageUrl),
        isTrue,
      );
    });

    test('ISSUE-30: LibraryRepository tolerates corrupted SQLite session rows and non-finite JSON numbers', () async {
      final dbPath = p.join(tempDir.path, 'corrupt.db');
      final storageDir = Directory(p.join(tempDir.path, 'corrupt_imgs'));
      final repo = LibraryRepository(
        databasePathOverride: dbPath,
        storageDirOverride: storageDir,
      );
      addTearDown(repo.close);

      final good = await repo.createSession(
        prompt: 'Healthy session',
        referenceImagePaths: const [],
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-3-pro-image',
        aspectRatio: '1:1',
      );
      await repo.saveImageBytes(
        sessionId: good.id,
        paneIndex: 0,
        bytes: valid1x1Png,
        mimeType: 'image/png',
        sourceMode: WorkspaceMode.api,
        modelId: 'gemini-3-pro-image',
      );

      final db = await databaseFactoryFfi.openDatabase(dbPath);
      try {
        await db.insert('sessions', {
          'id': 'bad-session',
          'prompt': 'Bad refs',
          'reference_image_paths': '{not-json',
          'source_mode': 'unknown_mode',
          'model_id': 'gemini-3-pro-image',
          'aspect_ratio': 'invalid',
          'created_at': 123,
        });
        await db.insert('api_cost_logs', {
          'id': 'bad-cost',
          'model_id': 'gemini-3-pro-image',
          'resolution': '1K',
          'image_count': 1,
          'estimated_usd': double.infinity,
          'created_at': 123,
        });
      } finally {
        await db.close();
      }

      final sessions = await repo.listSessions(onlyWithImages: false);
      expect(sessions.any((s) => s.id == good.id), isTrue);
      final bad = sessions.firstWhere((s) => s.id == 'bad-session');
      expect(bad.referenceImagePaths, isEmpty);

      final costSummary = await repo.getApiCostSummary();
      expect(costSummary.totalUsd.isFinite, isTrue);
    });

    test('ISSUE-31: SelectorConfig.tryParseStrictJson rejects invalid keys and non-string entries', () {
      expect(
        () => SelectorConfig.tryParseStrictJson('{"unknownKey": ["a"]}'),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => SelectorConfig.tryParseStrictJson('{"promptInput": [123]}'),
        throwsA(isA<FormatException>()),
      );
      expect(
        SelectorConfig.tryParseStrictJson(
          jsonEncode(SelectorConfig.defaults.toJson()),
        ),
        SelectorConfig.defaults,
      );
    });

    test('ISSUE-32: ImagePlatformActions.sanitizeFileName neutralizes Windows reserved names', () {
      final con = ImagePlatformActions.sanitizeFileName('CON');
      final nulTxt = ImagePlatformActions.sanitizeFileName('nul.txt');
      expect(con.toLowerCase(), isNot('con'));
      expect(nulTxt.toLowerCase(), isNot('nul.txt'));
    });

    test('ISSUE-37 & ISSUE-39: GeminiApiService rejects redirects without forwarding API key and redacts key from errors', () async {
      final secretKey = 'AIzaSuperSecretTestKey12345';
      var calls = 0;
      final service = GeminiApiService(
        httpClient: MockClient((request) async {
          calls++;
          return http.Response(
            'error mentioning $secretKey',
            302,
            headers: {'location': 'https://attacker.example/steal'},
          );
        }),
      );

      final res = await service.testConnection(
        apiKey: secretKey,
        modelId: 'gemini-3-pro-image',
      );
      expect(res.$1, isFalse);
      expect(calls, 1);
      expect(res.$2, isNot(contains(secretKey)));
    });

    test('ISSUE-41: GeminiApiService.parseRetryAfterMs handles huge BigInt, fractional seconds, and HTTP dates', () {
      final huge = GeminiApiService.parseRetryAfterMs('9' * 60);
      expect(huge, isNotNull);
      expect(huge!, greaterThan(0));

      final fractional = GeminiApiService.parseRetryAfterMs('1.5');
      expect(fractional, 1500);

      final now = DateTime.utc(2026, 1, 1, 0, 0, 0);
      final httpDate = HttpDate.format(now.add(const Duration(seconds: 12)));
      expect(
        GeminiApiService.parseRetryAfterMs(httpDate, now: now),
        12000,
      );
    });

    test('ISSUE-42 & ISSUE-43: optimizePrompt parses GeminiUsageMetadata and rejects dropped variation syntax', () async {
      final service = GeminiApiService(
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'A single rewritten prompt without braces'},
                    ],
                  },
                },
              ],
              'usageMetadata': {
                'promptTokenCount': 10,
                'candidatesTokenCount': 20,
                'thoughtsTokenCount': 5,
                'totalTokenCount': 35,
              },
            }),
            200,
          );
        }),
      );

      final res = await service.optimizePrompt(
        apiKey: 'AIzaValidKey',
        prompt: 'A {red|blue} futuristic car',
      );
      expect(res.isSuccess, isFalse);
      expect(res.usageMetadata, isNotNull);
      expect(res.usageMetadata!.promptTokenCount, 10);
      expect(res.usageMetadata!.candidatesTokenCount, 20);
      expect(res.usageMetadata!.thoughtsTokenCount, 5);
      expect(res.usageMetadata!.totalTokenCount, 35);
    });
  });
}
