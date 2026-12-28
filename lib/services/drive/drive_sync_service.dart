// drive_sync_service.dart — two-way folder sync against the new Drive.
//
// Bound to ONE account (its DriveApi). Mirrors a local folder with a remote
// parent (root or a chosen folder). Content is UUID-addressed remotely and
// path-addressed locally; a journal keyed by relative path bridges the two.
//
// SAFETY (mirrors the old client's proven semantics, adapted to UUIDs):
//   • new on one side → copy to the other;
//   • changed on one side → copy; changed on BOTH → newest-wins;
//   • a REMOTE deletion removes the local copy;
//   • a LOCAL filesystem deletion does NOT delete the cloud copy — it
//     re-downloads. Deleting cloud files is done through the app (trash), never
//     inferred from a missing local file. This makes a sync loop unable to
//     destroy cloud data.
//
// The reconcile step is a PURE function ([reconcile]) so its decisions are
// unit-tested deterministically; the executor just performs the I/O.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:mime/mime.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/drive_file.dart';
import 'drive_api.dart';
import 'win_hidden.dart';
import 'drive_change_feed.dart';
import 'drive_client.dart';
import 'drive_sync_reconcile.dart';
import 'folder_access.dart';
import 'safe_paths.dart';

export 'drive_sync_reconcile.dart'; // re-export pure types for existing imports

// ── Wi-Fi only (phones) ─────────────────────────────────────────────────────

/// True when the phone's only connection is mobile data (no Wi-Fi/Ethernet).
/// A VPN rides on whatever is underneath, so it doesn't change the answer.
bool onMobileDataOnly(List<ConnectivityResult> r) =>
    r.contains(ConnectivityResult.mobile) &&
    !r.contains(ConnectivityResult.wifi) &&
    !r.contains(ConnectivityResult.ethernet);

/// Tells the sync whether the phone is on mobile data only (fake in tests).
class SyncNetwork {
  const SyncNetwork();
  Future<bool> mobileDataOnly() async => onMobileDataOnly(await Connectivity().checkConnectivity());
  Stream<bool> get mobileDataOnlyChanges => Connectivity().onConnectivityChanged.map(onMobileDataOnly);
}

// ── The service ─────────────────────────────────────────────────────────────

class DriveSyncService extends ChangeNotifier {
  final DriveApi api;
  final String accountId; // for the journal filename
  /// Namespaces this pairing's stored config and journal so several
  /// DriveSyncService instances can run for one account without colliding.
  /// Empty string = the original/primary pairing (keys unchanged → no
  /// migration for existing users); extra backup folders use "1", "2", …
  final String slotId;
  final SyncNetwork _network;
  /// [phone] overrides the platform check (tests).
  DriveSyncService(this.api, this.accountId,
      {this.slotId = '',
      SyncNetwork network = const SyncNetwork(),
      bool? phone,
      DriveChangeFeed Function(DriveSyncService s)? feedFactory,
      this.tickEvery = const Duration(seconds: 30),
      this.safetyScanEvery = const Duration(minutes: 15),
      Future<Directory> Function()? logDir})
      : _logDirFn = logDir ?? (() async => Directory('${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}sync-logs')),
        _network = network,
        _phone = phone ?? (Platform.isIOS || Platform.isAndroid),
        _feedFactory = feedFactory;

  // ── Wi-Fi only ──────────────────────────────────────────────────────────
  final bool _phone;
  bool _wifiOnly = false;
  bool _onMobileData = false; // last known network state
  bool _waitingForWifi = false;
  StreamSubscription<bool>? _netSub;

  /// The "Wi-Fi only" choice is offered on phones (computers aren't metered).
  bool get supportsWifiOnly => _phone;
  bool get wifiOnly => _wifiOnly;
  /// A sync is due but held back until the phone is on Wi-Fi.
  bool get waitingForWifi => _waitingForWifi;
  bool get _heldForWifi => _phone && _wifiOnly && _onMobileData;

  Future<void> setWifiOnly(bool v) async {
    _wifiOnly = v;
    await _persistConfig();
    if (v) {
      _watchNetwork();
    } else {
      await _netSub?.cancel();
      _netSub = null;
    }
    notifyListeners();
    if (_enabled) unawaited(syncNow()); // turning it off resumes a held sync
  }

  // Follow Wi-Fi ↔ mobile data: stop a running sync when Wi-Fi drops, resume
  // a held one as soon as Wi-Fi is back.
  void _watchNetwork() {
    if (!_phone || _netSub != null) return;
    _netSub = _network.mobileDataOnlyChanges.listen((mobileOnly) {
      final wasHeld = _heldForWifi;
      _onMobileData = mobileOnly;
      if (_heldForWifi && _syncing) _log2('Wi-Fi lost — pausing sync (Wi-Fi only)');
      if (wasHeld && !_heldForWifi && _enabled) unawaited(_runSync());
    });
  }

  String? _folder;
  String? _remoteParentId; // null → drive root
  // Folders (paths under the sync root) the user chose not to sync.
  Set<String> _excluded = {};
  bool _enabled = false;
  bool _syncing = false;
  String _status = 'Not syncing';
  DateTime? _lastSync;
  int _downloaded = 0, _uploaded = 0, _deleted = 0, _errors = 0;
  String _currentFile = '';
  final List<String> _log = [];
  Map<String, SyncJournalEntry> _journal = {};
  Timer? _timer;
  StreamSubscription<FileSystemEvent>? _watch;
  Timer? _debounce;
  DateTime? _firstPending; // first change waiting in the debounce
  bool _rerun = false; // a change arrived while a sync was running

