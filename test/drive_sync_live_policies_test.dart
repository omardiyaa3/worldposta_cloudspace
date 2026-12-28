// Sync options still behave the same when a sync is started by a live Drive
// event or a local file change (1.0.14's live updates), not just by a timer:
// direction (two-way / download only / upload only) and conflict rule
// (server wins / this device wins / newest wins).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloudspace_app/services/drive/drive_api.dart';
import 'package:cloudspace_app/services/drive/drive_change_feed.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:cloudspace_app/services/drive/drive_sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> until(bool Function() ok, {Duration max = const Duration(seconds: 10)}) async {
  final end = DateTime.now().add(max);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

class _Net extends SyncNetwork {
  @override
  Future<bool> mobileDataOnly() async => false;
  @override
  Stream<bool> get mobileDataOnlyChanges => const Stream.empty();
}

/// One file "doc.txt" on a fake Drive; content and modified time editable;
/// uploads (new version / replace) are recorded and applied.
class _Drive {
  String content = 'base';
  DateTime updated = DateTime.utc(2026, 11, 1, 10);
  final writes = <String>[]; // "PUT content" / "POST upload-version" …
  final feeds = <StreamController<List<int>>>[];
  var seq = 0;

  Map<String, dynamic> get item => {
        'id': 'doc', 'kind': 'file', 'name': 'doc.txt', 'size_bytes': utf8.encode(content).length,
        'updated_at': updated.toIso8601String(), 'mime_type': 'text/plain',
      };

  late final http.Client api = MockClient((req) async {
    const json = {'content-type': 'application/json'};
    final p = req.url.path;
    if (req.method == 'GET' && p == '/api/v1/files') {
      final items = req.url.queryParameters['parent'] == 'root' ? [item] : const [];
      return http.Response(jsonEncode({'data': {'items': items}}), 200, headers: json);
    }
    if (req.method == 'GET' && p == '/api/v1/files/doc/content') return http.Response(content, 200);
    if (req.method == 'GET' && p == '/api/v1/files/doc') return http.Response(jsonEncode({'data': item}), 200, headers: json);
    if (p.startsWith('/api/v1/files/doc') && req.method != 'GET') {
      writes.add('${req.method} ${p.substring('/api/v1/files/doc'.length)}');
      content = req.body;
      updated = DateTime.now().toUtc();
      return http.Response(jsonEncode({'data': item}), 200, headers: json);
    }
    return http.Response('{"error":{"code":"not_found","message":"x"}}', 404, headers: json);
  });

  late final http.Client feed = MockClient.streaming((req, _) async {
    final c = StreamController<List<int>>();
    feeds.add(c);
    return http.StreamedResponse(c.stream, 200);
  });

  /// A change event for doc.txt without touching its content.
  void announce() {
    seq++;
    feeds.last.add(utf8.encode('id: $seq\nevent: file.version_added\ndata: {"seq":$seq,"type":"file.version_added","resource_id":"doc"}\n\n'));
  }

  void editOnDrive(String text, DateTime at) {
    content = text;
    updated = at;
    seq++;
    feeds.last.add(utf8.encode('id: $seq\nevent: file.version_added\ndata: {"seq":$seq,"type":"file.version_added","resource_id":"doc"}\n\n'));
  }
}

