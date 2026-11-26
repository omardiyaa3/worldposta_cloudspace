// drive_sso_login_screen.dart — embedded WorldPosta SSO login.
//
// Opens the SSO login page DIRECTLY (admin.worldposta.com/login?return_to=
// <drive>) — the same redirect the Drive SPA does — so the login appears fast
// without loading the Drive SPA first. The webview is INCOGNITO (private session),
// so no cookies carry over between logins: each sign-in starts fresh, which is
// what makes adding / switching accounts work.
//
// The user signs in with username/password (and 2FA if enabled). The SSO redirects
// back to the Drive origin with the session cookie set, and we mint a `dk_` API
// token via POST /api/v1/me/tokens (same-origin fetch → cookie auth). That token
// is captured, validated, and stored — exactly like a pasted token, so the rest of
// the app is unchanged.

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as inapp;
import 'package:provider/provider.dart';

import '../../config/drive_constants.dart';
import '../../config/theme.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_auth_mode.dart';
import '../../services/drive/drive_client.dart';

/// True when [page] (the web view's current page) is on the Drive server
/// [drive] itself, over https: the only page allowed to hand the app a token.
bool isTrustedTokenOrigin(Uri? page, Uri drive) {
  if (page == null || page.scheme != 'https' || drive.scheme != 'https') return false;
  return page.host.toLowerCase() == drive.host.toLowerCase() && page.port == drive.port;
}

class DriveSsoLoginScreen extends StatefulWidget {
  /// The sign-in page's web view, for integration tests that fill the form.
  @visibleForTesting
  static inapp.InAppWebViewController? debugController;

  final String serverUrl; // Drive base, e.g. https://portal.worldposta.com:2023
  final VoidCallback? onSignedIn;
  const DriveSsoLoginScreen({super.key, required this.serverUrl, this.onSignedIn});

  @override
  State<DriveSsoLoginScreen> createState() => _DriveSsoLoginScreenState();
}

class _DriveSsoLoginScreenState extends State<DriveSsoLoginScreen> {
  bool _finishing = false;
  bool _loading = true; // until the SSO page first renders
  String? _error;

  String get _base {
    final s = widget.serverUrl.trim();
    return s.endsWith('/') ? s.substring(0, s.length - 1) : s;
  }

  Uri get _baseUri => Uri.parse(_base);

  /// Open the SSO login page DIRECTLY (with a return_to back to the Drive) rather
  /// than loading the Drive SPA first and waiting for it to redirect — much faster.
  /// Matches the redirect the Drive SPA itself performs.
  String get _ssoLoginUrl {
    final returnTo = Uri.encodeComponent('$_base/');
    return '${DriveConstants.ssoAuthUrl}/login?return_to=$returnTo';
  }