  // ── live updates from the Drive (change feed) ────────────────────────────
  // Immediate mode: local changes come from the file watcher, Drive changes
  // from the change feed, both a couple of seconds after they happen. The
  // 30 s timer then only does a full check every [safetyScanEvery] (or every
  // tick while the feed is down, or after the computer slept).
  final DriveChangeFeed Function(DriveSyncService s)? _feedFactory;
  DriveChangeFeed? _feed;
  bool _feedUp = false;
  bool _feedLossLogged = false;
  DateTime? _lastTick;
  StreamSubscription<bool>? _desktopNetSub;
  final Duration tickEvery; // 30 s (shorter in tests)
  final Duration safetyScanEvery; // 15 min (shorter in tests)

  /// True while the live connection to the Drive's change feed is up.
  bool get liveUpdates => _feedUp;

  // ── configurable policy ─────────────────────────────────────────────────
  ConflictPolicy _conflict = ConflictPolicy.newestWins;
  SyncDirection _direction = SyncDirection.twoWay;
  bool _periodic = false; // false = immediate (watcher + 30s fallback); true = timer only
  int _intervalSeconds = 30;

  String? get syncFolder => _folder;
  bool get isEnabled => _enabled;
  bool get isSyncing => _syncing;
  String get status => _status;
  DateTime? get lastSync => _lastSync;
  int get downloaded => _downloaded;
  int get uploaded => _uploaded;
  int get deleted => _deleted;
  int get errors => _errors;
  String get currentFile => _currentFile;
  List<String> get log => List.unmodifiable(_log);

  String? get remoteParentId => _remoteParentId;
  Set<String> get excludedFolders => Set.unmodifiable(_excluded);

  /// Which Drive folders not to sync. Applies from the next sync; copies
  /// already on this device stay, and nothing is deleted on the Drive.
  Future<void> setExcludedFolders(Set<String> folders) async {
    _excluded = {...folders};
    await _persistConfig();
    notifyListeners();
    if (_enabled) unawaited(syncNow());
  }

  ConflictPolicy get conflictPolicy => _conflict;
  SyncDirection get syncDirection => _direction;
  bool get isPeriodic => _periodic;
  int get intervalSeconds => _intervalSeconds;

  Future<void> setConflictPolicy(ConflictPolicy p) async {
    _conflict = p;
    await _persistConfig();
    notifyListeners();
  }

  Future<void> setSyncDirection(SyncDirection d) async {
    _direction = d;
    await _persistConfig();
    notifyListeners();
  }

  Future<void> setSchedule({bool? periodic, int? intervalSeconds}) async {
    if (periodic != null) _periodic = periodic;
    if (intervalSeconds != null) _intervalSeconds = intervalSeconds.clamp(10, 3600);
    await _persistConfig();
    if (_enabled) { stop(); start(); } // apply new cadence
    notifyListeners();
  }

  void _log2(String m) {
    debugPrint('[SYNC] $m');
    _log.add(m);
    if (_log.length > 400) _log.removeAt(0);
    _fileLogQueue.add('${_stamp(DateTime.now())}  $m');
    _fileLogTimer ??= Timer(const Duration(milliseconds: 500), _flushFileLog);
    notifyListeners(); // surface log lines live in the monitor
  }

  // ── log file (for "Export log") ──────────────────────────────────────────
  // The on-screen log keeps the last 400 lines; the file keeps the history
  // (about 2 MB, plus one older 2 MB file) so an export covers days of syncs.
  final Future<Directory> Function() _logDirFn;
  final List<String> _fileLogQueue = [];
  Timer? _fileLogTimer;
  Future<void>? _fileLogWrite;
  bool _fileLogBroken = false;
  static const _logFileMax = 2 * 1024 * 1024;

