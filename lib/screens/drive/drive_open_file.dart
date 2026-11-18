// drive_open_file.dart — one rule for opening a Drive file, used by every list
// (files, search, dashboard): Office formats open in Collabora, everything
// else in the preview. Same set as the web app (OfficeEditModal OFFICE_EXTS),
// so e.g. CSV opens as a spreadsheet on every client.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/drive_file.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_cache.dart';
import 'drive_file_preview.dart';
import 'drive_office_editor.dart';

const Set<String> driveOfficeExtensions = {
  'docx', 'docm', 'doc', 'dotx', 'dotm', 'dot', 'odt', 'rtf',
  'xlsx', 'xlsm', 'xlsb', 'xls', 'ods', 'csv',
  'pptx', 'pptm', 'ppt', 'ppsx', 'ppsm', 'pps', 'potx', 'potm', 'pot', 'odp',
};

bool isDriveOfficeFile(DriveFile f) => !f.isDirectory && driveOfficeExtensions.contains(f.extension);

/// Opens [f] in the Office editor or the preview. Folders are the caller's job.
/// Offline, Office files open in the preview too, which shows the copy kept on
/// this device (the editor needs a connection).
Future<void> openDriveFile(BuildContext context, DriveFile f) {
  DriveCache? cache;
  try {
    cache = context.read<DriveCache>();
  } catch (_) {}
  final office = isDriveOfficeFile(f);
  final offline = cache?.isOffline ?? false;
  if (office && !offline && cache != null) _keepCopy(context, cache, f);
  return Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => office && !offline ? DriveOfficeEditor(file: f) : DriveFilePreview(file: f),
  ));
}

/// Keeps a device copy of an Office file opened in the editor (the editor
/// streams it from the server), so it can be opened offline later.
void _keepCopy(BuildContext context, DriveCache cache, DriveFile f) {
  final store = cache.offline;
  final api = context.read<DriveAccountManager>().activeApi;
  if (store == null || api == null || f.sizeBytes > 50 * 1024 * 1024) return;
  unawaited(() async {
    try {
      if (await store.hasCurrent(f)) return;
      await store.put(f, await api.download(f.id));
      await cache.refreshKeptIds();
    } catch (_) {/* best effort */}
  }());
}
