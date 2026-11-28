// safe_paths.dart — turning names that come from the server into local paths.
//
// File and folder names are chosen by other people: anyone with an edit link
// to a shared folder can rename an item. A name such as
// `x/../../Library/LaunchAgents/evil.plist` or `..\..\AppData\…\Startup\a.bat`
// joined onto a local folder would make the app write (or delete) outside it.
// So every server name goes through [unsafeNameReason] before it becomes a path
// segment, and every local write, move or delete under a root goes through
// [confinedPath] (lexical check) and [ensureInsideRoot] (symlink-aware check)
// first. Names that fail are skipped and logged, never "fixed up" silently —
// except for one-off files the user saves or opens (temp files, save dialogs),
// which use [safeLocalFileName] to get a harmless name.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Thrown when a local path would end up outside the folder it belongs in.
class UnsafePathException implements Exception {
  final String message;
  UnsafePathException(this.message);
  @override
  String toString() => 'UnsafePathException: $message';
}

const _windowsReserved = {
  'CON', 'PRN', 'AUX', 'NUL', //
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
  // Superscript digits are device names too (COM¹ …).
  'COM¹', 'COM²', 'COM³', 'LPT¹', 'LPT²', 'LPT³',
};

/// Characters Windows refuses in a name (besides the separators and controls).
const _windowsInvalid = '<>:"|?*';

bool _hasControl(String s) {
  for (final c in s.codeUnits) {
    if (c < 0x20 || c == 0x7F) return true;
  }
  return false;
}

/// Why [name] (one remote file or folder name) must not become a local path
/// segment, or null when it is safe. [windows] applies Windows' extra rules
/// (defaults to the current platform).
String? unsafeNameReason(String name, {bool? windows}) {
  final win = windows ?? Platform.isWindows;
  if (name.isEmpty) return 'empty name';
  if (name == '.' || name == '..') return 'relative name "$name"';
  if (name.contains('/') || name.contains('\\')) return 'contains a path separator';
  if (_hasControl(name)) return 'contains control characters';
  if (win) {
    for (final ch in _windowsInvalid.split('')) {
      if (name.contains(ch)) return 'contains "$ch", not allowed on Windows';
    }
    if (name.endsWith('.') || name.endsWith(' ')) return 'ends with a dot or space, not allowed on Windows';
    final stem = name.split('.').first.trimRight().toUpperCase();
    if (_windowsReserved.contains(stem)) return 'reserved device name on Windows';
  }
  return null;
}

/// True when [name] is safe as a single local path segment.
bool isSafeName(String name, {bool? windows}) => unsafeNameReason(name, windows: windows) == null;

/// True when every '/'-separated segment of [rel] is a safe name.
bool isSafeRelPath(String rel, {bool? windows}) =>
    rel.isNotEmpty && rel.split('/').every((s) => isSafeName(s, windows: windows));

p.Context _ctxFor(bool windows) => windows ? p.windows : p.posix;

/// Joins the '/'-separated relative path [rel] onto [root] and returns the
/// local path, or null when any segment is unsafe or the result is not
/// strictly inside [root] (after normalising). Pure string work: pair it with
/// [ensureInsideRoot] before touching the disk. [windows] picks the path
/// style (defaults to the current platform) — tests use both.
String? confinedPath(String root, String rel, {bool? windows}) {
  final win = windows ?? Platform.isWindows;
  if (!isSafeRelPath(rel, windows: win)) return null;
  final ctx = _ctxFor(win);
  final normRoot = ctx.normalize(root);
  final target = ctx.normalize(ctx.joinAll([normRoot, ...rel.split('/')]));
  return ctx.isWithin(normRoot, target) ? target : null;
}

/// Like [confinedPath] but throws [UnsafePathException] instead of returning
/// null.
String confinedPathOrThrow(String root, String rel, {bool? windows}) {
  final r = confinedPath(root, rel, windows: windows);
  if (r == null) throw UnsafePathException('"$rel" is not a safe path inside the folder');
  return r;
}

