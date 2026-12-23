// drive_sync_manager.dart — lets one account sync several folders at once,
// Google-Drive style, without ever duplicating data.
//
// There is one "primary" pairing (the existing whole-Drive mirror, unchanged)
// plus any number of "backup folders". Each backup folder is an independent
// [DriveSyncService] (its own journal, watcher and settings) that mirrors a
// local folder into its OWN remote folder under "Computers/<this device>/<name>"
// — so two folders never share a destination. The primary mirror is told to
// ignore that "Computers" area, so a backed-up file is never also pulled into
// the mirror. Overlapping local folders (a folder already synced, or one nested
// in another) are refused up front. Between those rules nothing is stored or
// copied twice.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'drive_api.dart';
import 'drive_client.dart' show friendlyError;
import 'drive_sync_service.dart';

/// The top-level Drive folder that holds per-folder backups (mirrors Google's
/// "Computers" section). Reserved: the whole-Drive mirror skips it.
const String kBackupTopFolder = 'Computers';

class DriveSyncManager extends ChangeNotifier {
  final DriveApi api;
  final String accountId;
  final DriveSyncService Function(String slotId) _factory;
  final Future<String> Function() _deviceName;

  /// [factory]/[deviceName] are injectable for tests.
  DriveSyncManager(
    this.api,
    this.accountId, {
    DriveSyncService Function(String slotId)? factory,
    Future<String> Function()? deviceName,
  })  : _factory = factory ?? ((slot) => DriveSyncService(api, accountId, slotId: slot)),
        _deviceName = deviceName ?? _defaultDeviceName {
    primary = _factory('');
    primary.addListener(_bubble);
  }

  /// The original whole-Drive pairing. Always present; existing screens use it.
  late final DriveSyncService primary;

  final List<DriveSyncService> _extras = [];
  bool _disposed = false;

  String get _slotsKey => 'syncmgr_${accountId}_slots';
  // Once the backup area has ever been used, the whole-Drive mirror keeps
  // ignoring it — even if every backup folder is later removed — so the files
  // left in "Computers" are never pulled down into the mirror (re-duplicated).
  String get _reserveKey => 'syncmgr_${accountId}_reserveBackup';

  /// The extra backup-folder pairings (not the primary).
  List<DriveSyncService> get backupFolders => List.unmodifiable(_extras);

  /// Every pairing (primary first) that has a local folder configured.
  List<DriveSyncService> get allConfigured =>
      [primary, ..._extras].where((s) => s.syncFolder != null).toList();

