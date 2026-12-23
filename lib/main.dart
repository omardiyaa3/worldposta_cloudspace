import 'dart:io';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'config/layout.dart';
import 'config/theme.dart';
import 'services/drive/drive_account_manager.dart';
import 'services/drive/drive_file_links.dart';
import 'services/drive/drive_account_stores.dart';
import 'services/drive/drive_cache.dart';
import 'services/drive/drive_offline_store.dart';
import 'services/drive/drive_sync_manager.dart';
import 'services/drive/drive_sync_service.dart';
import 'services/drive/tls_roots.dart';
import 'screens/auth/drive_login_screen.dart';
import 'screens/drive/drive_home_shell.dart';
import 'services/reserved_region.dart';
import 'widgets/auth_navigator_key.dart';

final bool _isDesktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
bool _startMinimized = false;

void main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _CloudSpaceHttpOverrides();
  _startMinimized = args.contains('--minimized');

  if (_isDesktop) {
    await windowManager.ensureInitialized();
    const windowOptions = WindowOptions(size: Size(1100, 750), minimumSize: Size(400, 300), title: 'Posta Drive');
    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.setPreventClose(true);
      if (_startMinimized) {
        await windowManager.hide();
      } else {
        await windowManager.show();
        await windowManager.focus();
      }
    });
  }

  ReservedRegions.instance.start(); // iPhone Duo status bubble (iOS host)
  await ScreenDensity.load(); // Android: phone or tablet by real size (layout.dart)
  runApp(const CloudSpaceApp());
}

/// Debug builds only: accept a self-signed certificate on WorldPosta dev hosts.
/// Release builds always verify TLS — production has a public certificate, and
/// the old "host contains worldposta.com" rule also matched look-alike hosts
/// (e.g. evil-worldposta.com) and any interceptor's certificate.
///
/// Windows, Android and Linux also trust the roots the app carries
/// (tls_roots.dart): the Drive's certificate chains to a root many PCs lack.
class _CloudSpaceHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final apple = Platform.isIOS || Platform.isMacOS;
    final client = super.createHttpClient(context ?? (apple ? null : appSecurityContext()));
    if (kDebugMode) {
      client.badCertificateCallback = (X509Certificate cert, String host, int port) =>
          host == 'worldposta.com' || host.endsWith('.worldposta.com');
    }
    return client;
  }
}

class CloudSpaceApp extends StatefulWidget {
  const CloudSpaceApp({super.key});
  @override
  State<CloudSpaceApp> createState() => _CloudSpaceAppState();
}