Future<(DriveSyncService, Directory, _Drive)> _start(SyncDirection dir, ConflictPolicy conflict) async {
  SharedPreferences.setMockInitialValues({});
  final drive = _Drive();
  final folder = await Directory.systemTemp.createTemp('sync_pol');
  final client = DriveClient(baseUrl: 'https://drive.test', token: 'dk_t', httpClient: drive.api);
  final sync = DriveSyncService(DriveApi(client), 'acct', phone: false, network: _Net(),
      feedFactory: (s) => DriveChangeFeed(client: client, onChange: s.onDriveChangeForTest, onConnected: s.onFeedConnectedForTest,
          loadCursor: () async => null, saveCursor: (_) async {}, newClient: () => drive.feed));
  await sync.setSchedule(periodic: false);
  await sync.setSyncDirection(SyncDirection.twoWay); // first sync: get the file in both places
  await sync.setConflictPolicy(conflict);
  await sync.setFolder(folder.path);
  sync.start();
  await until(() => File('${folder.path}/doc.txt').existsSync() && sync.liveUpdates && !sync.isSyncing);
  await Future<void>.delayed(const Duration(seconds: 3)); // connect check
  await until(() => !sync.isSyncing);
  await sync.setSyncDirection(dir); // the option under test (restarts sync like the UI does)
  await until(() => sync.liveUpdates && !sync.isSyncing);
  await Future<void>.delayed(const Duration(seconds: 3));
  await until(() => !sync.isSyncing);
  return (sync, folder, drive);
}

Future<void> _settle(DriveSyncService s) async {
  await Future<void>.delayed(const Duration(seconds: 4));
  await until(() => !s.isSyncing);
}

void main() {
  group('direction, started by a live Drive event', () {
    for (final d in SyncDirection.values) {
      test('Drive edit with ${d.name}', () async {
        final (sync, folder, drive) = await _start(d, ConflictPolicy.newestWins);
        drive.editOnDrive('from the web', DateTime.now().toUtc().add(const Duration(minutes: 1)));
        await _settle(sync);
        final local = File('${folder.path}/doc.txt').readAsStringSync();
        if (d == SyncDirection.uploadOnly) {
          expect(local, 'base', reason: 'upload only never downloads');
        } else {
          expect(local, 'from the web');
        }
        expect(drive.writes, isEmpty, reason: 'nothing to upload');
        sync.stop();
        await folder.delete(recursive: true);
      });
    }
  });

  group('direction, started by a local change (file watcher)', () {
    for (final d in SyncDirection.values) {
      test('Mac edit with ${d.name}', () async {
        final (sync, folder, drive) = await _start(d, ConflictPolicy.newestWins);
        File('${folder.path}/doc.txt').writeAsStringSync('from the mac, longer');
        await _settle(sync);
        if (d == SyncDirection.downloadOnly) {
          expect(drive.writes, isEmpty, reason: 'download only never uploads');
          expect(drive.content, 'base');
        } else {
          expect(drive.writes, isNotEmpty);
          expect(drive.content, 'from the mac, longer');
        }
        sync.stop();
        await folder.delete(recursive: true);
      });
    }
  });

  group('conflict rule (two-way, changed on both sides, then a live event)', () {
    for (final c in ConflictPolicy.values) {
      test(c.name, () async {
        final (sync, folder, drive) = await _start(SyncDirection.twoWay, c);
        // Both sides change before any sync looks: the Drive copy (an hour
        // ago, so "newest wins" must pick the Mac's), then the Mac copy; the
        // live event and the file watcher fire together → one sync decides.
        drive.content = 'web version';
        drive.updated = DateTime.now().toUtc().subtract(const Duration(hours: 1));
        File('${folder.path}/doc.txt').writeAsStringSync('mac version!!');
        drive.announce();
        await _settle(sync);
        final local = File('${folder.path}/doc.txt').readAsStringSync();
        final copies = folder.listSync().whereType<File>().where((f) => f.path.contains('conflict')).toList();
        switch (c) {
          case ConflictPolicy.serverWins:
            expect(local, 'web version');
            expect(drive.content, 'web version');
            expect(copies, isEmpty, reason: 'Drive wins cleanly: the Mac edit is replaced, no conflict-copy file');
          case ConflictPolicy.localWins:
            expect(local, 'mac version!!');
            expect(drive.content, 'mac version!!');
            expect(copies, isEmpty, reason: 'the Drive\'s content stays in version history, no conflict-copy file');
          case ConflictPolicy.newestWins:
            expect(local, 'mac version!!', reason: 'the Mac edit is newer');
            expect(drive.content, 'mac version!!');
            expect(copies, isEmpty);
        }
        sync.stop();
        await folder.delete(recursive: true);
      });
    }
  });
}
