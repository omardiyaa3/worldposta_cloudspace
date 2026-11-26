// H2: the sign-in web view's onToken bridge only accepts a token from the
// Drive's own https origin.
import 'package:cloudspace_app/screens/auth/drive_sso_login_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final drive = Uri.parse('https://drive.worldposta.com');
  test('the Drive itself over https is trusted', () {
    expect(isTrustedTokenOrigin(Uri.parse('https://drive.worldposta.com/'), drive), isTrue);
    expect(isTrustedTokenOrigin(Uri.parse('https://DRIVE.worldposta.com/files?x=1'), drive), isTrue);
  });
  test('anything else is not', () {
    for (final u in [
      'http://drive.worldposta.com/',
      'https://drive.worldposta.com.evil.com/',
      'https://evil.com/?return=https://drive.worldposta.com',
      'https://drive.worldposta.com:8443/',
      'https://admin.worldposta.com/login',
      'about:blank',
      'data:text/html,hi',
    ]) {
      expect(isTrustedTokenOrigin(Uri.parse(u), drive), isFalse, reason: u);
    }
    expect(isTrustedTokenOrigin(null, drive), isFalse);
    expect(isTrustedTokenOrigin(Uri.parse('http://drive.test/'), Uri.parse('http://drive.test')), isFalse);
  });
  test('a custom port must match', () {
    final d = Uri.parse('https://portal.worldposta.com:2023');
    expect(isTrustedTokenOrigin(Uri.parse('https://portal.worldposta.com:2023/'), d), isTrue);
    expect(isTrustedTokenOrigin(Uri.parse('https://portal.worldposta.com/'), d), isFalse);
  });
}
