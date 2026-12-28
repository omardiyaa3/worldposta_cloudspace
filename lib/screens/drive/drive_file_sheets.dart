// drive_file_sheets.dart — reusable per-file panels (version history, comments,
// activity, expiration) opened from the files-screen menu AND the preview.

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../config/theme.dart';
import '../../models/drive_file.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_api.dart';
import '../../services/drive/drive_cache.dart';
import '../../services/drive/drive_client.dart';
import '../../services/drive/safe_paths.dart';

DriveApi _api(BuildContext c) => c.read<DriveAccountManager>().activeApi!;

String _ago(DateTime? d) {
  if (d == null) return '';
  final diff = DateTime.now().difference(d);
  if (diff.inMinutes < 1) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  if (diff.inHours < 24) return '${diff.inHours}h ago';
  if (diff.inDays < 7) return '${diff.inDays}d ago';
  return DateFormat('MMM d, y').format(d.toLocal());
}

void _snack(BuildContext c, String m, {bool err = false}) {
  ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m), backgroundColor: err ? AppColors.filePdf : AppColors.green700));
}

// ── Version history ─────────────────────────────────────────────────────────

/// [onRestored] lets the preview reload its content after a restore.
void showDriveVersionsSheet(BuildContext context, DriveFile file, {VoidCallback? onRestored}) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
    builder: (_) => _VersionsSheet(file: file, onRestored: onRestored),
  );
}

class _VersionsSheet extends StatefulWidget {
  final DriveFile file;
  final VoidCallback? onRestored;
  const _VersionsSheet({required this.file, this.onRestored});
  @override
  State<_VersionsSheet> createState() => _VersionsSheetState();
}

class _VersionsSheetState extends State<_VersionsSheet> {
  late Future<List<DriveVersion>> _future;
  @override
  void initState() {
    super.initState();
    _future = _api(context).listVersions(widget.file.id);
  }

  Future<void> _downloadVersion(BuildContext ctx, DriveVersion v, int number) async {
    try {
      final bytes = await _api(ctx).downloadVersion(widget.file.id, v.id);
      // Tag the saved file with its version so it won't clash with the current one.
      final dot = widget.file.name.lastIndexOf('.');
      final base = dot > 0 ? widget.file.name.substring(0, dot) : widget.file.name;
      final ext = dot > 0 ? widget.file.name.substring(dot) : '';
      final suggested = '$base (v$number)$ext';
      final isMobile = Platform.isIOS || Platform.isAndroid;
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save version $number',
        fileName: safeLocalFileName(suggested),
        bytes: isMobile ? bytes : null,
      );
      if (path == null) return; // cancelled
      if (!isMobile) await File(path).writeAsBytes(bytes);
      if (ctx.mounted) _snack(ctx, 'Saved version $number');
    } catch (e) {
      if (ctx.mounted) _snack(ctx, 'Download failed: ${friendlyError(e)}', err: true);
    }
  }

  Future<void> _restore(BuildContext ctx, DriveVersion v) async {
    final nav = Navigator.of(ctx);
    DriveCache? cache;
    try { cache = ctx.read<DriveCache>(); } catch (_) {/* not in this subtree */}
    try {
      await _api(ctx).restoreVersion(widget.file.id, v.id);
      // The file keeps its id but its current content changes. Drop any device
      // copy so the next open fetches the restored version instead of the old
      // bytes — a stale DriveFile would otherwise still match the kept copy's
      // stamp (updated_at|size) and show "the file stays as is".
      await cache?.offline?.remove(widget.file.id);
      await cache?.refreshKeptIds();
      nav.pop();
      if (ctx.mounted) _snack(ctx, 'Version restored');
      widget.onRestored?.call();
    } catch (e) {
      if (ctx.mounted) _snack(ctx, 'Restore failed: ${friendlyError(e)}', err: true);
    }
  }

  void _compare(BuildContext ctx, DriveVersion from, int fromNumber, DriveVersion current) {
    showDialog(
      context: ctx,
      builder: (_) => _VersionCompareDialog(
        file: widget.file,
        from: from,
        fromLabel: 'Version $fromNumber',
        to: current,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return _panel(context, Icons.history, 'Version history — ${widget.file.name}', FutureBuilder<List<DriveVersion>>(
      future: _future,
      builder: (ctx, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator(color: AppColors.green700));
        }
        final vs = snap.data ?? const <DriveVersion>[];
        if (vs.isEmpty) {
          return const Center(child: Text('No versions', style: TextStyle(color: AppColors.muted)));
        }
        // The list is newest-first, so the first item is the highest number and
        // the oldest is Version 1.
        final total = vs.length;
        final current = vs.firstWhere((v) => v.isCurrent, orElse: () => vs.first);
        return ListView(children: [
          for (int i = 0; i < vs.length; i++)
            Builder(builder: (_) {
              final v = vs[i];
              final number = total - i;
              final date = v.createdAt != null
                  ? DateFormat('MMM d, y  h:mm a').format(v.createdAt!.toLocal())
                  : '—';
              return ListTile(
                dense: true,
                leading: Icon(v.isCurrent ? Icons.check_circle : Icons.history, size: 20, color: v.isCurrent ? AppColors.green700 : AppColors.muted),
                title: Text('Version $number${v.isCurrent ? ' · current' : ''}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
                subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(date, style: const TextStyle(fontSize: 11, color: AppColors.muted)),
                  Text('${(v.sizeBytes / 1024).toStringAsFixed(1)} KB${(v.label != null && v.label!.isNotEmpty) ? ' · ${v.label}' : ''}', style: const TextStyle(fontSize: 11, color: AppColors.muted)),
                ]),
                trailing: PopupMenuButton<String>(
                  icon: const Icon(Icons.more_horiz, size: 20, color: AppColors.muted),
                  onSelected: (choice) {
                    switch (choice) {
                      case 'download': _downloadVersion(ctx, v, number); break;
                      case 'compare': _compare(ctx, v, number, current); break;
                      case 'restore': _restore(ctx, v); break;
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'download', child: Text('Download')),
                    if (!v.isCurrent) const PopupMenuItem(value: 'compare', child: Text('Compare to current')),
                    if (!v.isCurrent) const PopupMenuItem(value: 'restore', child: Text('Restore')),
                  ],
                ),
              );
            }),
        ]);
      },
    ));
  }
}