  /// Where the webview starts: the SSO login, or — when the server signs users
  /// in against Active Directory — the Drive's own /login page. null until the
  /// server's mode is known.
  String? _startUrl;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _overlayTimer?.cancel();
    super.dispose();
  }

  Timer? _overlayTimer;

  void _start() {
    DriveAuthModeProbe.fetch(_base).then((mode) {
      if (!mounted) return;
      // Mode unknown (the check couldn't connect): still open the Drive's own
      // sign-in page — the web view uses the system's networking and may well
      // get through; on an SSO server that page forwards to the SSO itself.
      setState(() => _startUrl = mode == DriveAuthMode.sso ? _ssoLoginUrl : '$_base/login?return_to=%2F');
    });
    // Never leave "Loading sign-in…" on top of a page that has loaded but
    // didn't report it (seen on newer macOS / iPadOS).
    _overlayTimer?.cancel();
    _overlayTimer = Timer(const Duration(seconds: 12), _pageShown);
  }

  void _pageShown() {
    if (_loading && mounted) setState(() => _loading = false);
  }

  void _retry() {
    setState(() {
      _error = null;
      _loading = true;
      _startUrl = null;
      _webKey = UniqueKey();
    });
    _start();
  }

  Key _webKey = UniqueKey();

  // Runs on the Drive origin: try to mint a token; if it works, hand it back.
  static const _mintJs = '''
(async () => {
  try {
    const r = await fetch('/api/v1/me/tokens', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      credentials: 'same-origin',
      body: JSON.stringify({ name: 'Posta Drive Desktop', scopes: ['clouddrive:write'] })
    });
    if (r.ok) {
      const j = await r.json();
      if (j && j.data && j.data.token) window.flutter_inappwebview.callHandler('onToken', j.data.token);
    }
  } catch (e) {}
})();
''';

  Future<void> _onToken(String token) async {
    if (_finishing || token.isEmpty || !token.startsWith('dk_')) return;
    _finishing = true;
    setState(() {});
    try {
      final mgr = context.read<DriveAccountManager>();
      await mgr.addAccountFromToken(serverUrl: _base, token: token);
      if (mounted) {
        // Adding an account: onSignedIn pops ALL auth routes back to home. Don't
        // ALSO maybePop here (that's the racy double-pop that stranded the user on
        // the login page). Only pop ourselves for the initial login (no callback).
        if (widget.onSignedIn != null) {
          widget.onSignedIn!();
        } else {
          Navigator.of(context).maybePop();
        }
      }
    } on DriveException catch (e) {
      if (mounted) setState(() { _finishing = false; _error = 'Signed in, but validating the token failed: ${e.message}'; });
    } catch (e) {
      if (mounted) setState(() { _finishing = false; _error = 'Could not complete sign-in: ${friendlyError(e)}'; });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.white,
      appBar: AppBar(
        title: const Text('Sign in to WorldPosta', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.heading,
        elevation: 0,
        leading: IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.of(context).maybePop()),
      ),
      body: Column(children: [
        if (_error != null)
          Container(
            width: double.infinity,
            color: AppColors.filePdf.withValues(alpha: 0.08),
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              const Icon(Icons.error_outline, color: AppColors.filePdf, size: 18),
              const SizedBox(width: 8),
              Expanded(child: Text(_error!, style: const TextStyle(color: AppColors.filePdf, fontSize: 13))),
              TextButton(onPressed: _retry, child: const Text('Try again')),
            ]),
          ),
        Expanded(
          child: Stack(children: [
            if (_startUrl != null)
            inapp.InAppWebView(
              key: _webKey,
              initialUrlRequest: inapp.URLRequest(url: inapp.WebUri(_startUrl!)),
              initialSettings: inapp.InAppWebViewSettings(
                javaScriptEnabled: true,
                javaScriptCanOpenWindowsAutomatically: true,
                // Private session: no cookies carried over from a previous login,
                // so each sign-in starts fresh — enables switching / adding accounts.
                incognito: true,
                clearCache: true,
              ),
              onWebViewCreated: (controller) {
                DriveSsoLoginScreen.debugController = controller;
                controller.addJavaScriptHandler(
                  handlerName: 'onToken',
                  callback: (args) async {
                    // Any page can call the bridge: only take a token from the
                    // Drive's own origin (https), never from another site the
                    // sign-in flow might pass through.
                    if (args.isEmpty || args.first is! String) return null;
                    if (!isTrustedTokenOrigin(await controller.getUrl(), _baseUri)) {
                      debugPrint('SSO sign-in: ignored a token from an untrusted page');
                      return null;
                    }
                    _onToken(args.first as String);
                    return null;
                  },
                );
              },
              // No onReceivedServerTrustAuthRequest: the system's certificate
              // checks apply.
              onProgressChanged: (controller, progress) {
                if (progress >= 100) _pageShown();
              },
              onReceivedError: (controller, request, error) {
                // Only the page itself, not a stray image or script.
                if (request.isForMainFrame != true || !mounted) return;
                setState(() {
                  _loading = false;
                  _error = "Couldn't open the sign-in page (${error.description}). Check your connection and try again.";
                });
              },
              onLoadStop: (controller, url) async {
                _pageShown();
                if (url == null || _finishing) return;
                // Only attempt minting once we're back on the Drive's own origin
                // (i.e. the SSO round-trip completed and the session cookie is set).
                // In AD mode the login page itself is on the Drive origin: skip it
                // (no session yet) and mint after it navigates away.
                if (isTrustedTokenOrigin(url, _baseUri) && url.path != '/login') {
                  await controller.evaluateJavascript(source: _mintJs);
                }
              },
            ),
            if (_loading && !_finishing)
              const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                CircularProgressIndicator(color: AppColors.green700),
                SizedBox(height: 16),
                Text('Loading sign-in…', style: TextStyle(color: AppColors.body)),
              ])),
            if (_finishing)
              Container(
                color: AppColors.white.withValues(alpha: 0.9),
                child: const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  CircularProgressIndicator(color: AppColors.green700),
                  SizedBox(height: 16),
                  Text('Finishing sign-in…', style: TextStyle(color: AppColors.body)),
                ])),
              ),
          ]),
        ),
      ]),
    );
  }
}
