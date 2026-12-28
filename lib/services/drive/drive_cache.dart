// drive_cache.dart — cached Drive data for the UI, bound to ONE account.
//
// Replaces the old Nextcloud DataCacheService. A DriveCache wraps a single
// account's [DriveApi]; main.dart disposes and recreates it on account switch,
// so one account's cached data never bleeds into another's view (isolation).
//
// Two-phase load like the old cache: phase 1 (root + quota + recent) unblocks
// the dashboard; phase 2 (shared/starred/trash/activity) fills the rest.

import 'dart:async';
import 'package:flutter/foundation.dart';

import '../../models/drive_file.dart';
import 'drive_api.dart';
import 'drive_offline_store.dart';

class DriveCache extends ChangeNotifier {
  final DriveApi api;
  /// Lists and file copies kept on this device (null in tests).
  final DriveOfflineStore? offline;
  Timer? _refreshTimer;

  DriveCache(this.api, {this.offline});

  /// No connection on the last attempt: lists come from this device.
  bool isOffline = false;

  /// Files with a copy on this device (badge in lists; openable offline).
  Set<String> keptFileIds = {};

  void _setOffline(bool v) {
    if (isOffline == v) return;
    isOffline = v;
    notifyListeners();
  }

  /// Call after a request: marks the app offline/online from its outcome.
  void noteResult(Object? error) {
    if (error == null) {
      _setOffline(false);
    } else if (isOfflineError(error)) {
      _setOffline(true);
    }
  }

  Future<void> refreshKeptIds() async {
    final o = offline;
    if (o == null) return;
    keptFileIds = await o.keptIds();
    notifyListeners();
  }

  // ── cached collections ──────────────────────────────────────────────────
  List<DriveFile> rootFiles = [];
  List<DriveFile> recentFiles = [];
  List<DriveFile> sharedWithMe = [];
  List<DriveFile> sharedByMe = [];
  List<DriveFile> starredFiles = [];
  List<DriveFile> trashFiles = [];
  DriveQuota? quota;
  List<DriveActivity> activityFeed = [];
  final List<Map<String, dynamic>> _localActivity = [];

  String quotaWarningLevel = 'ok'; // ok | warning | critical
  bool isFirstLoad = true;
  bool isRefreshing = false;
  bool _phase2Done = false;
  bool get isFullyLoaded => _phase2Done;

  // Per-parent folder cache, keyed by parentId ("root" for the drive root).
  final Map<String, List<DriveFile>> _folderCache = {};
  String _key(String? parentId) => parentId ?? 'root';

