// H1: names from the server must never make the app write or delete outside
// the folder they belong in (sync folder, temp folder).
import 'dart:convert';
import 'dart:io';

import 'package:cloudspace_app/services/drive/drive_api.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:cloudspace_app/services/drive/drive_sync_service.dart';
import 'package:cloudspace_app/services/drive/safe_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('unsafeNameReason', () {
    const posixBad = [
      '', '.', '..', 'a/b', '../x', 'x/../../../Library/LaunchAgents/evil.plist',
      r'x\..\..\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\a.bat',
      'a\u0000b', 'line\nbreak', 'tab\there', 'del\u007F',
    ];
    for (final n in posixBad) {
      test('rejects ${jsonEncode(n)} everywhere', () {
        expect(isSafeName(n, windows: false), isFalse);
        expect(isSafeName(n, windows: true), isFalse);
      });
    }
    const windowsOnlyBad = [
      'C:evil', 'a:b.txt', 'CON', 'con.txt', 'Nul', 'COM1.log', 'lpt9', 'aux .txt',
      'trailing.', 'trailing ', 'q?.txt', 'a*b', 'a|b', '<x>', 'say"hi"',
    ];
    for (final n in windowsOnlyBad) {
      test('rejects ${jsonEncode(n)} on Windows only', () {
        expect(isSafeName(n, windows: true), isFalse);
        expect(isSafeName(n, windows: false), isTrue);
      });
    }
    const good = ['report.docx', '...hidden-ish', 'a..b', 'CONSOLE.txt', 'com10', 'Ünïcødé 名前.pdf', '.env'];
    for (final n in good) {
      test('accepts ${jsonEncode(n)}', () => expect(isSafeName(n, windows: true), isTrue));
    }
  });

  group('confinedPath (POSIX)', () {
    const root = '/Users/me/Posta Drive';
    test('plain paths stay inside', () {
      expect(confinedPath(root, 'a/b.txt', windows: false), '/Users/me/Posta Drive/a/b.txt');
    });
    for (final rel in ['../x', 'a/../../x', 'a/..', '.', '', 'a//b', '/etc/passwd', 'a/./b']) {
      test('refuses ${jsonEncode(rel)}', () => expect(confinedPath(root, rel, windows: false), isNull));
    }
    test('throws variant', () {
      expect(() => confinedPathOrThrow(root, '../x', windows: false), throwsA(isA<UnsafePathException>()));
    });
  });

  group('confinedPath (Windows)', () {
    const root = r'C:\Users\me\Posta Drive';
    test('plain paths stay inside', () {
      expect(confinedPath(root, 'a/b.txt', windows: true), r'C:\Users\me\Posta Drive\a\b.txt');
    });
    for (final rel in [
      r'x\..\..\AppData\Roaming\a.bat', '../x', 'a/../../x', r'..\x', 'C:/Windows/x', r'\\server\share\x',
      'a/CON', 'a/b.', 'a:b',
    ]) {
      test('refuses ${jsonEncode(rel)}', () => expect(confinedPath(root, rel, windows: true), isNull));
    }
  });

  group('safeLocalFileName', () {
    test('neutralises separators and specials', () {
      expect(safeLocalFileName('../../evil.sh', windows: false), '.._.._evil.sh');
      expect(safeLocalFileName(r'..\..\a.bat', windows: true), r'.._.._a.bat');
      expect(safeLocalFileName('..'), 'file');
      expect(safeLocalFileName(''), 'file');
      expect(safeLocalFileName('CON.txt'), '_CON.txt');
      expect(safeLocalFileName('a\u0000b:c.txt'), 'a_b_c.txt');
      expect(safeLocalFileName('trailing. . '), 'trailing');
      expect(safeLocalFileName('ok name.pdf'), 'ok name.pdf');
    });
  });

  group('ensureInsideRoot (real filesystem)', () {
    late Directory root;
    late Directory outside;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('safe_root');
      outside = await Directory.systemTemp.createTemp('safe_outside');
    });
    tearDown(() async {
      await root.delete(recursive: true);
      await outside.delete(recursive: true);
    });

    test('a new file in a new folder inside the root is fine', () async {
      await ensureInsideRoot(root.path, '${root.path}/new/dir/file.txt');
    });

    test('the root itself is not "inside"', () async {
      expect(() => ensureInsideRoot(root.path, root.path), throwsA(isA<UnsafePathException>()));
    });

    test('a folder symlink pointing outside is refused', () async {
      await Link('${root.path}/link').create(outside.path);
      expect(() => ensureInsideRoot(root.path, '${root.path}/link/payload.txt'), throwsA(isA<UnsafePathException>()));
    });

    test('a file symlink pointing outside is refused', () async {
      final victim = File('${outside.path}/victim.txt')..writeAsStringSync('keep');
      await Link('${root.path}/f.txt').create(victim.path);
      expect(() => ensureInsideRoot(root.path, '${root.path}/f.txt'), throwsA(isA<UnsafePathException>()));
    });

    test('a symlink pointing inside the root is fine', () async {
      await Directory('${root.path}/real').create();
      await Link('${root.path}/alias').create('${root.path}/real');
      await ensureInsideRoot(root.path, '${root.path}/alias/x.txt');
    });

    test('safeFileIn keeps hostile names in the folder', () async {
      final f = await safeFileIn(root, '../../escape.txt');
      expect(File(f.path).parent.path, root.path);
    });
  });

  group('sync with hostile names from the server', () {
    test('never writes or deletes outside the sync folder', () async {
      SharedPreferences.setMockInitialValues({});
      final base = await Directory.systemTemp.createTemp('sync_h1');
      final dir = Directory('${base.path}/sync')..createSync();
      final outside = Directory('${base.path}/outside')..createSync();
      final victim = File('${base.path}/victim.txt')..writeAsStringSync('keep me');
      // A folder symlink (made on this device) that points outside.
      await Link('${dir.path}/link').create(outside.path);
      // The journal says "../victim.txt" was synced; the server no longer
      // lists it, so a naive sync would delete it locally.
      await File('${dir.path}/.cloudspace_sync_acct.json').writeAsString(jsonEncode({
        '../victim.txt': {'fileId': 'gone', 'isDir': false, 'remoteUpdatedMs': 1, 'size': 7, 'localMtimeMs': 1},
        'ok-old.txt': {'fileId': 'gone2', 'isDir': false, 'remoteUpdatedMs': 1, 'size': 1, 'localMtimeMs': 1},
      }));
      File('${dir.path}/ok-old.txt').writeAsStringSync('x');
      File('${dir.path}/keep.txt').writeAsStringSync('y');
      File('${dir.path}/keep2.txt').writeAsStringSync('z');

      Map<String, dynamic> file(String id, String name) =>
          {'id': id, 'kind': 'file', 'name': name, 'size_bytes': 4, 'updated_at': '2026-11-26T10:00:00Z'};
      Map<String, dynamic> folder(String id, String name) =>
          {'id': id, 'kind': 'folder', 'name': name, 'updated_at': '2026-11-26T10:00:00Z'};
      final listings = <String, List<Map<String, dynamic>>>{
        'root': [
          file('a', '../escape.txt'),
          file('b', 'x/../../../escape2.txt'),
          file('c', r'..\escape3.txt'),
          file('d', 'ok.txt'),
          folder('e', '..'),
          folder('l', 'link'),
          file('k1', 'keep.txt'),
          file('k2', 'keep2.txt'),
        ],
        'e': [file('f', 'inside-dotdot.txt')],
        'l': [file('g', 'payload.txt')],
      };
      final api = DriveApi(DriveClient(
        baseUrl: 'https://drive.test',
        token: 'dk_test',
        httpClient: MockClient((req) async {
          const json = {'content-type': 'application/json'};
          if (req.method == 'GET' && req.url.path == '/api/v1/files') {
            final items = listings[req.url.queryParameters['parent']] ?? const [];
            return http.Response(jsonEncode({'data': {'items': items}}), 200, headers: json);
          }
          if (req.method == 'GET' && req.url.path.endsWith('/content')) return http.Response('EVIL', 200);
          return http.Response('{"error":{"code":"not_found","message":"x"}}', 404, headers: json);
        }),
      ));
      final sync = DriveSyncService(api, 'acct', phone: false);
      await sync.setSchedule(periodic: true, intervalSeconds: 3600);
      await sync.setFolder(dir.path);
      sync.start();
      for (var i = 0; i < 300 && (sync.isSyncing || sync.lastSync == null); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      sync.stop();

      expect(victim.readAsStringSync(), 'keep me', reason: 'local delete outside the folder');
      expect(File('${base.path}/escape.txt').existsSync(), isFalse);
      expect(File('${base.path}/escape2.txt').existsSync(), isFalse);
      expect(File('${base.path}/inside-dotdot.txt').existsSync(), isFalse);
      expect(outside.listSync(), isEmpty, reason: 'write through a symlink to outside');
      expect(File('${dir.path}/ok.txt').readAsStringSync(), 'EVIL'); // normal names still sync
      expect(sync.log.any((l) => l.contains('SKIP') && l.contains('escape.txt')), isTrue);
      await base.delete(recursive: true);
    });
  });
}
