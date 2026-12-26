// Devices & sync (core: pairing.rs, which explains the protocol and the merge rules): pairs this install with another
// gerdTV (a phone, the TV, the Mac, the headless host) by a one-time code or QR, and syncs the open profile, its login,
// linked services, the app keys and the user data with remembered devices, two-way: on the local network first, and
// across networks through the user's own gerdTV host (core relay.rs) when a relay address is known.
//
// How the pieces connect:
// - This device listens (PairListener in the core) while the pairing screen is open and, once a device is
//   remembered, while gerdTV runs, so the other side's "Sync now" reaches it. Only a code shown on screen or a
//   remembered device's key gets in.
// - What a sync brings is merged into the profile store and database by the core; the secrets come back here
//   (AppliedInfo) and go to secure storage, then Session reloads what changed.
// - Remembered devices (their key is a secret) are one JSON list in secure storage ("peers"); the app keys' change
//   time is an app setting, so the newer set wins on both sides.
// - The system camera opens gerdTV with gerdtv://pair?a=…&c=… (Android, iOS); [link] carries it to the UI, which asks
//   before sending.
// - The relay ([relay]): one address, typed (Devices & sync, the welcome screen), else a paired host's front address,
//   else one a host announced on this network. While this device listens it waits at its doorbell there, the QR
//   names it, and Sync now falls back to it when the other device isn't on this network.
// - Auto-sync (owner decision: the apps keep themselves in step, at home and away): the paired host is the hub, so
//   every app syncs with it by itself ([autoSync]): when gerdTV starts or comes back to the front, and once a change
//   here has settled (the user data's export unchanged for one check, [autoSyncEvery], so playback's progress waits
//   until it stops; changed keys, logins, tokens and the app settings that travel count too), and every
//   [autoPullEvery] while gerdTV is at the front, so an idle device gets the others' changes too. What a sync brings
//   doesn't count as a change, so two apps never sync back and forth. A failed round waits [autoSyncRetry] (or the
//   next return to the front); every sync's result shows per device in Devices & sync ([lastSync], [lastError]).
// - App settings (the look, the logo, the relay, …; core library.rs SYNCED_APP_SETTINGS) travel with every sync,
//   each newer one wins on its own time; the core stores them in app.json and AppliedInfo.appSettings says so
//   (Session reloads).
//
// Debugging: "wrong or used code" = the code was typed wrong once (it is used up then; a new one shows). A device that
// never appears in the list: other network, guest Wi-Fi or client isolation; the QR still works (it has the address,
// and the relay's when one is known). A relayed pairing that times out: the other device has no or another relay.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState;

import '../platform/platform_bridge.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/pairing.dart';
import 'remote.dart';
import 'session.dart';

class Devices {
  Devices(this._session);
  final Session _session;

  /// App setting: this install's random id (made on first use).
  static const settingDeviceId = 'device_id';

  /// App setting: when the app keys (TMDB, OpenSubtitles) were last changed here (unix seconds).
  static const settingKeysUpdatedAt = 'keys_updated_at';

  /// app.json: when a profile's linked service was last linked or unlinked here (unix seconds), per profile and
  /// service; a sync compares them (newer wins, core pairing.rs merge_services).
  static String serviceUpdatedAt(String profileId, String service) =>
      'service_at.$profileId.$service';

  /// App setting (the core's): the newest change time of the app settings that travel (auto-sync's fingerprint).
  static const settingSettingsUpdatedAt = 'settings_updated_at';

  /// App setting: the relay address typed in; empty = found automatically ([relay]).
  static const settingRelay = 'relay_web';

  /// App setting: how many devices are remembered. The list itself is in secure storage, which is read only when
  /// this says there is one: a start without paired devices never touches the keyring (on Linux a first read before
  /// any write can wait on a keyring prompt, and froze the app under Xvfb).
  static const settingPaired = 'paired_devices';