  static String _stamp(DateTime t) {
    String two(int x) => x.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  Future<File> _logFile() async {
    final d = await _logDirFn();
    await d.create(recursive: true);
    return File('${d.path}${Platform.pathSeparator}${safeLocalFileName(accountId)}.log');
  }

  void _flushFileLog() {
    _fileLogTimer?.cancel();
    _fileLogTimer = null;
    if (_fileLogQueue.isEmpty || _fileLogBroken) {
      _fileLogQueue.clear();
      return;
    }
    final lines = List<String>.of(_fileLogQueue);
    _fileLogQueue.clear();
    final prev = _fileLogWrite ?? Future<void>.value();
    _fileLogWrite = prev.then((_) async {
      try {
        final f = await _logFile();
        if (await f.exists() && await f.length() > _logFileMax) {
          final old = File('${f.path}.1');
          if (await old.exists()) await old.delete();
          await f.rename(old.path);
        }
        await File(f.path).writeAsString('${lines.join('\n')}\n', mode: FileMode.append, flush: true);
      } catch (_) {
        _fileLogBroken = true; // no writable app folder (e.g. tests): screen log only
      }
    });
  }

  /// The whole sync log as text for "Export log": a short header (settings and
  /// state, no credentials), then the saved history, oldest first.
  Future<String> exportLog() async {
    _flushFileLog();
    try {
      await _fileLogWrite;
    } catch (_) {}
    var history = '';
    try {
      final f = await _logFile();
      final old = File('${f.path}.1');
      if (await old.exists()) history += await old.readAsString();
      if (await f.exists()) history += await f.readAsString();
    } catch (_) {}
    if (history.trim().isEmpty) history = '${_log.join('\n')}\n'; // file unavailable: the screen's lines
    final b = StringBuffer()
      ..writeln('Posta Drive sync log — exported ${_stamp(DateTime.now())}')
      ..writeln('Device: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}')
      ..writeln('Server: ${api.client.baseUrl}')
      ..writeln('Sync folder: ${_folder ?? '(none)'}')
      ..writeln('Sync: ${_enabled ? 'on' : 'off'} · ${_periodic ? 'every ${_intervalSeconds}s' : 'immediate'} · ${_direction.name} · ${_conflict.name}'
          '${_phone ? ' · Wi-Fi only: $_wifiOnly' : ''}')
      ..writeln('Live updates: ${_periodic ? 'not used (timed mode)' : _feedUp ? 'connected' : 'not connected${(_feed?.lastProblem ?? '').isEmpty ? '' : ' (${_feed!.lastProblem})'}'}')
      ..writeln('Not synced folders: ${_excluded.isEmpty ? '(none)' : _excluded.join(', ')}')
      ..writeln('Status: $_status · last sync: ${_lastSync == null ? 'never' : _stamp(_lastSync!)}')
      ..writeln('Last run: $_downloaded down, $_uploaded up, $_deleted removed, $_errors errors · ${_journal.length} items in journal')
      ..writeln('─' * 60)
      ..write(history);
    return b.toString();
  }

  String get _journalPath => slotId.isEmpty
      ? '$_folder${Platform.pathSeparator}.cloudspace_sync_$accountId.json'
      : '$_folder${Platform.pathSeparator}.cloudspace_sync_${accountId}_s$slotId.json';

  String _pk(String k) => slotId.isEmpty ? 'sync_${accountId}_$k' : 'sync_${accountId}_s${slotId}_$k';

  // A top-level Drive folder this pairing must ignore. Set by the sync manager
  // on the whole-Drive (root) pairing so the "Computers" backup area — which is
  // synced as its own separate folders — is never also pulled into the mirror.
  // Only applies when this pairing syncs the Drive root (_remoteParentId null).
  String? _reservedTop;

  /// The reserved top-level Drive folder, if any (for tests/diagnostics).
  String? get reservedTopFolder => _reservedTop;

  /// Ignore a top-level Drive folder (used for the backup area). null clears it.
  void setReservedTopFolder(String? name) {
    _reservedTop = (name == null || name.isEmpty) ? null : name;
  }

  bool _isReservedTop(String rel) =>
      _reservedTop != null && _remoteParentId == null && rel.split('/').first == _reservedTop;

  /// Restore persisted config and resume if it was enabled.
  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _folder = prefs.getString(_pk('folder'));
    _remoteParentId = prefs.getString(_pk('remoteParent'));
    _enabled = prefs.getBool(_pk('enabled')) ?? false;
    _conflict = ConflictPolicy.values.firstWhere((e) => e.name == prefs.getString(_pk('conflict')), orElse: () => ConflictPolicy.newestWins);
    _direction = SyncDirection.values.firstWhere((e) => e.name == prefs.getString(_pk('direction')), orElse: () => SyncDirection.twoWay);
    _periodic = prefs.getBool(_pk('periodic')) ?? false;
    _intervalSeconds = prefs.getInt(_pk('interval')) ?? 30;
    _excluded = {...?prefs.getStringList(_pk('excluded'))};
    _wifiOnly = prefs.getBool(_pk('wifiOnly')) ?? false;
    if (_wifiOnly) _watchNetwork();
    await _restoreFolderAccess();
    if (_folder != null) {
      await _reanchorMobileFolder(); // fix stale app-container paths (see below)
      await _loadJournal();
      if (_enabled) start();
    }
    notifyListeners();
  }

  // iOS reassigns the app-container UUID on reinstall/update, so a sync-folder
  // path stored under the OLD UUID (…/Containers/Data/Application/<uuid>/Documents/
  // CloudSpace) becomes invalid — the sync then fails with "Operation not
  // permitted" trying to create it. Re-anchor such an app-owned path onto the
  // CURRENT app directory. User-chosen / top-level paths are left untouched.
  Future<void> _reanchorMobileFolder() async {
    final f = _folder;
    if (f == null || !(Platform.isIOS || Platform.isAndroid)) return;
    final isAppContainer = f.contains('/Containers/Data/Application/') // iOS
        || f.contains('/Android/data/') || f.contains('/data/user/') || f.contains('/data/data/'); // Android app dirs
    if (!isAppContainer) return; // top-level / user-picked folder — don't touch
    try {
      if (await Directory(f).exists()) return; // still valid
      final i = f.indexOf('/CloudSpace');
      final tail = i >= 0 ? f.substring(i + 1) : 'CloudSpace';
      final base = Platform.isAndroid
          ? (await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory())
          : await getApplicationDocumentsDirectory();
      final rebased = '${base.path}/$tail';
      if (rebased != f) {
        _folder = rebased;
        await _persistConfig();
        _log2('re-anchored sync folder to current app directory → $rebased');
      }
    } catch (_) {/* leave the folder as-is; sync will surface the error */}
  }

  // macOS (sandboxed): reopen the user's folder through its bookmark. Without
  // one (or if it no longer resolves) the folder isn't reachable — sync stays
  // off until the user picks the folder again.
  Future<void> _restoreFolderAccess() async {
    if (_folder == null || !Platform.isMacOS) return;
    final prefs = await SharedPreferences.getInstance();
    final mark = prefs.getString(_pk('folderBookmark'));
    final r = mark == null ? null : await FolderAccess.resolve(mark);
    if (r == null) {
      _log2('no access to $_folder any more — choose the sync folder again');
      _enabled = false;
      _status = 'Choose your sync folder again';
      return;
    }
    _folder = r.path;
    if (r.bookmark != mark) await prefs.setString(_pk('folderBookmark'), r.bookmark);
  }

