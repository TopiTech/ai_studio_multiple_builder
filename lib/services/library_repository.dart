import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../models/app_settings.dart';
import '../models/generation_models.dart';

typedef SafFileWriter = Future<void> Function({
  required Uri treeUri,
  required String fileName,
  required String mimeType,
  required Uint8List bytes,
});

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
        await db.execute(
          'CREATE INDEX idx_images_session_id ON images(session_id)',
        );
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_images_session_status_fav '
          'ON images(session_id, status, is_favorite)',
        );
        await db.execute(
          'CREATE INDEX idx_sessions_created_at ON sessions(created_at DESC)',
        );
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
      },
    );
    return factory != null
        ? factory.openDatabase(dbPath, options: options)
        : openDatabase(
            dbPath,
            version: options.version,
            onCreate: options.onCreate,
            onConfigure: options.onConfigure,
            onOpen: options.onOpen,
          );
  }

  static final RegExp _invalidSessionIdChars = RegExp(r'[\x00-\x1F\x7F:]');

  Directory _resolveSessionDir(Directory rootDir, String sessionId) {
    final trimmed = sessionId.trim();
    if (trimmed.isEmpty ||
        trimmed != sessionId ||
        trimmed.contains('/') ||
        trimmed.contains('\\') ||
        _invalidSessionIdChars.hasMatch(trimmed) ||
        trimmed == '.' ||
        trimmed == '..' ||
        trimmed.endsWith('.')) {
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
    try {
      dirExistedBefore = await sessionDir.exists();
      await sessionDir.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
      await db.insert('images', record.toDbMap());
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
  }

  Future<List<GenerationSession>> listSessions({
    String searchQuery = '',
    WorkspaceMode? modeFilter,
    ReviewStatus? statusFilter,
    bool favoritesOnly = false,
    bool onlyWithImages = false,
    int? limit,
  }) async {
    if (limit != null && limit <= 0) return [];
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

    final sessionRows = await db.query(
      'sessions',
      where: whereParts.isEmpty ? null : whereParts.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: 'created_at DESC, rowid DESC',
      limit: limit,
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
    for (var attempt = 0; attempt < 5; attempt++) {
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
      final sessionId = rows.first['id'] as String;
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
    return null;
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
  static final RegExp _unsafeFileTagPattern = RegExp(r'[^A-Za-z0-9_-]');

  static String _sessionFileTag(String sessionId) {
    final cleaned = sessionId.replaceAll(_unsafeFileTagPattern, '');
    if (cleaned.isEmpty) return 'session';
    // FNV-1a over the full id avoids prefix/suffix collisions between session
    // ids while keeping export filenames short.
    var hash = 0x811c9dc5;
    for (final unit in cleaned.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  Future<_PreparedExportPlan> _prepareSessionExportPlan({
    required GenerationSession session,
    required bool pickedOnly,
    required bool includeMetadataJson,
  }) async {
    final targets = pickedOnly
        ? session.images.where((e) => e.status == ReviewStatus.picked).toList()
        : session.images;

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
    if (plan.entries.isEmpty) return 0;

    final targetDir = Directory(targetDirectoryPath);
    await targetDir.create(recursive: true);

    for (final entry in plan.entries) {
      await entry.sourceFile.copy(p.join(targetDir.path, entry.outName));
    }

    if (plan.metadataJsonBytes != null) {
      final metaFile = File(p.join(targetDir.path, plan.metadataFileName));
      await metaFile.writeAsBytes(plan.metadataJsonBytes!, flush: true);
    }

    return plan.entries.length;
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
    if (plan.entries.isEmpty) return 0;

    final writer = safWriter ?? _writeSafFileViaPlatformChannel;
    for (final entry in plan.entries) {
      final bytes = await entry.sourceFile.readAsBytes();
      await writer(
        treeUri: treeUri,
        fileName: entry.outName,
        mimeType: entry.mimeType,
        bytes: bytes,
      );
    }

    if (plan.metadataJsonBytes != null) {
      await writer(
        treeUri: treeUri,
        fileName: plan.metadataFileName,
        mimeType: 'application/json',
        bytes: plan.metadataJsonBytes!,
      );
    }

    return plan.entries.length;
  }

  static Future<void> _writeSafFileViaPlatformChannel({
    required Uri treeUri,
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
  }) async {
    await _safExportChannel.invokeMethod<void>('writeDocumentToTree', {
      'treeUri': treeUri.toString(),
      'fileName': fileName,
      'mimeType': mimeType,
      'bytes': bytes,
    });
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