  /// The app-wide secrets' id (Session keeps the TMDB and OpenSubtitles keys under it too).
  static const _app = 'app';

  /// The app keys that travel, by their secure-storage name.
  static const appKeyNames = [
    'tmdb',
    'opensubtitles',
    'opensubtitles-login',
    'football-data',
  ];

  /// A profile's linked services' secrets that travel: the tokens, and the own apps (tracking.dart, Premiumize's).
  static const serviceNames = [
    'premiumize',
    'premiumize-app',
    'trakt',
    'trakt-app',
    'simkl',
    'simkl-app',
  ];

  /// Remembered devices.
  final peers = ValueNotifier<List<PeerInfo>>(const []);

  /// The code the pairing screen shows (formatted); null while not pairing.
  final code = ValueNotifier<String?>(null);

  /// The last sync another device started here, or the last failure, for the screens to show. Set [failed] through
  /// [fail] only: the same reason twice must show twice.
  final applied = ValueNotifier<AppliedInfo?>(null);
  final failed = ValueNotifier<String?>(null);

  /// Reports a failed sync to the screens, also when it's the same reason as last time (a ValueNotifier only
  /// notifies on a change; else a "Synced" shown in between would stay).
  void fail(String why) {
    failed.value = null; // the screens' listeners ignore null
    failed.value = why;
  }

  /// Per remembered device (by id): when a sync with it last worked, and why the last one failed (removed once one
  /// works again), whoever started it (auto-sync, Sync now, the other device). For this run only.
  final lastSync = ValueNotifier<Map<String, DateTime>>(const {});
  final lastError = ValueNotifier<Map<String, String>>(const {});

  /// Records a sync's result with [peerId] for [lastSync] and [lastError].
  void _synced(String peerId, {Object? error}) {
    if (error == null) {
      lastSync.value = {...lastSync.value, peerId: clock()};
      lastError.value = {...lastError.value}..remove(peerId);
    } else {
      lastError.value = {...lastError.value, peerId: '$error'};
    }
  }

  /// The time source for auto-sync's waits and [lastSync]; tests move it instead of waiting.
  @visibleForTesting
  DateTime Function() clock = DateTime.now;

  /// A pairing link from the camera, waiting for the user's yes.
  final link = ValueNotifier<PairLink?>(null);

  /// Where devices on different networks meet (the host's front address), or null: the LAN only.
  final relay = ValueNotifier<String?>(null);

  /// A front address a host announced on this network (mDNS), for this run.
  String? _foundRelay;

  PairListener? _listener;
  Future<PairListener>? _starting;

  /// How often auto-sync looks for a settled change, how long it waits after a failed round, and how often it pulls
  /// with nothing changed here while gerdTV is at the front (a round costs the host one export and import).
  static const autoSyncEvery = Duration(seconds: 30);
  static const autoSyncRetry = Duration(minutes: 5);
  static const autoPullEvery = Duration(minutes: 2);
  Timer? _autoTimer;
  AppLifecycleListener? _lifecycle;

  /// The user data's fingerprint at the last auto-sync and at the last check.
  int? _syncedStamp, _seenStamp;

  /// A key, login or token changed here since the last auto-sync.
  bool _secretsChanged = false;

  /// What a sync brought is being stored: those writes aren't changes to send back.
  bool _applying = false;
  bool _autoRunning = false;
  DateTime? _autoFailed, _autoDone;

  /// gerdTV is at the front (or visible but not focused, a desktop window): the timer's pull runs only then. Phones
  /// suspend the app behind others anyway; this keeps a hidden desktop window from pulling all day.
  bool _foreground = true;

  /// The paired hosts (a remembered peer with a web address).
  Iterable<PeerInfo> get _hosts => peers.value.where((p) => p.web.isNotEmpty);

  /// iOS can't announce itself by mDNS without an entitlement: there the QR (with the address) does it.
  static bool get _announce => !Platform.isIOS;

