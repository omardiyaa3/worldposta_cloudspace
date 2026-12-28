// drive_search_screen.dart — full-text search results (GET /search).

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../config/theme.dart';
import '../../models/drive_file.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_api.dart';
import '../../services/drive/drive_client.dart';
import '../../widgets/file_type_badge.dart';
import 'drive_file_actions.dart';
import 'drive_file_sheets.dart';
import 'drive_files_screen.dart';
import 'drive_open_file.dart';
import 'drive_share_sheet.dart';

DriveFile _hitToFile(DriveSearchHit h) => DriveFile(
      id: h.id, isDirectory: h.isDirectory, name: h.name,
      sizeBytes: h.sizeBytes, mimeType: h.mimeType);

/// The same per-file actions as the file list, for a search result. Opened by
/// right-click (desktop) or long-press (mobile) — without this, a found file
/// had no menu at all. [onChanged] re-runs the search after rename/move/delete.
Future<void> showSearchHitActions(BuildContext context, DriveSearchHit h, {VoidCallback? onChanged}) async {
  final f = _hitToFile(h);
  final api = context.read<DriveAccountManager>().activeApi!;
  final isFolder = h.isDirectory;
  Widget item(IconData ic, String label, VoidCallback onTap, {bool danger = false}) => ListTile(
        leading: Icon(ic, color: danger ? AppColors.filePdf : AppColors.body),
        title: Text(label, style: TextStyle(color: danger ? AppColors.filePdf : AppColors.heading)),
        onTap: onTap,
        dense: true,
      );
  await showModalBottomSheet<void>(
    context: context,
    builder: (sheetCtx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
          child: Row(children: [
            FileIcon(extension: h.name.contains('.') ? h.name.split('.').last : '', isDirectory: isFolder, mimeType: h.mimeType, size: 28),
            const SizedBox(width: 10),
            Expanded(child: Text(h.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600))),
          ]),
        ),
        const Divider(height: 1),
        item(Icons.open_in_new, 'Open', () { Navigator.pop(sheetCtx); openDriveFile(context, f); }),
        item(Icons.person_add_alt, 'Share', () { Navigator.pop(sheetCtx); showDriveShareSheet(context, f); }),
        if (!isFolder) ...[
          item(Icons.history, 'Version history', () { Navigator.pop(sheetCtx); showDriveVersionsSheet(context, f); }),
          item(Icons.comment_outlined, 'Comments', () { Navigator.pop(sheetCtx); showDriveCommentsSheet(context, f); }),
          item(Icons.label_outline, 'Tags…', () { Navigator.pop(sheetCtx); showDriveTagsSheet(context, f); }),
          item(Icons.mail_outline, 'Send by email…', () { Navigator.pop(sheetCtx); showDriveEmailDialog(context, f); }),
        ],
        item(Icons.timeline, 'Activity', () { Navigator.pop(sheetCtx); showDriveActivitySheet(context, f); }),
        item(Icons.drive_file_rename_outline, 'Rename', () async {
          Navigator.pop(sheetCtx);
          final name = await _promptRename(context, h.name);
          if (name == null || name == h.name) return;
          try { await api.rename(h.id, name); onChanged?.call(); }
          catch (e) { if (context.mounted) _snack(context, friendlyError(e), err: true); }
        }),
        item(Icons.drive_file_move_outline, 'Move to…', () async {
          Navigator.pop(sheetCtx);
          final dest = await pickDriveFolder(context, api, title: 'Move "${h.name}"', actionLabel: 'Move here', excludeId: h.id);
          if (dest == null) return;
          try { await api.move(h.id, parentId: dest == 'root' ? null : dest); onChanged?.call(); }
          catch (e) { if (context.mounted) _snack(context, friendlyError(e), err: true); }
        }),
        item(Icons.delete_outline, 'Delete', () async {
          Navigator.pop(sheetCtx);
          final ok = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
            title: const Text('Move to trash?'),
            content: Text('"${h.name}" will be moved to the trash.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
              TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Move to trash')),
            ],
          ));
          if (ok != true) return;
          try { await api.trash(h.id); onChanged?.call(); }
          catch (e) { if (context.mounted) _snack(context, friendlyError(e), err: true); }
        }, danger: true),
        const SizedBox(height: 8),
      ]),
    ),
  );
}

