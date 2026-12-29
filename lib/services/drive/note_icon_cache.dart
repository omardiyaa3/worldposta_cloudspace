// note_icon_cache.dart — the Posta Note icon, from the Note app.
//
// Drive's /api/v1/notes/enabled names the icon Posta Note serves (icon_url,
// <note>/icon-192.png). The app downloads it once per launch (only when it
// changed, by ETag / Last-Modified) and keeps a copy, so a new Posta Note logo
// reaches every app WITHOUT a new build. Until a copy exists — or if the server
// offers none — the app draws its built-in note glyph. Mirrors [PhotoIconCache].
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

class NoteIconCache {
  NoteIconCache._();

  /// The cached icon file, or null (use the built-in icon).
  static final ValueNotifier<File?> file = ValueNotifier<File?>(null);

  static bool _loaded = false;
  static String? _refreshedUrl;

  static Future<Directory> _dir() async {
    final d = Directory('${(await getApplicationSupportDirectory()).path}/note-icon');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  /// Shows the copy kept from an earlier launch (once per run).
  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final meta = File('${(await _dir()).path}/meta.json');
      if (!await meta.exists()) return;
      final m = jsonDecode(await meta.readAsString()) as Map<String, dynamic>;
      final f = File(m['file'] as String? ?? '');
      if (await f.exists() && await f.length() > 0) file.value = f;
    } catch (_) {/* built-in icon */}
  }

  /// Fetches [url] if it changed since the kept copy (once per run per URL).
  static Future<void> refresh(String? url) async {
    await load();
    if (url == null || url.isEmpty || url == _refreshedUrl) return;
    final u = Uri.tryParse(url);
    if (u == null || u.scheme != 'https') return; // never fetch icons over plain http
    _refreshedUrl = url;
    try {
      final dir = await _dir();
      final metaFile = File('${dir.path}/meta.json');
      Map<String, dynamic> meta = {};
      if (await metaFile.exists()) meta = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      final same = meta['url'] == url && file.value != null;
      final res = await http.get(u, headers: {
        if (same && meta['etag'] != null) 'If-None-Match': meta['etag'] as String,
        if (same && meta['modified'] != null) 'If-Modified-Since': meta['modified'] as String,
      }).timeout(const Duration(seconds: 15));
      if (res.statusCode == 304) return;
      final type = res.headers['content-type'] ?? '';
      if (res.statusCode != 200 || !type.startsWith('image/png') || res.bodyBytes.length > 512 * 1024) return;
      final f = File('${dir.path}/icon-${DateTime.now().millisecondsSinceEpoch}.png');
      await f.writeAsBytes(res.bodyBytes, flush: true);
      final old = file.value;
      await metaFile.writeAsString(jsonEncode({
        'url': url, 'file': f.path, 'etag': res.headers['etag'], 'modified': res.headers['last-modified'],
      }));
      file.value = f;
      if (old != null && old.path != f.path) {
        try { await old.delete(); } catch (_) {}
      }
    } catch (_) {/* keep what we have */}
  }
}