  /// This install as others see it.
  DeviceInfo get me {
    final dir = _session.appDir!;
    var id = appSetting(dir: dir, key: settingDeviceId);
    if (id == null || id.isEmpty) {
      id = pairNewDeviceId();
      setAppSetting(dir: dir, key: settingDeviceId, value: id);
    }
    final host = Platform.localHostname;
    return DeviceInfo(
      id: id,
      // Phones report "localhost": the platform says more then.
      name: host.isEmpty || host == 'localhost' ? platformName : host,
      platform: Platform.operatingSystem,
    );
  }

  static String get platformName => switch (Platform.operatingSystem) {
    'android' => 'Android',
    'ios' => 'iPhone/iPad',
    'macos' => 'Mac',
    'linux' => 'Linux',
    final o => o,
  };

  /// Called once the session started: remembered devices, the camera's link, and listening if anyone is paired.
  Future<void> init() async {
    // Any secret changed (a key, a token, a login): the listener answers with the new state, and auto-sync sends it.
    _session.secrets.onChange = () {
      if (!_applying) _secretsChanged = true;
      unawaited(refresh());
    };
    // A token linked or unlinked here gets its time; one a sync stores keeps the other device's (in _store).
    _session.secrets.onServiceChange = (id, service) {
      if (_applying || id == _app) return;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      setAppSetting(
        dir: _session.appDir!,
        key: serviceUpdatedAt(id, service),
        value: '$now',
      );
    };
    PlatformBridge.onLink = _onLink;
    final first = await PlatformBridge.takeLink();
    if (first != null) _onLink(first);
    _updateRelay();
    final paired = appSetting(dir: _session.appDir!, key: settingPaired);
    if ((int.tryParse(paired ?? '') ?? 0) == 0) return;
    final raw = await _session.secrets.readService(_app, 'peers');
    if (raw != null) {
      try {
        peers.value = [
          for (final p in jsonDecode(raw) as List)
            PeerInfo(
              device: DeviceInfo(
                id: p['id'] as String,
                name: p['name'] as String,
                platform: p['platform'] as String,
              ),
              key: p['key'] as String,
              addr: p['addr'] as String,
              web: p['web'] as String? ?? '',
            ),
        ];
      } catch (_) {
        // Unreadable (e.g. written by a newer gerdTV): start over rather than fail the start.
      }
    }
    _updateRelay(); // a paired host's address
    if (peers.value.isNotEmpty) await _listen();
    _startAutoSync();
    unawaited(autoSync()); // at the start
  }

  /// The relay typed in (empty: none typed).
  String get typedRelay =>
      appSetting(dir: _session.appDir!, key: settingRelay) ?? '';

  /// Stores a typed relay address (empty: back to the automatic one).
  void setTypedRelay(String web) {
    setAppSetting(dir: _session.appDir!, key: settingRelay, value: web.trim());
    _updateRelay();
  }

  /// Picks the relay (typed, a paired host's, one found nearby) and tells the listener, which waits at its doorbell
  /// there (the same address again changes nothing in the core).
  void _updateRelay() {
    final host = peers.value.map((p) => p.web).where((w) => w.isNotEmpty);
    final typed = typedRelay;
    relay.value = typed.isNotEmpty ? typed : host.firstOrNull ?? _foundRelay;
    _listener?.setRelay(web: relay.value);
  }

  /// Any gerdtv:// link the system handed over: a pairing one opens its confirmation, a play link its channel.
  void _onLink(String raw) => openLink(raw) || _session.openPlayLink(raw);

  /// A pairing link from the system camera or the Mac's webcam: opens its confirmation; false when [raw] isn't one.
  bool openLink(String raw) {
    final l = pairParseLink(link: raw);
    if (l != null) link.value = l;
    return l != null;
  }

