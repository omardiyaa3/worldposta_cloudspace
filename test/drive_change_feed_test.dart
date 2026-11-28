// The Drive change feed: parses server-sent events, keeps the last seq,
// resumes from it, reconnects with backoff, and gives up on a silent socket.
import 'dart:async';
import 'dart:convert';

import 'package:cloudspace_app/services/drive/drive_change_feed.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

String ev(int seq, String type, {String id = 'f1'}) =>
    'id: $seq\nevent: $type\ndata: ${jsonEncode({'seq': seq, 'type': type, 'resource_id': id, 'actor_user_id': 'u1'})}\n\n';

Future<void> until(bool Function() ok, {Duration max = const Duration(seconds: 5)}) async {
  final end = DateTime.now().add(max);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  test('which event types trigger a sync', () {
    for (final t in ['file.created', 'file.updated', 'file.version_added', 'file.renamed', 'file.moved',
        'file.deleted', 'file.restored', 'file.purged', 'folder.created', 'file.moved.webdav',
        'folder.created.webdav', 'file.deleted.webdav', 'permission.granted', 'permission.revoked']) {
      expect(changeAffectsSync(t), isTrue, reason: t);
    }
    for (final t in ['comment.created', 'presence.joined', 'share.created', 'file.locked', 'file.unlocked',
        'file.classified', 'access_request.created', 'file.viewed', 'message']) {
      expect(changeAffectsSync(t), isFalse, reason: t);
    }
  });

  test('parses events, skips pings and other types, saves the highest seq, resumes from it', () async {
    final requests = <http.BaseRequest>[];
    final streams = <StreamController<List<int>>>[];
    final client = MockClient.streaming((req, _) async {
      requests.add(req);
      final c = StreamController<List<int>>();
      streams.add(c);
      return http.StreamedResponse(c.stream, 200, headers: {'content-type': 'text/event-stream'});
    });
    final got = <DriveFeedEvent>[];
    final ups = <bool>[];
    int? saved;
    final feed = DriveChangeFeed(
      client: DriveClient(baseUrl: 'https://drive.test/', token: 'dk_x', httpClient: client),
      onChange: got.add,
      onConnected: ups.add,
      loadCursor: () async => 41,
      saveCursor: (s) async => saved = s,
      newClient: () => client,
      backoff: const [Duration(milliseconds: 20)],
    );
    feed.start();
    await until(() => streams.isNotEmpty);
    final r0 = requests.single;
    expect(r0.url.toString(), 'https://drive.test/api/v1/changes/stream?since=41');
    expect(r0.headers['Authorization'], 'Bearer dk_x');
    expect(r0.headers['Last-Event-ID'], '41');
    expect(r0.headers['Accept'], 'text/event-stream');

    // A ping, a sync-relevant event split across chunks, an irrelevant event,
    // a multi-line data block.
    streams[0].add(utf8.encode(': ping\n\n'));
    final e1 = ev(42, 'file.created', id: 'a');
    streams[0].add(utf8.encode(e1.substring(0, 10)));
    streams[0].add(utf8.encode(e1.substring(10)));
    streams[0].add(utf8.encode(ev(43, 'comment.created')));
    streams[0].add(utf8.encode('id: 44\nevent: folder.created\ndata: {"seq":44,\ndata: "type":"folder.created","resource_id":"b"}\n\n'));
    await until(() => got.length == 2 && saved == 44);
    expect(feed.isConnected, isTrue);
    expect(got.map((e) => '${e.seq} ${e.type} ${e.resourceId}'), ['42 file.created a', '44 folder.created b']);
    expect(got.first.actorUserId, 'u1');

    // The server ends the stream (restart): reconnect from seq 44.
    await streams[0].close();
    await until(() => requests.length == 2);
    expect(requests[1].url.queryParameters['since'], '44');
    expect(requests[1].headers['Last-Event-ID'], '44');
    expect(ups.first, isTrue);
    expect(ups, contains(false));
    feed.stop();
    expect(feed.isRunning, isFalse);
  });

  test('refused connections back off and retry; 401 tells the account', () async {
    var calls = 0;
    var unauthorized = 0;
    final client = MockClient.streaming((req, _) async {
      calls++;
      return http.StreamedResponse(Stream.value(utf8.encode('{}')), calls == 1 ? 401 : 503);
    });
    final feed = DriveChangeFeed(
      client: DriveClient(baseUrl: 'https://drive.test', token: 'dk_x', httpClient: client, onUnauthorized: () => unauthorized++),
      onChange: (_) {},
      loadCursor: () async => null,
      saveCursor: (_) async {},
      newClient: () => client,
      backoff: const [Duration(milliseconds: 10), Duration(milliseconds: 20)],
    );
    feed.start();
    await until(() => calls >= 3);
    feed.stop();
    expect(unauthorized, 1);
    expect(feed.isConnected, isFalse);
    expect(feed.lastProblem, contains('HTTP 503'));
    final n = calls;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(calls, n, reason: 'stopped feed must not reconnect');
  });

  test('first connection without a saved seq asks from the start', () async {
    final requests = <http.BaseRequest>[];
    final client = MockClient.streaming((req, _) async {
      requests.add(req);
      return http.StreamedResponse(const Stream.empty(), 200);
    });
    final feed = DriveChangeFeed(
      client: DriveClient(baseUrl: 'https://drive.test', token: 'dk_x', httpClient: client),
      onChange: (_) {},
      loadCursor: () async => null,
      saveCursor: (_) async {},
      newClient: () => client,
      backoff: const [Duration(seconds: 10)],
    );
    feed.start();
    await until(() => requests.isNotEmpty);
    feed.stop();
    expect(requests.first.url.query, isEmpty);
    expect(requests.first.headers.containsKey('Last-Event-ID'), isFalse);
  });

  test('a connection that goes silent (no pings) is dropped and reopened', () async {
    var calls = 0;
    final client = MockClient.streaming((req, _) async {
      calls++;
      return http.StreamedResponse(StreamController<List<int>>().stream, 200); // never sends
    });
    final feed = DriveChangeFeed(
      client: DriveClient(baseUrl: 'https://drive.test', token: 'dk_x', httpClient: client),
      onChange: (_) {},
      loadCursor: () async => null,
      saveCursor: (_) async {},
      newClient: () => client,
      idleTimeout: const Duration(milliseconds: 100),
      backoff: const [Duration(milliseconds: 10)],
    );
    feed.start();
    await until(() => calls >= 2);
    expect(feed.lastProblem, contains('quiet'));
    feed.stop();
  });

  test('reconnectNow skips the backoff wait', () async {
    var calls = 0;
    final client = MockClient.streaming((req, _) async {
      calls++;
      return http.StreamedResponse(const Stream.empty(), 503);
    });
    final feed = DriveChangeFeed(
      client: DriveClient(baseUrl: 'https://drive.test', token: 'dk_x', httpClient: client),
      onChange: (_) {},
      loadCursor: () async => null,
      saveCursor: (_) async {},
      newClient: () => client,
      backoff: const [Duration(minutes: 5)],
    );
    feed.start();
    await until(() => calls == 1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(calls, 1); // waiting 5 minutes
    feed.reconnectNow();
    await until(() => calls == 2);
    feed.stop();
  });
}