class _CloudSpaceAppState extends State<CloudSpaceApp> with TrayListener, WindowListener {
  final _tokenStore = SecureTokenStore();
  late final _accountMgr = DriveAccountManager(tokens: _tokenStore, meta: PrefsAccountMetaStore());
  DriveCache? _cache;
  DriveSyncManager? _syncManager;
  String? _lastActiveId;
  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    if (_isDesktop) {
      trayManager.addListener(this);
      windowManager.addListener(this);
    }
    _init();
  }

  Future<void> _init() async {
    await _tokenStore.migrateFromPlainPrefs(); // tokens older builds left in plain prefs
    await _accountMgr.init();
    _accountMgr.addListener(_onAuthChanged);
    unawaited(DriveFileLinks.instance.start()); // Drive file links open here
    _setupCache();
    if (_isDesktop) await _initTray();
    setState(() => _initialized = true);
  }

  /// Rebind the cache + sync to the active account. Disposing the old services
  /// before building new ones guarantees one account's data (and sync journal)
  /// never lingers in another's session (isolation).
  void _setupCache() {
    final active = _accountMgr.activeAccount;
    final activeId = active?.id;
    if (active != null && (_cache == null || activeId != _lastActiveId)) {
      _cache?.dispose();
      _syncManager?.dispose();
      _cache = DriveCache(_accountMgr.activeApi!, offline: DriveOfflineStore(active.id))..init();
      _syncManager = DriveSyncManager(_accountMgr.activeApi!, active.id)..init();
      _lastActiveId = activeId;
    } else if (active == null) {
      _cache?.dispose();
      _syncManager?.dispose();
      _cache = null;
      _syncManager = null;
      _lastActiveId = null;
    }
  }

  void _onAuthChanged() {
    _setupCache();
    if (mounted) setState(() {});
    _showExpiredNotices();
  }

  final _messengerKey = GlobalKey<ScaffoldMessengerState>();
  /// Renewed on every sign-in/sign-out (see AuthNavigatorKey for why).
  final _navigatorKey = AuthNavigatorKey();

  /// The server stopped accepting an account's token (expired, revoked,
  /// offboarded): that account was signed out — say so, and offer to sign in
  /// again. With no account left, the sign-in screen is already showing.
  void _showExpiredNotices() {
    final gone = _accountMgr.expiredAccounts;
    if (gone.isEmpty) return;
    _accountMgr.clearExpiredNotices();
    final who = gone.map((a) => a.email.isNotEmpty ? a.email : a.displayName).toSet().join(', ');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _messengerKey.currentState?.showSnackBar(SnackBar(
        duration: const Duration(seconds: 12),
        content: Text('Your session for $who has ended. Please sign in again.'),
        action: _accountMgr.isLoggedIn
            ? SnackBarAction(
                label: 'Sign in',
                onPressed: () {
                  final nav = _navigatorKey.currentState;
                  nav?.push(MaterialPageRoute(
                      builder: (_) => DriveLoginScreen(onSignedIn: () => nav.popUntil((r) => r.isFirst))));
                },
              )
            : null,
      ));
    });
  }

  // ── tray / window (desktop) ────────────────────────────────────────────────

  Future<String> _resolveTrayIcon() async {
    try {
      final byteData = await rootBundle.load('assets/logo.png');
      final tempDir = await getTemporaryDirectory();
      final ext = Platform.isWindows ? 'ico' : 'png';
      final iconFile = File('${tempDir.path}/cloudspace_tray.$ext');
      if (Platform.isWindows) {
        await iconFile.writeAsBytes(_pngToIco(byteData.buffer.asUint8List()));
      } else {
        await iconFile.writeAsBytes(byteData.buffer.asUint8List());
      }
      return iconFile.path;
    } catch (_) {
      return 'assets/logo.png';
    }
  }

  List<int> _pngToIco(List<int> png) {
    final size = png.length;
    final ico = <int>[0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 1, 0, 32, 0];
    ico.addAll([size & 0xFF, (size >> 8) & 0xFF, (size >> 16) & 0xFF, (size >> 24) & 0xFF]);
    ico.addAll([22, 0, 0, 0]);
    ico.addAll(png);
    return ico;
  }

  Future<void> _initTray() async {
    try {
      await trayManager.setIcon(await _resolveTrayIcon(), isTemplate: false);
      await trayManager.setToolTip('Posta Drive');
      await trayManager.setContextMenu(Menu(items: [
        MenuItem(label: 'Show Posta Drive', onClick: (_) async { await windowManager.show(); await windowManager.focus(); }),
        MenuItem.separator(),
        MenuItem(label: 'Quit', onClick: (_) async {
          await trayManager.destroy();
          await windowManager.setPreventClose(false);
          await windowManager.close();
        }),
      ]));
    } catch (_) {}
  }

  @override
  void onTrayIconMouseDown() async { await windowManager.show(); await windowManager.focus(); }
  @override
  void onTrayIconRightMouseDown() async { await trayManager.popUpContextMenu(); }
  @override
  void onWindowClose() async { await windowManager.hide(); }

  @override
  void dispose() {
    if (_isDesktop) {
      trayManager.removeListener(this);
      windowManager.removeListener(this);
    }
    _accountMgr.removeListener(_onAuthChanged);
    _cache?.dispose();
    _syncManager?.dispose();
    _accountMgr.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_initialized) {
      return const MaterialApp(home: Scaffold(body: Center(child: CircularProgressIndicator())));
    }
    final loggedIn = _accountMgr.isLoggedIn;
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<DriveAccountManager>.value(value: _accountMgr),
        if (_cache != null) ChangeNotifierProvider<DriveCache>.value(value: _cache!),
        if (_syncManager != null) ...[
          ChangeNotifierProvider<DriveSyncManager>.value(value: _syncManager!),
          // The primary (whole-Drive) pairing — existing screens read this.
          ChangeNotifierProvider<DriveSyncService>.value(value: _syncManager!.primary),
        ],
      ],
      child: MaterialApp(
        scaffoldMessengerKey: _messengerKey,
        navigatorKey: _navigatorKey.keyFor(loggedIn),
        title: 'Posta Drive',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        // Key on the active account so the whole tree rebuilds on switch and no
        // widget keeps a stale account's state.
        home: loggedIn ? DriveHomeShell(key: ValueKey(_lastActiveId)) : const DriveLoginScreen(),
      ),
    );
  }
}