  Future<void> _savePeers() async {
    _updateRelay(); // a host paired or forgotten
    _startAutoSync();
    setAppSetting(
      dir: _session.appDir!,
      key: settingPaired,
      value: '${peers.value.length}',
    );
    await _session.secrets.writeService(
      _app,
      'peers',
      jsonEncode([
        for (final p in peers.value)
          {
            'id': p.device.id,
            'name': p.device.name,
            'platform': p.device.platform,
            'key': p.key,
            'addr': p.addr,
            'web': p.web,
          },
      ]),
    );
  }

  /// What this device offers a sync right now.
  Future<LocalInfo> local() async {
    final s = _session;
    final keys = <String, String>{};
    for (final name in appKeyNames) {
      final v = await s.secrets.readService(_app, name);
      if (v != null) keys[name] = v;
    }
    final p = s.profile;
    ProfileSecretsInfo? profile;
    if (p != null && s.hasProvider) {
      final services = <String, String>{};
      final times = <String, int>{};
      for (final name in serviceNames) {
        final v = await s.secrets.readService(p.id, name);
        if (v != null) services[name] = v;
        final at = appSetting(
          dir: s.appDir!,
          key: serviceUpdatedAt(p.id, name),
        );
        // "" = cleared (a gone profile's, Session._clearServiceTimes): no time.
        final t = int.tryParse(at ?? '');
        if (t != null) times[name] = t;
      }
      profile = ProfileSecretsInfo(
        id: p.id,
        login: await s.secrets.read(p.id) ?? const [],
        services: services,
        servicesUpdatedAt: times,
      );
    }
    return LocalInfo(
      dir: s.appDir!,
      me: me,
      appKeys: keys,
      keysUpdatedAt:
          int.tryParse(
            appSetting(dir: s.appDir!, key: settingKeysUpdatedAt) ?? '',
          ) ??
          0,
      profile: profile,
      peers: peers.value,
      port: _listener?.port(),
    );
  }

  /// Auto-sync runs while a host is paired: a check every [autoSyncEvery] and a round on every return to the front.
  void _startAutoSync() {
    if (_hosts.isEmpty) {
      _autoTimer?.cancel();
      _autoTimer = null;
      return;
    }
    _autoTimer ??= Timer.periodic(
      autoSyncEvery,
      (_) => unawaited(checkAutoSync()),
    );
    _lifecycle ??= AppLifecycleListener(
      onStateChange: (state) => _foreground =
          state == AppLifecycleState.resumed ||
          state == AppLifecycleState.inactive,
      onResume: () {
        _autoFailed = null; // back at the front: try at once
        unawaited(autoSync());
      },
    );
  }

  /// What auto-sync sends, as a fingerprint: the user data's export (as Settings → Your data writes it) and the time
  /// of the app settings that travel (any change to them here moves it).
  /// The export reads and writes out every favourite, mark and place, so it is asked only when the database was
  /// written to since: an idle check costs one number.
  Future<int?> _stamp() async {
    final lib = _session.library;
    final of = (lib, await lib?.changes());
    if (of != _dataOf) {
      _data = (await lib?.exportUserData()).hashCode;
      _dataOf =
          of; // the number from before the export: a write meanwhile asks again
    }
    return Object.hash(
      _data,
      appSetting(dir: _session.appDir!, key: settingSettingsUpdatedAt),
    );
  }

  (Library?, int?)? _dataOf;
  int _data = 0;

  /// One check: syncs when something changed here and has settled since the last check, or when the last round is
  /// [autoPullEvery] old and gerdTV is at the front (the others' changes come in then).
  @visibleForTesting
  Future<void> checkAutoSync() async {
    final stamp = await _stamp();
    final settled = stamp == _seenStamp;
    _seenStamp = stamp;
    final done = _autoDone;
    // No round worked yet (the start's failed): as due as an old one; autoSync's retry wait still applies.
    final pull =
        _foreground &&
        (done == null || clock().difference(done) >= autoPullEvery);
    if ((settled && stamp != _syncedStamp) || _secretsChanged || pull) {
      await autoSync();
    }
  }

