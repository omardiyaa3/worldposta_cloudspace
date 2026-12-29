// drive_open_file.dart — one rule for opening a Drive file, used by every list
// (files, search, dashboard): Office formats open in Collabora, pictures in
// Posta Photo (when the Drive offers it), everything else in the preview. Same set as the web app (OfficeEditModal OFFICE_EXTS),
// so e.g. CSV opens as a spreadsheet on every client.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/drive_file.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_cache.dart';
import 'drive_file_preview.dart';
import 'drive_form_screen.dart';
import 'drive_office_editor.dart';
import 'drive_note_screen.dart';
import 'drive_photo_screen.dart';
import '../../services/drive/posta_photo.dart';
import 'drive_share_sheet.dart';

const Set<String> driveOfficeExtensions = {
  'docx', 'docm', 'doc', 'dotx', 'dotm', 'dot', 'odt', 'rtf',
  'xlsx', 'xlsm', 'xlsb', 'xls', 'ods', 'csv',
  'pptx', 'pptm', 'ppt', 'ppsx', 'ppsm', 'pps', 'potx', 'potm', 'pot', 'odp',
};

bool isDriveOfficeFile(DriveFile f) => !f.isDirectory && driveOfficeExtensions.contains(f.extension);

/// Opens [f] in the Office editor or the preview. Folders are the caller's job.
/// Offline, Office files open in the preview too, which shows the copy kept on
/// this device (the editor needs a connection).
Future<void> openDriveFile(BuildContext context, DriveFile f) async {
  if (f.isPostaForm) return openDriveForm(context, file: f);
  // A Posta Note notebook opens in the Posta Note app (like Posta Form), when
  // this Drive offers it; otherwise it falls through to the preview.
  if (f.isPostaNote) {
    final api = context.read<DriveAccountManager>().activeApi;
    if (api != null && await api.notesEnabled() && context.mounted) return openDriveNote(context, file: f);
    if (!context.mounted) return;
  }
  DriveCache? cache;
  try {
    cache = context.read<DriveCache>();
  } catch (_) {}
  // Pictures (and Photoshop documents, Posta Photo projects) open in Posta
  // Photo, the picture editor, when this Drive offers it; offline, pictures
  // keep the preview of the copy on this device.
  if (editableInPhoto(f) && !(cache?.isOffline ?? false)) {
    final api = context.read<DriveAccountManager>().activeApi;
    if (api != null && await api.photoEnabled() && context.mounted) return openDrivePhoto(context, file: f);
    if (!context.mounted) return;
  }
  final office = isDriveOfficeFile(f);
  final offline = cache?.isOffline ?? false;
  if (office && !offline && cache != null) _keepCopy(context, cache, f);
  await Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => office && !offline ? DriveOfficeEditor(file: f) : DriveFilePreview(file: f),
  ));
}

/// Opens [file] in Posta Photo, the picture editor (or, with no file, a new
/// blank picture in folder [folderId]: New → Photo).
Future<void> openDrivePhoto(BuildContext context, {DriveFile? file, String? folderId}) async {
  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => DrivePhotoScreen(file: file, folderId: folderId)));
}

/// Opens Posta Note in the app: [file] null starts a new notebook (New → Note),
/// otherwise opens that NoteMIME item's notebook.
Future<void> openDriveNote(BuildContext context, {DriveFile? file}) async {
  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => DriveNoteScreen(file: file)));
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

/// Opens a Posta Form form (or, with no [file], the New form chooser for folder
/// [parentId]) inside the app. When the form's "Share in Posta Drive" was
/// tapped, the app's share sheet opens for it afterwards.
Future<void> openDriveForm(BuildContext context, {DriveFile? file, String? parentId}) async {
  final api = context.read<DriveAccountManager>().activeApi;
  final res = await Navigator.of(context).push<DriveFormResult>(MaterialPageRoute(
    builder: (_) => DriveFormScreen(file: file, parentId: parentId),
  ));
  final id = res?.shareFileId;
  if (id == null || api == null || !context.mounted) return;
  try {
    final target = (file != null && file.id == id) ? file : await api.fileDetail(id);
    if (context.mounted) await showDriveShareSheet(context, target);
  } catch (_) {/* item gone or no access: nothing to share */}
}
