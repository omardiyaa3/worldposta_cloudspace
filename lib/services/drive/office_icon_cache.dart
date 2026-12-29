// office_icon_cache.dart — the Posta Word / Excel / PowerPoint file icons, from
// Drive.
//
// Drive serves the Office file-type marks at <drive>/posta-word-icon.png,
// /posta-excel-icon.png and /posta-powerpoint-icon.png (the same files its web
// app uses). The app downloads each once per launch (only when it changed, by
// ETag / Last-Modified) and keeps a copy, so a new logo reaches every app
// WITHOUT a new build — the apps mirror Drive. Until a copy exists — or if the
// server offers none — the app draws its built-in lettered badge. Mirrors
// [PhotoIconCache] but holds the three Office marks together.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

class OfficeIconCache {
  OfficeIconCache._();

  /// Bumped whenever any icon changes, so icon widgets rebuild.
  static final ValueNotifier<int> rev = ValueNotifier<int>(0);

  // key → served file name (under the Drive origin, and on disk).
  static const Map<String, String> _assets = {
    'word': 'posta-word-icon.png',
    'sheet': 'posta-excel-icon.png',
    'slide': 'posta-powerpoint-icon.png',
  };

  static final Map<String, File> _files = {}; // key → cached icon file
  static bool _loaded = false;
  static String? _refreshedBase;

  /// The family key ('word' | 'sheet' | 'slide') for an Office [ext], or null.
  static String? keyForExtension(String ext) {
    switch (ext.toLowerCase()) {
      case 'docx': case 'docm': case 'doc': case 'dotx': case 'dotm': case 'dot': case 'odt': case 'rtf':
        return 'word';
      case 'xlsx': case 'xlsm': case 'xlsb': case 'xls': case 'ods': case 'csv':
        return 'sheet';
      case 'pptx': case 'pptm': case 'ppt': case 'ppsx': case 'ppsm': case 'pps': case 'potx': case 'potm': case 'pot': case 'odp':
        return 'slide';
      default:
        return null;
    }
  }

  /// The cached icon file for a family [key], or null (use the built-in badge).
  static File? fileFor(String key) => _files[key];

  static Future<Directory> _dir() async {
    final d = Directory('${(await getApplicationSupportDirectory()).path}/office-icons');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  /// Shows the copies kept from an earlier launch (once per run).
  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final meta = File('${(await _dir()).path}/meta.json');
      if (!await meta.exists()) return;
      final m = jsonDecode(await meta.readAsString()) as Map<String, dynamic>;
      var changed = false;
      for (final key in _assets.keys) {
        final e = m[key];
        if (e is Map && e['file'] is String) {
          final f = File(e['file'] as String);
          if (await f.exists() && await f.length() > 0) {
            _files[key] = f;
            changed = true;
          }
        }
      }
      if (changed) rev.value++;
    } catch (_) {/* built-in badges */}
  }

  /// Fetches the icons from [baseUrl] (the Drive origin) if they changed since
  /// the kept copies (once per run per origin). Failures keep what we have.
  static Future<void> refresh(String? baseUrl) async {
    await load();
    if (baseUrl == null || baseUrl.isEmpty) return;
    final base = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    if (base == _refreshedBase) return;
    _refreshedBase = base;
    try {
      final dir = await _dir();
      final metaFile = File('${dir.path}/meta.json');
      Map<String, dynamic> meta = {};
      if (await metaFile.exists()) {
        meta = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      }
      var any = false;
      for (final entry in _assets.entries) {
        final key = entry.key;
        final url = '$base/${entry.value}';
        final u = Uri.tryParse(url);
        if (u == null || u.scheme != 'https') continue; // never fetch icons over plain http
        final prev = meta[key];
        final same = prev is Map && prev['url'] == url && _files[key] != null;
        try {
          final res = await http.get(u, headers: {
            if (same && prev['etag'] != null) 'If-None-Match': prev['etag'] as String,
            if (same && prev['modified'] != null) 'If-Modified-Since': prev['modified'] as String,
          }).timeout(const Duration(seconds: 15));
          if (res.statusCode == 304) continue;
          final type = res.headers['content-type'] ?? '';
          if (res.statusCode != 200 || !type.startsWith('image/png') || res.bodyBytes.length > 512 * 1024) continue;
          // A new file name per version, so Flutter's image cache can't reuse the old one.
          final f = File('${dir.path}/$key-${DateTime.now().millisecondsSinceEpoch}.png');
          await f.writeAsBytes(res.bodyBytes, flush: true);
          final old = _files[key];
          _files[key] = f;
          meta[key] = {'url': url, 'file': f.path, 'etag': res.headers['etag'], 'modified': res.headers['last-modified']};
          any = true;
          if (old != null && old.path != f.path) {
            try { await old.delete(); } catch (_) {}
          }
        } catch (_) {/* keep this icon as-is */}
      }
      if (any) {
        await metaFile.writeAsString(jsonEncode(meta));
        rev.value++;
      }
    } catch (_) {/* keep what we have */}
  }
}
