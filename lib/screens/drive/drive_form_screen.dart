// drive_form_screen.dart — Posta Form forms inside the app, like Office files.
//
// Forms live in Posta Drive (like Google Forms in Google Drive). Opening one
// asks Drive for a one-time launch URL (POST /api/v1/forms/launch, 60 s,
// single use); Posta Form redeems it and starts its own session in this
// webview, so no SSO cookie is needed — the same model as the WOPI tokens the
// Office editor uses. With no file, it opens Posta Form's "New form" chooser
// for the current folder.
//
// Posta Form drops its own sidebar and top bar when it sees the app (user
// agent "PostaDriveApp"): this screen's app bar is the only chrome. Links back
// to Posta Drive are handled here — "Share in Posta Drive" closes the form and
// opens the app's own share sheet; any other Drive link just closes the form.

import 'dart:collection' show UnmodifiableListView;
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as inapp;
import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../config/layout.dart';
import '../../config/theme.dart';
import '../../models/drive_file.dart';
import '../../services/drive/account_temp_files.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_client.dart';
import '../../services/drive/forms_phone_layout.dart';
import '../../widgets/file_type_badge.dart';

/// What the form screen asks the caller to do after it closes.
class DriveFormResult {
  /// Open the share sheet for this Drive item (the form's "Share in Posta Drive").
  final String? shareFileId;
  const DriveFormResult({this.shareFileId});
}

class DriveFormScreen extends StatefulWidget {
  /// The form to open; null opens the New form chooser for [parentId].
  final DriveFile? file;
  final String? parentId;
  const DriveFormScreen({super.key, this.file, this.parentId});

  @override
  State<DriveFormScreen> createState() => _DriveFormScreenState();
}

class _DriveFormScreenState extends State<DriveFormScreen> {
  String? _url;
  String? _error;
  bool _loadingUrl = true;
  bool _pageLoading = true;
  bool _opened = false; // Windows: launched in the external browser
  String? _title;
  // The webview's user agent with "PostaDriveApp" appended. Posta Form reads
  // this to skip its consent screen and drop its web sidebar/top bar so the
  // form fits the in-app view. applicationNameForUserAgent alone isn't honored
  // by the desktop webviews, so we set the full userAgent explicitly.
  String? _ua;

  // Windows webviews (WebView2) are unreliable — open in the real browser, as
  // the Office editor does. The launch URL works there too.
  bool get _useBrowser => Platform.isWindows;

  static final _driveFile = RegExp(r'^/file/([0-9a-fA-F-]{36})$');
  // Posta Form's downloads: the form definition (Export) and the responses CSV.
  static final _download = RegExp(r'^/api/v1/forms/[0-9a-fA-F-]{36}/(definition|responses/export)$');
  bool _downloading = false;

  @override
  void initState() {
    super.initState();
    _title = widget.file?.name;
    if (!_useBrowser) _resolveUserAgent();
    _fetchUrl();
  }

  // Build "<default UA> PostaDriveApp" so Posta Form recognises the in-app
  // viewer on every platform (the default UA keeps the real browser engine, so
  // SSO and Posta Form still render normally). Only needed for the in-app
  // webview; Windows opens in the external browser.
  Future<void> _resolveUserAgent() async {
    try {
      final base = await inapp.InAppWebViewController.getDefaultUserAgent();
      if (mounted) setState(() => _ua = base.contains('PostaDriveApp') ? base : '$base PostaDriveApp');
    } catch (_) {
      if (mounted) setState(() => _ua = 'PostaDriveApp'); // last resort
    }
  }

  Future<void> _fetchUrl() async {
    setState(() { _loadingUrl = true; _error = null; _pageLoading = true; });
    try {
      final api = context.read<DriveAccountManager>().activeApi!;
      final url = await api.formsLaunchUrl(fileId: widget.file?.id, parentId: widget.file == null ? widget.parentId : null);
      if (!mounted) return;
      setState(() { _url = url; _loadingUrl = false; });
      if (_useBrowser) await _openInBrowser();
    } catch (e) {
      if (mounted) {
        setState(() {
          _loadingUrl = false;
          _error = (e is DriveException && e.isNotFound)
              ? 'This form isn\'t available. It may have been moved to the trash, or you no longer have access.'
              : friendlyError(e);
        });
      }
    }
  }

  Future<void> _openInBrowser() async {
    if (_url == null) return;
    try {
      await launchUrl(Uri.parse(_url!), mode: LaunchMode.externalApplication);
      if (mounted) setState(() => _opened = true);
      _url = null; // a launch code works once; reopening asks for a new one
    } catch (_) {}
  }

