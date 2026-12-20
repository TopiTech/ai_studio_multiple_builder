import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_studio_multiple_builder/models/app_settings.dart';
import 'package:ai_studio_multiple_builder/models/generation_models.dart';
import 'package:ai_studio_multiple_builder/services/gemini_api_service.dart';
import 'package:ai_studio_multiple_builder/services/library_repository.dart';
import 'package:ai_studio_multiple_builder/services/settings_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';


Future<void> deleteTempDirWithRetry(Directory dir) async {
  for (var i = 0; i < 4; i++) {
    if (!await dir.exists()) return;
    try {
      await dir.delete(recursive: true);
      return;
    } on FileSystemException {
      if (i == 3) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 30 * (i + 1)));
    }
  }
}

class ThrowingDeleteDirectoryRepo extends LibraryRepository {
  ThrowingDeleteDirectoryRepo({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  @override
  Future<void> deleteSession(String sessionId) async {
    await super.deleteSession(sessionId);
    throw const FileSystemException('Simulated file lock on delete');
  }
}

final Uint8List valid1x1Png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

final Uint8List valid1x1PngBytes = valid1x1Png;

final Uint8List valid1x1JpegBytes = base64Decode(
  '/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAABAAEDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwD9U6KKKAP/2Q==',
);

final Uint8List valid1x1WebpBytes = base64Decode(
  'UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA=',
);

final Uint8List valid1x1GifBytes = base64Decode(
  'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
);

/// Encodes a report matching the real schema returned by `assets/js/apply_run_settings.js`.
String encodeApplyRunSettingsSuccessReport({
  bool panelFound = true,
  bool openedByScript = false,
  List<String> appliedKeys = const ['resolution'],
}) {
  final appliedSet = appliedKeys.toSet();
  final allKeys = <String>{
    'resolution',
    'thinkingLevel',
    'aspectRatio',
    ...appliedSet,
  };
  final results = <String, Map<String, dynamic>>{
    for (final key in allKeys)
      key: appliedSet.contains(key)
          ? const <String, dynamic>{'status': 'applied'}
          : const <String, dynamic>{'status': 'skipped'},
  };
  return jsonEncode(<String, dynamic>{
    'panelFound': panelFound,
    'openedByScript': openedByScript,
    'results': results,
    'error': null,
  });
}

/// Restores [InAppWebViewPlatform.instance] only when [previous] is non-null,
/// because the platform interface setter rejects `null`.
void restoreInAppWebViewPlatform(InAppWebViewPlatform? previous) {
  if (previous != null) {
    InAppWebViewPlatform.instance = previous;
  }
}

typedef AsyncJavaScriptCallHandler =
    Future<CallAsyncJavaScriptResult?> Function(
      String functionBody,
      Map<String, dynamic> arguments,
      ContentWorld? contentWorld,
    );

class FakePlatformInAppWebViewController
    extends PlatformInAppWebViewController {
  FakePlatformInAppWebViewController({
    this.onCallAsyncJavaScript,
    this.onCallAsyncJavaScriptWithArgs,
    this.onEvaluateJavascript,
    this.url,
    this.getUrlOverride,
  }) : assert(
         onCallAsyncJavaScript != null || onCallAsyncJavaScriptWithArgs != null,
         'Provide onCallAsyncJavaScript or onCallAsyncJavaScriptWithArgs',
       ),
       super.implementation(
         const PlatformInAppWebViewControllerCreationParams(id: 'fake'),
       );

  final Future<CallAsyncJavaScriptResult?> Function(String functionBody)?
  onCallAsyncJavaScript;
  final AsyncJavaScriptCallHandler? onCallAsyncJavaScriptWithArgs;
  final Future<dynamic> Function(String source)? onEvaluateJavascript;
  final WebUri? url;
  final Future<WebUri?> Function()? getUrlOverride;

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    if (onEvaluateJavascript != null) {
      return onEvaluateJavascript!(source);
    }
    return null;
  }

  @override
  Future<WebUri?> getUrl() async => getUrlOverride != null
      ? getUrlOverride!()
      : url;

  @override
  Future<CallAsyncJavaScriptResult?> callAsyncJavaScript({
    required String functionBody,
    Map<String, dynamic> arguments = const <String, dynamic>{},
    ContentWorld? contentWorld,
  }) {
    if (onCallAsyncJavaScriptWithArgs != null) {
      return onCallAsyncJavaScriptWithArgs!(
        functionBody,
        arguments,
        contentWorld,
      );
    }
    return onCallAsyncJavaScript!(functionBody);
  }

  @override
  Future<void> dispose({bool isKeepAlive = false}) async {}
}

class FakePlatformWebViewEnvironment extends PlatformWebViewEnvironment {
  FakePlatformWebViewEnvironment(this._id)
    : super.implementation(const PlatformWebViewEnvironmentCreationParams());

