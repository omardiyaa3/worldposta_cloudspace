// Phones: "Wi-Fi only" holds sync on cellular data and resumes it on Wi-Fi.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloudspace_app/services/drive/drive_api.dart';
import 'package:cloudspace_app/services/drive/drive_client.dart';
import 'package:cloudspace_app/services/drive/drive_sync_service.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeNetwork extends SyncNetwork {
  bool mobileOnly;
  final _changes = StreamController<bool>.broadcast();
  _FakeNetwork(this.mobileOnly);
  @override
  Future<bool> mobileDataOnly() async => mobileOnly;
  @override
  Stream<bool> get mobileDataOnlyChanges => _changes.stream;
  void set(bool v) {
    mobileOnly = v;
    _changes.add(v);
  }
}

Future<void> _settle(DriveSyncService s) async {
  for (var i = 0; i < 100; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    if (!s.isSyncing) return;
  }
}

void main() {
  test('only mobile data counts as cellular; Wi-Fi, Ethernet or a VPN on Wi-Fi do not', () {
    expect(onMobileDataOnly([ConnectivityResult.mobile]), true);
    expect(onMobileDataOnly([ConnectivityResult.mobile, ConnectivityResult.vpn]), true);
    expect(onMobileDataOnly([ConnectivityResult.wifi]), false);
    expect(onMobileDataOnly([ConnectivityResult.wifi, ConnectivityResult.mobile]), false);
    expect(onMobileDataOnly([ConnectivityResult.wifi, ConnectivityResult.vpn]), false);
    expect(onMobileDataOnly([ConnectivityResult.none]), false);
  });

  test('Wi-Fi only: held on cellular, runs by itself once Wi-Fi is back, and the choice is kept', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('wifi_only');
    addTearDown(() => dir.delete(recursive: true));
    var listings = 0;
    final api = DriveApi(DriveClient(
      baseUrl: 'https://drive.test',
      token: 'dk_test',
      httpClient: MockClient((req) async {
        listings++;
        return http.Response(jsonEncode({'data': {'items': []}}), 200, headers: {'content-type': 'application/json'});
      }),
    ));
    final net = _FakeNetwork(true); // on cellular
    final sync = DriveSyncService(api, 'acct', network: net, phone: true);
    await sync.setSchedule(periodic: true, intervalSeconds: 3600);
    await sync.setFolder(dir.path);
    await sync.setWifiOnly(true);
    sync.start();
    await _settle(sync);
    expect(sync.waitingForWifi, true);
    expect(sync.status, 'Waiting for Wi-Fi');
    expect(listings, 0, reason: 'nothing may go over cellular');

    await sync.syncNow(); // a tap on "Sync Now" doesn't override it
    expect(listings, 0);

    net.set(false); // back on Wi-Fi
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await _settle(sync);
    expect(sync.waitingForWifi, false);
    expect(listings, greaterThan(0));
    expect(sync.status, 'Up to date');
    sync.stop();
    sync.dispose();

    final again = DriveSyncService(api, 'acct', network: net, phone: true);
    await again.init();
    expect(again.wifiOnly, true);
    again.stop();
    again.dispose();
  });

  test('Wi-Fi and cellular (default): syncs on cellular', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('wifi_cell');
    addTearDown(() => dir.delete(recursive: true));
    var listings = 0;
    final api = DriveApi(DriveClient(
      baseUrl: 'https://drive.test',
      token: 'dk_test',
      httpClient: MockClient((req) async {
        listings++;
        return http.Response(jsonEncode({'data': {'items': []}}), 200, headers: {'content-type': 'application/json'});
      }),
    ));
    final sync = DriveSyncService(api, 'acct', network: _FakeNetwork(true), phone: true);
    expect(sync.wifiOnly, false);
    await sync.setSchedule(periodic: true, intervalSeconds: 3600);
    await sync.setFolder(dir.path);
    sync.start();
    await _settle(sync);
    expect(listings, greaterThan(0));
    sync.stop();
    sync.dispose();
  });
}
