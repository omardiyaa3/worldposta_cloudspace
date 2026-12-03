package com.worldposta.cloudspace_app

import android.os.Build
import android.util.DisplayMetrics
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // The screen's real pixel density, so the app can tell a phone from a
        // tablet by inches (lib/config/layout.dart): points depend on the
        // user's Display size setting.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "postadrive/screen").setMethodCallHandler { call, result ->
            if (call.method == "density") {
                val m = resources.displayMetrics
                val stable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) DisplayMetrics.DENSITY_DEVICE_STABLE else m.densityDpi
                result.success(mapOf("xdpi" to m.xdpi.toDouble(), "ydpi" to m.ydpi.toDouble(), "stableDpi" to stable.toDouble()))
            } else {
                result.notImplemented()
            }
        }
    }
}
