// forms_phone_layout.dart — Posta Form's phone layout on Android phones with a
// small Display size (layout.dart).
//
// Posta Form switches to its desktop layout (fixed side menu, table rows) at a
// page width of 768 CSS px (Tailwind md). A phone with a high resolution and
// the smallest Display size is 769 points wide in portrait, so forms looked
// like the website. On such a screen (portrait, 768 or more wide) the page's
// viewport becomes 767 wide: one point under the line, scaled up by well under
// 1%. Landscape keeps the page's own viewport, as on every other phone.

/// Runs before Posta Form's own scripts, on Android phones only.
const String formsPhoneViewportJs = r'''
(function(){
  try {
    function want(orig) {
      var w = screen.width, h = screen.height;
      return (w >= 768 && w <= h) ? 'width=767' : orig;
    }
    function apply() {
      var m = document.querySelector('meta[name="viewport"]');
      if (!m) return false;
      if (!m.hasAttribute('data-wp-orig')) m.setAttribute('data-wp-orig', m.getAttribute('content') || 'width=device-width, initial-scale=1.0');
      var c = want(m.getAttribute('data-wp-orig'));
      if (m.getAttribute('content') !== c) m.setAttribute('content', c);
      return true;
    }
    if (!apply()) {
      var o = new MutationObserver(function () { if (apply()) o.disconnect(); });
      o.observe(document, { childList: true, subtree: true });
    }
    window.addEventListener('orientationchange', function () { setTimeout(apply, 50); });
    window.addEventListener('resize', apply);
  } catch (e) {}
})();
''';
