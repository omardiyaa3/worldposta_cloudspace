// drive_photo_screen.dart — Posta Photo, the picture editor, inside the app.
//
// Posta Photo is served on Drive's own address (/photo/). Its viewer here has
// no SSO cookie, so the app hands Posta Photo this account's own Drive token
// as the pp_app cookie (Secure, HttpOnly, Path=/photo: only Posta Photo's
// pages send it, and page scripts cannot read it). Posta Photo checks it with
// Drive and acts with it, so Drive decides every access, as in the app. The
// cookie is removed when this screen closes; signing out revokes the token,
// which ends it at once. No new token is created.
//
// Posta Photo drops its own logo and theme switch when it sees the app (user
// agent "PostaDriveApp"): this screen's app bar is the only chrome. Any link
// out of /photo/ closes the editor. Windows opens it in the real browser
// (WebView2 is unreliable there), where the person signs in as on the web.

import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as inapp;
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../config/theme.dart';
import '../../models/drive_file.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/posta_photo.dart';

class DrivePhotoScreen extends StatefulWidget {
  /// The picture to edit; null makes a new blank picture (New → Photo) in
  /// folder [folderId] (My Drive if null).
  final DriveFile? file;
  final String? folderId;
  const DrivePhotoScreen({super.key, this.file, this.folderId});

  @override
  State<DrivePhotoScreen> createState() => _DrivePhotoScreenState();
}

class _DrivePhotoScreenState extends State<DrivePhotoScreen> {
  static const _cookie = 'pp_app';

  String? _server; // Drive's address, e.g. https://drive.worldposta.com
  bool _ready = false; // the cookie is set
  bool _pageLoading = true;
  bool _opened = false; // Windows: launched in the external browser
  String? _error;
  String? _title;

  bool get _useBrowser => Platform.isWindows;

  String get _url => '$_server${photoPath(widget.file, folderId: widget.folderId)}';

  @override
  void initState() {
    super.initState();
    _title = widget.file?.name;
    _start();
  }

  Future<void> _start() async {
    final account = context.read<DriveAccountManager>().activeAccount;
    if (account == null) {
      setState(() => _error = 'Sign in to Posta Drive first.');
      return;
    }
    _server = account.serverUrl.replaceAll(RegExp(r'/+$'), '');
    if (_useBrowser) {
      setState(() => _ready = true);
      await _openInBrowser();
      return;
    }
    try {
      final u = inapp.WebUri('$_server/photo/');
      await inapp.CookieManager.instance().setCookie(
        url: u,
        name: _cookie,
        value: account.token,
        path: '/photo',
        isSecure: u.scheme == 'https',
        isHttpOnly: true,
        sameSite: inapp.HTTPCookieSameSitePolicy.LAX,
      );
      if (mounted) setState(() => _ready = true);
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not open Posta Studio. Please try again.');
    }
  }

  @override
  void dispose() {
    final server = _server;
    if (server != null && !_useBrowser) {
      // The token never stays in the viewer after the editor closes.
      inapp.CookieManager.instance()
          .deleteCookie(url: inapp.WebUri('$server/photo/'), name: _cookie, path: '/photo')
          .catchError((_) => false);
    }
    super.dispose();
  }

  Future<void> _openInBrowser() async {
    try {
      await launchUrl(Uri.parse(_url), mode: LaunchMode.externalApplication);
      if (mounted) setState(() => _opened = true);
    } catch (_) {}
  }

  /// Keeps navigation inside Posta Photo; anything else closes the editor.
  inapp.NavigationActionPolicy _route(inapp.WebUri? u) {
    if (u == null) return inapp.NavigationActionPolicy.ALLOW;
    if (u.isScheme('blob') || u.isScheme('data') || u.isScheme('about')) return inapp.NavigationActionPolicy.ALLOW;
    final server = Uri.tryParse(_server ?? '');
    if (server != null && u.host == server.host && (u.path == '/photo' || u.path.startsWith('/photo/'))) {
      return inapp.NavigationActionPolicy.ALLOW;
    }
    // A link back to Drive, or anywhere else (App Review 3.1.1): close.
    Navigator.of(context).maybePop();
    return inapp.NavigationActionPolicy.CANCEL;
  }

  @override
  Widget build(BuildContext context) {
    final title = _title ?? (widget.file == null ? 'New picture' : 'Picture');
    return Scaffold(
      backgroundColor: AppColors.grey98,
      appBar: AppBar(
        titleSpacing: 0,
        title: Row(children: [
          _PhotoMark(server: _server),
          const SizedBox(width: 10),
          Expanded(child: Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis)),
        ]),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.heading,
        elevation: 0,
        scrolledUnderElevation: 0.5,
      ),
      body: _error != null
          ? _message(_error!)
          : !_ready
              ? _busy('Opening Posta Studio…')
              : _useBrowser
                  ? _browserView()
                  : Stack(children: [
                      inapp.InAppWebView(
                        initialUrlRequest: inapp.URLRequest(url: inapp.WebUri(_url)),
                        initialSettings: inapp.InAppWebViewSettings(
                          javaScriptEnabled: true,
                          useShouldOverrideUrlLoading: true,
                          applicationNameForUserAgent: 'PostaDriveApp',
                          // Big pictures: let the editor use the GPU and keep its drafts.
                          domStorageEnabled: true,
                          databaseEnabled: true,
                          mediaPlaybackRequiresUserGesture: true,
                          allowsInlineMediaPlayback: true,
                        ),
                        shouldOverrideUrlLoading: (controller, action) async => _route(action.request.url),
                        onCreateWindow: (controller, action) async {
                          _route(action.request.url);
                          return false;
                        },
                        onLoadStop: (controller, url) async {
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

  Widget _browserView() => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            _PhotoMark(server: _server, size: 56),
            const SizedBox(height: 16),
            Text(_opened ? 'The picture is open in your browser.' : 'Ready to open in your browser.',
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

  Widget _message(String text) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(text, style: const TextStyle(color: AppColors.body, fontSize: 14), textAlign: TextAlign.center),
        ),
      );
}

/// Posta Photo's mark, served by Posta Photo itself (a new logo there needs
/// no app update); a picture icon until it loads or if it can't.
class _PhotoMark extends StatelessWidget {
  final String? server;
  final double size;
  const _PhotoMark({required this.server, this.size = 26});

  @override
  Widget build(BuildContext context) {
    final fallback = Icon(Icons.photo_outlined, size: size, color: AppColors.green700);
    if (server == null) return fallback;
    return Image.network('$server/photo/icon-192.png', width: size, height: size, errorBuilder: (_, __, ___) => fallback);
  }
}
