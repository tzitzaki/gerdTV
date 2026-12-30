// The app's state: the open profile's library, its sync status, and the one media_kit player the whole app uses
// (zapping replaces the media; a second Player in one process misbehaved, see docs/HANDOVER.md).
// Plain ChangeNotifier (docs/DECISIONS.md: no state-management packages).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import '../platform/menu_bar.dart';
import '../platform/tray.dart';
import '../platform/engine.dart';
import '../platform/platform_bridge.dart';
import '../platform/video_window.dart';
import '../player/av_player.dart';
import '../player/floating.dart';
import '../player/frame_rate.dart';
import '../player/next_up.dart';
import '../player/picture.dart';
import '../player/player_prefs.dart';
import '../player/sleep_timer.dart';
import '../player/still_watching.dart';
import '../player/stream_facts.dart';
import '../player/switch_player.dart';
import '../player/track_prefs.dart';
import '../screens/app_logo.dart';
import '../screens/list_modes.dart' show ListSort;
import '../player/watchdog_adapter.dart';
import '../src/rust/api/hls.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/pairing.dart' show PlayLink, playParseLink;
import '../src/rust/api/subtitles.dart';
import '../src/rust/api/playback.dart';
import '../src/rust/api/premiumize.dart';
import '../theme.dart';
import 'casting.dart';
import 'recordings.dart';
import 'follows.dart';
import 'reminders.dart';
import 'remote.dart';
import 'media_card.dart';
import 'mediathek.dart';
import 'devices.dart';
import 'diagnostics.dart';
import 'downloads.dart';
import 'online.dart';
import 'updater.dart';
import 'secrets.dart';
import 'together.dart';
import 'tracking.dart';
import '../screens/names.dart';

/// `choosing`: more than one profile and none set to open by itself: the start picker shows.
enum SessionState { loading, needsSetup, choosing, ready }

/// [t]'s local calendar day as days since 1970-01-01 (the core's `watch_time.day`): a day starts at local midnight,
/// whatever the time zone or summer time.
int localDay(DateTime t) =>
    DateTime.utc(t.year, t.month, t.day).millisecondsSinceEpoch ~/ 86400000;

class Session extends ChangeNotifier {
  Session({Secrets? secrets, this.appDir}) : secrets = secrets ?? Secrets() {
    // The Mac menu bar's channels follow favourites, playback and the open profile (at start the library comes
    // later; a profile switch brings another).
    favouritesChanged.addListener(() => unawaited(_applyMenuBar()));
    nowPlaying.addListener(() => unawaited(_applyMenuBar()));
    Library? menuFor;
    addListener(() {
      if (identical(library, menuFor)) return;
      menuFor = library;
      unawaited(_applyMenuBar());
    });
    // Every start and stop reaches the native side in one place: Android keeps its foreground service (playback
    // with the screen off). Floating on leaving is stricter: see [_updateFloating].
    nowPlaying.addListener(() {
      unawaited(platform.setPlaying(nowPlaying.value?.name));
      _updateFloating();
    });
    nowPlaying.addListener(
      () => userPaused.value = false,
    ); // a new stream plays
    // The playback speed (the tune sheet, movies and episodes) is the item's: mpv keeps its speed across files, so a
    // movie left at 1.5× would play the next channel fast. Only once a player exists (unit tests have none).
    // An episode starts at its series' own speed, once one was picked there.
    nowPlaying.addListener(() {
      final rate = _startSpeed;
      if (rate != 1 || (_front != null && player.state.rate != 1)) {
        unawaited(player.setRate(rate));
      }
    });
    // Paused while the player isn't open (left paused, or paused from the lock screen, a headset or the floating
    // window): playback ends instead of waiting in the bar (owner rule; the connection is freed too).
    userPaused.addListener(_stopIfPausedOutside);
    playerOpen.addListener(_stopIfPausedOutside);
    _card = MediaCard(this);
    platform.pip.addListener(_updatePip);
    platform.onPipRestore = () => onPipRestore?.call();
    // The floating window's X ends playback everywhere (owner rule: the bar, the card and the connection go too).
    platform.onPipClosed = () => unawaited(stopPlayback());
  }

  late final MediaCard _card;

  /// Paused by the user, wherever: player, floating window, lock screen, menu bar (not a stall or a stream's start).
  final ValueNotifier<bool> userPaused = ValueNotifier(false);

  final Secrets secrets;

  /// The app-support folder (profiles.json, profile databases). Set in tests; else from path_provider.
  String? appDir;

  SessionState state = SessionState.loading;
  ProfileInfo? profile;

  /// Every saved profile (one provider account each), for the start picker and Settings → Streaming.
  List<ProfileInfo> profiles = const [];

  /// App-wide settings (app.json): the profile opened last (the picker lists it first) and the one that opens without
  /// asking ("Always open this one"; empty: ask whenever there are several).
  static const settingLastProfile = 'last_profile';
  static const settingAlwaysProfile = 'always_profile';
  Library? library;

  /// True while a sync runs; the UI keeps showing the cached catalogue meanwhile.
  bool syncing = false;

  /// The last sync's outcome for the user (an error message, or null when fine).
  String? syncError;
  SyncSummary? lastSync;

  /// Bumped after each sync so lists reload.
  int generation = 0;

  /// The favourites: the stars and the Favourites group rebuild on [favouritesChanged].
  final _favourites = UserListKeys(
    read: (lib) => lib.favouriteKeys(),
    write: (lib, key, on) => lib.setFavourite(key: key, favourite: on),
  );
  ValueNotifier<int> get favouritesChanged => _favourites.changed;

  /// The open profile's favourites (read once per profile, then kept here).
  Set<String> get favourites => _favourites.keys(library);

  /// My list (movies and series to watch later): the pages' buttons, Home's row and the My list groups follow
  /// [watchlistChanged].
  final _watchlist = UserListKeys(
    read: (lib) => lib.watchlistKeys(),
    write: (lib, key, on) => lib.setWatchlist(key: key, listed: on),
  );
  ValueNotifier<int> get watchlistChanged => _watchlist.changed;
  Set<String> get watchlist => _watchlist.keys(library);

  /// "Not interested" (movies and series): the spotlight, the suggestions and the dice leave them out (core
  /// library.rs sink); the lists and the search still show them.
  final _notInterested = UserListKeys(
    read: (lib) => lib.notInterestedKeys(),
    write: (lib, key, on) => lib.setNotInterested(key: key, on_: on),
  );
  ValueNotifier<int> get notInterestedChanged => _notInterested.changed;
  Set<String> get notInterested => _notInterested.keys(library);
  Future<void> toggleNotInterested(ItemInfo item) =>
      _notInterested.toggle(library, item.key);

  /// Followed series (their new episodes are told, services/follows.dart), the provider's and the Mediathek's.
  final _following = UserListKeys(
    read: (lib) => lib.seriesFollows(),
    write: (lib, key, on) =>
        lib.setFollowed(kind: FollowKind.series, name: key, on_: on),
  );
  ValueNotifier<int> get followingChanged => _following.changed;
  Set<String> get following => _following.keys(library);
  Future<void> toggleFollow(ItemInfo series) =>
      _following.toggle(library, series.key);
  late final follows = Follows(this);

  /// Bumped when a Sport follow is added or removed (the Sport page's menu, Settings): Home's Your matches row
  /// reloads on it.
  final followedChanged = ValueNotifier<int>(0);

  /// A page's My list button, an item's menu: on or off My list.
  Future<void> toggleWatchlist(ItemInfo item) =>
      _watchlist.toggle(library, item.key);

  /// Bumped by [groupsChanged] only: an open group reloads its items (a sync leaves it as it is).
  final orderChanged = ValueNotifier<int>(0);

  /// A group was hidden or shown again, or the user's own groups, names or order changed: every list reloads (as after
  /// a sync).
  void groupsChanged() {
    generation++;
    orderChanged.value++;
    favouritesChanged.value++; // the Favourites group and continue watching may lose or regain items
    notifyListeners();
  }

  /// The star, a long press or a long OK: in or out of the favourites.
  Future<void> toggleFavourite(ItemInfo item) =>
      _favourites.toggle(library, item.key);

  /// Bumped when an item is marked as watched or unmarked: the check marks rebuild.
  final watchedChanged = ValueNotifier<int>(0);
  Set<String> _watched = const {};
  late final _watchedWrites = _MarkWrites(watchedChanged);
  Library? _watchedOf;

  /// The open profile's watched movies and episodes (read once per profile, then kept here).
  Set<String> get watched {
    final lib = library;
    if (lib != null && !identical(lib, _watchedOf)) {
      _watchedOf = lib;
      _watched = lib.watchedKeys().toSet();
    }
    return _watched;
  }

  Map<String, PmResume> _resumes = const {};
  Library? _resumesOf;

  /// How far every started, unfinished movie, episode and cloud file got, by key: the tiles' progress bar and
  /// "Stopped at" (read once per profile like [watched]; again after a save or a watched change).
  Map<String, PmResume> get resumes {
    final lib = library;
    if (lib != null && !identical(lib, _resumesOf)) {
      _resumesOf = lib;
      _resumes = {for (final r in lib.resumes()) r.key: r};
    }
    return _resumes;
  }

  /// The mark shows at once; the write follows without the UI thread waiting for it (a sync may be writing), and what
  /// else it changes (resume times, Finished marks) is read after it.
  Future<void> toggleWatched(ItemInfo item) async {
    final lib = library;
    if (lib == null) return;
    final on = !watched.contains(item.key);
    _watched = _with(_watched, item.key, on);
    try {
      await _watchedWrites.run(
        () => lib.setWatched(key: item.key, watched: on),
      );
    } finally {
      // After a failed write: the old mark again. Not while another toggle is on its way: its mark isn't there yet.
      if (_watchedWrites.idle) reloadWatched();
    }
    unawaited(tracking.history(lib, item.key, on));
  }

  /// A tracking service's news (each linked one without [only]), then the check marks and continue watching follow.
  /// Returns what [only] (or the last service) took.
  Future<WatchImport?> importWatched({
    TrackService? only,
    bool force = false,
  }) async {
    final lib = library;
    if (lib == null) return null;
    WatchImport? n;
    var any = false;
    for (final s in only == null ? tracking.services : [only]) {
      n = await tracking.importWatched(lib, s, force: force);
      any |= n != null;
    }
    if (any && identical(lib, library)) {
      reloadWatched();
      favouritesChanged.value++; // continue watching reloads with it
    }
    return n;
  }

  /// The check marks, Finished marks and resume times read again (after the core changed them: a toggle, an import,
  /// a device sync, a series page that found its last episode watched or a new one).
  void reloadWatched() {
    _watchedOf = null;
    _resumesOf = null;
    watchedChanged.value++;
  }

  /// After Your week's Remove from history (core forget_watched): its resume rows went too, so the tiles' times and
  /// Continue watching read again.
  void forgotWatched() {
    _resumesOf = null;
    favouritesChanged.value++;
  }

  /// Google Cast (services/casting.dart).
  late final casting = Casting(this);

  /// Recordings (services/recordings.dart); its timer starts with the first profile.
  late final recordings = Recordings(this);

  /// Downloads for watching offline (services/downloads.dart), of the open profile.
  late final downloads = Downloads(this);

  /// Whether the provider can be reached (services/online.dart; started by main.dart).
  late final online = Online(this);

  /// The playing item's key when it plays this device's copy: its download, finished or still running.
  String? _localKey;

  /// Plays from its download, finished or still running.
  bool get playsDownload {
    final key = nowPlaying.value?.key;
    return key != null && key == _localKey;
  }

  /// Plays from a finished download: no connection, no network.
  bool get playsLocally => playsDownload && downloads.isDone(_localKey!);

  /// The key of what plays over one of the provider's streams (its running download counts: it is that stream), else
  /// null: free TV, a recording, a Mediathek film, a cloud file and a finished download come from elsewhere.
  String? get providerStream {
    final key = nowPlaying.value?.key;
    const elsewhere = ['free:', 'recording:', 'mediathek:', 'premiumize:'];
    return key == null || playsLocally || elsewhere.any(key.startsWith)
        ? null
        : key;
  }

  /// Playing or casting takes the provider's connection now.
  bool get providerBusy {
    final cast = casting.active.value?.item.key;
    return providerStream != null ||
        casting.starting ||
        (cast != null && !isFreeTv(cast));
  }

  /// Android keeps the process while a recording or a download runs, in the one place that knows both.
  Future<void> keepRunning() => PlatformBridge.setRecording(
    recordings.running > 0
        ? 'Recording'
        : downloads.running
        ? 'Downloading'
        : null,
  );

  /// Devices & sync: pairing with and syncing to other gerdTV installs (services/devices.dart).
  late final devices = Devices(this);

  /// Another paired gerdTV steering this one (services/remote.dart); it starts with the pairing listener.
  late final remote = RemoteTarget(this);

  /// A film on two devices at the same place (together.dart).
  late final together = Together(this);

  /// The open player screen's part of a remote's commands ("next", "prev", "back10", "fwd10"): true when it took the
  /// command. Set while the player screen is open.
  bool Function(String command)? playerRemote;

  /// The open search page's field, as a remote's "search" command types into it (null: no search page open, the
  /// command opens one). Set while SearchAllScreen is open.
  void Function(String query)? typeSearch;

  /// Goes to Settings from anywhere (the Mac's Settings… in the app menu). Set by the Shell.
  void Function()? showSettings;

  /// New versions: checked by itself, fetched in the background (services/updater.dart).
  final updater = Updater();

  /// The countdown to the next episode (the player shows it). Autoplay does not count as user activity for
  /// [stillWatching].
  late final nextUp = NextUp(
    (_) => unawaited(playNext(_upNext!, finished: _inCredits, auto: true)),
  );

  /// What [nextUp] shows, with a Mediathek episode's address.
  UpNext? _upNext;
  static const settingAutoplayNext = 'autoplay_next';
  static const settingStillWatching = 'still_watching';

  /// Opening gerdTV plays the channel that played last (off by default; Shell starts it).
  static const settingStartLastChannel = 'start_last_channel';

  /// The guide and the player's overlays show a channel's quality tags (HD, FHD, 4K) after its name (on by default;
  /// Settings → Guide). A profile setting: each provider names its channels differently.
  static const settingQualityTags = 'channel_quality_tags';
  bool get qualityTags => library?.setting(key: settingQualityTags) != '0';

