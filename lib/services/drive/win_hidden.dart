// win_hidden.dart — set/clear the Windows "Hidden" file attribute.
//
// On Unix a leading-dot name (our .cloudspace_sync_*.json journal) is hidden by
// convention; on Windows it is not, so the journal shows up in the user's sync
// folder. Windows also refuses a truncate-write (CREATE_ALWAYS) on a Hidden
// file with "access denied", so the journal writer clears the flag before
// writing and sets it again afterwards.
//
// Everything here is a no-op on non-Windows platforms and best-effort on
// Windows (the attribute is cosmetic — never fail a sync over it).
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

const int _fileAttributeHidden = 0x2; // FILE_ATTRIBUTE_HIDDEN
const int _invalidFileAttributes = 0xFFFFFFFF; // GetFileAttributesW failure

/// Sets (or clears, when [hidden] is false) the Hidden attribute on [path].
/// No-op off Windows; swallows any error.
void setWindowsHidden(String path, bool hidden) {
  if (!Platform.isWindows) return;
  final p = path.toNativeUtf16();
  try {
    final cur = GetFileAttributes(p);
    if (cur == _invalidFileAttributes) return; // missing or unreadable
    final next = hidden ? (cur | _fileAttributeHidden) : (cur & ~_fileAttributeHidden);
    if (next != cur) SetFileAttributes(p, next);
  } catch (_) {
    // best effort — a visible journal is harmless
  } finally {
    malloc.free(p);
  }
}