  /// Keeps navigation inside Posta Form; Drive links close the form (and ask
  /// for the share sheet when it was "Share in Posta Drive").
  inapp.NavigationActionPolicy _route(inapp.WebUri? u) {
    if (u == null || (!u.isScheme('http') && !u.isScheme('https'))) return inapp.NavigationActionPolicy.ALLOW;
    final formsHost = _url == null ? null : Uri.tryParse(_url!)?.host;
    if (formsHost != null && u.host == formsHost && _download.hasMatch(u.path)) {
      _saveDownload(u); // a file, not a page: fetch it and hand it to the system viewer
      return inapp.NavigationActionPolicy.CANCEL;
    }
    if (formsHost == null || u.host == formsHost) return inapp.NavigationActionPolicy.ALLOW;
    final driveHost = Uri.tryParse(context.read<DriveAccountManager>().activeAccount?.serverUrl ?? '')?.host;
    if (u.host == driveHost) {
      final m = _driveFile.firstMatch(u.path);
      final share = m != null && u.queryParameters['share'] == '1';
      Navigator.of(context).maybePop(DriveFormResult(shareFileId: share ? m.group(1) : null));
    }
    // Anything else (outside links) stays closed in the app (App Review 3.1.1).
    return inapp.NavigationActionPolicy.CANCEL;
  }

  /// Downloads a Posta Form file with this viewer's session (its cookies) and
  /// opens it in the system viewer, which offers Share / Save to Files.
  Future<void> _saveDownload(inapp.WebUri u) async {
    if (_downloading) return;
    setState(() => _downloading = true);
    try {
      final cookies = await inapp.CookieManager.instance().getCookies(url: u);
      final res = await http.get(Uri.parse(u.toString()), headers: {
        'Cookie': cookies.map((c) => '${c.name}=${c.value}').join('; '),
      });
      if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
      final cd = res.headers['content-disposition'] ?? '';
      final m = RegExp(r'filename="?([^";]+)"?').firstMatch(cd);
      var name = m?.group(1) ?? (u.path.endsWith('/definition') ? 'form.json' : 'responses.csv');
      if (!mounted) return;
      final file = await AccountTempFiles.file(context.read<DriveAccountManager>().activeAccount!.id, name);
      await file.writeAsBytes(res.bodyBytes, flush: true);
      await OpenFilex.open(file.path);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not download: ${friendlyError(e)}'), backgroundColor: AppColors.filePdf));
      }
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = _title ?? (widget.file == null ? 'New form' : 'Form');
    return Scaffold(
      backgroundColor: AppColors.grey98,
      appBar: AppBar(
        titleSpacing: 0,
        title: Row(children: [
          const FormFileIcon(size: 26),
          const SizedBox(width: 10),
          Expanded(child: Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis)),
        ]),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.heading,
        elevation: 0,
        scrolledUnderElevation: 0.5,
      ),
      body: _loadingUrl
          ? _busy(widget.file == null ? 'Starting a new form…' : 'Opening form…')
          : _error != null
              ? _errorView()
              : _useBrowser
                  ? _browserView()
                  : _ua == null
                  ? _busy(widget.file == null ? 'Starting a new form…' : 'Opening form…')
                  : Stack(children: [
                      inapp.InAppWebView(
                        initialUrlRequest: inapp.URLRequest(url: inapp.WebUri(_url!)),
                        // Android phones always get Posta Form's phone layout.
                        initialUserScripts: UnmodifiableListView<inapp.UserScript>([
                          if (isAndroidPhone(context))
                            inapp.UserScript(
                              source: formsPhoneViewportJs,
                              injectionTime: inapp.UserScriptInjectionTime.AT_DOCUMENT_START,
                            ),
                        ]),
                        initialSettings: inapp.InAppWebViewSettings(
                          javaScriptEnabled: true,
                          transparentBackground: true,
                          useShouldOverrideUrlLoading: true,
                          useOnDownloadStart: true,
                          userAgent: _ua,
                          applicationNameForUserAgent: 'PostaDriveApp',
                          // Keep this form's session to this screen.
                          incognito: false,
                        ),
                        shouldOverrideUrlLoading: (controller, action) async => _route(action.request.url),
                        onCreateWindow: (controller, action) async {
                          _route(action.request.url);
                          return false;
                        },
                        onDownloadStartRequest: (controller, req) async => _saveDownload(req.url),
                        onTitleChanged: (controller, t) {
                          // Posta Form sets "<form title>" or "Posta Form — WorldPosta".
                          if (t != null && t.isNotEmpty && !t.startsWith('Posta Form') && mounted) setState(() => _title = t);
                        },
                        onLoadStop: (controller, url) async {
                          if (mounted) setState(() => _pageLoading = false);
                        },
                      ),
                      if (_pageLoading) Container(color: AppColors.white, child: _busy('Loading…')),
                      if (_downloading)
                        const Positioned(left: 0, right: 0, top: 0, child: LinearProgressIndicator(minHeight: 3, color: AppColors.green700)),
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
            const FormFileIcon(size: 56),
            const SizedBox(height: 16),
            Text(
              _opened ? 'The form is open in your browser.' : 'Ready to open in your browser.',
              style: const TextStyle(color: AppColors.body, fontSize: 14),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              onPressed: _opened ? _fetchUrl : _openInBrowser,
              icon: const Icon(Icons.open_in_browser, size: 18),
              label: Text(_opened ? 'Open again' : 'Open in browser'),
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('Done', style: TextStyle(color: AppColors.muted))),
          ]),
        ),
      );

  Widget _errorView() => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const FormFileIcon(size: 56),
            const SizedBox(height: 16),
            Text(_error!, style: const TextStyle(color: AppColors.body, fontSize: 14), textAlign: TextAlign.center),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              onPressed: _fetchUrl,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('Try again'),
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
            ),
          ]),
        ),
      );
}
