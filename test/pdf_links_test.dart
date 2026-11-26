// M16: a link in a shared PDF may only open https or mailto (after a prompt).
import 'package:cloudspace_app/screens/drive/drive_file_preview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('https and mailto are allowed', () {
    expect(allowedPdfLink('https://worldposta.com/x?y=1')?.toString(), 'https://worldposta.com/x?y=1');
    expect(allowedPdfLink(' HTTPS://Example.com ')?.host, 'example.com');
    expect(allowedPdfLink('mailto:someone@example.com')?.scheme, 'mailto');
  });
  test('everything else is refused', () {
    for (final u in [
      'file:///C:/Windows/System32/calc.exe',
      r'file://\\attacker\share\x',
      'smb://attacker/share',
      'search-ms:query=x&crumb=location:\\\\attacker\\share',
      'ms-msdt:/id PCWDiagnostic',
      'ms-settings:',
      'javascript:alert(1)',
      'data:text/html,<script>alert(1)</script>',
      'http://example.com',
      'tel:123',
      'https://',
      'https:///path',
      'mailto:',
      'no-scheme.example.com',
      'https://example.com/\u0000x',
      'vbscript:msgbox',
    ]) {
      expect(allowedPdfLink(u), isNull, reason: u);
    }
  });
}
