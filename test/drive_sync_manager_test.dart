// Multi-folder sync (DriveSyncManager): each added folder backs up to its OWN
// remote folder under Computers/<device>, overlapping folders are refused, and
// the whole-Drive mirror ignores the backup area — so nothing is duplicated.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloudspace_app/services/drive/drive_api.dart';
import 'package:cloudspace_app/services/drive/drive_change_feed.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:cloudspace_app/services/drive/drive_sync_manager.dart';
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

class FakeNetwork extends SyncNetwork {
  final changes = StreamController<bool>.broadcast();
  @override
  Future<bool> mobileDataOnly() async => false;
  @override
  Stream<bool> get mobileDataOnlyChanges => changes.stream;
}

/// A tiny in-memory Drive: a tree of folders/files the test can seed and that
/// createFolder extends. parent `null` = root.
class FakeDrive {
  // id -> {name, parent, isDir, content}
  final nodes = <String, _Node>{};
  var _next = 1;
  var createCalls = 0;

  String seedFolder(String name, {String? parent}) {
    final id = 'f${_next++}';
    nodes[id] = _Node(name, parent, true, '');
    return id;
  }

  String seedFile(String name, String content, {String? parent}) {
    final id = 'd${_next++}';
    nodes[id] = _Node(name, parent, false, content);
    return id;
  }

  List<String> childNames(String? parent) =>
      nodes.entries.where((e) => e.value.parent == parent).map((e) => e.value.name).toList();

  late final http.Client client = MockClient((req) async {
    const json = {'content-type': 'application/json'};
    if (req.method == 'GET' && req.url.path == '/api/v1/files') {
      final p = req.url.queryParameters['parent'];
      final parent = (p == null || p == 'root') ? null : p;
      final items = [
        for (final e in nodes.entries)
          if (e.value.parent == parent)
            {
              'id': e.key,
              'kind': e.value.isDir ? 'folder' : 'file',
              'name': e.value.name,
              'size_bytes': e.value.content.length,
              'updated_at': '2026-11-28T10:00:00Z',
            }
      ];
      return http.Response(jsonEncode({'data': {'items': items}}), 200, headers: json);
    }
    if (req.method == 'GET' && req.url.path.endsWith('/content')) {
      final id = req.url.pathSegments[3];
      return http.Response(nodes[id]?.content ?? '', 200);
    }
    if (req.method == 'POST' && req.url.path == '/api/v1/folders') {
      createCalls++;
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      final id = 'f${_next++}';
      nodes[id] = _Node(body['name'] as String, body['parent_id'] as String?, true, '');
      return http.Response(
          jsonEncode({'id': id, 'kind': 'folder', 'name': body['name'], if (body['parent_id'] != null) 'parent_id': body['parent_id']}),
          200,
          headers: json);
    }
    return http.Response('{"error":{"code":"nf","message":"x"}}', 404, headers: json);
  });
}

class _Node {
  final String name;
  final String? parent;
  final bool isDir;
  final String content;
  _Node(this.name, this.parent, this.isDir, this.content);
}

/// A feed that connects but never emits, so start() creates no churn.
DriveChangeFeed _quietFeed(DriveSyncService s, http.Client feedClient) => DriveChangeFeed(
      client: DriveClient(baseUrl: 'https://drive.test', token: 'dk_test', httpClient: feedClient),
      onChange: s.onDriveChangeForTest,
      onConnected: s.onFeedConnectedForTest,
      loadCursor: () async => null,
      saveCursor: (_) async {},
      newClient: () => MockClient.streaming((req, _) async {
        final c = StreamController<List<int>>();
        return http.StreamedResponse(c.stream, 200, headers: {'content-type': 'text/event-stream'});
      }),
      backoff: const [Duration(hours: 1)],
    );

DriveSyncManager _manager(FakeDrive drive) {
  final api = DriveApi(DriveClient(baseUrl: 'https://drive.test', token: 'dk_test', httpClient: drive.client));
  return DriveSyncManager(
    api,
    'acct',
    deviceName: () async => 'TestPC',
    factory: (slot) => DriveSyncService(
      api,
      'acct',
      slotId: slot,
      phone: true, // no desktop watcher
      network: FakeNetwork(),
      tickEvery: const Duration(hours: 1),
      feedFactory: (s) => _quietFeed(s, drive.client),
    ),
  );
}

Future<Directory> _tempDir(String name) => Directory.systemTemp.createTemp('mgr_$name');