  /// The player ran to the end: an episode is followed by its next one, unless that is switched off.
  Future<void> _onCompleted(bool done) async {
    final it = nowPlaying.value;
    final lib = library;
    if (!done) {
      nextUp.cancel(); // sought back, or the next one opened
      return;
    }
    // A connection lost for good also ends the file: only a real end counts. That one is saved as played to its
    // length, so it is marked as watched (the core counts whole seconds; the last frame may be a few ms short).
    final ended = ranToTheEnd(player.state.position, player.state.duration);
    _saveProgress(ended: ended);
    if (it == null || lib == null || !hasNext(it) || !ended) {
      return;
    }
    if (lib.setting(key: settingAutoplayNext) == '0') return;
    try {
      final next = await episodeAfter(it);
      if (next != null && nowPlaying.value?.key == it.key) {
        _upNext = next;
        nextUp.start(next.item);
      }
    } catch (e) {
      debugPrint('next episode: $e');
    }
  }

  /// Whether TheIntroDB and IntroDB are asked for an episode's skip times (on by default; Settings → Services).
  static const settingSkipTimes = 'skip_times';

  /// The running episode's recap, intro and credits (core: segments.rs); null until the services answered.
  SegmentsInfo? segments;

  /// The episode they were asked for: once per start, though an estimated length may change while it plays.
  String? _segmentsOf;

  /// The next episode was offered at these credits (closing the card keeps it away until the countdown).
  bool _offered = false;

  bool get _inCredits => switch (segments?.creditsMs) {
    final at? => player.state.position.inMilliseconds >= at,
    null => false,
  };

  /// The length is known, so the file is open: the services tell cuts of an episode apart by it.
  Future<void> _loadSegments(Duration length) async {
    final it = nowPlaying.value;
    final lib = library;
    if (it == null ||
        lib == null ||
        it.kind != ItemKind.episode ||
        length == Duration.zero ||
        _segmentsOf == it.key ||
        lib.setting(key: settingSkipTimes) == '0') {
      return;
    }
    _segmentsOf = it.key;
    try {
      final s = await lib.segments(
        key: it.key,
        durationMs: length.inMilliseconds,
        tmdbKey: await tmdbKeyRead(),
      );
      if (nowPlaying.value?.key == it.key) segments = s;
    } catch (e) {
      debugPrint('skip times: $e');
    }
  }

  /// Offers the next episode once the credits start; sought back before them, the offer goes and may come again.
  Future<void> _followCredits() async {
    if (!_inCredits) {
      _offered = false;
      if (nextUp.value case (item: _, seconds: null)) nextUp.cancel();
      return;
    }
    final it = nowPlaying.value;
    final lib = library;
    if (_offered || it == null || lib == null) return;
    _offered = true;
    if (lib.setting(key: settingAutoplayNext) == '0') return;
    try {
      final next = await episodeAfter(it);
      // Meanwhile the episode may have ended (the countdown runs), been sought back or been left.
      if (next != null &&
          nextUp.value == null &&
          _inCredits &&
          nowPlaying.value?.key == it.key) {
        _upNext = next;
        nextUp.offer(next.item);
      }
    } catch (e) {
      debugPrint('next episode: $e');
    }
  }

  /// True while the guide downloads and imports (Settings → Guide shows it; lists keep their old now/next).
  bool guideRefreshing = false;
  bool _guideAgain = false;

  /// Bumped after each guide import so now/next and the grid reload.
  int guideGeneration = 0;

  /// Checks hourly whether a guide source is due (the app may stay open for days).
  Timer? _guideTimer;

  /// Days of guide kept ahead: a week on desktop, 3 days on phones and TVs (smaller storage, slower imports).
  static int get guideDaysAhead => isDesktop ? 7 : 3;

  Player? _player; // mpv (media_kit), driven by the watchdog adapter
  VideoController? _video;
  WatchdogAdapter? _adapter;

  /// The player every screen listens to: it forwards whichever engine plays (lib/player/switch_player.dart).
  Player get player => _front ??= Player(
    platformPlayer: _switch = SwitchPlatformPlayer(_mpv.platform!),
  );
  Player? _front;
  SwitchPlatformPlayer? _switch;

  Player get _mpv => _player ??= _newPlayer();

  /// mpv's own player, for tests that set or read mpv properties ([player] may be AVPlayer's front).
  @visibleForTesting
  Player get mpvPlayer => _mpv;

  /// mpv's properties for the player's stream facts (player/stream_facts.dart), of what mpv plays now.
  Future<Map<String, String>> streamFactProperties() =>
      readStreamFacts(_mpv.platform as NativePlayer);

  // iOS and macOS: AVPlayer for live channels (over the core's local HLS) and MP4 movies (owner decision;
  // lib/player/av_player.dart).
  AvPlatformPlayer? _av;
  Player? _avPlayer;
  VideoController? _avVideo;
  LocalHlsStream? _hls;
  StreamSubscription<LocalHlsStatus>? _hlsStatus;
  Timer? _avProgress;
  StreamSubscription<String>? _avErrors;

  /// What AVPlayer couldn't play this run (a codec it lacks), or the user moved to mpv: it plays there.
  final Set<String> _avFailed = {};

  /// True while AVPlayer plays (the player and the now-playing bar show its picture then).
  final ValueNotifier<bool> onAvPlayer = ValueNotifier(false);