Future<String?> _promptRename(BuildContext context, String current) {
  final ctrl = TextEditingController(text: current);
  return showDialog<String>(context: context, builder: (c) => AlertDialog(
    title: const Text('Rename'),
    content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(labelText: 'Name')),
    actions: [
      TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
      TextButton(onPressed: () => Navigator.pop(c, ctrl.text.trim()), child: const Text('Rename')),
    ],
  ));
}

void _snack(BuildContext c, String m, {bool err = false}) =>
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m), backgroundColor: err ? AppColors.filePdf : AppColors.green700));

/// Live search results, rendered inline in the shell's content area (no Scaffold)
/// so the persistent top-bar search field stays focused while typing. Re-runs the
/// query whenever [query] changes; a request token guards against out-of-order
/// responses when the user types faster than the network replies.
class DriveSearchResults extends StatefulWidget {
  final String query;
  const DriveSearchResults({super.key, required this.query});

  @override
  State<DriveSearchResults> createState() => _DriveSearchResultsState();
}

class _DriveSearchResultsState extends State<DriveSearchResults> {
  List<DriveSearchHit> _hits = [];
  bool _loading = true;
  String? _error;
  int _reqId = 0;

  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void didUpdateWidget(DriveSearchResults old) {
    super.didUpdateWidget(old);
    if (old.query != widget.query) _run();
  }

  Future<void> _run() async {
    final id = ++_reqId;
    setState(() { _loading = true; _error = null; });
    try {
      final api = context.read<DriveAccountManager>().activeApi!;
      final hits = await api.search(widget.query);
      if (mounted && id == _reqId) setState(() { _hits = hits; _loading = false; });
    } catch (e) {
      if (mounted && id == _reqId) {
        setState(() { _error = friendlyError(e); _loading = false; });
      }
    }
  }

  void _open(DriveSearchHit h) {
    final f = DriveFile(id: h.id, isDirectory: h.isDirectory, name: h.name, sizeBytes: h.sizeBytes, mimeType: h.mimeType);
    if (f.isDirectory) {
      _openFolder(f);
    } else {
      openDriveFile(context, f);
    }
  }

  // A folder search result opens the drive browser rooted at that folder,
  // pushed over the results (Back returns here). Without this, tapping a
  // folder hit did nothing.
  void _openFolder(DriveFile folder) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => Scaffold(
        backgroundColor: AppColors.grey98,
        appBar: AppBar(
          title: Text(folder.name,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              overflow: TextOverflow.ellipsis),
          backgroundColor: AppColors.white,
          foregroundColor: AppColors.heading,
          elevation: 0,
        ),
        body: DriveFilesScreen(initialFolder: folder),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _hits.isEmpty) {
      return const Center(child: CircularProgressIndicator(color: AppColors.green700));
    }
    if (_error != null) {
      return Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.search_off, size: 48, color: AppColors.muted),
        const SizedBox(height: 12),
        Text(_error!, style: const TextStyle(color: AppColors.body), textAlign: TextAlign.center),
      ]));
    }
    if (_hits.isEmpty) {
      return Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.search_off, size: 64, color: AppColors.muted),
        const SizedBox(height: 16),
        Text('No results for "${widget.query}"', style: const TextStyle(color: AppColors.body, fontSize: 16)),
      ]));
    }
    return Column(children: [
      // A thin progress line while re-querying keeps the results visible (no flash).
      SizedBox(height: 2, child: _loading ? const LinearProgressIndicator(minHeight: 2, color: AppColors.green700, backgroundColor: AppColors.grey96) : null),
      Expanded(
        child: ListView.separated(
          padding: const EdgeInsets.all(16),
          itemCount: _hits.length,
          separatorBuilder: (_, __) => const Divider(height: 1, color: AppColors.grey91),
          itemBuilder: (_, i) {
            final h = _hits[i];
            final ext = h.name.contains('.') ? h.name.split('.').last : '';
            return GestureDetector(
              onSecondaryTapUp: (_) => showSearchHitActions(context, h, onChanged: _run),
              child: ListTile(
                leading: FileIcon(extension: ext, isDirectory: h.isDirectory, mimeType: h.mimeType, size: 32),
                title: Text(h.name, overflow: TextOverflow.ellipsis),
                subtitle: h.snippet.isNotEmpty ? Text(h.snippet, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)) : null,
                onTap: () => _open(h),
                onLongPress: () => showSearchHitActions(context, h, onChanged: _run),
              ),
            );
          },
        ),
      ),
    ]);
  }
}