  /// Syncs with every paired host now (LAN first, then the relay), quietly; skipped while one runs or shortly after
  /// a failed round.
  Future<void> autoSync() async {
    final failed = _autoFailed;
    if (_autoRunning ||
        _hosts.isEmpty ||
        (failed != null && clock().difference(failed) < autoSyncRetry)) {
      return;
    }
    _autoRunning = true;
    try {
      var ok = true;
      for (final h in _hosts.toList()) {
        try {
          await syncNow(h);
        } catch (e) {
          ok = false; // shown in Devices & sync (lastError, set by syncNow); the log has it too
          debugPrint('auto-sync with ${h.device.name}: $e');
        }
      }
      _autoFailed = ok ? null : clock();
      if (ok) {
        _autoDone = clock();
        _secretsChanged = false;
        // What came is part of the state now: only later changes start the next round.
        _syncedStamp = _seenStamp = await _stamp();
      }
    } finally {
      _autoRunning = false;
    }
  }

  /// The app keys changed here: they win at the next sync (and the listener answers with them from now on).
  void keysChanged() {
    setAppSetting(
      dir: _session.appDir!,
      key: settingKeysUpdatedAt,
      value: '${DateTime.now().millisecondsSinceEpoch ~/ 1000}',
    );
    _secretsChanged = true;
    unawaited(refresh());
  }

  /// The open profile, its secrets or the peers changed: the listener answers with the new state.
  Future<void> refresh() async {
    final l = _listener;
    if (l != null) l.update(local: await local());
  }

  Future<PairListener> _listen() async {
    final l = _listener;
    if (l != null) return l;
    return _starting ??= () async {
      final listener = await PairListener.start(
        local: await local(),
        announce: _announce,
      );
      _listener = listener;
      // Held as long as the listener runs (for the app's life): without it, Android on Wi-Fi drops the mDNS
      // queries of other devices, which then can't find this one outside its pairing screen.
      if (_announce) await PlatformBridge.multicast(true);
      listener.setRelay(web: relay.value);
      await refresh(); // now with its port
      unawaited(_events(listener));
      _session.remote.attach(); // the status it answers a remote with
      return listener;
    }();
  }

  Future<void> _events(PairListener l) async {
    while (true) {
      final e = await l.nextEvent();
      if (e == null) return;
      // One failing event (a secure-storage write refused, a profile that won't open) must not end the loop: later
      // syncs would be merged by the core but their secrets never stored.
      try {
        if (e.newCode != null) {
          if (code.value != null) code.value = e.newCode;
        } else if (e.failed != null) {
          fail(e.failed!);
        } else if (e.remoteCommand != null) {
          // Not awaited: Play on… waits for the stream's length (up to 20 s), and the next press must not wait for it.
          unawaited(
            _session.remote
                .handle(e.remoteCommand!)
                .catchError((Object err) => debugPrint('remote: $err')),
          );
        } else if (e.applied != null) {
          // A profile that came but can't open throws here (Session.afterDeviceSync), so it's reported as failed and
          // never as applied ("Synced with …").
          await _apply(e.applied!);
          _synced(e.applied!.peer.id);
          applied.value = e.applied;
        }
      } catch (err) {
        fail('$err');
      }
    }
  }

  /// What this device answers a remote with from now on (remote.dart's status JSON).
  void setRemoteStatus(String status) =>
      _listener?.setRemoteStatus(status: status);

  /// The remembered devices a remote can steer: the apps (a host has no player).
  Iterable<PeerInfo> get remotePeers => peers.value.where((p) => p.web.isEmpty);

  /// The remote devices that answered their last command or probe, with their status.
  final reachable = ValueNotifier<Map<String, RemoteStatus>>(const {});

