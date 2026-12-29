// drive_files_screen.dart — browse + file operations against the new Drive.
//
// Handles all list modes (files/recent/starred/shared/trash). Files mode is a
// UUID-addressed tree: navigate by parent_id, breadcrumbs from GET /files/{id}/path.
// Operations go through the active account's DriveApi so requests always carry
// the right token (isolation).

import 'dart:async';
import 'dart:io';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:mime/mime.dart';
import 'package:provider/provider.dart';

import '../../config/theme.dart';
import '../../models/drive_file.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_api.dart';
import '../../services/drive/drive_cache.dart';
import '../../services/drive/drive_offline_store.dart' show isOfflineError;
import '../../services/drive/drive_client.dart';
import '../../services/drive/safe_paths.dart';
import '../../widgets/file_type_badge.dart';
import 'drive_file_preview.dart';
import 'drive_open_file.dart';
import '../../services/drive/posta_photo.dart';
import 'drive_file_actions.dart';
import 'drive_file_sheets.dart';
import 'drive_share_sheet.dart';

enum DriveViewMode { files, recent, starred, shared, trash, pinned, shortcuts, tag }

enum _SortCol { name, date, size }

class DriveFilesScreen extends StatefulWidget {
  final DriveViewMode mode;
  final ValueChanged<Future<void> Function()>? onRefreshReady;
  final ValueChanged<VoidCallback>? onNewMenuReady; // hands the shell a "New" trigger
  final DriveTag? tag; // mode == tag: the tag whose files are listed
  // When set (files mode), the screen opens inside this folder instead of the
  // drive root — used to jump straight to a folder from search results.
  final DriveFile? initialFolder;
  const DriveFilesScreen({super.key, this.mode = DriveViewMode.files, this.onRefreshReady, this.onNewMenuReady, this.tag, this.initialFolder});

  @override
  State<DriveFilesScreen> createState() => _DriveFilesScreenState();
}

class _DriveFilesScreenState extends State<DriveFilesScreen> {
  // Current folder (files mode). null = root.
  String? _parentId;
  DriveFile? _currentFolder; // the folder we've drilled into (for its permission)
  List<DrivePathNode> _crumbs = [];
  List<DriveFile> _files = [];
  bool _loading = true;
  bool _busy = false;
  String? _error;
  bool _showSharedByMe = false;
  Set<String> _pinnedIds = {}; // for the Pin / Unpin menu item

  // Upload progress (tus).
  bool _uploading = false;
  bool _uploadCancel = false;
  String _uploadName = '';
  int _uploadSent = 0;
  int _uploadTotal = 0;
  int _uploadIndex = 0;
  int _uploadCount = 0;

  // View + sort + selection + drag.
  bool _isGrid = true;
  _SortCol _sortCol = _SortCol.name;
  bool _sortAsc = true;
  // Recent is time-ordered by the server (newest first); keep that order until
  // the user explicitly picks a sort column, so a just-created file stays on top
  // instead of being re-sorted alphabetically.
  bool _userSorted = false;
  // Ids of items also shared with me, so My Drive can mark a folder/file that
  // another person owns (it shows in both My Drive and Shared with me).
  Set<String> _sharedWithMeIds = const {};
  void _refreshSharedIdx() {
    if (_isFiles) _sharedWithMeIds = _cache.sharedWithMe.map((f) => f.id).toSet();
  }
  final Set<String> _selected = {};
  bool _selectMode = false; // header "Select" toggled on (checkboxes visible)
  bool get _selecting => _selectMode || _selected.isNotEmpty;
  bool _dragging = false;

  void _exitSelect() => setState(() { _selectMode = false; _selected.clear(); });
  void _toggleSelectMode() => setState(() { if (_selectMode || _selected.isNotEmpty) { _selectMode = false; _selected.clear(); } else { _selectMode = true; } });

  DriveApi get _api => context.read<DriveAccountManager>().activeApi!;
  DriveCache get _cache => context.read<DriveCache>();
  /// Files with a copy on this device (badge; they open offline).
  Set<String> _kept = const {};

  bool get _isTrash => widget.mode == DriveViewMode.trash;
  bool get _isFiles => widget.mode == DriveViewMode.files;

  // Permission helpers. For items you own (your own Files/Recent/Starred) the
  // server sends no role → myRole/canEdit are null → treat as owner (all actions).
  // For items shared WITH you, they reflect your granted role, so we hide actions
  // your role can't perform (e.g. a viewer sees no rename/move/delete/share).
  bool _canWrite(DriveFile f) => f.canEdit ?? true; // editor+  → rename/move/delete
  bool _canManage(DriveFile f) => (f.myRole?.rank ?? 99) >= DriveRole.manager.rank; // manager+ → share/expiration

  // Whether the CURRENT location accepts new files/folders. Inside a folder we
  // honour THAT folder's permission — even in "My Files", because folders shared
  // with you (incl. view-only) show up there too. At a list root: your own drive
  // (Files) yes; the Shared/Recent/Starred/Trash lists never. This hides
  // Upload/New/drag-drop when you're viewing a folder you can't write to.
  bool get _canCreateHere {
    if (_currentFolder != null) return _currentFolder!.canEdit ?? true;
    return _isFiles;
  }

  @override
  void initState() {
    super.initState();
    // Jumped into a folder from search: list that folder and load its path.
    if (widget.initialFolder != null) {
      _parentId = widget.initialFolder!.id;
      _currentFolder = widget.initialFolder;
      _loadCrumbsFor(widget.initialFolder!.id);
    }
    _load();
    _loadPinned();
    _api.formsEnabled().then((on) { if (mounted && on != _formsOn) setState(() => _formsOn = on); });
    _api.photoEnabled().then((on) { if (mounted && on != _photoOn) setState(() => _photoOn = on); });
    _api.notesEnabled().then((on) { if (mounted && on != _notesOn) setState(() => _notesOn = on); });
    _api.primeFileIcons(); // mirror Drive's Word/Excel/PowerPoint marks (once per run)
    // Keep the open list in step with changes made elsewhere (the sync client,
    // the web, another device, the background poll) so items appear or vanish
    // without having to leave the page and come back. The listener mirrors the
    // cache (no network); the timer keeps the current folder's cache fresh —
    // the root list and the recent/shared/starred/trash lists are already
    // refreshed by the cache's own 30s poll.
    _cacheRef = _cache;
    _cacheRef!.addListener(_onCacheChanged);
    _folderPoll = Timer.periodic(const Duration(seconds: 20), (_) {
      if (!mounted || _uploading || _selectMode || _selected.isNotEmpty) return;
      if (_parentId != null) _cache.refreshFolder(_parentId); // subfolders
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.onRefreshReady?.call(_refresh);
      widget.onNewMenuReady?.call(_showNewMenu);
    });
  }

  Timer? _folderPoll;
  DriveCache? _cacheRef;

  @override
  void dispose() {
    _folderPoll?.cancel();
    _cacheRef?.removeListener(_onCacheChanged);
    super.dispose();
  }

  // Mirror the cache the background poll/refresh keeps fresh into the open list,
  // without a network call. Skipped while the user is mid-interaction (an
  // upload, a selection) or a load is already running, so it never clobbers
  // those. pinned/shortcuts/tag are listed live and refreshed on reopen.
  void _onCacheChanged() {
    if (!mounted || _loading || _uploading || _selectMode || _selected.isNotEmpty) return;
    List<DriveFile>? next;
    if (!_isFiles && _parentId != null) {
      next = _cache.cachedFolder(_parentId);
    } else {
      switch (widget.mode) {
        case DriveViewMode.files:
          next = _cache.cachedFolder(_parentId);
        case DriveViewMode.recent:
          next = _cache.recentFiles;
        case DriveViewMode.starred:
          next = _cache.starredFiles;
        case DriveViewMode.shared:
          next = _showSharedByMe ? _cache.sharedByMe : _cache.sharedWithMe;
        case DriveViewMode.trash:
          next = _cache.trashFiles;
        case DriveViewMode.pinned:
        case DriveViewMode.shortcuts:
        case DriveViewMode.tag:
          return;
      }
    }
    if (next == null) return;
    _refreshSharedIdx();
    final sorted = _sorted(next);
    if (!_sameList(sorted, _files)) setState(() => _files = sorted);
  }

