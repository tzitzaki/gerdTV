// A fake Rust core for widget tests: flutter_rust_bridge's RustLib.initMock swaps the native library for this
// class, so widget tests run without building or loading libgerdtv_api. Add an override per API call a test needs;
// calls that aren't overridden throw (noSuchMethod), which points straight at the missing fake.
import 'package:gerdtv/src/rust/api/mediathek.dart';
import 'package:gerdtv/src/rust/api/pairing.dart';
import 'package:gerdtv/src/rust/api/playback.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/tracking.dart';
import 'package:gerdtv/src/rust/frb_generated.dart';

class FakeCore implements RustLibApi {
  @override
  String crateApiSimpleGreet({required String name}) =>
      'fake greeting for $name';

  @override
  String crateApiSimpleCoreVersion() => '0.0.0-fake';

  @override
  Future<void> crateApiSimpleInitApp() async {}

  /// App-wide settings (app.json in the real core), by key; tests read what the UI stored.
  final appSettings = <String, String>{};

  @override
  String? crateApiLibraryAppSetting({
    required String dir,
    required String key,
  }) => appSettings[key];

  @override
  void crateApiLibrarySetAppSetting({
    required String dir,
    required String key,
    required String value,
  }) => appSettings[key] = value;

  /// Saved profiles (profiles.json in the real core).
  var profiles = <ProfileInfo>[];

  @override
  Future<List<ProfileInfo>> crateApiLibraryListProfiles({
    required String dir,
  }) async => profiles;

  /// TMDB's people by name and the Premiumize cloud's files (search everything): what each search answers.
  var people = <PersonInfo>[];
  var cloud = <PmEntry>[];

  @override
  Future<List<PersonInfo>> crateApiLibraryTmdbPeople({
    required String tmdbKey,
    required String query,
  }) async => people;

  @override
  Future<List<PmEntry>> crateApiPremiumizePmSearch({
    required String token,
    required String q,
  }) async => cloud;

  /// The Mediathek's films (the fake filters by channel and pages like the service); every search is recorded as
  /// (query, channel, offset); [mediathekDown] fails them.
  var films = <MediathekFilm>[];
  final mediathekCalls = <(String, String?, int)>[];
  var mediathekDown = false;

  @override
  Future<List<MediathekFilm>> crateApiMediathekMediathekSearch({
    required String query,
    String? channel,
    required int offset,
    required int size,
  }) async {
    mediathekCalls.add((query, channel, offset));
    if (mediathekDown) throw 'Mediathek answered HTTP 503';
    return films
        .where((f) => channel == null || f.channel == channel)
        .skip(offset)
        .take(size)
        .toList();
  }

  /// The broadcasters' catalogue: a page's rows, a series' seasons, a video's address and a search's matches.
  var mtRows = <MtPage, List<MtRow>>{};
  MtSeries? mtSeriesPage;
  MtVideo? mtVideoOf;
  var mtFound = <MtShow>[];

  @override
  Future<List<MtRow>> crateApiMediathekMtPage({required MtPage page}) async {
    if (mediathekDown) throw 'Mediathek answered HTTP 503';
    return mtRows[page] ?? const [];
  }

  @override
  Future<MtSeries> crateApiMediathekMtSeries({required String key}) async =>
      mtSeriesPage ?? (throw 'HTTP 404');

  @override
  Future<MtVideo> crateApiMediathekMtVideo({required String key}) async =>
      mtVideoOf ?? (throw 'HTTP 404');

  @override
  Future<List<MtShow>> crateApiMediathekMtSearch({
    required String query,
  }) async {
    if (mediathekDown) throw 'Mediathek answered HTTP 503';
    return mtFound;
  }

  /// What Library.open returns (tests hand in a fake Library); null: opening fails.
  Library Function()? openLibrary;

  @override
  Future<Library> crateApiLibraryLibraryOpen({
    required String dir,
    required String profileId,
    required List<String> secrets,
  }) async => openLibrary?.call() ?? (throw 'FakeCore: no library to open');

  /// What the start's self-heal folds (core fold_duplicates); each `from` leaves [profiles].
  var folds = <FoldedProfile>[];

