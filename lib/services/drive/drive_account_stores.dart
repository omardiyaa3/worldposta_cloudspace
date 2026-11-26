// drive_account_stores.dart — concrete persistence for Drive accounts.
//
// Tokens → flutter_secure_storage (OS keystore) only. Account metadata + the active
// pointer → SharedPreferences (non-secret only). Kept separate from the manager
// so the manager stays unit-testable with in-memory fakes.

import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'drive_account.dart';

/// Per-account token store backed by the OS keystore. There is deliberately
/// no plaintext fallback: when the keystore can't be read the account has to
/// sign in again, and when it can't be written signing in fails — a token never
/// lands in SharedPreferences (which is a plain file, and on Android was part
/// of the device backup). Builds up to 1.0.11 did fall back to prefs;
/// [migrateFromPlainPrefs] moves any such token into the keystore (or drops
/// it) at startup.
class SecureTokenStore implements TokenStore {
  // macOS: the classic keychain. The data-protection keychain (the plugin's
  // default) needs a keychain-access-group entitlement + profile; without it
  // every write failed.
  // The keychain entry's name is what macOS shows in its "wants to use your
  // confidential information stored in …" prompt, so it says "Posta Drive"
  // rather than the plugin's default "flutter_secure_storage_service".
  static const _macService = 'Posta Drive';
  final FlutterSecureStorage _secure = const FlutterSecureStorage(
    mOptions: MacOsOptions(useDataProtectionKeyChain: false, accountName: _macService),
  );
  // Where builds up to 1.0.6 kept tokens on the Mac; moved on first read.
  final FlutterSecureStorage _legacyMac = const FlutterSecureStorage(
    mOptions: MacOsOptions(useDataProtectionKeyChain: false),
  );

  static const _prefix = 'drive_token_';
  String _key(String accountId) => '$_prefix$accountId';

  /// Moves tokens that older builds wrote to plain SharedPreferences into the
  /// keystore, and removes every plaintext copy either way. Never throws.
  Future<void> migrateFromPlainPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final k in prefs.getKeys().where((k) => k.startsWith(_prefix)).toList()) {
        final plain = prefs.getString(k);
        try {
          if (plain != null && plain.isNotEmpty && await _secure.read(key: k) == null) {
            await _secure.write(key: k, value: plain);
          }
        } catch (e) {
          debugPrint('SecureTokenStore: dropping a plaintext token (keystore unavailable): $e');
        }
        await prefs.remove(k);
      }
    } catch (e) {
      debugPrint('SecureTokenStore: plaintext token migration failed: $e');
    }
  }

  /// The account's token, or null — also when the keystore can't be read, so
  /// that account signs in again.
  @override
  Future<String?> read(String accountId) async {
    try {
      final token = await _secure.read(key: _key(accountId));
      if (token != null || !_isMac) return token;
      return await _moveFromLegacy(accountId);
    } catch (e) {
      debugPrint('SecureTokenStore: keystore unreadable, sign in again: $e');
      return null;
    }
  }

  static bool get _isMac => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// Moves a token saved under the old keychain name to the new one. A failure
  /// here (the user declined macOS's prompt, say) just means signing in again.
  Future<String?> _moveFromLegacy(String accountId) async {
    try {
      final token = await _legacyMac.read(key: _key(accountId));
      if (token == null) return null;
      await _secure.write(key: _key(accountId), value: token);
      try {
        await _legacyMac.delete(key: _key(accountId));
      } catch (_) {}
      return token;
    } catch (e) {
      debugPrint('SecureTokenStore: old keychain entry unreadable: $e');
      return null;
    }
  }

  /// Throws when the keystore can't store the token: the sign-in then fails
  /// with an error instead of keeping the token somewhere unprotected.
  @override
  Future<void> write(String accountId, String token) => _secure.write(key: _key(accountId), value: token);

  @override
  Future<void> delete(String accountId) async {
    try {
      await _secure.delete(key: _key(accountId));
    } catch (_) {}
    if (_isMac) {
      try {
        await _legacyMac.delete(key: _key(accountId));
      } catch (_) {}
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key(accountId)); // a copy left by an older build
    } catch (_) {}
  }
}

/// Account metadata + active pointer in SharedPreferences (no secrets).
class PrefsAccountMetaStore implements AccountMetaStore {
  static const _accountsKey = 'drive_accounts';
  static const _activeKey = 'drive_active_account';

  @override
  Future<List<Map<String, dynamic>>> loadAccounts() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_accountsKey);
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list.cast<Map<String, dynamic>>();
    } catch (e) {
      debugPrint('PrefsAccountMetaStore: bad accounts json: $e');
      return [];
    }
  }

  @override
  Future<void> saveAccounts(List<Map<String, dynamic>> metas) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_accountsKey, jsonEncode(metas));
  }

  @override
  Future<String?> loadActiveId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_activeKey);
  }

  @override
  Future<void> saveActiveId(String? id) async {
    final prefs = await SharedPreferences.getInstance();
    if (id == null) {
      await prefs.remove(_activeKey);
    } else {
      await prefs.setString(_activeKey, id);
    }
  }
}