  final String _id;
  bool disposed = false;

  @override
  String get id => _id;

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class SlowCreateSessionRepository extends LibraryRepository {
  SlowCreateSessionRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? firstCreateSessionGate;
  Completer<void>? getByIdGate;
  int _createCalls = 0;

  @override
  Future<GenerationSession> createSession({
    required String prompt,
    required List<String> referenceImagePaths,
    required WorkspaceMode sourceMode,
    required String modelId,
    required String aspectRatio,
  }) async {
    _createCalls++;
    if (_createCalls == 1 && firstCreateSessionGate != null) {
      await firstCreateSessionGate!.future;
    }
    return super.createSession(
      prompt: prompt,
      referenceImagePaths: referenceImagePaths,
      sourceMode: sourceMode,
      modelId: modelId,
      aspectRatio: aspectRatio,
    );
  }

  @override
  Future<GenerationSession?> getSessionById(String sessionId) async {
    if (getByIdGate != null) {
      await getByIdGate!.future;
    }
    return super.getSessionById(sessionId);
  }
}

class ThrowingTestGeminiService extends GeminiApiService {
  @override
  Future<(bool ok, String message)> testConnection({
    required String apiKey,
    required String modelId,
    GeminiCancelToken? cancelToken,
  }) async {
    throw StateError('Simulated connection failure');
  }
}

class Unit2AuditRepository extends LibraryRepository {
  Unit2AuditRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? listSessionsGate;
  Completer<void>? getSessionByIdGate;
  bool failNextCreateSession = false;
  bool failNextListSessions = false;
  int listSessionsCalls = 0;

  @override
  Future<GenerationSession> createSession({
    required String prompt,
    required List<String> referenceImagePaths,
    required WorkspaceMode sourceMode,
    required String modelId,
    required String aspectRatio,
  }) async {
    if (failNextCreateSession) {
      failNextCreateSession = false;
      throw StateError('Transient createSession error');
    }
    return super.createSession(
      prompt: prompt,
      referenceImagePaths: referenceImagePaths,
      sourceMode: sourceMode,
      modelId: modelId,
      aspectRatio: aspectRatio,
    );
  }

  @override
  Future<List<GenerationSession>> listSessions({
    String searchQuery = '',
    WorkspaceMode? modeFilter,
    ReviewStatus? statusFilter,
    bool favoritesOnly = false,
    bool onlyWithImages = false,
    int? limit,
    int? offset,
  }) async {
    listSessionsCalls++;
    if (failNextListSessions) {
      failNextListSessions = false;
      throw StateError('Simulated listSessions error');
    }
    final gate = listSessionsGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.listSessions(
      searchQuery: searchQuery,
      modeFilter: modeFilter,
      statusFilter: statusFilter,
      favoritesOnly: favoritesOnly,
      onlyWithImages: onlyWithImages,
      limit: limit,
      offset: offset,
    );
  }

  @override
  Future<GenerationSession?> getSessionById(String sessionId) async {
    final gate = getSessionByIdGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.getSessionById(sessionId);
  }
}

class SlowSettingsService extends SettingsService {
  Completer<void>? saveGate;
  int saveCalls = 0;
  bool failNextSave = false;

  @override
  Future<void> save(AppSettings settings, {bool clearApiKey = false}) async {
    saveCalls++;
    final gate = saveGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    if (failNextSave) {
      failNextSave = false;
      throw StateError('Simulated settings save error');
    }
    await super.save(settings, clearApiKey: clearApiKey);
  }
}

class SessionLoadRaceRepository extends LibraryRepository {
  SessionLoadRaceRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  final Map<String, Completer<GenerationSession?>> pendingLoads = {};

