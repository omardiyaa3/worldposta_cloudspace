// drive_google_screen.dart — the "Google Drive" section.
//
// Two ways in (DriveGoogleConnect):
//  • Browse (full read access, conn.fullAccess): the whole Google Drive is
//    listed here — My Drive, Shared with me, folders, search — and the user
//    ticks what to copy. The only way on iPhone, iPad and Mac, where Google's
//    picker can't reach the Google account (Safari blocks its cookies).
//  • Picker (drive.file): only what was picked in Google's picker is listed;
//    "Add from Google Drive" opens it (Android, Windows, Linux).
// Then: open an item in Google, or copy items into Posta Drive (an import job).

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../config/theme.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_api.dart';
import '../../services/drive/drive_cache.dart';
import '../../services/drive/drive_client.dart';
import '../../services/drive/drive_google_connect.dart';
import 'drive_files_screen.dart' show pickDriveFolder;

const _googleFolderMime = 'application/vnd.google-apps.folder';

class DriveGoogleScreen extends StatefulWidget {
  /// Injected in tests; otherwise the active account's API / server.
  final DriveApi? api;
  final String? serverUrl;
  final Future<bool> Function(Uri)? launcher;
  final Future<GoogleConnectResult> Function(DriveApi api, String serverUrl)? connector;
  /// "Browse my Google Drive" connect (full access); injected in tests.
  final Future<GoogleConnectResult> Function(DriveApi api, String serverUrl)? fullConnector;
  /// Overrides whether Google's picker is offered (tests).
  final bool? pickerWorks;
  const DriveGoogleScreen(
      {super.key, this.api, this.serverUrl, this.launcher, this.connector, this.fullConnector, this.pickerWorks});

  @override
  State<DriveGoogleScreen> createState() => _DriveGoogleScreenState();
}

class _DriveGoogleScreenState extends State<DriveGoogleScreen> {
  GoogleConnection? _conn;
  bool _loading = true;
  String? _error;
  final List<({String id, String name})> _path = []; // empty = top level
  List<GoogleItem> _items = [];
  String _next = '';
  bool _loadingMore = false;
  // Ticked items; kept while moving between folders when browsing.
  final Map<String, GoogleItem> _selected = {};
  bool _connecting = false;
  bool _shared = false; // "Shared with me" tab (browse mode)
  String _query = ''; // search being shown (browse mode)
  final _searchCtrl = TextEditingController();

