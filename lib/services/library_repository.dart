import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../models/app_settings.dart';
import '../models/generation_models.dart';

class LibraryRepository {
  LibraryRepository({
    this.databasePathOverride,
    this.storageDirOverride,
  });

  final String? databasePathOverride;
  final Directory? storageDirOverride;
  final _uuid = const Uuid();
  Database? _db;
  Future<Database>? _openingDb;
  int _openEpoch = 0;

  static bool _ffiInitialized = false;

  static void ensureInitialized() {
    if (!_ffiInitialized &&
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      _ffiInitialized = true;
    }
  }

  Future<Database> _getDb() async {
    final epoch = _openEpoch;
    final current = _db;
    if (current != null && current.isOpen) return current;
    final inFlight = _openingDb;
    if (inFlight != null) {
      final db = await inFlight;
      if (epoch != _openEpoch || !db.isOpen) {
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
    if (epoch != _openEpoch) {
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

    return openDatabase(
      dbPath,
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
      },
      onOpen: (db) async {
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_images_session_status_fav '
          'ON images(session_id, status, is_favorite)',
        );
      },
    );
  }

  Directory _resolveSessionDir(Directory rootDir, String sessionId) {
    final trimmed = sessionId.trim();
    if (trimmed.isEmpty ||
        trimmed.contains('/') ||
        trimmed.contains('\\') ||
        trimmed == '.' ||
        trimmed == '..') {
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
    final db = await _getDb();
    final rootDir = await _getImagesRootDir();
    final sessionDir = _resolveSessionDir(rootDir, sessionId);
    await sessionDir.create(recursive: true);

    final id = _uuid.v4();
    final ext = _extensionForMime(mimeType);
    final filePath = p.join(sessionDir.path, 'pane_${paneIndex + 1}_$id$ext');
    final file = File(filePath);
    await file.writeAsBytes(bytes, flush: true);

    final record = GeneratedImageRecord(
      id: id,
      sessionId: sessionId,
      paneIndex: paneIndex,
      filePath: filePath,
      mimeType: mimeType,
      status: ReviewStatus.unreviewed,
      isFavorite: false,
      note: '',
      sourceMode: sourceMode,
      modelId: modelId,
      createdAt: DateTime.now(),
      durationMs: durationMs,
      captionText: captionText,
    );

    try {
      await db.insert('images', record.toDbMap());
    } catch (_) {
      try {
        if (await file.exists()) {
          await file.delete();
        }
        if (await sessionDir.exists() && await sessionDir.list().isEmpty) {
          await sessionDir.delete();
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
  }) async {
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
      orderBy: 'created_at DESC',
    );

    if (sessionRows.isEmpty) return [];

    final sessionIds = sessionRows.map((row) => row['id'] as String).toList();
    final imagesBySession = await _loadImagesForSessionIds(db, sessionIds);

    final sessions = <GenerationSession>[];
    for (final row in sessionRows) {
      final sessionId = row['id'] as String;
      final imgs = imagesBySession[sessionId] ?? const [];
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
    final rows = await db.query(
      'sessions',
      where: onlyWithImages
          ? 'EXISTS (SELECT 1 FROM images WHERE images.session_id = sessions.id)'
          : null,
      orderBy: 'created_at DESC',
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
        orderBy: 'pane_index ASC, created_at ASC',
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
    if (await sessionDir.exists()) {
      await sessionDir.delete(recursive: true);
    }
  }

  Future<int> exportSessionImages({
    required GenerationSession session,
    required String targetDirectoryPath,
    required bool pickedOnly,
    bool includeMetadataJson = true,
  }) async {
    final targetDir = Directory(targetDirectoryPath);
    await targetDir.create(recursive: true);

    final targets = pickedOnly
        ? session.images.where((e) => e.status == ReviewStatus.picked).toList()
        : session.images;

    final exportedItems = <Map<String, dynamic>>[];
    for (var i = 0; i < targets.length; i++) {
      final img = targets[i];
      final sourceFile = File(img.filePath);
      if (!await sourceFile.exists()) continue;
      var ext = p.extension(img.filePath);
      if (ext.isEmpty) {
        ext = _extensionForMime(img.mimeType);
      }
      final timestamp = session.createdAt.millisecondsSinceEpoch;
      final outName =
          'aistudio_${timestamp}_pane${img.paneIndex + 1}_${i + 1}$ext';
      await sourceFile.copy(p.join(targetDir.path, outName));
      exportedItems.add({
        ...img.toExportJson(),
        'exportedFileName': outName,
      });
    }
    final exportedCount = exportedItems.length;

    if (includeMetadataJson && exportedCount > 0) {
      final metaFile = File(
        p.join(
          targetDir.path,
          'aistudio_${session.createdAt.millisecondsSinceEpoch}_metadata.json',
        ),
      );
      final payload = {
        'sessionId': session.id,
        'prompt': session.prompt,
        'sourceMode': session.sourceMode.name,
        'modelId': session.modelId,
        'aspectRatio': session.aspectRatio,
        'createdAt': session.createdAt.toIso8601String(),
        'exportedCount': exportedCount,
        'images': exportedItems,
      };
      await metaFile.writeAsString(
        const JsonEncoder.withIndent('  ').convert(payload),
      );
    }

    return exportedCount;
  }

  Future<void> close() async {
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

  static String _extensionForMime(String mimeType) {
    return switch (mimeType.toLowerCase()) {
      'image/jpeg' || 'image/jpg' => '.jpg',
      'image/webp' => '.webp',
      'image/gif' => '.gif',
      _ => '.png',
    };
  }
}
