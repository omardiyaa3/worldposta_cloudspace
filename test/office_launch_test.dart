// Low (WOPI token in URL): the editor is opened with a POST form, so the token
// isn't in any URL. Mirrors web/src/lib/officeEditorLaunch.test.ts.
import 'package:cloudspace_app/services/drive/office_launch.dart';
import 'package:flutter_test/flutter_test.dart';

const urlWithToken = 'https://office.example.com/browser/abc/cool.html?WOPISrc=https%3A%2F%2Fdrive.example.com%2Fwopi%2Ffiles%2Ff1'
    '&access_token=tok%2Bsecret%3D&access_token_ttl=1760000000000&lang=en';

void main() {
  test('moves access_token + access_token_ttl out of the query, keeps the rest verbatim', () {
    final p = splitEditorUrl(urlWithToken);
    expect(p.action,
        'https://office.example.com/browser/abc/cool.html?WOPISrc=https%3A%2F%2Fdrive.example.com%2Fwopi%2Ffiles%2Ff1&lang=en');
    expect(p.fields, {'access_token': 'tok+secret=', 'access_token_ttl': '1760000000000'});
    expect(editorUrlHasToken(urlWithToken), isTrue);
  });

  test('keeps extra params and the fragment', () {
    final p = splitEditorUrl('$urlWithToken&Suggesting=true#x');
    expect(p.action.endsWith('&lang=en&Suggesting=true#x'), isTrue);
    expect(p.fields['access_token'], 'tok+secret=');
  });

  test('leaves a token-less URL untouched', () {
    final p = splitEditorUrl('https://o.example/cool.html?WOPISrc=x');
    expect(p.action, 'https://o.example/cool.html?WOPISrc=x');
    expect(p.fields, isEmpty);
    expect(editorUrlHasToken('https://o.example/cool.html?WOPISrc=x'), isFalse);
  });

  test('the launch page posts the token and escapes it', () {
    final html = editorLaunchHtml(
        'https://o.example/cool.html?WOPISrc=x&access_token=a%22%3E%3Cscript%3Eb&access_token_ttl=1');
    expect(html, contains('method="post"'));
    expect(html, contains('action="https://o.example/cool.html?WOPISrc=x"'));
    expect(html, isNot(contains('"><script>b')));
    expect(html, contains('name="access_token" value="a&quot;&gt;&lt;script&gt;b"'));
    expect(html, contains('name="access_token_ttl" value="1"'));
    expect(html, contains('no-referrer'));
  });
}
