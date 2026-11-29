// Sync driven by the Drive's change feed: a change on the Drive syncs within
// seconds, a change during a sync queues exactly one more, no change means no
// re-scan (the old 30 s full walk), and a feed that can't connect falls back to
// polling on every tick.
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

Future<void> until(bool Function() ok, {Duration max = const Duration(seconds: 8)}) async {
  final end = DateTime.now().add(max);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A fake Drive: a flat My Drive whose listing the test edits, an optional
/// delay on listings (a slow sync), and a change feed the test pushes into.
class FakeDrive {
  final files = <String, String>{}; // name -> content
  var listCalls = 0;
  Duration listDelay = Duration.zero;
  final feedStreams = <StreamController<List<int>>>[];
  var feedStatus = 200;
  var feedCalls = 0;
  var seq = 0;

  late final http.Client api = MockClient((req) async {
    const json = {'content-type': 'application/json'};
    if (req.method == 'GET' && req.url.path == '/api/v1/files') {
      listCalls++;
      if (listDelay > Duration.zero) await Future<void>.delayed(listDelay);
      final items = req.url.queryParameters['parent'] == 'root'
          ? [
              for (final e in files.entries)
                {'id': 'id-${e.key}', 'kind': 'file', 'name': e.key, 'size_bytes': e.value.length, 'updated_at': '2026-11-28T10:00:00Z'}
            ]
          : const [];
      return http.Response(jsonEncode({'data': {'items': items}}), 200, headers: json);
    }
    if (req.method == 'GET' && req.url.path.startsWith('/api/v1/files/id-') && req.url.path.endsWith('/content')) {
      final name = req.url.pathSegments[3].substring(3);
      return http.Response(files[name] ?? '', 200);
    }
    return http.Response('{"error":{"code":"not_found","message":"x"}}', 404, headers: json);
  });

  late final http.Client feed = MockClient.streaming((req, _) async {
    feedCalls++;
    if (feedStatus != 200) return http.StreamedResponse(const Stream.empty(), feedStatus);
    final c = StreamController<List<int>>();
    feedStreams.add(c);
    return http.StreamedResponse(c.stream, 200, headers: {'content-type': 'text/event-stream'});
  });

  /// Adds a file on the "Drive" and announces it on the feed.
  void addAndAnnounce(String name, String content, {String type = 'file.created'}) {
    files[name] = content;
    seq++;
    feedStreams.last.add(utf8.encode(
        'id: $seq\nevent: $type\ndata: ${jsonEncode({'seq': seq, 'type': type, 'resource_id': 'id-$name'})}\n\n'));
  }
}

/// Network changes the test can fire (the real plugin needs a running app).
class FakeNetwork extends SyncNetwork {
  final changes = StreamController<bool>.broadcast();
  @override
  Future<bool> mobileDataOnly() async => false;
  @override
  Stream<bool> get mobileDataOnlyChanges => changes.stream;
}

Future<(DriveSyncService, Directory, FakeDrive)> setUpSync({
  FakeNetwork? network,
  Duration tick = const Duration(seconds: 30),
  Duration safety = const Duration(minutes: 15),
  int feedStatus = 200,
}) async {
  SharedPreferences.setMockInitialValues({});
  final drive = FakeDrive()..feedStatus = feedStatus;
  final dir = await Directory.systemTemp.createTemp('sync_live');
  final client = DriveClient(baseUrl: 'https://drive.test', token: 'dk_test', httpClient: drive.api);
  final sync = DriveSyncService(
    DriveApi(client),
    'acct',
    phone: false,
    network: network ?? FakeNetwork(),
    tickEvery: tick,
    safetyScanEvery: safety,
    feedFactory: (s) => DriveChangeFeed(
      client: client,
      onChange: s.onDriveChangeForTest,
      onConnected: s.onFeedConnectedForTest,
      loadCursor: () async => null,
      saveCursor: (_) async {},
      newClient: () => drive.feed,
      backoff: const [Duration(milliseconds: 50)],
    ),
  );
  await sync.setSchedule(periodic: false);
  await sync.setFolder(dir.path);
  return (sync, dir, drive);
}

void main() {
  test('a Drive change syncs within seconds; no change, no re-scan', () async {
    final (sync, dir, drive) = await setUpSync();
    drive.files['first.txt'] = 'one';
    sync.start();
    await until(() => File('${dir.path}/first.txt').existsSync() && !sync.isSyncing);
    await until(() => sync.liveUpdates);
    expect(sync.log.any((l) => l.startsWith('live updates on')), isTrue);
    // The connect itself queues one check; let it run.
    await Future<void>.delayed(const Duration(seconds: 3));
    final calls = drive.listCalls;

    // Quiet Drive: nothing re-reads the tree.
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(drive.listCalls, calls, reason: 'no full walk without a change');

    // A file added on the Drive arrives within seconds.
    final t0 = DateTime.now();
    drive.addAndAnnounce('second.txt', 'two');
    await until(() => File('${dir.path}/second.txt').existsSync());
    expect(DateTime.now().difference(t0), lessThan(const Duration(seconds: 5)));
    expect(File('${dir.path}/second.txt').readAsStringSync(), 'two');

    // Irrelevant events (comments, presence) don't trigger a sync.
    await until(() => !sync.isSyncing);
    await Future<void>.delayed(const Duration(seconds: 3));
    final calls2 = drive.listCalls;
    drive.seq++;
    drive.feedStreams.last.add(utf8.encode('id: ${drive.seq}\nevent: comment.created\ndata: {}\n\n'));
    drive.feedStreams.last.add(utf8.encode(': ping\n\n'));
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(drive.listCalls, calls2);

    sync.stop();
    await dir.delete(recursive: true);
  });

  test('a change during a running sync queues one more sync', () async {
    final (sync, dir, drive) = await setUpSync();
    sync.start();
    await until(() => sync.liveUpdates && !sync.isSyncing);
    await Future<void>.delayed(const Duration(seconds: 3)); // settle the connect check
    drive.listDelay = const Duration(milliseconds: 1500); // slow listings
    drive.addAndAnnounce('a.txt', 'A');
    await until(() => sync.isSyncing);
    // While that sync is reading the (old) listing, another file appears.
    drive.addAndAnnounce('b.txt', 'B');
    await until(() => File('${dir.path}/a.txt').existsSync() && File('${dir.path}/b.txt').existsSync(),
        max: const Duration(seconds: 15));
    // Many events during one sync → still converges (no endless loop).
    for (var i = 0; i < 20; i++) {
      drive.addAndAnnounce('many$i.txt', '$i');
    }
    await until(() => File('${dir.path}/many19.txt').existsSync(), max: const Duration(seconds: 20));
    drive.listDelay = Duration.zero;
    await until(() => !sync.isSyncing);
    await Future<void>.delayed(const Duration(seconds: 4));
    final calls = drive.listCalls;
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(drive.listCalls, calls, reason: 'settles: no more syncs once the changes are in');
    sync.stop();
    await dir.delete(recursive: true);
  });

  test('feed unavailable → polls on every tick, as before', () async {
    final (sync, dir, drive) = await setUpSync(tick: const Duration(milliseconds: 400), feedStatus: 503);
    sync.start();
    await until(() => !sync.isSyncing && sync.lastSync != null);
    drive.files['polled.txt'] = 'p'; // no feed event: only polling can find it
    await until(() => File('${dir.path}/polled.txt').existsSync(), max: const Duration(seconds: 5));
    expect(sync.liveUpdates, isFalse);
    expect(drive.feedCalls, greaterThan(1), reason: 'keeps trying to connect');
    sync.stop();
    await dir.delete(recursive: true);
  });

  test('feed up → ticks only run the safety scan when the last sync is old', () async {
    final (sync, dir, drive) = await setUpSync(tick: const Duration(milliseconds: 300), safety: const Duration(seconds: 3));
    sync.start();
    await until(() => sync.liveUpdates && !sync.isSyncing);
    await Future<void>.delayed(const Duration(milliseconds: 2500)); // connect check done
    final calls = drive.listCalls;
    drive.files['silent.txt'] = 's'; // changed without an event (missed)
    await Future<void>.delayed(const Duration(milliseconds: 600)); // two ticks: no scan yet
    expect(drive.listCalls, calls);
    // …but the safety scan (3 s here, 15 min live) still finds it.
    await until(() => File('${dir.path}/silent.txt').existsSync(), max: const Duration(seconds: 6));
    sync.stop();
    await dir.delete(recursive: true);
  });

  test('phone (no file watcher): every tick still checks, even with the feed up', () async {
    SharedPreferences.setMockInitialValues({});
    final drive = FakeDrive();
    final dir = await Directory.systemTemp.createTemp('sync_phone');
    final client = DriveClient(baseUrl: 'https://drive.test', token: 'dk_test', httpClient: drive.api);
    final sync = DriveSyncService(DriveApi(client), 'acct',
        phone: true, network: FakeNetwork(), tickEvery: const Duration(milliseconds: 400),
        feedFactory: (s) => DriveChangeFeed(client: client, onChange: s.onDriveChangeForTest, onConnected: s.onFeedConnectedForTest,
            loadCursor: () async => null, saveCursor: (_) async {}, newClient: () => drive.feed));
    await sync.setSchedule(periodic: false);
    await sync.setFolder(dir.path);
    sync.start();
    await until(() => sync.liveUpdates && !sync.isSyncing);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    final calls = drive.listCalls;
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(drive.listCalls, greaterThan(calls), reason: 'no watcher on phones: ticks keep checking');
    sync.stop();
    await dir.delete(recursive: true);
  }, skip: Platform.isIOS || Platform.isAndroid ? 'host-only' : null);

  test('a network change reconnects the feed at once and checks', () async {
    final net = FakeNetwork();
    final (sync, dir, drive) = await setUpSync(network: net);
    sync.start();
    await until(() => sync.liveUpdates && !sync.isSyncing);
    await Future<void>.delayed(const Duration(seconds: 3));
    final feedCalls = drive.feedCalls;
    drive.files['while-offline.txt'] = 'w'; // changed while the link was down, no event
    net.changes.add(false); // Wi-Fi back / VPN up
    await until(() => drive.feedCalls > feedCalls);
    await until(() => File('${dir.path}/while-offline.txt').existsSync(), max: const Duration(seconds: 8));
    sync.stop();
    await dir.delete(recursive: true);
  });

  test('stop closes the live connection and nothing syncs after', () async {
    final (sync, dir, drive) = await setUpSync();
    sync.start();
    await until(() => sync.liveUpdates && !sync.isSyncing);
    sync.stop();
    expect(sync.liveUpdates, isFalse);
    expect(sync.log.any((l) => l.startsWith('live updates paused')), isFalse, reason: 'stopping is not a lost connection');
    final calls = drive.listCalls;
    drive.addAndAnnounce('late.txt', 'x');
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(drive.listCalls, calls);
    expect(File('${dir.path}/late.txt').existsSync(), isFalse);
    await dir.delete(recursive: true);
  });

  test('export: header + the saved history (rotated file first), no token', () async {
    SharedPreferences.setMockInitialValues({});
    final drive = FakeDrive()..files['one.txt'] = '1';
    final dir = await Directory.systemTemp.createTemp('sync_export');
    final logs = Directory('${dir.path}/../${dir.path.split('/').last}-logs');
    await logs.create();
    // An older log already over the 2 MB limit: the next write rotates it.
    final big = File('${logs.path}/acct.log');
    await big.writeAsString('${'old line\n' * 260000}OLDEST-MARKER\n');
    final client = DriveClient(baseUrl: 'https://drive.test', token: 'dk_secret_token', httpClient: drive.api);
    final sync = DriveSyncService(DriveApi(client), 'acct',
        phone: false, network: FakeNetwork(), logDir: () async => logs);
    await sync.setSchedule(periodic: true, intervalSeconds: 3600);
    await sync.setFolder(dir.path);
    sync.start();
    await until(() => File('${dir.path}/one.txt').existsSync() && !sync.isSyncing);
    final text = await sync.exportLog();
    expect(text, startsWith('Posta Drive sync log — exported '));
    expect(text, contains('Sync folder: ${dir.path}'));
    expect(text, contains('Server: https://drive.test'));
    expect(text, contains('every 3600s'));
    expect(text, contains('OLDEST-MARKER'));
    expect(text.indexOf('OLDEST-MARKER'), lessThan(text.indexOf('download one.txt')), reason: 'oldest first');
    expect(RegExp(r'\d{4}-\d\d-\d\d \d\d:\d\d:\d\d  download one\.txt').hasMatch(text), isTrue);
    expect(text, isNot(contains('dk_secret_token')));
    expect(File('${logs.path}/acct.log.1').existsSync(), isTrue, reason: 'rotated');
    expect(File('${logs.path}/acct.log').lengthSync(), lessThan(100000));
    sync.stop();
    await logs.delete(recursive: true);
    await dir.delete(recursive: true);
  });

  test('periodic mode keeps its own timer and opens no live connection', () async {
    final (sync, dir, drive) = await setUpSync();
    await sync.setSchedule(periodic: true, intervalSeconds: 3600);
    sync.start();
    await until(() => !sync.isSyncing && sync.lastSync != null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(drive.feedCalls, 0);
    sync.stop();
    await dir.delete(recursive: true);
  });
}
