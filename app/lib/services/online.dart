// Whether the provider can be reached, for the "offline" bar (screens/offline_bar.dart) and Home, which then shows the
// downloads first. A plain TCP connection to the provider's server is the test: it says more than "a network is
// there" (hotel Wi-Fi, a VPN that hangs) and takes none of the account's streams. Asked at the start, when gerdTV comes to the
// front, after a sync or a stream failed, and every 30 s while it is offline, so the bar goes by itself.
// M3U profiles have no server to ask: there only a device without any network counts as offline.

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'session.dart';

/// The provider's host and port of [server] ("http://host:8080"); null for none.
({String host, int port})? providerAddress(String server) {
  final u = Uri.tryParse(server);
  return u == null || u.host.isEmpty ? null : (host: u.host, port: u.port);
}

/// Whether [server] takes a connection; without one, whether there is any network.
Future<bool> _reaches(String server) async {
  final at = providerAddress(server);
  try {
    if (at == null) {
      return (await NetworkInterface.list()).isNotEmpty; // without loopback
    }
    final s = await Socket.connect(
      at.host,
      at.port,
      timeout: const Duration(seconds: 5),
    );
    s.destroy();
    return true;
  } catch (_) {
    return false; // no network, no such host, or not an address at all
  }
}

class Online {
  Online(this._session);
  final Session _session;

  /// Asks the network; tests answer themselves.
  @visibleForTesting
  Future<bool> Function(String server) reaches = _reaches;

  /// True while the provider can't be reached.
  final offline = ValueNotifier(false);
  Timer? _timer;
  AppLifecycleListener? _lifecycle;
  bool _asking = false;
  String? _syncError;

  /// Call once at the start (main.dart).
  void start() {
    _lifecycle ??= AppLifecycleListener(onShow: () => unawaited(check()));
    _session.addListener(_onSession);
    unawaited(check());
  }

  /// A profile opened, or a sync failed.
  void _onSession() {
    final error = _session.syncError;
    final failed = error != null && error != _syncError;
    _syncError = error;
    if (failed || _of != _session.profile?.id) unawaited(check());
  }

  String? _of;

  Future<void> check() async {
    final p = _session.profile;
    if (_asking || p == null || _session.library == null) return;
    _asking = true;
    _of = p.id;
    final was = offline.value;
    // Once more before it says so: a phone that wakes up needs a moment for its network.
    var ok = await reaches(p.server);
    if (!ok && !was) {
      await Future<void>.delayed(const Duration(seconds: 2));
      ok = await reaches(p.server);
    }
    _asking = false;
    if (_disposed) return;
    if (_of != _session.profile?.id) {
      return check(); // another one opened meanwhile
    }
    offline.value = !ok;
    _timer?.cancel();
    if (!ok) {
      _timer = Timer(const Duration(seconds: 30), () => unawaited(check()));
    } else if (was) {
      // Back: what failed meanwhile is made up for.
      if (_session.syncError != null) unawaited(_session.sync());
      unawaited(_session.downloads.check());
    }
  }

  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _lifecycle?.dispose();
    _session.removeListener(_onSession);
  }
}