class DriveSearchScreen extends StatefulWidget {
  final String query;
  const DriveSearchScreen({super.key, required this.query});

  @override
  State<DriveSearchScreen> createState() => _DriveSearchScreenState();
}

class _DriveSearchScreenState extends State<DriveSearchScreen> {
  List<DriveSearchHit> _hits = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    setState(() { _loading = true; _error = null; });
    try {
      final api = context.read<DriveAccountManager>().activeApi!;
      final hits = await api.search(widget.query);
      if (mounted) setState(() { _hits = hits; _loading = false; });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = friendlyError(e);
          _loading = false;
        });
      }
    }
  }

  void _open(DriveSearchHit h) {
    final f = DriveFile(id: h.id, isDirectory: h.isDirectory, name: h.name, sizeBytes: h.sizeBytes, mimeType: h.mimeType);
    if (f.isDirectory) {
      _openFolder(f);
    } else {
      openDriveFile(context, f);
    }
  }

  // A folder search result opens the drive browser rooted at that folder,
  // pushed over the results (Back returns here). Without this, tapping a
  // folder hit did nothing.
  void _openFolder(DriveFile folder) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => Scaffold(
        backgroundColor: AppColors.grey98,
        appBar: AppBar(
          title: Text(folder.name,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              overflow: TextOverflow.ellipsis),
          backgroundColor: AppColors.white,
          foregroundColor: AppColors.heading,
          elevation: 0,
        ),
        body: DriveFilesScreen(initialFolder: folder),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.grey98,
      appBar: AppBar(
        title: Text('Search: "${widget.query}"', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.heading,
        elevation: 0,
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: AppColors.green700))
          : _error != null
              ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.search_off, size: 48, color: AppColors.muted),
                  const SizedBox(height: 12),
                  Text(_error!, style: const TextStyle(color: AppColors.body), textAlign: TextAlign.center),
                ]))
              : _hits.isEmpty
                  ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.search_off, size: 64, color: AppColors.muted),
                      const SizedBox(height: 16),
                      Text('No results for "${widget.query}"', style: const TextStyle(color: AppColors.body, fontSize: 16)),
                    ]))
                  : ListView.separated(
                      padding: const EdgeInsets.all(16),
                      itemCount: _hits.length,
                      separatorBuilder: (_, __) => const Divider(height: 1, color: AppColors.grey91),
                      itemBuilder: (_, i) {
                        final h = _hits[i];
                        final ext = h.name.contains('.') ? h.name.split('.').last : '';
                        return GestureDetector(
                          onSecondaryTapUp: (_) => showSearchHitActions(context, h, onChanged: _run),
                          child: ListTile(
                            leading: FileIcon(extension: ext, isDirectory: h.isDirectory, mimeType: h.mimeType, size: 32),
                            title: Text(h.name, overflow: TextOverflow.ellipsis),
                            subtitle: h.snippet.isNotEmpty ? Text(h.snippet, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)) : null,
                            onTap: () => _open(h),
                            onLongPress: () => showSearchHitActions(context, h, onChanged: _run),
                          ),
                        );
                      },
                    ),
    );
  }
}
