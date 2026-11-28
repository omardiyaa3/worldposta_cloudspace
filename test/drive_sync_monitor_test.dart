// The Sync Monitor shows the live-updates state and an Export button.
import 'dart:async';
import 'dart:io';

import 'package:cloudspace_app/screens/drive/drive_sync_monitor.dart';
import 'package:cloudspace_app/services/drive/drive_api.dart';
import 'package:cloudspace_app/services/drive/drive_change_feed.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:cloudspace_app/services/drive/drive_sync_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Net extends SyncNetwork {
  @override
  Future<bool> mobileDataOnly() async => false;
  @override
  Stream<bool> get mobileDataOnlyChanges => const Stream.empty();
}

void main() {
  testWidgets('Sync Monitor: Export button and live-updates line', (t) async {
    SharedPreferences.setMockInitialValues({});
    final mock = MockClient((_) async => http.Response('{"data":{"items":[]}}', 200, headers: {'content-type': 'application/json'}));
    final client = DriveClient(baseUrl: 'https://drive.test', token: 'dk_t', httpClient: mock);
    final sync = DriveSyncService(DriveApi(client), 'acct', phone: false, network: _Net(),
        feedFactory: (s) => DriveChangeFeed(client: client, onChange: (_) {}, loadCursor: () async => null,
            saveCursor: (_) async {}, newClient: () => MockClient.streaming((_, __) async => http.StreamedResponse(const Stream.empty(), 503)),
            backoff: const [Duration(hours: 1)]));
    final dir = Directory.systemTemp.createTempSync('mon');
    await t.runAsync(() async {
      await sync.setSchedule(periodic: false);
      await sync.setFolder(dir.path);
    });
    sync.start();
    await t.pumpWidget(ChangeNotifierProvider.value(value: sync, child: const MaterialApp(home: DriveSyncMonitor())));
    await t.pump();
    expect(find.text('Export'), findsOneWidget);
    expect(find.textContaining('Live updates reconnecting'), findsOneWidget);
    sync.onFeedConnectedForTest(true);
    await t.pump();
    expect(find.textContaining('Live updates on'), findsOneWidget);
    sync.stop();
    await t.pump();
    expect(find.textContaining('Live updates'), findsNothing);
    sync.dispose();
    dir.deleteSync(recursive: true);
  });
}
