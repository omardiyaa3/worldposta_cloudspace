// account_signout.dart — what signing out of one account does besides
// forgetting its token: revoke the token on the server, and remove what the
// account left on this device.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as inapp;
import 'package:http/http.dart' as http;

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
  await _endFormsSession();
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

/// Ends the Posta Form in-app session on the server (it lives in Redis, so
/// deleting the cookie alone would leave it valid until it times out):
/// `POST <forms>/api/v1/session/logout` with the web view's session cookie
/// and Posta Form's own Origin (the route is same-origin only). Best effort.
Future<void> _endFormsSession({http.Client? client}) async {
  try {
    final jar = inapp.CookieManager.instance();
    final c = await jar.getCookie(
        url: inapp.WebUri(DriveConstants.formsUrl), name: 'pf_app_session');
    final v = c?.value?.toString() ?? '';
    if (v.isEmpty) return;
    final cl = client ?? http.Client();
    try {
      await cl.post(Uri.parse('${DriveConstants.formsUrl}/api/v1/session/logout'),
          headers: {
            'Cookie': 'pf_app_session=$v',
            'Origin': DriveConstants.formsUrl,
          }).timeout(const Duration(seconds: 4));
    } finally {
      if (client == null) cl.close();
    }
  } catch (e) {
    debugPrint('Sign-out: Posta Form session not ended on the server ($e)');
  }
}