  Future<void> _persistConfig() async {
    final prefs = await SharedPreferences.getInstance();
    if (_folder != null) {
      await prefs.setString(_pk('folder'), _folder!);
    } else {
      await prefs.remove(_pk('folder'));
    }
    if (_remoteParentId != null) {
      await prefs.setString(_pk('remoteParent'), _remoteParentId!);
    } else {
      await prefs.remove(_pk('remoteParent'));
    }
    await prefs.setBool(_pk('enabled'), _enabled);
    await prefs.setString(_pk('conflict'), _conflict.name);
    await prefs.setString(_pk('direction'), _direction.name);
    await prefs.setBool(_pk('periodic'), _periodic);
    await prefs.setInt(_pk('interval'), _intervalSeconds);
    await prefs.setStringList(_pk('excluded'), _excluded.toList()..sort());
    await prefs.setBool(_pk('wifiOnly'), _wifiOnly);
  }

  Future<void> setFolder(String path, {String? remoteParentId}) async {
    _folder = path;
    _remoteParentId = remoteParentId;
    final dir = Directory(path);
    if (!await dir.exists()) await dir.create(recursive: true);
    if (Platform.isMacOS) {
      final mark = await FolderAccess.bookmark(path);
      final prefs = await SharedPreferences.getInstance();
      if (mark != null) {
        await prefs.setString(_pk('folderBookmark'), mark);
      } else {
        await prefs.remove(_pk('folderBookmark'));
      }
    }
    await _loadJournal();
    await _persistConfig();
    notifyListeners();
  }

  void start() {
    if (_folder == null) return;
    _enabled = true;
    _status = _periodic ? 'Scheduled every ${_intervalSeconds}s' : 'Watching for changes…';
    _persistConfig();
    notifyListeners();
    _runSync();
    _timer?.cancel();
    // Periodic mode: timer at the chosen interval, nothing else. Immediate
    // mode: file watcher + Drive change feed drive syncs; the 30 s tick only
    // runs the safety check (see [_tick]).
    if (_periodic) {
      _timer = Timer.periodic(Duration(seconds: _intervalSeconds), (_) => _runSync());
    } else {
      _lastTick = DateTime.now();
      _timer = Timer.periodic(tickEvery, (_) => _tick());
      _startWatcher();
      _startFeed();
    }
  }

  /// Immediate mode's 30 s tick: a full sync when the change feed is down
  /// (polling, as before), when the last sync is [safetyScanEvery] old, or
  /// when the tick came very late — the computer slept or the app was in the
  /// background, so the connection is probably dead: reconnect too.
  void _tick() {
    final now = DateTime.now();
    final last = _lastTick;
    _lastTick = now;
    if (last != null && now.difference(last) > tickEvery * 3) {
      _log2('back after ${now.difference(last).inMinutes} min asleep — checking for changes');
      _feed?.reconnectNow();
      _requestSync(delay: const Duration(seconds: 1));
      return;
    }
    final since = _lastSync == null ? null : now.difference(_lastSync!);
    // The safety-only cadence needs BOTH sides pushed to us: Drive changes by
    // the feed, local changes by the file watcher. Phones have no watcher
    // (and a computer's can fail to start): there, every tick still checks,
    // as before 1.0.14 — otherwise a change in the phone's folder could wait
    // 15 minutes.
    final localWatched = _watch != null;
    if (!_feedUp || !localWatched || since == null || since >= safetyScanEvery) unawaited(_runSync());
  }

  DriveChangeFeed _defaultFeed() => DriveChangeFeed(
        client: api.client,
        onChange: _onDriveChange,
        onConnected: _onFeedConnected,
        // The position lives for this app run only: every launch syncs in
        // full anyway, and a saved number from before a server restore (or
        // another server) could be ahead of the server's and, on Drive
        // versions before 2026-11-29, silence the feed.
        loadCursor: () async => null,
        saveCursor: (_) async {},
      );

  void _startFeed() {
    _feed?.stop();
    _feed = (_feedFactory ?? (_) => _defaultFeed())(this);
    _feedLossLogged = false;
    _feed!.start();
    // A network change (Wi-Fi back, VPN up, cable in) usually kills the
    // connection silently: reconnect right away and check.
    _desktopNetSub ??= _network.mobileDataOnlyChanges.listen((_) {
      if (!_enabled || _periodic) return;
      _feed?.reconnectNow();
      _requestSync(delay: const Duration(seconds: 3));
    }, onError: (_) {});
  }

  void _stopFeed() {
    _feed?.stop();
    _feed = null;
    _feedUp = false;
    _desktopNetSub?.cancel();
    _desktopNetSub = null;
  }

  /// Wired to the change feed (public for tests that drive it by hand).
  @visibleForTesting
  void onDriveChangeForTest(DriveFeedEvent c) => _onDriveChange(c);
  @visibleForTesting
  void onFeedConnectedForTest(bool up) => _onFeedConnected(up);

  void _onDriveChange(DriveFeedEvent c) {
    if (!_enabled) return;
    _requestSync();
  }

  void _onFeedConnected(bool up) {
    final was = _feedUp;
    _feedUp = up;
    if (!_enabled) { // sync was stopped: the connection closing is expected
      notifyListeners();
      return;
    }
    if (up && !was) {
      _feedLossLogged = false;
      _log2('live updates on — Drive changes sync within seconds');
      // Anything missed while disconnected is replayed by the server, but a
      // check costs little and covers a replay that was cut short.
      _requestSync(delay: const Duration(seconds: 2));
    } else if (!up && was && !_feedLossLogged) {
      _feedLossLogged = true;
      final why = _feed?.lastProblem ?? '';
      _log2('live updates paused${why.isEmpty ? '' : ' ($why)'} — checking every ${tickEvery.inSeconds} s until it reconnects');
    }
    notifyListeners();
  }