  /// Live channels play in AVPlayer on Apple platforms when Settings → Playback says so (the default on iPhone and
  /// iPad, not on the Mac). Read once, at start: a change applies after closing and reopening gerdTV.
  bool get _avForLive => _hasAv && runningPlayers.live == LivePlayer.apple;
  bool get _hasAv =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS) &&
      appDir != null;

  /// Whether the film at [address] plays in AVPlayer: an MP4 file, and nothing chosen that only mpv does (the film's
  /// picture adjustments, louder or clearer sound, a second subtitle, a [subtitles] file kept with a download).
  bool _avForFilm(Library lib, String address, String? subtitles) {
    if (!_hasAv || !runningPlayers.films || subtitles != null) return false;
    // A downloaded file's name may hold a "#" or "?", which isn't an address's.
    final path =
        (address.startsWith('/')
                ? address
                : Uri.tryParse(address)?.path ?? address)
            .toLowerCase();
    bool chosen(String key) =>
        !const {null, '', '0'}.contains(lib.setting(key: key));
    return const ['.mp4', '.m4v', '.mov'].any(path.endsWith) &&
        pictureAdjust.value.isNone &&
        !chosen(settingVolumeBoost) &&
        !chosen(settingClearSpeech) &&
        !chosen(settingSecondSubtitle);
  }

  /// The players this run uses, as stored when it started (Settings changes apply to the next one).
  late final Players runningPlayers = readPlayers(appDir!);

  AvPlatformPlayer get _avEngine {
    if (_av == null) {
      _av = AvPlatformPlayer();
      _avPlayer = Player(platformPlayer: _av);
      _avErrors = _av!.stream.error.listen(_onAvError);
      _av!.pip.addListener(_updatePip);
      _av!.onPipRestore = () => onPipRestore?.call();
      _av!.onPipClosed = () => unawaited(stopPlayback());
    }
    return _av!;
  }

  Player _newPlayer() {
    final p = Player(configuration: WatchdogAdapter.playerConfiguration);
    p.stream.tracks.listen((t) => unawaited(_pickSecondSubtitle(t)));
    // iPhone/iPad: mpv's built-in "fast" profile (bilinear scaling, no dithering or HDR peak detection): less GPU
    // and battery for a slightly softer picture when scaled (owner decision). An mpv without the profile only logs.
    if (!kIsWeb && Platform.isIOS) {
      (p.platform as NativePlayer)
          .command(['apply-profile', 'fast'])
          .catchError((Object e) => debugPrint('apply-profile fast: $e'));
    }
    return p;
  }

  /// Software video rendering, only for CI: GitHub's macOS runners are VMs without a usable GPU, and the hardware
  /// texture stalled there (`just mac-check` sets GERDTV_SOFTWARE_VIDEO). Real devices use hardware rendering.
  static const _softwareVideo = bool.fromEnvironment('GERDTV_SOFTWARE_VIDEO');

  /// The picture of whichever engine plays.
  VideoController get video => onAvPlayer.value
      ? _avVideo ??= VideoController(_avPlayer!, create: avVideoController)
      : _video ??= VideoController(
          _mpv,
          configuration: const VideoControllerConfiguration(
            enableHardwareAcceleration: !_softwareVideo,
          ),
        );
  WatchdogAdapter get adapter => _adapter ??= WatchdogAdapter(
    _mpv,
    cacheDir: _mpvCacheDir,
    userPaused: () => userPaused.value,
    filmCacheBytes: () async => filmCacheBudget(
      await filmCacheGb(),
      await PlatformBridge.freeBytes(await _mpvCacheDir()),
    ),
    mayReadAhead: () => recordings.running == 0,
    onHealth: (trigger, attempts, recovered, secs) {
      final key = _playingKey;
      if (key != null) {
        unawaited(
          library?.recordHealth(
            key: key,
            trigger: trigger,
            attempts: attempts,
            recovered: recovered,
            secs: secs,
          ),
        );
      }
    },
    onRememberHls: (hls) {
      final key = _playingKey;
      if (key != null) unawaited(library?.setPreferHls(key: key, hls: hls));
    },
  );
  String? _playingKey;

  /// Programme reminders (set by main(); null in tests without notifications).
  Reminders? reminders;

  /// Sets or clears a programme's reminder: stored by the core, notified through [reminders] where there are
  /// notifications (the programme sheet and the series rules).
  Future<void> setReminder(ReminderInfo r, String channelName, bool on) async {
    final lib = library;
    if (lib == null) return;
    final n = reminders;
    if (n != null) {
      await n.set(lib, r, channelName, on);
    } else {
      await lib.setReminder(reminder: r, on_: on); // `on` is a Dart keyword
    }
  }

  /// How far ahead the series rules set reminders and plan recordings (the guide reaches about a week).
  static const seriesRuleHorizon = Duration(days: 8);

  /// Series rules: every programme of a title on a channel gets its reminder or recording, through the same paths
  /// as by hand. Run at open, after each guide refresh and when a rule is added; what's set already is skipped by the
  /// core, so running twice is harmless. Debugging: no reminder from a rule means the guide has no programme of
  /// exactly that title on that channel within the horizon.
  Future<void> applySeriesRules() async {
    final lib = library;
    if (lib == null) return;
    try {
      final due = await lib.seriesRuleDue(
        lead: recordingLead.inSeconds,
        horizon: seriesRuleHorizon.inSeconds,
      );
      for (final d in due) {
        final channel = d.channel;
        if (channel == null) continue;
        final p = d.programme;
        if (d.rule.record) {
          if (canRecord) await recordings.plan(channel, p);
        } else {
          await setReminder(
            ReminderInfo(
              itemKey: channel.key,
              start: p.start,
              stop: p.stop,
              title: p.title,
            ),
            channel.label,
            true,
          );
        }
      }
    } catch (e) {
      debugPrint('series rules: $e');
    }
  }

  /// The channels Up/Down switch through in the player: the group (or guide rows) the channel was opened from.
  List<ItemInfo> zapList = const [];

  /// The live channel played before the current (or last) one: the player's "last channel". A movie in between or
  /// Stop doesn't change it.
  ItemInfo? lastChannel;
  ItemInfo? _channel;

  /// What is playing right now, or null. Playback only ends by Stop or by starting another stream (owner decision):
  /// leaving the player screen keeps it running, shown by the now-playing bar in the shell.
  final ValueNotifier<ItemInfo?> nowPlaying = ValueNotifier(null);

  /// Adaptive mode raised the current channel's buffer to this many seconds (the player shows a short notice).
  final ValueNotifier<int?> bufferRaisedTo = ValueNotifier(null);

  /// The running stream's timeshift window in seconds (pause/rewind live); 0 for VOD, catch-up or timeshift off.
  final ValueNotifier<int> timeshiftWindow = ValueNotifier(0);

  /// True while the full player screen is open (the now-playing bar hides then).
  final ValueNotifier<bool> playerOpen = ValueNotifier(false);

  /// Touch devices: the open player's page, which draws the running picture then; null: the mini player does
  /// (screens/player_route.dart). There is one picture widget, so exactly one place may have it.
  final ValueNotifier<Route<void>?> pictureRoute = ValueNotifier(null);

  /// Whether the shell is on top (its tabs show), for the mini player above them.
  final PageWatch pages = PageWatch();

  /// True while only the picture is shown: the desktop floating mini player, or system Picture-in-Picture.
  final ValueNotifier<bool> pictureMode = ValueNotifier(false);

  /// Native background playback / Picture-in-Picture (Android); attached in main().
  late final PlatformBridge platform = PlatformBridge(pictureMode: pictureMode);

  /// The app's navigator: the now-playing bar sits below all routes (MaterialApp.builder) and opens the player here.
  final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  Future<String> _dir() async =>
      appDir ??= (await getApplicationSupportDirectory()).path;

  /// Desktop: the window follows the player's picture and remembers the browsing and player sizes (app-wide).
  late final VideoWindow videoWindow = VideoWindow(
    read: (key) async => appSetting(dir: await _dir(), key: key),
    write: (key, value) async =>
        setAppSetting(dir: await _dir(), key: key, value: value),
  );

  /// The app's logo (app-wide setting, Settings → Appearance), shown in the shell and on the setup screen.
  AppLogo logo = AppLogo.screen;

  /// The app-wide setting that stores [logo] (gerdtv_core::library::set_app_setting, app.json).
  static const settingAppLogo = 'app_logo';

  /// App setting (this device's own, it never travels): the logo the icon was last switched to. A sync can bring
  /// another [logo] while the icon can't switch (in the background), so the two are compared, not the old and the
  /// new [logo]. Debugging an icon that doesn't follow the chosen logo: compare `app_logo` and `app_logo_icon` in
  /// app.json.
  static const settingLogoIcon = 'app_logo_icon';

  /// Stores the logo and switches the launcher icon (Android, iOS) or the Dock/window icon (macOS, Linux).
  Future<void> setLogo(AppLogo l) async {
    final dir = await _dir();
    setAppSetting(dir: dir, key: settingAppLogo, value: l.name);
    logo = l;
    notifyListeners();
    await platform.setLogo(l);
    setAppSetting(dir: dir, key: settingLogoIcon, value: l.name);
  }

  /// Waits for the app to come to the front when the icon still has to follow [logo] ([_matchIcon]).
  AppLifecycleListener? _iconAtFront;

  /// Switches the icon to [logo] when it shows another one (a sync brought it), only while the app is at the front:
  /// iOS confirms the switch in an alert and refuses it in the background (where an incoming sync can land), so
  /// otherwise the next return to the front does it. A failed switch is tried again then too.
  Future<void> _matchIcon() async {
    final dir = await _dir();
    if (appSetting(dir: dir, key: settingLogoIcon) == logo.name) return;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      _iconAtFront ??= AppLifecycleListener(
        onResume: () => unawaited(_matchIcon()),
      );
      return;
    }
    try {
      await platform.setLogo(logo);
      setAppSetting(dir: dir, key: settingLogoIcon, value: logo.name);
    } catch (e) {
      debugPrint(
        'icon not switched to ${logo.name}: $e',
      ); // again at the next return to the front
    }
  }

  /// The look (app-wide, Settings → Appearance → Theme): the app rebuilds its theme whenever it changes.
  final theme = ValueNotifier(const ThemePrefs());

  /// The app-wide settings that store [theme].
  static const settingThemeMode = 'theme_mode',
      settingThemeAccent = 'theme_accent',
      settingThemeTinted = 'theme_tinted',
      settingThemeBlack = 'theme_black',
      settingThemeSections = 'theme_sections';

  /// Stores and applies a new look at once.
  Future<void> setTheme(ThemePrefs t) async {
    final dir = await _dir();
    setAppSetting(dir: dir, key: settingThemeMode, value: t.mode.name);
    setAppSetting(dir: dir, key: settingThemeAccent, value: '${t.accent}');
    setAppSetting(dir: dir, key: settingThemeTinted, value: '${t.tinted}');
    setAppSetting(dir: dir, key: settingThemeBlack, value: '${t.black}');
    setAppSetting(dir: dir, key: settingThemeSections, value: t.sections.name);
    theme.value = t;
  }

  /// How much of the picture shows through the player's banner, in percent (app-wide, Settings → Appearance).
  final overlayTranslucency = ValueNotifier(defaultOverlayTranslucency);
  static const settingOverlayTranslucency = 'overlay_translucency';

  /// White on black at 40 % stays readable (5.7:1) even over a white picture; the slider ends at [maxOverlayTranslucency].
  static const defaultOverlayTranslucency = 40, maxOverlayTranslucency = 80;

  /// The stored value; anything unknown is the default.
  static int parseOverlayTranslucency(String? v) =>
      (int.tryParse(v ?? '') ?? defaultOverlayTranslucency).clamp(
        0,
        maxOverlayTranslucency,
      );

  Future<void> setOverlayTranslucency(int percent) async {
    overlayTranslucency.value = percent;
    setAppSetting(
      dir: await _dir(),
      key: settingOverlayTranslucency,
      value: '$percent',
    );
  }

  /// Phones' one-hand use (Settings → Appearance → One-hand use; Reach in theme.dart): the left hand, the search at
  /// the bottom. This device only, not synced: the hand goes with the phone, and only phones use it.
  final reach = ValueNotifier((leftHand: false, searchBottom: false));
  static const settingLeftHand = 'left_hand',
      settingSearchBottom = 'search_bottom';

  Future<void> setReach({
    required bool leftHand,
    required bool searchBottom,
  }) async {
    reach.value = (leftHand: leftHand, searchBottom: searchBottom);
    final dir = await _dir();
    setAppSetting(dir: dir, key: settingLeftHand, value: '$leftHand');
    setAppSetting(dir: dir, key: settingSearchBottom, value: '$searchBottom');
  }

  /// Trailers on a page or Home's spotlight start with sound (trailer.dart TrailerControls): off until the user
  /// unmutes one, then on until they mute one again, as in the streaming apps. This device only, not synced: one
  /// device may sit in a living room, another on a train. The trailers' mute button is its only switch.
  final trailerSound = ValueNotifier(false);
  static const settingTrailerSound = 'trailer_sound';

  Future<void> setTrailerSound(bool on) async {
    trailerSound.value = on;
    setAppSetting(dir: await _dir(), key: settingTrailerSound, value: '$on');
  }

  /// macOS: whether closing keeps gerdTV in the menu bar (Settings → Playback; app-wide).
  bool menuBar = true;

  Future<void> setMenuBar(bool on) async {
    setAppSetting(
      dir: await _dir(),
      key: settingMenuBar,
      value: on ? 'on' : 'off',
    );
    menuBar = on;
    await _applyMenuBar();
    await _applyTray();
  }

  /// Linux: the tray with the menu bar mode (platform/tray.dart); its Play/Pause and Stop act as the Mac menu's.
  Future<void> _applyTray() async {
    if (!Platform.isLinux) return;
    await applyTray(
      menuBar,
      labels: menuBarLabels(systemL10n()),
      png: await renderLogoPng(logo, 64),
      onAction: (a) => platform.onMenuBar?.call(a),
    );
  }

  /// Plays an item by its key in the player (main.dart's openKey: reminders, the Mac's menu bar channels).
  Future<void> Function(String key)? openKey;

  /// A gerdtv://play link from a browser or another app (devices.dart hands over every gerdtv:// link that isn't a
  /// pairing one): plays its channel by key, or the best live search hit for its name, in the open profile. True
  /// when [raw] is such a link, matched or not; a name nothing matches only leaves a line in the diagnostics log.
  bool openPlayLink(String raw) {
    final link = playParseLink(link: raw);
    if (link == null) return false;
    startedByLink = true;
    if (_playLink == null) addListener(_playWaitingLink);
    _playLink = link;
    _playWaitingLink();
    return true;
  }

  /// A play link that came before a profile was open (a cold start, the profile chooser): played once one is (the
  /// newest link wins). Debugging a link that never plays: no profile got opened, or nothing matched (Diagnostics).
  PlayLink? _playLink;

  /// A play link came (Shell's Start with the last channel then leaves the player to it: no second player on top).
  bool startedByLink = false;

  void _playWaitingLink() {
    final link = _playLink;
    final lib = library;
    if (link == null || lib == null) return;
    _playLink = null;
    removeListener(_playWaitingLink);
    unawaited(() async {
      final key =
          link.id ??
          (await lib.search(
            seq: BigInt.zero,
            query: link.channel!,
            kinds: const [ItemKind.live],
            limit: 1,
            offset: 0,
          )).hits.firstOrNull?.key;
      if (key == null) return Diagnostics.log('play link: no channel matched');
      await openKey?.call(key);
    }());
  }

  Timer? _menuBarTimer;

  /// macOS: the menu bar mode with the menu's channels (favourites, then recently watched, with what's on). Sent again
  /// when favourites or playback change, so the menu follows them.
  Future<void> _applyMenuBar() async {
    // defaultTargetPlatform, not Platform: a test can stand in for the Mac.
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    final lib = library;
    var channels = const <MenuBarChannel>[];
    if (menuBar && lib != null) {
      final picks = menuBarPicks(
        await lib.favourites(
          kinds: const [ItemKind.live],
          sort: ListSort.provider.value,
        ),
        await lib.recentChannels(limit: menuBarMax),
      );
      final nn = picks.isEmpty
          ? const <NowNext>[]
          : await lib.nowNext(keys: [for (final c in picks) c.key]);
      channels = [
        for (final (i, c) in picks.indexed)
          (key: c.key, title: c.label, subtitle: nn[i].now?.title ?? ''),
      ];
      // Sent again when the first listed programme ends, so what's on doesn't go stale until the next change. Set
      // after the reads above: of two overlapping calls the later one's timer stays, and none is left behind.
      final wait = menuBarRefreshIn(nn, DateTime.now());
      _menuBarTimer?.cancel();
      _menuBarTimer = wait == null
          ? null
          : Timer(wait, () => unawaited(_applyMenuBar()));
    } else {
      _menuBarTimer?.cancel(); // the mode is off or no profile is open
    }
    await applyMenuBar(menuBar, channels: channels);
  }

  /// Reads the app-wide look from app.json: the logo, the theme, the banner's translucency, the menu bar mode (and this
  /// device's one-hand use and trailer sound, which don't travel). At
  /// the start, and again after a sync brought newer ones (they travel, core library.rs SYNCED_APP_SETTINGS).
  void _loadLook(String dir) {
    logo = parseAppLogo(appSetting(dir: dir, key: settingAppLogo));
    theme.value = ThemePrefs.parse(
      mode: appSetting(dir: dir, key: settingThemeMode),
      accent: appSetting(dir: dir, key: settingThemeAccent),
      tinted: appSetting(dir: dir, key: settingThemeTinted),
      black: appSetting(dir: dir, key: settingThemeBlack),
      sections: appSetting(dir: dir, key: settingThemeSections),
    );
    overlayTranslucency.value = parseOverlayTranslucency(
      appSetting(dir: dir, key: settingOverlayTranslucency),
    );
    menuBar = menuBarOn(appSetting(dir: dir, key: settingMenuBar));
    reach.value = (
      leftHand: appSetting(dir: dir, key: settingLeftHand) == 'true',
      searchBottom: appSetting(dir: dir, key: settingSearchBottom) == 'true',
    );
    trailerSound.value =
        appSetting(dir: dir, key: settingTrailerSound) == 'true';
  }

  /// Opens the first profile whose secrets are readable; otherwise asks for setup.
  Future<void> start() async {
    final dir = await _dir();
    runningPlayers; // captured now, before Settings can change them
    _loadLook(dir);
    unawaited(_applyMenuBar());
    unawaited(_applyTray());
    platform.onMenuBar = (action) async {
      if (action == 'stop') return stopPlayback();
      if (action.startsWith('play:')) return openKey?.call(action.substring(5));
      switch (action) {
        case 'settings':
          showSettings?.call();
        // Search everything, unless it is open already.
        case 'find' when library != null && typeSearch == null:
          await remote.handle('{"c":"search","q":""}');
        case 'find':
          break;
        // The Mac's Playback menu does what the remote's buttons do.
        case 'back10' || 'fwd10' || 'prev' || 'next':
          await remote.handle('{"c":"$action"}');
        default:
          await userPause(player.state.playing);
      }
    };
    // The launcher icons of Android and iOS stay switched; the Dock and window icons are set again on every start.
    if (Platform.isMacOS || Platform.isLinux) unawaited(platform.setLogo(logo));
    // Installed before the icon was remembered: it shows the logo chosen then. Else a logo that came while the icon
    // couldn't switch (the app closed in the background) switches now.
    if (appSetting(dir: dir, key: settingLogoIcon) == null) {
      setAppSetting(dir: dir, key: settingLogoIcon, value: logo.name);
    }
    unawaited(_matchIcon());
    // The window exists once the first frame is drawn.
    if (VideoWindow.supported) {
      unawaited(
        WidgetsBinding.instance.endOfFrame.then(
          (_) => videoWindow.restoreBrowse(),
        ),
      );
    }
    profiles = await listProfiles(dir: dir);
    await _foldDuplicates(dir);
    await _openOrChoose();
    unawaited(
      devices.init(),
    ); // remembered devices, a pairing link from the camera
    updater.startAuto(); // release builds: a check in 5 s, then hourly and on resume
  }

  /// Self-heal at start: profiles of one provider account under several ids (made before a sync matched accounts)
  /// become one (core library.rs fold_duplicates: the smaller id, both databases' user data), their secrets moved
  /// over ([moveSecrets]). A failure never stops the start: it is logged, and the next start tries again.
  Future<void> _foldDuplicates(String dir) async {
    if (profiles.length < 2) return;
    try {
      // All at once: each keychain read waits on its own.
      final read = await Future.wait([
        for (final p in profiles) secrets.read(p.id),
      ]);
      final logins = {for (final (i, p) in profiles.indexed) p.id: ?read[i]};
      final folded = await foldDuplicates(dir: dir, logins: logins);
      for (final f in folded) {
        await moveSecrets(f.from, f.into, newest: f.newest);
      }
      if (folded.isNotEmpty) profiles = await listProfiles(dir: dir);
    } catch (e) {
      debugPrint('start: duplicate profiles not folded: $e');
    }
  }

  /// Moves the secrets of a profile folded into another of its account (a sync, or the self-heal at start; core
  /// library.rs fold_profile): its login where [into] has none, or always when [newest] ([from] gave the settings
  /// [into] now has, so its login, maybe with a changed password, goes with them; else the fold opens with a refused
  /// one); its linked services per service as a sync merges them (core pairing.rs merge_services): the later change
  /// wins, token and time together, an unlink too, and where neither has a time a token only fills a gap. Then
  /// [from]'s are deleted ([deleteSecrets]), and the last-used and always-open choices follow.
  Future<void> moveSecrets(
    String from,
    String into, {
    bool newest = false,
  }) async {
    final login = await secrets.read(from);
    if (login != null && (newest || await secrets.read(into) == null)) {
      await secrets.write(into, login);
    }
    final dir = await _dir();
    for (final service in Devices.serviceNames) {
      final (fromKey, intoKey) = (
        Devices.serviceUpdatedAt(from, service),
        Devices.serviceUpdatedAt(into, service),
      );
      final fromAt = int.tryParse(appSetting(dir: dir, key: fromKey) ?? '');
      final intoAt = int.tryParse(appSetting(dir: dir, key: intoKey) ?? '');
      final token = await secrets.readService(from, service);
      final mine = await secrets.readService(into, service);
      final take = fromAt != null || intoAt != null
          ? (fromAt ?? 0) > (intoAt ?? 0)
          : token != null && mine == null;
      if (!take) continue;
      // Only an existing token is deleted (the Linux keyring rule, [removeProfile]).
      if (token != mine && (token != null || mine != null)) {
        await secrets.writeService(into, service, token);
      }
      // After the write: outside a sync, a write here stamps "now" (Devices.init); the moved time replaces it.
      if (fromAt != null) {
        setAppSetting(dir: dir, key: intoKey, value: '$fromAt');
      }
    }
    await deleteSecrets(from);
    for (final key in [settingLastProfile, settingAlwaysProfile]) {
      if (appSetting(dir: dir, key: key) == from) {
        setAppSetting(dir: dir, key: key, value: into);
      }
    }
  }

  /// Deletes a profile's login and linked services' tokens; only the ones that exist (deleting a key that was never
  /// written crashed the app on Linux: libsecret, flutter_secure_storage_linux 3.0.3, see [removeProfile]). Then its
  /// services' change times ([_clearServiceTimes]).
  Future<void> deleteSecrets(String id) async {
    if (await secrets.read(id) != null) await secrets.delete(id);
    for (final service in Devices.serviceNames) {
      if (await secrets.readService(id, service) != null) {
        await secrets.writeService(id, service, null);
      }
    }
    await _clearServiceTimes(id);
  }

  /// Clears a gone profile's `service_at.<id>.*` in app.json, after its tokens were deleted (outside a sync each
  /// delete stamps a time, Devices.init). "" reads as no time (Devices.local); app.json has no delete.
  Future<void> _clearServiceTimes(String id) async {
    final dir = await _dir();
    for (final service in Devices.serviceNames) {
      final key = Devices.serviceUpdatedAt(id, service);
      if (appSetting(dir: dir, key: key) != null) {
        setAppSetting(dir: dir, key: key, value: '');
      }
    }
  }

  /// One profile, or the one set to open always: open it. Several: the picker. None that opens: setup.
  Future<void> _openOrChoose() async {
    final dir = await _dir();
    final always = appSetting(dir: dir, key: settingAlwaysProfile);
    final pinned = profiles.where((p) => p.id == always).firstOrNull;
    if (pinned != null && await openProfile(pinned)) return;
    if (profiles.length > 1) {
      final last = appSetting(dir: dir, key: settingLastProfile);
      // The last one first: usually the one wanted.
      profiles = [
        ...profiles.where((p) => p.id == last),
        ...profiles.where((p) => p.id != last),
      ];
      state = SessionState.choosing;
      notifyListeners();
      return;
    }
    for (final p in profiles) {
      if (await openProfile(p)) return;
    }
    state = SessionState.needsSetup;
    notifyListeners();
  }

  /// Opens [p] (at start, from the picker, or switching in Settings): its cached catalogue at once, then a sync in
  /// the background. [always]: open it without asking from now on (true) or ask again (false). False when its
  /// secrets are missing (e.g. a new device with the profile list restored) or its database can't open. [resync]: the
  /// login or provider may have changed, so the catalogue loads again however fresh it is.
  Future<bool> openProfile(
    ProfileInfo p, {
    bool? always,
    bool resync = false,
  }) async {
    final s = await secrets.read(p.id);
    final noSecrets =
        p.source == SourceKind.m3UFile || p.source == SourceKind.none;
    if (s == null && !noSecrets) return false;
    if (library != null) await stopPlayback();
    if (!await _open(p, s ?? const [])) return false;
    final dir = await _dir();
    setAppSetting(dir: dir, key: settingLastProfile, value: p.id);
    if (always != null) {
      setAppSetting(
        dir: dir,
        key: settingAlwaysProfile,
        value: always ? p.id : '',
      );
    }
    generation++;
    notifyListeners(); // Home compares the generation: with a fresh catalogue no sync tells it
    // Cache first, then refresh in the background.
    unawaited(resync ? sync() : _freshen());
    return true;
  }

  /// Changes what the open profile's provider sees as the player ("" = the default). Reopens the profile, because its
  /// connections carry the old one, which ends what plays.
  Future<void> setUserAgent(String value) async {
    final p = profile!;
    final saved = await saveProfile(
      dir: await _dir(),
      profile: ProfileInfo(
        id: p.id,
        name: p.name,
        source: p.source,
        server: p.server,
        userAgent: value,
        maxConnections: p.maxConnections,
      ),
    );
    profiles = [for (final q in profiles) q.id == saved.id ? saved : q];
    await openProfile(saved);
  }

  /// Replaces the open profile's provider login (Settings → Streaming → Edit) only once the new one works: tested first
  /// (nothing stored), then saved with its secrets and the profile reopened, which syncs the new catalogue; the user
  /// data stays, it lives in the same profile database. Returns why it failed, or null; on failure the old login is
  /// untouched and keeps working.
  Future<String?> updateProfile(
    ProfileInfo info,
    List<String> newSecrets,
  ) async {
    try {
      await checkLogin(profile: info, secrets: newSecrets);
    } catch (e) {
      return '$e';
    }
    final saved = await saveProfile(dir: await _dir(), profile: info);
    await secrets.write(saved.id, newSecrets);
    profiles = [for (final q in profiles) q.id == saved.id ? saved : q];
    await openProfile(saved, resync: true);
    return null;
  }

  /// Whether the open profile has a provider (setup can be skipped: Settings works, the browse sections stay hidden
  /// until one is added).
  bool get hasProvider => profile != null && profile!.source != SourceKind.none;

  /// Setup's Skip: a profile without a provider, named [name], so all of Settings works (keys, look, Premiumize, a
  /// profile from another device) before any provider is entered; Settings → Streaming adds one later (the edit form).
  Future<void> skipSetup(String name) async {
    final dir = await _dir();
    final saved = await saveProfile(
      dir: dir,
      profile: ProfileInfo(
        id: '',
        name: name,
        source: SourceKind.none,
        server: '',
        userAgent: '',
      ),
    );
    profiles = [...profiles, saved];
    setAppSetting(dir: dir, key: settingLastProfile, value: saved.id);
    await _open(saved, const []);
  }

  /// The languages the user speaks, for the core's language ranking (core lang.rs: titles in others sink in Newest,
  /// Top rated, Recently added): the device's languages plus English, which most catalogues carry.
  static List<String> preferredLanguages() => {
    for (final l in PlatformDispatcher.instance.locales) l.languageCode,
    'en',
  }.toList();

  /// Whether [p] opens without asking.
  bool opensAlways(ProfileInfo p) =>
      appDir != null &&
      appSetting(dir: appDir!, key: settingAlwaysProfile) == p.id;

  Future<bool> _open(ProfileInfo p, List<String> s) async {
    try {
      // The first screen waits for the database, and only a moment for the keys ([_keysSoon]); the diagnostics log gets
      // how long each took (Settings → About → Diagnostics).
      final clock = Stopwatch()..start();
      final keys = _readKeys(p)..ignore(); // [_loadKeys] logs a failed read; nobody hears it when the database fails
      final lib = await Library.open(
        dir: await _dir(),
        profileId: p.id,
        secrets: s,
      );
      lib.setPreferredLanguages(languages: preferredLanguages());
      final dbMs = clock.elapsedMilliseconds;
      _adopt(lib, p, keys: keys);
      unawaited(
        keysRead.then(
          (_) => Diagnostics.log(
            'start: database $dbMs ms, keys ${clock.elapsedMilliseconds - dbMs} ms more',
          ),
        ),
      );
      await _keysSoon();
      state = SessionState.ready;
      notifyListeners();
      _startServices(lib);
      return true;
    } catch (e) {
      syncError = '$e';
      return false;
    }
  }

  /// Makes [p] the open profile (opened or just added): its library, its linked services' keys (the last profile's
  /// must not stay: they'd scrobble to the wrong account) and no channels to zap back to.
  void _adopt(Library lib, ProfileInfo p, {Future<List<List<String?>>>? keys}) {
    library = lib;
    profile = p;
    zapList = const [];
    lastChannel = _channel = null;
    premiumizeToken = premiumizeApp = null;
    final read = keys ?? _readKeys(p);
    tracking.load(p.id, read.then((k) => k[1]));
    _keys = _loadKeys(lib, read);
  }

  /// Done once the open profile's and the app's keys are known (null then means none is stored). The first screen
  /// doesn't wait for the keychain, which is slow on some devices: whoever needs a key right at the start, or stores
  /// one, waits here first (for the newest read, when another profile opens meanwhile). Never fails.
  Future<void> get keysRead async {
    Future<void> read;
    do {
      await (read = _keys);
    } while (!identical(read, _keys));
  }

  Future<void> _keys = Future.value();

  /// [tmdbKey], once it is known.
  Future<String?> tmdbKeyRead() async {
    await keysRead;
    return tmdbKey;
  }

  Future<void> _loadKeys(Library lib, Future<List<List<String?>>> keys) async {
    final List<String?> read;
    try {
      read = (await keys).first;
    } catch (e) {
      Diagnostics.log('start: keys not read: $e');
      return;
    }
    if (!identical(lib, library)) return; // another profile opened meanwhile
    premiumizeToken = read[0];
    premiumizeApp = read[1];
    tmdbKey = read[2];
    subtitlesKey = read[3];
    _subtitlesLogin = read[4];
    footballDataToken = read[5];
  }

  /// Waits for the keys as long as nobody notices (mostly they are there with the database), so that what needs one
  /// doesn't join the first screen a moment later; slower ones show when they come.
  Future<void> _keysSoon() async {
    final keys = _keys;
    var late = false;
    await keys.timeout(
      const Duration(milliseconds: 100),
      onTimeout: () => late = true,
    );
    if (!late) return;
    unawaited(
      keys.then((_) {
        if (identical(keys, _keys)) notifyListeners();
      }),
    );
  }

  /// [p]'s and the app's keys, and its tracking services'; only read, so a profile that then can't open changes
  /// nothing. The keychain answers each read separately (slow on some devices): all at once, and at a
  /// start while the database opens.
  Future<List<List<String?>>> _readKeys(ProfileInfo p) => Future.wait([
    Future.wait([
      secrets.readService(p.id, 'premiumize'),
      secrets.readService(p.id, 'premiumize-app'),
      secrets.readService(_appSecrets, 'tmdb'),
      secrets.readService(_appSecrets, 'opensubtitles'),
      secrets.readService(_appSecrets, 'opensubtitles-login'),
      secrets.readService(_appSecrets, 'football-data'),
    ]),
    tracking.read(p.id),
  ]);

  /// What runs in the background for the open profile, once it is ready (opened or just added: a first session
  /// without it never started its recordings).
  void _startServices(Library lib) {
    unawaited(
      devices.refresh(),
    ); // a sync from another device now answers with this profile
    if (canRecord) recordings.startTimer();
    downloads.start();
    follows.start();
    unawaited(applySeriesRules());
    unawaited(
      reminders?.watchLinux(lib),
    ); // Linux shows reminders itself while the app runs
  }

  /// Saves a new profile and its secrets, opens it and runs the first sync. Returns an error message or null.
  /// A failed first sync (wrong login, unreachable server) removes the profile again, so the form can be retried:
  /// discarded, not deleted, as it never reached another device and a removal mark would remove its account there.
  Future<String?> addProfile(
    ProfileInfo info,
    List<String> profileSecrets,
  ) async {
    final dir = await _dir();
    final saved = await saveProfile(dir: dir, profile: info);
    await secrets.write(saved.id, profileSecrets);
    final lib = await Library.open(
      dir: dir,
      profileId: saved.id,
      secrets: profileSecrets,
    );
    lib.setPreferredLanguages(languages: preferredLanguages());
    try {
      lastSync = await lib.sync_();
    } catch (e) {
      await discardProfile(dir: dir, id: saved.id);
      await secrets.delete(saved.id);
      return '$e';
    }
    if (library != null) await stopPlayback(); // added from Settings: the old profile's stream ends
    _adopt(lib, saved);
    await _keysSoon();
    profiles = [...profiles, saved];
    setAppSetting(dir: dir, key: settingLastProfile, value: saved.id);
    syncError = null;
    generation++;
    state = SessionState.ready;
    notifyListeners();
    _startServices(lib);
    // Pluto TV and then the first guide load while the user starts browsing.
    unawaited(_syncPluto(lib).then((_) => refreshGuide()));
    return null;
  }

  /// The catalogue again only when the last sync is over 6 h old (core library.rs sync_due), so reopening the app
  /// doesn't load it each time; the guide and the watched marks have their own age checks.
  Future<void> _freshen() async {
    final lib = library;
    if (lib == null) return;
    if (lib.syncDue()) return sync();
    await refreshGuide();
    await importWatched();
  }

  Future<void> sync() async {
    final lib = library;
    if (lib == null || syncing || profile?.source == SourceKind.none) return;
    syncing = true;
    syncError = null;
    notifyListeners();
    try {
      lastSync = await lib.sync_();
      generation++;
    } catch (e) {
      syncError = '$e';
    } finally {
      syncing = false;
      notifyListeners();
    }
    await _syncPluto(lib);
    await refreshGuide();
    await importWatched();
  }

  /// Pluto TV's channels (free TV, gerdtv_core::free), after a provider sync: never failing it (Pluto unreachable keeps
  /// the previous channels), and before the guide refresh, so Pluto's guide (added with its first channels) comes in
  /// the same round.
  Future<void> _syncPluto(Library lib) async {
    try {
      await lib.syncPluto();
      generation++;
      notifyListeners();
    } catch (e) {
      debugPrint('Pluto TV: $e');
    }
  }

  /// Refreshes the guide sources that are missing or too old (12 h; 6 h for a few; or all, always, with [force]: "Refresh now").
  /// Failures are kept per source (Settings → Guide shows them); the previous guide stays meanwhile.
  Future<void> refreshGuide({bool force = false}) async {
    final lib = library;
    _guideTimer ??= Timer.periodic(
      const Duration(hours: 1),
      // An app left open for days keeps its catalogue fresh too.
      (_) => unawaited(library?.syncDue() ?? false ? sync() : refreshGuide()),
    );
    // No provider: no channels, so no guide to match.
    if (lib == null || profile?.source == SourceKind.none) return;
    if (guideRefreshing) {
      // A source added meanwhile isn't in the running refresh: once more afterwards, else it waits up to 12 h.
      _guideAgain |= force;
      return;
    }
    if (!force && !await lib.guideDue()) return;
    guideRefreshing = true;
    notifyListeners();
    try {
      await lib.refreshGuide(daysAhead: guideDaysAhead, force: force);
      guideGeneration++;
      unawaited(applySeriesRules()); // the new guide's programmes of each rule
    } catch (e) {
      debugPrint(
        'guide refresh: $e',
      ); // a database error; download errors are recorded per source instead
    } finally {
      guideRefreshing = false;
      notifyListeners();
    }
    if (_guideAgain) {
      _guideAgain = false;
      await refreshGuide(force: true);
    }
  }

  /// Removes the current profile, its database and its secrets (the UI confirms first). The core keeps a removal
  /// mark, so the removal reaches the other devices with the next sync instead of that sync bringing it back.
  Future<void> removeProfile() async {
    final p = profile;
    if (p == null) return;
    if (library != null) await stopPlayback();
    await keysRead; // what is stored decides what is deleted
    if (profile?.id != p.id) return; // another one opened meanwhile
    final (hadPremiumize, hadApp) = (
      premiumizeToken != null,
      premiumizeApp != null,
    );
    // Closed first: every secret deleted below fires Secrets.onChange, which refreshes what a sync answers with and
    // starts an auto-sync; with the profile still open, that sync sent the profile being removed.
    library = null;
    profile = null;
    premiumizeToken = null;
    premiumizeApp = null;
    await deleteProfile(dir: await _dir(), id: p.id);
    // A profile without provider never had a login stored: deleting it would hit the Linux keyring crash below.
    if (p.source != SourceKind.none) await secrets.delete(p.id);
    // Only the links that exist: deleting a key that was never written crashed the app on Linux (libsecret,
    // flutter_secure_storage_linux 3.0.3), seen in the journey's "remove" step.
    if (hadPremiumize) await secrets.writeService(p.id, 'premiumize', null);
    if (hadApp) await secrets.writeService(p.id, 'premiumize-app', null);
    await tracking.forget();
    await _clearServiceTimes(
      p.id,
    ); // after the deletes above, which stamped times
    profiles = [...profiles.where((o) => o.id != p.id)];
    await _openOrChoose(); // another profile, the picker, or setup when it was the last
  }

  /// Raised on every playback start and at [stopPlayback]: a start that awaited something checks whether a newer
  /// start or stop overtook it, so an older stream never opens over the newer one.
  int _playSeq = 0;

  /// Plays an item through the watchdog. Live channels use the URL form that worked last time; movies and episodes
  /// continue where they were left. [finished]: the one playing until now was left in its credits for this one, so it
  /// counts as watched. [auto]: started by next-episode autoplay, which must not reset [stillWatching].
  Future<void> play(
    ItemInfo item, {
    bool finished = false,
    bool auto = false,
  }) async {
    final lib = library;
    if (lib == null) return;
    if (nowPlaying.value?.key == item.key) {
      return; // reopening the player for the running stream: keep it going
    }
    final seq = ++_playSeq;
    final clock = Stopwatch()..start();
    if (!auto) _startStillWatching(lib);
    _endRunning(finished: finished);
    _startProgressTimer();
    if (item.kind == ItemKind.live && item.key != _channel?.key) {
      lastChannel = _channel;
      _channel = item;
    }
    unawaited(
      _written(lib.touchRecent(key: item.key), (_) => recentsChanged.value++),
    );
    nowPlaying.value = item;
    _playingKey = item.key;
    _loadPicture();
    await _start(item, lib, seq);
    if (seq != _playSeq) return;
    unawaited(_logStart(item.kind, clock, seq));
    _track('start', item: item);
    unawaited(_matchFrameRate(item));
  }

  /// How long the start took until the position moved, for the diagnostics log: a slow zap on a device then says so.
  Future<void> _logStart(ItemKind kind, Stopwatch clock, int seq) async {
    final from = player.state.position;
    try {
      await player.stream.position.firstWhere((p) => p != from);
    } on StateError {
      return; // the player went first
    }
    if (seq != _playSeq) return;
    Diagnostics.log(
      'start: ${kind.name} moves after ${clock.elapsedMilliseconds} ms '
      'in ${onAvPlayer.value ? 'AVPlayer' : 'mpv'}',
    );
  }

  /// What ends with the title playing until now, at every start of another one and at Stop: its place is saved, the
  /// tracking services hear of it, and its next episode and skip times go (a catch-up programme started over an
  /// episode showed that one's Skip intro). [finished]: it counts as played to its end.
  void _endRunning({bool finished = false}) {
    nextUp.cancel();
    _saveProgress(ended: finished);
    segments = _segmentsOf = null;
    _offered = false;
    _track('stop', ended: finished);
    _toldFinished = false;
  }

  /// Trakt and Simkl for the open profile (services/tracking.dart).
  late final tracking = Tracking(secrets);

  /// Tells Trakt and Simkl what the running movie or episode does ([action]: start, pause, stop), with how far it
  /// got; nothing for anything else.
  /// [ended]: it counts as played to its end.
  void _track(String action, {ItemInfo? item, bool ended = false}) {
    final it = item ?? nowPlaying.value;
    final lib = library;
    if (it == null || lib == null || _toldFinished) return;
    final duration = player.state.duration.inSeconds;
    final position = ended ? duration : player.state.position.inSeconds;
    unawaited(tracking.scrobble(lib, it.key, action, position, duration));
  }

  /// The services know the running title was finished ([_saveProgress] told them at its credits): nothing more until
  /// the next start, or a pause in the credits would open it there again.
  bool _toldFinished = false;

  /// A pause or resume by the user (the player's button or Space, the macOS menu bar): the watchdog's own pause,
  /// and the tracking services hear of it.
  Future<void> userPause(bool pause) async {
    userPaused.value = pause;
    // Save right away on pause so closing or killing the app while paused doesn't lose up to 10 s since the last tick.
    if (pause) _saveProgress();
    _track(pause ? 'pause' : 'start');
    if (onAvPlayer.value) {
      // AVPlayer has no watchdog here: the core keeps its provider connection alive while paused.
      pause ? await player.pause() : await player.play();
    } else {
      pause ? await adapter.pause() : await adapter.resume();
    }
  }

  /// The user's own TMDB key (app-wide, not per provider), null when none is set: movie and series pages then show
  /// the panel's facts only.
  String? tmdbKey;

  Future<void> setTmdbKey(String? key) async {
    await keysRead; // or the old one, still being read, came back over it (the other setters too)
    final k = key?.trim();
    await secrets.writeService(
      _appSecrets,
      'tmdb',
      k == null || k.isEmpty ? null : k,
    );
    tmdbKey = k == null || k.isEmpty ? null : k;
    devices.keysChanged();
    notifyListeners();
  }

  /// The user's own football-data.org token (app-wide, free plan): the Sport page then also lists the big European
  /// leagues' fixtures; null: OpenLigaDB's German leagues only (core: fixtures.rs).
  String? footballDataToken;

  Future<void> setFootballDataToken(String? token) async {
    await keysRead;
    final t = token?.trim();
    final value = t == null || t.isEmpty ? null : t;
    // Nothing saved and nothing to save: no delete (libsecret crashes deleting a key never written, see removeProfile).
    if (value == null && footballDataToken == null) return;
    await secrets.writeService(_appSecrets, 'football-data', value);
    footballDataToken = value;
    devices.keysChanged();
    notifyListeners();
  }

  /// OpenSubtitles (app-wide, the user's own): the API key, and optionally a login for the account's download quota
  /// (without one, a free key allows 5 a day). The login's token is kept for this run only: logging in is
  /// rate-limited (core: opensubtitles.rs).
  String? subtitlesKey;
  String? _subtitlesLogin; // JSON [username, password]
  SubsLogin? _subtitlesSession; // the login's token and host, for this run

  bool get hasSubtitlesLogin => _subtitlesLogin != null;

  Future<void> setSubtitlesKey(String? key) async {
    await keysRead;
    final k = key?.trim();
    subtitlesKey = k == null || k.isEmpty ? null : k;
    await secrets.writeService(_appSecrets, 'opensubtitles', subtitlesKey);
    devices.keysChanged();
    notifyListeners();
  }

  /// Checks the login with OpenSubtitles first (throws its reason); null removes it.
  Future<void> setSubtitlesLogin(String? user, String? password) async {
    await keysRead;
    _subtitlesSession = null;
    if (user == null || user.trim().isEmpty) {
      _subtitlesLogin = null;
    } else {
      _subtitlesSession = await subsLogin(
        key: subtitlesKey ?? '',
        username: user.trim(),
        password: password ?? '',
      );
      _subtitlesLogin = jsonEncode([user.trim(), password ?? '']);
    }
    await secrets.writeService(
      _appSecrets,
      'opensubtitles-login',
      _subtitlesLogin,
    );
    devices.keysChanged();
    notifyListeners();
  }

  /// A device sync stored new secrets or changed a profile (services/devices.dart): reloads what it touched. A device
  /// without a usable profile (first start, setup skipped) opens the profile that came; the open one is reopened when
  /// its login changed, else only its lists refresh (the user data was merged into its database). An open that fails
  /// throws its reason, so every caller reports it as a failed sync (the welcome and Devices screens, the pairing
  /// confirmation), never as "Synced"; else the welcome screen would just stay. [folded]: this device's ids of the
  /// account that gave way to [profile] (an open one closes, and [profile] opens instead); [removed]: profiles the other device
  /// removed later (the open one closes: another opens, the picker or setup). Either way the core already deleted
  /// that database, so it never stays open: what is written to it now is lost, and a failed open falls back to the
  /// start's choice (another profile, the picker or setup) before it throws.
  Future<void> afterDeviceSync({
    required bool keysChanged,
    required ProfileInfo? profile,
    required bool loginChanged,
    List<String> folded = const [],
    List<String> removed = const [],
    bool appSettings = false,
  }) async {
    if (appSettings) {
      // The other device's look (already in app.json, the core stored it): shown at once, the icon switched like
      // Settings → Appearance does, but only at the front ([_matchIcon]). The cast notice, the last/always profile
      // and the relay are read where used.
      final menuBarBefore = menuBar;
      _loadLook(await _dir());
      unawaited(_matchIcon());
      if (menuBar != menuBarBefore) unawaited(applyMenuBar(menuBar));
      notifyListeners();
    }
    if (keysChanged) {
      await keysRead;
      tmdbKey = await secrets.readService(_appSecrets, 'tmdb');
      subtitlesKey = await secrets.readService(_appSecrets, 'opensubtitles');
      _subtitlesLogin = await secrets.readService(
        _appSecrets,
        'opensubtitles-login',
      );
      footballDataToken = await secrets.readService(
        _appSecrets,
        'football-data',
      );
      _subtitlesSession = null; // a synced login logs in again at its first use
    }
    final openId = this.profile?.id;
    final gone =
        openId != null && (removed.contains(openId) || folded.contains(openId));
    if (gone) {
      if (library != null) await stopPlayback();
      library = null;
      this.profile = null;
    }
    // Any removal: the picker and the profile switcher must not offer a profile the core no longer lists.
    if (removed.isNotEmpty || profile != null) {
      profiles = await listProfiles(dir: await _dir());
    }
    if (gone && profile == null) return _openOrChoose();
    if (profile != null) {
      final saved =
          profiles.where((p) => p.id == profile.id).firstOrNull ?? profile;
      final open = this.profile;
      if (open == null || !hasProvider) {
        // A placeholder without provider (setup skipped) gives way to the profile that came: its linked services are
        // copied over where that one has none (before the open reads them), and only once it opened is the
        // placeholder removed (or every start would ask which profile to open); a failed open keeps it as it was.
        final placeholder = open != null && open.id != saved.id ? open : null;
        if (placeholder != null) await _copyServices(placeholder.id, saved.id);
        try {
          await _openSynced(
            saved,
          ); // throws when it can't: the placeholder stays as it was
        } catch (_) {
          // The open one is gone: nothing is open now, so the start's choice runs, then the sync reports why.
          if (gone) await _openOrChoose();
          rethrow;
        }
        if (placeholder != null) await _removePlaceholder(placeholder);
        return;
      }
      // The open profile changed on the other device (login, server, User-Agent …): reopen it with what is stored.
      if (open.id == saved.id && (loginChanged || open != saved)) {
        await _openSynced(saved);
        return;
      }
    }
    // The other device's watched marks and resume times came into the database: the tiles read them again. So do the
    // lists (the stars, My list, followed series).
    reloadWatched();
    for (final list in [_favourites, _watchlist, _notInterested, _following]) {
      list.reread();
    }
    generation++;
    notifyListeners();
    // A series watched on the other device: its episodes may be missing here until they are fetched.
    final lib = library;
    unawaited(
      lib
          ?.fetchShows()
          .then((_) => favouritesChanged.value++) // Continue watching again
          .catchError((Object e) {
            debugPrint('episodes of synced series: $e');
            return 0;
          }),
    );
  }

  /// Opens a profile a sync brought; throws why when it can't. Debugging: "no login here" means neither `login` nor
  /// `incoming_login` reached secure storage (Devices._store); else the library's error.
  Future<void> _openSynced(ProfileInfo p) async {
    // [_open] puts a failed open's reason into syncError, the shell's catalogue-sync message (with Retry). Only this
    // open's reason is taken from there; the shell keeps what it showed before, because the profile it shows is
    // still open.
    final before = syncError;
    syncError = null;
    // Its own sync owns syncError from now on.
    if (await openProfile(p, resync: true)) return;
    final why = syncError;
    syncError = before;
    throw why ??
        'no login here for ${p.name}: sync again from a device where it opens';
  }

  /// Copies a profile's linked services' tokens to [into], only where it has none.
  Future<void> _copyServices(String from, String into) async {
    for (final service in Devices.serviceNames) {
      final token = await secrets.readService(from, service);
      if (token != null && await secrets.readService(into, service) == null) {
        await secrets.writeService(into, service, token);
      }
    }
  }

  /// Removes a placeholder profile and its tokens (copied over by [_copyServices]); a placeholder never had a login.
  Future<void> _removePlaceholder(ProfileInfo placeholder) async {
    await deleteSecrets(placeholder.id);
    await deleteProfile(dir: await _dir(), id: placeholder.id);
    profiles = [...profiles.where((p) => p.id != placeholder.id)];
  }

  /// Subtitles for what plays (a movie or episode): in the preferred subtitle language, else the app's and English.
  Future<List<SubtitleInfo>> findSubtitles(String appLanguage) async {
    final lib = library, key = subtitlesKey, it = nowPlaying.value;
    if (lib == null || key == null || it == null) return const [];
    final wish = lib.setting(key: settingSubtitleLanguage);
    final languages = trackLanguages.containsKey(wish)
        ? wish!
        : {appLanguage, 'en'}.join(',');
    return subsSearch(
      library_: lib,
      key: key,
      login: await _subtitlesLoggedIn(key),
      itemKey: it.key,
      languages: languages,
    );
  }

  /// The login of this run, logged in at its first use (once: OpenSubtitles rate-limits logins); null without one.
  /// Its calls go to the host the login named (core: opensubtitles.rs).
  Future<SubsLogin?> _subtitlesLoggedIn(String key) async {
    if (_subtitlesSession == null && _subtitlesLogin != null) {
      final login = (jsonDecode(_subtitlesLogin!) as List).cast<String>();
      _subtitlesSession = await subsLogin(
        key: key,
        username: login[0],
        password: login[1],
      );
    }
    return _subtitlesSession;
  }

  /// Downloads a found subtitle and shows it in mpv (with the login's quota, when there is one).
  Future<void> loadSubtitle(SubtitleInfo s) async {
    final key = subtitlesKey;
    if (key == null) return;
    final path = await subsDownload(
      key: key,
      login: await _subtitlesLoggedIn(key),
      fileId: s.fileId,
      dir: '${(await getTemporaryDirectory()).path}/subtitles',
    );
    if (onAvPlayer.value) {
      // Apple's player takes no file of ours.
      final key = nowPlaying.value?.key;
      await continueInMpv();
      await _fileOpen();
      if (nowPlaying.value?.key != key) return; // another title meanwhile
    }
    // Added as a track of its own and selected; gone with the next start.
    await (_mpv.platform as NativePlayer).command(['sub-add', path, 'select']);
    if (nowPlaying.value case final it?) {
      await downloads.keepSubtitles(it.key, path);
    }
  }

  /// The owner of app-wide secrets in secure storage (profile secrets carry the profile's id there).
  static const _appSecrets = 'app';

  /// The open profile's Premiumize key or token (premiumize_screen.dart), null when not linked.
  String? premiumizeToken;

  /// The cloud as films and series (core pm_library: one listall), kept per token so the Premiumize page and Home's
  /// Continue watching share one answer; [fresh] (a pull) asks again. A failed answer is asked again next time.
  Future<PmLibrary> cloudLibrary({bool fresh = false}) {
    final token = premiumizeToken ?? '';
    if (fresh || _cloud == null || _cloudToken != token) {
      _cloudToken = token;
      // Future(): a library that can't answer (a test's fake) fails this future, not the caller's build.
      final asked = Future(() => library!.pmLibrary(token: token));
      _cloud = asked;
      asked.catchError((_) {
        // Forgotten, so the next caller asks again; unless a newer pull replaced it meanwhile.
        if (identical(_cloud, asked)) _cloud = null;
        return const PmLibrary(movies: [], shows: []);
      });
    }
    return _cloud!;
  }

  Future<PmLibrary>? _cloud;
  String? _cloudToken;

  /// The open profile's own Premiumize client id for the code login (premiumize.me/registerclient; none ships with
  /// gerdTV), null when none is set.
  String? premiumizeApp;

  /// Stores the own client id ('' or null forgets it; only a stored one is deleted, see removeProfile).
  Future<void> setPremiumizeApp(String? id) async {
    final p = profile;
    await keysRead;
    final v = id?.trim() ?? '';
    // Another one opened meanwhile: nothing of the first's reaches it.
    if (p == null || profile?.id != p.id) return;
    if (v.isEmpty && premiumizeApp == null) return;
    await secrets.writeService(p.id, 'premiumize-app', v.isEmpty ? null : v);
    premiumizeApp = v.isEmpty ? null : v;
    notifyListeners();
  }

  /// Links Premiumize with an API key or a device-login token, after Premiumize accepted it (throws its reason).
  Future<void> linkPremiumize(String? token) async {
    final p = profile;
    await keysRead;
    // Another one opened meanwhile: nothing of the first's reaches it.
    if (p == null || profile?.id != p.id) return;
    if (token != null) await pmCheck(token: token.trim());
    await secrets.writeService(p.id, 'premiumize', token?.trim());
    premiumizeToken = token?.trim();
    notifyListeners();
  }

  /// Plays a file by its own URL (a recording, a Mediathek film, a Premiumize cloud file): seekable. A cloud file and a
  /// Mediathek film keep where they got to under their keys and resume there (a recording keeps nothing); a
  /// Mediathek film's download plays instead of [url]. [subtitles]: a file's address, offered as one more track.
  /// [finished], [auto]: as in [play].
  Future<void> playUrl(
    ItemInfo item,
    String url, {
    String subtitles = '',
    bool finished = false,
    bool auto = false,
  }) async {
    final lib = library;
    if (lib == null || nowPlaying.value?.key == item.key) return;
    final seq = ++_playSeq;
    if (!auto) _startStillWatching(lib);
    _endRunning(finished: finished);
    _startProgressTimer(); // a cloud file keeps its place while it plays
    // Before the first wait, as in [play]: the player's page opens meanwhile and would start the item itself.
    nowPlaying.value = item;
    _playingKey = item.key;
    _loadPicture();
    await _useMpv();
    if (seq != _playSeq) return;
    final local = await downloads.localUrl(item.key);
    if (seq != _playSeq) return;
    _localKey = local == null ? null : item.key;
    _mpvPip(true);
    bufferRaisedTo.value = null;
    timeshiftWindow.value = 0;
    final choice = lib.bufferFor(key: item.key);
    final extraOptions = await _startOptions(lib, subtitles: local?.subtitles);
    if (seq != _playSeq) return;
    final resumeSecs = item.key.startsWith('recording:')
        ? null
        : await _resumeAt(lib, item);
    if (seq != _playSeq) return;
    await adapter.play(
      ({required hls}) => local?.url ?? url,
      live: false,
      preset: choice.preset,
      customSeconds: choice.seconds,
      adaptive: false,
      preferHls: false,
      extraOptions: extraOptions,
      start: switch (resumeSecs) {
        final secs? => Duration(seconds: secs),
        null => null,
      },
    );
    // Once the file is open, and not picked by itself ("auto"): mpv would show a file given at the start at once.
    if (subtitles.isEmpty || local != null || seq != _playSeq) return;
    unawaited(
      _fileOpen()
          .then((_) async {
            if (seq != _playSeq) return;
            await (_mpv.platform as NativePlayer).command([
              'sub-add',
              subtitles,
              'auto',
              'Deutsch',
              'de',
            ]);
          })
          .catchError((Object e) => debugPrint('subtitles: $e')),
    );
  }

  /// Done once mpv has the film open and takes a subtitle file: its length is known. The stream only tells changes, so
  /// a length known by now is read from the state.
  Future<void> _fileOpen() async {
    if (player.state.duration > Duration.zero) return;
    await player.stream.duration.firstWhere((d) => d > Duration.zero);
  }

  /// The next start of [item] begins at 0:00, not where it was left (Continue watching's menu).
  void startOver(ItemInfo item) {
    if (nowPlaying.value?.key == item.key) {
      // It runs on, e.g. in the bar; a new start for the services, also when they know it as finished.
      _toldFinished = false;
      unawaited(player.seek(Duration.zero).then((_) => _track('start')));
    } else {
      _startOver = item.key;
    }
  }

  String? _startOver;

  /// Where [item] stopped last time, once the save of a stop just before is written; null to [startOver].
  Future<int?> _resumeAt(Library lib, ItemInfo item) async {
    final over = _startOver == item.key;
    _startOver = null;
    final taken = _takeOver;
    _takeOver = null;
    if (taken?.key == item.key) return taken!.secs > 0 ? taken.secs : null;
    if (over) return null;
    await _saved;
    return lib.resumePosition(key: item.key);
  }

  /// mpv keeps `sub-files` across files, so the next start takes it out again: by command, as an empty value would be
  /// a file without a name, whose error the watchdog takes for the stream's.
  bool _subtitleFileSet = false;
  Future<List<MpvOption>> _subtitleFile(String? path) async {
    if (_subtitleFileSet) {
      _subtitleFileSet = false;
      await (_mpv.platform as NativePlayer).command([
        'change-list',
        'sub-files',
        'clr',
        '',
      ]);
    }
    if (path == null) return const [];
    _subtitleFileSet = true;
    return [MpvOption(name: 'sub-files', value: path)];
  }

  /// Everything mpv gets before each start besides the buffer: tracks, sound, the item's picture, deinterlacing.
  /// [subtitles]: a file kept with a download; mpv offers it as one more track.
  Future<List<MpvOption>> _startOptions(
    Library lib, {
    String? subtitles,
  }) async => [
    ...await _subtitleFile(subtitles),
    ..._trackOptions(lib),
    boostOption(lib.setting(key: settingVolumeBoost)),
    ...pictureAdjust.value.options,
    ...await _deinterlaceOptions(lib),
  ];

  /// The profile's audio and subtitle languages (an episode's series' own, when one was picked by hand) and night
  /// mode, set (or put back) before each start.
  List<MpvOption> _trackOptions(Library? lib) {
    delays = TrackDelays();
    secondSubtitleId = 'no';
    final wishes = _trackWishes(lib);
    return trackOptions(
      audio: wishes.audio,
      subtitle: wishes.subtitle,
      night: lib?.setting(key: settingNightMode) == '1',
      speech: lib?.setting(key: settingClearSpeech) == '1',
    );
  }

  /// The languages wanted for what plays: the series' remembered ones, else the profile's.
  ({String? audio, String? subtitle}) _trackWishes(Library? lib) {
    final item = nowPlaying.value;
    final series = item?.kind == ItemKind.episode
        ? lib?.setting(key: seriesTracksSetting(item!.category))?.split('|')
        : null;
    String? pick(int i, String key) =>
        series != null && series.length == 2 && series[i].isNotEmpty
        ? series[i]
        : lib?.setting(key: key);
    return (
      audio: pick(0, settingAudioLanguage),
      subtitle: pick(1, settingSubtitleLanguage),
    );
  }

  /// A sound setting changed in the player's panel: stored, and heard at once (the filters restart only mpv's audio
  /// chain, the stream goes on).
  Future<void> setSound(String key, String value) async {
    final lib = library;
    if (lib == null) return;
    lib.setSetting(key: key, value: value);
    final o = key == settingVolumeBoost
        ? boostOption(value)
        : MpvOption(
            name: 'af',
            value: audioFilters(
              night: lib.setting(key: settingNightMode) == '1',
              speech: lib.setting(key: settingClearSpeech) == '1',
            ),
          );
    await adapter.setProperty(o.name, o.value);
  }

  /// The tracks playing now, by id. mpv is asked: media_kit's state says "auto" until one is picked by hand.
  Future<({String audio, String subtitle})> playingTracks() async {
    if (onAvPlayer.value) {
      final t = player.state.track;
      return (audio: t.audio.id, subtitle: t.subtitle.id);
    }
    final mpv = _mpv.platform as NativePlayer;
    return (
      audio: await mpv.getProperty('aid'),
      subtitle: await mpv.getProperty('sid'),
    );
  }

  /// The second subtitle's track id, 'no' for none (mpv's secondary-sid).
  String secondSubtitleId = 'no';

  /// Shows [track] under the first subtitle (null: none) and remembers its language for the next films.
  Future<void> setSecondSubtitle(SubtitleTrack? track) async {
    library?.setSetting(
      key: settingSecondSubtitle,
      value: track?.language ?? '',
    );
    await _showSecondSubtitle(track?.id ?? 'no');
  }

  Future<void> _showSecondSubtitle(String id) {
    secondSubtitleId = id;
    return adapter.setProperty('secondary-sid', id);
  }

  /// The remembered second subtitle, once per start when the stream's tracks are known.
  Future<void> _pickSecondSubtitle(Tracks tracks) async {
    final language = library?.setting(key: settingSecondSubtitle) ?? '';
    if (language.isEmpty ||
        secondSubtitleId != 'no' ||
        onAvPlayer.value ||
        tracks.subtitle.length < 4) {
      return; // "auto", "no" and fewer than two real ones
    }
    final key = nowPlaying.value?.key;
    final first = (await playingTracks()).subtitle;
    // Switched meanwhile, or subtitles are off: then the second stays off too.
    if (key != nowPlaying.value?.key || first == 'no') return;
    final second = secondSubtitle(
      tracks.subtitle,
      language: language,
      first: first,
    );
    if (second != null) await _showSecondSubtitle(second.id);
  }

  /// The speed the running item starts with: its series' (episodes), else 1.
  double get _startSpeed {
    final item = nowPlaying.value;
    if (item?.kind != ItemKind.episode) return 1;
    final stored = double.tryParse(
      library?.setting(key: seriesSpeedSetting(item!.category)) ?? '',
    );
    return speeds.contains(stored) ? stored! : 1;
  }

  /// The player's speed choice; an episode's is kept for its series.
  Future<void> setSpeed(double rate) async {
    final item = nowPlaying.value;
    if (item?.kind == ItemKind.episode) {
      library?.setSetting(
        key: seriesSpeedSetting(item!.category),
        value: rate == 1 ? '' : '$rate',
      );
    }
    await player.setRate(rate);
  }

  /// A track picked by hand in an episode: its series keeps the language ([audio] or [subtitle], "off" for none)
  /// for its next episodes. Nothing for other items, or a track without a language.
  void rememberTrack({String? audio, String? subtitle}) {
    final item = nowPlaying.value;
    final lib = library;
    if (lib == null || item?.kind != ItemKind.episode) return;
    final key = seriesTracksSetting(item!.category);
    final was = (lib.setting(key: key) ?? '|').split('|');
    final now = [audio ?? was.first, subtitle ?? was.last];
    lib.setSetting(key: key, value: now.join('|'));
  }

  int _displayMode = 0;

  /// Android TV, when switched on: the display's refresh rate follows the stream, once mpv knows its frame rate.
  Future<void> _matchFrameRate(ItemInfo item) async {
    if (defaultTargetPlatform != TargetPlatform.android ||
        library?.setting(key: settingMatchFrameRate) != '1') {
      return;
    }
    final modes = await PlatformBridge.displayModes();
    if (modes.isEmpty) return;
    // Up to 30 s: a slow channel with a big buffer takes a while to its first frame.
    for (var i = 0; i < 60; i++) {
      if (nowPlaying.value?.key != item.key) return;
      final fps = adapter.fps;
      if (fps > 0 && player.state.position > Duration.zero) {
        final mode = displayModeFor(fps, modes, modes.first);
        if (mode != null) {
          _displayMode = mode.id;
          await platform.setDisplayMode(mode.id);
        }
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  /// Deinterlacing for the next start. Nothing is touched until it was on once; from then on, off restores the
  /// decoder the video controller chose (read before the first change).
  Future<List<MpvOption>> _deinterlaceOptions(Library? lib) async {
    final on = lib?.setting(key: settingDeinterlace) == '1';
    if (!on && _defaultHwdec == null) return const [];
    _defaultHwdec ??= await (mpvPlayer.platform as NativePlayer).getProperty(
      'hwdec',
    );
    return deinterlaceOptions(on: on, defaultHwdec: _defaultHwdec!);
  }

  String? _defaultHwdec;

  /// The running item's picture format (player/picture.dart), remembered per item.
  final pictureFormat = ValueNotifier(PictureFormat.fit);

  /// Its brightness, contrast and saturation (mpv only), remembered with the format.
  final pictureAdjust = ValueNotifier(PictureAdjust.none);

  /// Whose picture settings apply: the channel's or movie's own, an episode's are its series'.
  String? get _pictureKey => nowPlaying.value?.kind == ItemKind.episode
      ? nowPlaying.value!.category
      : _playingKey;

  void _loadPicture() {
    final key = _pictureKey ?? '';
    pictureFormat.value = PictureFormat.parse(
      library?.setting(key: PictureFormat.settingFor(key)),
    );
    pictureAdjust.value = PictureAdjust.parse(
      library?.setting(key: PictureAdjust.settingFor(key)),
    );
  }

  void setPictureFormat(PictureFormat f) {
    final key = _pictureKey;
    if (key == null) return;
    library?.setSetting(
      key: PictureFormat.settingFor(key),
      value: f == PictureFormat.fit ? '' : f.name,
    );
    pictureFormat.value = f;
  }

  Future<void> setPictureAdjust(PictureAdjust a) async {
    final key = _pictureKey;
    if (key == null) return;
    library?.setSetting(key: PictureAdjust.settingFor(key), value: a.stored);
    pictureAdjust.value = a;
    for (final o in a.options) {
      await adapter.setProperty(o.name, o.value);
    }
  }

  /// The delays of what plays, as the track sheet shows them.
  TrackDelays delays = TrackDelays();

  /// Audio or subtitles later (positive) or earlier, in milliseconds, for what plays now; the next start is at 0 again.
  Future<void> setDelay({int? audioMs, int? subtitleMs}) async {
    if (audioMs != null) {
      await adapter.setProperty('audio-delay', '${audioMs / 1000}');
    }
    if (subtitleMs != null) {
      await adapter.setProperty('sub-delay', '${subtitleMs / 1000}');
    }
  }

  /// A programme of a channel's archive as the player and the downloads know it.
  static ItemInfo catchupItem(ItemInfo channel, ProgrammeInfo p) => ItemInfo(
    key: 'catchup:${channel.key}:${p.start}',
    kind: ItemKind.movie,
    name: '${channel.label} · ${p.title}',
    category: channel.category,
    logo: channel.logo,
    number: channel.number,
    archiveDays: 0,
    group: '',
  );

  /// Plays a programme from the channel's catch-up archive, from its start (false when there is none: no archive,
  /// out of reach, or not Xtream Codes). It plays like a recording: seekable, no live timeshift; the channel's own
  /// buffer applies. The now-playing item is the programme on its channel.
  Future<bool> playCatchup(ItemInfo channel, ProgrammeInfo p) async {
    final lib = library;
    if (lib == null) return false;
    final item = catchupItem(channel, p);
    if (downloads.of(item.key) != null) {
      await play(item);
      return true;
    }
    final url = lib.catchupUrl(key: channel.key, start: p.start, stop: p.stop);
    if (url == null) return false;
    if (nowPlaying.value?.key == item.key) return true;
    final seq = ++_playSeq;
    _startStillWatching(lib);
    _endRunning();
    _startProgressTimer();
    await _useMpv();
    if (seq != _playSeq) return false;
    _mpvPip(true);
    nowPlaying.value = item;
    _playingKey = channel.key;
    _loadPicture();
    final choice = lib.bufferFor(key: channel.key);
    bufferRaisedTo.value = null;
    timeshiftWindow.value =
        0; // an archive plays like a recording: its own seek bar
    final extraOptions = await _startOptions(lib);
    await downloads.makeRoom();
    if (seq != _playSeq) return false;
    await adapter.play(
      ({required hls}) => url,
      live: false,
      preset: choice.preset,
      customSeconds: choice.seconds,
      adaptive: false,
      preferHls: false,
      extraOptions: extraOptions,
      userAgent: profile?.userAgent ?? '',
    );
    return seq == _playSeq;
  }

  /// Why the last Picture-in-Picture didn't start (the player shows it once), null when it did.
  final pipFailure = ValueNotifier<String?>(null);

  /// Picture-in-Picture on Apple platforms: a live channel in AVPlayer floats as it is; on iOS, mpv's picture floats
  /// from its own frames (no hand-over, so nothing reconnects).
  Future<void> startApplePip() async {
    pipFailure.value = null;
    final started = onAvPlayer.value
        ? await _avEngine.startPip()
        : await platform.startApplePip();
    if (!started) {
      pipFailure.value = 'PiP: not possible right now';
    }
  }

  /// True while Apple's floating window shows the stream, whichever engine plays: the app then shows no second one.
  final ValueNotifier<bool> floating = ValueNotifier(false);
  void _updatePip() =>
      floating.value = platform.pip.value || (_av?.pip.value ?? false);

  /// The floating window's restore button (main: reopens the player).
  void Function()? onPipRestore;

  /// AVPlayer's floating window is being restored and closes itself (AvPlatformPlayer.restoring).
  bool get pipRestoring => _av?.restoring ?? false;

  Future<void> stopApplePip() =>
      onAvPlayer.value ? _avEngine.stopPip() : platform.stopApplePip();

  /// iOS, while mpv plays: its frames feed the PiP layer, and the PiP window's play/pause, skip and seek range follow
  /// the player (once a second).
  void _mpvPip(bool on) {
    _watchFloating();
    if (!isApple) return;
    _pipTimer?.cancel();
    _pipTimer = null;
    unawaited(platform.preparePip(on));
    if (!on) return;
    platform.onPipCommand ??= (action, secs) {
      switch (action) {
        case 'play':
          unawaited(userPause(false));
        case 'pause':
          unawaited(userPause(true));
        case 'skip':
          unawaited(
            player.seek(
              player.state.position +
                  Duration(milliseconds: (secs * 1000).round()),
            ),
          );
      }
    };
    _pipTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final st = player.state;
      unawaited(
        platform.pipState(
          playing: st.playing,
          position: st.position.inMilliseconds / 1000,
          duration: st.duration.inMilliseconds / 1000,
          live: nowPlaying.value?.kind == ItemKind.live,
        ),
      );
    });
  }

  Timer? _pipTimer;

  /// Leaving the app floats the picture only while something really plays (lib/player/floating.dart): evaluated on
  /// every player event, sent to the native side of the engine that plays when it changed.
  void _updateFloating() {
    final st = _front?.state; // none before the first stream
    final on =
        st != null &&
        floatsOnLeave(
          selected: nowPlaying.value != null,
          playing: st.playing,
          completed: st.completed,
          position: st.position,
          failed: _adapter?.failure.value != null,
        );
    final next = (
      mpv: on && !onAvPlayer.value,
      av: on && onAvPlayer.value,
      // Measured here, as the player's events come several times a second, so no place that moves the picture has to
      // say so. Not in the floating window itself, whose size it would be.
      spot:
          on &&
              defaultTargetPlatform == TargetPlatform.android &&
              !pictureMode.value
          ? floatingSpot(video, st.width, st.height)
          : null,
    );
    if (next == _floating) return;
    final prev = _floating;
    _floating = next;
    if (next.mpv != prev.mpv || next.spot != prev.spot) {
      unawaited(platform.setFloating(next.mpv, spot: next.spot));
    }
    if (next.av != prev.av) unawaited(_av?.setFloating(next.av));
  }

  ({bool mpv, bool av, ({double ratio, Rect from})? spot}) _floating = (
    mpv: false,
    av: false,
    spot: null,
  );
  List<StreamSubscription<Object?>>? _floatSubs;

  /// Follows the player from the first stream on (creating the player starts mpv, so not earlier).
  void _watchFloating() {
    if (_floatSubs != null) return;
    _card.watch();
    final s = player.stream;
    _floatSubs = [
      s.playing.listen((_) => _updateFloating()),
      s.completed.listen((done) {
        _updateFloating();
        unawaited(_onCompleted(done));
      }),
      s.position.listen((_) {
        _updateFloating();
        unawaited(_followCredits());
      }),
      s.duration.listen((d) => unawaited(_loadSegments(d))),
    ];
    adapter.failure.addListener(_updateFloating);
    onAvPlayer.addListener(_updateFloating);
  }

  /// Opens [item] with its buffer (own override, else the profile's preset), measured bitrate, adaptive mode, and for
  /// live channels the timeshift back buffer (pause/rewind) from settings.
  Future<void> _start(ItemInfo item, Library lib, int seq) async {
    final live = item.kind == ItemKind.live;
    // An unfinished download starts for its own playback and takes the connection the stream before still holds.
    if (downloads.of(item.key) case final d? when d.state != 'done') {
      await _useMpv();
      await _adapter?.stop();
      await _player?.stop();
      if (seq != _playSeq) return;
    }
    // This device's copy, else the provider's, which a running download then makes room for.
    final local = live ? null : await downloads.localUrl(item.key);
    if (seq != _playSeq) return;
    _localKey = local == null ? null : item.key;
    if (local == null && !isFreeTv(item.key)) await downloads.makeRoom();
    // A catch-up programme's and a Mediathek title's own address is known through its download.
    final url =
        local?.url ??
        (item.key.startsWith('catchup:') || item.key.startsWith('mediathek:')
            ? (await lib.downloadSource(key: item.key)).url
            : null);
    if (seq != _playSeq) return;
    // A Pluto TV channel needs a session before its URL exists (gerdtv_core::free); nothing for anything else.
    if (local == null) await lib.prepareStream(key: item.key);
    if (seq != _playSeq) return;
    final film = live
        ? null
        : url ?? lib.streamUrl(key: item.key, preferHls: false);
    if (!_avFailed.contains(item.key) &&
        (film == null ? _avForLive : _avForFilm(lib, film, local?.subtitles))) {
      await _startAv(item, lib, seq, film: film);
      return;
    }
    await _useMpv();
    if (seq != _playSeq) return;
    _mpvPip(true);
    final choice = lib.bufferFor(key: item.key);
    final bitrate = lib.bitrate(key: item.key).toInt();
    final shift =
        int.tryParse(lib.setting(key: settingTimeshift) ?? '') ??
        defaultTimeshiftSeconds(desktop: isDesktop);
    bufferRaisedTo.value = null;
    timeshiftWindow.value = live && shift > 0 ? shift : 0;
    // Asked while the rest is prepared. Films have no back buffer.
    final free = live ? _timeshiftRoom() : Future.value(0);
    final resumeSecs = live ? null : await _resumeAt(lib, item);
    if (seq != _playSeq) return;
    final extraOptions = await _startOptions(lib, subtitles: local?.subtitles);
    final freeBytes = await free;
    if (seq != _playSeq) return;
    await adapter.play(
      ({required hls}) => url ?? lib.streamUrl(key: item.key, preferHls: hls),
      live: live,
      preset: choice.preset,
      customSeconds: choice.seconds,
      bitrate: bitrate > 0 ? bitrate : null,
      adaptive: lib.setting(key: settingAdaptive) == '1',
      preferHls: live && lib.preferHls(key: item.key),
      userAgent: profile?.userAgent ?? '',
      start: switch (resumeSecs) {
        final secs? => Duration(seconds: secs),
        null => null,
      },
      timeshiftSeconds: timeshiftWindow.value,
      freeDiskBytes: freeBytes,
      extraOptions: extraOptions,
    );
  }

  /// A live channel in AVPlayer: the core reads the provider's stream into a local HLS with the timeshift window
  /// (one provider connection; drops and stalls are reconnected there, so AVPlayer only sees a discontinuity).
  /// A provider that sends HLS itself is played directly (rewinding only inside its own window).
  /// [film]: a movie's or episode's own address instead, or its downloaded file.
  Future<void> _startAv(
    ItemInfo item,
    Library lib,
    int seq, {
    String? film,
  }) async {
    _mpvPip(false);
    await _adapter?.stop();
    if (seq != _playSeq) return;
    await _player?.stop();
    if (seq != _playSeq) return;
    await _stopAv();
    if (seq != _playSeq) return;
    final av = _avEngine;
    player; // the front player exists before it follows AVPlayer
    final choice = lib.bufferFor(key: item.key);
    final shift =
        int.tryParse(lib.setting(key: settingTimeshift) ?? '') ??
        defaultTimeshiftSeconds(desktop: isDesktop);
    final userAgent = profile?.userAgent ?? '';
    String url;
    var window = 0;
    int? resume;
    final upstream = film ?? lib.streamUrl(key: item.key, preferHls: false);
    if (film != null) {
      final address = film.startsWith('/')
          ? Uri.file(film).toString()
          : await adapter.filmAddress(film, userAgent);
      if (seq != _playSeq) return;
      if (address == null) {
        // A server without ranges, or a refusal: mpv plays it, or its watchdog shows why.
        _avFailed.add(item.key);
        return _start(item, lib, seq);
      }
      url = address;
      resume = await _resumeAt(lib, item);
      if (seq != _playSeq) return;
    } else if (upstream.split('?').first.endsWith('.m3u8')) {
      url = upstream; // the provider sends HLS itself (M3U profiles)
    } else {
      try {
        final cacheDir = (await getTemporaryDirectory()).path;
        if (seq != _playSeq) return;
        // Returns once the playlist has its first segments (about 6 s at live pace).
        final hls = await lib.startLocalHls(
          key: item.key,
          cacheDir: cacheDir,
          windowSecs: shift,
          // The same disk budget as mpv's back buffer: a quarter of it.
          maxBytes: BigInt.from(await _timeshiftRoom() ~/ 4),
        );
        if (seq != _playSeq) {
          hls.stop(); // zapped or stopped meanwhile
          return;
        }
        _hls = hls;
        url = hls.url();
        window = shift;
      } catch (e) {
        // Refused or no data: mpv plays it, and its watchdog shows why.
        debugPrint('local HLS: $e; ${item.name} plays in mpv');
        _avFailed.add(item.key);
        // Stopped or zapped while it was starting: nothing plays in its place.
        if (seq == _playSeq) await _start(item, lib, seq);
        return;
      }
    }
    bufferRaisedTo.value = null;
    timeshiftWindow.value = window;
    _switch?.switchTo(av);
    onAvPlayer.value = true;
    adapter.target.value =
        choice.seconds; // the player's "Buffer x / target" readout
    _avStart = resume ?? 0; // before the open, whose error may come at once
    await av.openUrl(
      url,
      bufferSecs: choice.seconds,
      userAgent: userAgent,
      film: film == null
          ? null
          : (
              start: resume ?? 0,
              audio: languageTags(_trackWishes(lib).audio),
              subtitles: languageTags(_trackWishes(lib).subtitle),
            ),
    );
    if (seq != _playSeq) return;
    if (_startSpeed != 1) await av.setRate(_startSpeed);
    if (seq != _playSeq) return;
    if (userPaused.value) await av.pause(); // pressed while it was opening
    if (seq != _playSeq) return;
    if (film != null) {
      // No watchdog here: a film that stands still for 15 s (the line broke, a codec it can't show) goes on in mpv,
      // which reconnects and says what is wrong.
      Duration? last = av.state.position;
      _avProgress = Timer.periodic(const Duration(seconds: 15), (_) {
        final st = av.state;
        final stuck = st.playing && !st.completed && st.position == last;
        // Paused, it stands still rightly: counted afresh once it plays.
        last = st.playing ? st.position : null;
        if (stuck && onAvPlayer.value && seq == _playSeq) {
          _onAvError('no progress for 15 s');
        }
      });
      return;
    }
    // The safety net: AVPlayer waits silently (no error) on a stream it can't decode. Not playing 15 s after the
    // start, unpaused, the channel goes to mpv for this run.
    final from = av.state.position;
    _avProgress = Timer(const Duration(seconds: 15), () {
      final st = av.state;
      if (onAvPlayer.value &&
          seq == _playSeq &&
          st.playing &&
          st.position - from < const Duration(seconds: 1)) {
        _onAvError('no picture 15 s after the start');
      }
    });
    // The core's view of the provider connection, shown like the watchdog's (reconnecting n, or why it stopped).
    // Pushed by the core on every change (no polling); the stream ends when the local HLS stops.
    _hlsStatus = _hls?.watchStatus().listen((s) {
      adapter.reconnecting.value = s.reconnecting ? s.reconnects : 0;
      adapter.failure.value = s.failure;
    });
  }

  /// Where the film in AVPlayer was started (seconds): its place until it has moved.
  int _avStart = 0;

  /// The film mpv takes over from AVPlayer, and where: not by the saved place, which knows none in a film's first two
  /// minutes and last tenth. For the next start only, like [_startOver].
  ({String key, int secs})? _takeOver;

  /// AVPlayer couldn't play the item: it plays in mpv from now on.
  void _onAvError(String message) {
    debugPrint('AVPlayer: $message; ${nowPlaying.value?.name} plays in mpv');
    unawaited(continueInMpv());
  }

  /// What AVPlayer plays goes on in mpv, a film where it is, and stays there for this run: AVPlayer can't play it, or
  /// the user wants what only mpv does (the player's More menu, a subtitle found online).
  Future<void> continueInMpv() async {
    final item = nowPlaying.value;
    final lib = library;
    if (!onAvPlayer.value || item == null || lib == null) return;
    if (item.kind != ItemKind.live) {
      final at = _avEngine.state.position.inSeconds;
      _takeOver = (key: item.key, secs: at > 0 ? at : _avStart);
    }
    _avFailed.add(item.key);
    await _start(item, lib, ++_playSeq);
  }

  /// mpv plays next: AVPlayer and its local HLS stop.
  Future<void> _useMpv() async {
    if (!onAvPlayer.value) return;
    await _stopAv();
    await _adapter?.stop(); // the film's local server and its connection
    _switch?.switchTo(_mpv.platform!);
    onAvPlayer.value = false;
    // [nowPlaying] changed while Apple's player still ran, so that one got the new item's speed.
    if (player.state.rate != _startSpeed) await player.setRate(_startSpeed);
  }

  Future<void> _stopAv() async {
    _avProgress?.cancel();
    unawaited(_hlsStatus?.cancel());
    _hlsStatus = null;
    _hls?.stop();
    _hls = null;
    await _av?.stop();
    _adapter?.reconnecting.value = 0;
    _adapter?.failure.value = null;
  }

  /// The player's buffer button: the running stream's buffer, in whichever engine plays it.
  Future<void> applyBuffer(BufferPreset preset, int seconds) async {
    if (onAvPlayer.value) {
      adapter.target.value = seconds;
      await _avEngine.setBuffer(seconds);
    } else {
      await adapter.applyBuffer(preset, seconds);
    }
  }

  /// mpv's disk cache (timeshift's back buffer and large buffer presets): embedded libmpv has no folder of its own on
  /// Android and iOS. The folder is named after its first user.
  Future<String> _mpvCacheDir() async {
    final dir = Directory('${(await getTemporaryDirectory()).path}/timeshift');
    await dir.create(recursive: true);
    return dir.path;
  }

  /// Free bytes where timeshift keeps the past, which may take a quarter of them; where nothing tells, what a device
  /// can be expected to have.
  Future<int> _timeshiftRoom() async =>
      await PlatformBridge.freeBytes(await _mpvCacheDir()) ??
      (isDesktop ? 16000000000 : 4000000000);

  Timer? _progressTimer;

  /// "Your week" (Settings → Playback): another 10 s on today's count for what plays (the progress timer's tick),
  /// only while the picture moves: not paused, not buffering, not stopped. Kept on this device only.
  void _tickWatch() {
    final it = nowPlaying.value;
    final lib = library;
    final st = player.state;
    if (it == null || lib == null || !st.playing || st.buffering) return;
    if (userPaused.value) return;
    unawaited(
      lib.addWatchTime(day: localDay(DateTime.now()), key: it.key, secs: 10),
    );
  }

  /// Every 10 s while something plays: its progress and the watch time (Your week).
  void _startProgressTimer() =>
      _progressTimer ??= Timer.periodic(const Duration(seconds: 10), (_) {
        _saveProgress(ticks: true);
        _tickWatch();
      });

  /// Saves how far the running movie, episode or cloud file got right now (called on app hide so an OS kill in the
  /// background doesn't lose up to 10 s since the last progress tick).
  void saveProgress() => _saveProgress();

  /// Continue watching: how far the playing movie, episode, Premiumize cloud file or Mediathek film got (the core
  /// keeps it from 2 min, drops it once finished). Catch-up archives and recordings play as movies but aren't kept.
  /// [ticks]: the 10 s timer's save, which doesn't make the lists read again.
  void _saveProgress({bool ended = false, bool ticks = false}) {
    final it = nowPlaying.value;
    final lib = library;
    if (it == null ||
        lib == null ||
        !(it.kind == ItemKind.movie || it.kind == ItemKind.episode) ||
        it.key.startsWith('catchup:') ||
        it.key.startsWith('recording:')) {
      return;
    }
    final duration = player.state.duration.inSeconds;
    final pos = ended ? duration : player.state.position.inSeconds;
    if (pos <= 0) return;
    // One after the other: two at once, waiting for a sync's write, could land in the wrong order.
    _saved = _saved
        .then(
          (_) => _written(
            lib.saveProgress(key: it.key, position: pos, duration: duration),
            (finished) {
              _resumesOf = null; // the tiles' "Stopped at" reads again
              // The core marks it once finished; the check marks follow.
              if (finished && !watched.contains(it.key)) reloadWatched();
              // Told at once: switching the TV off in the credits ends the app without a stop.
              if (finished &&
                  ticks &&
                  !_toldFinished &&
                  nowPlaying.value?.key == it.key) {
                // Ended: the position may have been moved back while the save ran.
                _track('stop', ended: true);
                _toldFinished = true;
              }
              if (!ticks) progressChanged.value++;
            },
          ),
        )
        .catchError((Object _) {}); // the next save goes on
  }

  /// The last progress save: the next start waits for it before it asks where to resume.
  Future<void> _saved = Future.value();

  /// Bumped once a stopped film's place, or a started channel, is in the database: the rows showing them (Continue
  /// watching, Recently watched) read again. Not [nowPlaying], which changes before the write is done.
  final progressChanged = ValueNotifier<int>(0),
      recentsChanged = ValueNotifier<int>(0);

  /// Runs [then] after a write of the history; a failed one is only logged, it must never stop playback.
  Future<void> _written<T>(Future<T> write, void Function(T) then) async {
    final lib = library;
    try {
      final result = await write;
      if (identical(lib, library)) then(result);
    } catch (e) {
      debugPrint('history: $e');
    }
  }

  void _stopIfPausedOutside() {
    if (userPaused.value && !playerOpen.value && nowPlaying.value != null) {
      unawaited(stopPlayback());
    }
  }

  /// Stops playback after a chosen time (the tune sheet); Stop ends it.
  late final sleepTimer = SleepTimer(() => unawaited(stopPlayback()));

  /// Asks "Still watching?" after 4 h without input and stops playback 60 s later so the provider's connection is
  /// freed; Stop ends it.
  late final stillWatching = StillWatching(() => unawaited(stopPlayback()));

  void _startStillWatching(Library lib) {
    if (lib.setting(key: settingStillWatching) == '0') {
      stillWatching.cancel();
    } else {
      stillWatching.start();
    }
  }

  /// The only way playback ends besides starting another stream.
  Future<void> stopPlayback() async {
    _playSeq++;
    _endRunning();
    _progressTimer?.cancel();
    _progressTimer = null;
    sleepTimer.cancel();
    stillWatching.cancel();
    _playingKey = null;
    if (_displayMode != 0) {
      _displayMode = 0;
      unawaited(platform.setDisplayMode(0));
    }
    nowPlaying.value = null;
    timeshiftWindow.value = 0;
    await _useMpv();
    _mpvPip(false);
    await _adapter?.stop();
    await _player?.stop();
    _localKey = null;
    // The connection is free again, and a download watched to its end goes.
    unawaited(_saved.then((_) => downloads.check()));
  }

  /// Seconds the running film can play on without the network: what mpv holds, and what lies on disk after that.
  int get bufferedTo {
    final st = player.state;
    if (onAvPlayer.value && nowPlaying.value?.kind == ItemKind.live) {
      return st.buffer.inSeconds;
    }
    if (playsLocally) return st.duration.inSeconds;
    final ahead = playsDownload ? library?.downloadAhead() ?? 0 : adapter.ahead;
    return st.buffer.inSeconds + (ahead * st.duration.inSeconds).round();
  }

  /// The setting of the film cache in GB (Settings → Buffer): 4, on a TV's small flash 1 (owner decision). This
  /// device's own, not synced: the disks differ.
  Future<int> filmCacheGb() async {
    final dir = appDir;
    final set = dir == null
        ? null
        : appSetting(dir: dir, key: settingFilmCache);
    return int.tryParse(set ?? '') ?? (await PlatformBridge.isTv() ? 1 : 4);
  }

  @override
  void dispose() {
    _card.dispose();
    _iconAtFront?.dispose();
    _progressTimer?.cancel();
    _guideTimer?.cancel();
    _menuBarTimer?.cancel();
    _pipTimer?.cancel();
    sleepTimer.cancel();
    stillWatching.cancel();
    recordings.dispose();
    downloads.dispose();
    follows.stop();
    online.dispose();
    updater.dispose();
    for (final s in _floatSubs ?? const <StreamSubscription<Object?>>[]) {
      unawaited(s.cancel());
    }
    _avProgress?.cancel();
    unawaited(_hlsStatus?.cancel());
    _hls?.stop();
    unawaited(_avErrors?.cancel());
    unawaited(_front?.dispose());
    unawaited(_avPlayer?.dispose());
    unawaited(_player?.dispose());
    super.dispose();
  }
}