  /// Per device: where mDNS found it ([discover]), and until when its LAN address is skipped after a command went
  /// over the relay (it was away, or its address changed): each press would wait for the LAN first otherwise.
  final _foundAt = <String, String>{};
  final _relayUntil = <String, DateTime>{};
  static const remoteRelayFor = Duration(minutes: 2);
  DateTime? _probedAt;
  bool _probing = false;
  static const remoteProbeGap = Duration(seconds: 30);

  /// Sends a remote [command] (remote.dart) to [peer]: on the LAN where it was found or reached last, else (or
  /// while its LAN address is skipped) through the relay. Returns its status; a failure takes it off [reachable].
  Future<RemoteStatus> remote(
    PeerInfo peer,
    Map<String, Object?> command,
  ) async {
    final id = peer.device.id;
    final skip = _relayUntil[id]?.isAfter(clock()) ?? false;
    final addr = skip ? '' : _foundAt[id] ?? peer.addr;
    try {
      if (addr.isEmpty && relay.value == null) {
        throw 'not found on this network';
      }
      final a = await pairRemote(
        addr: addr,
        me: me,
        port: _listener?.port(),
        peer: peer,
        relayWeb: relay.value,
        command: jsonEncode(command),
      );
      if (!a.lan && addr.isNotEmpty) {
        _relayUntil[id] = clock().add(remoteRelayFor);
      }
      final st = parseRemoteStatus(a.status, clock());
      reachable.value = {...reachable.value, id: st};
      return st;
    } catch (_) {
      reachable.value = {...reachable.value}..remove(id);
      rethrow;
    }
  }

  /// Asks every remote device for its status ([reachable]); the remote button shows while one answers. A search on
  /// the network first, so a device that moved is reached on the LAN again.
  Future<void> probeRemotes() async {
    final targets = remotePeers.toList();
    final last = _probedAt;
    // Every section brings its own remote button, which asks at once: switching sections quickly asks only once.
    // One round at a time: through the relay an absent device's answer waits up to 2 minutes.
    if (targets.isEmpty ||
        _probing ||
        (last != null && clock().difference(last) < remoteProbeGap)) {
      return;
    }
    _probedAt = clock();
    _probing = true;
    try {
      for (final f in await discover()) {
        _foundAt[f.device.id] = f.addr;
        _relayUntil.remove(f.device.id);
      }
    } catch (_) {
      // No search here (the network refused multicast): the stored addresses and the relay remain.
    }
    try {
      await Future.wait([
        for (final p in targets)
          remote(p, const {'c': 'status'}).then<void>((_) {}, onError: (_) {}),
      ]);
    } finally {
      _probing = false;
    }
  }

  /// The pairing screen opens: listen (and announce), with a fresh code; returns the QR's text.
  Future<String> startPairing() async {
    final l = await _listen();
    code.value = l.newCode();
    return qrText()!;
  }

  void stopPairing() {
    _listener?.clearCode();
    code.value = null;
  }

  /// The QR's text for the code shown (null while not pairing).
  String? qrText() {
    final l = _listener, c = code.value;
    final ip = pairLocalIp();
    if (l == null || c == null || ip == null) return null;
    return pairLinkText(
      addr: '$ip:${l.port()}',
      code: c,
      relayWeb: relay.value,
      meId: me.id,
    );
  }

  /// gerdTV devices on the network (not on iOS, which can't browse without an entitlement: scan their QR there).
  Future<List<FoundDevice>> discover() async {
    if (Platform.isIOS) return const [];
    await PlatformBridge.multicast(true);
    try {
      final found = await pairDiscover(meId: me.id, waitMs: 2500);
      // A host at home announces its front address: the relay, without typing.
      final web = found.map((f) => f.web).nonNulls.firstOrNull;
      if (web != null && web != _foundRelay) {
        _foundRelay = web;
        _updateRelay();
      }
      return found;
    } finally {
      await PlatformBridge.multicast(false);
    }
  }