  /// Runs a sync [delay] after the last request, but never later than
  /// [maxWait] after the first one waiting (a steady stream of changes can't
  /// put it off forever). A request during a running sync queues one more.
  void _requestSync({Duration delay = const Duration(seconds: 2), Duration maxWait = const Duration(seconds: 10)}) {
    if (!_enabled || _folder == null) return;
    final now = DateTime.now();
    _firstPending ??= now;
    var due = now.add(delay);
    final latest = _firstPending!.add(maxWait);
    if (due.isAfter(latest)) due = latest;
    _debounce?.cancel();
    _debounce = Timer(due.difference(now), () {
      _firstPending = null;
      unawaited(_runSync());
    });
  }

  void stop() {
    _enabled = false;
    _timer?.cancel();
    _timer = null;
    _stopWatcher();
    _stopFeed();
    _rerun = false;
    _status = 'Sync stopped';
    _persistConfig();
    notifyListeners();
  }

  Future<void> syncNow() => _runSync();

  /// Forget what we think is synced: clears the journal (in memory + on disk) so
  /// the next sync re-baselines both sides purely by content/size/mtime. Use
  /// after cleaning up duplicates or when the two sides have diverged. Does NOT
  /// touch any files — only the bookkeeping.
  Future<void> resetSyncState() async {
    _journal = {};
    if (_folder != null) {
      try {
        final f = File(_journalPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    _log2('sync state reset — next sync re-baselines from scratch');
    notifyListeners();
  }

  /// Stop this pairing and forget it entirely: clears the journal (file + memory)
  /// and every stored setting for this slot. Local and remote FILES are left in
  /// place — this only tears down the sync link. Used to remove a backup folder.
  Future<void> forget() async {
    stop();
    await resetSyncState(); // deletes the journal file (needs _folder still set)
    _folder = null;
    _remoteParentId = null;
    _enabled = false;
    _excluded = {};
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final k in ['folder', 'remoteParent', 'enabled', 'conflict', 'direction',
        'periodic', 'interval', 'excluded', 'wifiOnly', 'folderBookmark']) {
        await prefs.remove(_pk(k));
      }
    } catch (_) {/* best effort */}
    _status = 'Not syncing';
    _lastSync = null;
    notifyListeners();
  }

  void _startWatcher() {
    _stopWatcher();
    if (_folder == null || _phone || Platform.isIOS || Platform.isAndroid) return;
    try {
      _watch = Directory(_folder!).watch(recursive: true).listen((e) {
        final name = e.path.split(Platform.pathSeparator).last;
        if (name.startsWith('.')) return;
        _requestSync();
      }, onError: (Object e) {
        // The watcher died (folder moved, too many files…): fall back to the
        // 30 s checks rather than only the 15-minute safety scan.
        _log2('watcher stopped: $e — checking every ${tickEvery.inSeconds} s');
        _watch?.cancel();
        _watch = null;
      }, onDone: () => _watch = null);
    } catch (e) {
      _log2('watcher failed: $e');
    }
  }

  void _stopWatcher() {
    _debounce?.cancel();
    _firstPending = null;
    _watch?.cancel();
    _watch = null;
  }

  Future<void> _loadJournal() async {
    try {
      final f = File(_journalPath);
      if (await f.exists()) {
        final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        _journal = m.map((k, v) => MapEntry(k, SyncJournalEntry.fromJson(v as Map<String, dynamic>)));
      } else {
        _journal = {};
      }
    } catch (e) {
      _log2('journal load failed: $e');
      _journal = {};
    }
  }

  Future<void> _saveJournal() async {
    if (_folder == null) return; // folder was removed mid-run — nothing to write
    try {
      // Clear Hidden first: Windows refuses a truncate-write on a Hidden file.
      setWindowsHidden(_journalPath, false);
      await File(_journalPath).writeAsString(jsonEncode(_journal.map((k, v) => MapEntry(k, v.toJson()))));
      // Keep the journal out of the user's sync folder (no-op off Windows).
      setWindowsHidden(_journalPath, true);
    } catch (e) {
      _log2('journal save failed: $e');
    }
  }

  String _time() {
    final n = DateTime.now();
    String two(int x) => x.toString().padLeft(2, '0');
    return '${two(n.hour)}:${two(n.minute)}:${two(n.second)}';
  }

  Future<void> _runSync() async {
    if (_folder == null) return;
    if (_syncing) {
      _rerun = true; // a change came in mid-sync: check again when this one ends
      return;
    }
    _rerun = false;
    _syncing = true; // claimed before the network check, so no second run slips in
    if (_phone && _wifiOnly) {
      try {
        _onMobileData = await _network.mobileDataOnly();
      } catch (_) {
        _onMobileData = false; // can't tell: don't block
      }
      if (_onMobileData) {
        if (!_waitingForWifi) _log2('on mobile data — waiting for Wi-Fi (sync is set to Wi-Fi only)');
        _waitingForWifi = true;
        _status = 'Waiting for Wi-Fi';
        _syncing = false;
        notifyListeners();
        return;
      }
    }
    _waitingForWifi = false;
    _downloaded = _uploaded = _deleted = _errors = 0;
    _status = 'Syncing…';
    notifyListeners();
    try {
      _log2('──── sync ${_time()} · ${_direction.name} · ${_conflict.name} ────');
      await _loadJournal();
      final local = await _scanLocal();
      final remote = await _scanRemote();
      _log2('scanned: ${local.length} local, ${remote.length} remote, ${_journal.length} in journal');
      var actions = reconcile(
        local: local,
        remote: remote,
        journal: _journal,
        conflict: _conflict,
        direction: _direction,
        trace: _log2, // per-file change-detection diagnostics in the Sync Monitor
      );
      // Folders the user chose not to sync: leave both sides alone there.
      actions = withoutExcluded(actions, _excluded);
      // SAFETY GUARD against data loss: a remote scan that comes back empty (or
      // far short) — a flaky/partial listing, an auth hiccup, a wrong parent — makes
      // the reconcile think every synced file was deleted on the server and wipe
      // the LOCAL copies. Never let one cycle delete all/most local files: drop the
      // local-delete actions and keep the user's files. Genuine, smaller cloud
      // deletions still propagate.
      final remoteFiles = remote.values.where((f) => !f.isDirectory).length;
      final localFiles = local.values.where((s) => !s.isDir).length;
      final localDeletes = actions.where((a) => a.op == SyncOp.deleteLocal).length;
      if (localDeletes > 0 && localFiles >= 2 && (remoteFiles == 0 || localDeletes >= localFiles)) {
        _log2('SAFETY: remote listed $remoteFiles file(s) but sync wanted to delete $localDeletes local file(s) — skipping deletions to protect your files.');
        actions = actions.where((a) => a.op != SyncOp.deleteLocal).toList();
      }
      if (actions.isEmpty) {
        _log2('nothing to do — up to date');
      } else {
        _log2('${actions.length} change(s) to apply');
        for (final a in actions) {
          if (!_enabled && _timer == null) break; // stopped mid-run
          if (_heldForWifi) { // Wi-Fi dropped mid-run: finish on Wi-Fi
            _waitingForWifi = true;
            break;
          }
          await _apply(a);
        }
      }
      // Prune journal entries whose path vanished from both sides.
      // (Excluded folders aren't scanned: keep their entries for when they return.)
      _journal.removeWhere((p, _) => !local.containsKey(p) && !remote.containsKey(p) && !isExcludedPath(p, _excluded));
      await _saveJournal();
      _lastSync = DateTime.now();
      final parts = <String>[];
      if (_downloaded > 0) parts.add('$_downloaded down');
      if (_uploaded > 0) parts.add('$_uploaded up');
      if (_deleted > 0) parts.add('$_deleted removed');
      if (_errors > 0) parts.add('$_errors errors');
      _status = _waitingForWifi
          ? 'Paused: waiting for Wi-Fi'
          : parts.isEmpty ? 'Up to date' : 'Synced: ${parts.join(', ')}';
      _log2('done: ${parts.isEmpty ? 'up to date' : parts.join(', ')}');
    } catch (e) {
      _log2('SYNC ERROR: $e'); // full detail stays in the Monitor log for debugging
      _status = 'Sync error: ${friendlyError(e)}'; // clean message on the status card
    }
    _currentFile = '';
    _syncing = false;
    notifyListeners();
    if (_rerun) {
      _rerun = false;
      _requestSync();
    }
  }

  // Files that must never sync: hidden/dotfiles (incl. our journal), Microsoft
  // Office owner-lock files (~$doc.docx), and common OS junk. These are temporary,
  // machine-local artifacts — syncing them creates stray files and noise.
  bool _ignoredName(String name) {
    if (name.startsWith('.')) return true;
    if (name.startsWith('~\$')) return true; // MS Office lock files
    if (name.endsWith('.tmp') || name.endsWith('~')) return true;
    return isOsJunkName(name); // Finder's "Icon\r", Thumbs.db(:…), desktop.ini, .DS_Store…
  }

  // Local names the Drive server refuses (":" in "1:22 PM.gsheet", a trailing
  // dot…) are reported once per path per app run instead of failing as an
  // error on every sync cycle.
  final Set<String> _reportedNameSkips = {};

  /// True when the local item [rel] can't be uploaded because of its name (or
  /// a parent folder's); logs why once. Items already in the journal exist on
  /// the Drive under that name, so they are never held back.
  bool _skipForServerName(String rel) {
    if (_journal.containsKey(rel)) return false;
    final parts = rel.split('/');
    for (var i = 0; i < parts.length; i++) {
      final why = serverRefusesName(parts[i]);
      if (why == null) continue;
      final bad = parts.take(i + 1).join('/');
      if (_reportedNameSkips.add(bad)) {
        _log2('SKIP $bad: the name $why, which Posta Drive doesn\'t allow — rename it to sync it');
      }
      return true;
    }
    return false;
  }

  Future<Map<String, LocalStat>> _scanLocal() async {
    final out = <String, LocalStat>{};
    final root = Directory(_folder!);
    // The folder can be missing if it was deleted out from under us, or on a
    // fresh mobile install where config is restored before the dir is created.
    // Recreate it so the scan (and the sync) proceeds instead of throwing.
    if (!await root.exists()) await root.create(recursive: true);
    await for (final e in root.list(recursive: true, followLinks: false)) {
      final rel = e.path.substring(root.path.length).replaceAll(Platform.pathSeparator, '/').replaceFirst(RegExp('^/'), '');
      final name = rel.split('/').last;
      if (_ignoredName(name)) continue; // hidden, journal, Office lock files, OS junk
      if (rel.split('/').any(isOsJunkName)) continue; // inside OS junk ($RECYCLE.BIN/…)
      if (_isReservedTop(rel)) continue; // don't push the backup area up into the mirror either
      if (isExcludedPath(rel, _excluded) && !_excluded.contains(rel)) continue; // inside a folder not synced
      if (_skipForServerName(rel)) continue; // the Drive would refuse the name (or a parent's)
      if (e is Directory) {
        out[rel] = const LocalStat(isDir: true, size: 0, mtimeMs: 0);
      } else if (e is File) {
        final st = await e.stat();
        out[rel] = LocalStat(isDir: false, size: st.size, mtimeMs: st.modified.millisecondsSinceEpoch);
      }
    }
    return out;
  }

  Future<Map<String, DriveFile>> _scanRemote() async {
    final out = <String, DriveFile>{};
    Future<void> walk(String? parentId, String prefix) async {
      final items = await api.listFiles(parentId: parentId);
      for (final f in items) {
        // A name that isn't a plain file name (contains / or a backslash, is ".."…)
        // could make the sync write or delete outside the folder: skip it.
        final unsafe = unsafeNameReason(f.name);
        if (unsafe != null) {
          _log2('SKIP ${jsonEncode(f.name)} in ${prefix.isEmpty ? 'the top folder' : prefix}: $unsafe — rename it in Posta Drive to sync it');
          continue;
        }
        if (_ignoredName(f.name)) continue; // don't sync Office lock files / OS junk
        // Finder's folder-icon file ("Icon\r") that older syncs uploaded: the
        // server stored it as an empty "Icon". Don't bring it back down.
        if (!f.isDirectory && f.name == 'Icon' && f.sizeBytes == 0) continue;
        if (f.isPostaForm) continue; // forms open in Posta Form; there is no file to sync
        final rel = prefix.isEmpty ? f.name : '$prefix/${f.name}';
        if (_isReservedTop(rel)) continue; // the backup area syncs as its own folders, not into the mirror
        out[rel] = f;
        if (f.isDirectory && !isExcludedPath(rel, _excluded)) await walk(f.id, rel); // not inside unsynced folders
      }
    }

    await walk(_remoteParentId, '');
    return out;
  }

  /// The local path for [rel], checked to stay inside the sync folder — by
  /// name (no "..", no separators inside a name) and on disk (symlinks
  /// followed). Throws [UnsafePathException] otherwise. Every local write,
  /// copy and delete goes through here.
  Future<String> _localPath(String rel) async {
    final path = confinedPathOrThrow(_folder!, rel);
    await ensureInsideRoot(_folder!, path);
    return path;
  }

  /// Resolve a rel path's remote parent id (null → sync root) by walking names.
  Future<String?> _remoteParentFor(String rel) async {
    final parts = rel.split('/');
    if (parts.length == 1) return _remoteParentId;
    String? parent = _remoteParentId;
    for (var i = 0; i < parts.length - 1; i++) {
      final items = await api.listFiles(parentId: parent);
      final dir = items.where((f) => f.isDirectory && f.name == parts[i]).cast<DriveFile?>().firstWhere((_) => true, orElse: () => null);
      if (dir == null) return parent; // shouldn't happen (dirs created first)
      parent = dir.id;
    }
    return parent;
  }

  Future<void> _apply(SyncAction a) async {
    _currentFile = a.relPath.split('/').last;
    notifyListeners();
    try {
      switch (a.op) {
        case SyncOp.mkLocalDir:
          await Directory(await _localPath(a.relPath)).create(recursive: true);
          _journal[a.relPath] = SyncJournalEntry(fileId: a.remote!.id, isDir: true, remoteUpdatedMs: 0, size: 0, localMtimeMs: 0);
          _log2('mkdir local ${a.relPath}');
        case SyncOp.mkRemoteDir:
          final parent = await _remoteParentFor(a.relPath);
          final created = await api.createFolder(a.relPath.split('/').last, parentId: parent);
          _journal[a.relPath] = SyncJournalEntry(fileId: created.id, isDir: true, remoteUpdatedMs: 0, size: 0, localMtimeMs: 0);
          _log2('mkdir remote ${a.relPath}');
        case SyncOp.baseline:
          final st = await File(await _localPath(a.relPath)).stat();
          _journal[a.relPath] = SyncJournalEntry(fileId: a.remote!.id, isDir: a.remote!.isDirectory, remoteUpdatedMs: a.remote!.updatedAt?.millisecondsSinceEpoch ?? 0, size: a.remote!.sizeBytes, localMtimeMs: st.modified.millisecondsSinceEpoch);
        case SyncOp.download:
          // Changed in both places and the Drive's version won: keep this
          // device's edit beside it, so nothing is lost.
          if (a.conflict) await _keepConflictCopy(a.relPath);
          await _download(a.relPath, a.remote!);
          _downloaded++;
          _log2('download ${a.relPath}');
        case SyncOp.upload:
          final path = await _localPath(a.relPath);
          final name = a.relPath.split('/').last;
          final mime = lookupMimeType(name) ?? 'application/octet-stream';
          // Prefer the id we already know the file has on the server: the
          // reconcile action's remote (if present) or a prior journal entry.
          final existingId = a.remote?.id ?? _journal[a.relPath]?.fileId;
          String fileId;
          if (existingId != null) {
            // File EXISTS on the server → replace its content = a NEW VERSION of
            // the same file. This is the Drive's own editor path. Using tus here
            // would create a duplicate file (same name, new id) instead of
            // updating — the bug behind "a new corrupted file appears".
            // Changed in both places and this device's version won: keep the
            // Drive's version beside it first (symmetric with the download case),
            // so nothing is silently lost.
            if (a.conflict) await _keepRemoteConflictCopy(a.relPath, existingId);
            final bytes = await File(path).readAsBytes();
            // Only replace the version this sync knows: if someone saved after
            // it (Office Online, another device), the server refuses (412)
            // instead of silently dropping their save, and the conflict
            // setting decides below.
            final knownMs = _journal[a.relPath]?.remoteUpdatedMs ?? 0;
            final base = a.remote?.updatedAt ??
                (knownMs > 0 ? DateTime.fromMillisecondsSinceEpoch(knownMs, isUtc: true) : null);
            try {
              await api.replaceContent(existingId, bytes, contentType: mime, ifUnchangedSince: base);
              _log2('upload (new version) ${a.relPath}');
            } on DriveException catch (e) {
              if (e.status != 412) rethrow;
              final fresh = await api.fileDetail(existingId);
              final local = await File(path).stat();
              final keep = resolveLateConflict(
                conflict: _conflict,
                direction: _direction,
                remoteMs: fresh.updatedAt?.millisecondsSinceEpoch ?? 0,
                localMtimeMs: local.modified.millisecondsSinceEpoch,
              );
              if (keep == SyncOp.download) {
                _log2('conflict ${a.relPath}: changed on the Drive since the last sync — keeping the Drive\'s version, '
                    'this device\'s edit saved as a conflict copy');
                await _keepConflictCopy(a.relPath);
                await _download(a.relPath, fresh);
                _downloaded++;
                break;
              }
              _log2('conflict ${a.relPath}: changed on the Drive since the last sync — keeping this device\'s version '
                  '(the Drive\'s is saved as a conflict copy and stays in version history)');
              await _keepRemoteConflictCopy(a.relPath, existingId);
              await api.replaceContent(existingId, bytes, contentType: mime, ifUnchangedSince: fresh.updatedAt);
            }
            fileId = existingId;
          } else {
            // Genuinely new file → tus (streams, resumable), then find it by name.
            final parent = await _remoteParentFor(a.relPath);
            await api.uploadViaTus(localPath: path, filename: name, parentId: parent, contentType: mime);
            DriveFile? committed;
            for (var i = 0; i < 10 && committed == null; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 400));
              final items = await api.listFiles(parentId: parent);
              committed = items.where((f) => f.name == name && !f.isDirectory).cast<DriveFile?>().firstWhere((_) => true, orElse: () => null);
            }
            if (committed == null) {
              _errors++;
              _log2('upload ${a.relPath} — could not confirm on server');
              break;
            }
            fileId = committed.id;
            _log2('upload (new file) ${a.relPath}');
          }
          // Record the journal from FRESH server metadata so the next cycle sees
          // the file as in-sync (no spurious "remote changed" → no re-download).
          final st = await File(path).stat();
          int remoteMs;
          int remoteSize;
          try {
            final detail = await api.fileDetail(fileId);
            remoteMs = detail.updatedAt?.millisecondsSinceEpoch ?? DateTime.now().millisecondsSinceEpoch;
            remoteSize = detail.sizeBytes;
          } catch (_) {
            remoteMs = DateTime.now().millisecondsSinceEpoch;
            remoteSize = st.size;
          }
          _journal[a.relPath] = SyncJournalEntry(fileId: fileId, isDir: false, remoteUpdatedMs: remoteMs, size: remoteSize, localMtimeMs: st.modified.millisecondsSinceEpoch);
          _uploaded++;
        case SyncOp.deleteLocal:
          final path = await _localPath(a.relPath);
          // Look at the entry itself (not where a link points): a link is
          // removed as a link, never followed.
          switch (await FileSystemEntity.type(path, followLinks: false)) {
            case FileSystemEntityType.link:
              await Link(path).delete();
            case FileSystemEntityType.directory:
              await Directory(path).delete(recursive: true);
            case FileSystemEntityType.notFound:
              break;
            default:
              await File(path).delete();
          }
          _journal.remove(a.relPath);
          _deleted++;
          _log2('delete local ${a.relPath}');
      }
      await _saveJournal();
    } catch (e) {
      _errors++;
      _log2('FAIL ${a.op.name} ${a.relPath}: $e');
    }
  }

  /// Writes the server's [remote] over the local file at [rel] and records it.
  Future<void> _download(String rel, DriveFile remote) async {
    final bytes = await api.download(remote.id);
    final f = File(await _localPath(rel));
    await f.parent.create(recursive: true);
    await ensureInsideRoot(_folder!, f.path); // again, now that the parents exist
    await f.writeAsBytes(bytes);
    final st = await f.stat();
    _journal[rel] = SyncJournalEntry(fileId: remote.id, isDir: false, remoteUpdatedMs: remote.updatedAt?.millisecondsSinceEpoch ?? 0, size: remote.sizeBytes, localMtimeMs: st.modified.millisecondsSinceEpoch);
  }

  /// Copies the local file at [rel] to "name (conflict copy DATE TIME).ext"
  /// next to it (two-way sync then uploads the copy like any new file).
  Future<void> _keepConflictCopy(String rel) async {
    final src = File(await _localPath(rel));
    if (!await src.exists()) return;
    final parts = rel.split('/');
    parts[parts.length - 1] = conflictCopyName(parts.last, DateTime.now());
    final copyRel = parts.join('/');
    await src.copy(await _localPath(copyRel));
    _log2('kept this device\'s edit as $copyRel');
  }

  /// The mirror of [_keepConflictCopy] for when THIS DEVICE wins a conflict:
  /// downloads the Drive's current version of [rel] (file [fileId]) to a
  /// "name (conflict copy DATE TIME).ext" beside it before the local edit
  /// overwrites it, so the Drive's text is never silently lost (it also stays
  /// in the server version history). Best effort — a failure here must not stop
  /// the upload.
  Future<void> _keepRemoteConflictCopy(String rel, String fileId) async {
    try {
      final bytes = await api.download(fileId);
      final parts = rel.split('/');
      parts[parts.length - 1] = conflictCopyName(parts.last, DateTime.now());
      final copyRel = parts.join('/');
      final dst = File(await _localPath(copyRel));
      await dst.parent.create(recursive: true);
      await ensureInsideRoot(_folder!, dst.path);
      await dst.writeAsBytes(bytes);
      _log2('kept the Drive\'s version as $copyRel');
    } catch (e) {
      _log2('could not keep the Drive\'s version as a conflict copy for $rel: $e');
    }
  }

  bool _disposed = false;

  // A sync, feed callback or network event already in flight can land after the
  // service is disposed (e.g. the active account switched mid-sync). Swallow the
  // notification instead of throwing "a ChangeNotifier was used after dispose".
  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _enabled = false;
    _flushFileLog();
    _timer?.cancel();
    _netSub?.cancel();
    _stopWatcher();
    _stopFeed();
    super.dispose();
  }
}