/// Profile setting keys (the core's library.rs constants).
const settingBuffer = 'buffer_preset';
const settingAdaptive = 'adaptive_buffer';
const settingTimeshift = 'timeshift_secs';

/// App-wide: the film cache's size in GB.
const settingFilmCache = 'film_cache_gb';

/// The film cache's bytes on disk for the setting's [gb]: never more than a quarter of the [free] ones; where nothing
/// tells those, 1 GB at most.
int filmCacheBudget(int gb, int? free) {
  const giga = 1000000000;
  final most = free == null ? giga : free ~/ 4;
  return gb * giga < most ? gb * giga : most;
}

/// True on iPhone/iPad (Apple Picture-in-Picture of mpv's picture).
bool get isApple => !kIsWeb && Platform.isIOS;

/// True on desktop platforms (window-sized layouts, keyboard first).
bool get isDesktop =>
    !kIsWeb && (Platform.isMacOS || Platform.isLinux || Platform.isWindows);

/// A user list's keys (the favourites, My list; core db.rs UserList): read once per profile, then kept here, so
/// stars and buttons don't ask the core per row. [changed] bumps on every toggle.
///
/// A toggle is in [keys] at once and is written without the UI thread waiting (a sync may be writing). [changed] follows
/// the write, so the rows that read the list from the core find it there; a slow write is told of before too
/// ([_MarkWrites]).
class UserListKeys {
  UserListKeys({required this.read, required this.write});
  final List<String> Function(Library lib) read;
  final Future<void> Function(Library lib, String key, bool on) write;
  final changed = ValueNotifier<int>(0);
  Set<String> _keys = const {};
  Library? _of;
  late final _writes = _MarkWrites(changed);

