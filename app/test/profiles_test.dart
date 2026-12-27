// New, because nothing owns which profile opens at start: one opens by itself, several show the picker with the last
// one used first, "Always open this one" skips the picker, and a profile that can't open falls back to the picker.
// Also the provider edit (a new login replaces the old one only once it works), Skip (a profile without provider:
// only Settings shows) and what a device sync does to the open profile (the placeholder gives way, a changed profile
// reopens, a fresh device opens the one that came, and a profile that came without its login says so instead of
// leaving the welcome screen up without a word), one account under two ids (folded at start or by a sync) and
// removals (one of two removed here or on another device: the other opens).
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/screens/shell.dart';
import 'package:gerdtv/platform/platform_bridge.dart';
import 'package:gerdtv/services/devices.dart';
import 'package:gerdtv/services/secrets.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';

import 'support/fake_core.dart';

/// No stored secrets: opening any Xtream Codes profile fails, which is what the fallbacks need.
class _Library extends Fake implements Library {
  /// An open starts a sync in the background (Session.openProfile); its guide part asks this first.
  @override
  bool syncDue() => due;
  bool due = true;

  /// Catalogue syncs asked for.
  int syncs = 0;

  @override
  Future<SyncSummary> sync_() async {
    syncs++;
    return _Summary();
  }

  @override
  Future<void> fetchShows() async {}

  @override
  Future<bool> guideDue() async => false;

  var recordingsAsked = 0;
  @override
  List<RecordingInfo> recordings() {
    recordingsAsked++;
    return const [];
  }

  /// The languages the open handed to the core's ranking (core lang.rs).
  List<String>? languages;

  @override
  void setPreferredLanguages({required List<String> languages}) =>
      this.languages = languages;
}

class _Summary extends Fake implements SyncSummary {}

/// A login refused at the first sync (the add form's typo'd password).
class _FailingSync extends _Library {
  @override
  Future<SyncSummary> sync_() async => throw 'the server rejected the login';
}

/// Secrets in memory: nothing stored at first (so the fallbacks fail to open), a login once [write] stored it (what
/// Devices._store does before a sync opens the profile that came).
class NoSecrets extends Secrets {
  /// Every login read, by profile id (openProfile reads it first).
  final reads = <String>[];

  /// Linked services' tokens, as "service.id".
  final services = <String, String>{};

  @override
  Future<List<String>?> read(String profileId) async {
    reads.add(profileId);
    return written[profileId];
  }

  @override
  Future<String?> readService(String profileId, String service) async {
    final stored = services['$service.$profileId'];
    await slow?.future;
    return stored;
  }

  /// Holds back every linked service's token until completed (a slow keychain).
  Completer<void>? slow;

  @override
  Future<void> writeService(
    String profileId,
    String service,
    String? token,
  ) async => token == null
      ? services.remove('$service.$profileId')
      : services['$service.$profileId'] = token;

  /// What was written, by profile id (nothing reaches real secure storage).
  final written = <String, List<String>>{};

  @override
  Future<void> write(String profileId, List<String> secrets) async =>
      written[profileId] = secrets;

  /// The open profile at each delete (the real Secrets fires onChange there, which starts an auto-sync).
  final openAtDelete = <String?>[];
  Session? session;

  @override
  Future<void> delete(String profileId) async {
    openAtDelete.add(session?.profile?.id);
    written.remove(profileId);
  }
}