  @override
  Future<GenerationSession?> getSessionById(String sessionId) async {
    final gate = pendingLoads[sessionId];
    if (gate != null) {
      return gate.future;
    }
    return super.getSessionById(sessionId);
  }
}

/// Persists the image first, then holds the returned record so a test can
/// interleave a session deletion between the DB/file write and the controller's
/// UI bookkeeping.
class GatedImageSaveRepository extends LibraryRepository {
  GatedImageSaveRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
  });

  Completer<void>? saveGate;
  Completer<void>? savedSignal;

  @override
  Future<GeneratedImageRecord> saveImageBytes({
    required String sessionId,
    required int paneIndex,
    required Uint8List bytes,
    required String mimeType,
    required WorkspaceMode sourceMode,
    required String modelId,
    int? durationMs,
    String? captionText,
  }) async {
    final record = await super.saveImageBytes(
      sessionId: sessionId,
      paneIndex: paneIndex,
      bytes: bytes,
      mimeType: mimeType,
      sourceMode: sourceMode,
      modelId: modelId,
      durationMs: durationMs,
      captionText: captionText,
    );
    final signal = savedSignal;
    if (signal != null && !signal.isCompleted) {
      signal.complete();
    }
    final gate = saveGate;
    if (gate != null) {
      await gate.future;
    }
    return record;
  }
}

class OversizedReferenceImage extends ReferenceImageItem {
  OversizedReferenceImage({
    required super.filePath,
    required super.fileName,
    required this.declaredLength,
  }) : super(mimeType: 'image/png');

  final int declaredLength;
  int readCount = 0;

  @override
  Future<int> length() async => declaredLength;

  @override
  Future<Uint8List> readBytes() async {
    readCount++;
    throw StateError('readBytes must not be called for an oversized image');
  }
}


class FakeInAppWebViewPlatform extends InAppWebViewPlatform {
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    return FakePlatformInAppWebViewWidget(params);
  }

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidgetStatic() {
    return FakePlatformInAppWebViewWidget(
      PlatformInAppWebViewWidgetCreationParams(),
    );
  }
}

class FakePlatformInAppWebViewWidget extends PlatformInAppWebViewWidget {
  FakePlatformInAppWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) {
    return InAppWebViewController.fromPlatform(platform: controller) as T;
  }

  @override
  void dispose() {}
}

class RecordingPlatformInAppWebViewController
    extends PlatformInAppWebViewController {
  RecordingPlatformInAppWebViewController({
    required this.onLoadUrl,
    required this.onEvaluateJavascript,
    this.onCallAsyncJavaScript,
    this.onCallAsyncJavaScriptWithArgs,
    WebUri? initialUrl,
    this.getUrlOverride,
  }) : _lastUrl = initialUrl,
       super.implementation(
         const PlatformInAppWebViewControllerCreationParams(id: 'rec'),
       );

  final void Function(String url) onLoadUrl;
  final void Function(String source) onEvaluateJavascript;
  final Future<CallAsyncJavaScriptResult?> Function(String functionBody)?
  onCallAsyncJavaScript;
  final AsyncJavaScriptCallHandler? onCallAsyncJavaScriptWithArgs;
  final Future<WebUri?> Function()? getUrlOverride;
  WebUri? _lastUrl;

  @override
  Future<CallAsyncJavaScriptResult?> callAsyncJavaScript({
    required String functionBody,
    Map<String, dynamic> arguments = const <String, dynamic>{},
    ContentWorld? contentWorld,
  }) async {
    if (onCallAsyncJavaScriptWithArgs != null) {
      return onCallAsyncJavaScriptWithArgs!(
        functionBody,
        arguments,
        contentWorld,
      );
    }
    if (onCallAsyncJavaScript != null) {
      return onCallAsyncJavaScript!(functionBody);
    }
    return null;
  }

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async {
    _lastUrl = urlRequest.url;
    if (urlRequest.url != null) {
      onLoadUrl(urlRequest.url.toString());
    }
  }

  @override
  Future<WebUri?> getUrl() async =>
      getUrlOverride != null ? getUrlOverride!() : _lastUrl;

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    onEvaluateJavascript(source);
    return null;
  }

  @override
  Future<void> dispose({bool isKeepAlive = false}) async {}
}

class DelayedReadReferenceItem extends ReferenceImageItem {
  const DelayedReadReferenceItem({
    required super.filePath,
    required super.fileName,
    required super.mimeType,
    required this.onBeforeReadBytes,
  });

  final VoidCallback onBeforeReadBytes;

  @override
  Future<Uint8List> readBytes() {
    onBeforeReadBytes();
    return super.readBytes();
  }
}

