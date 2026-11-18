// macOS: closing the window only hides it; the Dock icon (a "reopen" event)
// must bring it back. Run with tool/mac_dock_reopen.sh, which sends the event.
@TestOn('mac-os')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:window_manager/window_manager.dart';

import 'package:cloudspace_app/main.dart' as app;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Dock icon reopens a closed window', (t) async {
    app.main(const []);
    for (var i = 0; i < 30; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(await windowManager.isVisible(), isTrue);

    await windowManager.close(); // the red close button: hidden, app keeps running
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(await windowManager.isVisible(), isFalse, reason: 'close should hide the window');

    // Ask the runner script to click the Dock icon (send a reopen event).
    final req = File('${Directory.systemTemp.path}/reopen_request');
    await req.writeAsString('1');
    var visible = false;
    for (var i = 0; i < 100 && !visible; i++) {
      await t.pump(const Duration(milliseconds: 100));
      visible = await windowManager.isVisible();
    }
    expect(visible, isTrue, reason: 'the Dock icon must bring the window back');
  });
}