  /// Says hello with the code another device shows (on the LAN at [addr], else through the relay its QR named);
  /// nothing is sent until [exchange].
  Future<PairConnection> connectCode(
    String addr,
    String code, {
    String? relayWeb,
    String? bell,
  }) async => pairConnectCode(
    addr: addr,
    code: code,
    me: me,
    port: _listener?.port(),
    relayWeb: relayWeb,
    bell: bell,
  );

  /// Sends and takes, merges and stores what came; remembers the device. Returns what changed here; throws when
  /// storing failed or the profile that came can't open (the device is remembered all the same).
  Future<AppliedInfo> exchange(PairConnection c, {required String addr}) async {
    // A remembered device can sync back to this one from now on: listen before telling it the port.
    await _listen();
    final a = await c.exchange(local: await local());
    await _apply(a, addr: a.peerAddr ?? (addr.isEmpty ? null : addr));
    applied.value = a; // as the listener's side reports it: the welcome screen says what came (or that nothing did)
    return a;
  }

  /// Syncs with a remembered device: found by mDNS where it announces itself, else where it was reached last, else
  /// at its doorbell on the relay (another network). One round per device at a time: a Sync now while auto-sync's
  /// pull talks to that device (or a second tap) waits for that round's result instead of starting another exchange
  /// beside it, whose apply would race the first one's (two folds, secrets moved twice, two opens).
  Future<AppliedInfo> syncNow(PeerInfo peer) {
    final id = peer.device.id;
    // A block, not `=> _syncing.remove(id)`: whenComplete waits for a returned future, which would be this one.
    return _syncing[id] ??= _syncNow(peer).whenComplete(() {
      _syncing.remove(id);
    });
  }

  /// The rounds running now, by device id ([syncNow]).
  final _syncing = <String, Future<AppliedInfo>>{};

  Future<AppliedInfo> _syncNow(PeerInfo peer) async {
    try {
      final found = await discover();
      final addr =
          found.where((f) => f.device.id == peer.device.id).firstOrNull?.addr ??
          peer.addr;
      if (addr.isEmpty && relay.value == null) {
        throw 'not found on this network';
      }
      final c = await pairConnectPeer(
        addr: addr,
        me: me,
        port: _listener?.port(),
        peer: peer,
        relayWeb: relay.value,
      );
      final a = await c.exchange(local: await local());
      // Through the relay the LAN address stays what it was.
      await _apply(a, addr: a.peerAddr ?? (addr.isEmpty ? null : addr));
      _synced(peer.device.id);
      return a;
    } catch (e) {
      _synced(peer.device.id, error: e);
      rethrow;
    }
  }

  Future<void> forget(PeerInfo peer) async {
    // Its remote button and Play on… go with it.
    reachable.value = {...reachable.value}..remove(peer.device.id);
    peers.value = [
      for (final p in peers.value)
        if (p.device.id != peer.device.id) p,
    ];
    await _savePeers();
    await refresh();
  }

  /// Stores what a sync brought: the peer, the app keys, the profile's login and services; then the session reloads.
  /// These writes aren't local changes for auto-sync.
  Future<void> _apply(AppliedInfo a, {String? addr}) async {
    _applying = true;
    try {
      await _store(a, addr: addr);
    } finally {
      _applying = false;
    }
  }

