// drive_note_screen.dart — Posta Note (notebooks) inside the app.
//
// Posta Note runs on its own origin (note.worldposta.com), where the app has no
// SSO session. Like Posta Photo's pp_app, the app hands Note this account's own
// Drive token as the `pn_app` cookie (Secure, HttpOnly, on Note's origin): Note
// verifies it with Drive (GET /api/v1/me) and acts with it, so Drive decides
// every access, as in the app. The cookie is removed when this screen closes;
// signing out revokes the token, which ends it at once. No new token is created.
//
// `file == null` opens the new-notebook screen (New → Posta Note); otherwise the
// given NoteMIME item is resolved to its notebook via Drive's open endpoint.
// Windows opens Note in the real browser (WebView2 is unreliable there), where
// the person signs in as on the web.

import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as inapp;
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../config/theme.dart';
import '../../models/drive_file.dart';
import '../../services/drive/drive_account_manager.dart';

class DriveNoteScreen extends StatefulWidget {
  /// The Posta Note item to open; null opens the new-notebook screen.
  final DriveFile? file;
  const DriveNoteScreen({super.key, this.file});

  @override
  State<DriveNoteScreen> createState() => _DriveNoteScreenState();
}

class _DriveNoteScreenState extends State<DriveNoteScreen> {
  static const _cookie = 'pn_app';

  String? _noteBase; // https://note.worldposta.com (no trailing slash)
  String? _url; // the page to open (notebook or ?new=1)
  bool _ready = false;
  bool _pageLoading = true;
  bool _opened = false; // Windows: launched in the external browser
  String? _error;

  bool get _useBrowser => Platform.isWindows;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    final mgr = context.read<DriveAccountManager>();
    final account = mgr.activeAccount;
    final api = mgr.activeApi;
    if (account == null || api == null) {
      setState(() => _error = 'Sign in to Posta Drive first.');
      return;
    }
    try {
      // Make sure the note app's base URL is known.
      if (api.noteBaseUrl == null) await api.notesEnabled();
      final base = api.noteBaseUrl;
      if (base == null || base.isEmpty) {
        setState(() => _error = 'Posta Note isn’t available on this account.');
        return;
      }
      _noteBase = base;

      // Resolve the page to open.
      String? url;
      if (widget.file == null) {
        url = '$base/notebooks?new=1';
      } else {
        url = await api.noteOpenUrl(widget.file!.id);
        if (url == null) {
          setState(() => _error = 'Couldn’t open this note. It may have been removed.');
          return;
        }
      }
      _url = url;

      if (_useBrowser) {
        setState(() => _ready = true);
        await _openInBrowser();
        return;
      }
      // Hand the Drive token to Note as the pn_app cookie, scoped to Note's
      // origin. HttpOnly so page scripts can't read it; still sent with requests.
      final u = inapp.WebUri(base);
      await inapp.CookieManager.instance().setCookie(
        url: u,
        name: _cookie,
        value: account.token,
        path: '/',
        isSecure: u.scheme == 'https',
        isHttpOnly: true,
        sameSite: inapp.HTTPCookieSameSitePolicy.LAX,
      );
      if (mounted) setState(() => _ready = true);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not open Posta Note. Please try again.');
    }
  }

  @override
  void dispose() {
    final base = _noteBase;
    if (base != null && !_useBrowser) {
      // The token never stays in the viewer after the screen closes.
      inapp.CookieManager.instance()
          .deleteCookie(url: inapp.WebUri(base), name: _cookie, path: '/')
          .catchError((_) => false);
    }
    super.dispose();
  }

  Future<void> _openInBrowser() async {
    final url = _url;
    if (url == null) return;
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
      if (mounted) setState(() => _opened = true);
    } catch (_) {}
  }

  /// Keeps navigation inside Posta Note (its own origin) and the sign-in host;
  /// a link back to Drive or anywhere else closes the screen.
  inapp.NavigationActionPolicy _route(inapp.WebUri? u) {
    if (u == null) return inapp.NavigationActionPolicy.ALLOW;
    if (u.isScheme('blob') || u.isScheme('data') || u.isScheme('about')) {
      return inapp.NavigationActionPolicy.ALLOW;
    }
    final note = Uri.tryParse(_noteBase ?? '');
    if (note != null && u.host == note.host) return inapp.NavigationActionPolicy.ALLOW;
    // Allow the SSO/identity host too, so if the cookie is ever not accepted the
    // person can still sign in rather than hit a dead end.
    if (u.host.startsWith('admin.') || u.host.startsWith('adminserver.') || u.host.contains('identity')) {
      return inapp.NavigationActionPolicy.ALLOW;
    }
    Navigator.of(context).maybePop();
    return inapp.NavigationActionPolicy.CANCEL;
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.file?.name ?? 'Posta Note';
    final url = _url;
    return Scaffold(
      backgroundColor: AppColors.grey98,
      appBar: AppBar(
        titleSpacing: 0,
        title: Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
        ),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.heading,
        elevation: 0,
        scrolledUnderElevation: 0.5,
      ),
      body: _error != null
          ? _message(_error!)
          : (!_ready || url == null)
              ? _busy('Opening Posta Note…')
              : _useBrowser
                  ? _browserView()
                  : Stack(children: [
                      inapp.InAppWebView(
                        initialUrlRequest: inapp.URLRequest(url: inapp.WebUri(url)),
                        initialSettings: inapp.InAppWebViewSettings(
                          javaScriptEnabled: true,
                          useShouldOverrideUrlLoading: true,
                          applicationNameForUserAgent: 'PostaDriveApp',
                          domStorageEnabled: true,
                          databaseEnabled: true,
                        ),
                        shouldOverrideUrlLoading: (controller, action) async => _route(action.request.url),
                        onCreateWindow: (controller, action) async {
                          _route(action.request.url);
                          return false;
                        },
                        onLoadStop: (controller, _) async {
                          if (mounted) setState(() => _pageLoading = false);
                        },
                      ),
                      if (_pageLoading) Container(color: AppColors.white, child: _busy('Loading…')),
                    ]),
    );
  }

  Widget _busy(String label) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const CircularProgressIndicator(color: AppColors.green700),
          const SizedBox(height: 16),
          Text(label, style: const TextStyle(color: AppColors.body, fontSize: 14)),
        ]),
      );

  Widget _message(String text) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(text, style: const TextStyle(color: AppColors.body, fontSize: 14), textAlign: TextAlign.center),
        ),
      );

  Widget _browserView() => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.sticky_note_2_outlined, size: 48, color: AppColors.green700),
            const SizedBox(height: 16),
            Text(_opened ? 'Posta Note is open in your browser.' : 'Ready to open in your browser.',
                style: const TextStyle(color: AppColors.body, fontSize: 14), textAlign: TextAlign.center),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              onPressed: _openInBrowser,
              icon: const Icon(Icons.open_in_browser, size: 18),
              label: Text(_opened ? 'Open again' : 'Open in browser'),
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('Done', style: TextStyle(color: AppColors.muted))),
          ]),
        ),
      );
}
