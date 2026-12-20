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
    void Function(Set<String> deletedImageIds)? onRejectedImagesPurged,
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
  static const int maxLoadedWindowSize = 240;
  static const int _maxDeletedSessionIds = 500;
  static const int _maxSearchQueryLength = 500;
  static const int _maxReviewNoteLength = 4000;
  static const int _maxRefreshMutationRetries = 5;
  static const int _maxLoadMoreEmptySkips = 10;

  static String _truncateUtf16(String value, int maxLength) {
    if (value.length <= maxLength) return value;
    final cut = value.substring(0, maxLength);
    final last = cut.codeUnitAt(cut.length - 1);
    if (last >= 0xD800 && last <= 0xDBFF) {
      return cut.substring(0, cut.length - 1);
    }
    return cut;
  }

  static bool _isSameSessionSnapshot(
    GenerationSession? a,
    GenerationSession? b,
  ) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    if (a.id != b.id ||
        a.prompt != b.prompt ||
        a.sourceMode != b.sourceMode ||
        a.modelId != b.modelId ||
        a.aspectRatio != b.aspectRatio ||
        a.createdAt != b.createdAt ||
        !listEquals(a.referenceImagePaths, b.referenceImagePaths) ||
        a.images.length != b.images.length) {
      return false;
    }
    for (var i = 0; i < a.images.length; i++) {
      final ia = a.images[i];
      final ib = b.images[i];
      if (ia.id != ib.id ||
          ia.sessionId != ib.sessionId ||
          ia.paneIndex != ib.paneIndex ||
          ia.filePath != ib.filePath ||
          ia.mimeType != ib.mimeType ||
          ia.status != ib.status ||
          ia.isFavorite != ib.isFavorite ||
          ia.note != ib.note ||
          ia.sourceMode != ib.sourceMode ||
          ia.modelId != ib.modelId ||
          ia.createdAt != ib.createdAt ||
          ia.durationMs != ib.durationMs ||
          ia.captionText != ib.captionText) {
        return false;
      }
    }
    return true;
  }

  final LibraryRepository _repository;
  final ImageReviewAppliedCallback? _onReviewApplied;
  final void Function(String sessionId)? _onSessionDeleted;
  final void Function(Set<String> deletedImageIds)? _onRejectedImagesPurged;
  final CoalescedNotifyRunner? _runCoalesced;
  final int _pageSize;

  int get pageSize => _pageSize;
  int _loadedWindowSize;
  int _nextRawOffset = 0;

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
  final Set<String> _excludedDeletingDuringRefresh = {};
  final Map<String, Future<void>> _inFlightDeletes = {};

  int _libraryRefreshSeq = 0;
  int _libraryMutationSeq = 0;
  int _libraryFilterSeq = 0;
  int _latestCompletedMutationSeq = -1;
  int _latestCompletedFilterSeq = -1;
  bool _lastRefreshSucceeded = false;

  Object? _lastRefreshError;
  Object? get lastRefreshError => _lastRefreshError;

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

  String _committedSearchQuery = '';
  WorkspaceMode? _committedModeFilter;
  ReviewStatus? _committedStatusFilter;
  bool _committedFavoritesOnly = false;
  int _committedLoadedWindowSize = defaultPageSize;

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
    _sessions = const [];
    _latestSession = null;
    _hasMoreSessions = false;
    _isLoadingMore = false;
    _nextRawOffset = 0;
    _lastRefreshError = null;
    _sessionsById.clear();
    _deletedSessionIds.clear();
    _deletingSessionIds.clear();
    _excludedDeletingDuringRefresh.clear();
    _inFlightDeletes.clear();
    super.dispose();
  }

  void _markSessionDeleted(String sessionId) {
    _deletedSessionIds.add(sessionId);
    while (_deletedSessionIds.length > _maxDeletedSessionIds) {
      _deletedSessionIds.remove(_deletedSessionIds.first);
    }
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
    if (_isDisposed || isSessionDeleted(sessionId)) return null;
    final cached = _sessionsById[sessionId];
    if (cached != null) return cached;
    final latest = _latestSession;
    if (latest != null && latest.id == sessionId) return latest;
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
        final previous = _sessionsById[sessionId];
        if (session != null) {
          _replaceSessionInMemoryLists(session);
        } else {
          _sessionsById.remove(sessionId);
          final prevLength = _sessions.length;
          _sessions = List<GenerationSession>.unmodifiable(
            _sessions.where((s) => s.id != sessionId),
          );
          final removedCount = prevLength - _sessions.length;
          if (removedCount > 0) {
            _nextRawOffset = max(0, _nextRawOffset - removedCount);
          }
          if (_latestSession?.id == sessionId) {
            _latestSession = null;
          }
        }
        if (!_isSameSessionSnapshot(previous, session)) {
          _safeNotifyListeners();
        }
        return session;
      }
    }
    if (_isDisposed || isSessionDeleted(sessionId)) return null;
    final fallback = findSessionById(sessionId) ?? lastFetched;
    if (fallback != null && !isSessionDeleted(sessionId)) {
      final previous = _sessionsById[sessionId];
      cacheSession(fallback);
      if (!_isSameSessionSnapshot(previous, fallback)) {
        _safeNotifyListeners();
      }
      return fallback;
    }
    return null;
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
      _sessions = List<GenerationSession>.unmodifiable(nextList);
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

  bool _shouldPromoteToLatest(GenerationSession candidate) {
    final current = _latestSession;
    if (current == null || isSessionDeleted(current.id)) return true;
    if (current.id == candidate.id) return true;
    final timeCmp = candidate.createdAt.compareTo(current.createdAt);
    if (timeCmp != 0) return timeCmp > 0;
    // Matches DB stability direction when timestamps collide.
    return candidate.id.compareTo(current.id) >= 0;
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
      if (updatedSession != null &&
          updatedSession.images.isNotEmpty &&
          _shouldPromoteToLatest(updatedSession)) {
        _latestSession = updatedSession;
      }
    }
    if (notify) {
      _safeNotifyListeners();
    }
  }

  bool _isRefreshUpToDate(int requestedMutationSeq, int requestedFilterSeq) {
    return _lastRefreshSucceeded &&
        _latestCompletedMutationSeq >= requestedMutationSeq &&
        _latestCompletedFilterSeq >= requestedFilterSeq &&
        _latestCompletedMutationSeq == _libraryMutationSeq &&
        _latestCompletedFilterSeq == _libraryFilterSeq;
  }

  Future<void> refreshLibrary() async {
    if (_isDisposed) return;
    final requestedMutationSeq = _libraryMutationSeq;
    final requestedFilterSeq = _libraryFilterSeq;
    _refreshQueued = true;
    var waitedOnInFlight = false;
    var mutationRetries = 0;
    Object? lastWaitedError;
    StackTrace? lastWaitedStack;
    while (!_isDisposed) {
      final inFlight = _inFlightRefresh;
      if (inFlight != null) {
        waitedOnInFlight = true;
        try {
          await inFlight;
          lastWaitedError = null;
          lastWaitedStack = null;
        } catch (e, st) {
          lastWaitedError = e;
          lastWaitedStack = st;
        }
        if (identical(_inFlightRefresh, inFlight)) {
          _inFlightRefresh = null;
        }
        if (_isRefreshUpToDate(requestedMutationSeq, requestedFilterSeq)) {
          _refreshQueued = false;
          return;
        }
        continue;
      }
      if (!_refreshQueued) {
        if (waitedOnInFlight &&
            !_lastRefreshSucceeded &&
            !_isRefreshUpToDate(requestedMutationSeq, requestedFilterSeq)) {
          if (lastWaitedError != null) {
            Error.throwWithStackTrace(lastWaitedError, lastWaitedStack!);
          }
          final storedError = _lastRefreshError;
          if (storedError != null) {
            throw storedError;
          }
        }
        return;
      }
      if (waitedOnInFlight &&
          _isRefreshUpToDate(requestedMutationSeq, requestedFilterSeq)) {
        _refreshQueued = false;
        return;
      }
      _refreshQueued = false;
      lastWaitedError = null;
      lastWaitedStack = null;
      final beforeMutationSeq = _libraryMutationSeq;
      final beforeFilterSeq = _libraryFilterSeq;

      final forceCommitOnMutation =
          mutationRetries >= _maxRefreshMutationRetries - 1;
      final future = _runSingleRefresh(
        forceCommitOnMutation: forceCommitOnMutation,
      );
      _inFlightRefresh = future;
      try {
        await future;
      } finally {
        if (identical(_inFlightRefresh, future)) {
          _inFlightRefresh = null;
        }
      }
      if (_refreshQueued &&
          _libraryMutationSeq != beforeMutationSeq &&
          _libraryFilterSeq == beforeFilterSeq) {
        mutationRetries++;
        if (mutationRetries >= _maxRefreshMutationRetries) {
          mutationRetries = 0;
          if (!_isRefreshUpToDate(requestedMutationSeq, requestedFilterSeq)) {
            return;
          }
        }
      } else {
        mutationRetries = 0;
      }
    }
  }

  Future<void> _runSingleRefresh({bool forceCommitOnMutation = false}) async {
    final seq = ++_libraryRefreshSeq;
    final mutationSeq = _libraryMutationSeq;
    final filterSeq = _libraryFilterSeq;
    final maxWindow = max(maxLoadedWindowSize, _pageSize);
    final windowSize = min(max(_loadedWindowSize, _pageSize), maxWindow);
    final activeQuery = _searchQuery;
    final activeMode = _modeFilter;
    final activeStatus = _statusFilter;
    final activeFavorites = _favoritesOnly;
    try {
      final sessionsFuture = _repository.listSessions(
        searchQuery: activeQuery,
        modeFilter: activeMode,
        statusFilter: activeStatus,
        favoritesOnly: activeFavorites,
        onlyWithImages: true,
        limit: windowSize + 1,
        offset: 0,
      );
      final latestFuture = _repository.getLatestSession(onlyWithImages: true);
      // Avoid unhandled async error if sessionsFuture fails before latestFuture is awaited.
      latestFuture.ignore();
      final rawSessions = await sessionsFuture;
      final latest = await latestFuture;
      if (seq != _libraryRefreshSeq || _isDisposed) return;
      final hasFilterChanged = filterSeq != _libraryFilterSeq;
      final hasMutationChanged = mutationSeq != _libraryMutationSeq;
      if (hasFilterChanged || (hasMutationChanged && !forceCommitOnMutation)) {
        _lastRefreshSucceeded = false;
        _refreshQueued = true;
        return;
      }

      final hasMore = rawSessions.length > windowSize;
      final rawPage = hasMore ? rawSessions.sublist(0, windowSize) : rawSessions;
      final visibleSessions = <GenerationSession>[];
      for (final s in rawPage) {
        if (_deletingSessionIds.contains(s.id)) {
          _excludedDeletingDuringRefresh.add(s.id);
          continue;
        }
        if (_deletedSessionIds.contains(s.id)) {
          continue;
        }
        visibleSessions.add(s);
      }

      GenerationSession? resolvedLatest;
      if (latest != null) {
        if (_deletingSessionIds.contains(latest.id)) {
          _excludedDeletingDuringRefresh.add(latest.id);
        } else if (!_deletedSessionIds.contains(latest.id)) {
          resolvedLatest = latest;
        }
      }
      final hasActiveFilters =
          activeQuery.isNotEmpty ||
          activeMode != null ||
          activeStatus != null ||
          activeFavorites;
      if (resolvedLatest == null &&
          latest != null &&
          !hasActiveFilters &&
          visibleSessions.isNotEmpty) {
        resolvedLatest = visibleSessions.first;
      }

      _sessions = List<GenerationSession>.unmodifiable(visibleSessions);
      _hasMoreSessions = hasMore;
      _nextRawOffset = rawPage.length;
      _latestSession = resolvedLatest;
      for (final s in visibleSessions) {
        _sessionsById.remove(s.id);
        _sessionsById[s.id] = s;
      }
      if (resolvedLatest != null) {
        _sessionsById.remove(resolvedLatest.id);
        _sessionsById[resolvedLatest.id] = resolvedLatest;
      }
      _pruneSessionCache();

      _committedSearchQuery = activeQuery;
      _committedModeFilter = activeMode;
      _committedStatusFilter = activeStatus;
      _committedFavoritesOnly = activeFavorites;
      _committedLoadedWindowSize = windowSize;

      _lastRefreshError = null;
      _latestCompletedMutationSeq = mutationSeq;
      _latestCompletedFilterSeq = filterSeq;
      _lastRefreshSucceeded = !hasMutationChanged;
      if (hasMutationChanged) {
        _refreshQueued = true;
      }
      _safeNotifyListeners();
    } catch (e) {
      if (seq == _libraryRefreshSeq && !_isDisposed) {
        _lastRefreshError = e;
        _lastRefreshSucceeded = false;
      }
      rethrow;
    }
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
    var currentOffset = _nextRawOffset;
    _isLoadingMore = true;
    _safeNotifyListeners();
    try {
      final existingIds = _sessions.map((s) => s.id).toSet();
      final nextList = List<GenerationSession>.of(_sessions);
      var hasMore = _hasMoreSessions;
      for (var skipAttempt = 0; skipAttempt < _maxLoadMoreEmptySkips; skipAttempt++) {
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
        hasMore = fetched.length > _pageSize;
        final page = hasMore ? fetched.sublist(0, _pageSize) : fetched;
        if (page.isEmpty) {
          hasMore = false;
          break;
        }
        currentOffset += page.length;
        var addedCount = 0;
        for (final s in page) {
          if (!isSessionDeleted(s.id) && existingIds.add(s.id)) {
            nextList.add(s);
            _sessionsById.remove(s.id);
            _sessionsById[s.id] = s;
            addedCount++;
          }
        }
        if (addedCount > 0 || !hasMore) {
          break;
        }
      }
      _sessions = List<GenerationSession>.unmodifiable(nextList);
      _hasMoreSessions = hasMore;
      _nextRawOffset = currentOffset;
      final maxWindow = max(maxLoadedWindowSize, _pageSize);
      _loadedWindowSize = min(max(_loadedWindowSize, _sessions.length), maxWindow);
      _pruneSessionCache();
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
    if (_isDisposed) return;
    final appliedFilterSeq = ++_libraryFilterSeq;
    _loadedWindowSize = _pageSize;
    if (searchQuery != null) {
      _searchQuery = _truncateUtf16(searchQuery, _maxSearchQueryLength);
    }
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
    try {
      await refreshLibrary();
    } catch (_) {
      if (!_isDisposed && appliedFilterSeq == _libraryFilterSeq) {
        _searchQuery = _committedSearchQuery;
        _modeFilter = _committedModeFilter;
        _statusFilter = _committedStatusFilter;
        _favoritesOnly = _committedFavoritesOnly;
        _loadedWindowSize = _committedLoadedWindowSize;
        _safeNotifyListeners();
      }
      rethrow;
    }
  }

  Future<void> updateImageReview({
    required String imageId,
    ReviewStatus? status,
    bool? isFavorite,
    String? note,
  }) async {
    if (_isDisposed) return;
    if (status == null && isFavorite == null && note == null) return;
    final boundedNote = note == null
        ? null
        : _truncateUtf16(note, _maxReviewNoteLength);
    await _repository.updateImageReview(
      imageId: imageId,
      status: status,
      isFavorite: isFavorite,
      note: boundedNote,
    );
    _libraryMutationSeq++;
    if (_isDisposed) return;

    _executeCoalesced(() {
      _onReviewApplied?.call(
        imageId,
        status: status,
        isFavorite: isFavorite,
        note: boundedNote,
      );

      final candidateSessions = <String, GenerationSession>{
        for (final s in _sessions) s.id: s,
        if (_latestSession != null) _latestSession!.id: _latestSession!,
        ..._sessionsById,
      };
      for (final session in candidateSessions.values) {
        if (isSessionDeleted(session.id)) continue;
        final idx = session.images.indexWhere((img) => img.id == imageId);
        if (idx >= 0) {
          final updatedImages = List<GeneratedImageRecord>.of(session.images);
          updatedImages[idx] = updatedImages[idx].copyWith(
            status: status,
            isFavorite: isFavorite,
            note: boundedNote,
          );
          _replaceSessionInMemoryLists(session.copyWith(images: updatedImages));
        }
      }

      _safeNotifyListeners();
    });
    try {
      await refreshLibrary();
    } catch (e) {
      debugPrint('refreshLibrary failed after review update: ${e.runtimeType}');
    }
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
      final wasHiddenByRefresh = _excludedDeletingDuringRefresh.remove(sessionId);
      if (!_isDisposed && confirmedDeletedInDb) {
        _executeCoalesced(() {
          _deletingSessionIds.remove(sessionId);
          _markSessionDeleted(sessionId);
          _sessionsById.remove(sessionId);
          final prevLength = _sessions.length;
          _sessions = List<GenerationSession>.unmodifiable(
            _sessions.where((s) => s.id != sessionId),
          );
          final removedCount = prevLength - _sessions.length;
          if (removedCount > 0) {
            _nextRawOffset = max(0, _nextRawOffset - removedCount);
          }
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
        if (!_isDisposed && wasHiddenByRefresh) {
          try {
            await refreshLibrary();
          } catch (_) {}
        }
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
    final ({
      int deletedImages,
      int deletedSessions,
      List<String> deletedSessionIds,
      Set<String> deletedImageIds,
      int freedBytes,
    }) res;
    try {
      res = await _repository.purgeRejectedImages(
        protectedSessionIds: protectedSessionIds,
      );
    } finally {
      _libraryMutationSeq++;
    }
    if (!_isDisposed && (res.deletedImages > 0 || res.deletedSessions > 0)) {
      _executeCoalesced(() {
        final deletedIds = res.deletedSessionIds.toSet();
        final deletedImageIds = res.deletedImageIds;
        final removedFromListIds = Set<String>.of(deletedIds);
        for (final id in deletedIds) {
          _markSessionDeleted(id);
          _sessionsById.remove(id);
          if (_latestSession?.id == id) {
            _latestSession = null;
          }
          _onSessionDeleted?.call(id);
        }
        // Remove only the exact image IDs deleted by the repository transaction.
        final candidateSessions = <String, GenerationSession>{
          ..._sessionsById,
          if (_latestSession != null) _latestSession!.id: _latestSession!,
          for (final s in _sessions) s.id: s,
        };
        for (final session in candidateSessions.values) {
          if (deletedIds.contains(session.id)) continue;
          if (session.images.any((img) => deletedImageIds.contains(img.id))) {
            final kept = session.images
                .where((img) => !deletedImageIds.contains(img.id))
                .toList();
            if (kept.isEmpty) {
              removedFromListIds.add(session.id);
              // Session row still exists in DB (e.g., protected active session):
              // keep it in _sessionsById with empty images so future saves still promote.
              final emptySession = session.copyWith(images: const []);
              _sessionsById[session.id] = emptySession;
              if (_latestSession?.id == session.id) {
                _latestSession = null;
              }
            } else {
              _replaceSessionInMemoryLists(session.copyWith(images: kept));
            }
          }
        }
        final prevLength = _sessions.length;
        _sessions = List<GenerationSession>.unmodifiable(
          _sessions
              .where((s) => !removedFromListIds.contains(s.id))
              .where((s) => s.images.isNotEmpty),
        );
        final removedCount = prevLength - _sessions.length;
        if (removedCount > 0) {
          _nextRawOffset = max(0, _nextRawOffset - removedCount);
        }
        _onRejectedImagesPurged?.call(deletedImageIds);
        _safeNotifyListeners();
      });
      try {
        await refreshLibrary();
      } catch (e) {
        debugPrint(
          'refreshLibrary failed after purgeRejectedImages: ${e.runtimeType}',
        );
      }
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