  /// [_keys] no longer match the database (a write failed, a sync came in between).
  bool _stale = false;

  Set<String> keys(Library? lib) {
    if (lib != null && !identical(lib, _of)) {
      _of = lib;
      _keys = read(lib).toSet();
    }
    return _keys;
  }

  /// A sync wrote to the database: the next [keys] reads it, or once the toggles on their way there are written.
  void reread() {
    if (_writes.idle) {
      _of = null;
    } else {
      _stale = true;
    }
    changed.value++;
  }

  Future<void> toggle(Library? lib, String key) async {
    if (lib == null) return;
    final on = !keys(lib).contains(key);
    // A light tick on phones, from every place that toggles one (rows, tiles, menus, pages); a no-op elsewhere.
    HapticFeedback.selectionClick();
    _keys = _with(_keys, key, on);
    try {
      await _writes.run(() => write(lib, key, on));
    } catch (_) {
      _stale = true;
      rethrow;
    } finally {
      // What the database has shows again, once no other toggle is on its way to it.
      if (_stale && _writes.idle) {
        _stale = false;
        _of = null;
      }
      changed.value++;
    }
  }
}

/// [keys] with [key] in or out, as a new set.
Set<String> _with(Set<String> keys, String key, bool on) =>
    on ? {...keys, key} : ({...keys}..remove(key));

