import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cloudspace_app/config/layout.dart';
import 'package:cloudspace_app/services/drive/forms_phone_layout.dart';
import 'package:cloudspace_app/services/drive/office_launch.dart';

void main() {
  testWidgets('wide layout: unfolded iPhone Duo and iPads yes, iPhones in portrait no', (t) async {
    final widths = {
      'iPhone 17 Pro Max portrait': 440.0,
      'iPhone Duo folded (outer)': 466.0,
      'iPhone Duo unfolded (inner)': 669.0,
      'iPad mini portrait': 744.0,
    };
    final got = <String, bool>{};
    for (final e in widths.entries) {
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(size: Size(e.value, 900)),
        child: Builder(builder: (c) {
          got[e.key] = isWideLayout(c);
          return const SizedBox();
        }),
      ));
    }
    expect(got, {
      'iPhone 17 Pro Max portrait': false,
      'iPhone Duo folded (outer)': false,
      'iPhone Duo unfolded (inner)': true,
      'iPad mini portrait': true,
    });
  });

  // Pixels / dpr = points; xdpi = the panel's real density.
  Size pts(double wPx, double hPx, double dpr) => Size(wPx / dpr, hPx / dpr);

  test('Android phone or not: by real screen size, not points', () {
    final cases = <String, (Size, double, ScreenDensity, bool)>{
      'Pixel 8 (6.2")': (pts(1080, 2400, 2.625), 2.625, const ScreenDensity(xdpi: 428, ydpi: 428, stableDpi: 420), true),
      'Pixel 8 landscape': (pts(2400, 1080, 2.625), 2.625, const ScreenDensity(xdpi: 428, ydpi: 428, stableDpi: 420), true),
      // 1440 px + smallest Display size: 768 × 1664 points.
      'S24 Ultra WQHD+, smallest Display size (6.8")': (pts(1440, 3120, 1.875), 1.875, const ScreenDensity(xdpi: 505, ydpi: 505, stableDpi: 600), true),
      'Z Fold6 folded (6.3")': (pts(968, 2376, 2.5), 2.5, const ScreenDensity(xdpi: 410, ydpi: 410, stableDpi: 420), true),
      'Z Fold6 unfolded (7.6")': (pts(1856, 2160, 2.3375), 2.3375, const ScreenDensity(xdpi: 374, ydpi: 374, stableDpi: 374), false),
      'Tab S9 (11")': (pts(1600, 2560, 2), 2, const ScreenDensity(xdpi: 274, ydpi: 274, stableDpi: 320), false),
      // A bogus xdpi: the default density decides (411 default points → phone).
      'phone reporting xdpi 72': (pts(1080, 2400, 2.625), 2.625, const ScreenDensity(xdpi: 72, ydpi: 72, stableDpi: 420), true),
      'tablet reporting xdpi 72': (pts(1600, 2560, 2), 2, const ScreenDensity(xdpi: 72, ydpi: 72, stableDpi: 320), false),
    };
    cases.forEach((name, c) {
      expect(isPhoneScreen(c.$1, c.$2, c.$3), c.$4, reason: name);
    });
    expect(isPhoneScreen(const Size(400, 800), 2.6, null), isNull);
  });

  testWidgets('Android: a phone at 769 points keeps the phone layout; an unfolded Fold gets the wide one', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => ScreenDensity.current = null);
    bool? wide;
    Future<void> check(Size px, double dpr, ScreenDensity d) async {
      ScreenDensity.current = d;
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(size: pts(px.width, px.height, dpr), devicePixelRatio: dpr),
        child: Builder(builder: (c) {
          wide = isWideLayout(c);
          return const SizedBox();
        }),
      ));
    }

    await check(const Size(1440, 3120), 1.875, const ScreenDensity(xdpi: 505, ydpi: 505, stableDpi: 600));
    expect(wide, isFalse);
    await check(const Size(2400, 1080), 2.625, const ScreenDensity(xdpi: 428, ydpi: 428, stableDpi: 420));
    expect(wide, isFalse, reason: 'phone in landscape');
    await check(const Size(1856, 2160), 2.3375, const ScreenDensity(xdpi: 374, ydpi: 374, stableDpi: 374));
    expect(wide, isTrue);
    debugDefaultTargetPlatformOverride = null; // before the test ends (Flutter checks)
  });

  test('editor phone-layout script only narrows screens 768+ on both sides', () {
    expect(officePhoneLayoutJs, contains('a >= 768 && b >= 768'));
    expect(officePhoneLayoutJs, contains('767'));
  });

  test('forms phone viewport: 767 wide only in portrait at 768+ (Posta Form md = 768)', () {
    expect(formsPhoneViewportJs, contains('w >= 768 && w <= h'));
    expect(formsPhoneViewportJs, contains("'width=767'"));
    expect(formsPhoneViewportJs, contains('data-wp-orig'), reason: 'landscape restores the page viewport');
  });
}