/// Read-only side-by-view of the unified text diff between a past version and
/// the current one. Text files only; binary content shows a clear message.
class _VersionCompareDialog extends StatefulWidget {
  final DriveFile file;
  final DriveVersion from;
  final String fromLabel;
  final DriveVersion to;
  const _VersionCompareDialog({required this.file, required this.from, required this.fromLabel, required this.to});
  @override
  State<_VersionCompareDialog> createState() => _VersionCompareDialogState();
}

class _VersionCompareDialogState extends State<_VersionCompareDialog> {
  late Future<({String mime, List<({String op, String line})> hunks})> _future;
  @override
  void initState() {
    super.initState();
    _future = _api(context).diffVersions(widget.file.id, widget.from.id, widget.to.id);
  }

  Color? _bg(String op) => op == '+'
      ? AppColors.green700.withValues(alpha: 0.12)
      : op == '-'
          ? Colors.red.withValues(alpha: 0.10)
          : null;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720, maxHeight: 560),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              const Icon(Icons.difference_outlined, size: 20, color: AppColors.green800),
              const SizedBox(width: 8),
              Expanded(child: Text('${widget.fromLabel} → current', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.heading), overflow: TextOverflow.ellipsis)),
              IconButton(icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.of(context).pop()),
            ]),
            const SizedBox(height: 8),
            const Divider(),
            Expanded(
              child: FutureBuilder<({String mime, List<({String op, String line})> hunks})>(
                future: _future,
                builder: (ctx, snap) {
                  if (snap.connectionState == ConnectionState.waiting) {
                    return const Center(child: CircularProgressIndicator(color: AppColors.green700));
                  }
                  if (snap.hasError) {
                    return Center(child: Text(friendlyError(snap.error!), style: const TextStyle(color: AppColors.muted)));
                  }
                  final hunks = snap.data?.hunks ?? const [];
                  if (hunks.isEmpty) {
                    // The server returns no hunks for binary content or when the
                    // two versions are identical.
                    return const Center(child: Text("These versions can't be compared as text, or they're identical.", textAlign: TextAlign.center, style: TextStyle(color: AppColors.muted)));
                  }
                  return ListView.builder(
                    itemCount: hunks.length,
                    itemBuilder: (_, i) {
                      final h = hunks[i];
                      return Container(
                        color: _bg(h.op),
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        child: Text('${h.op} ${h.line}', style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: h.op == ' ' ? AppColors.heading : (h.op == '+' ? AppColors.green800 : Colors.red.shade700))),
                      );
                    },
                  );
                },
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

// ── Comments ────────────────────────────────────────────────────────────────

void showDriveCommentsSheet(BuildContext context, DriveFile file) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    showDragHandle: true, // reliable drag-to-dismiss even when full-height
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
    // Read the keyboard inset from the SHEET's context (ctx), not the caller's —
    // the caller isn't rebuilt when the keyboard opens, so it never lifted before.
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
      child: _CommentsSheet(file: file),
    ),
  );
}