  Future<void> _store(AppliedInfo a, {String? addr}) async {
    final s = _session;
    // The profile's secrets first: the core already wrote the profile and merged its user data, so anything that
    // throws later (the peer list, the relay, a key write) must not leave a profile on disk without its login (a set_relay
    // panic once did exactly that, and no later sync could repair it). A secret that can't be written is the other
    // way round: the peer (with a new key only sent this once) is still remembered below, then the error is thrown,
    // else the pairing would need a new code.
    final p = a.profile;
    List<String>? login;
    (Object, StackTrace)? secretsFailed;
    if (p != null) {
      try {
        final id = p.profile.id;
        // This device's ids of the same account gave way to `id` (core pairing.rs): their logins and tokens move
        // over first, so the rules below see them. Several can fold at once (copies an older version left): each
        // only fills a login `id` lacks, except the open one's, which goes last and wins (`newest`): it is the one
        // that works here, while another copy may hold the password from before a change.
        final open = s.profile?.id;
        for (final folded in p.folded.where((f) => f != open)) {
          await s.moveSecrets(folded, id);
        }
        if (open != null && p.folded.contains(open)) {
          await s.moveSecrets(open, id, newest: true);
        }
        // `login` is set only when the profile came newer or new. A profile already here with nothing stored for it
        // (half-applied before, or profiles.json restored without secure storage) takes the login that came, the
        // host's rule (gerdtv-host HostFile::store); else it could never open (Session.afterDeviceSync says so).
        login = p.login ?? (await _noLogin(id, p) ? p.incomingLogin : null);
        if (login != null) await s.secrets.write(id, login);
        for (final e in p.services.entries) {
          // "" = unlinked there later; only an existing token is deleted (the Linux keyring rule, removeProfile).
          if (e.value.isNotEmpty) {
            await s.secrets.writeService(id, e.key, e.value);
          } else if (await s.secrets.readService(id, e.key) != null) {
            await s.secrets.writeService(id, e.key, null);
          }
        }
        for (final e in p.servicesUpdatedAt.entries) {
          setAppSetting(
            dir: s.appDir!,
            key: serviceUpdatedAt(id, e.key),
            value: '${e.value}',
          );
        }
      } catch (e, st) {
        login = null; // not stored: nothing to reopen with
        secretsFailed = (e, st);
      }
    }
    try {
      // Removed on the other device later (the core removed them here): their secrets go too.
      for (final id in a.removed) {
        await s.deleteSecrets(id);
      }
    } catch (e, st) {
      secretsFailed ??= (e, st);
    }
    final known = peers.value.where((p) => p.device.id == a.peer.id);
    final key = a.newKey ?? known.firstOrNull?.key;
    if (key != null) {
      peers.value = [
        for (final p in peers.value)
          if (p.device.id != a.peer.id) p,
        PeerInfo(
          device: a.peer,
          key: key,
          addr: addr ?? a.peerAddr ?? known.firstOrNull?.addr ?? '',
          web: a.peerWeb ?? known.firstOrNull?.web ?? '',
        ),
      ];
      await _savePeers();
    }
    final keys = a.appKeys;
    if (keys != null) {
      for (final name in appKeyNames) {
        final v = keys[name];
        // Only delete what exists: deleting a never-written key crashes the Linux keyring plugin (Session.removeProfile).
        if (v != null || await s.secrets.readService(_app, name) != null) {
          await s.secrets.writeService(_app, name, v);
        }
      }
      setAppSetting(
        dir: s.appDir!,
        key: settingKeysUpdatedAt,
        value: '${a.keysUpdatedAt}',
      );
    }
    if (secretsFailed != null) {
      Error.throwWithStackTrace(secretsFailed.$1, secretsFailed.$2);
    }
    // The app settings that travel came newer (the core stored them): the relay may be another one now.
    if (a.appSettings) _updateRelay();
    await s.afterDeviceSync(
      appSettings: a.appSettings,
      keysChanged: keys != null,
      profile: p?.profile,
      loginChanged: login != null,
      folded: p?.folded ?? const [],
      removed: a.removed,
    );
    await refresh();
  }

  /// Whether [p]'s incoming login should be stored: one came and none is stored here. A read that fails (a locked
  /// keyring) counts as stored, so a newer login that is there but unreadable right now isn't overwritten by an older
  /// one (Secrets.read would say null for both).
  Future<bool> _noLogin(String id, AppliedProfileInfo p) async {
    if (p.incomingLogin.isEmpty) return false;
    try {
      return !await _session.secrets.stored(id);
    } catch (e) {
      debugPrint(
        'sync: login of $id unreadable, the one that came is not stored: $e',
      );
      return false;
    }
  }
}
