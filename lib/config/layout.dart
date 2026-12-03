// layout.dart — when the app switches to its wide layout (sidebar instead of
// the bottom bar), and which Android devices are phones.
//
// 600 points: every iPhone in portrait stays below it; the unfolded iPhone Duo
// (669 pt), iPads and desktop windows are above it.
//
// Android: points alone are not enough. A phone with a high resolution and
// Display size set small reports 600–800 points (a 6.8" phone at 1440 px and
// the smallest Display size: 769 pt), so it got the tablet layout — and the
// Office editor (Collabora: desktop layout from 768 pt) its desktop layout.
// So on Android the real size of the screen decides: below about 7.3 inches
// diagonal (every phone, a folded foldable) it is a phone, whatever the
// Display size or orientation; unfolded foldables (7.6") and tablets are not.
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const double kWideLayoutWidth = 600;

/// Screens smaller than this (diagonal, inches) are phones.
const double kPhoneMaxInches = 7.3;

/// The Android screen's pixel densities (DisplayMetrics), read once at start.
class ScreenDensity {
  final double xdpi, ydpi;

  /// The device's default density (DENSITY_DEVICE_STABLE): not changed by the
  /// user's Display size setting.
  final double stableDpi;
  const ScreenDensity({required this.xdpi, required this.ydpi, required this.stableDpi});

  static ScreenDensity? current;
  static const _channel = MethodChannel('postadrive/screen');

  /// Android only; leaves [current] null when unavailable (old rule applies).
  static Future<void> load() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      final m = await _channel.invokeMapMethod<String, dynamic>('density');
      if (m == null) return;
      current = ScreenDensity(
        xdpi: (m['xdpi'] as num).toDouble(),
        ydpi: (m['ydpi'] as num).toDouble(),
        stableDpi: (m['stableDpi'] as num).toDouble(),
      );
    } catch (_) {/* older build without the channel: points decide */}
  }
}

/// Whether a window of [logical] points at [dpr] pixels per point is on a
/// phone, from the screen's densities. Null when [d] is unusable.
///
/// The panel's real density (xdpi/ydpi) gives inches. Some devices report a
/// bogus xdpi; then the default density gives the width in default points
/// (Android's own phone/tablet line: 600).
bool? isPhoneScreen(Size logical, double dpr, ScreenDensity? d) {
  if (d == null || dpr <= 0) return null;
  final w = logical.width * dpr, h = logical.height * dpr; // pixels
  bool sane(double dpi) => d.stableDpi > 0 ? dpi >= d.stableDpi * 0.5 && dpi <= d.stableDpi * 2 : dpi >= 100 && dpi <= 1000;
  if (sane(d.xdpi) && sane(d.ydpi)) {
    final inches = math.sqrt(math.pow(w / d.xdpi, 2) + math.pow(h / d.ydpi, 2));
    return inches < kPhoneMaxInches;
  }
  if (d.stableDpi > 0) return math.min(w, h) * 160 / d.stableDpi < kWideLayoutWidth;
  return null;
}

/// An Android phone (by real screen size). False on every other platform.
bool isAndroidPhone(BuildContext context) {
  if (defaultTargetPlatform != TargetPlatform.android) return false;
  final mq = MediaQuery.of(context);
  return isPhoneScreen(mq.size, mq.devicePixelRatio, ScreenDensity.current) ?? false;
}

bool isWideLayout(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= kWideLayoutWidth && !isAndroidPhone(context);
