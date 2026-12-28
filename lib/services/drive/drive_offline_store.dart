// drive_offline_store.dart — what one account keeps on this device so the app
// still works without a connection: the file lists it last saw (My Drive,
// each opened folder, Recent, Shared, Starred) and copies of files it opened.
//
// Everything lives under <app support>/offline/<account id>/, so accounts never
// see each other's files and signing out of an account removes its copies.
// File copies are capped (least recently opened go first).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../models/drive_file.dart';

/// True when [e] means "no connection" (not a server answer like 403/404).
bool isOfflineError(Object e) {
  // iPhone/iPad/Mac requests fail with NSErrorClientException ("The Internet
  // connection appears to be offline"), a ClientException.
  if (e is http.ClientException || e is SocketException || e is TimeoutException || e is HandshakeException || e is HttpException) return true;
  final s = e.toString();
  return s.contains('SocketException') ||
      s.contains('ClientException') ||
      s.contains('Failed host lookup') ||
      s.contains('Connection refused') ||
      s.contains('Connection reset') ||
      s.contains('Connection closed') ||
      s.contains('Network is unreachable') ||
      s.contains('TimeoutException');
}

class DriveOfflineStore {
  /// Total size of kept file copies; older ones are dropped past this.
  static const int defaultMaxBytes = 500 * 1024 * 1024;

  /// Bigger files are not kept (one video shouldn't push out everything else).
  static const int defaultMaxFileBytes = 100 * 1024 * 1024;

  final int maxBytes;
  final int maxFileBytes;

  final String accountId;
  final Future<Directory> Function() _baseDir;

  DriveOfflineStore(this.accountId,
      {Future<Directory> Function()? baseDir, this.maxBytes = defaultMaxBytes, this.maxFileBytes = defaultMaxFileBytes})
      : _baseDir = baseDir ?? getApplicationSupportDirectory;

  Directory? _root;
  Map<String, _Kept>? _index; // file id → kept copy
  Future<void> _writes = Future.value(); // serialises index writes

  static String _safe(String s) => s.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

  Future<Directory> _dir() async {
    if (_root != null) return _root!;
    final base = await _baseDir();
    final d = Directory('${base.path}/offline/${_safe(accountId)}');
    await Directory('${d.path}/lists').create(recursive: true);
    await Directory('${d.path}/files').create(recursive: true);
    return _root = d;
  }

  /// Removes everything kept for [accountId] (sign-out).
  static Future<void> wipeAccount(String accountId, {Future<Directory> Function()? baseDir}) async {
    try {
      final base = await (baseDir ?? getApplicationSupportDirectory)();
      final d = Directory('${base.path}/offline/${_safe(accountId)}');
      if (await d.exists()) await d.delete(recursive: true);
    } catch (e) {
      debugPrint('DriveOfflineStore.wipeAccount: $e');
    }
  }

  // ── file lists ────────────────────────────────────────────────────────────