void main() {
  group('overlap guard (no duplicate data)', () {
    late DriveSyncManager mgr;
    late FakeDrive drive;
    late Directory work;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      drive = FakeDrive();
      mgr = _manager(drive);
      await mgr.init();
      work = await _tempDir('work');
    });
    tearDown(() => mgr.dispose());

    test('adds a disjoint folder; it backs up under Computers/<device>/<name>', () async {
      final a = await _tempDir('A');
      final err = await mgr.addFolder(a.path);
      expect(err, isNull);
      expect(mgr.backupFolders, hasLength(1));
      final s = mgr.backupFolders.single;
      expect(s.syncFolder, a.path);
      // Remote tree: Computers / TestPC / <basename>
      expect(drive.childNames(null), contains('Computers'));
      final computers = drive.nodes.entries.firstWhere((e) => e.value.name == 'Computers').key;
      expect(drive.childNames(computers), contains('TestPC'));
      final device = drive.nodes.entries.firstWhere((e) => e.value.name == 'TestPC').key;
      expect(drive.childNames(device), contains(a.path.split(Platform.pathSeparator).last));
      // The pairing points at that remote folder.
      expect(s.remoteParentId, isNotNull);
      // The mirror now reserves the backup area.
      expect(mgr.primary, isNotNull);
    });

    test('rejects the exact same folder twice', () async {
      expect(await mgr.addFolder(work.path), isNull);
      final err = await mgr.addFolder(work.path);
      expect(err, isNotNull);
      expect(err, contains('already syncing'));
      expect(mgr.backupFolders, hasLength(1)); // not added
    });

    test('rejects a folder nested inside one already syncing', () async {
      expect(await mgr.addFolder(work.path), isNull);
      final child = Directory('${work.path}${Platform.pathSeparator}inner')..createSync();
      final err = await mgr.addFolder(child.path);
      expect(err, isNotNull);
      expect(mgr.backupFolders, hasLength(1));
    });

    test('rejects a folder that contains one already syncing', () async {
      final child = Directory('${work.path}${Platform.pathSeparator}inner')..createSync();
      expect(await mgr.addFolder(child.path), isNull);
      final err = await mgr.addFolder(work.path); // parent of an existing pair
      expect(err, isNotNull);
      expect(mgr.backupFolders, hasLength(1));
    });

    test('two folders sharing a basename get distinct remote destinations', () async {
      final a = Directory('${work.path}${Platform.pathSeparator}one${Platform.pathSeparator}data')..createSync(recursive: true);
      final b = Directory('${work.path}${Platform.pathSeparator}two${Platform.pathSeparator}data')..createSync(recursive: true);
      expect(await mgr.addFolder(a.path), isNull);
      expect(await mgr.addFolder(b.path), isNull);
      final ids = mgr.backupFolders.map((s) => s.remoteParentId).toSet();
      expect(ids, hasLength(2), reason: 'each backup folder must have its own remote home');
    });
  });

  group('persistence + removal', () {
    test('added folders survive a restart (new manager, same prefs)', () async {
      SharedPreferences.setMockInitialValues({});
      final drive = FakeDrive();
      final a = await _tempDir('persistA');
      final mgr1 = _manager(drive);
      await mgr1.init();
      expect(await mgr1.addFolder(a.path), isNull);
      expect(mgr1.backupFolders, hasLength(1));
      mgr1.dispose();

      final mgr2 = _manager(drive);
      await mgr2.init();
      expect(mgr2.backupFolders, hasLength(1));
      expect(mgr2.backupFolders.single.syncFolder, a.path);
      mgr2.dispose();
    });

    test('removeFolder stops it, forgets config, and frees the slot', () async {
      SharedPreferences.setMockInitialValues({});
      final drive = FakeDrive();
      final a = await _tempDir('rmA');
      final mgr = _manager(drive);
      await mgr.init();
      await mgr.addFolder(a.path);
      final s = mgr.backupFolders.single;
      await mgr.removeFolder(s);
      expect(mgr.backupFolders, isEmpty);
      expect(s.syncFolder, isNull);
      expect(s.isEnabled, isFalse);

      // The slot list is cleared, so a fresh manager sees no backup folders.
      final mgr2 = _manager(drive);
      await mgr2.init();
      expect(mgr2.backupFolders, isEmpty);
      // …but the mirror still ignores the backup area, so files left behind in
      // "Computers" are never re-absorbed into the whole-Drive mirror.
      expect(mgr2.primary.reservedTopFolder, kBackupTopFolder);
      mgr2.dispose();
      mgr.dispose();
    });

    test('adding a backup makes the mirror reserve the Computers area', () async {
      SharedPreferences.setMockInitialValues({});
      final drive = FakeDrive();
      final a = await _tempDir('resv');
      final mgr = _manager(drive);
      await mgr.init();
      expect(mgr.primary.reservedTopFolder, isNull); // nothing reserved before
      await mgr.addFolder(a.path);
      expect(mgr.primary.reservedTopFolder, kBackupTopFolder);
      mgr.dispose();
    });
  });

  group('mirror ignores the backup area', () {
    test('a root sync with the backup folder reserved never pulls it down', () async {
      SharedPreferences.setMockInitialValues({});
      final drive = FakeDrive();
      // Drive root: a normal file + a "Computers" backup area with a file inside.
      drive.seedFile('doc.txt', 'hello', parent: null);
      final computers = drive.seedFolder('Computers', parent: null);
      final device = drive.seedFolder('TestPC', parent: computers);
      drive.seedFile('backed-up.txt', 'secret', parent: device);

      final dir = await Directory.systemTemp.createTemp('mirror');
      final api = DriveApi(DriveClient(baseUrl: 'https://drive.test', token: 'dk_test', httpClient: drive.client));
      final sync = DriveSyncService(
        api, 'acct',
        phone: false,
        network: FakeNetwork(),
        tickEvery: const Duration(hours: 1),
        feedFactory: (s) => _quietFeed(s, drive.client),
      );
      sync.setReservedTopFolder('Computers');
      await sync.setFolder(dir.path); // root mirror (remoteParent null)
      sync.start();

      await until(() => File('${dir.path}/doc.txt').existsSync());
      await until(() => !sync.isSyncing);
      // The backup area must NOT have been mirrored into the local folder.
      expect(Directory('${dir.path}/Computers').existsSync(), isFalse,
          reason: 'the Computers backup area must stay out of the whole-Drive mirror');
      expect(File('${dir.path}/doc.txt').readAsStringSync(), 'hello');
      sync.dispose();
    });
  });
}
