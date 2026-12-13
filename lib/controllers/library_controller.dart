import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../models/app_settings.dart';
import '../models/generation_models.dart';
import '../services/library_repository.dart';

typedef ImageReviewAppliedCallback = void Function(
  String imageId, {
  ReviewStatus? status,
  bool? isFavorite,
  String? note,
});

typedef CoalescedNotifyRunner = void Function(void Function() action);

class LibraryController extends ChangeNotifier {
  LibraryController({
    required LibraryRepository repository,
    ImageReviewAppliedCallback? onReviewApplied,
    void Function(String sessionId)? onSessionDeleted,
    VoidCallback? onRejectedImagesPurged,
    CoalescedNotifyRunner? runCoalesced,
    int pageSize = defaultPageSize,
  }) : this._(
         repository,
         onReviewApplied,
         onSessionDeleted,
         onRejectedImagesPurged,
         runCoalesced,
         pageSize < 1 ? defaultPageSize : pageSize,
       );

  LibraryController._(
    this._repository,
    this._onReviewApplied,
    this._onSessionDeleted,
    this._onRejectedImagesPurged,
    this._runCoalesced,
    this._pageSize,
  ) : _loadedWindowSize = _pageSize;

  static const int defaultPageSize = 40;
  static const int maxCachedSessions = 120;
  static const int _maxDeletedSessionIds = 500;

  final LibraryRepository _repository;
  final ImageReviewAppliedCallback? _onReviewApplied;
  final void Function(String sessionId)? _onSessionDeleted;
  final VoidCallback? _onRejectedImagesPurged;
  final CoalescedNotifyRunner? _runCoalesced;
  final int _pageSize;

  int get pageSize => _pageSize;
  int _loadedWindowSize;

  bool _hasMoreSessions = false;
  bool get hasMoreSessions => _hasMoreSessions;

  bool _isLoadingMore = false;
  bool get isLoadingMore => _isLoadingMore;

  List<GenerationSession> _sessions = const [];
  List<GenerationSession> get sessions => _sessions;

  GenerationSession? _latestSession;
  GenerationSession? get latestSession => _latestSession;

  final Map<String, GenerationSession> _sessionsById = {};
  final Set<String> _deletedSessionIds = {};
  final Set<String> _deletingSessionIds = {};
  final Map<String, Future<void>> _inFlightDeletes = {};

  int _libraryRefreshSeq = 0;
  int _libraryMutationSeq = 0;
  int _libraryFilterSeq = 0;

  Future<void>? _inFlightRefresh;
  bool get isRefreshingLibrary => _inFlightRefresh != null;
  bool _refreshQueued = false;

  String _searchQuery = '';
  String get searchQuery => _searchQuery;

  WorkspaceMode? _modeFilter;
  WorkspaceMode? get modeFilter => _modeFilter;

  ReviewStatus? _statusFilter;
  ReviewStatus? get statusFilter => _statusFilter;

  bool _favoritesOnly = false;
  bool get favoritesOnly => _favoritesOnly;

  bool _isDisposed = false;

