// drive_office_editor.dart — edit Office files (docx/xlsx/pptx) in Collabora.
//
// Mirrors the Drive web app: POST /files/{id}/wopi-edit-url returns a
// Collabora URL (WOPISrc + access_token). Like the web app, the token is not
// loaded as part of a URL: a small page POSTs access_token/access_token_ttl to
// the editor (office_launch.dart), so the 10-hour token stays out of history,
// Referer headers and access logs. The token authorises the WOPI protocol
// calls, so no cookies are needed. On Windows the same launch page opens in
// the system browser.

import 'dart:async';
import 'dart:collection';

import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as inapp;
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../config/layout.dart';
import '../../config/theme.dart';
import '../../models/drive_file.dart';
import '../../services/drive/account_temp_files.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_client.dart';
import '../../services/drive/office_launch.dart';
import 'drive_share_sheet.dart';

class DriveOfficeEditor extends StatefulWidget {
  final DriveFile file;
  const DriveOfficeEditor({super.key, required this.file});

  @override
  State<DriveOfficeEditor> createState() => _DriveOfficeEditorState();
}

class _DriveOfficeEditorState extends State<DriveOfficeEditor> {
  String? _url;
  String? _error;
  bool _loadingUrl = true;
  bool _pageLoading = true;
  bool _opened = false; // Windows: launched in the external browser
  bool _loadFailed = false; // the editor page failed to load in the webview
  // — fall back to the browser rather than show a blank page.

  // Captured in initState so dispose() can release the WOPI lock without a
  // (by-then-unmounted) context. Closing the editor should free the lock at once
  // so the next version restore isn't blocked by a stale 30-minute lock.
  DriveAccountManager? _dam;

  // ── TEMPORARY diagnostics (remove before release) ──────────────────────
  // Capture the real failure on a device: engine/user-agent, JS errors that
  // blank the page, console output and load errors. A bug icon in the app bar
  // shows them, and they auto-pop if the page is still blank after 10 s.
  final List<String> _diag = [];
  bool _diagShown = false;
  static String _redact(String s) => s
      .replaceAll(RegExp(r'access_token[^&\s"]*', caseSensitive: false), 'access_token=<redacted>')
      .replaceAll(RegExp(r'[A-Za-z0-9._\-]{40,}'), '<redacted>');
  void _addDiag(String s) {
    if (!mounted) return;
    setState(() => _diag.add(_redact(s)));
  }