class _CommentsSheet extends StatefulWidget {
  final DriveFile file;
  const _CommentsSheet({required this.file});
  @override
  State<_CommentsSheet> createState() => _CommentsSheetState();
}

class _CommentsSheetState extends State<_CommentsSheet> {
  final _ctrl = TextEditingController();
  late Future<List<DriveComment>> _future;
  @override
  void initState() {
    super.initState();
    _future = _api(context).listComments(widget.file.id);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _reload() {
    final f = _api(context).listComments(widget.file.id);
    setState(() { _future = f; });
  }

  // Commenting needs at least the "commenter" role. Items you own send no role
  // (myRole == null) → you can comment. Viewers (below commenter) cannot.
  bool get _canComment => (widget.file.myRole?.rank ?? 99) >= DriveRole.commenter.rank;

  @override
  Widget build(BuildContext context) {
    return _panel(context, Icons.comment_outlined, 'Comments', Column(children: [
      Expanded(
        child: FutureBuilder<List<DriveComment>>(
          future: _future,
          builder: (ctx, snap) => snap.connectionState == ConnectionState.waiting
              ? const Center(child: CircularProgressIndicator(color: AppColors.green700))
              : (snap.data?.isEmpty ?? true)
                  ? const Center(child: Text('No comments yet', style: TextStyle(color: AppColors.muted)))
                  : ListView(children: snap.data!.map((c) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          CircleAvatar(radius: 14, backgroundColor: AppColors.green700, child: Text(c.authorName.isNotEmpty ? c.authorName[0].toUpperCase() : '?', style: const TextStyle(color: AppColors.white, fontSize: 11))),
                          const SizedBox(width: 10),
                          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Text(c.authorName, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.heading)),
                              const SizedBox(width: 6),
                              Text(_ago(c.createdAt), style: const TextStyle(fontSize: 10, color: AppColors.muted)),
                            ]),
                            Text(c.body, style: const TextStyle(fontSize: 13, color: AppColors.body)),
                          ])),
                        ]),
                      )).toList()),
        ),
      ),
      if (_canComment)
        Row(children: [
          Expanded(child: TextField(controller: _ctrl, decoration: InputDecoration(hintText: 'Add a comment…', filled: true, fillColor: AppColors.grey96, border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none), contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)))),
          const SizedBox(width: 8),
          IconButton(
            icon: const Icon(Icons.send, color: AppColors.green700),
            onPressed: () async {
              final body = _ctrl.text.trim();
              if (body.isEmpty) return;
              _ctrl.clear();
              try {
                await _api(context).addComment(widget.file.id, body);
                _reload();
              } catch (e) {
                final msg = (e is DriveException && (e.isAuth || e.isNotFound || e.code == 'permission_denied'))
                    ? 'You don’t have permission to comment here.'
                    : 'Comment failed: ${friendlyError(e)}';
                if (context.mounted) _snack(context, msg, err: true);
              }
            },
          ),
        ])
      else
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 8),
          child: Text('You have view-only access — commenting is disabled.', style: TextStyle(fontSize: 12, color: AppColors.muted)),
        ),
    ]));
  }
}

// ── Activity ────────────────────────────────────────────────────────────────

