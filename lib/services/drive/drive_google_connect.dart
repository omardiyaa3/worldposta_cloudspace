// drive_google_connect.dart — connect Google Drive and pick files from the app.
//
// The server hands out a one-time page (POST /imports/google/app-link) that
// connects Google if needed and opens Google's own picker, then sends the
// browser back to the app with ?status=picked|connected|cancelled|error.
//
// Google refuses sign-in inside embedded web views, so the page opens in a
// real browser:
//   • iPhone/iPad: Google Chrome, which comes back with postadrive://google.
//     Google's Picker doesn't work in Safari (the in-app sign-in sheet or the
//     Safari app): Safari blocks the cookies the Picker's frame needs and it
//     says "Can't access your Google Account". Chrome works. Without Chrome
//     the app says it's needed (a known limitation).
//   • Mac: ASWebAuthenticationSession; Android: an Auth Tab / Custom Tab
//     (callback postadrive://google).
//   • Windows and Linux: the default browser with a loopback callback
//     (http://127.0.0.1:<port>/google) — the same pattern as desktop sign-in.

import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';

import 'drive_api.dart';

enum GoogleConnectStatus { picked, connected, cancelled, error, needsChrome }

class GoogleConnectResult {
  final GoogleConnectStatus status;
  final int count; // items picked (picked only)
  const GoogleConnectResult(this.status, [this.count = 0]);

  static GoogleConnectResult fromCallback(Uri u) {
    final s = u.queryParameters['status'];
    final n = int.tryParse(u.queryParameters['count'] ?? '') ?? 0;
    return switch (s) {
      'picked' => GoogleConnectResult(GoogleConnectStatus.picked, n),
      'connected' => const GoogleConnectResult(GoogleConnectStatus.connected),
      'cancelled' => const GoogleConnectResult(GoogleConnectStatus.cancelled),
      _ => const GoogleConnectResult(GoogleConnectStatus.error),
    };
  }
}

class DriveGoogleConnect {
  static const _scheme = 'postadrive';
  static bool get _loopback => Platform.isWindows || Platform.isLinux;

  /// Runs the whole flow and says how it ended.
  static Future<GoogleConnectResult> run(DriveApi api, String serverUrl) async {
    final base = serverUrl.endsWith('/') ? serverUrl.substring(0, serverUrl.length - 1) : serverUrl;
    if (_loopback) return _viaBrowser(api, base);
    if (Platform.isIOS) return _viaChrome(api, base);
    final path = await api.googleAppLink('$_scheme://google');
    try {
      final result = await FlutterWebAuth2.authenticate(
        url: '$base$path',
        callbackUrlScheme: _scheme,
        // Share the browser's cookies: Google remembers the signed-in account.
        options: const FlutterWebAuth2Options(preferEphemeral: false),
      );
      return GoogleConnectResult.fromCallback(Uri.parse(result));
    } on PlatformException catch (e) {
      if (e.code == 'CANCELED') return const GoogleConnectResult(GoogleConnectStatus.cancelled);
      rethrow;
    }
  }

  /// Chrome on iPhone opens https pages given as googlechromes://… .
  static Uri chromeUrl(String httpsUrl) => Uri.parse(httpsUrl.replaceFirst(RegExp(r'^https://'), 'googlechromes://'));

  /// iPhone/iPad: Google Chrome, back to the app with postadrive://google.
  /// Coming back without that link (switching apps, or leaving Chrome without
  /// returning) counts as cancelled. No Chrome: needsChrome.
  static Future<GoogleConnectResult> _viaChrome(DriveApi api, String base) async {
    if (!await canLaunchUrl(Uri.parse('googlechromes://'))) {
      return const GoogleConnectResult(GoogleConnectStatus.needsChrome);
    }
    final path = await api.googleAppLink('$_scheme://google');
    final done = Completer<GoogleConnectResult>();
    final sub = AppLinks().uriLinkStream.listen((u) {
      if (u.scheme == _scheme && u.host == 'google' && !done.isCompleted) {
        done.complete(GoogleConnectResult.fromCallback(u));
      }
    }, onError: (_) {});
    final watch = _ReturnWatch(() {
      // The callback link arrives just after the app resumes: give it a moment.
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (!done.isCompleted) done.complete(const GoogleConnectResult(GoogleConnectStatus.cancelled));
      });
    });
    WidgetsBinding.instance.addObserver(watch);
    try {
      if (!await launchUrl(chromeUrl('$base$path'), mode: LaunchMode.externalApplication)) {
        return const GoogleConnectResult(GoogleConnectStatus.needsChrome);
      }
      return await done.future.timeout(const Duration(minutes: 20),
          onTimeout: () => const GoogleConnectResult(GoogleConnectStatus.cancelled));
    } finally {
      WidgetsBinding.instance.removeObserver(watch);
      await sub.cancel();
    }
  }

  static Future<GoogleConnectResult> _viaBrowser(DriveApi api, String base) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final path = await api.googleAppLink('http://127.0.0.1:${server.port}/google');
      final done = Completer<GoogleConnectResult>();
      final sub = server.listen((req) async {
        if (req.uri.path != '/google') {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final r = GoogleConnectResult.fromCallback(req.uri);
        req.response.headers.contentType = ContentType.html;
        req.response.write(_donePage(r.status != GoogleConnectStatus.error));
        await req.response.close();
        if (!done.isCompleted) {
          done.complete(r);
          await _bringAppForward();
        }
      });
      if (!await launchUrl(Uri.parse('$base$path'), mode: LaunchMode.externalApplication)) {
        await sub.cancel();
        return const GoogleConnectResult(GoogleConnectStatus.error);
      }
      try {
        return await done.future.timeout(const Duration(minutes: 15),
            onTimeout: () => const GoogleConnectResult(GoogleConnectStatus.cancelled));
      } finally {
        await sub.cancel();
      }
    } finally {
      await server.close(force: true);
    }
  }

  /// The browser finished: put the Posta Drive window back in front so the
  /// picked files are right there (the browser tab says it can be closed).
  static Future<void> _bringAppForward() async {
    try {
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {
      // No window manager (tests): nothing to bring forward.
    }
  }

  static String _donePage(bool ok) => '''<!doctype html><html><head><meta charset="utf-8"><title>Posta Drive</title>
<style>body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;font-family:Segoe UI,Roboto,sans-serif;background:#F8FAFC;color:#0F172A}
.c{text-align:center;padding:40px 48px;background:#fff;border-radius:16px;box-shadow:0 4px 24px rgba(15,23,42,.08)}</style></head>
<body><div class="c"><h2>${ok ? 'All set' : 'Something went wrong'}</h2>
<p>${ok ? 'You can close this tab and go back to Posta Drive.' : 'Close this tab and try again from Posta Drive.'}</p></div></body></html>''';
}

/// Calls [onReturn] when the app comes back to the foreground after leaving it.
class _ReturnWatch with WidgetsBindingObserver {
  final void Function() onReturn;
  bool _left = false;
  _ReturnWatch(this.onReturn);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) _left = true;
    if (state == AppLifecycleState.resumed && _left) {
      _left = false;
      onReturn();
    }
  }
}
