import 'dart:convert';

import 'package:cloudspace_app/services/drive/drive_api.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// The server returns at most 500 items per call. Reading only the first page
// hid the rest of a big folder in browsing, and made sync treat files past the
// cut-off as deleted on the server. listFiles must return the whole folder.

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

/// A fake server holding [n] items in one folder; honours limit (max 500) + offset.
DriveApi _server(int n, {List<int>? offsetsSeen, int? failAtOffset, bool ignoreOffset = false}) {
  final items = List.generate(n, (i) => {'id': 'id$i', 'kind': 'file', 'name': 'file $i.txt'});
  return DriveApi(DriveClient(
    baseUrl: 'https://drive.test',
    token: 'dk_test',
    httpClient: MockClient((req) async {
      final q = req.url.queryParameters;
      final limit = (int.tryParse(q['limit'] ?? '') ?? 100).clamp(1, 500);
      final offset = ignoreOffset ? 0 : int.tryParse(q['offset'] ?? '') ?? 0;
      offsetsSeen?.add(offset);
      if (failAtOffset != null && offset == failAtOffset) return _json({'error': 'boom'}, 500);
      final page = items.skip(offset).take(limit).toList();
      return _json({'data': {'items': page}});
    }),
  ));
}

void main() {
  test('a folder of 1,234 items comes back complete, in order, 500 per page', () async {
    final offsets = <int>[];
    final files = await _server(1234, offsetsSeen: offsets).listFiles(parentId: 'big');
    expect(files.length, 1234);
    expect(files.first.id, 'id0');
    expect(files.last.id, 'id1233');
    expect(files.map((f) => f.id).toSet().length, 1234);
    expect(offsets, [0, 500, 1000]);
  });

  test('exactly one full page still checks for a next page', () async {
    final offsets = <int>[];
    final files = await _server(500, offsetsSeen: offsets).listFiles();
    expect(files.length, 500);
    expect(offsets, [0, 500]);
  });

  test('a page that fails makes the whole listing fail (never half a folder)', () async {
    expect(() => _server(1234, failAtOffset: 500).listFiles(parentId: 'big'), throwsA(anything));
  });

  test('a server that ignores offset cannot make it loop forever', () async {
    final offsets = <int>[];
    final files = await _server(1234, offsetsSeen: offsets, ignoreOffset: true).listFiles();
    expect(files.length, 500);
    expect(offsets.length, 2);
  });
}
