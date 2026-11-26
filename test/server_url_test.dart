// The server field: https only; a non-official server needs confirmation.
import 'package:cloudspace_app/services/drive/server_url.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('https addresses are normalised', () {
    expect(normalizeServerUrl('https://drive.worldposta.com/'), 'https://drive.worldposta.com');
    expect(normalizeServerUrl('  Drive.Example.com  '), 'https://drive.example.com');
    expect(normalizeServerUrl('https://portal.worldposta.com:2023'), 'https://portal.worldposta.com:2023');
  });

  test('http is refused (release)', () {
    for (final s in ['http://drive.example.com', 'http://localhost:3004', 'ftp://x.com', 'javascript:alert(1)',
        'https://', 'https://user:pw@drive.example.com', 'https://d.example.com/?x=1', '']) {
      expect(() => normalizeServerUrl(s, allowLocalHttp: false), throwsA(isA<ServerUrlException>()), reason: s);
    }
  });

  test('http to a local server only in debug', () {
    expect(normalizeServerUrl('http://localhost:3004', allowLocalHttp: true), 'http://localhost:3004');
    expect(normalizeServerUrl('http://127.0.0.1:3004/', allowLocalHttp: true), 'http://127.0.0.1:3004');
    expect(() => normalizeServerUrl('http://drive.example.com', allowLocalHttp: true), throwsA(isA<ServerUrlException>()));
  });

  test('official server', () {
    expect(isOfficialDriveServer('https://drive.worldposta.com'), isTrue);
    expect(isOfficialDriveServer('https://DRIVE.worldposta.com'), isTrue);
    expect(isOfficialDriveServer('https://drive.worldposta.com.evil.com'), isFalse);
    expect(isOfficialDriveServer('https://drive.worldposta.com:8443'), isFalse);
    expect(isOfficialDriveServer('http://drive.worldposta.com'), isFalse);
    expect(isOfficialDriveServer('https://evil.com'), isFalse);
  });
}
