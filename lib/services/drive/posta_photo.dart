// posta_photo.dart — which files Posta Photo, the picture editor, edits.
//
// Posta Photo is served on Drive's own address at /photo/ (Drive answers
// /api/v1/photo/enabled). Pictures keep the app's own preview; "Edit in
// Posta Photo" opens them in the editor. Files the app cannot preview
// (Photoshop documents, Posta Photo projects) open in the editor directly.
// Same rules as Drive's web app (web/src/lib/postaPhoto.ts).

import 'dart:io' show Platform;

import '../../models/drive_file.dart';

const photoExtensions = {'jpg', 'jpeg', 'jfif', 'png', 'webp', 'gif', 'tif', 'tiff', 'bmp', 'avif', 'heic', 'heif'};
const _heic = {'heic', 'heif'};
const _onlyInPhoto = {'psd', 'postaphoto'};

/// HEIC/HEIF only where the viewer can decode them: Apple's WebKit.
bool get _decodesHeic => Platform.isIOS || Platform.isMacOS;

/// Whether Posta Photo can edit [f] here.
bool editableInPhoto(DriveFile f) {
  if (f.isDirectory) return false;
  final e = f.extension;
  if (_onlyInPhoto.contains(e)) return true;
  if (!photoExtensions.contains(e)) return false;
  return _heic.contains(e) ? _decodesHeic : true;
}

/// Files the app cannot preview, which open in Posta Photo when tapped.
bool opensOnlyInPhoto(DriveFile f) => !f.isDirectory && _onlyInPhoto.contains(f.extension);

/// The editor's path on Drive's address (a project opens as a project);
/// with no file, New → Photo: a blank picture in folder [folderId].
String photoPath(DriveFile? f, {String? folderId}) {
  if (f == null) return folderId == null ? '/photo/new' : '/photo/new?folder=${Uri.encodeComponent(folderId)}';
  final page = f.extension == 'postaphoto' ? 'project' : 'edit';
  return '/photo/$page/${Uri.encodeComponent(f.id)}';
}