  void _safeNotifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  void _executeCoalesced(void Function() action) {
    final runner = _runCoalesced;
    if (runner != null) {
      runner(action);
    } else {
      action();
    }
  }

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _sessionsById.clear();
    _deletedSessionIds.clear();
    _deletingSessionIds.clear();
    _inFlightDeletes.clear();
    super.dispose();
  }

  bool isSessionDeleted(String sessionId) =>
      _deletedSessionIds.contains(sessionId) ||
      _deletingSessionIds.contains(sessionId);

  void cacheSession(GenerationSession session) {
    if (_isDisposed || isSessionDeleted(session.id)) return;
    _sessionsById.remove(session.id);
    _sessionsById[session.id] = session;
    _pruneSessionCache();
  }

  void _pruneSessionCache() {
    if (_sessionsById.length <= maxCachedSessions) return;
    final protectedIds = <String>{
      for (final s in _sessions) s.id,
      if (_latestSession != null) _latestSession!.id,
    };
    final keys = _sessionsById.keys.toList();
    for (final key in keys) {
      if (_sessionsById.length <= maxCachedSessions) break;
      if (!protectedIds.contains(key)) {
        _sessionsById.remove(key);
      }
    }
  }

  GenerationSession? findSessionById(String sessionId) {
    final cached = _sessionsById[sessionId];
    if (cached != null) return cached;
    for (final s in _sessions) {
      if (s.id == sessionId) return s;
    }
    return null;
  }

  Future<GenerationSession?> loadSessionById(String sessionId) async {
    if (_isDisposed || isSessionDeleted(sessionId)) return null;
    GenerationSession? lastFetched;
    for (var attempt = 0; attempt < 8; attempt++) {
      final mutationSeq = _libraryMutationSeq;
      final session = await _repository.getSessionById(sessionId);
      if (_isDisposed || isSessionDeleted(sessionId)) return null;
      lastFetched = session;
      if (mutationSeq == _libraryMutationSeq) {
        if (session != null) {
          cacheSession(session);
        } else {
          _sessionsById.remove(sessionId);
        }
        _safeNotifyListeners();
        return session;
      }
    }
    final fallback = findSessionById(sessionId) ?? lastFetched;
    if (fallback != null && !isSessionDeleted(sessionId)) {
      cacheSession(fallback);
      _safeNotifyListeners();
    }
    return fallback;
  }

  Future<GenerationSession> createSession({
    required String prompt,
    required List<String> referenceImagePaths,
    required WorkspaceMode sourceMode,
    required String modelId,
    required String aspectRatio,
  }) async {
    final session = await _repository.createSession(
      prompt: prompt,
      referenceImagePaths: referenceImagePaths,
      sourceMode: sourceMode,
      modelId: modelId,
      aspectRatio: aspectRatio,
    );
    if (!_isDisposed) {
      cacheSession(session);
    }
    return session;
  }

  Future<GeneratedImageRecord> persistImageBytes({
    required String sessionId,
    required int paneIndex,
    required Uint8List bytes,
    required String mimeType,
    required WorkspaceMode sourceMode,
    required String modelId,
    int? durationMs,
    String? captionText,
  }) async {
    final record = await _repository.saveImageBytes(
      sessionId: sessionId,
      paneIndex: paneIndex,
      bytes: bytes,
      mimeType: mimeType,
      sourceMode: sourceMode,
      modelId: modelId,
      durationMs: durationMs,
      captionText: captionText,
    );
    _libraryMutationSeq++;
    return record;
  }

  void _replaceSessionInMemoryLists(GenerationSession updatedSession) {
    cacheSession(updatedSession);
    if (_latestSession?.id == updatedSession.id) {
      _latestSession = updatedSession;
    }
    final listIdx = _sessions.indexWhere((s) => s.id == updatedSession.id);
    if (listIdx >= 0) {
      final nextList = List<GenerationSession>.of(_sessions);
      nextList[listIdx] = updatedSession;
      _sessions = nextList;
    }
  }

  void _updateCachedSessionWithImage(
    String sessionId,
    GeneratedImageRecord record,
  ) {
    final existing =
        findSessionById(sessionId) ??
        (_latestSession?.id == sessionId ? _latestSession : null);
    if (existing != null && !existing.images.any((i) => i.id == record.id)) {
      final updatedImages = List<GeneratedImageRecord>.of(existing.images)
        ..add(record)
        ..sort((a, b) {
          final paneCmp = a.paneIndex.compareTo(b.paneIndex);
          return paneCmp != 0 ? paneCmp : a.createdAt.compareTo(b.createdAt);
        });
      _replaceSessionInMemoryLists(existing.copyWith(images: updatedImages));
    }
  }

  void recordSavedImage(
    String sessionId,
    GeneratedImageRecord record, {
    bool promoteToLatest = true,
    bool notify = true,
  }) {
    if (_isDisposed || isSessionDeleted(sessionId)) return;
    _updateCachedSessionWithImage(sessionId, record);
    if (promoteToLatest) {
      final updatedSession = findSessionById(sessionId);
      if (updatedSession != null && updatedSession.images.isNotEmpty) {
        _latestSession = updatedSession;
      }
    }
    if (notify) {
      _safeNotifyListeners();
    }
  }

  Future<void> refreshLibrary() async {
    if (_isDisposed) return;
    _refreshQueued = true;
    while (!_isDisposed) {
      final inFlight = _inFlightRefresh;
      if (inFlight != null) {
        try {
          await inFlight;
        } catch (_) {}
        if (identical(_inFlightRefresh, inFlight)) {
          _inFlightRefresh = null;
        }
        continue;
      }
      if (!_refreshQueued) return;
      _refreshQueued = false;

      final future = _runSingleRefresh();
      _inFlightRefresh = future;
      try {
        await future;
      } finally {
        if (identical(_inFlightRefresh, future)) {
          _inFlightRefresh = null;
        }
      }
    }
  }

  Future<void> _runSingleRefresh() async {
    final seq = ++_libraryRefreshSeq;
    final mutationSeq = _libraryMutationSeq;
    final filterSeq = _libraryFilterSeq;
    final windowSize = max(_loadedWindowSize, _pageSize);
    final results = await Future.wait<Object?>([
      _repository.listSessions(
        searchQuery: _searchQuery,
        modeFilter: _modeFilter,
        statusFilter: _statusFilter,
        favoritesOnly: _favoritesOnly,
        onlyWithImages: true,
        limit: windowSize + 1,
        offset: 0,
      ),
      _repository.getLatestSession(onlyWithImages: true),
    ]);
    if (seq != _libraryRefreshSeq || _isDisposed) return;
    if (mutationSeq != _libraryMutationSeq || filterSeq != _libraryFilterSeq) {
      _refreshQueued = true;
      return;
    }

    final rawSessions = results[0]! as List<GenerationSession>;
    final hasMore = rawSessions.length > windowSize;
    final filteredSessions = hasMore
        ? rawSessions.sublist(0, windowSize)
        : rawSessions;
    final latest = results[1] as GenerationSession?;

    _sessions = filteredSessions;
    _hasMoreSessions = hasMore;
    _latestSession = latest;
    for (final s in filteredSessions) {
      _deletedSessionIds.remove(s.id);
      cacheSession(s);
    }
    if (latest != null) {
      _deletedSessionIds.remove(latest.id);
      cacheSession(latest);
    }
    _safeNotifyListeners();
  }

  Future<void> loadMoreSessions() async {
    if (_isDisposed ||
        !_hasMoreSessions ||
        _isLoadingMore ||
        isRefreshingLibrary) {
      return;
    }
    final refreshSeq = _libraryRefreshSeq;
    final filterSeq = _libraryFilterSeq;
    final mutationSeq = _libraryMutationSeq;
    final currentOffset = _sessions.length;
    _isLoadingMore = true;
    _safeNotifyListeners();
    try {
      final fetched = await _repository.listSessions(
        searchQuery: _searchQuery,
        modeFilter: _modeFilter,
        statusFilter: _statusFilter,
        favoritesOnly: _favoritesOnly,
        onlyWithImages: true,
        limit: _pageSize + 1,
        offset: currentOffset,
      );
      if (_isDisposed) return;
      if (refreshSeq != _libraryRefreshSeq ||
          filterSeq != _libraryFilterSeq ||
          mutationSeq != _libraryMutationSeq) {
        return;
      }
      final hasMore = fetched.length > _pageSize;
      final page = hasMore ? fetched.sublist(0, _pageSize) : fetched;
      final existingIds = _sessions.map((s) => s.id).toSet();
      final nextList = List<GenerationSession>.of(_sessions);
      for (final s in page) {
        if (!isSessionDeleted(s.id) && existingIds.add(s.id)) {
          nextList.add(s);
          cacheSession(s);
        }
      }
      _sessions = nextList;
      _hasMoreSessions = hasMore;
      _loadedWindowSize = max(_loadedWindowSize, _sessions.length);
    } finally {
      if (!_isDisposed) {
        _isLoadingMore = false;
        _safeNotifyListeners();
      }
    }
  }

  Future<List<GenerationSession>> listAllFilteredSessions() {
    return _repository.listSessions(
      searchQuery: _searchQuery,
      modeFilter: _modeFilter,
      statusFilter: _statusFilter,
      favoritesOnly: _favoritesOnly,
      onlyWithImages: true,
    );
  }

  Future<void> setLibraryFilters({
    String? searchQuery,
    WorkspaceMode? modeFilter,
    bool clearModeFilter = false,
    ReviewStatus? statusFilter,
    bool clearStatusFilter = false,
    bool? favoritesOnly,
  }) async {
    _libraryFilterSeq++;
    _loadedWindowSize = _pageSize;
    if (searchQuery != null) _searchQuery = searchQuery;
    if (clearModeFilter) {
      _modeFilter = null;
    } else if (modeFilter != null) {
      _modeFilter = modeFilter;
    }
    if (clearStatusFilter) {
      _statusFilter = null;
    } else if (statusFilter != null) {
      _statusFilter = statusFilter;
    }
    if (favoritesOnly != null) _favoritesOnly = favoritesOnly;
    _safeNotifyListeners();
    await refreshLibrary();
  }

  Future<void> updateImageReview({
    required String imageId,
    ReviewStatus? status,
    bool? isFavorite,
    String? note,
  }) async {
    if (_isDisposed) return;
    await _repository.updateImageReview(
      imageId: imageId,
      status: status,
      isFavorite: isFavorite,
      note: note,
    );
    _libraryMutationSeq++;
    if (_isDisposed) return;

    _executeCoalesced(() {
      _onReviewApplied?.call(
        imageId,
        status: status,
        isFavorite: isFavorite,
        note: note,
      );

      final candidateSessions = <String, GenerationSession>{
        for (final s in _sessions) s.id: s,
        if (_latestSession != null) _latestSession!.id: _latestSession!,
        ..._sessionsById,
      };
      for (final session in candidateSessions.values) {
        final idx = session.images.indexWhere((img) => img.id == imageId);
        if (idx >= 0) {
          final updatedImages = List<GeneratedImageRecord>.of(session.images);
          updatedImages[idx] = updatedImages[idx].copyWith(
            status: status,
            isFavorite: isFavorite,
            note: note,
          );
          _replaceSessionInMemoryLists(session.copyWith(images: updatedImages));
        }
      }

      _safeNotifyListeners();
    });
    await refreshLibrary();
  }

  Future<void> deleteSession(String sessionId) {
    if (_isDisposed) return Future<void>.value();
    final existing = _inFlightDeletes[sessionId];
    if (existing != null) return existing;
    late final Future<void> tracked;
    tracked = _deleteSessionInternal(sessionId).whenComplete(() {
      if (identical(_inFlightDeletes[sessionId], tracked)) {
        _inFlightDeletes.remove(sessionId);
      }
    });
    _inFlightDeletes[sessionId] = tracked;
    return tracked;
  }

  Future<void> _deleteSessionInternal(String sessionId) async {
    if (_isDisposed) return;
    _deletingSessionIds.add(sessionId);
    _libraryMutationSeq++;
    var confirmedDeletedInDb = false;
    try {
      await _repository.deleteSession(sessionId);
      confirmedDeletedInDb = true;
    } catch (_) {
      // Distinguish DB deletion failure (session still exists) from post-DB
      // filesystem cleanup failure (DB row is already gone).
      try {
        confirmedDeletedInDb = (await _repository.getSessionById(sessionId)) == null;
      } catch (_) {
        confirmedDeletedInDb = false;
      }
      rethrow;
    } finally {
      _libraryMutationSeq++;
      if (!_isDisposed && confirmedDeletedInDb) {
        _executeCoalesced(() {
          _deletingSessionIds.remove(sessionId);
          _deletedSessionIds.add(sessionId);
          while (_deletedSessionIds.length > _maxDeletedSessionIds) {
            _deletedSessionIds.remove(_deletedSessionIds.first);
          }
          _sessionsById.remove(sessionId);
          _sessions = _sessions.where((s) => s.id != sessionId).toList();
          if (_latestSession?.id == sessionId) {
            _latestSession = null;
          }
          _onSessionDeleted?.call(sessionId);
          _safeNotifyListeners();
        });
        try {
          await refreshLibrary();
        } catch (_) {}
      } else {
        _deletingSessionIds.remove(sessionId);
      }
    }
  }

  Future<LibraryStorageStats> computeStorageStats({
    Set<String> protectedSessionIds = const {},
  }) {
    return _repository.computeStorageStats(
      protectedSessionIds: protectedSessionIds,
    );
  }

  Future<({int deletedImages, int deletedSessions, int freedBytes})>
  purgeRejectedImages({
    Set<String> protectedSessionIds = const {},
  }) async {
    if (_isDisposed) {
      return (deletedImages: 0, deletedSessions: 0, freedBytes: 0);
    }
    _libraryMutationSeq++;
    final res = await _repository.purgeRejectedImages(
      protectedSessionIds: protectedSessionIds,
    );
    _libraryMutationSeq++;
    if (!_isDisposed) {
      _executeCoalesced(() {
        for (final id in res.deletedSessionIds) {
          _deletedSessionIds.add(id);
          while (_deletedSessionIds.length > _maxDeletedSessionIds) {
            _deletedSessionIds.remove(_deletedSessionIds.first);
          }
          _sessionsById.remove(id);
          if (_latestSession?.id == id) {
            _latestSession = null;
          }
          _onSessionDeleted?.call(id);
        }
        // Remove purged rejected images from cached sessions immediately.
        final cachedEntries = _sessionsById.values.toList();
        for (final session in cachedEntries) {
          if (session.images.any((img) => img.status == ReviewStatus.rejected)) {
            final kept = session.images
                .where((img) => img.status != ReviewStatus.rejected)
                .toList();
            if (kept.isEmpty) {
              _sessionsById.remove(session.id);
              if (_latestSession?.id == session.id) {
                _latestSession = null;
              }
            } else {
              _replaceSessionInMemoryLists(session.copyWith(images: kept));
            }
          }
        }
        _sessions = _sessions
            .where((s) => !res.deletedSessionIds.contains(s.id))
            .map(
              (s) => s.images.any((img) => img.status == ReviewStatus.rejected)
                  ? s.copyWith(
                      images: s.images
                          .where((img) => img.status != ReviewStatus.rejected)
                          .toList(),
                    )
                  : s,
            )
            .where((s) => s.images.isNotEmpty)
            .toList();
        _onRejectedImagesPurged?.call();
        _safeNotifyListeners();
      });
      await refreshLibrary();
    }
    return (
      deletedImages: res.deletedImages,
      deletedSessions: res.deletedSessions,
      freedBytes: res.freedBytes,
    );
  }

  Future<({int deletedFiles, int deletedDirectories, int freedBytes})>
  cleanupOrphanFiles({
    Set<String> protectedSessionIds = const {},
  }) {
    return _repository.cleanupOrphanFiles(
      protectedSessionIds: protectedSessionIds,
    );
  }

  Future<int> exportSessionImages({
    required GenerationSession session,
    required String targetDirectoryPath,
    required bool pickedOnly,
    bool includeMetadataJson = true,
  }) {
    return _repository.exportSessionImages(
      session: session,
      targetDirectoryPath: targetDirectoryPath,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
    );
  }

  Future<int> exportSessionImagesToSaf({
    required GenerationSession session,
    required Uri treeUri,
    required bool pickedOnly,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) {
    return _repository.exportSessionImagesToSaf(
      session: session,
      treeUri: treeUri,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
      safWriter: safWriter,
    );
  }

  Future<int> exportImageRecords({
    required GenerationSession session,
    required List<GeneratedImageRecord> records,
    required String targetDirectoryPath,
    bool includeMetadataJson = true,
  }) {
    return _repository.exportImageRecords(
      session: session,
      records: records,
      targetDirectoryPath: targetDirectoryPath,
      includeMetadataJson: includeMetadataJson,
    );
  }

  Future<int> exportImageRecordsToSaf({
    required GenerationSession session,
    required List<GeneratedImageRecord> records,
    required Uri treeUri,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) {
    return _repository.exportImageRecordsToSaf(
      session: session,
      records: records,
      treeUri: treeUri,
      includeMetadataJson: includeMetadataJson,
      safWriter: safWriter,
    );
  }

  Future<int> exportMultipleSessionsImages({
    required List<GenerationSession> sessions,
    required String targetDirectoryPath,
    required bool pickedOnly,
    bool includeMetadataJson = true,
  }) {
    return _repository.exportMultipleSessionsImages(
      sessions: sessions,
      targetDirectoryPath: targetDirectoryPath,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
    );
  }

  Future<int> exportMultipleSessionsImagesToSaf({
    required List<GenerationSession> sessions,
    required Uri treeUri,
    required bool pickedOnly,
    bool includeMetadataJson = true,
    SafFileWriter? safWriter,
  }) {
    return _repository.exportMultipleSessionsImagesToSaf(
      sessions: sessions,
      treeUri: treeUri,
      pickedOnly: pickedOnly,
      includeMetadataJson: includeMetadataJson,
      safWriter: safWriter,
    );
  }
}
