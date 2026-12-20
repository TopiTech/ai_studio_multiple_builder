import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../models/api_cost_models.dart';
import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../models/prompt_models.dart';

typedef SafFileWriter = Future<void> Function({
  required Uri treeUri,
  required String fileName,
  required String mimeType,
  required Uint8List bytes,
});

class LibraryStorageStats {
  const LibraryStorageStats({
    required this.totalBytes,
    required this.totalImageCount,
    required this.sessionCount,
    required this.rejectedImageCount,
    required this.rejectedBytes,
    required this.orphanFileCount,
    required this.orphanBytes,
    required this.emptyDirectoryCount,
  });

  final int totalBytes;
  final int totalImageCount;
  final int sessionCount;
  final int rejectedImageCount;
  final int rejectedBytes;
  final int orphanFileCount;
  final int orphanBytes;
  final int emptyDirectoryCount;

  bool get hasCleanupTargets =>
      rejectedImageCount > 0 || orphanFileCount > 0 || emptyDirectoryCount > 0;

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class _PreparedExportPlan {
  const _PreparedExportPlan({
    required this.entries,
    required this.metadataJsonBytes,
    required this.metadataFileName,
  });

  final List<_ExportFileEntry> entries;
  final Uint8List? metadataJsonBytes;
  final String metadataFileName;
}

class _ExportFileEntry {
  const _ExportFileEntry({
    required this.sourceFile,
    required this.outName,
    required this.mimeType,
    required this.exportJson,
  });

  final File sourceFile;
  final String outName;
  final String mimeType;
  final Map<String, dynamic> exportJson;
}

class LibraryRepository {
  LibraryRepository({
    this.databasePathOverride,
    this.storageDirOverride,
    @visibleForTesting this.databaseFactoryOverride,
  });

  static const MethodChannel _safExportChannel = MethodChannel(
    'com.topitech.ai_studio_multiple_builder/saf_export',
  );

  final String? databasePathOverride;
  final Directory? storageDirOverride;
  @visibleForTesting
  final DatabaseFactory? databaseFactoryOverride;
  final _uuid = const Uuid();
  final Set<String> _inFlightSavePaths = {};
  final Map<String, int> _inFlightSaveSessionCounts = {};
  int _completedSaveSeq = 0;
  Database? _db;
  Future<Database>? _openingDb;
  Future<void>? _closingFuture;
  int _openEpoch = 0;
  bool _isClosed = false;

  static bool _ffiInitialized = false;

  static void ensureInitialized() {
    if (!_ffiInitialized &&
        !kIsWeb &&
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      _ffiInitialized = true;
    }
  }

  Future<Database> _getDb() async {
    if (_isClosed) {
      throw StateError('LibraryRepository is closed');
    }
    final epoch = _openEpoch;
    final current = _db;
    if (current != null && current.isOpen) return current;
    final inFlight = _openingDb;
    if (inFlight != null) {
      final db = await inFlight;
      if (_isClosed || epoch != _openEpoch || !db.isOpen) {
        throw StateError('LibraryRepository was closed while opening');
      }
      return db;
    }

    final future = _openDbForEpoch(epoch);
    _openingDb = future;
    try {
      return await future;
    } finally {
      // close() may already have cleared the in-flight entry.
      if (identical(_openingDb, future)) {
        _openingDb = null;
      }
    }
  }

  Future<Database> _openDbForEpoch(int epoch) async {
    final db = await _openDbInternal();
    if (_isClosed || epoch != _openEpoch) {
      if (db.isOpen) {
        try {
          await db.close();
        } catch (_) {}
      }
      throw StateError('LibraryRepository was closed while opening');
    }
    _db = db;
    return db;
  }

