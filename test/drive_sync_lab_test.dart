// End-to-end: the real sync service against a real Drive server (the local
// security-campaign lab), live updates over the real change feed.
//
// Skipped unless LIVESYNC_URL and LIVESYNC_TOKEN are set, e.g.
//   LIVESYNC_URL=http://127.0.0.1:3122 LIVESYNC_TOKEN=$(cat …/token.txt) \
//   LIVESYNC_RESTART="…/stack.sh stop-api; …/stack.sh start-api" \
//   flutter test test/drive_sync_lab_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloudspace_app/services/drive/drive_api.dart';
import 'package:cloudspace_app/services/drive/drive_change_feed.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:cloudspace_app/services/drive/drive_sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

final _url = Platform.environment['LIVESYNC_URL'];
final _token = Platform.environment['LIVESYNC_TOKEN'];
final _restart = Platform.environment['LIVESYNC_RESTART'];

Future<Duration> until(bool Function() ok, {Duration max = const Duration(seconds: 15)}) async {
  final start = DateTime.now();
  final end = start.add(max);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met within $max');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return DateTime.now().difference(start);
}

class _Net extends SyncNetwork {
  @override
  Future<bool> mobileDataOnly() async => false;
  @override
  Stream<bool> get mobileDataOnlyChanges => const Stream.empty();
}

/// Counts the folder-listing requests the sync makes (= tree walks).
class _CountingClient extends http.BaseClient {
  final http.Client inner = http.Client();
  int listings = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest r) {
    if (r.method == 'GET' && r.url.path == '/api/v1/files') listings++;
    return inner.send(r);
  }
}

void main() {
  final skip = (_url == null || _token == null) ? 'set LIVESYNC_URL and LIVESYNC_TOKEN to run against the lab' : null;

  test('live sync against a real Drive', () async {
    SharedPreferences.setMockInitialValues({});
    final counting = _CountingClient();
    final client = DriveClient(baseUrl: _url!, token: _token!, httpClient: counting);
    final api = DriveApi(client);
    // A fresh top folder for this run, synced as the sync root.
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final root = await api.createFolder('livesync-$stamp');
    final dir = await Directory.systemTemp.createTemp('livesync');
    final timings = <String, Duration>{};

    final sync = DriveSyncService(api, 'lab', phone: false, network: _Net(),
        feedFactory: (s) => DriveChangeFeed(
              client: client,
              onChange: s.onDriveChangeForTest,
              onConnected: s.onFeedConnectedForTest,
              loadCursor: () async => null,
              saveCursor: (_) async {},
            ));
    await sync.setSchedule(periodic: false);
    await sync.setFolder(dir.path, remoteParentId: root.id);
    sync.start();
    await until(() => sync.liveUpdates && !sync.isSyncing && sync.lastSync != null);
    await Future<void>.delayed(const Duration(seconds: 4)); // the connect check

    Future<String> upload(String name, String content, {String? parent}) async {
      final req = http.MultipartRequest('POST', Uri.parse('$_url/api/v1/files'))
        ..headers['Authorization'] = 'Bearer $_token'
        ..fields['parent_id'] = parent ?? root.id
        ..files.add(http.MultipartFile.fromString('file', content, filename: name));
      final res = await http.Response.fromStream(await req.send());
      expect(res.statusCode, 201, reason: res.body);
      return ((jsonDecode(res.body) as Map)['data'] as Map)['id'] as String;
    }

    // 1. Added on the Drive.
    final id = await upload('from-web.txt', 'v1');
    timings['new file'] = await until(() => File('${dir.path}/from-web.txt').existsSync());

    // 2. Edited on the Drive (new version).
    await until(() => !sync.isSyncing);
    final put = http.MultipartRequest('POST', Uri.parse('$_url/api/v1/files/$id/upload-version'))
      ..headers['Authorization'] = 'Bearer $_token'
      ..files.add(http.MultipartFile.fromString('file', 'version two', filename: 'from-web.txt'));
    final pr = await http.Response.fromStream(await put.send());
    expect(pr.statusCode, inInclusiveRange(200, 201), reason: pr.body);
    timings['edit'] = await until(() => File('${dir.path}/from-web.txt').readAsStringSync() == 'version two');

    // 3. Renamed on the Drive.
    await until(() => !sync.isSyncing);
    await client.patch('/api/v1/files/$id', body: {'name': 'renamed.txt'});
    timings['rename'] = await until(
        () => File('${dir.path}/renamed.txt').existsSync() && !File('${dir.path}/from-web.txt').existsSync());

    // 4. A new folder with a file inside, on the Drive.
    await until(() => !sync.isSyncing);
    final sub = await api.createFolder('Sub folder', parentId: root.id);
    await upload('inside.txt', 'in', parent: sub.id);
    timings['folder + file'] = await until(() => File('${dir.path}/Sub folder/inside.txt').existsSync());

    // 5. Deleted on the Drive.
    await until(() => !sync.isSyncing);
    await client.delete('/api/v1/files/$id');
    timings['delete'] = await until(() => !File('${dir.path}/renamed.txt').existsSync());

    // 6. Quiet: no tree walk while nothing changes.
    await until(() => !sync.isSyncing);
    await Future<void>.delayed(const Duration(seconds: 4));
    final before = counting.listings;
    await Future<void>.delayed(const Duration(seconds: 40)); // longer than the old 30 s walk
    expect(counting.listings, before, reason: 'no walk while the Drive is quiet');

    // 7. Server restart: the app reconnects and a change made right after
    //    still arrives live.
    if (_restart != null) {
      final r = await Process.run('/bin/bash', ['-c', _restart!]);
      expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      await until(() => sync.liveUpdates, max: const Duration(seconds: 30));
      await until(() => !sync.isSyncing);
      await upload('after-restart.txt', 'r');
      timings['after restart'] = await until(() => File('${dir.path}/after-restart.txt').existsSync());
      expect(sync.log.any((l) => l.startsWith('live updates paused')), isTrue);
    }

    // 8. Local change still goes up (file watcher path unchanged).
    File('${dir.path}/from-mac.txt').writeAsStringSync('mac');
    await until(() => sync.log.any((l) => l.contains('upload (new file) from-mac.txt')));

    sync.stop();
    // ignore: avoid_print
    print('LIVESYNC timings: ${timings.map((k, v) => MapEntry(k, '${v.inMilliseconds} ms'))}');
    for (final t in timings.values) {
      expect(t, lessThan(const Duration(seconds: 6)));
    }
    await client.delete('/api/v1/files/${root.id}');
    await dir.delete(recursive: true);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 4)));
}