  bool _sameList(List<DriveFile> a, List<DriveFile> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id || a[i].updatedAt != b[i].updatedAt) return false;
    }
    return true;
  }

  /// Whether this Drive offers Posta Form (the "Form" tile in New).
  bool _formsOn = false;

  /// Whether this Drive offers Posta Photo ("Photo" in New, "Edit in Posta
  /// Photo" on pictures).
  bool _photoOn = false;

  /// Whether this Drive offers Posta Note ("Note" in New; NoteMIME items open
  /// in the Posta Note app).
  bool _notesOn = false;

  /// The "New" menu — shared by the header buttons and the sidebar "New"
  /// button: a tidy grid (Upload, Folder, then Document / Spreadsheet /
  /// Presentation / Form) plus "Other file…" for text and Markdown. Acts on
  /// the current folder, so it's blocked when you can't write there.
  void _showNewMenu() {
    if (!_canCreateHere) {
      _snack('You don\'t have permission to add items in this folder.', ok: false);
      return;
    }
    void go(BuildContext ctx, VoidCallback fn) { Navigator.pop(ctx); fn(); }
    // Re-check any feature still off: a transient network error during the
    // one-shot startup check can leave Studio/Note/Form hidden until a restart.
    // These calls cache only on success, so a retry here recovers them, and the
    // open sheet updates when a late result arrives.
    StateSetter? setSheet;
    var sheetOpen = true;
    void refreshSheet() { if (sheetOpen) setSheet?.call(() {}); }
    void recheckFeatures() {
      if (!_formsOn) _api.formsEnabled().then((on) { if (on && mounted) { setState(() => _formsOn = true); refreshSheet(); } });
      if (!_photoOn) _api.photoEnabled().then((on) { if (on && mounted) { setState(() => _photoOn = true); refreshSheet(); } });
      if (!_notesOn) _api.notesEnabled().then((on) { if (on && mounted) { setState(() => _notesOn = true); refreshSheet(); } });
    }
    recheckFeatures();
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      backgroundColor: AppColors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, ss) {
        setSheet = ss;
        return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('New', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: AppColors.heading)),
            const SizedBox(height: 14),
            _NewGrid(children: [
              _NewTile(icon: const Icon(Icons.upload_rounded, color: AppColors.green800, size: 26), tint: AppColors.green700, label: 'Upload', onTap: () => go(ctx, _upload)),
              _NewTile(icon: const Icon(Icons.create_new_folder_rounded, color: AppColors.green800, size: 26), tint: AppColors.green700, label: 'Folder', onTap: () => go(ctx, _createFolder)),
            ]),
            const SizedBox(height: 18),
            const Text('Create', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.muted)),
            const SizedBox(height: 10),
            _NewGrid(children: [
              _NewTile(icon: const OfficeFileIcon(extension: 'docx', size: 30), tint: AppColors.green700, label: 'Document', onTap: () => go(ctx, () => _createOffice('docx', 'Document'))),
              _NewTile(icon: const OfficeFileIcon(extension: 'xlsx', size: 30), tint: AppColors.green700, label: 'Spreadsheet', onTap: () => go(ctx, () => _createOffice('xlsx', 'Spreadsheet'))),
              _NewTile(icon: const OfficeFileIcon(extension: 'pptx', size: 30), tint: AppColors.green700, label: 'Presentation', onTap: () => go(ctx, () => _createOffice('pptx', 'Presentation'))),
              if (_formsOn)
                _NewTile(icon: const FormFileIcon(size: 30), tint: FormFileIcon.lime, label: 'Form', onTap: () => go(ctx, _createForm)),
              if (_photoOn)
                _NewTile(icon: const PhotoAppIcon(size: 28), tint: AppColors.green700, label: 'Studio', onTap: () => go(ctx, () => openDrivePhoto(context, folderId: _parentId))),
              if (_notesOn)
                _NewTile(icon: const NoteAppIcon(size: 28), tint: const Color(0xFF679A41), label: 'Note', onTap: () => go(ctx, () => openDriveNote(context))),
            ]),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => go(ctx, _createFile),
                icon: const Icon(Icons.note_add_outlined, size: 18),
                label: const Text('Other file…'),
                style: TextButton.styleFrom(foregroundColor: AppColors.muted, padding: const EdgeInsets.symmetric(horizontal: 4)),
              ),
            ),
          ]),
        ),
        );
        },
      ),
    ).whenComplete(() => sheetOpen = false);
  }

  /// New Document / Spreadsheet / Presentation: ask for a name, create, open.
  Future<void> _createOffice(String kind, String label) async {
    final name = (await _promptName('New ${label.toLowerCase()}', 'Name', initial: 'Untitled ${label.toLowerCase()}'))?.trim();
    if (name == null || name.isEmpty) return;
    try {
      final f = await _api.createFile(kind, name: name, parentId: _parentId);
      _cache.clearFolderCache(_parentId);
      unawaited(_cache.refreshRecent()); // a new file shows in Recents at once
      await _load();
      if (mounted) _open(f);
    } catch (e) {
      _snack('Failed: ${_friendly(e)}', ok: false);
    }
  }

  /// New Form: Posta Form's chooser (blank or a template) for this folder,
  /// inside the app; the list refreshes when you come back.
  Future<void> _createForm() async {
    await openDriveForm(context, parentId: _parentId);
    _cache.clearFolderCache(_parentId);
    unawaited(_cache.refreshRecent()); // a new form shows in Recents at once
    await _load();
  }

  String _friendly(Object e) => friendlyError(e);

  Future<void> _loadPinned() async {
    try {
      final ids = (await _api.listPinned()).map((f) => f.id).toSet();
      if (mounted) setState(() => _pinnedIds = ids);
    } catch (_) {/* best effort: the menu then offers "Pin" */}
  }

  Future<void> _load() async {
    if (mounted) setState(() => _error = null);
    try {
      List<DriveFile> items;
      // Once drilled into a folder (from ANY mode — e.g. opening a folder that's
      // shared with you), list that folder's contents by parent id rather than the
      // mode-specific list. The server enforces visibility, so you only see what
      // you're allowed to.
      if (!_isFiles && _parentId != null) {
        items = await _cache.getFolder(_parentId);
        if (mounted) setState(() { _files = _sorted(items); _loading = false; });
        return;
      }
      switch (widget.mode) {
        case DriveViewMode.files:
          items = await _cache.getFolder(_parentId);
        case DriveViewMode.recent:
          items = _cache.recentFiles;
          if (items.isEmpty && !_cache.isFullyLoaded) items = await _api.listRecent();
        case DriveViewMode.starred:
          items = _cache.starredFiles;
          if (items.isEmpty && !_cache.isFullyLoaded) items = await _api.listStarred();
        case DriveViewMode.shared:
          items = _showSharedByMe ? _cache.sharedByMe : _cache.sharedWithMe;
          if (items.isEmpty && !_cache.isFullyLoaded) {
            items = _showSharedByMe ? await _api.listSharedByMe() : await _api.listSharedWithMe();
          }
        case DriveViewMode.trash:
          items = _cache.trashFiles;
          if (items.isEmpty && !_cache.isFullyLoaded) items = await _api.listTrash();
        case DriveViewMode.pinned:
          items = await _api.listPinned();
          _pinnedIds = items.map((f) => f.id).toSet();
        case DriveViewMode.shortcuts:
          items = await _api.listShortcuts();
        case DriveViewMode.tag:
          items = widget.tag == null ? <DriveFile>[] : await _api.listByTag(widget.tag!.id);
      }
      _refreshSharedIdx();
      if (mounted) {
        setState(() {
          _files = _sorted(items);
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          if (_files.isEmpty) {
            _error = isOfflineError(e)
                ? 'You’re offline. This list hasn’t been opened on this device yet, so it isn’t saved here.'
                : _friendly(e);
          }
          _loading = false;
        });
      }
    }
  }

  // Star state is client-side only (the file list doesn't return it), so mark
  // items by cross-referencing the cached /starred set. The Starred view's own
  // items are all starred by definition.
  List<DriveFile> _markStarred(List<DriveFile> items) {
    if (widget.mode == DriveViewMode.starred) {
      return [for (final f in items) f.isStarred ? f : f.copyWith(isStarred: true)];
    }
    final ids = _cache.starredFiles.map((f) => f.id).toSet();
    if (ids.isEmpty) return items;
    return [for (final f in items) ids.contains(f.id) ? f.copyWith(isStarred: true) : f];
  }

  List<DriveFile> _sorted(List<DriveFile> items) {
    items = _markStarred(items);
    final list = List<DriveFile>.from(items);
    // Recent arrives newest-first from the server; don't re-sort it alphabetically
    // unless the user chose a column — otherwise a new file lands mid-list.
    if (widget.mode == DriveViewMode.recent && !_userSorted) return list;
    list.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1; // dirs first
      int cmp;
      switch (_sortCol) {
        case _SortCol.name:
          cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case _SortCol.date:
          cmp = (a.updatedAt ?? DateTime(2000)).compareTo(b.updatedAt ?? DateTime(2000));
        case _SortCol.size:
          cmp = a.sizeBytes.compareTo(b.sizeBytes);
      }
      return _sortAsc ? cmp : -cmp;
    });
    return list;
  }

  void _setSort(_SortCol col) {
    setState(() {
      _userSorted = true; // the user chose an order; honour it even in Recent
      if (_sortCol == col) {
        _sortAsc = !_sortAsc;
      } else {
        _sortCol = col;
        _sortAsc = true;
      }
      _files = _sorted(_files);
    });
  }

  void _toggleSelect(String id) => setState(() {
        _selected.contains(id) ? _selected.remove(id) : _selected.add(id);
      });

  Future<void> _refresh() async {
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      switch (widget.mode) {
        case DriveViewMode.files:
          _cache.clearFolderCache(_parentId);
          await _cache.refreshFolder(_parentId);
        case DriveViewMode.recent:
          await _cache.refreshRecent();
        case DriveViewMode.starred:
          await _cache.refreshStarred();
        case DriveViewMode.shared:
          await _cache.refreshShared();
        case DriveViewMode.trash:
          await _cache.refreshTrash();
        case DriveViewMode.pinned:
        case DriveViewMode.shortcuts:
        case DriveViewMode.tag:
          break; // listed live by _load
      }
    } catch (_) {}
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  // Loads the breadcrumb path for a folder we opened directly (from search),
  // so the crumb bar shows where it sits in the tree.
  Future<void> _loadCrumbsFor(String id) async {
    try {
      final c = await _api.filePath(id);
      if (mounted) setState(() => _crumbs = c);
    } catch (_) {/* no crumbs: the list still works */}
  }

  Future<void> _openFolder(DriveFile folder) async {
    if (folder.id == _parentId) return; // repeat tap while it opens
    final append = [..._crumbs, DrivePathNode(id: folder.id, name: folder.name, isDirectory: true)];
    setState(() {
      _parentId = folder.id;
      _currentFolder = folder;
      _crumbs = append;
      _files = [];
      _loading = true;
    });
    // In Files mode use the server path (authoritative, trims to visible
    // ancestors). In other modes (Shared/Recent/Starred) the server path would
    // reference the owner's tree, which you can't navigate, so we just append the
    // opened folder to the local trail (rooted at the mode's list).
    if (_isFiles) {
      try {
        _crumbs = await _api.filePath(folder.id);
      } catch (_) {/* keep the appended trail */}
    }
    await _load();
  }

  Future<void> _navigateToRoot() async {
    setState(() {
      _parentId = null;
      _currentFolder = null;
      _crumbs = [];
      _files = [];
      _loading = true;
    });
    await _load();
  }

  Future<void> _navigateToCrumb(int index) async {
    final node = _crumbs[index];
    setState(() {
      _parentId = node.id;
      _currentFolder = null; // refreshed from the server below (crumbs lack permission)
      _crumbs = _crumbs.sublist(0, index + 1);
      _files = [];
      _loading = true;
    });
    try { _currentFolder = await _api.fileDetail(node.id); } catch (_) {}
    await _load();
  }

  // ── operations ──────────────────────────────────────────────────────────

  Future<void> _snack(String msg, {bool ok = true}) async {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), backgroundColor: ok ? AppColors.green700 : AppColors.filePdf),
    );
  }

  Future<void> _createFolder() async {
    final name = await _promptName('New Folder', 'Folder name');
    if (name == null || name.isEmpty) return;
    try {
      await _api.createFolder(name, parentId: _parentId);
      _cache.clearFolderCache(_parentId);
      await _load();
      _snack('Folder "$name" created');
    } catch (e) {
      _snack('Failed: ${_friendly(e)}', ok: false);
    }
  }

  Future<void> _upload() async {
    // withData:false → we get a file path and stream it through tus (any size).
    final result = await FilePicker.platform.pickFiles(withData: false, allowMultiple: true);
    if (result == null || result.files.isEmpty) return;
    await _uploadPaths([for (final f in result.files) if (f.path != null) (path: f.path!, name: f.name)]);
  }

  Future<void> _createFile() async {
    final result = await showDialog<({String name, String kind})>(
      context: context,
      builder: (ctx) {
        var kind = 'txt';
        final ctrl = TextEditingController(text: 'Untitled');
        const kinds = {'txt': 'Text (.txt)', 'docx': 'Document (.docx)', 'xlsx': 'Spreadsheet (.xlsx)', 'pptx': 'Presentation (.pptx)', 'md': 'Markdown (.md)'};
        return StatefulBuilder(
          builder: (ctx, setD) => AlertDialog(
            scrollable: true, // keep actions anchored when the keyboard opens
            title: const Text('New File'),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              ...kinds.entries.map((e) => ListTile(
                    dense: true,
                    leading: Icon(kind == e.key ? Icons.radio_button_checked : Icons.radio_button_unchecked, size: 20, color: kind == e.key ? AppColors.green800 : AppColors.muted),
                    title: Text(e.value, style: const TextStyle(fontSize: 14)),
                    onTap: () => setD(() => kind = e.key),
                  )),
              const SizedBox(height: 8),
              TextField(controller: ctrl, autofocus: true, decoration: InputDecoration(labelText: 'File name', suffixText: '.$kind')),
            ]),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
              ElevatedButton(onPressed: () => Navigator.pop(ctx, (name: ctrl.text.trim(), kind: kind)), child: const Text('Create')),
            ],
          ),
        );
      },
    );
    if (result == null || result.name.isEmpty) return;
    try {
      final f = await _api.createFile(result.kind, name: result.name, parentId: _parentId);
      _cache.clearFolderCache(_parentId);
      unawaited(_cache.refreshRecent()); // a new file shows in Recents at once
      await _load();
      _snack('Created "${f.name}"');
      if (mounted && !f.isDirectory) _open(f); // office → Collabora, text → editor
    } catch (e) {
      _snack('Failed: ${_friendly(e)}', ok: false);
    }
  }

  Future<void> _uploadPaths(List<({String path, String name})> files) async {
    if (files.isEmpty || _uploading) return;
    setState(() {
      _uploading = true;
      _uploadCancel = false;
      _uploadCount = files.length;
    });
    int done = 0;
    for (var i = 0; i < files.length; i++) {
      if (_uploadCancel) break;
      final f = files[i];
      int size = 0;
      try {
        size = await File(f.path).length();
      } catch (_) {}
      setState(() {
        _uploadIndex = i;
        _uploadName = f.name;
        _uploadSent = 0;
        _uploadTotal = size;
      });
      try {
        await _api.uploadViaTus(
          localPath: f.path,
          filename: f.name,
          parentId: _parentId,
          contentType: lookupMimeType(f.name) ?? 'application/octet-stream',
          onProgress: (s, t) {
            if (mounted) setState(() { _uploadSent = s; _uploadTotal = t; });
          },
          isCancelled: () => _uploadCancel,
        );
        done++;
      } on DriveException catch (e) {
        if (e.code == 'cancelled') break;
        await _snack('Upload failed for ${f.name}: ${_friendly(e)}', ok: false);
      } catch (e) {
        await _snack('Upload failed for ${f.name}: ${_friendly(e)}', ok: false);
      }
    }
    if (mounted) setState(() { _uploading = false; _uploadName = ''; });
    // tus finalises asynchronously — refresh now and again shortly after so the
    // new files appear once the server commits them.
    _cache.clearFolderCache(_parentId);
    await _load();
    if (done > 0) {
      await _snack(_uploadCancel ? 'Upload cancelled ($done uploaded)' : 'Uploaded $done file${done == 1 ? '' : 's'}');
      unawaited(_cache.refreshRecent()); // uploaded files show in Recents at once
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted) { _cache.clearFolderCache(_parentId); _load(); unawaited(_cache.refreshRecent()); }
      });
    }
  }

  // ── bulk actions (multi-select) ─────────────────────────────────────────

  List<DriveFile> get _selectedFiles => _files.where((f) => _selected.contains(f.id)).toList();

  Future<void> _bulkDelete() async {
    final sel = _selectedFiles;
    if (sel.isEmpty) return;
    final ok = await _confirm('Delete ${sel.length} item${sel.length == 1 ? '' : 's'}?', 'They move to trash.', 'Delete');
    if (!ok) return;
    for (final f in sel) {
      try { await _api.trash(f.id); } catch (_) {}
    }
    if (_isFiles) _cache.clearFolderCache(_parentId);
    setState(() { _files.removeWhere((f) => _selected.contains(f.id)); _selected.clear(); });
    _snack('${sel.length} moved to trash');
  }

  Future<void> _bulkDownload() async {
    final sel = _selectedFiles.where((f) => !f.isDirectory && !f.isPostaForm).toList();
    setState(() => _selected.clear());
    for (final f in sel) {
      await _download(f);
    }
  }

  Future<void> _bulkStar() async {
    final sel = _selectedFiles;
    for (final f in sel) {
      try { f.isStarred ? await _api.unstar(f.id) : await _api.star(f.id); } catch (_) {}
    }
    await _cache.refreshStarred();
    setState(() => _selected.clear());
    await _refresh();
  }

  void _selectAll() => setState(() => _selected
    ..clear()
    ..addAll(_files.map((f) => f.id)));

  Future<void> _bulkPurge() async {
    final sel = _selectedFiles;
    if (sel.isEmpty) return;
    final ok = await _confirm('Permanently delete ${sel.length} item${sel.length == 1 ? '' : 's'}?', 'This cannot be undone.', 'Delete forever');
    if (!ok) return;
    for (final f in sel) { try { await _api.purgeTrash(f.id); } catch (_) {} }
    setState(() { _files.removeWhere((f) => _selected.contains(f.id)); _selected.clear(); });
    _snack('${sel.length} permanently deleted');
  }

  Future<void> _bulkRestore() async {
    final sel = _selectedFiles;
    if (sel.isEmpty) return;
    for (final f in sel) { try { await _api.restoreTrash(f.id); } catch (_) {} }
    // Restored items return to their original folders; drop the folder cache so
    // they show on the next My Drive open, not only after the ~30s poll.
    _cache.clearAllFolders();
    setState(() { _files.removeWhere((f) => _selected.contains(f.id)); _selected.clear(); });
    _snack('${sel.length} restored');
  }

  Future<void> _emptyTrash() async {
    if (_files.isEmpty) return;
    final n = _files.length;
    final ok = await _confirm('Empty trash?', 'Permanently delete all $n item${n == 1 ? '' : 's'}. This cannot be undone.', 'Empty Trash');
    if (!ok) return;
    setState(() => _busy = true);
    final ids = _files.map((f) => f.id).toList();
    for (final id in ids) { try { await _api.purgeTrash(id); } catch (_) {} }
    if (mounted) setState(() { _files.clear(); _selected.clear(); _busy = false; });
    _snack('Trash emptied');
  }

  Future<void> _rename(DriveFile f) async {
    final name = await _promptName('Rename', 'New name', initial: f.name);
    if (name == null || name.isEmpty || name == f.name) return;
    try {
      await _api.rename(f.id, name);
      if (_isFiles) _cache.clearFolderCache(_parentId);
      await _refresh();
      _snack('Renamed to "$name"');
    } catch (e) {
      _snack('Rename failed: ${_friendly(e)}', ok: false);
    }
  }

  Future<void> _delete(DriveFile f) async {
    final ok = await _confirm('Delete "${f.name}"?',
        f.isDirectory ? 'The folder and its contents move to trash.' : 'This file moves to trash.', 'Delete');
    if (!ok) return;
    try {
      await _api.trash(f.id);
      setState(() => _files.removeWhere((x) => x.id == f.id));
      if (_isFiles) _cache.clearFolderCache(_parentId);
      _cache.logLocalActivity('you deleted ${f.name}', resourceId: f.id);
      _snack('"${f.name}" moved to trash');
    } catch (e) {
      _snack('Delete failed: ${_friendly(e)}', ok: false);
    }
  }

  Future<void> _toggleStar(DriveFile f) async {
    final nowStarred = !f.isStarred;
    // Optimistic: star state is client-side only (the file list doesn't carry it),
    // so update the row immediately for instant feedback rather than reloading.
    void setStar(bool v) {
      final i = _files.indexWhere((x) => x.id == f.id);
      if (i >= 0) setState(() => _files[i] = _files[i].copyWith(isStarred: v));
    }
    setStar(nowStarred);
    try {
      if (nowStarred) {
        await _api.star(f.id);
      } else {
        await _api.unstar(f.id);
      }
      await _cache.refreshStarred();
      // In the Starred view, an unstar removes the row.
      if (widget.mode == DriveViewMode.starred && !nowStarred && mounted) {
        setState(() => _files.removeWhere((x) => x.id == f.id));
      }
    } catch (e) {
      if (mounted) setStar(!nowStarred); // revert on failure
      _snack(_friendly(e), ok: false);
    }
  }

  Future<void> _restore(DriveFile f) async {
    try {
      await _api.restoreTrash(f.id);
      // Drop the folder cache so the file shows on the next My Drive open,
      // not only after the ~30s change-feed poll.
      _cache.clearAllFolders();
      setState(() => _files.removeWhere((x) => x.id == f.id));
      _snack('"${f.name}" restored');
    } catch (e) {
      _snack('Restore failed: ${_friendly(e)}', ok: false);
    }
  }

  Future<void> _purge(DriveFile f) async {
    final ok = await _confirm('Permanently delete "${f.name}"?', 'This cannot be undone.', 'Delete forever');
    if (!ok) return;
    try {
      await _api.purgeTrash(f.id);
      setState(() => _files.removeWhere((x) => x.id == f.id));
      _snack('"${f.name}" permanently deleted');
    } catch (e) {
      _snack('Delete failed: ${_friendly(e)}', ok: false);
    }
  }

  Future<void> _download(DriveFile f) async {
    setState(() => _busy = true);
    try {
      final bytes = await _api.download(f.id);
      final isMobile = Platform.isIOS || Platform.isAndroid;
      String? path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save ${f.name}',
        fileName: safeLocalFileName(f.name),
        bytes: isMobile ? bytes : null,
      );
      if (path == null) return;
      if (!isMobile) await File(path).writeAsBytes(bytes);
      _snack('"${f.name}" saved');
    } catch (e) {
      _snack('Download failed: ${_friendly(e)}', ok: false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _open(DriveFile f) {
    if (f.isDirectory) {
      _openFolder(f);
      return;
    }
    // Office files → Collabora editor (like the Drive); everything else → preview.
    openDriveFile(context, f);
  }

  Future<void> _share(DriveFile f) => showDriveShareSheet(context, f);

  Future<void> _togglePin(DriveFile f) async {
    final was = _pinnedIds.contains(f.id);
    try {
      if (was) {
        await _api.unpin(f.id);
      } else {
        await _api.pin(f.id);
      }
      setState(() {
        was ? _pinnedIds.remove(f.id) : _pinnedIds.add(f.id);
        if (was && widget.mode == DriveViewMode.pinned) _files.removeWhere((x) => x.id == f.id);
      });
      _snack(was ? 'Unpinned "${f.name}"' : 'Pinned "${f.name}"');
    } catch (e) {
      _snack(_friendly(e), ok: false);
    }
  }

  Future<void> _addShortcut(DriveFile f) async {
    try {
      await _api.addShortcut(f.id);
      _cache.clearFolderCache(null); // shortcuts land in My Drive
      _snack('Added a shortcut to "${f.name}" in My Drive');
    } catch (e) {
      _snack('Could not add shortcut: ${_friendly(e)}', ok: false);
    }
  }

  Future<void> _removeShortcut(DriveFile f) async {
    if (f.shortcutId == null) return;
    try {
      await _api.removeShortcut(f.shortcutId!);
      setState(() => _files.removeWhere((x) => x.shortcutId == f.shortcutId));
      if (_isFiles) _cache.clearFolderCache(_parentId);
      _snack('Shortcut removed');
    } catch (e) {
      _snack(_friendly(e), ok: false);
    }
  }

  Future<void> _exportAs(DriveFile f) async {
    final targets = driveExportTargetsFor(f);
    final fmt = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text('Export "${f.name}" as', overflow: TextOverflow.ellipsis),
        children: [
          for (final t in targets)
            SimpleDialogOption(onPressed: () => Navigator.pop(ctx, t), child: Text(driveExportLabels[t] ?? t)),
        ],
      ),
    );
    if (fmt != null && mounted) await exportDriveFile(context, f, fmt);
  }

  void _versions(DriveFile f) => showDriveVersionsSheet(context, f, onRestored: () {
        // A restore makes a new current version server-side; refresh the list so
        // its date/size update, and drop any stale on-device copy so reopening
        // the file fetches the restored content (this screen's _cache is the
        // real provider instance — reliable even though the sheet is modal).
        unawaited((_cache.offline?.remove(f.id) ?? Future.value()).then((_) {
          if (_isFiles) _cache.clearFolderCache(_parentId);
          return _cache.refreshKeptIds();
        }).then((_) => _load()));
      });
  void _comments(DriveFile f) => showDriveCommentsSheet(context, f);
  void _activity(DriveFile f) => showDriveActivitySheet(context, f);
  Future<void> _expiration(DriveFile f) => showDriveExpirationDialog(context, f, onChanged: () {
        if (_isFiles) _cache.clearFolderCache(_parentId);
        _refresh();
      });

  Future<void> _move(DriveFile f) async {
    // Picker pops 'root' for the drive root, a uuid for a folder, or null on cancel.
    final dest = await showDialog<String>(
      context: context,
      builder: (_) => _MovePicker(api: _api, movingId: f.id, fileName: f.name),
    );
    if (dest == null) return; // cancelled
    try {
      await _api.move(f.id, parentId: dest == 'root' ? null : dest);
      setState(() => _files.removeWhere((x) => x.id == f.id));
      if (_isFiles) _cache.clearFolderCache(_parentId);
      _snack('Moved "${f.name}"');
    } catch (e) {
      _snack('Move failed: ${_friendly(e)}', ok: false);
    }
  }

  Future<void> _copy(DriveFile f) async {
    try {
      await _api.copy(f.id, parentId: _parentId);
      if (_isFiles) _cache.clearFolderCache(_parentId);
      await _refresh();
      _snack('Copied "${f.name}"');
    } catch (e) {
      _snack('Copy failed: ${_friendly(e)}', ok: false);
    }
  }

  // ── small dialogs ─────────────────────────────────────────────────────────

  Future<String?> _promptName(String title, String hint, {String? initial}) {
    final c = TextEditingController(text: initial ?? '');
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true, // keep actions anchored when the keyboard opens
        title: Text(title),
        content: TextField(
          controller: c,
          autofocus: true,
          decoration: InputDecoration(hintText: hint),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('OK')),
        ],
      ),
    );
  }

  Future<bool> _confirm(String title, String body, String action) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.filePdf),
            child: Text(action),
          ),
        ],
      ),
    );
    return r == true;
  }

  // ── build ───────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    // Repaint when the cache updates (background refreshes, phase-2 loads).
    _kept = context.watch<DriveCache>().keptFileIds;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(),
        if (_selecting) _selectionBar(),
        if (_uploading) _uploadBanner(),
        if (_busy && !_uploading) const LinearProgressIndicator(color: AppColors.green700, backgroundColor: AppColors.grey91, minHeight: 2),
        Expanded(
          child: RefreshIndicator(
            color: AppColors.green700,
            onRefresh: _refresh,
            child: _loading
                ? ListView(children: const [SizedBox(height: 160), Center(child: CircularProgressIndicator(color: AppColors.green700))])
                : _error != null && _files.isEmpty
                    ? ListView(children: [
                        const SizedBox(height: 160),
                        Center(
                            child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Text(_error!, style: const TextStyle(color: AppColors.filePdf)),
                          const SizedBox(height: 12),
                          ElevatedButton(onPressed: _load, child: const Text('Retry')),
                        ])),
                      ])
                    : _files.isEmpty
                        ? _emptyState()
                        : _fileListing(),
          ),
        ),
      ],
    );

    // Drag-and-drop upload — only where creating is allowed (your drive, or a
    // shared folder you can edit).
    if (!_canCreateHere) return body;
    return DropTarget(
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (d) async {
        setState(() => _dragging = false);
        final files = <({String path, String name})>[];
        for (final x in d.files) {
          if (await File(x.path).exists()) files.add((path: x.path, name: x.name));
        }
        if (files.isNotEmpty) await _uploadPaths(files);
      },
      child: Stack(children: [
        body,
        if (_dragging)
          Container(
            color: AppColors.greenActiveBg,
            child: const Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.cloud_upload, size: 64, color: AppColors.green700),
                SizedBox(height: 16),
                Text('Drop files here to upload', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: AppColors.green800)),
              ]),
            ),
          ),
      ]),
    );
  }

  Widget _fileListing() {
    // Grid mode (files only): folders as cards, files as rows below.
    if (_isFiles && _isGrid) {
      final folders = _files.where((f) => f.isDirectory).toList();
      final files = _files.where((f) => !f.isDirectory).toList();
      return ListView(padding: const EdgeInsets.all(16), children: [
        if (folders.isNotEmpty) ...[
          const Text('FOLDERS', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.green700, letterSpacing: 0.5)),
          const SizedBox(height: 12),
          LayoutBuilder(builder: (context, c) {
            final w = c.maxWidth < 500 ? (c.maxWidth - 12) / 2 : 200.0;
            return Wrap(spacing: 12, runSpacing: 12, children: folders.map((f) => _folderCard(f, w)).toList());
          }),
          const SizedBox(height: 24),
        ],
        if (files.isNotEmpty) ...[
          const Text('FILES', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.green700, letterSpacing: 0.5)),
          const SizedBox(height: 8),
          ...files.map(_row),
        ],
      ]);
    }
    return ListView(padding: const EdgeInsets.all(16), children: _files.map(_row).toList());
  }

  Widget _folderCard(DriveFile f, double width) {
    final selected = _selected.contains(f.id);
    return GestureDetector(
      onLongPress: () => _toggleSelect(f.id),
      onSecondaryTapUp: (d) => _showContextMenu(d.globalPosition, f),
      child: InkWell(
        onTap: _selecting ? () => _toggleSelect(f.id) : () => _openFolder(f),
        borderRadius: BorderRadius.circular(12),
        child: Container(
          width: width,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: selected ? AppColors.greenActiveBg : AppColors.white,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: selected ? AppColors.green700 : AppColors.grey91),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.folder, size: 36, color: AppColors.green800),
              const Spacer(),
              if (_selecting)
                Icon(selected ? Icons.check_circle : Icons.radio_button_unchecked, size: 20, color: selected ? AppColors.green700 : AppColors.muted)
              else ...[
                _starButton(f),
                _menu(f),
              ],
            ]),
            const SizedBox(height: 8),
            Text(f.name, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppColors.heading), maxLines: 1, overflow: TextOverflow.ellipsis),
          ]),
        ),
      ),
    );
  }

  Widget _selectionBar() {
    final sel = _selectedFiles;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: AppColors.greenActiveBg,
      child: Row(children: [
        Text('${sel.length} selected', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.heading)),
        const SizedBox(width: 12),
        TextButton(
          onPressed: sel.length == _files.length ? () => setState(() => _selected.clear()) : _selectAll,
          style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: const Size(0, 0), tapTargetSize: MaterialTapTargetSize.shrinkWrap),
          child: Text(sel.length == _files.length ? 'Clear all' : 'Select all', style: const TextStyle(fontSize: 12, color: AppColors.green700, fontWeight: FontWeight.w600)),
        ),
        const Spacer(),
        if (!_isTrash) IconButton(icon: const Icon(Icons.star_outline, size: 20, color: AppColors.heading), tooltip: 'Star', onPressed: _bulkStar, padding: EdgeInsets.zero, constraints: const BoxConstraints()),
        if (sel.any((f) => !f.isDirectory)) ...[
          const SizedBox(width: 12),
          IconButton(icon: const Icon(Icons.download, size: 20, color: AppColors.heading), tooltip: 'Download', onPressed: _bulkDownload, padding: EdgeInsets.zero, constraints: const BoxConstraints()),
        ],
        if (_isTrash) ...[
          const SizedBox(width: 12),
          IconButton(icon: const Icon(Icons.restore, size: 20, color: AppColors.green700), tooltip: 'Restore', onPressed: _bulkRestore, padding: EdgeInsets.zero, constraints: const BoxConstraints()),
          const SizedBox(width: 12),
          IconButton(icon: const Icon(Icons.delete_forever, size: 20, color: AppColors.filePdf), tooltip: 'Delete forever', onPressed: _bulkPurge, padding: EdgeInsets.zero, constraints: const BoxConstraints()),
        ] else ...[
          const SizedBox(width: 12),
          IconButton(icon: const Icon(Icons.delete_outline, size: 20, color: AppColors.filePdf), tooltip: 'Delete', onPressed: _bulkDelete, padding: EdgeInsets.zero, constraints: const BoxConstraints()),
        ],
        const SizedBox(width: 12),
        IconButton(icon: const Icon(Icons.close, size: 20, color: AppColors.muted), tooltip: 'Done', onPressed: _exitSelect, padding: EdgeInsets.zero, constraints: const BoxConstraints()),
      ]),
    );
  }

  Widget _uploadBanner() {
    final pct = _uploadTotal > 0 ? _uploadSent / _uploadTotal : null;
    String mb(int b) => (b / (1024 * 1024)).toStringAsFixed(1);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: AppColors.greenActiveBg,
      child: Row(children: [
        const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.green700)),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Uploading $_uploadName${_uploadCount > 1 ? ' (${_uploadIndex + 1}/$_uploadCount)' : ''}',
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: AppColors.heading), overflow: TextOverflow.ellipsis),
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(value: pct, backgroundColor: AppColors.grey91, color: AppColors.green700, minHeight: 4),
            ),
            const SizedBox(height: 2),
            Text(_uploadTotal > 0 ? '${mb(_uploadSent)} / ${mb(_uploadTotal)} MB' : 'Starting…',
                style: const TextStyle(fontSize: 10, color: AppColors.muted)),
          ]),
        ),
        IconButton(
          icon: const Icon(Icons.close, size: 18, color: AppColors.filePdf),
          tooltip: 'Cancel',
          onPressed: () => setState(() => _uploadCancel = true),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(),
        ),
      ]),
    );
  }

  Widget _header() {
    final title = (_isFiles || _parentId != null)
        ? _breadcrumb()
        : Text(_title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: AppColors.heading));
    // Phones: the folder path gets its own line — beside the toolbar icons it
    // was squeezed to a letter or two.
    final narrow = MediaQuery.of(context).size.width < 600;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      if (narrow) Padding(padding: const EdgeInsets.only(bottom: 4), child: title),
      Row(children: [
        if (narrow) const Spacer() else Expanded(child: title),
        if (widget.mode == DriveViewMode.shared && _parentId == null) ...[
          _toggleChip('With me', !_showSharedByMe, () => setState(() { _showSharedByMe = false; _load(); })),
          const SizedBox(width: 6),
          _toggleChip('By me', _showSharedByMe, () => setState(() { _showSharedByMe = true; _load(); })),
        ],
        if (_isTrash && _files.isNotEmpty) ...[
          TextButton.icon(
            onPressed: _busy ? null : _emptyTrash,
            icon: const Icon(Icons.delete_sweep_outlined, size: 18, color: AppColors.filePdf),
            label: const Text('Empty Trash', style: TextStyle(color: AppColors.filePdf, fontSize: 13, fontWeight: FontWeight.w600)),
          ),
          const SizedBox(width: 4),
        ],
        // Multi-select toggle — lets you pick several files and run bulk actions
        // in any view (Files / Shared / Trash / Recent / Starred).
        if (_files.isNotEmpty)
          IconButton(
            icon: Icon(_selecting ? Icons.close : Icons.checklist_rounded, size: 20, color: _selecting ? AppColors.filePdf : AppColors.azure47),
            tooltip: _selecting ? 'Cancel selection' : 'Select',
            onPressed: _toggleSelectMode,
          ),
        // Sort menu
        PopupMenuButton<_SortCol>(
          icon: Icon(_sortAsc ? Icons.arrow_upward : Icons.arrow_downward, size: 18, color: AppColors.azure47),
          tooltip: 'Sort',
          onSelected: _setSort,
          itemBuilder: (_) => [
            _sortItem(_SortCol.name, 'Name'),
            _sortItem(_SortCol.date, 'Date modified'),
            _sortItem(_SortCol.size, 'Size'),
          ],
        ),
        if (_isFiles)
          // Grid/list toggle (Files mode only)
          Container(
            decoration: BoxDecoration(color: AppColors.grey96, borderRadius: BorderRadius.circular(6)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              _viewToggle(Icons.grid_view, _isGrid, () => setState(() => _isGrid = true)),
              _viewToggle(Icons.view_list, !_isGrid, () => setState(() => _isGrid = false)),
            ]),
          ),
        // Create actions — only where you're allowed to add files (hidden in a
        // view-only shared folder).
        if (_canCreateHere) ...[
          const SizedBox(width: 8),
          // One "New" for everything (Document, Spreadsheet, Presentation, Form, …).
          IconButton(icon: const Icon(Icons.add_circle_outline, size: 22, color: AppColors.green800), tooltip: 'New', onPressed: _showNewMenu),
        ],
      ]),
      ]),
    );
  }

  PopupMenuItem<_SortCol> _sortItem(_SortCol col, String label) => PopupMenuItem(
        value: col,
        child: Row(children: [
          Icon(_sortCol == col ? (_sortAsc ? Icons.arrow_upward : Icons.arrow_downward) : Icons.sort, size: 16, color: _sortCol == col ? AppColors.green800 : AppColors.body),
          const SizedBox(width: 8),
          Text(label, style: TextStyle(color: _sortCol == col ? AppColors.green800 : null)),
        ]),
      );

  Widget _viewToggle(IconData icon, bool active, VoidCallback onTap) => InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(color: active ? AppColors.azure17 : Colors.transparent, borderRadius: BorderRadius.circular(4)),
          child: Icon(icon, size: 18, color: active ? AppColors.white : AppColors.body),
        ),
      );

  String get _title => switch (widget.mode) {
        DriveViewMode.files => 'My Files',
        DriveViewMode.recent => 'Recent',
        DriveViewMode.starred => 'Starred',
        DriveViewMode.shared => _showSharedByMe ? 'Shared by me' : 'Shared with me',
        DriveViewMode.trash => 'Trash',
        DriveViewMode.pinned => 'Pinned',
        DriveViewMode.shortcuts => 'Shortcuts',
        DriveViewMode.tag => widget.tag?.name ?? 'Tag',
      };

  Widget _toggleChip(String label, bool active, VoidCallback onTap) => GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(color: active ? AppColors.green700 : AppColors.grey96, borderRadius: BorderRadius.circular(20)),
          child: Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: active ? Colors.white : AppColors.body)),
        ),
      );

  Widget _breadcrumb() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(children: [
        InkWell(
          onTap: _navigateToRoot,
          child: Text(_isFiles ? 'My Files' : _title, style: const TextStyle(fontSize: 14, color: AppColors.green700, fontWeight: FontWeight.w500)),
        ),
        ..._crumbs.asMap().entries.map((e) {
          final last = e.key == _crumbs.length - 1;
          return Row(mainAxisSize: MainAxisSize.min, children: [
            const Padding(padding: EdgeInsets.symmetric(horizontal: 6), child: Icon(Icons.chevron_right, size: 18, color: AppColors.muted)),
            InkWell(
              onTap: last ? null : () => _navigateToCrumb(e.key),
              child: Text(e.value.name,
                  style: TextStyle(fontSize: 14, color: last ? AppColors.heading : AppColors.green700, fontWeight: last ? FontWeight.w600 : FontWeight.w500)),
            ),
          ]);
        }),
      ]),
    );
  }

  Widget _emptyState() {
    const live = {DriveViewMode.files, DriveViewMode.pinned, DriveViewMode.shortcuts, DriveViewMode.tag};
    final needsPhase2 = !live.contains(widget.mode) && !_cache.isFullyLoaded;
    if (needsPhase2) {
      return ListView(children: const [
        SizedBox(height: 140),
        Center(child: CircularProgressIndicator(color: AppColors.green700, strokeWidth: 2)),
      ]);
    }
    final (icon, text) = switch (widget.mode) {
      DriveViewMode.trash => (Icons.delete_outline, 'Trash is empty'),
      DriveViewMode.starred => (Icons.star_outline, 'No starred files'),
      DriveViewMode.shared => (Icons.share_outlined, 'Nothing shared'),
      DriveViewMode.recent => (Icons.access_time, 'No recent files'),
      DriveViewMode.files => (Icons.folder_open, 'This folder is empty'),
      DriveViewMode.pinned => (Icons.push_pin_outlined, 'Nothing pinned yet'),
      DriveViewMode.shortcuts => (Icons.shortcut, 'No shortcuts yet'),
      DriveViewMode.tag => (Icons.sell_outlined, 'No files with this tag'),
    };
    return ListView(children: [
      const SizedBox(height: 100),
      Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 64, color: AppColors.muted),
        const SizedBox(height: 16),
        Text(text, style: const TextStyle(color: AppColors.body, fontSize: 16)),
        if (_canCreateHere) ...[
          const SizedBox(height: 16),
          ElevatedButton.icon(onPressed: _upload, icon: const Icon(Icons.upload_file), label: const Text('Upload File')),
        ],
      ])),
    ]);
  }

  Widget _starButton(DriveFile f) => IconButton(
        icon: Icon(f.isStarred ? Icons.star : Icons.star_border, size: 20, color: f.isStarred ? AppColors.fileSketch : AppColors.muted),
        tooltip: f.isStarred ? 'Unstar' : 'Star',
        onPressed: () => _toggleStar(f),
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
        visualDensity: VisualDensity.compact,
      );

  Widget _row(DriveFile f) {
    final selected = _selected.contains(f.id);
    return GestureDetector(
      onLongPress: () => _toggleSelect(f.id),
      onSecondaryTapUp: (d) => _showContextMenu(d.globalPosition, f),
      child: InkWell(
        onTap: _selecting
            ? () => _toggleSelect(f.id)
            : (_isTrash ? null : () => _open(f)),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
          decoration: BoxDecoration(
            color: selected ? AppColors.greenActiveBg : null,
            border: const Border(bottom: BorderSide(color: AppColors.grey91, width: 0.5)),
          ),
          child: Row(children: [
            if (_selecting) ...[
              Icon(selected ? Icons.check_circle : Icons.radio_button_unchecked, size: 22, color: selected ? AppColors.green700 : AppColors.muted),
              const SizedBox(width: 10),
            ],
            FileIcon(extension: f.extension, isDirectory: f.isDirectory, mimeType: f.mimeType, size: 32),
            const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Flexible(child: Text(f.name, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: AppColors.heading), overflow: TextOverflow.ellipsis)),
                if (_isFiles && _sharedWithMeIds.contains(f.id))
                  const Padding(
                    padding: EdgeInsets.only(left: 4),
                    child: Tooltip(message: 'Shared with you', child: Icon(Icons.people_outline, size: 14, color: AppColors.azure47)),
                  ),
                if (!f.isDirectory && _kept.contains(f.id))
                  const Padding(
                    padding: EdgeInsets.only(left: 4),
                    child: Tooltip(message: 'Saved on this device', child: Icon(Icons.offline_pin, size: 14, color: AppColors.green700)),
                  ),
              ]),
              Text(
                _isTrash && f.deletedAt != null
                    ? 'Deleted ${DateFormat('MMM d, y').format(f.deletedAt!.toLocal())}'
                    : f.isDirectory
                        ? (f.updatedAt != null ? DateFormat('MMM d, y').format(f.updatedAt!.toLocal()) : '')
                        : '${f.isPostaForm ? 'Form' : f.sizeFormatted}${f.updatedAt != null ? '  ·  ${DateFormat('MMM d, y').format(f.updatedAt!.toLocal())}' : ''}',
                style: const TextStyle(fontSize: 11, color: AppColors.muted),
                ),
              ]),
            ),
            if (!_selecting) ...[
              if (!_isTrash) _starButton(f),
              _menu(f),
            ],
          ]),
        ),
      ),
    );
  }

  void _onMenuAction(String v, DriveFile f) {
    switch (v) {
      case 'open': _open(f);
      case 'preview': Navigator.of(context).push(MaterialPageRoute(builder: (_) => DriveFilePreview(file: f)));
      case 'download': _download(f);
      case 'share': _share(f);
      case 'rename': _rename(f);
      case 'move': _move(f);
      case 'copy': _copy(f);
      case 'star': _toggleStar(f);
      case 'versions': _versions(f);
      case 'comments': _comments(f);
      case 'activity': _activity(f);
      case 'expiration': _expiration(f);
      case 'delete': _delete(f);
      case 'pin': _togglePin(f);
      case 'shortcut': _addShortcut(f);
      case 'unshortcut': _removeShortcut(f);
      case 'tags': showDriveTagsSheet(context, f);
      case 'email': showDriveEmailDialog(context, f);
      case 'export': _exportAs(f);
      case 'print': printDriveFile(context, f);
      case 'restore': _restore(f);
      case 'purge': _purge(f);
    }
  }

  List<PopupMenuEntry<String>> _menuItems(DriveFile f) => _isTrash
      ? const [
          PopupMenuItem(value: 'restore', child: Row(children: [Icon(Icons.restore, size: 16, color: AppColors.green700), SizedBox(width: 8), Text('Restore')])),
          PopupMenuItem(value: 'purge', child: Row(children: [Icon(Icons.delete_forever, size: 16, color: AppColors.filePdf), SizedBox(width: 8), Text('Delete forever', style: TextStyle(color: AppColors.filePdf))])),
        ]
      : [
          if (!f.isDirectory) const PopupMenuItem(value: 'open', child: Row(children: [Icon(Icons.open_in_new, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Open')])),
          // Pictures open in Posta Photo; the app's own preview stays here.
          if (_photoOn && editableInPhoto(f) && !opensOnlyInPhoto(f)) const PopupMenuItem(value: 'preview', child: Row(children: [Icon(Icons.visibility_outlined, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Preview')])),
          if (!f.isDirectory && !f.isPostaForm) const PopupMenuItem(value: 'download', child: Row(children: [Icon(Icons.download, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Download')])),
          if (_canManage(f)) const PopupMenuItem(value: 'share', child: Row(children: [Icon(Icons.share, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Share')])),
          PopupMenuItem(value: 'star', child: Row(children: [Icon(f.isStarred ? Icons.star : Icons.star_outline, size: 16, color: f.isStarred ? AppColors.fileSketch : AppColors.body), const SizedBox(width: 8), Text(f.isStarred ? 'Unstar' : 'Star')])),
          PopupMenuItem(value: 'pin', child: Row(children: [Icon(_pinnedIds.contains(f.id) ? Icons.push_pin : Icons.push_pin_outlined, size: 16, color: AppColors.body), const SizedBox(width: 8), Text(_pinnedIds.contains(f.id) ? 'Unpin' : 'Pin')])),
          // A shortcut row carries the TARGET's id: renaming/moving/deleting it
          // would change the original, so a shortcut only offers "Remove shortcut".
          if (_canWrite(f) && f.shortcutId == null) const PopupMenuItem(value: 'rename', child: Row(children: [Icon(Icons.edit, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Rename')])),
          if (_canWrite(f) && f.shortcutId == null) const PopupMenuItem(value: 'move', child: Row(children: [Icon(Icons.drive_file_move_outline, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Move to…')])),
          if (!f.isDirectory && !f.isPostaForm) const PopupMenuItem(value: 'copy', child: Row(children: [Icon(Icons.copy_all_outlined, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Make a copy')])),
          if (f.shortcutId == null) const PopupMenuItem(value: 'shortcut', child: Row(children: [Icon(Icons.shortcut, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Add shortcut to My Drive')])),
          if (_canWrite(f)) const PopupMenuItem(value: 'tags', child: Row(children: [Icon(Icons.sell_outlined, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Tags…')])),
          if (!f.isDirectory && !f.isPostaForm) ...[
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'email', child: Row(children: [Icon(Icons.email_outlined, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Send by email…')])),
            if (driveExportTargetsFor(f).isNotEmpty) const PopupMenuItem(value: 'export', child: Row(children: [Icon(Icons.ios_share, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Export as…')])),
            if (canPrintDriveFile(f)) const PopupMenuItem(value: 'print', child: Row(children: [Icon(Icons.print_outlined, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Print…')])),
          ],
          const PopupMenuDivider(),
          if (!f.isDirectory && !f.isPostaForm) const PopupMenuItem(value: 'versions', child: Row(children: [Icon(Icons.history, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Version history')])),
          const PopupMenuItem(value: 'comments', child: Row(children: [Icon(Icons.comment_outlined, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Comments')])),
          const PopupMenuItem(value: 'activity', child: Row(children: [Icon(Icons.history_toggle_off, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Activity')])),
          if (_canManage(f)) const PopupMenuItem(value: 'expiration', child: Row(children: [Icon(Icons.event_busy, size: 16, color: AppColors.body), SizedBox(width: 8), Text('Set expiration…')])),
          if (f.shortcutId != null) ...[
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'unshortcut', child: Row(children: [Icon(Icons.link_off, size: 16, color: AppColors.filePdf), SizedBox(width: 8), Text('Remove shortcut', style: TextStyle(color: AppColors.filePdf))])),
          ],
          if (_canWrite(f) && f.shortcutId == null) const PopupMenuDivider(),
          if (_canWrite(f) && f.shortcutId == null) const PopupMenuItem(value: 'delete', child: Row(children: [Icon(Icons.delete_outline, size: 16, color: AppColors.filePdf), SizedBox(width: 8), Text('Delete', style: TextStyle(color: AppColors.filePdf))])),
        ];

  Widget _menu(DriveFile f) => PopupMenuButton<String>(
        icon: const Icon(Icons.more_horiz, color: AppColors.muted),
        onSelected: (v) => _onMenuAction(v, f),
        itemBuilder: (_) => _menuItems(f),
      );

  /// Show the same menu at a right-click / long-press position.
  Future<void> _showContextMenu(Offset globalPos, DriveFile f) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final v = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(globalPos & const Size(1, 1), Offset.zero & overlay.size),
      items: _menuItems(f),
    );
    if (v != null) _onMenuAction(v, f);
  }
}

/// Pick a folder in My Drive: returns 'root' for the top level, a folder id, or
/// null if cancelled. Used by Move and by "Copy to Posta Drive" (Google Drive).
Future<String?> pickDriveFolder(BuildContext context, DriveApi api,
        {required String title, required String actionLabel, String? excludeId}) =>
    showDialog<String>(
      context: context,
      builder: (_) => _MovePicker(api: api, movingId: excludeId ?? '', fileName: '', title: title, actionLabel: actionLabel),
    );

/// Folder picker for Move — navigates the drive tree and returns the chosen
/// destination ('root' for the drive root, or a folder uuid), null on cancel.
class _MovePicker extends StatefulWidget {
  final DriveApi api;
  final String movingId; // exclude the item being moved
  final String fileName;
  final String? title;
  final String actionLabel;
  const _MovePicker({required this.api, required this.movingId, required this.fileName, this.title, this.actionLabel = 'Move here'});

  @override
  State<_MovePicker> createState() => _MovePickerState();
}

class _MovePickerState extends State<_MovePicker> {
  String? _parentId; // null → root
  String _label = 'My Files';
  final List<({String? id, String name})> _stack = [];
  List<DriveFile> _folders = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final items = await widget.api.listFiles(parentId: _parentId);
      _folders = items.where((f) => f.isDirectory && f.id != widget.movingId).toList();
    } catch (_) {
      _folders = [];
    }
    if (mounted) setState(() => _loading = false);
  }

  void _enter(DriveFile f) {
    if (_loading) return; // the old list is still shown: a fast second tap would nest f twice
    _stack.add((id: _parentId, name: _label));
    setState(() { _parentId = f.id; _label = f.name; });
    _load();
  }

  void _up() {
    if (_stack.isEmpty) return;
    final prev = _stack.removeLast();
    setState(() { _parentId = prev.id; _label = prev.name; });
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title ?? 'Move "${widget.fileName}"', overflow: TextOverflow.ellipsis),
      content: SizedBox(
        width: 400,
        height: 380,
        child: Column(children: [
          Row(children: [
            if (_stack.isNotEmpty)
              IconButton(icon: const Icon(Icons.arrow_back, size: 20), onPressed: _up, padding: EdgeInsets.zero, constraints: const BoxConstraints(minWidth: 32, minHeight: 32)),
            const Icon(Icons.folder_open, size: 18, color: AppColors.green800),
            const SizedBox(width: 8),
            Expanded(child: Text(_label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.heading), overflow: TextOverflow.ellipsis)),
          ]),
          const Divider(height: 1),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(color: AppColors.green700, strokeWidth: 2))
                : _folders.isEmpty
                    ? const Center(child: Text('No subfolders', style: TextStyle(color: AppColors.muted, fontSize: 13)))
                    : ListView(children: _folders.map((f) => ListTile(
                          dense: true,
                          leading: const Icon(Icons.folder, size: 20, color: AppColors.green800),
                          title: Text(f.name, style: const TextStyle(fontSize: 13)),
                          trailing: const Icon(Icons.chevron_right, size: 18, color: AppColors.muted),
                          onTap: () => _enter(f),
                        )).toList()),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        ElevatedButton.icon(
          onPressed: () => Navigator.pop(context, _parentId ?? 'root'),
          icon: const Icon(Icons.check, size: 18),
          label: Text(widget.actionLabel),
          style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
        ),
      ],
    );
  }
}

/// Rows of up to three equal tiles for the New menu.
class _NewGrid extends StatelessWidget {
  final List<Widget> children;
  const _NewGrid({required this.children});

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i += 3) {
      final row = children.sublist(i, i + 3 > children.length ? children.length : i + 3);
      rows.add(Row(children: [
        for (var j = 0; j < 3; j++) ...[
          if (j > 0) const SizedBox(width: 10),
          Expanded(child: j < row.length ? row[j] : const SizedBox()),
        ],
      ]));
      if (i + 3 < children.length) rows.add(const SizedBox(height: 10));
    }
    return Column(children: rows);
  }
}

/// One New-menu tile: a tinted rounded card with the item's icon and label.
class _NewTile extends StatelessWidget {
  final Widget icon;
  final Color tint;
  final String label;
  final VoidCallback onTap;
  const _NewTile({required this.icon, required this.tint, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: tint.withValues(alpha: 0.07),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 6),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            SizedBox(height: 32, child: Center(child: icon)),
            const SizedBox(height: 8),
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.heading)),
          ]),
        ),
      ),
    );
  }
}
