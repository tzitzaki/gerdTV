// New, because nothing owns which profile opens at start: one opens by itself, several show the picker with the last
// one used first, "Always open this one" skips the picker, and a profile that can't open falls back to the picker.
// Also the provider edit (a new login replaces the old one only once it works), Skip (a profile without provider:
// only Settings shows) and what a device sync does to the open profile (the placeholder gives way, a changed profile
// reopens, a fresh device opens the one that came, and a profile that came without its login says so instead of
// leaving the welcome screen up without a word).
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/screens/shell.dart';
import 'package:gerdtv/services/secrets.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';

import 'support/fake_core.dart';

/// No stored secrets: opening any Xtream Codes profile fails, which is what the fallbacks need.
class _Library extends Fake implements Library {
  /// An open starts a sync in the background (Session.openProfile); its guide part asks this first.
  @override
  Future<bool> guideDue() async => false;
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
  Future<String?> readService(String profileId, String service) async =>
      services['$service.$profileId'];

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

  test('skip: a profile without provider opens, only Settings shows', () async {
    final s = await start([]);
    expect(s.state, SessionState.needsSetup);
    core.openLibrary = _Library.new;
    await s.skipSetup('No provider yet');
    core.openLibrary = null;
    expect(s.state, SessionState.ready);
    expect(s.hasProvider, isFalse);
    expect(core.saved.last.source, SourceKind.none);
    expect(shellPages(provider: s.hasProvider, premiumize: false), [
      ShellPage.settings,
    ]);
    expect(shellPages(provider: false, premiumize: true), [
      ShellPage.premiumize,
      ShellPage.settings,
    ]);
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

  test('a single profile that cannot open: setup', () async {
    final s = await start([profile('a')]);
    expect(s.state, SessionState.needsSetup);
  });
}