  /// Restore the primary and every saved backup folder, then resume them.
  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final slots = prefs.getStringList(_slotsKey) ?? const <String>[];
    // Reserve the backup area from the mirror BEFORE the primary's first scan,
    // so it is never briefly pulled down.
    if (slots.isNotEmpty || (prefs.getBool(_reserveKey) ?? false)) {
      primary.setReservedTopFolder(kBackupTopFolder);
    }
    await primary.init();
    for (final slot in slots) {
      if (slot.isEmpty) continue; // '' is the primary — never an extra
      final s = _factory(slot);
      s.addListener(_bubble);
      _extras.add(s);
      await s.init();
    }
    notifyListeners();
  }

  void _bubble() {
    if (!_disposed) notifyListeners();
  }

  // ── adding / removing backup folders ──────────────────────────────────────

  /// null → [localPath] may be added; otherwise a user-facing reason it can't.
  /// Prevents the two structural duplications: the same folder twice, and a
  /// folder nested inside (or containing) one that's already synced.
  String? overlapReason(String localPath) {
    final cand = _norm(localPath);
    for (final s in allConfigured) {
      final ex = _norm(s.syncFolder!);
      if (cand == ex) return 'This folder is already syncing.';
      if (_isInside(cand, ex)) {
        return 'This folder is inside “${_baseName(s.syncFolder!)}”, which already syncs.';
      }
      if (_isInside(ex, cand)) {
        return '“${_baseName(s.syncFolder!)}” (already syncing) is inside this folder — remove it first.';
      }
    }
    return null;
  }

  /// Add [localPath] as its own backup folder under `Computers/<device>/<name>`.
  /// Returns null on success, or a user-facing reason it was refused.
  Future<String?> addFolder(String localPath) async {
    final reason = overlapReason(localPath);
    if (reason != null) return reason;

    final String remoteId;
    try {
      remoteId = await _ensureRemoteBackupFolder(_baseName(localPath));
    } catch (e) {
      return "Couldn't prepare the Drive folder: ${friendlyError(e)}";
    }

    final slot = _nextSlotId();
    final s = _factory(slot);
    s.addListener(_bubble);
    await s.init(); // fresh slot → nothing persisted yet
    await s.setFolder(localPath, remoteParentId: remoteId);
    s.start();
    _extras.add(s);
    primary.setReservedTopFolder(kBackupTopFolder); // mirror now skips the backup area
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_reserveKey, true); // keep ignoring it even after all are removed
    await _persistSlots();
    notifyListeners();
    return null;
  }

  /// Stop and remove a backup folder. Local and remote files stay; only the
  /// sync link and its bookkeeping are removed. No-op on the primary.
  Future<void> removeFolder(DriveSyncService s) async {
    if (identical(s, primary)) return;
    if (!_extras.contains(s)) return;
    s.removeListener(_bubble);
    _extras.remove(s);
    await s.forget();
    s.dispose();
    // Keep reserving the backup area: files left in "Computers" must never get
    // pulled into the mirror. (The reserve flag persists in init().)
    await _persistSlots();
    notifyListeners();
  }

  String _nextSlotId() {
    final used = _extras.map((s) => s.slotId).toSet();
    var n = 1;
    while (used.contains(n.toString())) {
      n++;
    }
    return n.toString();
  }

  Future<void> _persistSlots() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_slotsKey, _extras.map((s) => s.slotId).toList());
  }

  // ── remote folder plumbing ────────────────────────────────────────────────

  /// Ensure `Computers/<device>/<name>` exists and return the `<name>` folder id.
  /// Reuses an existing same-named folder unless another backup already points
  /// at it, in which case a numbered variant is created — so two backup folders
  /// never share a remote destination.
  Future<String> _ensureRemoteBackupFolder(String name) async {
    final device = await _deviceName();
    final computersId = await _findOrCreateFolder(kBackupTopFolder, null);
    final deviceId = await _findOrCreateFolder(device, computersId);

    final existing = await api.listFiles(parentId: deviceId);
    final takenIds = backupFolders.map((s) => s.remoteParentId).whereType<String>().toSet();
    String? idNamed(String n) {
      for (final f in existing) {
        if (f.isDirectory && f.name == n) return f.id;
      }
      return null;
    }

    var candidate = name.isEmpty ? 'Folder' : name;
    var found = idNamed(candidate);
    var n = 2;
    while (found != null && takenIds.contains(found)) {
      candidate = '${name.isEmpty ? 'Folder' : name} ($n)';
      found = idNamed(candidate);
      n++;
    }
    if (found != null) return found;
    final created = await api.createFolder(candidate, parentId: deviceId);
    return created.id;
  }

  Future<String> _findOrCreateFolder(String name, String? parentId) async {
    final items = await api.listFiles(parentId: parentId);
    for (final f in items) {
      if (f.isDirectory && f.name == name) return f.id;
    }
    final created = await api.createFolder(name, parentId: parentId);
    return created.id;
  }

  @override
  void dispose() {
    _disposed = true;
    primary.removeListener(_bubble);
    primary.dispose();
    for (final s in _extras) {
      s.removeListener(_bubble);
      s.dispose();
    }
    super.dispose();
  }
}

// ── helpers ─────────────────────────────────────────────────────────────────

/// A human name for this computer, for the `Computers/<device>` area.
Future<String> _defaultDeviceName() async {
  try {
    var h = Platform.localHostname.trim();
    if (h.toLowerCase().endsWith('.local')) h = h.substring(0, h.length - 6).trim();
    if (h.isNotEmpty) return h;
  } catch (_) {/* fall through */}
  return 'This device';
}

/// Normalize a local path for comparison: '/' separators, no trailing slash,
/// and case-folded on case-insensitive filesystems (macOS/Windows/iOS).
String _norm(String p) {
  var s = p.replaceAll('\\', '/');
  while (s.length > 1 && s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  if (Platform.isMacOS || Platform.isWindows || Platform.isIOS) s = s.toLowerCase();
  return s;
}

/// True when [child] is strictly inside [parent] (both already normalized).
bool _isInside(String child, String parent) => child.startsWith('$parent/');

/// Last path segment, preserving original case (for display and remote naming).
String _baseName(String p) {
  var s = p.replaceAll('\\', '/');
  while (s.length > 1 && s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  final i = s.lastIndexOf('/');
  return i >= 0 ? s.substring(i + 1) : s;
}
