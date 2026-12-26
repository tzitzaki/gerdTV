// New, because nothing owns device pairing's screen yet: showing a code shows its QR and the code, and pairing with a
// found device shows who answered before anything is sent ("pair as you scan"); Sync then sends. Also the web player's
// screen: a login link with its QR, and ending a web session. And a start without paired devices leaves secure
// storage alone; extended: the Mac's webcam scan opens a pairing link's confirmation, other codes are refused; extended:
// the first run's welcome screen listens at once (QR and code), folds the phone files (computer only) and fades the
// nearby list until it has the focus, and Skip opens
// the app without a provider; extended: a sync on the welcome screen stores the login that came for a profile left
// here without one and opens it (never over a stored one it can't read), or says the other device has no provider
// and keeps it listed;
// extended: a profile that came but can't open is a failed sync on the Devices screen, every time; extended: a
// secure-storage write that fails keeps the rest of the sync (the peer, the login); extended: auto-sync with the paired
// host (at once, then only for a settled change, and a pull every 2 minutes with nothing changed here; app settings
// that came are applied: the look, the relay, and the logo's icon only at the front; each result per device);
// extended: the relay (a host found nearby, named in the QR, a typed one wins); extended: the nearby search runs in
// rounds and keeps what answered (nearby_search.dart, shared with the Cast picker). Extended: the relay field's Save button
// (save_text_field.dart, shared by the typed keys and addresses). Extended: the host's card (its steps and command
// without a host, its row with one, how to pair again while it fails, the host address in it); a paired device leaves the nearby list, and its row only
// informs (Sync now and Forget in its ⋮). The protocol and the
// merge rules are the core's tests (pairing.rs).
import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/platform/platform_bridge.dart';
import 'package:gerdtv/screens/app_logo.dart';
import 'package:gerdtv/screens/devices_screen.dart';
import 'package:gerdtv/screens/web_player_screen.dart';
import 'package:gerdtv/screens/welcome_screen.dart';
import 'package:gerdtv/services/devices.dart';
import 'package:gerdtv/services/secrets.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/pairing.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

class _Secrets extends Secrets {
  /// Every read of a service secret, as "service.id".
  final reads = <String>[];

  @override
  Future<List<String>?> read(String profileId) async => null;

  @override
  Future<bool> stored(String profileId) async => false;

  @override
  Future<String?> readService(String profileId, String service) async {
    reads.add('$service.$profileId');
    return null;
  }

  @override
  Future<void> writeService(
    String profileId,
    String service,
    String? token,
  ) async {}
}

/// Secure storage in memory, behind the real Secrets (so its change hook runs).
class _MemoryStorage extends Fake implements FlutterSecureStorage {
  final items = <String, String>{};

  /// Keys starting with this can't be read or written (a locked keyring, a Keystore hiccup); null: all work.
  String? broken;