class InterceptingDbFactory implements DatabaseFactory {
  InterceptingDbFactory(
    this._inner, {
    required this.onAfterSessionsQuery,
    this.triggerOnEverySessionsQuery = false,
  });

  final DatabaseFactory _inner;
  final Future<void> Function(Database db) onAfterSessionsQuery;
  final bool triggerOnEverySessionsQuery;

  @override
  Future<bool> databaseExists(String path) => _inner.databaseExists(path);

  @override
  Future<void> deleteDatabase(String path) => _inner.deleteDatabase(path);

  @override
  Future<String> getDatabasesPath() => _inner.getDatabasesPath();

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    final db = await _inner.openDatabase(path, options: options);
    return InterceptingDatabase(
      db,
      onAfterSessionsQuery: onAfterSessionsQuery,
      triggerOnEverySessionsQuery: triggerOnEverySessionsQuery,
    );
  }

  @override
  Future<void> setDatabasesPath(String path) => _inner.setDatabasesPath(path);

  @override
  Future<Uint8List> readDatabaseBytes(String path) =>
      _inner.readDatabaseBytes(path);

  @override
  Future<void> writeDatabaseBytes(String path, Uint8List bytes) =>
      _inner.writeDatabaseBytes(path, bytes);
}

class InterceptingDatabase implements Database {
  InterceptingDatabase(
    this._inner, {
    required this.onAfterSessionsQuery,
    this.triggerOnEverySessionsQuery = false,
  });

  final Database _inner;
  final Future<void> Function(Database db) onAfterSessionsQuery;
  final bool triggerOnEverySessionsQuery;
  bool _triggered = false;

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    final rows = await _inner.query(
      table,
      distinct: distinct,
      columns: columns,
      where: where,
      whereArgs: whereArgs,
      groupBy: groupBy,
      having: having,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
    );
    if (table == 'sessions' &&
        (triggerOnEverySessionsQuery || !_triggered)) {
      _triggered = true;
      await onAfterSessionsQuery(_inner);
    }
    return rows;
  }

  @override
  Future<void> close() => _inner.close();

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get path => _inner.path;

  /// Intentionally delegates to `_inner.database` so callers expecting the
  /// underlying concrete sqflite instance are not broken. Interception hooks
  /// `query('sessions', ...)` only; `rawQuery` delegates directly to avoid
  /// unexpected double-triggers in existing tests.
  @override
  Database get database => _inner.database;

  @override
  Batch batch() => _inner.batch();

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      _inner.delete(table, where: where, whereArgs: whereArgs);

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      _inner.execute(sql, arguments);

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) => _inner.insert(
    table,
    values,
    nullColumnHack: nullColumnHack,
    conflictAlgorithm: conflictAlgorithm,
  );

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) =>
      _inner.rawDelete(sql, arguments);

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) =>
      _inner.rawInsert(sql, arguments);

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) => _inner.rawQuery(sql, arguments);

  @override
  Future<QueryCursor> rawQueryCursor(
    String sql,
    List<Object?>? arguments, {
    int? bufferSize,
  }) => _inner.rawQueryCursor(sql, arguments, bufferSize: bufferSize);

  @override
  Future<QueryCursor> queryCursor(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
    int? bufferSize,
  }) => _inner.queryCursor(
    table,
    distinct: distinct,
    columns: columns,
    where: where,
    whereArgs: whereArgs,
    groupBy: groupBy,
    having: having,
    orderBy: orderBy,
    limit: limit,
    offset: offset,
    bufferSize: bufferSize,
  );

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) =>
      _inner.rawUpdate(sql, arguments);

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) => _inner.transaction(action, exclusive: exclusive);

  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction txn) action) =>
      _inner.readTransaction(action);

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) => _inner.update(
    table,
    values,
    where: where,
    whereArgs: whereArgs,
    conflictAlgorithm: conflictAlgorithm,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class HookedSessionLoadRepository extends LibraryRepository {
  HookedSessionLoadRepository({
    required super.databasePathOverride,
    required super.storageDirOverride,
    required this.onBeforeGetSession,
  });

  final Future<void> Function(String sessionId) onBeforeGetSession;

  @override
  Future<GenerationSession?> getSessionById(String sessionId) async {
    await onBeforeGetSession(sessionId);
    return super.getSessionById(sessionId);
  }
}
