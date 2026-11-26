// M17: tokens never stay in plain SharedPreferences.
import 'package:cloudspace_app/services/drive/drive_account_stores.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a plaintext token from an older build moves to the keystore and leaves prefs', () async {
    SharedPreferences.setMockInitialValues({'drive_token_a1': 'dk_plain', 'drive_accounts': '[]'});
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureTokenStore();
    await store.migrateFromPlainPrefs();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.startsWith('drive_token_')), isEmpty);
    expect(prefs.getString('drive_accounts'), '[]'); // nothing else touched
    expect(await store.read('a1'), 'dk_plain');
  });

  test('the keystore copy wins over a stale plaintext one', () async {
    SharedPreferences.setMockInitialValues({'drive_token_a1': 'dk_old'});
    FlutterSecureStorage.setMockInitialValues({'drive_token_a1': 'dk_new'});
    final store = SecureTokenStore();
    await store.migrateFromPlainPrefs();
    expect(await store.read('a1'), 'dk_new');
    expect((await SharedPreferences.getInstance()).getString('drive_token_a1'), isNull);
  });

  test('write and delete use only the keystore', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureTokenStore();
    await store.write('b2', 'dk_x');
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(await store.read('b2'), 'dk_x');
    await store.delete('b2');
    expect(await store.read('b2'), isNull);
  });
}