  Future<void> init() async {
    await _restoreSaved();
    await _loadAll();
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (_) => _loadAll());
  }

  bool _fullRefreshRunning = false;

  Future<void> refresh() async {
    if (_fullRefreshRunning) return;
    _fullRefreshRunning = true;
    isRefreshing = true;
    notifyListeners();
    await _loadAll();
    isRefreshing = false;
    _fullRefreshRunning = false;
    notifyListeners();
  }

  /// Shows the lists saved on this device right away (and when offline).
  Future<void> _restoreSaved() async {
    final o = offline;
    if (o == null) return;
    try {
      final r = await Future.wait([
        o.loadList('root'),
        o.loadList('recent'),
        o.loadList('shared_with_me'),
        o.loadList('shared_by_me'),
        o.loadList('starred'),
      ]);
      if (r[0] != null) {
        rootFiles = r[0]!;
        _folderCache['root'] = rootFiles;
      }
      recentFiles = r[1] ?? recentFiles;
      sharedWithMe = r[2] ?? sharedWithMe;
      sharedByMe = r[3] ?? sharedByMe;
      starredFiles = r[4] ?? starredFiles;
      final q = await o.loadValue('quota');
      if (q != null) {
        quota = DriveQuota(
          usedBytes: (q['used'] as num?)?.toInt() ?? 0,
          limitBytes: (q['limit'] as num?)?.toInt() ?? -1,
          buckets: const [],
          topLargest: const [],
        );
        _updateQuotaWarning();
      }
      keptFileIds = await o.keptIds();
      if (r[0] != null) isFirstLoad = false;
      notifyListeners();
    } catch (e) {
      debugPrint('DriveCache._restoreSaved: $e');
    }
  }

  Future<void> _loadAll() async {
    try {
      final phase1 = await Future.wait([
        api.listFiles(parentId: null),
        api.quota(),
        api.listRecent(),
      ]);
      rootFiles = phase1[0] as List<DriveFile>;
      quota = phase1[1] as DriveQuota;
      recentFiles = phase1[2] as List<DriveFile>;
      _folderCache['root'] = rootFiles;
      _updateQuotaWarning();
      isOffline = false;
      unawaited(offline?.saveList('root', rootFiles));
      unawaited(offline?.saveList('recent', recentFiles));
      unawaited(offline?.saveValue('quota', {'used': quota!.usedBytes, 'limit': quota!.limitBytes}));

      isFirstLoad = false;
      _phase2Done = false;
      notifyListeners(); // dashboard can render

      final phase2 = await Future.wait([
        api.listSharedWithMe(),
        api.listSharedByMe(),
        api.listStarred(),
        api.listTrash(),
        api.myActivity(),
      ]);
      sharedWithMe = phase2[0] as List<DriveFile>;
      sharedByMe = phase2[1] as List<DriveFile>;
      starredFiles = phase2[2] as List<DriveFile>;
      trashFiles = phase2[3] as List<DriveFile>;
      activityFeed = phase2[4] as List<DriveActivity>;
      unawaited(offline?.saveList('shared_with_me', sharedWithMe));
      unawaited(offline?.saveList('shared_by_me', sharedByMe));
      unawaited(offline?.saveList('starred', starredFiles));

      _phase2Done = true;
      notifyListeners();
    } catch (e) {
      debugPrint('DriveCache._loadAll error: $e');
      final wasOffline = isOffline;
      if (isOfflineError(e)) isOffline = true;
      if (isFirstLoad || wasOffline != isOffline) {
        isFirstLoad = false;
        notifyListeners();
      }
    }
  }

  void _updateQuotaWarning() {
    final q = quota;
    if (q == null || q.isUnlimited || q.limitBytes <= 0) {
      quotaWarningLevel = 'ok';
      return;
    }
    final ratio = q.usedBytes / q.limitBytes;
    quotaWarningLevel = ratio >= 0.9 ? 'critical' : ratio >= 0.8 ? 'warning' : 'ok';
  }

  // ── folder browsing ───────────────────────────────────────────────────────

  /// Return a folder's children, from cache if present (and refresh in the
  /// background), else fetch. [parentId] null → root.
  Future<List<DriveFile>> getFolder(String? parentId) async {
    final k = _key(parentId);
    if (_folderCache.containsKey(k)) {
      _refreshFolder(parentId); // background
      return _folderCache[k]!;
    }
    try {
      final files = await api.listFiles(parentId: parentId);
      _storeFolder(k, files);
      _setOffline(false);
      return files;
    } catch (e) {
      // No connection: the folder as it was last seen on this device.
      if (isOfflineError(e)) {
        _setOffline(true);
        final saved = await offline?.loadList(_listKey(k));
        if (saved != null) {
          _folderCache[k] = saved;
          return saved;
        }
      }
      rethrow;
    }
  }

  static String _listKey(String k) => k == 'root' ? 'root' : 'folder_$k';

  void _storeFolder(String k, List<DriveFile> files) {
    _folderCache[k] = files;
    if (k == 'root') rootFiles = files;
    unawaited(offline?.saveList(_listKey(k), files));
  }

  Future<void> _refreshFolder(String? parentId) async {
    try {
      final files = await api.listFiles(parentId: parentId);
      _storeFolder(_key(parentId), files);
      isOffline = false;
      notifyListeners();
    } catch (e) {
      noteResult(e);
    }
  }

  Future<void> refreshFolder(String? parentId) async {
    try {
      final files = await api.listFiles(parentId: parentId);
      _storeFolder(_key(parentId), files);
      isOffline = false;
    } catch (e) {
      debugPrint('refreshFolder error: $e');
      if (isOfflineError(e)) isOffline = true;
    }
    notifyListeners();
  }

  void clearFolderCache(String? parentId) => _folderCache.remove(_key(parentId));

  /// The cached children of a folder, or null if it hasn't been loaded. Read
  /// only — does not fetch or schedule a refresh (unlike [getFolder]). Lets an
  /// open screen mirror the list the background poll/refresh keeps fresh.
  List<DriveFile>? cachedFolder(String? parentId) => _folderCache[_key(parentId)];

  /// Drops every cached folder listing so the next time any folder is opened it
  /// is fetched fresh. Used after an operation whose destination folder isn't
  /// known precisely (e.g. restoring from trash), so the change shows on the
  /// next open instead of only after the ~30s change-feed poll.
  void clearAllFolders() => _folderCache.clear();

  Future<void> refreshQuota() async {
    try {
      quota = await api.quota();
      _updateQuotaWarning();
    } catch (e) {
      debugPrint('refreshQuota error: $e');
    }
    notifyListeners();
  }

  Future<void> refreshTrash() async {
    try {
      trashFiles = await api.listTrash();
    } catch (e) {
      debugPrint('refreshTrash error: $e');
    }
    notifyListeners();
  }

  Future<void> refreshShared() async {
    try {
      final r = await Future.wait([api.listSharedWithMe(), api.listSharedByMe()]);
      sharedWithMe = r[0];
      sharedByMe = r[1];
    } catch (e) {
      debugPrint('refreshShared error: $e');
    }
    notifyListeners();
  }

  Future<void> refreshStarred() async {
    try {
      starredFiles = await api.listStarred();
    } catch (e) {
      debugPrint('refreshStarred error: $e');
    }
    notifyListeners();
  }

  Future<void> refreshRecent() async {
    try {
      recentFiles = await api.listRecent();
    } catch (e) {
      debugPrint('refreshRecent error: $e');
    }
    notifyListeners();
  }

  // ── local activity (optimistic, merged with server feed) ──────────────────

  void logLocalActivity(String action, {String? resourceId}) {
    _localActivity.insert(0, {
      'action': action,
      'resource_id': resourceId,
      'occurred_at': DateTime.now().toUtc().toIso8601String(),
      'local': true,
    });
    notifyListeners();
  }

  List<DriveActivity> get mergedActivityFeed {
    final local = _localActivity.map((m) => DriveActivity(
          id: 'local-${m['occurred_at']}',
          action: m['action'] as String? ?? '',
          resourceId: m['resource_id'] as String?,
          outcome: 'success',
          occurredAt: DateTime.tryParse(m['occurred_at'] as String? ?? ''),
        ));
    final all = [...local, ...activityFeed];
    all.sort((a, b) => (b.occurredAt ?? DateTime(2000)).compareTo(a.occurredAt ?? DateTime(2000)));
    return all;
  }

  // Convenience for dashboard/sidebar storage widgets.
  int get usedBytes => quota?.usedBytes ?? 0;
  int get totalBytes => quota?.limitBytes ?? -1;

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }
}