  Future<void> saveList(String key, List<DriveFile> files) async {
    try {
      final d = await _dir();
      final f = File('${d.path}/lists/${_safe(key)}.json');
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode(files.map((x) => x.toJson()).toList()));
      await tmp.rename(f.path);
    } catch (e) {
      debugPrint('DriveOfflineStore.saveList($key): $e');
    }
  }

  /// The saved list, or null when this list was never saved.
  Future<List<DriveFile>?> loadList(String key) async {
    try {
      final d = await _dir();
      final f = File('${d.path}/lists/${_safe(key)}.json');
      if (!await f.exists()) return null;
      final raw = jsonDecode(await f.readAsString()) as List;
      return raw.map((e) => DriveFile.fromJson((e as Map).cast<String, dynamic>())).toList();
    } catch (e) {
      debugPrint('DriveOfflineStore.loadList($key): $e');
      return null;
    }
  }

  Future<void> saveValue(String key, Map<String, dynamic> value) async {
    try {
      final d = await _dir();
      await File('${d.path}/lists/${_safe(key)}.value.json').writeAsString(jsonEncode(value));
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> loadValue(String key) async {
    try {
      final d = await _dir();
      final f = File('${d.path}/lists/${_safe(key)}.value.json');
      if (!await f.exists()) return null;
      return (jsonDecode(await f.readAsString()) as Map).cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  // ── file copies ───────────────────────────────────────────────────────────

  Future<Map<String, _Kept>> _loadIndex() async {
    if (_index != null) return _index!;
    final d = await _dir();
    final f = File('${d.path}/files/index.json');
    final out = <String, _Kept>{};
    try {
      if (await f.exists()) {
        final raw = (jsonDecode(await f.readAsString()) as Map).cast<String, dynamic>();
        raw.forEach((id, v) => out[id] = _Kept.fromJson((v as Map).cast<String, dynamic>()));
      }
    } catch (e) {
      debugPrint('DriveOfflineStore index unreadable, starting over: $e');
    }
    return _index = out;
  }

  Future<void> _saveIndex() {
    _writes = _writes.then((_) async {
      try {
        final d = await _dir();
        final f = File('${d.path}/files/index.json');
        final tmp = File('${f.path}.tmp');
        await tmp.writeAsString(jsonEncode(_index!.map((k, v) => MapEntry(k, v.toJson()))));
        await tmp.rename(f.path);
      } catch (e) {
        debugPrint('DriveOfflineStore._saveIndex: $e');
      }
    });
    return _writes;
  }

  static String _stamp(DriveFile f) => '${f.updatedAt?.toUtc().toIso8601String() ?? ''}|${f.sizeBytes}';

  /// Ids of the files with a copy on this device (for the list badge).
  Future<Set<String>> keptIds() async => (await _loadIndex()).keys.toSet();

  /// Whether the copy kept for [f] is its current version.
  Future<bool> hasCurrent(DriveFile f) async {
    final k = (await _loadIndex())[f.id];
    return k != null && k.stamp == _stamp(f);
  }

  /// Keeps [bytes] as the device copy of [f].
  Future<void> put(DriveFile f, Uint8List bytes) async {
    if (f.isDirectory || bytes.length > maxFileBytes) return;
    try {
      final idx = await _loadIndex();
      final d = await _dir();
      final file = File('${d.path}/files/${_safe(f.id)}');
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(file.path);
      idx[f.id] = _Kept(name: f.name, stamp: _stamp(f), size: bytes.length, used: DateTime.now());
      await _evict();
      await _saveIndex();
    } catch (e) {
      debugPrint('DriveOfflineStore.put(${f.name}): $e');
    }
  }

  /// The device copy of [f] (any version), or null. [currentOnly] skips a copy
  /// of an older version.
  Future<Uint8List?> get(DriveFile f, {bool currentOnly = false}) async {
    try {
      final idx = await _loadIndex();
      final k = idx[f.id];
      if (k == null || (currentOnly && k.stamp != _stamp(f))) return null;
      final d = await _dir();
      final file = File('${d.path}/files/${_safe(f.id)}');
      if (!await file.exists()) {
        idx.remove(f.id);
        unawaited(_saveIndex());
        return null;
      }
      k.used = DateTime.now();
      unawaited(_saveIndex());
      return await file.readAsBytes();
    } catch (e) {
      debugPrint('DriveOfflineStore.get(${f.name}): $e');
      return null;
    }
  }

  /// Drops the device copy of [id] (if any), so the next open re-downloads it.
  /// Used after a restore/replace, where the file id is unchanged but its
  /// content is not — a stale [DriveFile] would otherwise still match the kept
  /// copy's stamp and serve the old bytes.
  Future<void> remove(String id) async {
    try {
      final idx = await _loadIndex();
      if (idx.remove(id) == null) return;
      final d = await _dir();
      try {
        await File('${d.path}/files/${_safe(id)}').delete();
      } catch (_) {}
      await _saveIndex();
    } catch (e) {
      debugPrint('DriveOfflineStore.remove($id): $e');
    }
  }

  Future<void> _evict() async {
    final idx = _index!;
    var total = idx.values.fold<int>(0, (s, k) => s + k.size);
    if (total <= maxBytes) return;
    final d = await _dir();
    final oldest = idx.entries.toList()..sort((a, b) => a.value.used.compareTo(b.value.used));
    for (final e in oldest) {
      if (total <= maxBytes) break;
      try {
        await File('${d.path}/files/${_safe(e.key)}').delete();
      } catch (_) {}
      total -= e.value.size;
      idx.remove(e.key);
    }
  }
}

class _Kept {
  final String name;
  final String stamp; // updated_at|size of the kept version
  final int size;
  DateTime used;
  _Kept({required this.name, required this.stamp, required this.size, required this.used});

  factory _Kept.fromJson(Map<String, dynamic> j) => _Kept(
        name: (j['name'] as String?) ?? '',
        stamp: (j['stamp'] as String?) ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
        used: DateTime.tryParse((j['used'] as String?) ?? '') ?? DateTime(2000),
      );

  Map<String, dynamic> toJson() => {'name': name, 'stamp': stamp, 'size': size, 'used': used.toIso8601String()};
}