  void _showDiag() {
    _diagShown = true;
    showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Editor diagnostics'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: SelectableText(
              _diag.isEmpty ? 'No messages captured yet.' : _diag.join('\n\n'),
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
            ),
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
      ),
    );
  }

  static const String _diagJs = r'''
(function(){
  function send(t){ try{ window.flutter_inappwebview.callHandler('wpdiag', String(t)); }catch(e){} }
  send('UA: ' + navigator.userAgent);
  try{ send('crossOriginIsolated=' + window.crossOriginIsolated + ' SharedArrayBuffer=' + (typeof SharedArrayBuffer!=='undefined') + ' WebAssembly=' + (typeof WebAssembly!=='undefined')); }catch(e){}
  window.addEventListener('error', function(e){
    send('JS ERROR: ' + (e && e.message || '') + ' @ ' + (e && e.filename || '') + ':' + (e && e.lineno || '') + ':' + (e && e.colno || ''));
  }, true);
  window.addEventListener('unhandledrejection', function(e){
    try{ send('PROMISE REJECT: ' + ((e.reason && (e.reason.message || e.reason)) || '')); }catch(_){ send('PROMISE REJECT'); }
  });
})();
''';

  // Windows webviews (WebView2) are unreliable — open Collabora in the real
  // browser. The WOPI URL is self-contained (token embedded), so it just works.
  bool get _useBrowser => Platform.isWindows;

  // The office backend is Collabora (WOPI). Its mobile back button
  // (`div#toolbar-mobile-back`, possibly inside a nested same-origin iframe)
  // closes the document by posting `UI_Close` to its host page — the web app's
  // iframe parent. In the app Collabora IS the top page, so that message goes
  // nowhere and the button does nothing. So we catch it two ways and pop the
  // editor route via the `officeBack` handler:
  //  - a view-mode tap on the back button (capture phase, before Collabora);
  //  - the `UI_Close` message itself, whichever button sent it.
  // In EDIT mode the same button means "done editing" (class `editmode-on`) and
  // is left to Collabora. Listeners sit at the document level (and in nested
  // frames) so they survive Collabora re-rendering the toolbar. Edits are not
  // lost on leaving: Collabora saves when the last view of a document closes.
  static const String _officeBackJs = r'''
(function(){
  if (window.__csOfficeBack) return; window.__csOfficeBack = true;
  function bridge(){ try{ return (window.top&&window.top.flutter_inappwebview)||window.flutter_inappwebview; }catch(e){ return window.flutter_inappwebview; } }
  function findBack(el){ var n=0; while(el&&n<6){ if(el.id==='toolbar-mobile-back') return el; el=el.parentElement; n++; } return null; }
  var last=0;
  function back(){
    var now=Date.now(); if(now-last<700) return; last=now;
    try{ bridge().callHandler('officeBack'); }catch(_){}
  }
  var post=window.postMessage;
  window.postMessage=function(m){
    try{ var d=typeof m==='string'?JSON.parse(m):m; if(d&&d.MessageId==='UI_Close'){ back(); return; } }catch(_){}
    return post.apply(window, arguments);
  };
  function onTap(e){
    var btn=findBack(e.target);
    if(!btn) return;
    if(/\beditmode-on\b/.test(btn.getAttribute('class')||'')) return; // edit mode → "done editing"; let it through
    try{ e.preventDefault(); e.stopPropagation(); }catch(_){}
    back();
  }
  function attach(){
    var ds=[document];
    (function rec(root){ try{ var f=root.querySelectorAll('iframe'); for(var i=0;i<f.length;i++){ try{ if(f[i].contentDocument){ ds.push(f[i].contentDocument); rec(f[i].contentDocument);} }catch(e){} } }catch(e){} })(document);
    ds.forEach(function(d){ try{ if(!d.__csBack){ d.__csBack=true; ['pointerdown','click','touchend'].forEach(function(ev){ d.addEventListener(ev, onTap, true); }); } }catch(e){} });
  }
  attach(); setInterval(attach, 1000);
})();
''';

  /// The editor may only show the editor and the Drive. Its Help menu links
  /// out (Collabora's online help and About, worldposta.com Forum / Report an
  /// issue), and App Review rejects external paths to sales or sign-up pages
  /// (3.1.1) — so in the app those links simply do nothing.
  bool _inEditor(inapp.WebUri? u) {
    if (u == null) return true;
    if (!u.isScheme('http') && !u.isScheme('https')) return true; // about:, blob:, data:
    final editor = _url == null ? null : Uri.tryParse(_url!)?.host;
    final drive = Uri.tryParse(context.read<DriveAccountManager>().activeAccount?.serverUrl ?? '')?.host;
    return u.host == editor || u.host == drive;
  }

  @override
  void initState() {
    super.initState();
    _dam = context.read<DriveAccountManager>();
    _fetchUrl();
  }

  @override
  void dispose() {
    // Release the file's WOPI lock when the editor closes (best-effort, fire and
    // forget). Collabora also issues its own Unlock, but that can lag or be lost
    // on an unclean teardown; this clears the lock immediately so a restore right
    // after closing isn't refused with "open in the editor".
    final f = _dam?.activeApi?.wopiRelease(widget.file.id);
    if (f != null) unawaited(f);
    super.dispose();
  }

  Future<void> _fetchUrl() async {
    setState(() { _loadingUrl = true; _error = null; });
    try {
      final api = context.read<DriveAccountManager>().activeApi!;
      final res = await api.wopiEditUrl(widget.file.id);
      if (!mounted) return;
      setState(() { _url = res.url; _loadingUrl = false; });
      if (_useBrowser) {
        await _openInBrowser();
      } else {
        // TEMP diagnostics: if the editor is still blank after 10 s, surface
        // whatever we captured so we can see the real failure on-device.
        Timer(const Duration(seconds: 10), () {
          if (mounted && _pageLoading && !_diagShown) _showDiag();
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loadingUrl = false;
          _error = (e is DriveException && (e.code == 'validation_error' || e.message.contains('not supported')))
              ? 'This file type can\'t be edited in Office Online.'
              : friendlyError(e);
        });
      }
    }
  }

  Future<void> _openInBrowser() async {
    final url = _url;
    if (url == null) return;
    try {
      // Preferred everywhere: a one-time launch link from the Drive (holds
      // only a 60 s code; the Drive's page POSTs the pass to the editor).
      final launch = await context.read<DriveAccountManager>().activeApi!.wopiLaunchUrl(widget.file.id);
      if (launch != null) {
        await launchUrl(Uri.parse(launch), mode: LaunchMode.externalApplication);
        if (mounted) setState(() => _opened = true);
        return;
      }
      if (!mounted) return;
      // Older Drive without /wopi-launch.
      // Windows/Linux: hand the browser a local launch page that POSTs the
      // token, so it never appears in the browser's address bar or history.
      // (The page is deleted shortly after, and on sign-out.) Sandboxed
      // macOS and the phones can't pass a local page to the browser: there
      // the URL itself is opened, only when the user asks for it.
      if ((Platform.isWindows || Platform.isLinux) && editorUrlHasToken(url)) {
        final accountId = context.read<DriveAccountManager>().activeAccount!.id;
        final page = await AccountTempFiles.file(accountId, 'open-${DateTime.now().microsecondsSinceEpoch}.html');
        await page.writeAsString(editorLaunchHtml(url), flush: true);
        await launchUrl(Uri.file(page.path), mode: LaunchMode.externalApplication);
        Timer(const Duration(minutes: 2), () => page.delete().catchError((_) => page));
      } else {
        await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
      }
      if (mounted) setState(() => _opened = true);
    } catch (_) {}
  }

  /// The editor's origin (where the launch page is "served" from, so its form
  /// POST is a same-origin navigation to the editor).
  inapp.WebUri? get _launchBase {
    final u = Uri.tryParse(_url ?? '');
    return u == null || !u.hasAuthority ? null : inapp.WebUri('${u.scheme}://${u.authority}/');
  }

  bool get _postLaunch => _url != null && editorUrlHasToken(_url!) && _launchBase != null;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.grey98,
      appBar: AppBar(
        title: Text(widget.file.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.heading,
        elevation: 0,
        actions: [
          // TEMPORARY: tap to see editor diagnostics (remove before release).
          IconButton(icon: const Icon(Icons.bug_report_outlined, color: AppColors.muted), tooltip: 'Diagnostics', onPressed: _showDiag),
          if (_url != null)
            IconButton(icon: const Icon(Icons.open_in_browser, color: AppColors.azure47), tooltip: 'Open in browser', onPressed: _openInBrowser),
        ],
      ),
      body: _loadingUrl
          ? const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
              CircularProgressIndicator(color: AppColors.green700),
              SizedBox(height: 16),
              Text('Opening in Office Online…', style: TextStyle(color: AppColors.body)),
            ]))
          : _error != null
              ? _errorView()
              : _useBrowser
              ? _browserView()
              : _loadFailed
              ? _browserView(failed: true)
              // SafeArea (bottom): the editor stops above the iPhone home bar, so
              // its bottom toolbar can be tapped. window.__wpSafeArea tells the
              // server's editor styles (wp-drive-share.js) not to add room there.
              : SafeArea(top: false, child: Stack(children: [
                  inapp.InAppWebView(
                    // The token goes in a POST body, not the URL (see top).
                    initialData: _postLaunch
                        ? inapp.InAppWebViewInitialData(data: editorLaunchHtml(_url!), baseUrl: _launchBase)
                        : null,
                    initialUrlRequest: _postLaunch ? null : inapp.URLRequest(url: inapp.WebUri(_url!)),
                    initialUserScripts: UnmodifiableListView<inapp.UserScript>([
                      // TEMPORARY diagnostics (remove before release).
                      inapp.UserScript(
                        source: _diagJs,
                        injectionTime: inapp.UserScriptInjectionTime.AT_DOCUMENT_START,
                      ),
                      inapp.UserScript(
                        source: 'window.__wpSafeArea = true;',
                        injectionTime: inapp.UserScriptInjectionTime.AT_DOCUMENT_START,
                      ),
                      // Android phones always get the editor's phone layout.
                      if (isAndroidPhone(context))
                        inapp.UserScript(
                          source: officePhoneLayoutJs,
                          injectionTime: inapp.UserScriptInjectionTime.AT_DOCUMENT_START,
                        ),
                    ]),
                    initialSettings: inapp.InAppWebViewSettings(
                      javaScriptEnabled: true,
                      javaScriptCanOpenWindowsAutomatically: true,
                      transparentBackground: true,
                      useShouldOverrideUrlLoading: true,
                    ),
                    shouldOverrideUrlLoading: (controller, action) async => _inEditor(action.request.url)
                        ? inapp.NavigationActionPolicy.ALLOW
                        : inapp.NavigationActionPolicy.CANCEL,
                    // New windows (window.open, target=_blank): never open one.
                    onCreateWindow: (controller, action) async => false,
                    // TEMPORARY diagnostics (remove before release).
                    onConsoleMessage: (controller, msg) {
                      _addDiag('console[${msg.messageLevel}]: ${msg.message}');
                    },
                    onReceivedHttpError: (controller, request, response) {
                      if (request.isForMainFrame == true) {
                        _addDiag('HTTP ${response.statusCode} on main frame: ${request.url}');
                      }
                    },
                    onWebViewCreated: (controller) {
                      // TEMPORARY diagnostics (remove before release).
                      controller.addJavaScriptHandler(
                        handlerName: 'wpdiag',
                        callback: (args) {
                          _addDiag(args.isNotEmpty ? args.first.toString() : '');
                          return null;
                        },
                      );
                      controller.addJavaScriptHandler(
                        handlerName: 'officeBack',
                        callback: (args) {
                          if (mounted) Navigator.of(context).maybePop();
                          return null;
                        },
                      );
                      // The editor's Share button (wp-drive-share.js on the
                      // server) asks for the app's own share sheet: true = shown.
                      controller.addJavaScriptHandler(
                        handlerName: 'officeShare',
                        callback: (args) {
                          if (!mounted) return false;
                          showDriveShareSheet(context, widget.file);
                          return true;
                        },
                      );
                    },
                    onLoadStop: (controller, url) async {
                      // The launch page itself: keep "Loading editor…" up until
                      // its form has brought up the editor.
                      if (_postLaunch && url != null && url.host == _launchBase!.host && (url.path.isEmpty || url.path == '/')) return;
                      await controller.evaluateJavascript(source: _officeBackJs);
                      if (mounted) setState(() => _pageLoading = false);
                    },
                    onReceivedError: (controller, request, error) {
                      // TEMPORARY diagnostics (remove before release).
                      _addDiag('loadError mainFrame=${request.isForMainFrame} type=${error.type} desc=${error.description} url=${request.url}');
                      // The editor's own page failed to load. The usual cause
                      // on old Android (≤ 7.0) is that the system WebView's
                      // trust store has no Let's Encrypt root, so the TLS
                      // handshake to the editor host fails; the browser (which
                      // ships its own, current root store) still opens it. So
                      // rather than leave a blank page, fall back to the
                      // browser. CANCELLED is a navigation we stopped on
                      // purpose (a link out of the editor), not a failure.
                      if (!mounted ||
                          request.isForMainFrame != true ||
                          _loadFailed ||
                          error.type == inapp.WebResourceErrorType.CANCELLED) {
                        return;
                      }
                      setState(() { _pageLoading = false; _loadFailed = true; });
                      _openInBrowser();
                    },
                    // No onReceivedServerTrustAuthRequest: the system's
                    // certificate checks apply (an invalid certificate fails
                    // the load instead of exposing the document and token).
                  ),
                  if (_pageLoading)
                    Container(
                      color: AppColors.white,
                      child: const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                        CircularProgressIndicator(color: AppColors.green700),
                        SizedBox(height: 16),
                        Text('Loading editor…', style: TextStyle(color: AppColors.body, fontSize: 14)),
                      ])),
                    ),
                ])),
    );
  }

  Widget _browserView({bool failed = false}) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.open_in_browser, size: 56, color: AppColors.green700),
            const SizedBox(height: 16),
            Text(
              _opened
                  ? '“${widget.file.name}” is open in your browser.\nEdits save back to your Drive automatically.'
                  : failed
                      ? 'This device can’t open the editor inside the app.\nOpening “${widget.file.name}” in your browser…'
                      : 'Ready to open in your browser.',
              style: const TextStyle(color: AppColors.body, fontSize: 14),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              onPressed: _openInBrowser,
              icon: const Icon(Icons.open_in_browser, size: 18),
              label: Text(_opened ? 'Re-open in browser' : 'Open in browser'),
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => Navigator.of(context).maybePop(),
              child: const Text('Done', style: TextStyle(color: AppColors.muted)),
            ),
          ]),
        ),
      );

  Widget _errorView() => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.edit_note, size: 56, color: AppColors.muted),
            const SizedBox(height: 16),
            Text(_error!, style: const TextStyle(color: AppColors.body, fontSize: 14), textAlign: TextAlign.center),
            const SizedBox(height: 20),
            if (_url != null)
              ElevatedButton.icon(
                onPressed: _openInBrowser,
                icon: const Icon(Icons.open_in_browser, size: 18),
                label: const Text('Open in browser'),
                style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
              )
            else
              ElevatedButton.icon(
                onPressed: _fetchUrl,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('Retry'),
                style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
              ),
          ]),
        ),
      );
}
