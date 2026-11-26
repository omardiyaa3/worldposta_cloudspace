// server_url.dart — checking the Drive server address the user types.
//
// The app sends that server the SSO's access token (to mint its Drive token)
// and trusts it with file names, so: https only (plain http only for a local
// development server in debug builds), and a server that isn't the official
// Drive gets an explicit warning before any sign-in is sent to it.

import 'package:flutter/foundation.dart' show kDebugMode;

import '../../config/drive_constants.dart';

class ServerUrlException implements Exception {
  final String message;
  ServerUrlException(this.message);
  @override
  String toString() => message;
}

const _localHosts = {'localhost', '127.0.0.1', '::1', '10.0.2.2'};

/// The Drive base URL for what the user typed ("drive.example.com" →
/// "https://drive.example.com"), without a trailing slash. Throws
/// [ServerUrlException] for anything but https — http is accepted only for
/// a local server and only when [allowLocalHttp] (debug builds).
String normalizeServerUrl(String input, {bool allowLocalHttp = kDebugMode}) {
  var s = input.trim();
  if (s.isEmpty) throw ServerUrlException('Enter your Drive server URL.');
  if (!s.contains('://')) s = 'https://$s';
  final u = Uri.tryParse(s);
  if (u == null || u.host.isEmpty) throw ServerUrlException('That isn\'t a valid server address.');
  final scheme = u.scheme.toLowerCase();
  final local = _localHosts.contains(u.host.toLowerCase());
  if (scheme == 'http' && !(allowLocalHttp && local)) {
    throw ServerUrlException('The server address must start with https://.');
  }
  if (scheme != 'https' && scheme != 'http') throw ServerUrlException('The server address must start with https://.');
  if (u.userInfo.isNotEmpty || u.hasQuery || u.hasFragment) {
    throw ServerUrlException('Enter just the server address, like https://drive.example.com.');
  }
  var out = u.replace(scheme: scheme, host: u.host.toLowerCase()).toString();
  while (out.endsWith('/')) {
    out = out.substring(0, out.length - 1);
  }
  return out;
}

/// True when [serverUrl] is the official Posta Drive (https, default port).
bool isOfficialDriveServer(String serverUrl) {
  final u = Uri.tryParse(serverUrl);
  final official = Uri.parse(DriveConstants.defaultServerUrl);
  return u != null &&
      u.scheme == 'https' &&
      u.host.toLowerCase() == official.host &&
      u.port == official.port;
}