ProfileInfo profile(String id) => ProfileInfo(
  id: id,
  name: 'Provider $id',
  source: SourceKind.xtream,
  server: 'http://$id.example.invalid',
  userAgent: '',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // start() sends the logo to the platform channel
  late FakeCore core;
  setUpAll(() => core = useFakeCore());
  setUp(() {
    core.appSettings.clear();
    core.deleted.clear();
    core.discarded.clear();
  });

  Future<Session> start(List<ProfileInfo> profiles) async {
    core.profiles = profiles;
    final s = Session(secrets: NoSecrets(), appDir: '/nonexistent');
    await s.start();
    return s;
  }

  test('several profiles: the picker, the last one used first', () async {
    core.appSettings[Session.settingLastProfile] = 'b';
    final s = await start([profile('a'), profile('b'), profile('c')]);
    expect(s.state, SessionState.choosing);
    expect(s.profiles.map((p) => p.id), ['b', 'a', 'c']);
  });

  test('opening syncs only an old catalogue, a new login always', () async {
    final s = await start([profile('a')]);
    (s.secrets as NoSecrets).written['a'] = ['u', 'p'];
    for (final (due, resync, want) in [
      (true, false, 1),
      (false, false, 0),
      (false, true, 1),
    ]) {
      final lib = _Library()..due = due;
      core.openLibrary = () => lib;
      s.library = null; // nothing plays, so no mpv is started to stop it
      expect(await s.openProfile(profile('a'), resync: resync), isTrue);
      await pumpEventQueue();
      expect(lib.syncs, want, reason: 'due $due, resync $resync');
    }
    core.openLibrary = null;
  });

  test('"always" pointing at one that cannot open: the picker again', () async {
    core.appSettings[Session.settingAlwaysProfile] = 'a';
    final s = await start([profile('a'), profile('b')]);
    expect(s.state, SessionState.choosing);
  });

  test('edit: a refused login saves nothing, the old one stays', () async {
    final s = await start([profile('a')]);
    core.loginError = 'the server rejected the login';
    final error = await s.updateProfile(profile('a'), ['new', 'wrong']);
    expect(error, 'the server rejected the login');
    expect(core.saved, isEmpty);
    expect((s.secrets as NoSecrets).written, isEmpty);
    core.loginError = null;
  });

  test(
    'add: a failed first sync discards the profile, without a removal mark',
    () async {
      final s = await start([]);
      core.openLibrary = _FailingSync.new;
      final error = await s.addProfile(profile('n'), ['bob', 'typo']);
      core.openLibrary = null;
      expect(error, contains('the server rejected the login'));
      // deleteProfile would leave a mark for the account (the same as with the right password), and that mark
      // would remove the account's copies, user data and all, on every other device.
      expect(core.discarded, ['n']);
      expect(core.deleted, isEmpty);
      expect((s.secrets as NoSecrets).written, isEmpty);
    },
  );

  test(
    'add: the new profile gets its own services and its recordings run',
    () async {
      core.openLibrary = _Library.new;
      addTearDown(() => core.openLibrary = null);
      final s = await start([]);
      // What the profile open before had linked.
      s.premiumizeToken = 'of the other profile';
      s.zapList = const [
        ItemInfo(
          key: 'live:1',
          kind: ItemKind.live,
          name: 'of the other profile',
          category: 'g',
          logo: '',
          archiveDays: 0,
          group: '',
        ),
      ];
      expect(await s.addProfile(profile('n'), ['bob', 'right']), isNull);
      expect(s.profile!.id, 'n');
      expect(s.premiumizeToken, isNull);
      expect(s.zapList, isEmpty);
      // The recordings' timer looks at once; without it a planned one never started until the next app start.
      expect((s.library! as _Library).recordingsAsked, isPositive);
    },
  );

  test(
    'a slow keychain holds up neither the start nor what needs a key',
    () async {
      final s = await start([]);
      final secrets = s.secrets as NoSecrets;
      core.openLibrary = _Library.new;
      addTearDown(() => core.openLibrary = null);
      secrets.written['a'] = secrets.written['b'] = ['u', 'p'];
      secrets.services.addAll({
        'tmdb.app': 'old',
        'premiumize.a': 'of a',
        'premiumize.b': 'of b',
        'trakt.a': 'of a',
        'trakt.b': 'of b',
      });
      final keychain = secrets.slow = Completer<void>();
      expect(await s.openProfile(profile('a')), isTrue);
      expect(s.state, SessionState.ready, reason: 'open before the keys came');
      expect(s.tmdbKey, isNull);
      // Asked and changed meanwhile: a page waits for the stored key, and a new one isn't lost to the old one.
      final asked = s.tmdbKeyRead();
      final changed = s.setTmdbKey('new');
      final trakt = s.tracking.services.first;
      final linked = s.tracking.link(trakt, 'late'); // for a, which closes
      // Another profile opens before the first one's keys came: those are dropped.
      s.library = null; // nothing plays, so no mpv is started to stop it
      expect(await s.openProfile(profile('b')), isTrue);
      var told = 0;
      s.addListener(() => told++);
      keychain.complete();
      expect(await asked, 'old');
      await changed;
      await s.keysRead;
      expect(s.tmdbKey, 'new');
      expect(s.premiumizeToken, 'of b');
      await linked;
      expect(s.tracking.tokens[trakt.id], 'of b');
      expect(secrets.services['trakt.b'], 'of b');
      expect(
        told,
        isPositive,
        reason: 'the menu and Home show what they unlock',
      );
    },
  );

  test('skip: a profile without provider opens, only Settings shows', () async {
    final s = await start([]);
    expect(s.state, SessionState.needsSetup);
    late _Library lib;
    core.openLibrary = () => lib = _Library();
    await s.skipSetup('No provider yet');
    core.openLibrary = null;
    expect(s.state, SessionState.ready);
    expect(lib.languages, contains('en'), reason: 'English always counts');
    expect(s.hasProvider, isFalse);
    expect(core.saved.last.source, SourceKind.none);
    expect(shellPages(provider: s.hasProvider, premiumize: false), [
      ShellPage.settings,
    ]);
    expect(shellPages(provider: false, premiumize: true), [
      ShellPage.premiumize,
      ShellPage.settings,
    ]);
    // With a bar (phones, the iPad) Home leads to Settings; without a provider there is no Home.
    expect(
      shellPages(provider: true, premiumize: true, bar: true),
      isNot(contains(ShellPage.settings)),
    );
    expect(
      shellPages(provider: false, premiumize: true, bar: true),
      contains(ShellPage.settings),
    );
  });

  test(
    'sync after Skip: the placeholder gives way and hands over its tokens',
    () async {
      final s = await start([]);
      core.openLibrary = _Library.new;
      await s.skipSetup('No provider yet');
      final placeholder = s.profile!;
      final secrets = s.secrets as NoSecrets;
      secrets.services['premiumize.${placeholder.id}'] = 'pm';
      core.profiles = [placeholder, profile('p1')];
      // p1 came without a login stored here: it can't open, so the placeholder stays (open and on disk) and the
      // Devices screen hears why (the sync fails with it), instead of a silent Settings-only app that shows the
      // welcome screen next start.
      await expectLater(
        s.afterDeviceSync(
          keysChanged: false,
          profile: profile('p1'),
          loginChanged: false,
        ),
        throwsA(contains('Provider p1')),
      );
      expect(s.profile, placeholder);
      expect(core.deleted, isEmpty);
      // With its login stored (Devices._store, from `login` or `incoming_login`): it opens, the placeholder goes.
      secrets.written['p1'] = ['u', 'p'];
      // Nothing plays: without this the open's stopPlayback would start mpv, which unit tests can't load.
      s.library = null;
      await s.afterDeviceSync(
        keysChanged: false,
        profile: profile('p1'),
        loginChanged: true,
      );
      core.openLibrary = null;
      expect(secrets.services, {'premiumize.p1': 'pm'});
      expect(core.deleted, [placeholder.id]);
      expect(s.profiles.map((p) => p.id), ['p1']);
      expect(s.state, SessionState.ready);
      expect(s.hasProvider, isTrue);
      expect(s.profile!.id, 'p1');
    },
  );

  test('sync on a fresh device: the profile that came opens; without its login it says why', () async {
    final s = await start([]);
    expect(s.state, SessionState.needsSetup);
    core.openLibrary = _Library.new;
    addTearDown(() => core.openLibrary = null);
    // A stale profile: on disk (profiles.json) but no login in secure storage, e.g. a sync left half-applied or a
    // backup restored without the keystore.
    core.profiles = [profile('p1')];
    await expectLater(
      s.afterDeviceSync(
        keysChanged: false,
        profile: profile('p1'),
        loginChanged: false,
      ),
      throwsA(contains('Provider p1')),
    );
    expect(s.state, SessionState.needsSetup);
    (s.secrets as NoSecrets).written['p1'] = ['u', 'p'];
    await s.afterDeviceSync(
      keysChanged: false,
      profile: profile('p1'),
      loginChanged: true,
    );
    expect(s.state, SessionState.ready);
    expect(s.hasProvider, isTrue);
    expect(s.profile!.id, 'p1');
  });

  test(
    'sync: the open profile reopens when it changed there, not otherwise',
    () async {
      final s = await start([]);
      final secrets = s.secrets as NoSecrets;
      s.profile = profile('p1');
      core.profiles = [profile('p1')];
      await s.afterDeviceSync(
        keysChanged: false,
        profile: profile('p1'),
        loginChanged: false,
      );
      expect(
        secrets.reads,
        isEmpty,
        reason: 'unchanged: only its lists refresh',
      );
      final moved = ProfileInfo(
        id: 'p1',
        name: 'Provider p1',
        source: SourceKind.xtream,
        server: 'http://moved.example.invalid',
        userAgent: '',
      );
      core.profiles = [moved];
      // The open profile's catalogue sync failed a moment ago; the shell shows that with Retry.
      s.syncError = 'catalogue: timed out';
      // No login stored here (NoSecrets): the reopen fails with its own reason, which isn't the shell's to show.
      await expectLater(
        s.afterDeviceSync(
          keysChanged: false,
          profile: moved,
          loginChanged: false,
        ),
        throwsA(contains('no login here for Provider p1')),
      );
      expect(secrets.reads, ['p1'], reason: 'a new server: reopened');
      expect(s.syncError, 'catalogue: timed out');
    },
  );

  test(
    'one account under two ids at start: one profile, the secrets moved over',
    () async {
      // b had the newest settings (core fold_duplicates: newest), so its login wins: one account, but the password
      // was changed on b only, and a's old one would be refused.
      core.folds = [const FoldedProfile(from: 'b', into: 'a', newest: true)];
      addTearDown(() => core.folds = []);
      core.appSettings[Session.settingLastProfile] = 'b';
      // The services' change times move with the tokens, the newer per service: b's simkl unlink (a time, no token)
      // must stay an unlink, or the other device's token fills the gap at the next sync.
      core.appSettings.addAll({
        Devices.serviceUpdatedAt('a', 'trakt'): '10',
        Devices.serviceUpdatedAt('b', 'trakt'): '20',
        Devices.serviceUpdatedAt('b', 'simkl'): '30',
      });
      core.openLibrary = _Library.new;
      addTearDown(() => core.openLibrary = null);
      core.profiles = [profile('a'), profile('b')];
      final secrets = NoSecrets()
        ..written['a'] = ['u', 'old']
        ..written['b'] = ['u', 'new']
        ..services['trakt.b'] = 't';
      final s = Session(secrets: secrets, appDir: '/nonexistent');
      await s.start();
      expect(s.profiles.map((p) => p.id), ['a']);
      expect(secrets.written, {
        'a': ['u', 'new'],
      });
      expect(secrets.services, {'trakt.a': 't'});
      expect(core.appSettings[Devices.serviceUpdatedAt('a', 'trakt')], '20');
      expect(core.appSettings[Devices.serviceUpdatedAt('a', 'simkl')], '30');
      // b's times are cleared ("" reads as no time, Devices.local).
      expect(core.appSettings[Devices.serviceUpdatedAt('b', 'trakt')], '');
      expect(core.appSettings[Devices.serviceUpdatedAt('b', 'simkl')], '');
      expect(core.appSettings[Session.settingLastProfile], 'a');
      expect(s.state, SessionState.ready);
      expect(s.profile!.id, 'a');
    },
  );

  test('removing one of two: the other opens, and nothing sees the removed one open meanwhile', () async {
    core.openLibrary = _Library.new;
    addTearDown(() => core.openLibrary = null);
    final s = await start([profile('a')]);
    final secrets = s.secrets as NoSecrets..session = s;
    secrets.written.addAll({
      'a': ['u', 'p'],
      'b': ['v', 'q'],
    });
    core.profiles = [profile('a'), profile('b')];
    s.profiles = core.profiles;
    expect(await s.openProfile(profile('a')), isTrue);
    s.library = null; // nothing plays (stopPlayback would start mpv)
    core.profiles = [profile('b')];
    core.appSettings[Devices.serviceUpdatedAt('a', 'trakt')] = '5';
    await s.removeProfile();
    // Its services' times go with it (each delete there stamps one outside a sync).
    expect(core.appSettings[Devices.serviceUpdatedAt('a', 'trakt')], '');
    // A secret delete fires the change hook (an auto-sync); it must not find the removed profile still open.
    expect(secrets.openAtDelete, [null]);
    expect(core.deleted, ['a']);
    expect(s.state, SessionState.ready);
    expect(s.profile!.id, 'b');
    // Removed on another device later: its secrets go (Devices._store), and the open one gives way.
    core.profiles = [profile('a')];
    secrets.written['a'] = ['u', 'p'];
    s.library = null;
    await s.afterDeviceSync(
      keysChanged: false,
      profile: null,
      loginChanged: false,
      removed: ['b'],
    );
    expect(s.profile!.id, 'a');
    // A sync folded the open profile into another id of its account: that one opens.
    core.profiles = [profile('c')];
    secrets.written['c'] = ['u', 'p'];
    s.library = null;
    await s.afterDeviceSync(
      keysChanged: false,
      profile: profile('c'),
      loginChanged: false,
      folded: ['a'],
    );
    expect(s.profile!.id, 'c');
    // A profile that isn't open removed on another device: the picker's list loses it too (else picking it fails).
    s.profiles = [profile('c'), profile('x')];
    await s.afterDeviceSync(
      keysChanged: false,
      profile: null,
      loginChanged: false,
      removed: ['x'],
    );
    expect(s.profiles.map((p) => p.id), ['c']);
    // The open profile folded away while the one it became can't open here (no login): the folded one doesn't stay
    // open on its deleted database (the core deleted its files); the start's choice runs instead.
    core.profiles = [profile('d')];
    s.library = null;
    await expectLater(
      s.afterDeviceSync(
        keysChanged: false,
        profile: profile('d'),
        loginChanged: false,
        folded: ['c'],
      ),
      throwsA(contains('no login here')),
    );
    expect(s.profile, isNull);
    expect(s.state, SessionState.needsSetup);
  });

  test('a single profile that cannot open: setup', () async {
    final s = await start([profile('a')]);
    expect(s.state, SessionState.needsSetup);
  });

  testWidgets('dispose cancels the hourly guide timer and recordings timer', (
    tester,
  ) async {
    final lib = _Library()..due = false;
    final s = Session(secrets: NoSecrets(), appDir: '/nonexistent')
      ..library = lib
      ..profile = profile('a');
    await s.refreshGuide();
    // The look for due recordings asks the platform to stay awake: answered, or that look never ends.
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(PlatformBridge.channel, (_) async => null);
    addTearDown(
      () => messenger.setMockMethodCallHandler(PlatformBridge.channel, null),
    );
    s.recordings.startTimer();
    await tester.pump();
    // Nothing planned: the timer that looks for due recordings rests (5 min, not 20 s).
    final asked = lib.recordingsAsked;
    await tester.pump(const Duration(minutes: 4));
    expect(lib.recordingsAsked, asked);
    await tester.pump(const Duration(minutes: 2));
    expect(lib.recordingsAsked, asked + 1);
    final beforeSyncs = lib.syncs;
    final beforeRecs = lib.recordingsAsked;
    s.dispose();
    // Advancing past both timers' intervals must fire neither and leave no pending timers.
    await tester.pump(const Duration(hours: 2));
    expect(lib.syncs, beforeSyncs);
    expect(lib.recordingsAsked, beforeRecs);
  });
}