  bool get _full => _conn?.fullAccess ?? false;
  bool get _pickerWorks => widget.pickerWorks ?? DriveGoogleConnect.pickerWorks;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  DriveApi get _api => widget.api ?? context.read<DriveAccountManager>().activeApi!;
  String get _server => widget.serverUrl ?? context.read<DriveAccountManager>().activeAccount?.serverUrl ?? '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _launch(Uri u) async {
    final l = widget.launcher;
    if (l != null) {
      await l(u);
      return;
    }
    await launchUrl(u, mode: LaunchMode.externalApplication);
  }

  /// Connect with full access: browse the whole Google Drive here.
  Future<void> _connectFull() => _connect(full: true);

  /// Connect Google Drive if needed, then Google's picker (or, [full], the
  /// "browse my Google Drive" permission); reload afterwards.
  Future<void> _connect({bool full = false}) async {
    if (_connecting) return;
    setState(() => _connecting = true);
    try {
      final run = full
          ? (widget.fullConnector ?? (DriveApi a, String s) => DriveGoogleConnect.run(a, s, full: true))
          : (widget.connector ?? DriveGoogleConnect.run);
      final r = await run(_api, _server);
      switch (r.status) {
        case GoogleConnectStatus.picked:
          _snack(r.count == 1 ? 'Added 1 item from Google Drive.' : 'Added ${r.count} items from Google Drive.');
        case GoogleConnectStatus.connected:
          _snack('Google Drive is connected.');
        case GoogleConnectStatus.cancelled:
          break;
        case GoogleConnectStatus.error:
          _snack('Couldn’t connect Google Drive. Please try again.', ok: false);
      }
      if (r.status != GoogleConnectStatus.cancelled || !(_conn?.connected ?? false)) {
        _path.clear();
        await _load();
      } else {
        // Cancelled: stay where you were, but refresh — on iPhone the picker
        // runs in Safari, and coming back without the return link may still
        // have added items.
        await _reload();
      }
    } catch (e) {
      _snack('Couldn’t open Google Drive: ${friendlyError(e)}', ok: false);
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  Future<void> _disconnect() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Disconnect Google Drive?'),
        content: const Text('Posta Drive will no longer see the files you chose in Google Drive. '
            'Copies already in Posta Drive stay. You can connect again any time.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Disconnect')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _api.googleDisconnect();
      _path.clear();
      await _load();
    } catch (e) {
      _snack('Couldn’t disconnect: ${friendlyError(e)}', ok: false);
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final conn = await _api.googleConnection();
      _conn = conn;
      if (conn.connected) await _browse(reset: true);
    } catch (e) {
      _error = friendlyError(e);
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _browse({bool reset = false}) async {
    try {
      final page = await _api.googleBrowse(
        folder: _path.isEmpty ? null : _path.last.id,
        pageToken: reset ? null : _next,
        shared: _full && _shared,
        query: _full ? _query : null,
      );
      if (!mounted) return;
      setState(() {
        _items = reset ? page.items : [..._items, ...page.items];
        _next = page.nextPageToken;
        if (reset && !_full) _selected.clear();
      });
    } on DriveException catch (e) {
      // Google access expired or was revoked → back to "connect".
      if (e.code == 'not_connected') {
        if (mounted) {
          setState(() => _conn = GoogleConnection(configured: true, connected: false, email: _conn?.email));
        }
        return;
      }
      rethrow;
    }
  }

  /// Browse mode: My Drive or Shared with me (clears a search).
  Future<void> _tab(bool shared) async {
    _shared = shared;
    _query = '';
    _searchCtrl.clear();
    _path.clear();
    await _reload();
  }

  Future<void> _search(String q) async {
    _query = q.trim();
    _path.clear();
    await _reload();
  }

  Future<void> _enter(GoogleItem f) async {
    _path.add((id: f.id, name: f.name));
    await _reload();
  }

  Future<void> _up(int toLength) async {
    _path.removeRange(toLength, _path.length);
    await _reload();
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await _browse(reset: true);
    } catch (e) {
      _error = friendlyError(e);
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _more() async {
    setState(() => _loadingMore = true);
    try {
      await _browse();
    } catch (e) {
      _snack(friendlyError(e), ok: false);
    }
    if (mounted) setState(() => _loadingMore = false);
  }

  void _snack(String m, {bool ok = true}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(m), backgroundColor: ok ? AppColors.green700 : AppColors.filePdf));
  }

  Future<void> _copy(List<GoogleItem> items) async {
    if (items.isEmpty) return;
    final dest = await pickDriveFolder(context, _api,
        title: items.length == 1 ? 'Copy "${items.first.name}" to…' : 'Copy ${items.length} items to…',
        actionLabel: 'Copy here');
    if (dest == null) return;
    try {
      await _api.googleImport(items.map((i) => i.id).toList(), targetFolderId: dest == 'root' ? null : dest);
      if (!mounted) return;
      setState(() => _selected.clear());
      final n = items.length;
      _snack('Copying $n item${n == 1 ? '' : 's'} to Posta Drive. They’ll appear there in a moment.');
      // The copies land in a moment; drop cached listings so they show up.
      try {
        context.read<DriveCache>().clearFolderCache(dest == 'root' ? null : dest);
      } catch (_) {}
    } catch (e) {
      _snack('Could not start the copy: ${friendlyError(e)}', ok: false);
    }
  }

  // ── UI ──────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final isMobile = MediaQuery.of(context).size.width < 600;
    final pad = EdgeInsets.symmetric(horizontal: isMobile ? 12 : 24, vertical: 12);
    if (_loading && _conn == null) {
      return const Center(child: CircularProgressIndicator(color: AppColors.green700, strokeWidth: 2));
    }
    final conn = _conn;
    if (conn == null) return _message(Icons.cloud_off, _error ?? 'Could not load Google Drive.', retry: true);
    if (!conn.configured) {
      return _message(Icons.cloud_off, 'Google Drive isn’t available on this server yet — ask your administrator.');
    }
    if (!conn.connected) return _notConnected();

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: pad,
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              const Text('Google Drive', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: AppColors.heading)),
              if (conn.email != null && conn.email!.isNotEmpty)
                Text('Connected as ${conn.email}', style: const TextStyle(fontSize: 12, color: AppColors.muted)),
            ]),
            Row(mainAxisSize: MainAxisSize.min, children: [
              if (!_full && _pickerWorks)
                OutlinedButton.icon(
                  onPressed: _connecting ? null : _connect,
                  icon: _connecting
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.add, size: 18),
                  label: const Text('Add from Google Drive'),
                ),
              IconButton(tooltip: 'Refresh', onPressed: _reload, icon: const Icon(Icons.refresh, color: AppColors.azure47)),
              PopupMenuButton<String>(
                tooltip: 'More',
                icon: const Icon(Icons.more_vert, color: AppColors.muted),
                onSelected: (_) => _disconnect(),
                itemBuilder: (_) => const [PopupMenuItem(value: 'disconnect', child: Text('Disconnect Google Drive'))],
              ),
            ]),
          ],
        ),
      ),
      if (!_full) _browseOffer(pad),
      if (_full) _browseBar(pad),
      if (_path.isNotEmpty) _breadcrumb(pad),
      if (_selected.isNotEmpty) _selectionBar(pad),
      const Divider(height: 1),
      Expanded(child: _list()),
    ]);
  }

  /// Picker access: offer browsing the whole Google Drive instead (the only
  /// way on Apple devices).
  Widget _browseOffer(EdgeInsets pad) => Container(
        margin: EdgeInsets.fromLTRB(pad.left, 0, pad.right, 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: AppColors.grey96, borderRadius: BorderRadius.circular(10)),
        child: Row(children: [
          Expanded(
            child: Text(
              _pickerWorks
                  ? 'See your whole Google Drive here and tick what to copy.'
                  : 'Let Posta Drive list your Google Drive here, then tick what to copy.',
              style: const TextStyle(fontSize: 13, color: AppColors.body),
            ),
          ),
          const SizedBox(width: 8),
          ElevatedButton(
            onPressed: _connecting ? null : _connectFull,
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.green700, foregroundColor: AppColors.white),
            child: const Text('Browse'),
          ),
        ]),
      );

  /// Browse mode: My Drive / Shared with me, and search.
  Widget _browseBar(EdgeInsets pad) => Padding(
        padding: EdgeInsets.fromLTRB(pad.left, 0, pad.right, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('My Drive')),
              ButtonSegment(value: true, label: Text('Shared with me')),
            ],
            selected: {_shared},
            showSelectedIcon: false,
            onSelectionChanged: (s) => _tab(s.first),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _searchCtrl,
            textInputAction: TextInputAction.search,
            onSubmitted: _search,
            decoration: InputDecoration(
              isDense: true,
              hintText: 'Search Google Drive',
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(tooltip: 'Clear search', icon: const Icon(Icons.close, size: 18), onPressed: () => _tab(_shared)),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            ),
          ),
        ]),
      );

  Widget _breadcrumb(EdgeInsets pad) => Padding(
        padding: EdgeInsets.only(left: pad.left - 8, right: pad.right, bottom: 4),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            IconButton(
              tooltip: 'Back',
              icon: const Icon(Icons.arrow_back, size: 20),
              onPressed: () => _up(_path.length - 1),
            ),
            TextButton(
                onPressed: () => _up(0),
                child: Text(!_full ? 'Google Drive' : _query.isNotEmpty ? 'Search' : _shared ? 'Shared with me' : 'My Drive')),
            for (var i = 0; i < _path.length; i++) ...[
              const Icon(Icons.chevron_right, size: 16, color: AppColors.muted),
              TextButton(
                onPressed: i == _path.length - 1 ? null : () => _up(i + 1),
                child: Text(_path[i].name, overflow: TextOverflow.ellipsis),
              ),
            ],
          ]),
        ),
      );

  Widget _selectionBar(EdgeInsets pad) => Container(
        color: AppColors.greenActiveBg,
        padding: EdgeInsets.symmetric(horizontal: pad.left, vertical: 6),
        child: Row(children: [
          Text('${_selected.length} selected', style: const TextStyle(fontWeight: FontWeight.w600, color: AppColors.heading)),
          const Spacer(),
          TextButton(onPressed: () => setState(_selected.clear), child: const Text('Clear')),
          const SizedBox(width: 4),
          ElevatedButton.icon(
            onPressed: () => _copy(_selected.values.toList()),
            icon: const Icon(Icons.drive_folder_upload, size: 18),
            label: const Text('Copy to Posta Drive'),
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.green700, foregroundColor: AppColors.white),
          ),
        ]),
      );

  Widget _list() {
    if (_loading) return const Center(child: CircularProgressIndicator(color: AppColors.green700, strokeWidth: 2));
    if (_error != null) return _message(Icons.error_outline, _error!, retry: true);
    if (_items.isEmpty) {
      return _message(
        Icons.add_to_drive,
        _full
            ? (_query.isNotEmpty ? 'Nothing in your Google Drive has that name.' : 'Nothing here.')
            : _path.isEmpty
                ? (_pickerWorks
                    ? 'Nothing from Google Drive yet. Use “Add from Google Drive” to choose files and folders.'
                    : 'Tap “Browse” to see your Google Drive here.')
                : 'This folder is empty, or Google didn’t give access to what’s inside.',
      );
    }
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView.separated(
        itemCount: _items.length + (_next.isNotEmpty ? 1 : 0),
        separatorBuilder: (_, __) => const Divider(height: 1, indent: 64),
        itemBuilder: (_, i) {
          if (i == _items.length) {
            return Padding(
              padding: const EdgeInsets.all(12),
              child: Center(
                child: _loadingMore
                    ? const CircularProgressIndicator(strokeWidth: 2, color: AppColors.green700)
                    : TextButton(onPressed: _more, child: const Text('Load more')),
              ),
            );
          }
          return _row(_items[i]);
        },
      ),
    );
  }

  Widget _row(GoogleItem f) {
    final selected = _selected.containsKey(f.id);
    final sub = [
      if (f.modifiedAt != null) DateFormat('MMM d, y').format(f.modifiedAt!.toLocal()),
      if (!f.isFolder && f.size > 0) _size(f.size),
    ].join('  ·  ');
    return ListTile(
      selected: selected,
      selectedTileColor: AppColors.greenActiveBg,
      leading: Row(mainAxisSize: MainAxisSize.min, children: [
        Checkbox(
          value: selected,
          activeColor: AppColors.green700,
          onChanged: (v) => setState(() => v == true ? _selected[f.id] = f : _selected.remove(f.id)),
        ),
        Icon(_icon(f), color: _iconColor(f), size: 26),
      ]),
      title: Text(f.name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, color: AppColors.heading)),
      subtitle: sub.isEmpty ? null : Text(sub, style: const TextStyle(fontSize: 11, color: AppColors.muted)),
      onTap: () => f.isFolder ? _enter(f) : _launch(Uri.parse(f.webViewLink)),
      trailing: PopupMenuButton<String>(
        icon: const Icon(Icons.more_horiz, color: AppColors.muted),
        onSelected: (v) {
          switch (v) {
            case 'open':
              f.isFolder ? _enter(f) : _launch(Uri.parse(f.webViewLink));
            case 'google':
              _launch(Uri.parse(f.webViewLink));
            case 'copy':
              _copy([f]);
          }
        },
        itemBuilder: (_) => [
          PopupMenuItem(
              value: 'open',
              child: Row(children: [
                const Icon(Icons.open_in_new, size: 16, color: AppColors.body),
                const SizedBox(width: 8),
                Text(f.isFolder ? 'Open' : 'Open in Google'),
              ])),
          if (f.isFolder)
            const PopupMenuItem(
                value: 'google',
                child: Row(children: [Icon(Icons.public, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Open in Google')])),
          const PopupMenuItem(
              value: 'copy',
              child: Row(children: [
                Icon(Icons.drive_folder_upload, size: 16, color: AppColors.body),
                SizedBox(width: 8),
                Text('Copy to Posta Drive'),
              ])),
        ],
      ),
    );
  }

  Widget _notConnected() => _message(
        Icons.add_to_drive,
        'Connect your Google account to see your Google Drive here and copy files into Posta Drive. '
        'Posta Drive never changes anything in your Google Drive.',
        action: Column(mainAxisSize: MainAxisSize.min, children: [
          ElevatedButton.icon(
            onPressed: _connecting ? null : _connectFull,
            icon: _connecting
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.white))
                : const Icon(Icons.link, size: 18),
            label: const Text('Connect and browse my Google Drive'),
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.green700, foregroundColor: AppColors.white),
          ),
          if (_pickerWorks) ...[
            const SizedBox(height: 8),
            TextButton(
              onPressed: _connecting ? null : _connect,
              child: const Text('Or only share the files I choose'),
            ),
          ],
        ]),
      );

  Widget _message(IconData icon, String text, {Widget? action, bool retry = false, String retryLabel = 'Try again'}) =>
      Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 48, color: AppColors.azure84),
              const SizedBox(height: 12),
              Text(text, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.body, fontSize: 14)),
              if (action != null) ...[const SizedBox(height: 16), action],
              if (retry) ...[
                const SizedBox(height: 8),
                TextButton(onPressed: _load, child: Text(retryLabel)),
              ],
            ]),
          ),
        ),
      );

  static IconData _icon(GoogleItem f) {
    if (f.isFolder || f.mimeType == _googleFolderMime) return Icons.folder;
    final m = f.mimeType;
    if (m.contains('document') || m.contains('word')) return Icons.description;
    if (m.contains('spreadsheet') || m.contains('excel') || m.contains('csv')) return Icons.grid_on;
    if (m.contains('presentation') || m.contains('powerpoint')) return Icons.slideshow;
    if (m == 'application/pdf') return Icons.picture_as_pdf;
    if (m.startsWith('image/')) return Icons.image;
    if (m.startsWith('video/')) return Icons.movie;
    if (m.startsWith('audio/')) return Icons.audiotrack;
    return Icons.insert_drive_file;
  }

  static Color _iconColor(GoogleItem f) {
    if (f.isFolder) return AppColors.green800;
    final m = f.mimeType;
    if (m.contains('document') || m.contains('word')) return AppColors.fileDocx;
    if (m.contains('spreadsheet') || m.contains('excel') || m.contains('csv')) return AppColors.fileXlsx;
    if (m.contains('presentation') || m.contains('powerpoint')) return AppColors.filePptx;
    if (m == 'application/pdf') return AppColors.filePdf;
    if (m.startsWith('image/')) return AppColors.filePng;
    if (m.startsWith('video/') || m.startsWith('audio/')) return AppColors.fileMedia;
    return AppColors.fileDefault;
  }

  static String _size(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}
