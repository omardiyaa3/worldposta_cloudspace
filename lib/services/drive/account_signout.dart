// account_signout.dart — what signing out of one account does besides
// forgetting its token: revoke the token on the server, and remove what the
// account left on this device.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as inapp;

import '../../config/drive_constants.dart';
import 'account_temp_files.dart';
import 'drive_account.dart';
import 'drive_client.dart';
import 'drive_offline_store.dart';

/// Revokes [token] on the Drive at [serverUrl]:
/// `DELETE /api/v1/me/tokens/current`. Best effort with a short timeout: a
/// server without the endpoint (404), an already-dead token (401) or no
/// network must not stop the user from signing out.
Future<void> revokeDriveToken(String serverUrl, String token, {DriveClient? client}) async {
  try {
    await (client ?? DriveClient(baseUrl: serverUrl, token: token))
        .delete('/api/v1/me/tokens/current')
        .timeout(const Duration(seconds: 4));
  } catch (e) {
    debugPrint('Sign-out: token not revoked on the server ($e)');
  }
}

/// Removes what [account] left on this device: offline copies, temp files
/// (previews, "Open with", form downloads, editor launch pages) and the web
/// views' cookies for Posta Form and the Drive. Never throws.
Future<void> cleanUpSignedOutAccount(DriveAccount account) async {
  await DriveOfflineStore.wipeAccount(account.id);
  await AccountTempFiles.wipe(account.id);
  try {
    final cookies = inapp.CookieManager.instance();
    for (final url in {DriveConstants.formsUrl, account.serverUrl}) {
      if (url.isEmpty) continue;
      await cookies.deleteCookies(url: inapp.WebUri(url));
    }
  } catch (e) {
    debugPrint('Sign-out: cookies not cleared ($e)');
  }
}