/// Checks on the real filesystem that [target] stays strictly inside [root]
/// once symbolic links are followed: the deepest part of [target] that exists
/// (the file itself, or its nearest existing parent) is resolved and the rest
/// is appended. Throws [UnsafePathException] otherwise. [root] must exist.
///
/// Call this right before every write, rename, copy or delete.
Future<void> ensureInsideRoot(String root, String target) async {
  final ctx = p.context;
  final realRoot = ctx.normalize(await Directory(root).resolveSymbolicLinks());
  var existing = ctx.normalize(ctx.absolute(target));
  final tail = <String>[];
  while (await FileSystemEntity.type(existing, followLinks: false) == FileSystemEntityType.notFound) {
    final parent = ctx.dirname(existing);
    if (parent == existing) break; // reached the top without finding anything
    tail.insert(0, ctx.basename(existing));
    existing = parent;
  }
  String real;
  try {
    real = ctx.normalize(await File(existing).resolveSymbolicLinks());
  } on FileSystemException {
    // A dangling link (or something we can't stat): don't follow it anywhere.
    throw UnsafePathException('cannot resolve "$existing"');
  }
  final resolved = tail.isEmpty ? real : ctx.normalize(ctx.joinAll([real, ...tail]));
  if (!ctx.isWithin(realRoot, resolved)) {
    throw UnsafePathException('"$target" resolves to "$resolved", outside "$realRoot"');
  }
}

/// Files the operating system creates by itself that never sync: Finder's
/// folder-icon file (its real name is "Icon" + a carriage return), Windows'
/// thumbnail caches (Thumbs.db, and copies of it like "Thumbs.db:encryptable"
/// that a Mac makes from an NTFS stream), desktop.ini, .DS_Store, the recycle
/// bin and "System Volume Information" of a USB disk. Case-insensitive.
bool isOsJunkName(String name) {
  if (name == 'Icon\r') return true;
  final l = name.toLowerCase();
  if (l == 'thumbs.db' || l.startsWith('thumbs.db:') || l == 'ehthumbs.db' || l == 'ehthumbs_vista.db') return true;
  return const {'desktop.ini', '.ds_store', r'$recycle.bin', 'system volume information', '.localized'}.contains(l);
}

/// Look-alike slashes some Windows code turns into real separators; the
/// server refuses them (FULLWIDTH SOLIDUS / REVERSE SOLIDUS).
const _lookalikeSeparators = '／＼';

/// Why the Drive server will refuse [name] as a file or folder name, in words
/// for the sync log, or null when it accepts it. Mirrors the server's
/// ValidateName (Windows rules on every platform, so a name stored on the
/// Drive always works on a Windows PC).
String? serverRefusesName(String name) {
  if (name.isEmpty || name == '.' || name == '..') return 'is not a valid name';
  if (utf8.encode(name).length > 255) return 'is longer than 255 characters';
  for (final r in name.runes) {
    if (r < 0x20 || (r >= 0x7F && r <= 0x9F)) return 'contains an invisible control character';
    final ch = String.fromCharCode(r);
    if (ch == '/' || ch == '\\' || _lookalikeSeparators.contains(ch)) return 'contains a slash';
    if (_windowsInvalid.contains(ch)) return 'contains "$ch"';
  }
  if (name.startsWith(' ')) return 'starts with a space';
  if (name.endsWith(' ')) return 'ends with a space';
  if (name.endsWith('.')) return 'ends with a dot';
  final stem = name.split('.').first.toUpperCase();
  if (_windowsReserved.contains(stem)) return 'is a name Windows reserves ($stem)';
  return null;
}

/// A harmless single file name for [name], for files the user opens or saves
/// one at a time (temp copies, "Save as" suggestions): separators, controls
/// and characters Windows refuses become '_', trailing dots/spaces go, and a
/// name that would still be special ("", ".", "..", "CON") becomes "file…".
String safeLocalFileName(String name, {bool? windows}) {
  final win = windows ?? Platform.isWindows;
  final b = StringBuffer();
  for (final r in name.runes) {
    final ch = String.fromCharCode(r);
    final bad = r < 0x20 || r == 0x7F || ch == '/' || ch == '\\' || _windowsInvalid.contains(ch);
    b.write(bad ? '_' : ch);
  }
  var s = b.toString().trim();
  while (s.endsWith('.') || s.endsWith(' ')) {
    s = s.substring(0, s.length - 1);
  }
  if (s.length > 200) {
    final dot = s.lastIndexOf('.');
    final ext = dot > 0 && s.length - dot <= 16 ? s.substring(dot) : '';
    s = s.substring(0, 200 - ext.length) + ext;
  }
  if (s.isEmpty || s == '.' || s == '..' || s.replaceAll('.', '').isEmpty) return 'file';
  if (!isSafeName(s, windows: true)) s = '_$s'; // reserved device name (CON.txt → _CON.txt)
  assert(isSafeName(s, windows: win));
  return s;
}

/// A path for a one-off local copy named after [name] inside [dir], checked
/// to stay inside [dir]. Creates [dir] if needed.
Future<File> safeFileIn(Directory dir, String name) async {
  await dir.create(recursive: true);
  final path = confinedPathOrThrow(dir.path, safeLocalFileName(name));
  await ensureInsideRoot(dir.path, path);
  return File(path);
}
