// drive_change_feed.dart — the Drive's live change feed (GET
// /api/v1/changes/stream, server-sent events), so the sync hears about a file
// added, edited, renamed, moved or deleted on the Drive within seconds instead
// of re-reading the whole folder tree every 30 seconds.
//
// The server sends `id: <seq>`, `event: <type>`, `data: <json>` blocks, a
// ": ping" comment every 25 s, and only events the caller may see. On
// reconnect we send the last seq we saw (Last-Event-ID + ?since=) and the
// server replays what we missed. The feed only *triggers* syncs; the sync
// itself still compares both trees, so a missed or extra event can never make
// it do the wrong thing — at worst a sync runs late (safety scan) or for
// nothing.

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'drive_client.dart';
import 'http_client.dart';

/// One event from the feed.
class DriveFeedEvent {
  final int seq;
  final String type; // e.g. file.created, folder.created, file.moved.webdav
  final String resourceId;
  final String actorUserId;
  const DriveFeedEvent({required this.seq, required this.type, this.resourceId = '', this.actorUserId = ''});
}

/// Event types that can change what a sync folder should contain. Others
/// (comments, presence, sharing settings, locks, classification…) don't touch
/// file names, places or contents. A ".webdav" suffix is the same change made
/// through a mapped drive.
const _contentChangeTypes = {
  'file.created', 'file.updated', 'file.version_added', 'file.version_restored',
  'file.renamed', 'file.moved', 'file.copied', 'file.imported',
  'file.deleted', 'file.restored', 'file.purged', 'file.ownership_transferred',
  'folder.created', 'folder.copied',
  'permission.granted', 'permission.revoked', // items appearing / disappearing
};

bool changeAffectsSync(String type) {
  final t = type.endsWith('.webdav') ? type.substring(0, type.length - '.webdav'.length) : type;
  return _contentChangeTypes.contains(t);
}

/// Keeps one live connection to the change feed, reconnecting with backoff.
class DriveChangeFeed {
  final DriveClient client;

  /// Called for every event that can change sync contents.
  final void Function(DriveFeedEvent change) onChange;

  /// Called when the connection comes up (true) or goes down (false).
  final void Function(bool connected)? onConnected;

  /// Where the last seen seq is kept between runs (null = start fresh).
  final Future<int?> Function() loadCursor;
  final Future<void> Function(int seq) saveCursor;

  /// Makes the HTTP client for one connection (tests inject a fake). Each
  /// connection gets its own client so closing it aborts that request.
  final http.Client Function() newClient;

  /// No bytes for this long (the server pings every 25 s) = the connection is
  /// dead even if the socket hasn't noticed: drop it and reconnect.
  final Duration idleTimeout;

  /// Waits between reconnect attempts; the last one repeats.
  final List<Duration> backoff;

  /// A connection that stayed up at least this long resets the backoff.
  final Duration stableAfter;

