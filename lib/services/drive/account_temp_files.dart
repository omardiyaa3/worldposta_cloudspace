// account_temp_files.dart — one temp folder per signed-in account.
//
// Previews (audio, "Open with…"), Posta Form downloads and the editor's
// browser launch page are written here, named after the file with
// [safeLocalFileName] and checked to stay inside the folder. Signing out of
// the account deletes the folder, so its files don't outlive the session.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'safe_paths.dart';

class AccountTempFiles {
  /// Where temp folders live (overridable in tests).
  static Future<Directory> Function() base = getTemporaryDirectory;

  static Future<Directory> dirFor(String accountId) async =>
      Directory(p.join((await base()).path, 'posta-drive-tmp', safeLocalFileName(accountId)));

  /// A file named after [name] in [accountId]'s temp folder.
  static Future<File> file(String accountId, String name) async => safeFileIn(await dirFor(accountId), name);

  /// Deletes [accountId]'s temp folder (best effort).
  static Future<void> wipe(String accountId) async {
    try {
      final d = await dirFor(accountId);
      if (await d.exists()) await d.delete(recursive: true);
    } catch (_) {}
  }
}