/// Writes a list's marks one after the other: the core's calls each take a thread of a pool, so of two quick toggles of
/// one item the first could otherwise be written last.
class _MarkWrites {
  _MarkWrites(this.changed);

  /// Bumped early when a write takes longer than a moment (a sync is writing), so the star doesn't wait for it. Whoever
  /// asked bumps it after the write: mostly that is the only time, and rows load once.
  final ValueNotifier<int> changed;
  Future<void> _last = Future.value();
  int _pending = 0;
  bool get idle => _pending == 0;

  Future<void> run(Future<void> Function() write) {
    final early = Timer(
      const Duration(milliseconds: 50),
      () => changed.value++,
    );
    _pending++;
    final next = _last.then((_) => write()).whenComplete(() {
      early.cancel();
      _pending--;
    });
    _last = next.then((_) {}, onError: (_) {}); // a failed one stops nobody
    return next;
  }
}

/// Follows the navigator: whether its first page (the shell) is the one shown. The player doesn't count, as the mini
/// player it shrinks into sits over the page below it; neither do sheets and dialogs.
class PageWatch extends NavigatorObserver {
  final ValueNotifier<bool> onFirst = ValueNotifier(true);
  final _pages = <Route<Object?>>[];

  void _update(Route<Object?>? gone, Route<Object?>? come) {
    if (gone != null) _pages.remove(gone);
    if (come is PageRoute && come.settings.name != fullScreenRoute) {
      _pages.add(come);
    }
    onFirst.value = _pages.length < 2;
  }

  @override
  void didPush(Route<Object?> route, Route<Object?>? previousRoute) =>
      _update(null, route);
  @override
  void didPop(Route<Object?> route, Route<Object?>? previousRoute) =>
      _update(route, null);
  @override
  void didRemove(Route<Object?> route, Route<Object?>? previousRoute) =>
      _update(route, null);
  @override
  void didReplace({Route<Object?>? newRoute, Route<Object?>? oldRoute}) =>
      _update(oldRoute, newRoute);
}