  @override
  dynamic noSuchMethod(Invocation i) {
    final key = i.namedArguments[#key] as String;
    final b = broken;
    if (b != null && key.startsWith(b)) throw 'secure storage refused $key';
    switch (i.memberName) {
      case #read:
        return Future<String?>.value(items[key]);
      case #write:
        items[key] = i.namedArguments[#value] as String;
        return Future<void>.value();
      case #delete:
        items.remove(key);
        return Future<void>.value();
    }
    return super.noSuchMethod(i);
  }
}

class _Listener extends Fake implements PairListener {
  /// How often the app handed it a new state.
  int updates = 0;

  @override
  int port() => 4100;

  @override
  String newCode() => '482 913';

  @override
  void clearCode() {}

  @override
  void update({required LocalInfo local}) => updates++;

  /// The relay the app told it to wait at.
  String? relay;

  @override
  void setRelay({String? web}) => relay = web;

  /// What it answers a remote with (remote.dart's status).
  String? remoteStatus;

  @override
  void setRemoteStatus({required String status}) => remoteStatus = status;

  /// Set by a test that plays syncs another device started ([send]); else the event loop ends at once.
  Completer<PairEvent?>? feed;

  @override
  Future<PairEvent?> nextEvent() => feed?.future ?? Future.value(null);

  /// Hands the app's event loop [e]; the loop asks again only after it handled it, by then from a fresh [feed].
  void send(PairEvent? e) {
    final f = feed!;
    feed = Completer();
    f.complete(e);
  }
}

const _tv = DeviceInfo(id: 'tv1', name: 'Living room TV', platform: 'android');

/// A provider profile another device hands over.
const _p1 = ProfileInfo(
  id: 'p1',
  name: 'Provider p1',
  source: SourceKind.xtream,
  server: 'http://p1.example.invalid',
  userAgent: '',
);

class _Connection extends Fake implements PairConnection {
  int sent = 0;

  /// The profile the other side hands over (null: it has none).
  AppliedProfileInfo? profile;

  /// Profiles the other side removed later (the core removed them here).
  List<String> removed = const [];

  /// The other side's app settings came newer (the core stored them in app.json).
  bool appSettings = false;

  @override
  DeviceInfo peer() => _tv;

  @override
  Future<AppliedInfo> exchange({required LocalInfo local}) async {
    sent++;
    return AppliedInfo(
      peer: _tv,
      peerAddr: '192.0.2.5:4100',
      newKey: 'k',
      keysUpdatedAt: 0,
      profile: profile,
      removed: removed,
      appSettings: appSettings,
    );
  }
}

/// A library whose user data is [data] (auto-sync fingerprints the export).
class _Library extends Fake implements Library {
  String get data => _data;
  String _data = '{}';
  set data(String v) {
    _data = v;
    _changes++;
  }

  /// The core's counter of written rows, and how often the whole export was asked for.
  int _changes = 0, exports = 0;

  @override
  Future<int> changes() async => _changes;

  @override
  Future<String> exportUserData() async {
    exports++;
    return data;
  }

  @override
  void setPreferredLanguages({required List<String> languages}) {}

  /// An open starts a sync in the background (Session.openProfile); its guide part asks this first.
  @override
  bool syncDue() => true;

  @override
  Future<void> fetchShows() async {}

  @override
  Future<bool> guideDue() async => false;
}

class _PairingCore extends FakeCore {
  final connection = _Connection();

  /// Remembered-device syncs started (auto-sync's rounds).
  int peerSyncs = 0;

  /// The next remembered-device syncs bring newer app settings; [peerFails]: they fail with it.
  bool peerAppSettings = false;
  String? peerFails;

  @override
  Future<PairConnection> crateApiPairingPairConnectPeer({
    required String addr,
    required DeviceInfo me,
    int? port,
    required PeerInfo peer,
    String? relayWeb,
  }) async {
    peerSyncs++;
    final fails = peerFails;
    if (fails != null) throw fails;
    return _Connection()..appSettings = peerAppSettings;
  }

  String? typedCode;
  final webSessions = [
    WebSessionInfo(id: 's1', created: 0, expires: 0, agent: 'Firefox'),
  ];

  @override
  Future<String> crateApiPairingHostLink({
    required String meId,
    required PeerInfo peer,
  }) async => '${peer.web}/l/123456';

  @override
  Future<List<WebSessionInfo>> crateApiPairingHostSessions({
    required String meId,
    required PeerInfo peer,
  }) async => List.of(webSessions);

  @override
  Future<void> crateApiPairingHostEndSession({
    required String meId,
    required PeerInfo peer,
    required String id,
  }) async => webSessions.removeWhere((s) => s.id == id);

  @override
  String? crateApiPairingPairLocalIp() => '192.0.2.9';

  @override
  PairLink? crateApiPairingPairParseLink({required String link}) =>
      link.startsWith('gerdtv://pair?')
      ? const PairLink(addr: '192.0.2.5:4100', code: '482 913')
      : null;

  @override
  String crateApiPairingPairLinkText({
    required String addr,
    required String code,
    String? relayWeb,
    required String meId,
  }) =>
      'gerdtv://pair?a=$addr&c=$code${relayWeb == null ? '' : '&r=$relayWeb&m=$meId'}';

  final listener = _Listener();

  @override
  Future<PairListener> crateApiPairingPairListenerStart({
    required LocalInfo local,
    required bool announce,
  }) async => listener;

  /// A host on the network announcing its front address (null: none found).
  String? hostWeb;

  /// Search rounds so far, and the first the TV answers in (a missed mDNS round over Wi-Fi).
  int rounds = 0;
  int tvFrom = 1;

  @override
  Future<List<FoundDevice>> crateApiPairingPairDiscover({
    required String meId,
    required int waitMs,
  }) async => [
    if (++rounds >= tvFrom)
      const FoundDevice(device: _tv, addr: '192.0.2.5:4100'),
    if (hostWeb != null)
      FoundDevice(
        device: const DeviceInfo(
          id: 'h1',
          name: 'gerdTV host',
          platform: 'host',
        ),
        addr: '192.0.2.6:8791',
        web: hostWeb,
      ),
  ];

  @override
  Future<PairConnection> crateApiPairingPairConnectCode({
    required String addr,
    required String code,
    required DeviceInfo me,
    int? port,
    String? relayWeb,
    String? bell,
  }) async {
    typedCode = code;
    return connection;
  }
}

void main() {
  late _PairingCore core;
  setUpAll(() => core = useFakeCore(_PairingCore()) as _PairingCore);

  Future<Session> show(WidgetTester tester) async {
    // A tall window: the host's card on top pushes the rest below a phone's fold, and a ListView builds only what
    // shows (the screen checks per form factor are the integration tests').
    tester.view
      ..physicalSize = const Size(800, 2400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final session = Session(secrets: _Secrets(), appDir: '/nonexistent');
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: session.navigatorKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        // Every part at once (in Settings each is a card, one open at a time).
        home: Scaffold(
          body: ListView(
            children: [
              for (final part in DevicesPart.values)
                DevicesPanel(session: session, part: part),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return session;
  }

  test('a start without paired devices never reads secure storage', () async {
    // A first read before any write can wait on a keyring prompt on Linux; it froze the app's start under Xvfb.
    final secrets = _Secrets();
    final session = Session(secrets: secrets, appDir: '/nonexistent');
    core.appSettings.remove('paired_devices');
    await session.devices.init();
    expect(secrets.reads, isEmpty);
    core.appSettings['paired_devices'] = '1';
    await session.devices.init();
    expect(secrets.reads, ['peers.app'], reason: 'with one paired: the list');
    core.appSettings.remove('paired_devices');
  });

  test('a key or token changed here reaches the running listener', () async {
    // Else a sync started by the other device answers with the old keys and overwrites the new one.
    final secrets = Secrets(_MemoryStorage());
    final session = Session(secrets: secrets, appDir: '/nonexistent');
    await session.devices.init();
    await session.devices.startPairing();
    final before = core.listener.updates;
    session.devices.keysChanged();
    await Future<void>.delayed(Duration.zero);
    expect(core.listener.updates, greaterThan(before));
    final after = core.listener.updates;
    await secrets.writeService('p1', 'premiumize', 'pm');
    await Future<void>.delayed(Duration.zero);
    expect(core.listener.updates, greaterThan(after));
    // With its time (newer wins per service in a sync), which the open profile's bundle carries.
    final at = int.parse(core.appSettings['service_at.p1.premiumize']!);
    expect(at, greaterThan(0));
    session.profile = _p1;
    final local = await session.devices.local();
    expect(local.profile!.servicesUpdatedAt, {'premiumize': at});
    session.devices.stopPairing();
  });

  testWidgets('the Mac scans a QR with its webcam; only a pairing link opens', (
    tester,
  ) async {
    PlatformBridge.canScanQr = true;
    addTearDown(() => PlatformBridge.canScanQr = false);
    var scanned = 'gerdtv://pair?a=192.0.2.5:4100&c=482913';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformBridge.channel,
      (call) async => call.method == 'scanQr' ? scanned : null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        PlatformBridge.channel,
        null,
      ),
    );
    final session = await show(tester);
    await tester.tap(find.byKey(const Key('devices.scan')));
    await tester.pumpAndSettle();
    expect(
      session.devices.link.value,
      const PairLink(addr: '192.0.2.5:4100', code: '482 913'),
    );
    session.devices.link.value = null;
    scanned = 'https://example.invalid/menu';
    await tester.tap(find.byKey(const Key('devices.scan')));
    await tester.pumpAndSettle();
    expect(session.devices.link.value, isNull);
    expect(
      find.text("That QR code isn't a gerdTV pairing code."),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('show a code: its QR and the code', (tester) async {
    await show(tester);
    expect(find.byKey(const Key('devices.qr')), findsNothing);
    await tester.tap(find.byKey(const Key('devices.showCode')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('devices.qr')), findsOneWidget);
    expect(find.text('482 913'), findsOneWidget);
  });

  testWidgets('welcome: the code at once, phone files, Skip opens the app', (
    tester,
  ) async {
    final session = Session(secrets: _Secrets(), appDir: '/nonexistent')
      ..state = SessionState.needsSetup;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: session.navigatorKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: WelcomeScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('482 913'), findsOneWidget, reason: 'no tap needed');
    // The code card keeps its width whatever this device is called (a long host name overflowed CI's 800 px window).
    expect(
      tester.getSize(find.byKey(const Key('welcome.code'))).width,
      lessThanOrEqualTo(260),
    );
    expect(find.byKey(const Key('devices.found.tv1')), findsOneWidget);
    // Calm: the nearby list faded, the phone files folded. The test runs as a computer: both files, as QRs.
    double nearby() => tester
        .widget<AnimatedOpacity>(find.byKey(const Key('welcome.nearby')))
        .opacity;
    expect(nearby(), lessThan(1));
    expect(find.byKey(const Key('welcome.get.android')), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('welcome.apps')));
    await tester.tap(find.byKey(const Key('welcome.apps')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('welcome.get.android')), findsOneWidget);
    expect(find.byKey(const Key('welcome.get.ios')), findsOneWidget);
    // Down from Skip (the first focus) passes the button and reaches the nearby list, which comes forward.
    for (final shown in [false, true]) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(nearby() == 1, shown);
    }
    await tester.ensureVisible(find.byKey(const Key('welcome.skip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('welcome.skip')));
    await tester.pumpAndSettle();
    // Skip saved a profile without a provider (opening it is the session's part, app_test's journey).
    expect(session.profiles.single.source, SourceKind.none);
    await tester.pumpWidget(const SizedBox()); // stops pairing
  });

  testWidgets('welcome: a sync without a provider says so', (tester) async {
    final session = Session(
      secrets: Secrets(_MemoryStorage()),
      appDir: '/nonexistent',
    )..state = SessionState.needsSetup;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: session.navigatorKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: WelcomeScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();
    final d = session.devices;
    // The other side has no provider: the welcome screen stays and says so (before, nothing showed at all).
    await d.exchange(_Connection(), addr: '');
    await tester.pumpAndSettle();
    expect(
      find.text('Synced with Living room TV, but it has no provider yet.'),
      findsOneWidget,
    );
    // Now paired, the TV still stays in the welcome list (it has no Paired devices section): once the TV has a
    // provider, this device picks it again (before, the paired TV dropped out and couldn't be reached from here).
    expect(find.byKey(const Key('devices.found.tv1')), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); // stops pairing
  });

  // A plain test: opening a profile starts the session's timers, which a widget test refuses to leave pending.
  test('a sync stores the login that came for a profile here without one, and opens it', () async {
    final storage = _MemoryStorage();
    final session = Session(secrets: Secrets(storage), appDir: '/nonexistent')
      ..state = SessionState.needsSetup;
    // A profile already on disk here without its login (a sync left half-applied, a restored backup): equal times,
    // so the core's `login` is None, but `incoming_login` is stored because nothing is stored for it, and it opens.
    core
      ..profiles = [_p1]
      ..openLibrary = _Library.new;
    addTearDown(() {
      core
        ..profiles = []
        ..openLibrary = null;
    });
    final c = _Connection()
      ..profile = const AppliedProfileInfo(
        profile: _p1,
        incomingLogin: ['u', 'p'],
        services: {},
        servicesUpdatedAt: {},
        added: false,
        folded: [],
      );
    await session.devices.exchange(c, addr: '');
    expect(await session.secrets.read('p1'), ['u', 'p']);
    expect(session.state, SessionState.ready);
    expect(session.profile?.id, 'p1');
    // A newer login is stored here but can't be read right now: "unreadable" isn't "none stored", so the older one
    // that came must not overwrite it (Secrets.read says null for both; Devices._store asks Secrets.stored).
    storage.items['gerdtv.profile.p1'] = '["u","new"]';
    storage.broken = 'gerdtv.profile.';
    await session.devices.exchange(c, addr: '');
    storage.broken = null;
    expect(await session.secrets.read('p1'), ['u', 'new']);
  });

  // A plain test, as above.
  test('a sync that folded this device\'s id of the account moves its secrets; one removed there goes here', () async {
    final storage = _MemoryStorage()
      ..items.addAll({
        'gerdtv.profile.p2': '["u","p"]',
        'gerdtv.trakt.p2': 't',
        // An older copy of the account with the password before a change: it folds too, and comes first.
        'gerdtv.profile.p3': '["u","old"]',
      });
    final session = Session(secrets: Secrets(storage), appDir: '/nonexistent')
      ..state = SessionState.ready
      ..profile = ProfileInfo(
        id: 'p2',
        name: 'Provider p1',
        source: SourceKind.xtream,
        server: 'http://p1.example.invalid',
        userAgent: '',
      );
    core
      ..profiles = [_p1]
      ..openLibrary = _Library.new;
    addTearDown(() {
      core
        ..profiles = []
        ..openLibrary = null;
    });
    // p2 is this device's id of p1's account: the core folded it into p1 (the smaller id), equal times, no login.
    // p3 folds as well; the open p2's login is the one that works here and wins over p3's, whatever the order.
    final c = _Connection()
      ..profile = const AppliedProfileInfo(
        profile: _p1,
        incomingLogin: ['u', 'p'],
        // Newer there: simkl linked, trakt unlinked (after the move from p2 it goes again).
        services: {'simkl': 's', 'trakt': ''},
        servicesUpdatedAt: {'simkl': 7, 'trakt': 8},
        added: false,
        folded: ['p3', 'p2'],
      );
    await session.devices.exchange(c, addr: '');
    expect(storage.items['gerdtv.profile.p1'], '["u","p"]');
    expect(storage.items['gerdtv.simkl.p1'], 's');
    expect(storage.items['gerdtv.trakt.p1'], isNull);
    expect(core.appSettings['service_at.p1.simkl'], '7');
    expect(core.appSettings['service_at.p1.trakt'], '8');
    expect(storage.items.keys.where((k) => k.endsWith('.p2')), isEmpty);
    expect(session.profile?.id, 'p1');
    // Removed on the other device later: its secrets go here too, and the app falls back to setup.
    core.profiles = [];
    session.library = null; // nothing plays (stopPlayback would start mpv)
    c
      ..profile = null
      ..removed = ['p1'];
    await session.devices.exchange(c, addr: '');
    expect(storage.items.keys.where((k) => k.endsWith('.p1')), isEmpty);
    expect(session.state, SessionState.needsSetup);
  });

  test(
    'a secure-storage write that fails keeps the rest of the sync',
    () async {
      final storage = _MemoryStorage();
      final session = Session(secrets: Secrets(storage), appDir: '/nonexistent')
        ..state = SessionState.needsSetup;
      core.profiles = [_p1];
      addTearDown(() => core.profiles = []);
      final c = _Connection()
        ..profile = const AppliedProfileInfo(
          profile: _p1,
          login: ['u', 'p'],
          incomingLogin: ['u', 'p'],
          services: {},
          servicesUpdatedAt: {},
          added: true,
          folded: [],
        );
      // The login can't be stored: the sync fails with that reason, but the device is remembered (its new key is
      // only sent once; without it the pairing would need a new code).
      storage.broken = 'gerdtv.profile.';
      await expectLater(
        session.devices.exchange(c, addr: ''),
        throwsA(contains('refused gerdtv.profile.p1')),
      );
      expect(session.devices.peers.value.map((p) => p.device.id), ['tv1']);
      expect(storage.items.keys, contains('gerdtv.peers.app'));
      // The other way round: the peer list can't be stored, the login that came is kept anyway (else the profile
      // would be on disk without it and could never open).
      storage
        ..items.clear()
        ..broken = 'gerdtv.peers.';
      await expectLater(
        session.devices.exchange(c, addr: ''),
        throwsA(anything),
      );
      storage.broken = null;
      expect(await session.secrets.read('p1'), ['u', 'p']);
    },
  );

  testWidgets(
    'devices screen: a profile that came but cannot open says why, every time',
    (tester) async {
      final session = await show(tester);
      core.profiles = [_p1];
      final l = core.listener..feed = Completer();
      addTearDown(() {
        core.profiles = [];
        l.feed = null;
      });
      await session.devices.startPairing();
      // No login came and none is stored here: it can't open. Before, "Synced with" replaced the reason at once.
      const failing = PairEvent(
        applied: AppliedInfo(
          peer: _tv,
          keysUpdatedAt: 0,
          removed: [],
          appSettings: false,
          profile: AppliedProfileInfo(
            profile: _p1,
            incomingLogin: [],
            services: {},
            servicesUpdatedAt: {},
            added: false,
            folded: [],
          ),
        ),
      );
      final reason = find.textContaining(
        "Couldn't sync: no login here for Provider p1",
      );
      l.send(failing);
      await tester.pumpAndSettle();
      expect(reason, findsOneWidget);
      l.send(
        const PairEvent(
          applied: AppliedInfo(
            peer: _tv,
            keysUpdatedAt: 0,
            removed: [],
            appSettings: false,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Synced with Living room TV'), findsOneWidget);
      // The same failure again shows again (the same text in a ValueNotifier wouldn't notify).
      l.send(failing);
      await tester.pumpAndSettle();
      expect(reason, findsOneWidget);
      l.send(null); // ends the event loop
      session.devices.stopPairing();
    },
  );

  testWidgets('relay: a host found nearby, named in the QR; a typed one wins', (
    tester,
  ) async {
    core.hostWeb = 'https://tv.example.invalid';
    addTearDown(() => core.hostWeb = null);
    final session = await show(tester);
    await tester.tap(find.byKey(const Key('devices.showCode')));
    await tester.pumpAndSettle();
    expect(session.devices.qrText(), contains('&r=https://tv.example.invalid'));
    expect(core.listener.relay, 'https://tv.example.invalid');
    final field = find.byKey(const Key('devices.relay'));
    await tester.ensureVisible(field);
    await tester.enterText(field, 'not an address');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(
      core.listener.relay,
      'https://tv.example.invalid',
      reason: 'refused',
    );
    // The Save button (save_text_field.dart, shared by every typed key and address): off while nothing changed,
    // saves, then says Saved until the text changes again.
    final save = find.byKey(const Key('devices.relay.save'));
    bool canSave() => tester.widget<ButtonStyleButton>(save).enabled;
    await tester.enterText(field, '');
    await tester.pump();
    expect(canSave(), isFalse, reason: 'unchanged');
    await tester.enterText(field, 'https://other.example.invalid');
    await tester.pump();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(core.listener.relay, 'https://other.example.invalid');
    expect(find.text('Saved'), findsOneWidget);
    expect(canSave(), isFalse);
    // Empty: back to the one found.
    await tester.enterText(field, '');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(core.listener.relay, 'https://tv.example.invalid');
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'auto-sync with the host: at once, then only for a settled change',
    () async {
      final session = Session(secrets: _Secrets(), appDir: '/nonexistent');
      final lib = _Library();
      session.library = lib;
      final d = session.devices;
      d.peers.value = [
        const PeerInfo(
          device: DeviceInfo(id: 'h1', name: 'gerdTV host', platform: 'host'),
          key: 'k',
          addr: '192.0.2.6:8791',
          web: 'https://tv.example.invalid',
        ),
      ];
      final before = core.peerSyncs;
      int syncs() => core.peerSyncs - before;
      // The start's round, and a Sync now from the host's row meanwhile: it joins that round instead of a second
      // exchange beside it (two applies racing on the same profile, secrets moved twice).
      await Future.wait([d.autoSync(), d.syncNow(d.peers.value.single)]);
      expect(syncs(), 1);
      await d.checkAutoSync();
      expect(syncs(), 1, reason: 'nothing changed, and what came is no change');
      expect(lib.exports, 1, reason: 'an idle check exports nothing');
      lib.data = '{"favourites":[1]}';
      await d.checkAutoSync();
      expect(syncs(), 1, reason: 'still changing: wait one check');
      await d.checkAutoSync();
      expect(syncs(), 2, reason: 'settled: sent');
      d.keysChanged();
      await d.checkAutoSync();
      expect(syncs(), 3, reason: 'a changed key goes at once');
      // Nothing changed here, but another device's changes wait at the host: a pull every 2 minutes at the front
      // (before, an idle device never got them). The clock moves instead of a wait.
      final t0 = DateTime.now();
      d.clock = () => t0.add(Devices.autoPullEvery);
      await d.checkAutoSync();
      expect(syncs(), 4, reason: 'pulled');
      expect(d.lastSync.value['h1'], t0.add(Devices.autoPullEvery));
      await d.checkAutoSync();
      expect(syncs(), 4, reason: 'just pulled');
      // A changed look came with the sync (the core stored it in app.json): shown at once, and the relay that came
      // is the one picked now (the listener waits there). The launcher icon switches only at the front (iOS asks in an alert
      // and refuses in the background; before, a background pull switched it at once): here at the next resume.
      final icons = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(PlatformBridge.channel, (call) async {
            if (call.method == 'setLogo') {
              icons.add((call.arguments as Map)['name'] as String);
            }
            return null;
          });
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      core
        ..appSettings[Session.settingThemeMode] = 'light'
        ..appSettings[Devices.settingRelay] = 'https://away.example.invalid'
        ..appSettings[Session.settingAppLogo] = AppLogo.signal.name
        ..peerAppSettings = true;
      addTearDown(() {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(PlatformBridge.channel, null);
        core
          ..appSettings.clear()
          ..peerAppSettings = false
          ..peerFails = null;
      });
      d.clock = () => t0.add(Devices.autoPullEvery * 2);
      await d.checkAutoSync();
      expect(syncs(), 5);
      expect(session.theme.value.mode, ThemeMode.light);
      expect(d.relay.value, 'https://away.example.invalid');
      expect(session.logo, AppLogo.signal);
      expect(icons, isEmpty, reason: 'not at the front');
      // A failed round says why per device (before: the log only), and keeps the last good time.
      core.peerFails = 'the other device took too long';
      d.clock = () => t0.add(Devices.autoPullEvery * 3);
      await d.checkAutoSync();
      expect(d.lastError.value['h1'], 'the other device took too long');
      expect(d.lastSync.value['h1'], t0.add(Devices.autoPullEvery * 2));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(icons, [AppLogo.signal.name], reason: 'switched at the front');
    },
  );

  testWidgets('pair with a found device: who answered first, Sync sends', (
    tester,
  ) async {
    // The TV misses the first round and answers in the next: the search goes on while the list is open.
    core
      ..rounds = 0
      ..tvFrom = 2;
    addTearDown(() => core.tvFrom = 1);
    final session = await show(tester);
    await tester.tap(find.byKey(const Key('devices.found.tv1')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('devices.codeField')),
      '482 913',
    );
    await tester.tap(find.byKey(const Key('devices.connect')));
    await tester.pumpAndSettle();
    expect(core.typedCode, '482 913', reason: 'the core normalizes');
    expect(find.text('Sync with Living room TV (android)?'), findsOneWidget);
    expect(core.connection.sent, 0, reason: 'nothing sent before Sync');
    await tester.tap(find.byKey(const Key('devices.sync')));
    await tester.pumpAndSettle();
    expect(core.connection.sent, 1);
    // Remembered, with where it listens.
    expect(session.devices.peers.value.single.addr, '192.0.2.5:4100');
    expect(find.byKey(const Key('devices.peer.tv1')), findsOneWidget);
    // Paired: no longer offered for pairing (before, it stayed in the nearby list beside its own row).
    expect(find.byKey(const Key('devices.found.tv1')), findsNothing);
    expect(find.text('No devices paired yet.'), findsNothing);
    // The row only informs; Sync now and Forget sit in its ⋮ (before, a tap on the row synced).
    final before = core.peerSyncs;
    await tester.tap(find.byKey(const Key('devices.peer.tv1')));
    await tester.pumpAndSettle();
    expect(core.peerSyncs, before, reason: 'a tap on the row does nothing');
    await tester.tap(find.byKey(const Key('devices.peerMenu.tv1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('devices.syncNow.tv1')));
    await tester.pumpAndSettle();
    expect(core.peerSyncs, before + 1);
    expect(find.text('Synced with Living room TV'), findsOneWidget);
    await tester.tap(find.byKey(const Key('devices.peerMenu.tv1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('devices.forget.tv1')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Forget')); // confirmed
    await tester.pumpAndSettle();
    expect(session.devices.peers.value, isEmpty);
    // Forgotten: offered again (the search keeps what answered).
    expect(find.byKey(const Key('devices.found.tv1')), findsOneWidget);
  });

  testWidgets('host card: the steps without a host, its status with one', (
    tester,
  ) async {
    final session = await show(tester);
    // No host: what it gives and the steps in order, with the server's command to copy (placeholders only).
    expect(find.byKey(const Key('devices.host')), findsOneWidget);
    final command = find.byKey(const Key('devices.host.command'));
    expect(
      tester.widget<SelectableText>(command).data,
      'gerdtv-host pair --dir /var/lib/gerdtv --front https://<front name>',
    );
    expect(find.byKey(const Key('devices.host.steps')), findsOneWidget);
    // The host address lives in the card (before, under the nearby list).
    expect(
      find.descendant(
        of: find.byKey(const Key('devices.host')),
        matching: find.byKey(const Key('devices.relay')),
      ),
      findsOneWidget,
    );
    // Paired with a host: its status (last sync, else why it failed) in the card instead of the steps, and not
    // again under Paired devices (before, the host showed twice).
    final d = session.devices;
    d.peers.value = [
      const PeerInfo(
        device: DeviceInfo(id: 'h1', name: 'gerdTV host', platform: 'host'),
        key: 'k',
        addr: '192.0.2.6:8791',
        web: 'https://tv.example.invalid',
      ),
    ];
    d.lastSync.value = {'h1': DateTime(2026, 1, 2, 14, 5)};
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('devices.host.steps')), findsNothing);
    final row = find.descendant(
      of: find.byKey(const Key('devices.host')),
      matching: find.byKey(const Key('devices.peer.h1')),
    );
    expect(row, findsOneWidget);
    expect(
      find.descendant(
        of: row,
        matching: find.textContaining('Last sync 14:05'),
      ),
      findsOneWidget,
    );
    expect(find.text('No devices paired yet.'), findsOneWidget);
    d.lastError.value = {'h1': 'the host took too long'};
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: row,
        matching: find.textContaining("Couldn't sync: the host took too long"),
      ),
      findsOneWidget,
    );
    // While its sync fails, the card says how to pair again (a host set up again forgot this device; its steps and
    // its nearby entry come back only after Forget). Before, only the error showed, with no way on.
    expect(find.byKey(const Key('devices.host.repair')), findsOneWidget);
    d
      ..peers.value = const []
      ..lastSync.value = const {}
      ..lastError.value = const {};
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('web player: a login link with its QR; End ends a session', (
    tester,
  ) async {
    final session = Session(secrets: _Secrets(), appDir: '/nonexistent');
    const host = PeerInfo(
      device: DeviceInfo(id: 'h1', name: 'gerdTV host', platform: 'host'),
      key: 'k',
      addr: '',
      web: 'https://tv.example.invalid',
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: SingleChildScrollView(
            child: WebPlayerPanel(session: session, host: host),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('web.session.s1')), findsOneWidget);
    await tester.tap(find.byKey(const Key('web.makeLink')));
    await tester.pumpAndSettle();
    expect(find.text('https://tv.example.invalid/l/123456'), findsOneWidget);
    expect(find.byKey(const Key('devices.qr')), findsOneWidget);
    // The code is the big text (typed on the front door's page), in two groups of three; Copy takes the whole link.
    expect(
      tester.widget<SelectableText>(find.byKey(const Key('web.code'))).data,
      '123 456',
    );
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    await tester.tap(find.byKey(const Key('code.copy')));
    expect(copied, 'https://tv.example.invalid/l/123456');
    // Below the code card (the page's list is the first scrollable; selectable texts have their own).
    await tester.scrollUntilVisible(
      find.text('End'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('End'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('web.session.s1')), findsNothing);
  });
}
