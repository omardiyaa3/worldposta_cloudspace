// auth_navigator_key.dart — the root Navigator's key, renewed whenever the app
// signs in or out.
//
// The root widget swaps MaterialApp.home between the sign-in screen and the
// Drive, and adds/removes the cache and sync providers above MaterialApp at the
// same moment. That change of tree shape rebuilds MaterialApp from scratch. With
// a long-lived GlobalKey on its Navigator, Flutter moves the OLD Navigator (and
// its first route, built from the old `home`) into the new MaterialApp, so the
// app stayed on the sign-in screen after a successful sign-in (and on the Drive
// after signing out). A fresh key at each sign-in/sign-out gives a fresh
// Navigator — what the app did before it had a navigator key.

import 'package:flutter/widgets.dart';

class AuthNavigatorKey {
  GlobalKey<NavigatorState> _key = GlobalKey<NavigatorState>();
  bool? _loggedIn;

  /// The key to give MaterialApp.navigatorKey for this build.
  GlobalKey<NavigatorState> keyFor(bool loggedIn) {
    if (_loggedIn != null && _loggedIn != loggedIn) _key = GlobalKey<NavigatorState>();
    _loggedIn = loggedIn;
    return _key;
  }

  /// The current root navigator (for pushes from outside the tree, e.g. a
  /// snackbar action).
  NavigatorState? get currentState => _key.currentState;
}
