// The root swaps MaterialApp.home between sign-in and the Drive while adding or
// removing providers above MaterialApp (as main.dart does). With one long-lived
// GlobalKey on the Navigator the old Navigator — still showing the old home —
// was carried into the rebuilt MaterialApp: the app stayed on the sign-in
// screen after signing in. AuthNavigatorKey renews the key on each flip.
import 'package:cloudspace_app/widgets/auth_navigator_key.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _Auth extends ChangeNotifier {
  bool loggedIn = false;
  void set(bool v) {
    loggedIn = v;
    notifyListeners();
  }
}

class _Root extends StatefulWidget {
  final _Auth auth;
  final GlobalKey<NavigatorState> Function(bool loggedIn) navKey;
  const _Root(this.auth, this.navKey);
  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> {
  @override
  void initState() {
    super.initState();
    widget.auth.addListener(() => setState(() {}));
  }

  @override
  Widget build(BuildContext context) {
    final loggedIn = widget.auth.loggedIn;
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<_Auth>.value(value: widget.auth),
        if (loggedIn) Provider<int>.value(value: 1), // like the cache/sync providers
      ],
      child: MaterialApp(navigatorKey: widget.navKey(loggedIn), home: Text(loggedIn ? 'DRIVE' : 'SIGN IN')),
    );
  }
}

void main() {
  testWidgets('home follows sign-in and sign-out with AuthNavigatorKey', (t) async {
    final auth = _Auth();
    final key = AuthNavigatorKey();
    await t.pumpWidget(_Root(auth, key.keyFor));
    expect(find.text('SIGN IN'), findsOneWidget);
    auth.set(true);
    await t.pumpAndSettle();
    expect(find.text('DRIVE'), findsOneWidget);
    expect(key.currentState, isNotNull);
    auth.set(false);
    await t.pumpAndSettle();
    expect(find.text('SIGN IN'), findsOneWidget);
  });

  testWidgets('a fixed GlobalKey shows the bug this guards against', (t) async {
    final auth = _Auth();
    final fixed = GlobalKey<NavigatorState>();
    await t.pumpWidget(_Root(auth, (_) => fixed));
    auth.set(true);
    await t.pumpAndSettle();
    expect(find.text('SIGN IN'), findsOneWidget); // stuck: the old Navigator was reused
  });

  test('the key changes only when the sign-in state flips', () {
    final k = AuthNavigatorKey();
    final a = k.keyFor(false);
    expect(k.keyFor(false), same(a));
    final b = k.keyFor(true);
    expect(b, isNot(same(a)));
    expect(k.keyFor(true), same(b));
    expect(k.keyFor(false), isNot(same(b)));
  });
}