  @override
  Future<List<FoldedProfile>> crateApiLibraryFoldDuplicates({
    required String dir,
    required Map<String, List<String>> logins,
  }) async {
    final gone = {for (final f in folds) f.from};
    profiles = [...profiles.where((p) => !gone.contains(p.id))];
    return folds;
  }

  /// Deleted profiles' ids.
  final deleted = <String>[];

  @override
  Future<void> crateApiLibraryDeleteProfile({
    required String dir,
    required String id,
  }) async => deleted.add(id);

  /// Profiles removed without a removal mark (a failed first sync).
  final discarded = <String>[];

  @override
  Future<void> crateApiLibraryDiscardProfile({
    required String dir,
    required String id,
  }) async => discarded.add(id);

  /// Login checks: [loginError] is thrown (null: every login works); [saved] collects every saved profile.
  String? loginError;
  final saved = <ProfileInfo>[];

  @override
  Future<void> crateApiLibraryCheckLogin({
    required ProfileInfo profile,
    required List<String> secrets,
  }) async {
    if (loginError != null) throw loginError!;
  }

  @override
  Future<ProfileInfo> crateApiLibrarySaveProfile({
    required String dir,
    required ProfileInfo profile,
  }) async {
    saved.add(profile);
    return profile;
  }

  /// Premiumize: every key but "bad" is accepted (the real check asks Premiumize's account/info).
  @override
  Future<void> crateApiPremiumizePmCheck({required String token}) async {
    if (token == 'bad') throw 'Premiumize: authentication_failed';
  }

  /// Premiumize's cloud: every folder holds [folder] (empty: the shell's Premiumize section only needs to build).
  var folder = <PmEntry>[];

  @override
  Future<List<PmEntry>> crateApiPremiumizePmFolder({
    required String token,
    String? id,
  }) async => folder;

  /// Trakt/Simkl scrobbles as "service action progress"; [scrobbleRefresh] is returned as a refreshed token.
  final scrobbles = <String>[];
  String? scrobbleRefresh;

  @override
  Future<String?> crateApiTrackingTrackScrobble({
    required String service,
    required String clientId,
    required String clientSecret,
    required String token,
    required String action,
    required TrackItem item,
    required double progress,
  }) async {
    scrobbles.add('$service $action ${progress.round()}');
    return scrobbleRefresh;
  }

  /// Simkl history calls as "watched key", and the token they return (a refresh).
  final history = <String>[];

  @override
  Future<String?> crateApiTrackingSimklHistory({
    required String clientId,
    required String token,
    required TrackItem item,
    required bool watched,
  }) async {
    history.add('$watched ${item.name}');
    return null;
  }

  @override
  String crateApiUpdateReleasePage() =>
      'https://example.invalid/releases/latest';

  // The first run's welcome screen names this device and shows the phone files' QRs.
  @override
  String crateApiUpdatePhoneFile({required String platform}) =>
      'https://example.invalid/releases/gerdTV-$platform';

  @override
  String crateApiPairingPairNewDeviceId() => 'me1';

  @override
  QrInfo crateApiPairingPairQr({required String text}) =>
      QrInfo(width: 21, modules: List.filled(21 * 21, true));

  /// The cached file every logo URL resolves to (the real core downloads it once); null: not cached (icon shows).
  String? logoPath;

  @override
  Future<String?> crateApiLogosLogoFile({required String url}) async =>
      logoPath;

  @override
  BufferChoice crateApiPlaybackParseBuffer({required String key}) =>
      const BufferChoice(preset: BufferPreset.balanced, seconds: 5);

  @override
  int crateApiPlaybackDefaultTimeshiftSeconds({required bool desktop}) =>
      desktop ? 3600 : 1800;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(
    'FakeCore: no fake for ${invocation.memberName}',
  );
}

FakeCore? _core;

/// Installs [FakeCore] (or a test's subclass, [core]) once per test process (RustLib can only be initialised once)
/// and returns it.
FakeCore useFakeCore([FakeCore? core]) {
  if (_core == null) RustLib.initMock(api: _core = core ?? FakeCore());
  return _core!;
}