  Future<Database> _openDbInternal() async {
    final factory = databaseFactoryOverride;
    if (factory == null) {
      ensureInitialized();
    }

    final String dbPath;
    if (databasePathOverride != null) {
      dbPath = databasePathOverride!;
    } else {
      final supportDir = await getApplicationSupportDirectory();
      await supportDir.create(recursive: true);
      dbPath = p.join(supportDir.path, 'ai_studio_library.db');
    }

    final options = OpenDatabaseOptions(
      version: 3,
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
        await db.execute(
          'CREATE INDEX idx_images_session_id ON images(session_id)',
        );
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_images_session_status_fav '
          'ON images(session_id, status, is_favorite)',
        );
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_images_status ON images(status)',
        );
        await db.execute(
          'CREATE INDEX idx_sessions_created_at ON sessions(created_at DESC)',
        );
        await _createPromptTables(db);
        await _createCostTables(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await _createPromptTables(db);
        }
        if (oldVersion < 3) {
          await _createCostTables(db);
        }
      },
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
        await db.rawQuery('PRAGMA busy_timeout = 5000');
        if (dbPath != ':memory:') {
          try {
            await db.rawQuery('PRAGMA journal_mode = WAL');
            await db.execute('PRAGMA synchronous = NORMAL');
          } catch (_) {}
        }
        try {
          await db.execute('PRAGMA temp_store = MEMORY');
        } catch (_) {}
      },
      onOpen: (db) async {
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_images_session_status_fav '
          'ON images(session_id, status, is_favorite)',
        );
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_images_status ON images(status)',
        );
      },
    );
    return factory != null
        ? factory.openDatabase(dbPath, options: options)
        : openDatabase(
            dbPath,
            version: options.version,
            onCreate: options.onCreate,
            onUpgrade: options.onUpgrade,
            onConfigure: options.onConfigure,
            onOpen: options.onOpen,
          );
  }

  static Future<void> _createPromptTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS prompt_templates (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        content TEXT NOT NULL,
        category TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_prompt_templates_updated '
      'ON prompt_templates(updated_at DESC)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS prompt_history (
        id TEXT PRIMARY KEY,
        prompt TEXT NOT NULL UNIQUE,
        used_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_prompt_history_used_at '
      'ON prompt_history(used_at DESC)',
    );
  }

  static Future<void> _createCostTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS api_cost_logs (
        id TEXT PRIMARY KEY,
        model_id TEXT NOT NULL,
        resolution TEXT NOT NULL,
        image_count INTEGER NOT NULL,
        estimated_usd REAL NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_api_cost_logs_created '
      'ON api_cost_logs(created_at DESC)',
    );
  }

  static final RegExp _invalidSessionIdChars = RegExp(r'[\x00-\x1F\x7F:<>\"|?*]');
  static final RegExp _windowsReservedDeviceName = RegExp(
    r'^(con|prn|aux|nul|conin\$|conout\$|com[0-9\u00B9\u00B2\u00B3]|lpt[0-9\u00B9\u00B2\u00B3])$',
    caseSensitive: false,
  );
  static const int _maxSessionIdLength = 128;

  Directory _resolveSessionDir(Directory rootDir, String sessionId) {
    final trimmed = sessionId.trim();
    final stem = trimmed.split('.').first.trim();
    if (trimmed.isEmpty ||
        trimmed != sessionId ||
        trimmed.length > _maxSessionIdLength ||
        trimmed.contains('/') ||
        trimmed.contains('\\') ||
        _invalidSessionIdChars.hasMatch(trimmed) ||
        trimmed == '.' ||
        trimmed == '..' ||
        trimmed.endsWith('.') ||
        trimmed.endsWith(' ') ||
        _windowsReservedDeviceName.hasMatch(stem)) {
      throw ArgumentError.value(sessionId, 'sessionId', 'Invalid session id');
    }
    final rootCanonical = _normalizePathForCompare(rootDir.absolute.path);
    final candidate = _normalizePathForCompare(p.join(rootCanonical, trimmed));
    if (!p.isWithin(rootCanonical, candidate)) {
      throw ArgumentError.value(
        sessionId,
        'sessionId',
        'Session directory escapes storage root',
      );
    }
    return Directory(candidate);
  }

  Future<Directory> _resolveVerifiedSessionDir(
    Directory rootDir,
    String sessionId,
  ) async {
    final sessionDir = _resolveSessionDir(rootDir, sessionId);
    final entityType = await FileSystemEntity.type(
      sessionDir.path,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw ArgumentError.value(
        sessionId,
        'sessionId',
        'Session directory must not be a symlink',
      );
    }
    final resolvedRoot = await _resolveCanonicalPathOrNull(rootDir.path);
    final resolvedSession = await _resolveCanonicalPathOrNull(sessionDir.path);
    if (resolvedRoot == null || resolvedSession == null) {
      throw StateError('Failed to resolve canonical storage path');
    }
    if (!p.isWithin(resolvedRoot, resolvedSession)) {
      throw ArgumentError.value(
        sessionId,
        'sessionId',
        'Session directory escapes storage root',
      );
    }
    return sessionDir;
  }

  static String _escapeSqlLike(String input) {
    return input
        .replaceAll('\\', '\\\\')
        .replaceAll('%', '\\%')
        .replaceAll('_', '\\_');
  }

  Future<Directory> _getImagesRootDir() async {
    if (storageDirOverride != null) {
      await storageDirOverride!.create(recursive: true);
      return storageDirOverride!;
    }
    final supportDir = await getApplicationSupportDirectory();
    final dir = Directory(p.join(supportDir.path, 'generated_images'));
    await dir.create(recursive: true);
    return dir;
  }

  Future<GenerationSession> createSession({
    required String prompt,
    required List<String> referenceImagePaths,
    required WorkspaceMode sourceMode,
    required String modelId,
    required String aspectRatio,
  }) async {
    final db = await _getDb();
    final session = GenerationSession(
      id: _uuid.v4(),
      prompt: prompt,
      referenceImagePaths: referenceImagePaths,
      sourceMode: sourceMode,
      modelId: modelId,
      aspectRatio: aspectRatio,
      createdAt: DateTime.now(),
    );
    await db.insert('sessions', session.toDbMap());
    return session;
  }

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
    RangeError.checkNotNegative(paneIndex, 'paneIndex');
    if (bytes.isEmpty) {
      throw ArgumentError.value(
        bytes.length,
        'bytes',
        'Image bytes must not be empty',
      );
    }
    final db = await _getDb();
    final rootDir = await _getImagesRootDir();
    final sessionDir = await _resolveVerifiedSessionDir(rootDir, sessionId);

    _inFlightSaveSessionCounts[sessionId] =
        (_inFlightSaveSessionCounts[sessionId] ?? 0) + 1;
    var pathRegistered = false;
    late final String canonicalPath;
    try {
      final existingSession = await db.query(
        'sessions',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [sessionId],
        limit: 1,
      );
      if (existingSession.isEmpty) {
        throw StateError('Session not found: $sessionId');
      }

      final safeMimeType = ImageMediaUtils.sanitizeMimeType(mimeType);
      final id = _uuid.v4();
      final ext = ImageMediaUtils.extensionForMime(safeMimeType);
      final filePath = p.join(sessionDir.path, 'pane_${paneIndex + 1}_$id$ext');
      final file = File(filePath);

      final record = GeneratedImageRecord(
        id: id,
        sessionId: sessionId,
        paneIndex: paneIndex,
        filePath: filePath,
        mimeType: safeMimeType,
        status: ReviewStatus.unreviewed,
        isFavorite: false,
        note: '',
        sourceMode: sourceMode,
        modelId: modelId,
        createdAt: DateTime.now(),
        durationMs: durationMs,
        captionText: captionText,
      );

      bool dirExistedBefore = false;
      final resolvedRoot = await _resolveCanonicalPathOrNull(rootDir.path);
      canonicalPath = (resolvedRoot != null
              ? await _canonicalRelativeKeyOrNull(filePath, resolvedRoot)
              : null) ??
          _canonicalPathKey(filePath);
      _inFlightSavePaths.add(canonicalPath);
      pathRegistered = true;
      try {
        dirExistedBefore = await sessionDir.exists();
        await sessionDir.create(recursive: true);
        await file.writeAsBytes(bytes, flush: true);
        await db.insert('images', record.toDbMap());
        _completedSaveSeq++;
      } catch (_) {
        try {
          if (await file.exists()) {
            await file.delete();
          }
          if ((_inFlightSaveSessionCounts[sessionId] ?? 0) <= 1 &&
              await sessionDir.exists() &&
              await sessionDir.list().isEmpty) {
            var shouldDeleteDir = !dirExistedBefore;
            if (!shouldDeleteDir && !_isClosed && db.isOpen) {
              try {
                final stillExists = await db.query(
                  'sessions',
                  columns: ['id'],
                  where: 'id = ?',
                  whereArgs: [sessionId],
                  limit: 1,
                );
                shouldDeleteDir = stillExists.isEmpty;
              } catch (_) {}
            }
            if (shouldDeleteDir) {
              await sessionDir.delete();
            }
          }
        } catch (_) {}
        rethrow;
      }
      return record;
    } finally {
      if (pathRegistered) {
        _inFlightSavePaths.remove(canonicalPath);
      }
      final remaining = (_inFlightSaveSessionCounts[sessionId] ?? 0) - 1;
      if (remaining <= 0) {
        _inFlightSaveSessionCounts.remove(sessionId);
      } else {
        _inFlightSaveSessionCounts[sessionId] = remaining;
      }
    }
  }

  Future<List<GenerationSession>> listSessions({
    String searchQuery = '',
    WorkspaceMode? modeFilter,
    ReviewStatus? statusFilter,
    bool favoritesOnly = false,
    bool onlyWithImages = false,
    int? limit,
    int? offset,
  }) async {
    if (limit != null && limit <= 0) return [];
    if (offset != null && offset < 0) return [];
    final db = await _getDb();
    final whereParts = <String>[];
    final whereArgs = <Object?>[];

    if (searchQuery.trim().isNotEmpty) {
      whereParts.add("prompt LIKE ? ESCAPE '\\'");
      whereArgs.add('%${_escapeSqlLike(searchQuery.trim())}%');
    }
    if (modeFilter != null) {
      whereParts.add('source_mode = ?');
      whereArgs.add(modeFilter.name);
    }
    if (onlyWithImages) {
      whereParts.add(
        'EXISTS (SELECT 1 FROM images WHERE images.session_id = sessions.id)',
      );
    }
    if (statusFilter != null) {
      whereParts.add(
        'EXISTS (SELECT 1 FROM images WHERE images.session_id = sessions.id AND images.status = ?)',
      );
      whereArgs.add(statusFilter.name);
    }
    if (favoritesOnly) {
      whereParts.add(
        'EXISTS (SELECT 1 FROM images WHERE images.session_id = sessions.id AND images.is_favorite = 1)',
      );
    }

    final effectiveOffset = (offset != null && offset > 0) ? offset : null;
    final effectiveLimit =
        (limit == null && effectiveOffset != null) ? -1 : limit;

    final sessionRows = await db.query(
      'sessions',
      where: whereParts.isEmpty ? null : whereParts.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: 'created_at DESC, rowid DESC',
      limit: effectiveLimit,
      offset: effectiveOffset,
    );

    if (sessionRows.isEmpty) return [];

    final sessionIds = <String>[
      for (final row in sessionRows)
        if (ModelParseUtils.tryString(row['id']) case final id?
            when id.isNotEmpty)
          id,
    ];
    if (sessionIds.isEmpty) return [];
    final imagesBySession = await _loadImagesForSessionIds(db, sessionIds);

    final sessions = <GenerationSession>[];
    for (final row in sessionRows) {
      final sessionId = ModelParseUtils.tryString(row['id']);
      if (sessionId == null || sessionId.isEmpty) continue;
      final imgs = imagesBySession[sessionId] ?? const [];
      if (onlyWithImages && imgs.isEmpty) {
        continue;
      }
      if (statusFilter != null &&
          !imgs.any((img) => img.status == statusFilter)) {
        continue;
      }
      if (favoritesOnly && !imgs.any((img) => img.isFavorite)) {
        continue;
      }
      sessions.add(GenerationSession.fromDbMap(row, images: imgs));
    }
    return sessions;
  }

  Future<GenerationSession?> getSessionById(String sessionId) async {
    final db = await _getDb();
    final rows = await db.query(
      'sessions',
      where: 'id = ?',
      whereArgs: [sessionId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final imagesBySession = await _loadImagesForSessionIds(db, [sessionId]);
    return GenerationSession.fromDbMap(
      rows.first,
      images: imagesBySession[sessionId] ?? const [],
    );
  }

  Future<GenerationSession?> getLatestSession({
    bool onlyWithImages = false,
  }) async {
    final db = await _getDb();
    if (!onlyWithImages) {
      final rows = await db.query(
        'sessions',
        where: "typeof(id) = 'text' AND id != ''",
        orderBy: 'created_at DESC, rowid DESC',
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final sessionId = ModelParseUtils.tryString(rows.first['id']);
      if (sessionId == null || sessionId.isEmpty) return null;
      final imagesBySession = await _loadImagesForSessionIds(db, [sessionId]);
      return GenerationSession.fromDbMap(
        rows.first,
        images: imagesBySession[sessionId] ?? const [],
      );
    }

    int? cursorCreatedAt;
    int? cursorRowId;
    while (true) {
      final whereParts = <String>[
        "typeof(id) = 'text' AND id != ''",
        'EXISTS (SELECT 1 FROM images WHERE images.session_id = sessions.id)',
      ];
      final whereArgs = <Object?>[];
      if (cursorCreatedAt != null && cursorRowId != null) {
        whereParts.add(
          '(created_at < ? OR (created_at = ? AND rowid < ?))',
        );
        whereArgs.addAll([cursorCreatedAt, cursorCreatedAt, cursorRowId]);
      }
      final rows = await db.query(
        'sessions',
        columns: const [
          'rowid AS _cursor_rowid',
          'id',
          'prompt',
          'reference_image_paths',
          'source_mode',
          'model_id',
          'aspect_ratio',
          'created_at',
        ],
        where: whereParts.join(' AND '),
        whereArgs: whereArgs.isEmpty ? null : whereArgs,
        orderBy: 'created_at DESC, rowid DESC',
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final row = rows.first;
      final rawSessionId = row['id'];
      final rawCursorCreatedAt = row['created_at'];
      final rawCursorRowId = row['_cursor_rowid'];
      final nextCreatedAt = rawCursorCreatedAt is int
          ? rawCursorCreatedAt
          : (rawCursorCreatedAt is num ? rawCursorCreatedAt.toInt() : null);
      final nextRowId = rawCursorRowId is int
          ? rawCursorRowId
          : (rawCursorRowId is num ? rawCursorRowId.toInt() : null);
      if (rawSessionId is String && rawSessionId.isNotEmpty) {
        final imagesBySession = await _loadImagesForSessionIds(db, [
          rawSessionId,
        ]);
        final images = imagesBySession[rawSessionId] ?? const [];
        if (images.isNotEmpty) {
          return GenerationSession.fromDbMap(
            row,
            images: images,
          );
        }
      }
      if (nextCreatedAt == null || nextRowId == null) {
        return null;
      }
      cursorCreatedAt = nextCreatedAt;
      cursorRowId = nextRowId;
    }
  }

  Future<Map<String, List<GeneratedImageRecord>>> _loadImagesForSessionIds(
    Database db,
    List<String> sessionIds,
  ) async {
    final imagesBySession = <String, List<GeneratedImageRecord>>{};
    if (sessionIds.isEmpty) return imagesBySession;

    const chunkSize = 500;
    for (var start = 0; start < sessionIds.length; start += chunkSize) {
      final end = (start + chunkSize).clamp(0, sessionIds.length);
      final chunk = sessionIds.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(', ');
      final imageRows = await db.query(
        'images',
        where: 'session_id IN ($placeholders)',
        whereArgs: chunk,
        orderBy: 'pane_index ASC, created_at ASC, rowid ASC',
      );
      for (final row in imageRows) {
        final record = GeneratedImageRecord.fromDbMap(row);
        imagesBySession.putIfAbsent(record.sessionId, () => []).add(record);
      }
    }
    return imagesBySession;
  }

  Future<void> updateImageReview({
    required String imageId,
    ReviewStatus? status,
    bool? isFavorite,
    String? note,
  }) async {
    final db = await _getDb();
    final updates = <String, Object?>{};
    if (status != null) updates['status'] = status.name;
    if (isFavorite != null) updates['is_favorite'] = isFavorite ? 1 : 0;
    if (note != null) updates['note'] = note;
    if (updates.isEmpty) return;

    await db.update(
      'images',
      updates,
      where: 'id = ?',
      whereArgs: [imageId],
    );
  }

  Future<void> deleteSession(String sessionId) async {
    final db = await _getDb();
    final rootDir = await _getImagesRootDir();
    final sessionDir = await _resolveVerifiedSessionDir(rootDir, sessionId);
    await db.delete('sessions', where: 'id = ?', whereArgs: [sessionId]);
    await _deleteDirectoryWithRetry(sessionDir);
  }

  Future<void> _deleteFileWithRetry(File file) async {
    const retryDelaysMs = [50, 100];
    for (var attempt = 0; attempt <= retryDelaysMs.length; attempt++) {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.file) {
        throw FileSystemException('Refusing to delete non-regular file');
      }
      try {
        await file.delete();
        return;
      } on FileSystemException {
        if (attempt >= retryDelaysMs.length) rethrow;
        await Future<void>.delayed(
          Duration(milliseconds: retryDelaysMs[attempt]),
        );
      }
    }
  }

  Future<void> _deleteDirectoryWithRetry(Directory dir) async {
    const retryDelaysMs = [50, 100];
    for (var attempt = 0; attempt <= retryDelaysMs.length; attempt++) {
      if (!await dir.exists()) return;
      try {
        await dir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt >= retryDelaysMs.length) rethrow;
        await Future<void>.delayed(
          Duration(milliseconds: retryDelaysMs[attempt]),
        );
      }
    }
  }

  static final RegExp _safeExtPattern = RegExp(r'^\.[a-zA-Z0-9]{1,8}$');

  static String _sessionFileTag(String sessionId) {
    // FNV-1a over the full id avoids prefix/suffix collisions between session
    // ids while keeping export filenames short.
    var hash = 0x811c9dc5;
    for (final unit in sessionId.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  Future<_PreparedExportPlan> _prepareSessionExportPlan({
    required GenerationSession session,
    required bool pickedOnly,
    required bool includeMetadataJson,
  }) {
    final targets = pickedOnly
        ? session.images.where((e) => e.status == ReviewStatus.picked).toList()
        : session.images;
    return _prepareExportPlanForRecords(
      session: session,
      targets: targets,
      includeMetadataJson: includeMetadataJson,
    );
  }

  Future<_PreparedExportPlan> _prepareExportPlanForRecords({
    required GenerationSession session,
    required List<GeneratedImageRecord> targets,
    required bool includeMetadataJson,
  }) async {
    final entries = <_ExportFileEntry>[];
    final exportedItems = <Map<String, dynamic>>[];
    final timestamp = session.createdAt.millisecondsSinceEpoch;
    // Include a short session tag so two batches created in the same millisecond
    // (or exported from a filtered/old library) cannot overwrite each other.
    final sessionTag = _sessionFileTag(session.id);
    final rootDir = await _getImagesRootDir();
    final resolvedRoot = await _resolveCanonicalPathOrNull(rootDir.path);
    if (resolvedRoot == null) {
      throw StateError('Failed to resolve canonical storage root');
    }

    for (var i = 0; i < targets.length; i++) {
      final img = targets[i];
      if (img.filePath.trim().isEmpty) continue;
      final entityType = await FileSystemEntity.type(
        img.filePath,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.file) {
        if (entityType != FileSystemEntityType.notFound) {
          debugPrint(
            'LibraryRepository: skipping non-regular export source '
            '($entityType)',
          );
        }
        continue;
      }
      final resolvedSource = await _resolveCanonicalPathOrNull(img.filePath);
      if (resolvedSource == null || !p.isWithin(resolvedRoot, resolvedSource)) {
        debugPrint(
          'LibraryRepository: skipping export source outside storage root',
        );
        continue;
      }
      final sourceFile = File(img.filePath);
      final safeMime = ImageMediaUtils.sanitizeMimeType(img.mimeType);
      var ext = p.extension(img.filePath);
      if (!_safeExtPattern.hasMatch(ext)) {
        ext = ImageMediaUtils.extensionForMime(safeMime);
      }
      final outName =
          'aistudio_${timestamp}_${sessionTag}_pane${img.paneIndex + 1}_${i + 1}$ext';
      final exportJson = img.toExportJson();
      entries.add(
        _ExportFileEntry(
          sourceFile: sourceFile,
          outName: outName,
          mimeType: safeMime,
          exportJson: exportJson,
        ),
      );
      exportedItems.add({
        ...exportJson,
        'exportedFileName': outName,
      });
    }

    Uint8List? metadataJsonBytes;
    final metadataFileName =
        'aistudio_${timestamp}_${sessionTag}_metadata.json';
    if (includeMetadataJson && entries.isNotEmpty) {
      final payload = {
        'sessionId': session.id,
        'prompt': session.prompt,
        'sourceMode': session.sourceMode.name,
        'modelId': session.modelId,
        'aspectRatio': session.aspectRatio,
        'createdAt': session.createdAt.toUtc().toIso8601String(),
        'exportedCount': entries.length,
        'images': exportedItems,
      };
      metadataJsonBytes = Uint8List.fromList(
        utf8.encode(const JsonEncoder.withIndent('  ').convert(payload)),
      );
    }

    return _PreparedExportPlan(
      entries: entries,
      metadataJsonBytes: metadataJsonBytes,
      metadataFileName: metadataFileName,
    );
  }

  Future<int> _writePlanToDirectory(
    _PreparedExportPlan plan,
    String targetDirectoryPath,
  ) async {
    if (plan.entries.isEmpty) return 0;

    final targetDir = Directory(targetDirectoryPath);
    await targetDir.create(recursive: true);

    final runTag = _uuid.v4().substring(0, 8);
    final staged = <({File tempFile, File destFile, File backupFile})>[];
    final pendingTempFiles = <File>[];
    final backups = <({File destFile, File backupFile})>[];
    final installedNew = <File>[];

    try {
      for (var i = 0; i < plan.entries.length; i++) {
        final entry = plan.entries[i];
        final destFile = File(p.join(targetDir.path, entry.outName));
        final tempFile = File(
          p.join(targetDir.path, '.aistudio_tmp_${runTag}_$i'),
        );
        final backupFile = File(
          p.join(targetDir.path, '.aistudio_bak_${runTag}_$i'),
        );
        pendingTempFiles.add(tempFile);
        await entry.sourceFile.copy(tempFile.path);
        staged.add((
          tempFile: tempFile,
          destFile: destFile,
          backupFile: backupFile,
        ));
      }

      if (plan.metadataJsonBytes != null) {
        final destFile = File(p.join(targetDir.path, plan.metadataFileName));
        final tempFile = File(
          p.join(targetDir.path, '.aistudio_tmp_${runTag}_meta'),
        );
        final backupFile = File(
          p.join(targetDir.path, '.aistudio_bak_${runTag}_meta'),
        );
        pendingTempFiles.add(tempFile);
        await tempFile.writeAsBytes(plan.metadataJsonBytes!, flush: true);
        staged.add((
          tempFile: tempFile,
          destFile: destFile,
          backupFile: backupFile,
        ));
      }

      for (final item in staged) {
        final destType = await FileSystemEntity.type(
          item.destFile.path,
          followLinks: false,
        );
        if (destType != FileSystemEntityType.notFound &&
            destType != FileSystemEntityType.file) {
          throw FileSystemException(
            'エクスポート先に同名ディレクトリまたはシンボリックリンクが存在します',
            item.destFile.path,
          );
        }
      }

      for (final item in staged) {
        final destType = await FileSystemEntity.type(
          item.destFile.path,
          followLinks: false,
        );
        if (destType != FileSystemEntityType.notFound &&
            destType != FileSystemEntityType.file) {
          throw FileSystemException(
            'エクスポート先に同名ディレクトリまたはシンボリックリンクが存在します',
            item.destFile.path,
          );
        }
        final hadExisting = destType == FileSystemEntityType.file;
        if (hadExisting) {
          await item.destFile.rename(item.backupFile.path);
          backups.add((destFile: item.destFile, backupFile: item.backupFile));
        }
        await item.tempFile.rename(item.destFile.path);
        if (!hadExisting) {
          installedNew.add(item.destFile);
        }
      }
    } catch (_) {
      for (final file in installedNew) {
        try {
          if (await file.exists()) {
            await file.delete();
          }
        } catch (_) {}
      }
      for (final backup in backups.reversed) {
        try {
          if (await backup.destFile.exists()) {
            await backup.destFile.delete();
          }
        } catch (_) {}
        try {
          if (await backup.backupFile.exists()) {
            await backup.backupFile.rename(backup.destFile.path);
          }
        } catch (_) {}
      }
      for (final tempFile in pendingTempFiles) {
        try {
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        } catch (_) {}
      }
      rethrow;
    }

    for (final backup in backups) {
      try {
        if (await backup.backupFile.exists()) {
          await backup.backupFile.delete();
        }
      } catch (e) {
        debugPrint(
          'LibraryRepository: failed to remove export backup (${e.runtimeType})',
        );
      }
    }

    return plan.entries.length;
  }

  Future<int> _writePlanToSaf(
    _PreparedExportPlan plan,
    Uri treeUri, {
    SafFileWriter? safWriter,
  }) async {
    if (plan.entries.isEmpty) return 0;

    if (safWriter != null) {
      for (final entry in plan.entries) {
        final bytes = await entry.sourceFile.readAsBytes();
        await safWriter(
          treeUri: treeUri,
          fileName: entry.outName,
          mimeType: entry.mimeType,
          bytes: bytes,
        );
      }

      if (plan.metadataJsonBytes != null) {
        await safWriter(
          treeUri: treeUri,
          fileName: plan.metadataFileName,
          mimeType: 'application/json',
          bytes: plan.metadataJsonBytes!,
        );
      }

      return plan.entries.length;
    }

    final createdDocUris = <String>[];
    try {
      for (final entry in plan.entries) {
        final createdUri = await _writeSafSourceFileViaPlatformChannel(
          treeUri: treeUri,
          fileName: entry.outName,
          mimeType: entry.mimeType,
          sourceFilePath: entry.sourceFile.path,
        );
        if (createdUri != null && createdUri.isNotEmpty) {
          createdDocUris.add(createdUri);
        }
      }

      if (plan.metadataJsonBytes != null) {
        final createdUri = await _writeSafFileViaPlatformChannel(
          treeUri: treeUri,
          fileName: plan.metadataFileName,
          mimeType: 'application/json',
          bytes: plan.metadataJsonBytes!,
        );
        if (createdUri != null && createdUri.isNotEmpty) {
          createdDocUris.add(createdUri);
        }
      }
    } catch (_) {
      for (final docUri in createdDocUris.reversed) {
        try {
          await _deleteSafDocumentViaPlatformChannel(docUri);
        } on TimeoutException {
          debugPrint('LibraryRepository: timed out rolling back SAF document');
        } catch (e) {
          debugPrint(
            'LibraryRepository: failed to roll back SAF document '
            '(${e.runtimeType})',
          );
        }
      }
      rethrow;
    }

    return plan.entries.length;
  }

  Future<int> exportSessionImages({
    required GenerationSession session,
    required String targetDirectoryPath,
    required bool pickedOnly,
    bool includeMetadataJson = true,
  }) async {
    final plan = await _prepareSessionExportPlan(
      session: session,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
    );
    return _writePlanToDirectory(plan, targetDirectoryPath);
  }

  Future<int> exportSessionImagesToSaf({
    required GenerationSession session,
    required Uri treeUri,
    required bool pickedOnly,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) async {
    final plan = await _prepareSessionExportPlan(
      session: session,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
    );
    return _writePlanToSaf(plan, treeUri, safWriter: safWriter);
  }

  Future<int> exportImageRecords({
    required GenerationSession session,
    required List<GeneratedImageRecord> records,
    required String targetDirectoryPath,
    bool includeMetadataJson = true,
  }) async {
    if (records.isEmpty) return 0;
    final plan = await _prepareExportPlanForRecords(
      session: session,
      targets: records,
      includeMetadataJson: includeMetadataJson,
    );
    return _writePlanToDirectory(plan, targetDirectoryPath);
  }

  Future<int> exportImageRecordsToSaf({
    required GenerationSession session,
    required List<GeneratedImageRecord> records,
    required Uri treeUri,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) async {
    if (records.isEmpty) return 0;
    final plan = await _prepareExportPlanForRecords(
      session: session,
      targets: records,
      includeMetadataJson: includeMetadataJson,
    );
    return _writePlanToSaf(plan, treeUri, safWriter: safWriter);
  }

  static String _stripWindowsExtendedPrefix(String rawPath) {
    if (rawPath.startsWith(r'\\?\UNC\')) {
      return r'\\' + rawPath.substring(r'\\?\UNC\'.length);
    }
    if (rawPath.startsWith(r'\\?\')) {
      return rawPath.substring(r'\\?\'.length);
    }
    if (rawPath.startsWith('//?/UNC/')) {
      return '//${rawPath.substring('//?/UNC/'.length)}';
    }
    if (rawPath.startsWith('//?/')) {
      return rawPath.substring('//?/'.length);
    }
    return rawPath;
  }

  static String _normalizePathForCompare(String rawPath) {
    final normalized = p.normalize(_stripWindowsExtendedPrefix(rawPath));
    return (!kIsWeb && Platform.isWindows)
        ? normalized.toLowerCase()
        : normalized;
  }

  static String _canonicalPathKey(String rawPath) {
    return _normalizePathForCompare(File(rawPath).absolute.path);
  }

  static Future<String?> _resolveCanonicalPathOrNull(String rawPath) async {
    if (rawPath.trim().isEmpty) return null;
    final absPath = _stripWindowsExtendedPrefix(File(rawPath).absolute.path);
    try {
      final resolved = await File(absPath).resolveSymbolicLinks();
      return _normalizePathForCompare(resolved);
    } on FileSystemException {
      if (await FileSystemEntity.type(absPath, followLinks: false) ==
          FileSystemEntityType.link) {
        return null;
      }
      // Fall back to resolving the nearest existing ancestor so non-existent
      // targets under valid symlinked directories still canonicalize cleanly.
      var current = absPath;
      final trailing = <String>[];
      while (true) {
        final parent = p.dirname(current);
        if (parent == current) return null;
        trailing.add(p.basename(current));
        current = parent;
        final type = await FileSystemEntity.type(current, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        try {
          final resolvedBase = await Directory(current).resolveSymbolicLinks();
          var joined = _stripWindowsExtendedPrefix(resolvedBase);
          for (var i = trailing.length - 1; i >= 0; i--) {
            joined = p.join(joined, trailing[i]);
          }
          return _normalizePathForCompare(joined);
        } on FileSystemException {
          return null;
        }
      }
    }
  }

  static Future<String?> _canonicalRelativeKeyOrNull(
    String rawPath,
    String resolvedRoot,
  ) async {
    final resolved = await _resolveCanonicalPathOrNull(rawPath);
    if (resolved == null) return null;
    if (!p.isWithin(resolvedRoot, resolved)) return null;
    final rel = p.relative(resolved, from: resolvedRoot);
    if (rel == '.' || p.isAbsolute(rel)) return null;
    final normalizedRel = p.normalize(rel).replaceAll('\\', '/');
    return (!kIsWeb && Platform.isWindows)
        ? normalizedRel.toLowerCase()
        : normalizedRel;
  }

  Set<String> _effectiveProtectedSessionIds(Set<String> protectedSessionIds) {
    if (_inFlightSaveSessionCounts.isEmpty) return protectedSessionIds;
    return <String>{...protectedSessionIds, ..._inFlightSaveSessionCounts.keys};
  }

  String? _topLevelRelativeSessionId(String targetPath, Directory rootDir) {
    final relPath = p.relative(targetPath, from: rootDir.path);
    if (relPath == '.' || p.isAbsolute(relPath)) return null;
    final relParts = p.split(relPath);
    if (relParts.isEmpty || relParts.first == '..') return null;
    return relParts.first;
  }

  bool _isProtectedSessionMatch(
    String sessionId,
    Set<String> protectedSessionIds,
  ) {
    if (protectedSessionIds.isEmpty) return false;
    if (protectedSessionIds.contains(sessionId)) return true;
    if (!kIsWeb && Platform.isWindows) {
      final lower = sessionId.toLowerCase();
      return protectedSessionIds.any((id) => id.toLowerCase() == lower);
    }
    return false;
  }

  bool _isInsideProtectedSessionDir(
    String filePath,
    Directory rootDir,
    Set<String> protectedSessionIds,
  ) {
    final effectiveProtected = _effectiveProtectedSessionIds(
      protectedSessionIds,
    );
    if (effectiveProtected.isEmpty) return false;
    final relPath = p.relative(filePath, from: rootDir.path);
    if (relPath == '.' || p.isAbsolute(relPath)) return false;
    final relParts = p.split(relPath);
    return relParts.length >= 2 &&
        relParts.first != '..' &&
        _isProtectedSessionMatch(relParts.first, effectiveProtected);
  }

  bool _isProtectedDirectory(
    String dirPath,
    Directory rootDir,
    Set<String> protectedSessionIds,
  ) {
    final effectiveProtected = _effectiveProtectedSessionIds(
      protectedSessionIds,
    );
    final topSessionId = _topLevelRelativeSessionId(dirPath, rootDir);
    return topSessionId != null &&
        _isProtectedSessionMatch(topSessionId, effectiveProtected);
  }

  Future<({
    Map<String, String> pathStatus,
    int totalImageCount,
    int rejectedImageCount,
    bool hasUnresolvedDbPaths,
  })> _queryDbImagePathStatus(Database db, String? resolvedRoot) async {
    final imageRows = await db.query(
      'images',
      columns: ['id', 'file_path', 'status'],
    );
    final pathStatus = <String, String>{};
    var rejectedImageCount = 0;
    var hasUnresolvedDbPaths = false;
    for (final row in imageRows) {
      final path = ModelParseUtils.tryString(row['file_path']);
      final status = ModelParseUtils.tryString(row['status']) ?? '';
      if (status == ReviewStatus.rejected.name) {
        rejectedImageCount++;
      }
      if (path != null && path.isNotEmpty) {
        final key = (resolvedRoot != null
                ? await _canonicalRelativeKeyOrNull(path, resolvedRoot)
                : null) ??
            await _resolveCanonicalPathOrNull(path);
        if (key == null) {
          hasUnresolvedDbPaths = true;
          debugPrint(
            'LibraryRepository: failed to canonicalize DB image path',
          );
          continue;
        }
        pathStatus[key] = status;
      }
    }
    return (
      pathStatus: pathStatus,
      totalImageCount: imageRows.length,
      rejectedImageCount: rejectedImageCount,
      hasUnresolvedDbPaths: hasUnresolvedDbPaths,
    );
  }

  Future<({Set<String> paths, bool hasUnresolvedDbPaths})> _queryDbImagePaths(
    Database db,
    String? resolvedRoot,
  ) async {
    final imageRows = await db.query('images', columns: ['file_path']);
    final paths = <String>{};
    var hasUnresolvedDbPaths = false;
    for (final row in imageRows) {
      final path = ModelParseUtils.tryString(row['file_path']);
      if (path == null || path.isEmpty) continue;
      final key = (resolvedRoot != null
              ? await _canonicalRelativeKeyOrNull(path, resolvedRoot)
              : null) ??
          await _resolveCanonicalPathOrNull(path);
      if (key == null) {
        hasUnresolvedDbPaths = true;
        debugPrint(
          'LibraryRepository: failed to canonicalize DB image path',
        );
        continue;
      }
      paths.add(key);
    }
    return (paths: paths, hasUnresolvedDbPaths: hasUnresolvedDbPaths);
  }

  Future<({List<File> files, List<Directory> directories})>
  _listEntitiesSafely(Directory rootDir) async {
    final files = <File>[];
    final directories = <Directory>[];
    if (!await rootDir.exists()) {
      return (files: files, directories: directories);
    }
    final pendingDirs = <Directory>[rootDir];
    while (pendingDirs.isNotEmpty) {
      final currentDir = pendingDirs.removeLast();
      try {
        await for (final entity in currentDir.list(
          recursive: false,
          followLinks: false,
        )) {
          if (entity is File) {
            files.add(entity);
          } else if (entity is Directory) {
            directories.add(entity);
            pendingDirs.add(entity);
          }
        }
      } on PathNotFoundException {
        // Concurrent deletion or rollback cleanup removed this directory mid-walk.
      } on FileSystemException {
        if (currentDir.path == rootDir.path) rethrow;
      }
    }
    return (files: files, directories: directories);
  }

  Future<LibraryStorageStats> computeStorageStats({
    Set<String> protectedSessionIds = const {},
  }) async {
    final db = await _getDb();
    final rootDir = await _getImagesRootDir();
    final resolvedRoot = await _resolveCanonicalPathOrNull(rootDir.path);
    final sessionCountRow = await db.rawQuery(
      'SELECT COUNT(*) AS cnt FROM sessions',
    );
    final sessionCount = sessionCountRow.isEmpty
        ? 0
        : (ModelParseUtils.tryFiniteInt(sessionCountRow.first['cnt']) ?? 0);

    var observedSaveSeq = _completedSaveSeq;
    var imageSnapshot = await _queryDbImagePathStatus(db, resolvedRoot);

    var totalBytes = 0;
    var rejectedBytes = 0;
    var orphanFileCount = 0;
    var orphanBytes = 0;
    var emptyDirectoryCount = 0;

    final listed = await _listEntitiesSafely(rootDir);
    if (listed.files.isNotEmpty || listed.directories.isNotEmpty) {
      for (final entity in listed.files) {
        var size = 0;
        try {
          size = await entity.length();
        } catch (_) {}
        totalBytes += size;
        final key = resolvedRoot != null
            ? await _canonicalRelativeKeyOrNull(entity.path, resolvedRoot)
            : null;
        if (key == null) {
          // Fail safe: skip orphan classification when canonicalization fails.
          continue;
        }
        var status = imageSnapshot.pathStatus[key];
        if (status == null &&
            !_inFlightSavePaths.contains(key) &&
            !_isInsideProtectedSessionDir(
              entity.path,
              rootDir,
              protectedSessionIds,
            )) {
          if (_completedSaveSeq != observedSaveSeq) {
            observedSaveSeq = _completedSaveSeq;
            imageSnapshot = await _queryDbImagePathStatus(db, resolvedRoot);
            status = imageSnapshot.pathStatus[key];
          }
        }
        if (status == null) {
          if (!imageSnapshot.hasUnresolvedDbPaths &&
              !_inFlightSavePaths.contains(key) &&
              !_isInsideProtectedSessionDir(
                entity.path,
                rootDir,
                protectedSessionIds,
              )) {
            orphanFileCount++;
            orphanBytes += size;
          }
        } else if (status == ReviewStatus.rejected.name) {
          rejectedBytes += size;
        }
      }

      for (final dir in listed.directories) {
        if (_isProtectedDirectory(dir.path, rootDir, protectedSessionIds)) {
          continue;
        }
        try {
          if (await dir.list(followLinks: false).isEmpty &&
              !_isProtectedDirectory(
                dir.path,
                rootDir,
                protectedSessionIds,
              )) {
            emptyDirectoryCount++;
          }
        } catch (_) {}
      }
    }

    return LibraryStorageStats(
      totalBytes: totalBytes,
      totalImageCount: imageSnapshot.totalImageCount,
      sessionCount: sessionCount,
      rejectedImageCount: imageSnapshot.rejectedImageCount,
      rejectedBytes: rejectedBytes,
      orphanFileCount: orphanFileCount,
      orphanBytes: orphanBytes,
      emptyDirectoryCount: emptyDirectoryCount,
    );
  }

  Future<({
    int deletedImages,
    int deletedSessions,
    int freedBytes,
    List<String> deletedSessionIds,
    Set<String> deletedImageIds,
  })> purgeRejectedImages({
    Set<String> protectedSessionIds = const {},
  }) async {
    final db = await _getDb();
    final rootDir = await _getImagesRootDir();
    final resolvedRoot = await _resolveCanonicalPathOrNull(rootDir.path);

    final txnResult = await db.transaction((txn) async {
      final rejectedRows = await txn.query(
        'images',
        columns: ['id', 'session_id', 'file_path'],
        where: 'status = ?',
        whereArgs: [ReviewStatus.rejected.name],
      );
      if (rejectedRows.isEmpty) {
        return (
          deletedImages: 0,
          deletedSessionIds: const <String>[],
          deletedImageIds: const <String>{},
          candidateFilePaths: const <String>[],
          affectedSessionIds: const <String>{},
        );
      }

      final idsToDelete = <String>[];
      final affectedSessionIds = <String>{};
      final candidateFilePaths = <String>[];
      for (final row in rejectedRows) {
        final id = ModelParseUtils.tryString(row['id']);
        if (id != null && id.isNotEmpty) {
          idsToDelete.add(id);
        }
        final sessionId = ModelParseUtils.tryString(row['session_id']);
        if (sessionId != null && sessionId.isNotEmpty) {
          affectedSessionIds.add(sessionId);
        }
        final filePath = ModelParseUtils.tryString(row['file_path']);
        if (filePath != null && filePath.isNotEmpty) {
          candidateFilePaths.add(filePath);
        }
      }

      var removedCount = 0;
      const chunkSize = 500;
      for (var start = 0; start < idsToDelete.length; start += chunkSize) {
        final end = (start + chunkSize).clamp(0, idsToDelete.length);
        final chunk = idsToDelete.sublist(start, end);
        final placeholders = List.filled(chunk.length, '?').join(', ');
        removedCount += await txn.delete(
          'images',
          where: 'id IN ($placeholders)',
          whereArgs: chunk,
        );
      }

      final deletedSessionIds = <String>[];
      final effectiveProtected = _effectiveProtectedSessionIds(
        protectedSessionIds,
      );
      final candidateSessionIds = affectedSessionIds
          .where((id) => !_isProtectedSessionMatch(id, effectiveProtected))
          .toList();
      for (var start = 0; start < candidateSessionIds.length; start += chunkSize) {
        final end = (start + chunkSize).clamp(0, candidateSessionIds.length);
        final chunk = candidateSessionIds.sublist(start, end);
        final placeholders = List.filled(chunk.length, '?').join(', ');
        final emptyRows = await txn.rawQuery(
          'SELECT s.id FROM sessions s '
          'WHERE s.id IN ($placeholders) '
          'AND NOT EXISTS (SELECT 1 FROM images i WHERE i.session_id = s.id)',
          chunk,
        );
        if (emptyRows.isEmpty) continue;
        final emptyIds = <String>[
          for (final row in emptyRows)
            if (ModelParseUtils.tryString(row['id']) case final id?
                when id.isNotEmpty)
              id,
        ];
        if (emptyIds.isEmpty) continue;
        final delPlaceholders = List.filled(emptyIds.length, '?').join(', ');
        await txn.delete(
          'sessions',
          where: 'id IN ($delPlaceholders)',
          whereArgs: emptyIds,
        );
        deletedSessionIds.addAll(emptyIds);
      }

      return (
        deletedImages: removedCount,
        deletedSessionIds: deletedSessionIds,
        deletedImageIds: idsToDelete.toSet(),
        candidateFilePaths: candidateFilePaths,
        affectedSessionIds: affectedSessionIds,
      );
    });

    if (txnResult.deletedImages == 0 && txnResult.candidateFilePaths.isEmpty) {
      return (
        deletedImages: 0,
        deletedSessions: 0,
        freedBytes: 0,
        deletedSessionIds: const <String>[],
        deletedImageIds: const <String>{},
      );
    }

    var freedBytes = 0;
    var failedDeleteCount = 0;
    if (resolvedRoot != null) {
      final remainingPathsResult = await _queryDbImagePaths(db, resolvedRoot);
      if (!remainingPathsResult.hasUnresolvedDbPaths) {
        for (final filePath in txnResult.candidateFilePaths) {
          final entityType = await FileSystemEntity.type(
            filePath,
            followLinks: false,
          );
          if (entityType != FileSystemEntityType.file) continue;
          final resolvedCandidate = await _resolveCanonicalPathOrNull(filePath);
          if (resolvedCandidate == null ||
              !p.isWithin(resolvedRoot, resolvedCandidate)) {
            continue;
          }
          final key = await _canonicalRelativeKeyOrNull(filePath, resolvedRoot);
          if (key == null ||
              remainingPathsResult.paths.contains(key) ||
              _inFlightSavePaths.contains(key)) {
            continue;
          }
          final file = File(filePath);
          try {
            final size = await file.length();
            await _deleteFileWithRetry(file);
            freedBytes += size;
          } catch (e) {
            failedDeleteCount++;
            debugPrint(
              'LibraryRepository: failed to delete rejected image '
              '(${e.runtimeType})',
            );
          }
        }
      } else {
        debugPrint(
          'LibraryRepository: skipped rejected file unlink due to '
          'unresolved DB paths',
        );
      }
    }

    for (final sessionId in txnResult.affectedSessionIds) {
      if (_isProtectedSessionMatch(
        sessionId,
        _effectiveProtectedSessionIds(protectedSessionIds),
      )) {
        continue;
      }
      try {
        final dir = await _resolveVerifiedSessionDir(rootDir, sessionId);
        final dirType = await FileSystemEntity.type(
          dir.path,
          followLinks: false,
        );
        if (dirType != FileSystemEntityType.directory) continue;
        if (!await dir.list(followLinks: false).isEmpty) continue;
        // Re-check protection after async directory listing to avoid racing
        // with concurrent saveImageBytes into the same session directory.
        if (_isProtectedSessionMatch(
          sessionId,
          _effectiveProtectedSessionIds(protectedSessionIds),
        )) {
          continue;
        }
        await dir.delete();
      } catch (e) {
        debugPrint(
          'LibraryRepository: failed to remove empty session dir '
          '(${e.runtimeType})',
        );
      }
    }

    if (failedDeleteCount > 0) {
      debugPrint(
        'LibraryRepository: purgeRejectedImages failed to delete '
        '$failedDeleteCount file(s)',
      );
    }

    return (
      deletedImages: txnResult.deletedImages,
      deletedSessions: txnResult.deletedSessionIds.length,
      freedBytes: freedBytes,
      deletedSessionIds: txnResult.deletedSessionIds,
      deletedImageIds: txnResult.deletedImageIds,
    );
  }

  Future<({int deletedFiles, int deletedDirectories, int freedBytes})>
  cleanupOrphanFiles({
    Set<String> protectedSessionIds = const {},
  }) async {
    final db = await _getDb();
    final rootDir = await _getImagesRootDir();
    if (!await rootDir.exists()) {
      return (deletedFiles: 0, deletedDirectories: 0, freedBytes: 0);
    }
    final resolvedRoot = await _resolveCanonicalPathOrNull(rootDir.path);
    if (resolvedRoot == null) {
      debugPrint(
        'LibraryRepository: skipped cleanupOrphanFiles due to unresolved root',
      );
      return (deletedFiles: 0, deletedDirectories: 0, freedBytes: 0);
    }

    var observedSaveSeq = _completedSaveSeq;
    var validPathsResult = await _queryDbImagePaths(db, resolvedRoot);
    if (validPathsResult.hasUnresolvedDbPaths) {
      debugPrint(
        'LibraryRepository: skipped cleanupOrphanFiles due to '
        'unresolved DB paths',
      );
      return (deletedFiles: 0, deletedDirectories: 0, freedBytes: 0);
    }

    var deletedFiles = 0;
    var failedFileDeletes = 0;
    var freedBytes = 0;
    final listed = await _listEntitiesSafely(rootDir);
    final directories = listed.directories.toList();

    for (final entity in listed.files) {
      final entityType = await FileSystemEntity.type(
        entity.path,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.file) continue;
      final key = await _canonicalRelativeKeyOrNull(entity.path, resolvedRoot);
      if (key == null) {
        // Fail safe: never delete when canonicalization fails.
        continue;
      }
      if (_inFlightSavePaths.contains(key) ||
          _isInsideProtectedSessionDir(
            entity.path,
            rootDir,
            protectedSessionIds,
          )) {
        continue;
      }
      if (!validPathsResult.paths.contains(key)) {
        if (_completedSaveSeq != observedSaveSeq) {
          observedSaveSeq = _completedSaveSeq;
          validPathsResult = await _queryDbImagePaths(db, resolvedRoot);
          if (validPathsResult.hasUnresolvedDbPaths) {
            debugPrint(
              'LibraryRepository: aborted cleanupOrphanFiles due to '
              'unresolved DB paths',
            );
            break;
          }
        }
        if (_inFlightSavePaths.contains(key) ||
            _isInsideProtectedSessionDir(
              entity.path,
              rootDir,
              protectedSessionIds,
            ) ||
            validPathsResult.paths.contains(key)) {
          continue;
        }
        try {
          final size = await entity.length();
          await _deleteFileWithRetry(entity);
          deletedFiles++;
          freedBytes += size;
        } catch (e) {
          failedFileDeletes++;
          debugPrint(
            'LibraryRepository: failed to delete orphan file '
            '(${e.runtimeType})',
          );
        }
      }
    }

    // Sort deepest directories first so nested empty folders are cleaned bottom-up.
    directories.sort((a, b) => b.path.length.compareTo(a.path.length));
    var deletedDirectories = 0;
    for (final dir in directories) {
      if (_isProtectedDirectory(dir.path, rootDir, protectedSessionIds)) {
        continue;
      }
      try {
        final dirType = await FileSystemEntity.type(
          dir.path,
          followLinks: false,
        );
        if (dirType == FileSystemEntityType.directory &&
            await dir.list(followLinks: false).isEmpty &&
            !_isProtectedDirectory(dir.path, rootDir, protectedSessionIds)) {
          await dir.delete();
          deletedDirectories++;
        }
      } catch (e) {
        debugPrint(
          'LibraryRepository: failed to delete empty directory '
          '(${e.runtimeType})',
        );
      }
    }

    if (failedFileDeletes > 0) {
      debugPrint(
        'LibraryRepository: cleanupOrphanFiles failed to delete '
        '$failedFileDeletes file(s)',
      );
    }

    return (
      deletedFiles: deletedFiles,
      deletedDirectories: deletedDirectories,
      freedBytes: freedBytes,
    );
  }

  Future<_PreparedExportPlan> _prepareBatchExportPlan({
    required List<GenerationSession> sessions,
    required bool pickedOnly,
    required bool includeMetadataJson,
  }) async {
    final allEntries = <_ExportFileEntry>[];
    final sessionSummaries = <Map<String, dynamic>>[];
    final usedFileNamesLower = <String>{};

    for (final session in sessions) {
      final singlePlan = await _prepareSessionExportPlan(
        session: session,
        pickedOnly: pickedOnly,
        includeMetadataJson: false,
      );
      if (singlePlan.entries.isEmpty) continue;

      final exportedFileNames = <String>[];
      final exportedImages = <Map<String, dynamic>>[];
      for (final entry in singlePlan.entries) {
        var outName = entry.outName;
        if (usedFileNamesLower.contains(outName.toLowerCase())) {
          final ext = p.extension(outName);
          final stem = p.basenameWithoutExtension(outName);
          var suffix = 2;
          while (usedFileNamesLower.contains(
            '${stem}_$suffix$ext'.toLowerCase(),
          )) {
            suffix++;
          }
          outName = '${stem}_$suffix$ext';
        }
        usedFileNamesLower.add(outName.toLowerCase());
        exportedFileNames.add(outName);
        exportedImages.add({
          ...entry.exportJson,
          'exportedFileName': outName,
        });
        allEntries.add(
          _ExportFileEntry(
            sourceFile: entry.sourceFile,
            outName: outName,
            mimeType: entry.mimeType,
            exportJson: entry.exportJson,
          ),
        );
      }

      sessionSummaries.add({
        'sessionId': session.id,
        'prompt': session.prompt,
        'sourceMode': session.sourceMode.name,
        'modelId': session.modelId,
        'aspectRatio': session.aspectRatio,
        'createdAt': session.createdAt.toUtc().toIso8601String(),
        'exportedCount': exportedFileNames.length,
        'exportedFiles': exportedFileNames,
        'images': exportedImages,
      });
    }

    Uint8List? metadataBytes;
    final nowUtc = DateTime.now().toUtc();
    final nowMillis = nowUtc.millisecondsSinceEpoch;
    final shortId = _uuid.v4().substring(0, 8);
    final metadataFileName =
        'aistudio_batch_${nowMillis}_${shortId}_metadata.json';
    if (includeMetadataJson && allEntries.isNotEmpty) {
      final payload = {
        'exportedAt': nowUtc.toIso8601String(),
        'pickedOnly': pickedOnly,
        'sessionCount': sessionSummaries.length,
        'totalExportedImages': allEntries.length,
        'sessions': sessionSummaries,
      };
      metadataBytes = Uint8List.fromList(
        utf8.encode(const JsonEncoder.withIndent('  ').convert(payload)),
      );
    }

    return _PreparedExportPlan(
      entries: allEntries,
      metadataJsonBytes: metadataBytes,
      metadataFileName: metadataFileName,
    );
  }

  Future<int> exportMultipleSessionsImages({
    required List<GenerationSession> sessions,
    required String targetDirectoryPath,
    required bool pickedOnly,
    bool includeMetadataJson = true,
  }) async {
    if (sessions.isEmpty) return 0;
    if (sessions.length == 1) {
      return exportSessionImages(
        session: sessions.first,
        targetDirectoryPath: targetDirectoryPath,
        pickedOnly: pickedOnly,
        includeMetadataJson: includeMetadataJson,
      );
    }
    final plan = await _prepareBatchExportPlan(
      sessions: sessions,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
    );
    return _writePlanToDirectory(plan, targetDirectoryPath);
  }

  Future<int> exportMultipleSessionsImagesToSaf({
    required List<GenerationSession> sessions,
    required Uri treeUri,
    required bool pickedOnly,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) async {
    if (sessions.isEmpty) return 0;
    if (sessions.length == 1) {
      return exportSessionImagesToSaf(
        session: sessions.first,
        treeUri: treeUri,
        pickedOnly: pickedOnly,
        includeMetadataJson: includeMetadataJson,
        safWriter: safWriter,
      );
    }
    final plan = await _prepareBatchExportPlan(
      sessions: sessions,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
    );
    return _writePlanToSaf(plan, treeUri, safWriter: safWriter);
  }

  static Future<String?> _writeSafFileViaPlatformChannel({
    required Uri treeUri,
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
  }) {
    return _safExportChannel.invokeMethod<String>('writeDocumentToTree', {
      'treeUri': treeUri.toString(),
      'fileName': fileName,
      'mimeType': mimeType,
      'bytes': bytes,
    }).timeout(const Duration(seconds: 30));
  }

  static Future<String?> _writeSafSourceFileViaPlatformChannel({
    required Uri treeUri,
    required String fileName,
    required String mimeType,
    required String sourceFilePath,
  }) {
    return _safExportChannel.invokeMethod<String>('writeFileToTree', {
      'treeUri': treeUri.toString(),
      'fileName': fileName,
      'mimeType': mimeType,
      'sourceFilePath': sourceFilePath,
    }).timeout(const Duration(seconds: 60));
  }

  static Future<void> _deleteSafDocumentViaPlatformChannel(
    String documentUri,
  ) async {
    await _safExportChannel.invokeMethod<bool>('deleteDocument', {
      'documentUri': documentUri,
    }).timeout(const Duration(seconds: 15));
  }

  static const int defaultMaxPromptHistory = 50;

  Future<List<PromptTemplate>> listPromptTemplates({
    String? category,
    String? query,
  }) async {
    final db = await _getDb();
    final where = <String>[];
    final args = <Object?>[];
    final trimmedCategory = category?.trim() ?? '';
    if (trimmedCategory.isNotEmpty) {
      where.add('category = ?');
      args.add(trimmedCategory);
    }
    final trimmedQuery = query?.trim() ?? '';
    if (trimmedQuery.isNotEmpty) {
      final escaped = _escapeSqlLike(trimmedQuery);
      where.add(
        "(title LIKE ? ESCAPE '\\' OR content LIKE ? ESCAPE '\\' "
        "OR category LIKE ? ESCAPE '\\')",
      );
      final pattern = '%$escaped%';
      args.addAll([pattern, pattern, pattern]);
    }
    final rows = await db.query(
      'prompt_templates',
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'updated_at DESC',
    );
    return rows.map(PromptTemplate.fromMap).toList(growable: false);
  }

  Future<PromptTemplate> savePromptTemplate({
    String? id,
    required String title,
    required String content,
    String category = '',
    DateTime? updatedAt,
  }) async {
    final normalizedTitle = title.trim();
    if (normalizedTitle.isEmpty) {
      throw ArgumentError.value(title, 'title', 'Template title cannot be empty');
    }
    final normalizedContent = content.trim();
    if (normalizedContent.isEmpty) {
      throw ArgumentError.value(
        content,
        'content',
        'Template content cannot be empty',
      );
    }
    final template = PromptTemplate(
      id: (id == null || id.trim().isEmpty) ? _uuid.v4() : id.trim(),
      title: normalizedTitle,
      content: normalizedContent,
      category: category.trim(),
      updatedAt: updatedAt ?? DateTime.now(),
    );
    final db = await _getDb();
    await db.insert(
      'prompt_templates',
      template.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return template;
  }

  Future<void> deletePromptTemplate(String id) async {
    final db = await _getDb();
    await db.delete('prompt_templates', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> recordPromptHistory(
    String prompt, {
    int maxEntries = defaultMaxPromptHistory,
    DateTime? usedAt,
  }) async {
    final normalized = prompt.trim();
    if (normalized.isEmpty || maxEntries <= 0) return;
    final db = await _getDb();
    final nowMs = (usedAt ?? DateTime.now()).millisecondsSinceEpoch;
    final newId = _uuid.v4();
    await db.transaction<void>((Transaction txn) async {
      await txn.delete(
        'prompt_history',
        where: 'prompt = ?',
        whereArgs: [normalized],
      );
      await txn.insert('prompt_history', {
        'id': newId,
        'prompt': normalized,
        'used_at': nowMs,
      });
      await txn.rawDelete(
        '''
        DELETE FROM prompt_history
        WHERE id IS NOT NULL AND id NOT IN (
          SELECT id FROM prompt_history
          WHERE id IS NOT NULL
          ORDER BY used_at DESC, rowid DESC
          LIMIT ?
        )
        ''',
        [maxEntries],
      );
    });
  }

  Future<List<PromptHistoryEntry>> listPromptHistory({
    int limit = defaultMaxPromptHistory,
  }) async {
    if (limit <= 0) return const [];
    final db = await _getDb();
    final rows = await db.query(
      'prompt_history',
      orderBy: 'used_at DESC, rowid DESC',
      limit: limit,
    );
    return rows.map(PromptHistoryEntry.fromMap).toList(growable: false);
  }

  Future<void> deletePromptHistoryEntry(String id) async {
    final db = await _getDb();
    await db.delete('prompt_history', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> clearPromptHistory() async {
    final db = await _getDb();
    await db.delete('prompt_history');
  }

  Future<void> recordApiCostLog({
    required String modelId,
    required String resolution,
    required int imageCount,
    required double estimatedUsd,
    DateTime? createdAt,
  }) async {
    if (imageCount <= 0) return;
    final trimmedModelId = modelId.trim();
    if (trimmedModelId.isEmpty) {
      debugPrint('LibraryRepository: skipped API cost log with empty modelId');
      return;
    }
    final db = await _getDb();
    final double safeUsd;
    if (!estimatedUsd.isFinite || estimatedUsd < 0) {
      debugPrint(
        'LibraryRepository: normalized invalid estimatedUsd to 0.0',
      );
      safeUsd = 0.0;
    } else {
      safeUsd = estimatedUsd;
    }
    final entry = ApiCostLogEntry(
      id: _uuid.v4(),
      modelId: trimmedModelId,
      resolution: resolution.trim().isEmpty ? '1K' : resolution.trim(),
      imageCount: imageCount,
      estimatedUsd: safeUsd,
      createdAt: createdAt ?? DateTime.now(),
    );
    await db.insert('api_cost_logs', entry.toMap());
  }

  Future<ApiCostSummary> getApiCostSummary({DateTime? now}) async {
    final db = await _getDb();
    final ref = now ?? DateTime.now();
    final todayStart = ref.isUtc
        ? DateTime.utc(ref.year, ref.month, ref.day)
        : DateTime(ref.year, ref.month, ref.day);
    final tomorrowStart = ref.isUtc
        ? DateTime.utc(ref.year, ref.month, ref.day + 1)
        : DateTime(ref.year, ref.month, ref.day + 1);
    final monthStart = ref.isUtc
        ? DateTime.utc(ref.year, ref.month, 1)
        : DateTime(ref.year, ref.month, 1);
    final nextMonthStart = ref.isUtc
        ? DateTime.utc(ref.year, ref.month + 1, 1)
        : DateTime(ref.year, ref.month + 1, 1);
    final todayStartMs = todayStart.millisecondsSinceEpoch;
    final tomorrowStartMs = tomorrowStart.millisecondsSinceEpoch;
    final monthStartMs = monthStart.millisecondsSinceEpoch;
    final nextMonthStartMs = nextMonthStart.millisecondsSinceEpoch;

    const validUsdExpr =
        "CASE WHEN typeof(estimated_usd) IN ('integer', 'real') "
        'AND estimated_usd >= 0.0 AND estimated_usd < 1e308 '
        'THEN estimated_usd ELSE 0.0 END';
    const validImgExpr =
        "CASE WHEN typeof(image_count) = 'integer' AND image_count > 0 "
        'THEN image_count '
        "WHEN typeof(image_count) = 'real' AND image_count > 0 "
        'AND image_count < 1e15 THEN CAST(image_count AS INTEGER) '
        'ELSE 0 END';

    final rows = await db.rawQuery(
      'SELECT '
      'COALESCE(SUM(CASE WHEN created_at >= ? AND created_at < ? THEN ($validUsdExpr) ELSE 0.0 END), 0.0) AS today_usd, '
      'COALESCE(SUM(CASE WHEN created_at >= ? AND created_at < ? THEN ($validImgExpr) ELSE 0 END), 0) AS today_imgs, '
      'COALESCE(SUM(CASE WHEN created_at >= ? AND created_at < ? THEN ($validUsdExpr) ELSE 0.0 END), 0.0) AS month_usd, '
      'COALESCE(SUM(CASE WHEN created_at >= ? AND created_at < ? THEN ($validImgExpr) ELSE 0 END), 0) AS month_imgs, '
      'COALESCE(SUM($validUsdExpr), 0.0) AS total_usd, '
      'COALESCE(SUM($validImgExpr), 0) AS total_imgs '
      'FROM api_cost_logs',
      [
        todayStartMs,
        tomorrowStartMs,
        todayStartMs,
        tomorrowStartMs,
        monthStartMs,
        nextMonthStartMs,
        monthStartMs,
        nextMonthStartMs,
      ],
    );
    if (rows.isEmpty) return ApiCostSummary.empty;
    final row = rows.first;
    double safeUsd(Object? raw) {
      final value = ModelParseUtils.tryFiniteDouble(raw);
      return (value != null && value >= 0) ? value : 0.0;
    }

    int safeCount(Object? raw) {
      final value = ModelParseUtils.tryFiniteInt(raw);
      return (value != null && value >= 0) ? value : 0;
    }

    return ApiCostSummary(
      todayUsd: safeUsd(row['today_usd']),
      todayImages: safeCount(row['today_imgs']),
      monthUsd: safeUsd(row['month_usd']),
      monthImages: safeCount(row['month_imgs']),
      totalUsd: safeUsd(row['total_usd']),
      totalImages: safeCount(row['total_imgs']),
    );
  }

  Future<void> clearApiCostLogs() async {
    final db = await _getDb();
    await db.delete('api_cost_logs');
  }

  Future<void> close() {
    final existing = _closingFuture;
    if (existing != null) return existing;
    final future = _closeInternal().catchError((Object e, StackTrace st) {
      _closingFuture = null;
      Error.throwWithStackTrace(e, st);
    });
    _closingFuture = future;
    return future;
  }

  Future<void> _closeInternal() async {
    _isClosed = true;
    _openEpoch++;
    final inFlight = _openingDb;
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }
    final db = _db;
    if (db != null && db.isOpen) {
      await db.close();
    }
    if (identical(_db, db) && (db == null || !db.isOpen)) {
      _db = null;
    }
  }
}
