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
  });

  final File sourceFile;
  final String outName;
  final String mimeType;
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
    ensureInitialized();

    final String dbPath;
    if (databasePathOverride != null) {
      dbPath = databasePathOverride!;
    } else {
      final supportDir = await getApplicationSupportDirectory();
      await supportDir.create(recursive: true);
      dbPath = p.join(supportDir.path, 'ai_studio_library.db');
    }

    final factory = databaseFactoryOverride;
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

  Directory _resolveSessionDir(Directory rootDir, String sessionId) {
    final trimmed = sessionId.trim();
    if (trimmed.isEmpty ||
        trimmed != sessionId ||
        trimmed.contains('/') ||
        trimmed.contains('\\') ||
        _invalidSessionIdChars.hasMatch(trimmed) ||
        trimmed == '.' ||
        trimmed == '..' ||
        trimmed.endsWith('.') ||
        trimmed.endsWith(' ')) {
      throw ArgumentError.value(sessionId, 'sessionId', 'Invalid session id');
    }
    final rootCanonical = p.normalize(rootDir.absolute.path);
    final candidate = p.normalize(p.join(rootCanonical, trimmed));
    if (!p.isWithin(rootCanonical, candidate)) {
      throw ArgumentError.value(
        sessionId,
        'sessionId',
        'Session directory escapes storage root',
      );
    }
    return Directory(candidate);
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
    final sessionDir = _resolveSessionDir(rootDir, sessionId);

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
      canonicalPath = _canonicalPathKey(filePath);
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
          if (await sessionDir.exists() && await sessionDir.list().isEmpty) {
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

    final sessionIds = sessionRows.map((row) => row['id'] as String).toList();
    final imagesBySession = await _loadImagesForSessionIds(db, sessionIds);

    final sessions = <GenerationSession>[];
    for (final row in sessionRows) {
      final sessionId = row['id'] as String;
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
        orderBy: 'created_at DESC, rowid DESC',
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final sessionId = rows.first['id'] as String;
      final imagesBySession = await _loadImagesForSessionIds(db, [sessionId]);
      return GenerationSession.fromDbMap(
        rows.first,
        images: imagesBySession[sessionId] ?? const [],
      );
    }

    final checkedEmptyIds = <String>[];
    while (true) {
      final whereParts = <String>[
        'EXISTS (SELECT 1 FROM images WHERE images.session_id = sessions.id)',
      ];
      final whereArgs = <Object?>[];
      if (checkedEmptyIds.isNotEmpty) {
        final placeholders = List.filled(checkedEmptyIds.length, '?').join(', ');
        whereParts.add('id NOT IN ($placeholders)');
        whereArgs.addAll(checkedEmptyIds);
      }
      final rows = await db.query(
        'sessions',
        where: whereParts.join(' AND '),
        whereArgs: whereArgs.isEmpty ? null : whereArgs,
        orderBy: 'created_at DESC, rowid DESC',
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final rawSessionId = rows.first['id'];
      if (rawSessionId is! String || rawSessionId.isEmpty) return null;
      final sessionId = rawSessionId;
      final imagesBySession = await _loadImagesForSessionIds(db, [sessionId]);
      final images = imagesBySession[sessionId] ?? const [];
      if (images.isNotEmpty) {
        return GenerationSession.fromDbMap(
          rows.first,
          images: images,
        );
      }
      checkedEmptyIds.add(sessionId);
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
    final sessionDir = _resolveSessionDir(rootDir, sessionId);
    await db.delete('sessions', where: 'id = ?', whereArgs: [sessionId]);
    await _deleteDirectoryWithRetry(sessionDir);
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

    for (var i = 0; i < targets.length; i++) {
      final img = targets[i];
      final sourceFile = File(img.filePath);
      if (!await sourceFile.exists()) continue;
      final safeMime = ImageMediaUtils.sanitizeMimeType(img.mimeType);
      var ext = p.extension(img.filePath);
      if (!_safeExtPattern.hasMatch(ext)) {
        ext = ImageMediaUtils.extensionForMime(safeMime);
      }
      final outName =
          'aistudio_${timestamp}_${sessionTag}_pane${img.paneIndex + 1}_${i + 1}$ext';
      entries.add(
        _ExportFileEntry(
          sourceFile: sourceFile,
          outName: outName,
          mimeType: safeMime,
        ),
      );
      exportedItems.add({
        ...img.toExportJson(),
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
        'createdAt': session.createdAt.toIso8601String(),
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

    final createdFiles = <File>[];
    try {
      for (final entry in plan.entries) {
        final outFile = File(p.join(targetDir.path, entry.outName));
        final existed = await outFile.exists();
        if (!existed) {
          createdFiles.add(outFile);
        }
        await entry.sourceFile.copy(outFile.path);
      }

      if (plan.metadataJsonBytes != null) {
        final metaFile = File(p.join(targetDir.path, plan.metadataFileName));
        final existed = await metaFile.exists();
        if (!existed) {
          createdFiles.add(metaFile);
        }
        await metaFile.writeAsBytes(plan.metadataJsonBytes!, flush: true);
      }
    } catch (_) {
      for (final file in createdFiles) {
        try {
          if (await file.exists()) {
            await file.delete();
          }
        } catch (_) {}
      }
      rethrow;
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
        } catch (_) {}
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

  static String _canonicalPathKey(String rawPath) {
    final normalized = p.normalize(File(rawPath).absolute.path);
    return (!kIsWeb && Platform.isWindows)
        ? normalized.toLowerCase()
        : normalized;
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
  })> _queryDbImagePathStatus(Database db) async {
    final imageRows = await db.query(
      'images',
      columns: ['id', 'file_path', 'status'],
    );
    final pathStatus = <String, String>{};
    var rejectedImageCount = 0;
    for (final row in imageRows) {
      final path = row['file_path'] as String?;
      final status = (row['status'] as String?) ?? '';
      if (status == ReviewStatus.rejected.name) {
        rejectedImageCount++;
      }
      if (path != null && path.isNotEmpty) {
        pathStatus[_canonicalPathKey(path)] = status;
      }
    }
    return (
      pathStatus: pathStatus,
      totalImageCount: imageRows.length,
      rejectedImageCount: rejectedImageCount,
    );
  }

  Future<Set<String>> _queryDbImagePaths(Database db) async {
    final imageRows = await db.query('images', columns: ['file_path']);
    return <String>{
      for (final row in imageRows)
        if (row['file_path'] is String &&
            (row['file_path'] as String).isNotEmpty)
          _canonicalPathKey(row['file_path'] as String),
    };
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
    final sessionCountRow = await db.rawQuery(
      'SELECT COUNT(*) AS cnt FROM sessions',
    );
    final sessionCount =
        (sessionCountRow.first['cnt'] as num?)?.toInt() ?? 0;

    var observedSaveSeq = _completedSaveSeq;
    var imageSnapshot = await _queryDbImagePathStatus(db);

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
        final key = _canonicalPathKey(entity.path);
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
            imageSnapshot = await _queryDbImagePathStatus(db);
            status = imageSnapshot.pathStatus[key];
          }
        }
        if (status == null) {
          if (!_inFlightSavePaths.contains(key) &&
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
  })> purgeRejectedImages({
    Set<String> protectedSessionIds = const {},
  }) async {
    final db = await _getDb();
    final rootDir = await _getImagesRootDir();
    final rootCanonical = p.normalize(rootDir.absolute.path);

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
          candidateFilePaths: const <String>[],
          affectedSessionIds: const <String>{},
        );
      }

      final idsToDelete = <String>[];
      final affectedSessionIds = <String>{};
      final candidateFilePaths = <String>[];
      for (final row in rejectedRows) {
        final id = row['id'] as String?;
        if (id != null && id.isNotEmpty) {
          idsToDelete.add(id);
        }
        final sessionId = row['session_id'] as String?;
        if (sessionId != null && sessionId.isNotEmpty) {
          affectedSessionIds.add(sessionId);
        }
        final filePath = row['file_path'] as String?;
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
            if (row['id'] is String && (row['id'] as String).isNotEmpty)
              row['id'] as String,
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
      );
    }

    var freedBytes = 0;
    for (final filePath in txnResult.candidateFilePaths) {
      final candidate = p.normalize(File(filePath).absolute.path);
      if (!p.isWithin(rootCanonical, candidate)) continue;
      final file = File(candidate);
      try {
        if (await file.exists()) {
          final size = await file.length();
          await file.delete();
          freedBytes += size;
        }
      } catch (_) {}
    }

    for (final sessionId in txnResult.affectedSessionIds) {
      if (_isProtectedSessionMatch(
        sessionId,
        _effectiveProtectedSessionIds(protectedSessionIds),
      )) {
        continue;
      }
      try {
        final dir = _resolveSessionDir(rootDir, sessionId);
        if (await dir.exists() && await dir.list(followLinks: false).isEmpty) {
          await _deleteDirectoryWithRetry(dir);
        }
      } catch (_) {}
    }

    return (
      deletedImages: txnResult.deletedImages,
      deletedSessions: txnResult.deletedSessionIds.length,
      freedBytes: freedBytes,
      deletedSessionIds: txnResult.deletedSessionIds,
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

    var observedSaveSeq = _completedSaveSeq;
    var validPaths = await _queryDbImagePaths(db);

    var deletedFiles = 0;
    var freedBytes = 0;
    final listed = await _listEntitiesSafely(rootDir);
    final directories = listed.directories.toList();

    for (final entity in listed.files) {
      final key = _canonicalPathKey(entity.path);
      if (_inFlightSavePaths.contains(key) ||
          _isInsideProtectedSessionDir(
            entity.path,
            rootDir,
            protectedSessionIds,
          )) {
        continue;
      }
      if (!validPaths.contains(key)) {
        if (_completedSaveSeq != observedSaveSeq) {
          observedSaveSeq = _completedSaveSeq;
          validPaths = await _queryDbImagePaths(db);
        }
        if (_inFlightSavePaths.contains(key) ||
            _isInsideProtectedSessionDir(
              entity.path,
              rootDir,
              protectedSessionIds,
            ) ||
            validPaths.contains(key)) {
          continue;
        }
        try {
          final size = await entity.length();
          await entity.delete();
          deletedFiles++;
          freedBytes += size;
        } catch (_) {}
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
        if (await dir.exists() &&
            await dir.list(followLinks: false).isEmpty &&
            !_isProtectedDirectory(dir.path, rootDir, protectedSessionIds)) {
          await dir.delete();
          deletedDirectories++;
        }
      } catch (_) {}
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
    final usedFileNames = <String>{};

    for (final session in sessions) {
      final singlePlan = await _prepareSessionExportPlan(
        session: session,
        pickedOnly: pickedOnly,
        includeMetadataJson: false,
      );
      if (singlePlan.entries.isEmpty) continue;

      final exportedFileNames = <String>[];
      for (final entry in singlePlan.entries) {
        var outName = entry.outName;
        if (usedFileNames.contains(outName)) {
          final ext = p.extension(outName);
          final stem = p.basenameWithoutExtension(outName);
          var suffix = 2;
          while (usedFileNames.contains('${stem}_$suffix$ext')) {
            suffix++;
          }
          outName = '${stem}_$suffix$ext';
        }
        usedFileNames.add(outName);
        exportedFileNames.add(outName);
        allEntries.add(
          _ExportFileEntry(
            sourceFile: entry.sourceFile,
            outName: outName,
            mimeType: entry.mimeType,
          ),
        );
      }

      sessionSummaries.add({
        'sessionId': session.id,
        'prompt': session.prompt,
        'sourceMode': session.sourceMode.name,
        'modelId': session.modelId,
        'aspectRatio': session.aspectRatio,
        'createdAt': session.createdAt.toIso8601String(),
        'exportedCount': exportedFileNames.length,
        'exportedFiles': exportedFileNames,
      });
    }

    Uint8List? metadataBytes;
    final nowMillis = DateTime.now().millisecondsSinceEpoch;
    final metadataFileName = 'aistudio_batch_${nowMillis}_metadata.json';
    if (includeMetadataJson && allEntries.isNotEmpty) {
      final payload = {
        'exportedAt': DateTime.now().toIso8601String(),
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
    });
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
    });
  }

  static Future<void> _deleteSafDocumentViaPlatformChannel(
    String documentUri,
  ) async {
    await _safExportChannel.invokeMethod<bool>('deleteDocument', {
      'documentUri': documentUri,
    });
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
        WHERE id NOT IN (
          SELECT id FROM prompt_history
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
    final db = await _getDb();
    final safeUsd =
        (!estimatedUsd.isFinite || estimatedUsd < 0) ? 0.0 : estimatedUsd;
    final entry = ApiCostLogEntry(
      id: _uuid.v4(),
      modelId: modelId.trim(),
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

    final rows = await db.rawQuery(
      'SELECT '
      'COALESCE(SUM(CASE WHEN created_at >= ? AND created_at < ? THEN estimated_usd ELSE 0.0 END), 0.0) AS today_usd, '
      'COALESCE(SUM(CASE WHEN created_at >= ? AND created_at < ? THEN image_count ELSE 0 END), 0) AS today_imgs, '
      'COALESCE(SUM(CASE WHEN created_at >= ? AND created_at < ? THEN estimated_usd ELSE 0.0 END), 0.0) AS month_usd, '
      'COALESCE(SUM(CASE WHEN created_at >= ? AND created_at < ? THEN image_count ELSE 0 END), 0) AS month_imgs, '
      'COALESCE(SUM(estimated_usd), 0.0) AS total_usd, '
      'COALESCE(SUM(image_count), 0) AS total_imgs '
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
    return ApiCostSummary(
      todayUsd: (row['today_usd'] as num?)?.toDouble() ?? 0.0,
      todayImages: (row['today_imgs'] as num?)?.toInt() ?? 0,
      monthUsd: (row['month_usd'] as num?)?.toDouble() ?? 0.0,
      monthImages: (row['month_imgs'] as num?)?.toInt() ?? 0,
      totalUsd: (row['total_usd'] as num?)?.toDouble() ?? 0.0,
      totalImages: (row['total_imgs'] as num?)?.toInt() ?? 0,
    );
  }

  Future<void> clearApiCostLogs() async {
    final db = await _getDb();
    await db.delete('api_cost_logs');
  }

  Future<void> close() async {
    _isClosed = true;
    _openEpoch++;
    final inFlight = _openingDb;
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }
    final db = _db;
    _db = null;
    if (db != null && db.isOpen) {
      await db.close();
    }
  }
}