  DriveChangeFeed({
    required this.client,
    required this.onChange,
    required this.loadCursor,
    required this.saveCursor,
    this.onConnected,
    http.Client Function()? newClient,
    this.idleTimeout = const Duration(seconds: 70),
    this.backoff = const [
      Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 5),
      Duration(seconds: 10), Duration(seconds: 30), Duration(seconds: 60),
    ],
    this.stableAfter = const Duration(seconds: 60),
  }) : newClient = newClient ?? newDriveHttpClient;

  bool _running = false;
  bool _connected = false;
  int? _cursor;
  http.Client? _http;
  Completer<void>? _sleep;
  Timer? _sleepTimer;
  int _attempt = 0;
  String _lastProblem = '';

  bool get isRunning => _running;
  bool get isConnected => _connected;

  /// Why the last connection failed or ended ('' when none), for the sync log.
  String get lastProblem => _lastProblem;

  /// Starts the connect loop (no-op when already running).
  void start() {
    if (_running) return;
    _running = true;
    _attempt = 0;
    unawaited(_loop());
  }

  /// Stops and closes the connection. Safe to call twice.
  void stop() {
    _running = false;
    _setConnected(false);
    _dropConnection();
    _wake();
  }

  /// Drops the current connection (or the wait before the next attempt) and
  /// connects again now — after the network comes back or the computer wakes.
  void reconnectNow() {
    if (!_running) return;
    _attempt = 0;
    _dropConnection();
    _wake();
  }

  /// Ends the current connection: cancels the stream we're reading (so the
  /// loop moves on even if the socket hasn't noticed anything) and closes its
  /// client.
  void _dropConnection() {
    final cancel = _cancelRead;
    _cancelRead = null;
    cancel?.call();
    _http?.close();
    _http = null;
  }

  void Function()? _cancelRead;

  void _wake() {
    _sleepTimer?.cancel();
    final s = _sleep;
    _sleep = null;
    if (s != null && !s.isCompleted) s.complete();
  }

  Future<void> _pause(Duration d) {
    final c = Completer<void>();
    _sleep = c;
    _sleepTimer = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future;
  }

  void _setConnected(bool v) {
    if (_connected == v) return;
    _connected = v;
    onConnected?.call(v);
  }

  Future<void> _loop() async {
    try {
      _cursor ??= await loadCursor();
    } catch (_) {}
    while (_running) {
      final started = DateTime.now();
      try {
        await _connectOnce();
        _lastProblem = 'the Drive closed the live connection';
      } catch (e) {
        _lastProblem = _describe(e);
      }
      _setConnected(false);
      if (!_running) break;
      if (DateTime.now().difference(started) >= stableAfter) _attempt = 0;
      final wait = backoff[_attempt < backoff.length ? _attempt : backoff.length - 1];
      _attempt++;
      await _pause(wait);
    }
  }

  String _describe(Object e) {
    if (e is _FeedHttpError) return 'live connection refused (HTTP ${e.status})';
    if (e is TimeoutException) return 'live connection went quiet';
    return 'live connection failed: $e';
  }

  Future<void> _connectOnce() async {
    final c = newClient();
    _http = c;
    try {
      final q = _cursor != null && _cursor! > 0 ? {'since': '$_cursor'} : null;
      final uri = Uri.parse('${client.baseUrl}/api/v1/changes/stream').replace(queryParameters: q);
      final req = http.Request('GET', uri)
        ..headers['Authorization'] = 'Bearer ${client.token}'
        ..headers['Accept'] = 'text/event-stream'
        ..headers['Cache-Control'] = 'no-cache';
      if (_cursor != null && _cursor! > 0) req.headers['Last-Event-ID'] = '$_cursor';
      final res = await c.send(req).timeout(const Duration(seconds: 30));
      if (res.statusCode != 200) {
        unawaited(res.stream.drain<void>().catchError((_) {}));
        if (res.statusCode == 401) client.onUnauthorized?.call();
        throw _FeedHttpError(res.statusCode);
      }
      _setConnected(true);
      await _read(res.stream);
    } finally {
      c.close();
      if (identical(_http, c)) _http = null;
    }
  }

  Future<void> _read(Stream<List<int>> body) {
    int? id;
    String? event;
    final data = StringBuffer();
    var hasData = false;
    final done = Completer<void>();
    late final StreamSubscription<String> sub;
    late final void Function() cancel;
    void finish([Object? error]) {
      if (identical(_cancelRead, cancel)) _cancelRead = null;
      if (done.isCompleted) return;
      error == null ? done.complete() : done.completeError(error);
    }

    sub = body.timeout(idleTimeout).transform(utf8.decoder).transform(const LineSplitter()).listen(
      (line) {
        if (!_running) {
          unawaited(sub.cancel());
          finish();
          return;
        }
        if (line.isEmpty) {
          // End of one event block.
          if (event != null || hasData) _dispatch(id, event ?? 'message', hasData ? data.toString() : '');
          id = null;
          event = null;
          data.clear();
          hasData = false;
          return;
        }
        if (line.startsWith(':')) return; // ": ping" heartbeat / comment
        final i = line.indexOf(':');
        final field = i < 0 ? line : line.substring(0, i);
        var value = i < 0 ? '' : line.substring(i + 1);
        if (value.startsWith(' ')) value = value.substring(1);
        switch (field) {
          case 'id':
            id = int.tryParse(value);
          case 'event':
            event = value;
          case 'data':
            if (hasData) data.write('\n');
            data.write(value);
            hasData = true;
        }
      },
      onError: (Object e) {
        unawaited(sub.cancel());
        finish(e);
      },
      onDone: finish,
      cancelOnError: true,
    );
    cancel = () {
      unawaited(sub.cancel());
      finish();
    };
    _cancelRead = cancel;
    return done.future;
  }

  void _dispatch(int? id, String event, String data) {
    var type = event;
    var resourceId = '';
    var actor = '';
    var seq = id ?? 0;
    if (data.isNotEmpty) {
      try {
        final j = jsonDecode(data);
        if (j is Map) {
          type = (j['type'] as String?) ?? type;
          resourceId = (j['resource_id'] as String?) ?? '';
          actor = (j['actor_user_id'] as String?) ?? '';
          if (seq == 0 && j['seq'] is int) seq = j['seq'] as int;
        }
      } catch (_) {/* keep what the event line said */}
    }
    if (seq > (_cursor ?? 0)) {
      _cursor = seq;
      unawaited(saveCursor(seq).catchError((_) {}));
    }
    if (changeAffectsSync(type)) {
      onChange(DriveFeedEvent(seq: seq, type: type, resourceId: resourceId, actorUserId: actor));
    }
  }
}

class _FeedHttpError implements Exception {
  final int status;
  _FeedHttpError(this.status);
  @override
  String toString() => 'HTTP $status';
}