void showDriveActivitySheet(BuildContext context, DriveFile file) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
    builder: (_) => _panel(context, Icons.history_toggle_off, 'Activity', FutureBuilder<List<DriveActivity>>(
      future: _api(context).fileActivity(file.id),
      builder: (ctx, snap) => snap.connectionState == ConnectionState.waiting
          ? const Center(child: CircularProgressIndicator(color: AppColors.green700))
          : (snap.data?.isEmpty ?? true)
              ? const Center(child: Text('No activity yet', style: TextStyle(color: AppColors.muted)))
              : ListView(children: snap.data!.map((a) {
                  final label = a.describe(context.read<DriveAccountManager>().activeAccount?.userId);
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Container(width: 32, height: 32, decoration: BoxDecoration(color: AppColors.greenActiveBg, borderRadius: BorderRadius.circular(8)), child: const Icon(Icons.bolt, size: 16, color: AppColors.green700)),
                      const SizedBox(width: 10),
                      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(label, style: const TextStyle(fontSize: 13, color: AppColors.heading)),
                        Text(_ago(a.occurredAt), style: const TextStyle(fontSize: 11, color: AppColors.muted)),
                      ])),
                    ]),
                  );
                }).toList()),
    )),
  );
}

// ── Expiration ──────────────────────────────────────────────────────────────

Future<void> showDriveExpirationDialog(BuildContext context, DriveFile file, {VoidCallback? onChanged}) async {
  final api = _api(context);
  // Fetch the CURRENT expiration fresh — the file passed from the list may be
  // stale (e.g. one was just set), which would hide the "Remove expiry" option.
  DateTime? current = file.expiresAt;
  try {
    final detail = await api.fileDetail(file.id);
    current = detail.expiresAt;
  } catch (_) {}
  if (!context.mounted) return;
  final action = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Expiration — ${file.name}', overflow: TextOverflow.ellipsis),
      content: Text(current != null
          ? 'This item expires on ${DateFormat('MMM d, y  h:mm a').format(current.toLocal())}.'
          : 'Set a date and time after which this item is automatically removed.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        if (current != null)
          TextButton(onPressed: () => Navigator.pop(ctx, 'clear'), child: const Text('Remove expiry', style: TextStyle(color: AppColors.filePdf))),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, 'set'), child: Text(current != null ? 'Change date' : 'Set date')),
      ],
    ),
  );
  if (action == null) return;
  if (!context.mounted) return;
  if (action == 'clear') {
    try {
      await api.setExpiration(file.id, null);
      onChanged?.call();
      if (context.mounted) _snack(context, 'Expiration removed');
    } catch (e) {
      if (context.mounted) _snack(context, 'Failed: ${friendlyError(e)}', err: true);
    }
    return;
  }
  final initial = current ?? DateTime.now().add(const Duration(days: 30));
  final date = await showDatePicker(
    context: context,
    initialDate: initial,
    firstDate: DateTime.now(),
    lastDate: DateTime.now().add(const Duration(days: 3650)),
  );
  if (date == null || !context.mounted) return;
  // Then pick the time of day (hours/minutes), like the Drive.
  final time = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(initial));
  final t = time ?? const TimeOfDay(hour: 23, minute: 59); // default to end of day
  final when = DateTime(date.year, date.month, date.day, t.hour, t.minute);
  if (!context.mounted) return;
  try {
    await api.setExpiration(file.id, when);
    onChanged?.call();
    if (context.mounted) _snack(context, 'Expires ${DateFormat('MMM d, y  h:mm a').format(when)}');
  } catch (e) {
    if (context.mounted) _snack(context, 'Failed: $e', err: true);
  }
}

// ── shared panel chrome ─────────────────────────────────────────────────────

Widget _panel(BuildContext context, IconData icon, String title, Widget body) {
  final mq = MediaQuery.of(context);
  // Cap the card to the space left above the keyboard, so with the input focused
  // it lifts and stays fully visible instead of being covered/clipped.
  final available = mq.size.height - mq.viewInsets.bottom - mq.padding.top - 48;
  final target = mq.size.height * 0.6;
  final double h = target < available ? target : (available > 220 ? available : 220.0);
  return Container(
      height: h,
      padding: const EdgeInsets.all(20),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [Icon(icon, color: AppColors.green800, size: 20), const SizedBox(width: 8), Expanded(child: Text(title, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.heading)))]),
        const SizedBox(height: 12),
        const Divider(),
        Expanded(child: body),
      ]),
  );
}
