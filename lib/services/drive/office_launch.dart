// office_launch.dart — opening the Office editor without the WOPI
// access_token in a URL (mirrors the web app's officeEditorLaunch.ts).
//
// POST /files/{id}/wopi-edit-url returns
//   https://office…/cool.html?WOPISrc=…&access_token=…&access_token_ttl=…&lang=en
// Loading that URL puts a 10-hour bearer token in web view / browser history,
// Referer headers and proxy or editor access logs. Collabora also takes the
// token as POSTed form fields (its documented host-page integration), so the
// two token parameters move out of the query into a hidden form that submits
// itself; every other parameter keeps its exact encoding in the URL.

import 'dart:convert';

const _tokenKeys = {'access_token', 'access_token_ttl'};

String _decode(String v) {
  try {
    return Uri.decodeQueryComponent(v);
  } catch (_) {
    return v;
  }
}

/// [url] with access_token / access_token_ttl removed ([action]), and those
/// two as form [fields] (only the ones present).
({String action, Map<String, String> fields}) splitEditorUrl(String url) {
  final hashAt = url.indexOf('#');
  final hash = hashAt >= 0 ? url.substring(hashAt) : '';
  final noHash = hashAt >= 0 ? url.substring(0, hashAt) : url;
  final qAt = noHash.indexOf('?');
  if (qAt < 0) return (action: url, fields: const {});
  final base = noHash.substring(0, qAt);
  final fields = <String, String>{};
  final kept = <String>[];
  for (final part in noHash.substring(qAt + 1).split('&')) {
    if (part.isEmpty) continue;
    final eq = part.indexOf('=');
    final key = _decode(eq < 0 ? part : part.substring(0, eq));
    if (_tokenKeys.contains(key)) {
      fields[key] = eq < 0 ? '' : _decode(part.substring(eq + 1));
    } else {
      kept.add(part);
    }
  }
  return (action: base + (kept.isEmpty ? '' : '?${kept.join('&')}') + hash, fields: fields);
}

/// Runs before the editor's own scripts on an Android phone (layout.dart).
/// Collabora shows its phone layout only when screen.width or screen.height is
/// under 768 points, so a phone with a small Display size (769 pt wide) got the
/// desktop layout. When both sides are 768 or more, screen.width reads 767.
const String officePhoneLayoutJs = r'''
(function(){
  try {
    var P = Screen.prototype, w = Object.getOwnPropertyDescriptor(P, 'width'), h = Object.getOwnPropertyDescriptor(P, 'height');
    if (!w || !w.get || !h || !h.get) return;
    Object.defineProperty(P, 'width', { configurable: true, enumerable: true, get: function () {
      var a = w.get.call(this), b = h.get.call(this);
      return (a >= 768 && b >= 768) ? 767 : a;
    }});
  } catch (e) {}
})();
''';

/// True when [url] carries the WOPI token (so it should be POSTed).
bool editorUrlHasToken(String url) => splitEditorUrl(url).fields.containsKey('access_token');

/// A tiny page that POSTs the token fields to the editor as soon as it loads.
String editorLaunchHtml(String url) {
  final parts = splitEditorUrl(url);
  final esc = const HtmlEscape(HtmlEscapeMode.attribute);
  final inputs = parts.fields.entries
      .map((e) => '<input type="hidden" name="${esc.convert(e.key)}" value="${esc.convert(e.value)}">')
      .join();
  return '<!doctype html><html><head><meta charset="utf-8">'
      '<meta name="referrer" content="no-referrer">'
      '<meta name="viewport" content="width=device-width,initial-scale=1">'
      '<title>Opening…</title></head><body>'
      '<form id="f" method="post" action="${esc.convert(parts.action)}">$inputs</form>'
      '<script>document.getElementById("f").submit();</script>'
      '<noscript><p>Opening the editor needs JavaScript.</p></noscript>'
      '</body></html>';
}
