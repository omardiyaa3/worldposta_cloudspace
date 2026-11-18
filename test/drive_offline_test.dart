import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cloudspace_app/models/drive_file.dart';
import 'package:cloudspace_app/services/drive/drive_api.dart';
import 'package:cloudspace_app/services/drive/drive_cache.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:cloudspace_app/services/drive/drive_offline_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('offline_test'));
  tearDown(() async => tmp.delete(recursive: true));

  DriveOfflineStore store([String id = 'acct-1']) => DriveOfflineStore(id, baseDir: () async => tmp);

  DriveFile file(String id, {int size = 3, DateTime? updated}) => DriveFile(
        id: id, isDirectory: false, name: '$id.txt', sizeBytes: size,
        updatedAt: updated ?? DateTime.utc(2026, 11, 1), myRole: DriveRole.editor, canEdit: true);

  test('a file list survives a restart, fields intact', () async {
    final f = DriveFile.fromJson({
      'id': 'x', 'kind': 'file', 'name': 'Budget.xlsx', 'size_bytes': 7800,
      'updated_at': '2026-11-18T10:00:00Z', 'parent_id': 'p', 'my_role': 'viewer', 'can_edit': false,
    });
    await store().saveList('folder_p', [f, const DriveFile(id: 'd', isDirectory: true, name: 'Docs')]);
    final back = (await store().loadList('folder_p'))!; // a fresh store = after restart
    expect(back.map((e) => e.name), ['Budget.xlsx', 'Docs']);
    expect(back[0].sizeBytes, 7800);
    expect(back[0].updatedAt, DateTime.utc(2026, 11, 18, 10));
    expect(back[0].parentId, 'p');
    expect(back[0].myRole, DriveRole.viewer);
    expect(back[0].writable, false);
    expect(back[1].isDirectory, true);
    expect(await store().loadList('never_saved'), isNull);
  });

  test('file copies: current vs older version, and kept ids', () async {
    final s = store();
    final v1 = file('a');
    await s.put(v1, Uint8List.fromList([1, 2, 3]));
    expect(await s.hasCurrent(v1), true);
    expect(await store().keptIds(), {'a'});

    final v2 = file('a', size: 4, updated: DateTime.utc(2026, 11, 2)); // edited since
    expect(await s.hasCurrent(v2), false);
    expect(await s.get(v2, currentOnly: true), isNull);
    expect(await s.get(v2), [1, 2, 3]); // offline: the older copy still opens
  });

  test('copies past the size cap drop the least recently opened', () async {
    final s = DriveOfflineStore('acct-1', baseDir: () async => tmp, maxBytes: 500, maxFileBytes: 100);
    final big = Uint8List(100); // cap = 5 copies
    for (var i = 0; i < 5; i++) {
      await s.put(file('f$i', size: big.length), big);
    }
    await s.get(file('f0', size: big.length)); // f0 opened again → f1 is now the oldest
    await s.put(file('f5', size: big.length), big);
    expect(await s.keptIds(), {'f0', 'f2', 'f3', 'f4', 'f5'});
    expect(File('${tmp.path}/offline/acct-1/files/f1').existsSync(), false);
    await s.put(file('huge', size: 101), Uint8List(101)); // over the per-file cap: not kept
    expect((await s.keptIds()).contains('huge'), false);
  });

  test('signing out wipes only that account', () async {
    await store('acct-1').saveList('root', [file('a')]);
    await store('acct-2').saveList('root', [file('b')]);
    await DriveOfflineStore.wipeAccount('acct-1', baseDir: () async => tmp);
    expect(await store('acct-1').loadList('root'), isNull);
    expect((await store('acct-2').loadList('root'))!.single.id, 'b');
  });

  test('offline errors are told apart from server answers', () {
    expect(isOfflineError(http.ClientException('The Internet connection appears to be offline.')), true);
    expect(isOfflineError(const SocketException('Failed host lookup')), true);
    expect(isOfflineError(DriveException('not_found', 'file not found', 404)), false);
  });

  test('without a connection a folder opens from the device, and the app says it is offline', () async {
    var online = true;
    final api = DriveApi(DriveClient(
      baseUrl: 'https://drive.test',
      token: 'dk_test',
      httpClient: MockClient((req) async {
        if (!online) throw http.ClientException('The Internet connection appears to be offline.');
        final items = [{'id': 'r1', 'kind': 'file', 'name': 'report.pdf', 'size_bytes': 10}];
        return http.Response(jsonEncode({'data': {'items': items}}), 200, headers: {'content-type': 'application/json'});
      }),
    ));
    final first = DriveCache(api, offline: store());
    expect((await first.getFolder('p1')).single.name, 'report.pdf');
    await Future<void>.delayed(const Duration(milliseconds: 50)); // list saved in the background
    first.dispose();

    online = false;
    final later = DriveCache(api, offline: store()); // app restarted with no connection
    expect((await later.getFolder('p1')).single.name, 'report.pdf');
    expect(later.isOffline, true);
    await expectLater(later.getFolder('never-opened'), throwsA(isA<http.ClientException>()));
    later.dispose();
  });
}
