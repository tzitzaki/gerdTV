// Full-screen player: media_kit's video with a small overlay (title, back, stop, "Reconnecting (n)…", or the watchdog's
// failure message). The watchdog recovers by itself; the user never has to restart a channel.
// Leaving the screen keeps the stream playing (the now-playing bar takes over); only Stop or another stream end it.
// Picture mode (desktop: P or the mini-player button) shrinks the window to a floating, always-on-top mini player that
// shows only the picture; a tap or the mouse brings up Mute, Restore and Stop for 3 s (MiniControls); drag it anywhere.
// Android Picture-in-Picture uses the same mode.
// Live channels opened from a group or the guide: Up/Down switch to the previous/next channel of that list, a banner
// shows what's on now and next (5 s after each start or switch, and on OK), OK opens the channel list beside the
// picture. media_kit's own controls keep Space, Left/Right (seek), J/I and F; their Up/Down (volume) and Esc are ours.
// Keys: Esc/Back leaves (keeps playing; it closes the channel list or restores picture mode first; on TV a second
// Back within BackTwice.window switches to the channel before instead), S stops,
// Space pauses, P mini player, M mutes (desktop), Up/Down channels, OK (Enter/Select) the channel list.
// Pause and rewind live (timeshift window > 0): the controls' seek bar spans the back buffer up to live; "−5:12" and
// Go live show at the top while behind live (live_edge.dart says where live is); Left/Right skip 10 s on phone and
// TV (the D-pad), 2 s on desktop as before.
// Fullscreen is this same page: only the window (or the phone's orientation) changes, so the menus and panels lie over
// the picture there too. media_kit's own fullscreen pushed a second page with a second Video over this one; the
// vendored AppFullscreen hands its buttons and double click to [_PlayerScreenState._toggleFull].
// Menus are one panel beside the picture (player_panel.dart), on an upright phone below it (player_below.dart).
// Touch: media_kit's gestures (withGestures below) and the swipe down into the mini player (player_route.dart),
// switchable together in Settings → Playback.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' show PlayerState, Tracks;
import 'package:media_kit_video/media_kit_video.dart';

import '../glass.dart';
import '../l10n/gen/app_localizations.dart';
import '../platform/mini_window.dart';
import '../platform/video_window.dart';
import '../services/casting.dart' show castable;
import '../services/recordings.dart' show canRecord;
import '../services/mediathek.dart';
import '../refresh.dart';
import '../services/session.dart';
import '../services/together.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import '../player/floating.dart' show pictureKey;
import '../player/intro.dart';
import '../player/live_edge.dart';
import '../player/next_up.dart';
import '../player/picture.dart';
import '../player/player_prefs.dart';
import '../player/scrub.dart';
import '../player/seek_bar.dart';
import '../player/seek_previews.dart';
import '../player/stream_facts.dart';
import '../player/track_prefs.dart';
import 'cast_ui.dart';
import 'details_screen.dart' show hoursMinutes;
import 'remote_sheet.dart';
import 'guide_screen.dart';
import 'list_modes.dart';
import 'logo.dart';
import 'mini_player.dart';
import 'player_below.dart';
import 'player_route.dart';
import 'player_panel.dart';
import 'programme_sheet.dart' show showProgrammeSheet;
import 'programme_text.dart' show ProgrammePicture, hasProgrammePicture;
import 'recent_row.dart';
import 'track_sheet.dart';
import 'tv_hero.dart' show clockText;
import 'names.dart';

/// The profile setting for the player gestures: on unless "off" (Settings → Playback).
const playerGesturesSetting = 'player_gestures';

/// Profile setting: the buffer readout over the picture, "on" or off (default, owner decision).
const bufferReadoutSetting = 'player_buffer_readout';

/// The player gestures on touch screens (owner decision; media_kit's own, so they work in fullscreen too):
/// - movies and episodes: a horizontal swipe seeks (the further, the more); with timeshift too ([shiftable]): a
///   double tap on the left or right third skips 10 s, through [onSeek] (the back buffer has its own edges);
/// - everything: a swipe down shrinks the player into the mini player ([_PlayerScreenState._stagePull], ours).
/// Live channels don't seek by swipe: media_kit seeks against the stream's duration, which a live stream doesn't
/// have, and timeshift has its own bar and live edge. Off: none of them (the controls still work by tap).
MaterialVideoControlsThemeData withGestures(
  MaterialVideoControlsThemeData base, {
  required bool enabled,
  required bool vod,
  required bool shiftable,
  required ValueChanged<Duration> onSeek,
}) => base.copyWith(
  seekGesture: enabled && vod,
  seekOnDoubleTap: enabled && (vod || shiftable),
  onDoubleTapSeek: onSeek,
);

/// Every video view of the one stream (player, picture mode, now-playing bar). media_kit pauses the player when the
/// app goes to the background unless told otherwise; gerdTV keeps playing (owner decision: playback ends only by
/// Stop), so the phone's lock screen, another app or iOS's hand-over to AVPlayer Picture-in-Picture don't pause it.
/// Debugging: sound stopping on lock with this in place points at the audio session (ios/Runner/AppDelegate.swift).
/// [travels]: touch devices' one picture, which moves between the player's page and the mini player as the same widget
/// ([pictureKey]); only one of it may be on screen.
Video playerVideo(
  VideoController controller, {
  required VideoControlsBuilder? controls,
  bool travels = false,
  SubtitleViewConfiguration subtitles = const SubtitleViewConfiguration(),
  PictureFormat format = PictureFormat.fit,
}) => Video(
  // A new state per controller: the picture moves between engines (mpv, AVPlayer) with the same widget tree.
  key: travels ? pictureKey(controller) : ObjectKey(controller),
  controller: controller,
  controls: controls,
  subtitleViewConfiguration: subtitles,
  fit: format.boxFit,
  aspectRatio: format.aspect,
  pauseUponEnteringBackgroundMode: false,
  resumeUponEnteringForegroundMode: false,
);

/// Closes [route] and what lies above it (a sheet, a dialog), each by maybePop; never a route below it. A route already on its way out (popped, still animating) isn't
/// active: then nothing is left to close. Without that check the loop went on popping the routes below, and at the
/// shell each pop is the remote's Back (shell.dart), so on Android a stream ending while the player was leaving
/// could close the app.
Future<void> closeFromOutside(NavigatorState nav, Route<dynamic> route) async {
  // At most a few: a sheet and a dialog (a pop that is held back must not loop).
  for (var i = 0; i < 3 && route.isActive && !route.isCurrent; i++) {
    if (!await nav.maybePop()) return;
  }
  if (route.isCurrent) await nav.maybePop();
}

/// Seconds buffered ahead of the position: mpv's cache end (`demuxer-cache-time`) or AVPlayer's seek end, minus
/// where playback is. The buffer readout and the buffering bar both show it against the buffer's target.
int bufferedSeconds(PlayerState s) {
  final ahead = (s.buffer - s.position).inSeconds;
  return ahead < 0 ? 0 : ahead;
}

/// media_kit's centre spinner is replaced by the buffering bar at the bottom edge (owner decision).
Widget _noSpinner(BuildContext context) => const SizedBox.shrink();

class PlayerScreen extends StatefulWidget {
  /// The player's page, the one way it is opened: full screen (fullScreenRoute: the picture fills a TV edge to edge,
  /// where every other page keeps the overscan margin), on touch devices growing out of the mini player.
  static Route<void> route(Session session, ItemInfo item) {
    final app = session.navigatorKey.currentContext;
    Widget page(BuildContext _) => PlayerScreen(session: session, item: item);
    return app != null && MiniRoom.isIn(app)
        ? PlayerRoute(session: session, builder: page)
        : MaterialPageRoute<void>(
            settings: const RouteSettings(name: fullScreenRoute),
            builder: page,
          );
  }

  const PlayerScreen({super.key, required this.session, required this.item});
  final Session session;
  final ItemInfo item;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

/// TV (owner decision): Back twice quickly in the player switches to the channel before, a single Back leaves once
/// [window] passed without a second. Debugging: Back leaving at once on TV means PlayerScreen's PopScope let the pop
/// through (canPop must be false while there is a channel before).
class BackTwice {
  BackTwice({required this.onTwice, required this.onOnce});
  static const window = Duration(milliseconds: 600);
  final VoidCallback onTwice;
  final VoidCallback onOnce;
  Timer? _timer;

  /// True for a first Back (the caller shows the hint), false for the second, which ran [onTwice].
  bool press() {
    if (_timer?.isActive ?? false) {
      _timer!.cancel();
      onTwice();
      return false;
    }
    _timer = Timer(window, onOnce);
    return true;
  }

  void cancel() => _timer?.cancel();
}

class _PlayerScreenState extends State<PlayerScreen> {
  bool get _paused => widget.session.userPaused.value;

  late final _backTwice = BackTwice(
    onTwice: () {
      ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
      _lastChannel();
    },
    // pop, not maybePop: PopScope holds the pop while a channel before exists and would send it back to _back.
    onOnce: () {
      if (mounted) Navigator.of(context).pop();
    },
  );

  /// On TV with a channel before, Back waits for a second one ([BackTwice]).
  bool get _backSwitches =>
      TvScope.of(context) && widget.session.lastChannel != null;

  /// What's on, for the banner (the playing channel) and the channel list (every channel of the list).
  bool _banner = false;
  Timer? _bannerTimer;
  bool _panel = false;

  /// The open menu (PlayerPanel's tab); null: closed.
  PlayerTab? _menu;

  /// Closes the open menu, if any (a double tap's second one finds none).
  void _closeMenu() {
    if (_menu case final tab?) _toggleMenu(tab);
  }

  /// Closes the channel list, if open, and gives the keys back to the picture.
  void _closePanel() {
    if (!_panel) return;
    setState(() => _panel = false);
    // The focused row goes with the list: without this, OK and the arrows reach nothing afterwards.
    _rootFocus.requestFocus();
  }

  void _toggleMenu(PlayerTab tab) {
    final open = _menu != tab;
    setState(() {
      _menu = open ? tab : null;
      _panel = false;
      _remote = false;
    });
    // The focused row goes with the panel: the picture takes the keys again.
    if (!open) _rootFocus.requestFocus();
  }

  /// Fullscreen on this page: the window fills the screen, a phone turns to landscape.
  bool _full = false;
  late final VoidCallback _endFullScreenWatch;

  Future<void> _toggleFull() => _setFull(!_full);

  Future<void> _setFull(bool on) async {
    if (_full == on || (on && widget.session.pictureMode.value && isDesktop)) {
      return;
    }
    setState(() => _full = on);
    await _nativeFull(on);
  }

  /// macOS: our own change of the window is on its way; its event ends it. macOS ignores a second change during the
  /// animation (F, then Esc at once), so when the window arrives where it is no longer wanted, it is asked again.
  bool _windowChanging = false;

  /// The window's ratio lock is off while it fills the screen (VideoWindow.unlock).
  Future<void> _nativeFull(bool on) async {
    final window = widget.session.videoWindow;
    // Already there (the green button, before the player opened): no event will come.
    if (on != window.isFullScreen) _windowChanging = true;
    if (on) {
      window.unlock('fullscreen');
      await defaultEnterNativeFullscreen();
    } else {
      await defaultExitNativeFullscreen();
      if (!_full || !mounted) {
        await window.lock('fullscreen'); // not when it is on again by now
      }
    }
  }

  /// Phones and tablets: touches do nothing until Unlock (a child, a pocket, a pillow). Tapping shows Unlock for a
  /// moment.
  bool _locked = false;

  /// The channels watched before this one, for the TV's controls.
  List<ItemInfo> _recent = const [];

  /// The seek bar's small pictures (seek_previews.dart), for the running title.
  final _previews = SeekPreviews();
  String? _previewsFor;
  bool _previewBusy = false;

  Future<void> _takePreview(int secs) async {
    final p = widget.session.player;
    final w = p.state.width ?? 0, h = p.state.height ?? 0;
    // With the length: a new title's first moments still report the last one's.
    final title = '${_current.key} ${p.state.duration.inSeconds}';
    if (_current.kind == ItemKind.live ||
        TvScope.of(context) ||
        _previewBusy ||
        _buffering ||
        w == 0 || // no frame yet: the moment keeps its one try
        w > 1920 ||
        widget.session.onAvPlayer.value) {
      return;
    }
    if (_previewsFor != title) {
      if (p.state.duration == Duration.zero) return;
      _previewsFor = title;
      _previews.reset(p.state.duration.inSeconds);
    }
    if (!_previews.wants(secs)) return;
    _previewBusy = true;
    try {
      final raw = await p.screenshot(format: null);
      if (raw != null && mounted && _previewsFor == title) {
        await _previews.add(secs, raw, w, h);
      }
    } catch (e) {
      debugPrint('seek preview: $e'); // the bar shows the time alone
    } finally {
      _previewBusy = false;
    }
  }

  /// The stream facts line over the picture (I on desktop, or the panel's More): until the player closes.
  bool _facts = false;
  final Map<String, NowNext> _nowNext = {};

  /// Timeshift: where live is, for the running channel ([_edgeKey]); a new channel starts a new edge.
  LiveEdge _edge = LiveEdge();
  String? _edgeKey;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _bufferSub;

  /// Waiting for the buffer (a channel's start, or mpv/AVPlayer pausing on a slow line): the bar and its label show.
  late bool _buffering = widget.session.player.state.buffering;
  StreamSubscription<bool>? _bufferingSub;
  StreamSubscription<Tracks>? _tracksSub;

  /// The position, once per second shown (mpv tells several times a second): the remote's seek bar and its numbers.
  late final _seconds = widget.session.player.stream.position.distinct(
    (a, b) => a.inSeconds == b.inSeconds,
  );

  /// Desktop: the picture's size, which the window's ratio follows (VideoWindow).
  StreamSubscription<int?>? _widthSub;
  StreamSubscription<int?>? _heightSub;

  /// OpenSubtitles: with the user's key, for a movie or episode (not catch-up or Premiumize files). One in Apple's
  /// player goes on in mpv with the subtitle picked (Session.loadSubtitle).
  bool get _canFindSubtitles =>
      widget.session.subtitlesKey != null &&
      (_current.kind == ItemKind.movie || _current.kind == ItemKind.episode) &&
      !_current.key.startsWith('catchup:') &&
      !_current.key.startsWith('premiumize:');

  ItemInfo get _current => widget.session.nowPlaying.value ?? widget.item;
  List<ItemInfo> get _channels => widget.session.zapList;
  static final _miniWindow = MiniWindow();

  @override
  void initState() {
    super.initState();
    // Deferred: changing it here (during build) would rebuild the now-playing bar mid-build, which Flutter forbids.
    final session = widget.session;
    final item = widget.item;
    scheduleMicrotask(() {
      session.playerOpen.value = true;
      session.play(item); // sets nowPlaying, which the bar also listens to
      _showBanner();
    });
    // How far mpv's cache reaches (`demuxer-cache-time`, which media_kit observes itself): live while attached.
    _bufferSub = session.player.stream.buffer.listen(
      (b) => _liveEdge.cache(b.inMilliseconds / 1000, DateTime.now()),
    );
    // An upright phone's chips: the one for audio and subtitles comes once there is a choice.
    _tracksSub = session.player.stream.tracks.listen((_) {
      if (mounted) setState(() {});
    });
    _bufferingSub = session.player.stream.buffering.listen((b) {
      if (mounted) setState(() => _buffering = b);
    });
    _positionSub = session.player.stream.position.listen((p) {
      final secs = p.inMilliseconds / 1000;
      _liveEdge.position(secs);
      _learnIntro(secs);
      if (mounted) unawaited(_takePreview(p.inSeconds));
    });
    if (VideoWindow.supported) {
      _widthSub = session.player.stream.width.listen((_) => _followPicture());
      _heightSub = session.player.stream.height.listen((_) => _followPicture());
      session.pictureFormat.addListener(_followPicture);
      _followPicture(); // a stream already playing (opened from the bar)
    }
    _endFullScreenWatch = session.videoWindow.onFullScreen((on) {
      final ours = _windowChanging;
      _windowChanging = false;
      if (!mounted || on == _full) return; // our own toggle's echo
      if (ours) return unawaited(_nativeFull(_full));
      setState(() => _full = on);
      on
          ? session.videoWindow.unlock('fullscreen')
          : unawaited(session.videoWindow.lock('fullscreen'));
    });
    session.pipFailure.addListener(_showPipFailure);
    // Opened while it floats (from the bar): the picture is here again, so the window closes. Not during the window's
    // own restore (or back in the app): the native side closes it itself, and a second stop raced that closing.
    if (session.floating.value && !session.pipRestoring) {
      unawaited(session.stopApplePip());
    }
    session.floating.addListener(_onFloating);
    session.playerRemote = _onRemote;
    session.userPaused.addListener(_onPaused);
    session.nextUp.addListener(_onNextUp);
    session.adapter.failure.addListener(_onTrouble);
    session.adapter.reconnecting.addListener(_onTrouble);
    unawaited(_onTrouble()); // reopened on a channel that failed already
    session.nowPlaying.addListener(_onStopped);
    session.together.ended.addListener(_onTogetherEnded);
    _nowTick = VisibleTicker(const Duration(minutes: 1), _refreshNowNext);
  }

  /// Touch devices: this page as what grows out of the mini player and shrinks back into it.
  PlayerRoute? _morph;

  /// On its way between the two: only the picture shows, none of what lies over it.
  bool _moving = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (_morph != null || route is! PlayerRoute) return;
    _morph = route;
    _moving = route.isMoving;
    route.animation!.addStatusListener(_onMoving);
  }

  void _onMoving(AnimationStatus status) {
    final moving = status != AnimationStatus.completed;
    if (mounted && moving != _moving) setState(() => _moving = moving);
  }

  /// The picture, unless a newer player's page has it already (a channel picked while this one was shrinking).
  Widget _picture({
    required VideoControlsBuilder? controls,
    SubtitleViewConfiguration subtitles = const SubtitleViewConfiguration(),
    PictureFormat format = PictureFormat.fit,
  }) => _morph != null && widget.session.pictureRoute.value != _morph
      ? const ColoredBox(color: Colors.black)
      : playerVideo(
          widget.session.video,
          controls: controls,
          travels: _morph != null,
          subtitles: subtitles,
          format: format,
        );

  /// Whether the running pull moves the player; the way so far of one in fullscreen, which only counts at its end.
  bool _pulling = false;
  double _pulled = 0;

  /// Touch devices: the picture with the pull that shrinks the player (off with the player gestures). Fullscreen
  /// leaves in one go, as the screen may turn; else the player follows the finger.
  Widget _stagePull(Widget stage) => GestureDetector(
    key: const Key('player.pull'),
    onVerticalDragStart: !_gestures || _locked
        ? null
        : (_) {
            _pulled = 0;
            _pulling = _full ? _menu == null && !_panel : _morph!.mayLeave;
          },
    onVerticalDragUpdate: !_gestures || _locked
        ? null
        : (d) {
            _pulled += d.delta.dy;
            // Upwards on the open page there is nowhere to go.
            if (!_pulling || _full || (!_morph!.isMoving && d.delta.dy <= 0)) {
              return;
            }
            _morph!.drag(-d.delta.dy / playerTravel(context));
          },
    onVerticalDragEnd: !_gestures || _locked
        ? null
        : (d) => _pullEnded(d.primaryVelocity!),
    onVerticalDragCancel: !_gestures || _locked ? null : () => _pullEnded(0),
    child: stage,
  );

  Future<void> _pullEnded(double speed) async {
    if (!_pulling) return;
    _pulling = false;
    if (!_full) {
      if (_morph!.isMoving) {
        _morph!.letGo(-speed / playerTravel(context), wasOpen: true);
      }
      return;
    }
    if (_pulled < 60) return;
    unawaited(_setFull(false));
    // The pop waits for the rebuild that lets it through (PopScope).
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) await Navigator.of(context).maybePop();
  }

  /// The countdown to the next episode takes the keys while it shows; afterwards the player has them again.
  bool _hadNextUp = false;
  void _onNextUp() {
    if (!mounted) return;
    final shown = widget.session.nextUp.value != null;
    if (_hadNextUp && !shown) _rootFocus.requestFocus();
    _hadNextUp = shown;
    setState(() {});
  }

  /// The same channel in another quality or group, offered while a live channel stays dead: it failed, or didn't come
  /// back after [_backupAfter] tries. Only an offer (owner decision), since two channels can share a name.
  List<ItemInfo> _backups = const [];
  String? _backupsOf;
  static const _backupAfter = 3;

  Future<void> _onTrouble() async {
    if (!mounted) return;
    final adapter = widget.session.adapter;
    final dead =
        _current.kind == ItemKind.live &&
        (adapter.failure.value != null ||
            adapter.reconnecting.value >= _backupAfter);
    if (!dead) {
      _backupsOf = null;
      if (_backups.isEmpty) return;
      if (_backupKeys) _rootFocus.requestFocus();
      return setState(() => _backups = const []);
    }
    final key = _current.key;
    if (_backupsOf == key) return; // asked already, at the attempt before
    _backupsOf = key;
    final found =
        await widget.session.library?.sameChannel(key: key, limit: 3) ??
        const <ItemInfo>[];
    if (mounted && _backupsOf == key) setState(() => _backups = found);
  }

  /// With a remote the offer has OK and Left/Right; Up and Down still zap or open the list.
  bool get _backupKeys => _remoteKeys && _backups.isNotEmpty;

  /// The next episode's card has the keys: during the countdown, and with a remote also while the credits run. With a
  /// keyboard they stay the player's then, so Space still pauses the credits.
  bool get _nextUpKeys => switch (widget.session.nextUp.value) {
    final next? => next.seconds != null || _remoteKeys,
    null => false,
  };

  /// The next-episode offer at the credits takes the keys (no countdown yet): Back closes it instead of the player.
  bool get _nextUpOfferKeys =>
      _nextUpKeys && widget.session.nextUp.value?.seconds == null;

  bool get _shiftable => widget.session.timeshiftWindow.value > 0;

  /// Skip intro (player/intro.dart): the playing episode's series' setting key, or null for anything else.
  String? get _introKey => _current.kind == ItemKind.episode
      ? introSetting(_current.category)
      : null;
  int? get _introEnd => switch (_introKey) {
    final k? => int.tryParse(widget.session.library?.setting(key: k) ?? ''),
    null => null,
  };
  double _lastSecs = 0;

  /// A jump forward in an episode's first minutes: where its series' intro ends. Not where the services know the
  /// episode: there it may be the recap that was skipped.
  void _learnIntro(double secs) {
    final from = _lastSecs;
    _lastSecs = secs;
    final key = _introKey;
    final times = widget.session.segments;
    if (key != null &&
        times?.introEndMs == null &&
        times?.recapEndMs == null &&
        learnsIntro(from, secs)) {
      widget.session.library?.setSetting(key: key, value: '${secs.round()}');
    }
  }

  /// What the skip button offers now, or null.
  SkipOffer? get _skipOffer => _panel || _guide || _menu != null
      ? null
      : skipOffer(_position, widget.session.segments, _introEnd);

  void _skipTo(SkipOffer offer) => widget.session.player.seek(
    Duration(milliseconds: (offer.to * 1000).round()),
  );

  /// The PiP button was pressed: once the window floats, the player closes (the picture would show twice). Not when
  /// leaving the app floats it: the player is still open on return.
  bool _pipAsked = false;
  void _startPip() {
    _pipAsked = true;
    unawaited(
      widget.session.startApplePip().then((_) {
        if (widget.session.pipFailure.value != null) _pipAsked = false;
      }),
    );
  }

  /// Playback ended from outside (the floating window's X, the macOS menu bar, a recording or a cast taking the
  /// connection): the player closes too, so nothing is left to close by hand. Once only: [_stop] calls it as well.
  /// Routes above this one (a sheet) go first.
  bool _closing = false;
  Future<void> _onStopped() async {
    _scrub.cancel(); // a pending jump belongs to what played before
    if (widget.session.nowPlaying.value != null || _closing || !mounted) return;
    // The remote's controls or the channel list hold Back (PopScope below): without this, Stop from the controls
    // only hid them and left the player open without a stream. The pop waits for the rebuild that lets it through.
    final wasFull = _full;
    setState(() {
      _closing = true;
      _remote = false;
      _panel = false;
      _menu = null;
      _full = false;
      _locked = false;
    });
    if (wasFull) unawaited(_nativeFull(false));
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route != null) await closeFromOutside(Navigator.of(context), route);
  }

  void _onFloating() {
    if (!widget.session.floating.value || !_pipAsked || !mounted) return;
    _pipAsked = false;
    Navigator.of(context).maybePop();
  }

  /// iOS: why Picture-in-Picture didn't work, so a device report can name it (the stream plays on here).
  void _showPipFailure() {
    final failure = widget.session.pipFailure.value;
    if (failure == null || !mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(AppLocalizations.of(context).playerPipFailed(failure)),
      ),
    );
  }

  /// The edge of the running channel (reset when the channel or the engine changed: zapping keeps this screen, and
  /// AVPlayer starts a moment after the channel is chosen).
  LiveEdge get _liveEdge {
    final av = widget.session.onAvPlayer.value;
    if (_edgeKey != _current.key || _edge.seekableEndIsLive != av) {
      _edgeKey = _current.key;
      _edge = LiveEdge(seekableEndIsLive: av);
    }
    return _edge;
  }

  double get _position =>
      widget.session.player.state.position.inMilliseconds / 1000;

  /// Seeks by [secs] inside the back buffer (never past live, never before its start); back means off live.
  Future<void> _shift(double secs) => _seekTo(_position + secs);

  Future<void> _seekTo(double target, {bool toLive = false}) async {
    final to = _liveEdge.seek(
      target,
      DateTime.now(),
      windowSecs: widget.session.timeshiftWindow.value,
      slack: _slack,
      toLive: toLive,
    );
    if (to == null) return;
    await widget.session.player.seek(
      Duration(milliseconds: (to * 1000).round()),
    );
    if (mounted) setState(() {});
  }

  /// The buffer's `cache-pause-wait` (the channel's or profile's preset) decides how close to the edge is "live".
  int get _pauseWait => widget.session.adapter.target.value;
  double get _slack => liveSlackFor(_pauseWait);

  /// Back to live: short of the cache's end by [goLiveMargin] for the buffer, playing (closer, mpv runs dry and
  /// pauses for cache right after Live); that still counts as live ([liveSlackFor]).
  Future<void> _goLive() async {
    final live = _liveEdge.live(DateTime.now());
    if (live == null) return;
    // Never past what is cached: on a slow connection the projected live edge runs ahead of the data (macOS CI).
    final cached = widget.session.player.state.buffer.inMilliseconds / 1000;
    await _seekTo(
      (cached < live ? cached : live) - goLiveMargin(_pauseWait),
      toLive: true,
    );
    if (_paused) await _togglePause();
  }

  /// A movie's or episode's Left/Right with a remote: they move a target, the player jumps once they rest
  /// (player/scrub.dart).
  late final _scrub = Scrub(
    commit: (secs) => widget.session.player.seek(Duration(seconds: secs)),
  );

  void _scrubBy(int direction) {
    final p = widget.session.player.state;
    _scrub.step(
      direction,
      position: p.position.inSeconds,
      duration: p.duration.inSeconds,
    );
  }

  /// Left/Right on the bare picture of a movie or episode: the controls come up with the seek bar focused, so the
  /// target shows and the next presses (a held key's repeats) scrub there.
  void _scrubFromPicture(int direction) {
    if (!_remote) setState(() => _remote = true);
    _scrubBy(direction);
  }

  /// The remote's Left/Right: within the back buffer with timeshift (as the desktop's keys), else in the stream.
  void _seekBy(int secs) {
    if (_shiftable) {
      _shift(secs.toDouble());
      return;
    }
    final p = widget.session.player;
    p.seek(p.state.position + Duration(seconds: secs));
  }

  /// Shows the banner for 5 s with what's on now on the playing channel (live only).
  Future<void> _showBanner() async {
    final it = _current;
    if (it.kind != ItemKind.live || !mounted) return;
    _bannerTimer?.cancel();
    setState(() => _banner = true);
    _bannerTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _banner = false);
    });
    await (_tvLive
        ? _loadRecent()
        : _loadNowNext([it, if (_upright) ..._channels]));
  }

  /// Every minute: what's on changes while a channel plays on (the title, the lists that show).
  VisibleTicker? _nowTick;
  void _refreshNowNext() {
    if (_current.kind != ItemKind.live) return;
    unawaited(
      _loadNowNext([
        _current,
        if (_tvLive) ..._recent,
        if (_panel || _upright) ..._channels,
      ]),
    );
  }

  /// The running programme's sheet from the title (not on TV, which has the guide overlay), or null without guide data.
  VoidCallback? get _programmeSheet {
    final it = _current;
    final on = _nowNext[it.key];
    final now = on?.now;
    if (it.kind != ItemKind.live || now == null) return null;
    return () => showProgrammeSheet(
      context,
      widget.session,
      now,
      it,
      channels: _channels,
      played: () {}, // the player is open already
      next: on?.next,
    );
  }

  Future<void> _loadNowNext(List<ItemInfo> items) async {
    final lib = widget.session.library;
    if (lib == null || items.isEmpty) return;
    final keys = [for (final i in items) i.key];
    final rows = await lib.nowNext(keys: keys);
    if (!mounted) return;
    setState(() {
      for (var i = 0; i < keys.length; i++) {
        _nowNext[keys[i]] = rows[i];
      }
    });
  }

  /// Up/Down: the previous/next channel of the list it was opened from (wrapping around).
  Future<void> _zap(int delta) async {
    final list = _channels;
    final i = list.indexWhere((c) => c.key == _current.key);
    if (list.length < 2 || i < 0) return;
    await _switchTo(list[(i + delta + list.length) % list.length]);
  }

  /// Digits typed on the remote ("1", "12"): after [_digitWait] without another digit, the channel with that number
  /// plays (the provider's number, else the place in the list, counted from 1). Shown big in the corner meanwhile.
  String _digits = '';
  Timer? _digitTimer;
  static const _digitWait = Duration(milliseconds: 1500);

  void _digit(int d) {
    _digitTimer?.cancel();
    setState(() => _digits = '$_digits$d'.length > 4 ? '$d' : '$_digits$d');
    _digitTimer = Timer(_digitWait, () {
      final n = int.parse(_digits);
      if (mounted) setState(() => _digits = '');
      final channel = channelByNumber(_channels, n);
      if (channel != null && channel.key != _current.key) _switchTo(channel);
    });
  }

  /// A remote's commands that need this screen (services/remote.dart): zapping through this list, and ±10 s the way
  /// the keys seek here (within timeshift's buffer).
  bool _onRemote(String command) {
    switch (command) {
      case 'next':
        unawaited(_zap(1));
      case 'prev':
        unawaited(_zap(-1));
      case 'back10':
        _seekBy(-_skip);
      case 'fwd10':
        _seekBy(_skip);
      default:
        return false;
    }
    return true;
  }

  /// Back to the channel before this one, and forth again.
  void _lastChannel() {
    final last = widget.session.lastChannel;
    if (last != null) _switchTo(last);
  }

  /// Every channel change in the open player (Up/Down, skip, the channel list, digits, last channel) passes here.
  Future<void> _switchTo(ItemInfo channel) async {
    // A light tick per zap on phones (owner decision; as a favourite's toggle); a no-op without a vibrator.
    unawaited(HapticFeedback.selectionClick());
    await widget.session.play(channel);
    await _showBanner();
  }

  /// A remote's OK on the picture shows [RemoteControls] (Android TV, or keys on a phone): meanwhile the arrows and
  /// OK belong to them. Up, Back or 8 s without a key go back to the picture.
  bool _remote = false;

  /// Keys drive this player as a remote: everywhere but the desktop, and in the TV layout (TvScope, also forced on
  /// the Linux build for the screen check).
  bool get _remoteKeys => !isDesktop || TvScope.of(context);
  // Settings this screen draws with, each read once from the database (late final: on first use), not on every
  // build. Safe because Settings can't be opened while the player is open: a change applies at the next open.
  late final bool _readout =
      widget.session.library?.setting(key: bufferReadoutSetting) == 'on';
  late final bool _gestures =
      widget.session.library?.setting(key: playerGesturesSetting) != 'off';
  late final bool _tags = widget.session.qualityTags;
  late final int _skip = skipSeconds(
    widget.session.library?.setting(key: settingSkip),
  );
  late final Duration _controlsTime = controlsTime(
    widget.session.library?.setting(key: settingControlsTime),
    tv: TvScope.of(context),
  );

  /// The text subtitles' look; read again when the panel changes it, or the picture's box or the panel beside it do.
  ({double height, double right})? _subtitlesFor;
  SubtitleViewConfiguration _subtitles = const SubtitleViewConfiguration();
  SubtitleViewConfiguration _subtitlesIn(double height, double right) {
    final box = (height: height, right: right);
    if (box != _subtitlesFor) {
      _subtitlesFor = box;
      _subtitles = subtitleLook(
        (key) => widget.session.library?.setting(key: key),
        height: height,
        right: right,
      );
    }
    return _subtitles;
  }

  final _rootFocus = FocusNode();

  void _hideRemote() {
    if (!mounted || !_remote) return;
    setState(() => _remote = false);
    _rootFocus.requestFocus();
  }

  /// TV, a live channel: the controls' Guide overlay (TiviMate): the grid of what's on and next, the picture small at the top
  /// right. Meanwhile the arrows and OK belong to it; Back closes it.
  bool _guide = false;

  void _closeGuide() {
    if (!mounted || !_guide) return;
    setState(() => _guide = false);
    _rootFocus.requestFocus();
    _showBanner();
  }

  /// Where the picture plays while the guide overlay is open: a 16:9 third of the width at the top right, inside
  /// the overscan margin; GuideScreen keeps the details beside it.
  Rect _guidePicture(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final width = size.width * 0.3;
    return Rect.fromLTWH(
      size.width - pad.right - Tokens.space * 2 - width,
      pad.top + Tokens.space,
      width,
      width * 9 / 16,
    );
  }

  /// TV, a live channel (owner decision): OK and Up open the channel list with the groups beside it, zapping goes
  /// through it, and Down shows the controls (with the guide overlay among them).
  bool get _tvLive =>
      TvScope.of(context) &&
      _current.kind == ItemKind.live &&
      widget.session.library != null;

  /// OK on the picture: on TV a live channel's list; otherwise the remote's controls, or on the desktop the channel
  /// list (just the banner without one).
  /// OK skips the recap or intro while the button shows (TV: it can't take the focus from the picture).
  void _ok() => switch (_skipOffer) {
    final offer? => _skipTo(offer),
    null => _tvLive ? _openPanel() : _controls(),
  };

  /// The guide overlay (the controls' Guide on TV).
  void _openGuide() => setState(() {
    _guide = true;
    _banner = false;
    _remote = false;
  });

  /// The remote's controls (play/pause, Channels, Audio and subtitles, More, Stop): held OK, the menu or Info key,
  /// and OK where there is no guide overlay.
  void _controls() {
    if (_remoteKeys) {
      setState(() => _remote = true);
      if (_current.kind == ItemKind.live) unawaited(_loadRecent());
      return;
    }
    if (_channels.length < 2) {
      _showBanner();
      return;
    }
    _openPanel();
  }

  /// What the TV's bar shows above its buttons: the channels before this one, with what's on now.
  Future<void> _loadRecent() async {
    final recent = await widget.session.library?.recentChannels(limit: 8);
    if (!mounted || recent == null) return;
    setState(
      () => _recent = [
        for (final c in recent)
          if (c.key != _current.key) c,
      ],
    );
    await _loadNowNext([_current, ..._recent]);
  }

  void _openPanel() {
    // TV shows the groups beside it, so even a single channel's list leads somewhere.
    if (_channels.length < 2 && !_tvLive) return;
    if (_upright) {
      setState(
        () => _menu = null,
      ); // the list is below the picture, under the menu
      return;
    }
    setState(() {
      _panel = true;
      _menu = null;
      _remote = false;
    });
    _loadNowNext(_channels);
  }

  /// The picture's ratio: the item's forced aspect (picture format 16:9 or 4:3), else the stream's, null until mpv
  /// (or AVPlayer) reported both sides.
  double? get _pictureRatio => windowRatio(
    widget.session.pictureFormat.value.aspect,
    widget.session.player.state.width,
    widget.session.player.state.height,
  );

  void _followPicture() {
    final ratio = _pictureRatio;
    if (ratio != null) unawaited(widget.session.videoWindow.follow(ratio));
  }

  /// Desktop: into the floating mini player and back. (Android/iOS Picture-in-Picture set pictureMode themselves.)
  void _toggleMini() {
    // Not from fullscreen: the small window starts from the window.
    if (!isDesktop || _full) return;
    final mini = !widget.session.pictureMode.value;
    final window = widget.session.videoWindow;
    if (mini) {
      window.unlock('mini');
      _miniWindow.enter(_pictureRatio ?? 16 / 9);
    } else {
      _miniWindow.exit();
      unawaited(window.lock('mini'));
    }
    widget.session.pictureMode.value = mini;
  }

  /// Mute is volume 0, as media_kit's volume button has it, so both show the same.
  double _unmuteTo = 100;
  void _toggleMute() {
    final p = widget.session.player;
    final volume = p.state.volume;
    if (volume > 0) _unmuteTo = volume;
    p.setVolume(volume > 0 ? 0 : _unmuteTo);
  }

  void _back() {
    if (_locked) return _showUnlock();
    if (_menu != null) return _closeMenu();
    if (_panel) return _closePanel();
    if (_remote) return _hideRemote();
    if (_guide) return _closeGuide();
    // A remote's Back closes the offer at the credits, not the episode.
    if (_nextUpOfferKeys) {
      return widget.session.nextUp.cancel();
    }
    if (_full) return unawaited(_setFull(false));
    if (widget.session.pictureMode.value && isDesktop) {
      _toggleMini();
      return;
    }
    if (_backSwitches) {
      if (_backTwice.press()) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(AppLocalizations.of(context).playerBackAgain),
              duration: BackTwice.window,
            ),
          );
      }
      return;
    }
    Navigator.of(context).maybePop();
  }

  @override
  void dispose() {
    _morph?.animation?.removeStatusListener(_onMoving);
    if (widget.session.playerRemote == _onRemote) {
      widget.session.playerRemote = null;
    }
    widget.session.pipFailure.removeListener(_showPipFailure);
    widget.session.floating.removeListener(_onFloating);
    widget.session.userPaused.removeListener(_onPaused);
    widget.session.nextUp.removeListener(_onNextUp);
    widget.session.adapter.failure.removeListener(_onTrouble);
    widget.session.adapter.reconnecting.removeListener(_onTrouble);
    widget.session.together.ended.removeListener(_onTogetherEnded);
    widget.session.nowPlaying.removeListener(_onStopped);
    _endFullScreenWatch();
    if (_full) unawaited(_nativeFull(false));
    _previews.reset(0);
    _unlockTimer?.cancel();
    _rootFocus.dispose();
    _scrub.dispose();
    _backTwice.cancel();
    _bannerTimer?.cancel();
    _nowTick?.cancel();
    _digitTimer?.cancel();
    _positionSub?.cancel();
    _bufferSub?.cancel();
    _bufferingSub?.cancel();
    _tracksSub?.cancel();
    _widthSub?.cancel();
    _heightSub?.cancel();
    widget.session.pictureFormat.removeListener(_followPicture);
    if (_miniWindow.isMini) {
      _miniWindow.exit();
      widget.session.pictureMode.value = false;
    }
    // Back to the browsing size (the player's size is remembered for next time).
    unawaited(widget.session.videoWindow.leave());
    // Leaving the screen does not stop the stream: the now-playing bar (on TV the menu's Now playing) takes over
    // (deferred, as in initState).
    final session = widget.session;
    // On touch devices the route said so already, as the picture changed hands.
    if (_morph == null) {
      scheduleMicrotask(() => session.playerOpen.value = false);
    }
    super.dispose();
  }

  Future<void> _stop() async {
    await widget.session.stopPlayback(); // [_onStopped] closes the player
    await _onStopped(); // nothing was playing: closes it all the same
  }

  /// Something to choose in the audio and subtitles sheet: mpv always has the delays; Apple's player needs a choice.
  bool _hasTracks(Tracks tracks) =>
      !widget.session.onAvPlayer.value || hasTrackChoice(tracks);

  /// The panel of menus (player_panel.dart), beside the picture or below it.
  Widget _menuPanel(AppLocalizations l10n) => PlayerPanel(
    session: widget.session,
    item: _current,
    tab: _menu!,
    onTab: (t) => setState(() => _menu = t),
    onClose: _closeMenu,
    onLook: () => setState(() => _subtitlesFor = null),
    onFind: _canFindSubtitles
        ? () => showFoundSubtitles(
            context,
            found: widget.session.findSubtitles(l10n.localeName),
            onPick: widget.session.loadSubtitle,
          )
        : null,
    actions: _moreActions(l10n),
    facts: _facts,
    onFacts: (on) => setState(() => _facts = on),
  );

  /// The panel's one-tap entries: used now and then, so here instead of the bars (owner decision). On TV also what the
  /// other platforms have in the top bar, which a remote can't reach.
  List<PanelAction> _moreActions(AppLocalizations l10n) {
    final live = _current.kind == ItemKind.live;
    final tv = TvScope.of(context);
    return [
      if (live && widget.session.lastChannel != null)
        (
          key: const Key('player.last'),
          icon: Icons.swap_horiz,
          label: l10n.lastChannel,
          onTap: () {
            _closeMenu();
            _lastChannel();
          },
        ),
      if (canRecord && live)
        (
          key: const Key('player.record'),
          icon: Icons.fiber_manual_record_outlined,
          label: l10n.recordNow,
          onTap: () {
            unawaited(widget.session.recordings.recordNow(_current));
            _closeMenu();
          },
        ),
      if (!isDesktop && !tv)
        (
          key: const Key('player.lock'),
          icon: Icons.lock_outline,
          label: l10n.playerLock,
          onTap: () {
            _closeMenu();
            setState(() => _locked = true);
            _showUnlock();
          },
        ),
      if (widget.session.together.peer.value != null)
        (
          key: const Key('player.together'),
          icon: Icons.group_off_outlined,
          label: l10n.togetherStop,
          onTap: () {
            _closeMenu();
            widget.session.together.stop();
          },
        )
      else if (Together.possible(_current) &&
          canPlayOn(widget.session, _current))
        (
          key: const Key('player.together'),
          icon: Icons.group_outlined,
          label: l10n.together,
          onTap: () {
            _closeMenu();
            unawaited(_watchTogether());
          },
        ),
      if (tv && canPlayOn(widget.session, _current))
        (
          key: const Key('player.playOn'),
          icon: Icons.devices,
          label: l10n.playOn,
          onTap: _playOn,
        ),
      if (tv && castable(_current))
        (
          key: const Key('player.cast'),
          icon: Icons.cast,
          label: l10n.castTo,
          onTap: () => showCastSheet(context, widget.session, _current),
        ),
    ];
  }

  /// Unlock, shown for a moment after a tap or Back while [_locked].
  /// Watch together (together.dart): picks the device and says what it takes, as each one plays its own stream.
  Future<void> _watchTogether() async {
    final l10n = AppLocalizations.of(context);
    final peer = await pickPeer(context, widget.session, l10n.together);
    if (peer == null || !mounted) return;
    widget.session.together.start(peer);
    _note(l10n.togetherWith(peer.device.name));
  }

  void _onTogetherEnded() {
    final peer = widget.session.together.ended.value;
    if (peer == null || !mounted) return;
    _note(AppLocalizations.of(context).togetherEnded(peer.device.name));
  }

  void _note(String text) => ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  bool _unlockShown = false;
  Timer? _unlockTimer;
  void _showUnlock() {
    _unlockTimer?.cancel();
    _unlockTimer = Timer(_controlsTime, () {
      if (mounted) setState(() => _unlockShown = false);
    });
    setState(() => _unlockShown = true);
  }

  /// media_kit's desktop controls without their Up/Down (volume) and Esc, which switch channels and leave here.
  /// The bottom area is ours ([_bottomArea]): the seek bar over the whole width, then transport at the left and the
  /// utilities at the right, as desktop players have it (no centre buttons: a click on the picture pauses).
  MaterialDesktopVideoControlsThemeData get _desktopControls {
    final p = widget.session.player;
    void seek(int secs) => _shiftable
        ? _shift(secs.toDouble())
        : p.seek(p.state.position + Duration(seconds: secs));
    return MaterialDesktopVideoControlsThemeData(
      bufferingIndicatorBuilder: _noSpinner,
      // Paused by the user: the controls stay, with where it stands (behind live, Live) and how to go on. So they do
      // beside the open panel, which their buttons switch.
      holdVisible: _paused || _menu != null,
      controlsHoverDuration: _controlsTime,
      // The mouse pointer goes with the controls (media_kit's default leaves it on the picture) and is back with
      // the first movement.
      hideMouseOnControlsRemoval: true,
      displaySeekBar: false,
      buttonBarHeight: _barHeight + (_seekable ? _seekRowHeight : 0),
      // The bottom area spans the full width: its scrim reaches both edges and it pads itself (_bottomArea).
      bottomButtonBarMargin: EdgeInsets.zero,
      bottomButtonBar: [
        _bottomArea(
          desktop: true,
          transport: [
            _pauseButton(),
            // A narrow window (below 600) has no room for these beside behind-live and Live: J/L and the arrows seek,
            // M mutes and the scroll wheel sets the volume.
            if (MediaQuery.sizeOf(context).width >= 600) ...[
              if (_seekable) ...[
                _skipButton(desktop: true, secs: -_skip),
                _skipButton(desktop: true, secs: _skip),
              ],
              if (hasNext(_current)) _nextButton(desktop: true),
              const MaterialDesktopVolumeButton(),
            ],
          ],
        ),
      ],
      keyboardShortcuts: {
        // Ours, not media_kit's playOrPause: only a pause by the user moves timeshift off live (media_kit reports
        // "not playing" at every stream start too), and the watchdog must know a pause isn't a stall.
        const SingleActivator(LogicalKeyboardKey.mediaPlayPause): _togglePause,
        const SingleActivator(LogicalKeyboardKey.space): _togglePause,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => seek(-2),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => seek(2),
        // J/L as on most players; I shows the stream facts (_facts).
        const SingleActivator(LogicalKeyboardKey.keyJ): () => seek(-_skip),
        const SingleActivator(LogicalKeyboardKey.keyL): () => seek(_skip),
      },
    );
  }

  /// Phone and tablet controls (owner decision: the streaming apps' layout): play/pause big in the centre between
  /// −10 s and +10 s, the bottom area as on desktop ([_bottomArea]), plus the player gestures (Settings → Playback).
  MaterialVideoControlsThemeData get _mobileControls {
    return withGestures(
      MaterialVideoControlsThemeData(
        bufferingIndicatorBuilder: _noSpinner,
        holdVisible: _paused || _menu != null, // as on desktop
        controlsHoverDuration: _controlsTime,
        displaySeekBar: false,
        buttonBarHeight: _barHeight + (_seekable ? _seekRowHeight : 0),
        // No dim over the whole picture: the top and bottom bars bring their own scrims (_TopBar, _bottomArea).
        backdropColor: const Color(0x00000000),
        bottomButtonBarMargin: EdgeInsets.zero, // as on desktop
        // The vendored media_kit keeps this bar while buffering (third_party/README.md).
        primaryButtonBar: [
          if (_seekable) _skipButton(desktop: false, secs: -_skip),
          const SizedBox(width: Tokens.space * 5),
          _pauseButton(size: _upright ? 40 : 56),
          const SizedBox(width: Tokens.space * 5),
          if (_seekable) _skipButton(desktop: false, secs: _skip),
        ],
        bottomButtonBar: [_bottomArea(desktop: false, transport: const [])],
      ),
      enabled: _gestures,
      vod: _current.kind != ItemKind.live,
      shiftable: _shiftable,
      // media_kit counts 10 s per double tap (more in a row add up); ours is the chosen length.
      onSeek: (delta) => _seekBy(delta.inSeconds * _skip ~/ 10),
    );
  }

  /// The button row's height, and the seek row's above it (media_kit's seek bar is that tall).
  double get _barHeight => _upright ? 48 : 56;
  double get _seekRowHeight => _upright ? 24 : 36;

  /// A movie, an episode or a channel with timeshift: something to seek in.
  bool get _seekable => _shiftable || _current.kind != ItemKind.live;

  /// The bottom of the player, the same on every touch and mouse player: the seek bar over the whole width (a movie's
  /// or the back buffer's), below it [transport] (desktop: play/pause, ±10 s, volume), where it stands (a movie's time,
  /// LIVE, or how far behind with Go live) and at the other side audio and subtitles, the tune sheet, Stop and
  /// fullscreen. A phone held in the left hand ([Reach.leftThumb]) gets the row mirrored, the utilities at its thumb.
  /// Debugging: a button missing here is usually one whose condition (_seekable, _hasTracks) was false at build.
  Widget _bottomArea({required bool desktop, required List<Widget> transport}) {
    final mirrored = Reach.leftThumb(context);
    final row = [
      ...transport,
      // The free space between the sides; the label shrinks a little only where it doesn't fit (a phone-sized
      // window behind live: fonts differ by a few pixels between machines, so no fixed width holds everywhere).
      Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.space / 2),
          child: Align(
            alignment: mirrored
                ? AlignmentDirectional.centerEnd
                : AlignmentDirectional.centerStart,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              // Only this label (and the timeshift bar, the remote's controls) follows the clock: behind live counts
              // up while paused or rewound. EverySecond rebuilds just them, not the whole player.
              child: EverySecond(builder: (_) => _whereLabel(desktop: desktop)),
            ),
          ),
        ),
      ),
      ..._utilityButtons(desktop: desktop),
    ];
    // The bar's own scrim, rising from the bottom edge (media_kit's margins are zero, so it spans the full width);
    // the content keeps media_kit's former side margins.
    return Expanded(
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [_scrim, Color(0x00000000)],
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.space * 2),
          child: Column(
            children: [
              if (_seekable)
                SizedBox(
                  height: _seekRowHeight,
                  child: EverySecond(
                    builder: (_) => _shiftable ? _timeshiftBar() : _filmBar(),
                  ),
                ),
              SizedBox(
                height: _barHeight,
                child: Row(children: mirrored ? row.reversed.toList() : row),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// A movie's or episode's time; on a live channel LIVE, or with timeshift behind live how far and Go live.
  Widget _whereLabel({required bool desktop}) {
    if (_current.kind != ItemKind.live) {
      return desktop
          ? const MaterialDesktopPositionIndicator()
          : const MaterialPositionIndicator();
    }
    final l10n = AppLocalizations.of(context);
    final behind = _shiftable
        ? _liveEdge.behind(_position, DateTime.now(), slack: _slack)
        : 0;
    if (behind == 0) {
      return Row(
        key: const Key('player.liveBadge'),
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.circle, size: 10, color: Colors.red),
          const SizedBox(width: Tokens.space),
          Text(
            l10n.playerLiveBadge,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(color: Colors.white),
          ),
        ],
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          behindLabel(behind),
          key: const Key('player.behind'),
          style: Theme.of(context).textTheme.titleMedium
              ?.copyWith(color: Colors.white),
        ),
        const SizedBox(width: Tokens.space),
        FilledButton.tonalIcon(
          key: const Key('player.live'),
          // Compact: it shares the row with the utilities on a phone.
          style: FilledButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: Tokens.space * 1.5),
          ),
          onPressed: _goLive,
          icon: const Icon(Icons.skip_next),
          label: Text(l10n.goLive),
        ),
      ],
    );
  }

  /// A movie's or episode's seek bar, with the time and a small picture under the pointer.
  Widget _filmBar() {
    final st = widget.session.player.state;
    return SeekBar(
      key: const Key('player.seekBar'),
      position: st.position.inSeconds,
      buffer: widget.session.bufferedTo,
      duration: st.duration.inSeconds,
      step: _skip,
      preview: _previews.at,
      onSeek: (secs) => widget.session.player.seek(Duration(seconds: secs)),
    );
  }

  /// "2024 · 1 h 52 min · 4K · ends 22:14": a movie's or episode's line under its name; '' for a channel.
  String _factsLine(AppLocalizations l10n) {
    if (_current.kind == ItemKind.live) return '';
    final st = widget.session.player.state;
    final left = (st.duration - st.position).inSeconds / st.rate;
    return [
      if (_current.year > 0) '${_current.year}',
      if (st.duration > Duration.zero) hoursMinutes(st.duration.inSeconds),
      // By the width: films are cut to 2.39:1, so a 4K one has 1600 lines.
      if ((st.width ?? 0) >= 3800) '4K' else if ((st.width ?? 0) >= 1900) 'HD',
      if (st.duration > Duration.zero && left > 0 && left.isFinite)
        l10n.playerEndsAt(
          clockText(DateTime.now().add(Duration(seconds: left.round()))),
        ),
    ].join(' · ');
  }

  /// The seek bar over the back buffer: from the window's start (or the stream's) to live.
  Widget _timeshiftBar() {
    final now = DateTime.now();
    final e = _liveEdge;
    final live = e.live(now) ?? _position;
    final from = e.earliest(widget.session.timeshiftWindow.value, now);
    // Looks like the bar for movies (SeekBar): the same track, a small thumb.
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: SeekBar.track,
        inactiveTrackColor: Colors.white24,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
      ),
      child: DpadSlider(
        slider: Slider(
          key: const Key('player.timeshift'),
          min: from,
          max: live > from ? live : from + 1,
          value: _position.clamp(from, live > from ? live : from + 1),
          onChanged: (v) => _seekTo(v),
        ),
      ),
    );
  }

  /// The dark of the scrims behind the top and bottom bars (about 60 % black at the edge, fading to the picture).
  static const _scrim = Color(0x99000000);

  /// The top bar's title: the logo, the name and, on a live channel, what's on now (smaller, dimmer; nothing where
  /// the guide has no data).
  Widget _title() {
    final text = Theme.of(context).textTheme;
    final now = _current.kind == ItemKind.live
        ? _nowNext[_current.key]?.now?.title
        : null;
    final title = Row(
      children: [
        Logo.item(_current, size: 32),
        const SizedBox(width: Tokens.space),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // A channel's quality tags (HD, 4K) tell its copies apart; a film's show on its page.
              ChannelName(
                _current,
                tags: _tags && _current.kind == ItemKind.live,
                style: text.titleMedium?.copyWith(color: Colors.white),
              ),
              if (now != null)
                Text(
                  now,
                  key: const Key('player.nowTitle'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(color: Colors.white70),
                ),
              if (_current.kind != ItemKind.live)
                EverySecond(
                  builder: (context) => Text(
                    _factsLine(AppLocalizations.of(context)),
                    key: const Key('player.filmFacts'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(color: Colors.white70),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
    final open = _programmeSheet;
    return open == null
        ? title
        : InkWell(
            key: const Key('player.programme'),
            onTap: open,
            child: title,
          );
  }

  void _playOn() {
    final it = _current;
    // A live channel starts live there; a movie where it stands here.
    playOn(
      context,
      widget.session,
      it,
      pos: it.kind == ItemKind.live ? 0 : _position,
    );
  }

  /// The top row's right side (owner decision, as popular services have it): Play on (another paired app answers),
  /// picture-in-picture (the desktop's mini window; Apple's floating window on iOS, and on the Mac for AVPlayer's
  /// live channels) and Cast. Each was in the tune sheet before; the keys stayed.
  List<Widget> _topActions(AppLocalizations l10n) => [
    ValueListenableBuilder(
      valueListenable: widget.session.devices.reachable,
      builder: (context, _, _) => canPlayOn(widget.session, _current)
          ? IconButton(
              key: const Key('player.playOn'),
              style: glassButtonStyle,
              tooltip: l10n.playOn,
              icon: const Icon(Icons.devices),
              onPressed: _playOn,
            )
          : const SizedBox.shrink(),
    ),
    // One picture-in-picture button: Apple's floating window where what plays can use it, else the desktop's small
    // window (the Mac with Apple's player showed both).
    if (isDesktop && !widget.session.onAvPlayer.value && !_full)
      IconButton(
        key: const Key('player.mini'),
        style: glassButtonStyle,
        tooltip: l10n.miniPlayer,
        icon: const Icon(Icons.picture_in_picture_alt),
        onPressed: _toggleMini,
      ),
    if (widget.session.onAvPlayer.value || (isApple && !isDesktop))
      IconButton(
        key: const Key('player.applePip'),
        style: glassButtonStyle,
        tooltip: l10n.miniPlayer,
        icon: const Icon(Icons.picture_in_picture_alt),
        onPressed: _startPip,
      ),
    if (castable(_current))
      IconButton(
        key: const Key('player.cast'),
        style: glassButtonStyle,
        tooltip: l10n.castTo,
        icon: const Icon(Icons.cast),
        onPressed: () => showCastSheet(context, widget.session, _current),
      ),
  ];

  Future<void> _togglePause() async {
    await widget.session.userPause(!_paused);
  }

  /// Paused or playing again, here or from outside (lock screen, floating window, menu bar).
  void _onPaused() {
    if (_paused && _shiftable) {
      _liveEdge.detach(); // paused: live moves on without us
    }
    if (!mounted) return;
    // A remote's pause (its play/pause key) shows the controls: where it stands and how to go on.
    setState(() => _remote = _remote || (_paused && _remoteKeys && !_panel));
  }

  /// One button of the player's bars, with its name as tooltip and for screen readers. [on]: what it opens is open
  /// (or subtitles show): in the accent.
  Widget _barButton({
    required bool desktop,
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    bool on = false,
  }) {
    final i = Icon(icon, semanticLabel: label);
    final colour = on ? Theme.of(context).colorScheme.primary : null;
    return Tooltip(
      message: label,
      child: desktop
          ? MaterialDesktopCustomButton(
              key: key,
              icon: i,
              iconColor: colour,
              onPressed: onPressed,
            )
          : MaterialCustomButton(
              key: key,
              icon: i,
              iconColor: colour,
              onPressed: onPressed,
            ),
    );
  }

  /// Play/pause, filled with the accent: the one button everybody looks for. Ours, not media_kit's (see the keyboard
  /// shortcuts above).
  Widget _pauseButton({double size = 28}) {
    final l10n = AppLocalizations.of(context);
    final label = _paused ? l10n.playerPlay : l10n.playerPause;
    return IconButton.filled(
      key: const Key('player.pause'),
      tooltip: label,
      iconSize: size,
      icon: Icon(
        _paused ? Icons.play_arrow : Icons.pause,
        semanticLabel: label,
      ),
      onPressed: _togglePause,
    );
  }

  /// Back or forward by the chosen length (Settings): in a movie, or inside timeshift's back buffer ([_seekBy], as
  /// the remote's keys). Material draws 5, 10 and 30 into the icon; 15 stands beside it.
  Widget _skipButton({required bool desktop, required int secs}) {
    final l10n = AppLocalizations.of(context);
    final back = secs < 0;
    final n = secs.abs();
    final icon = Icon(switch ((n, back)) {
      (5, true) => Icons.replay_5,
      (5, false) => Icons.forward_5,
      (10, true) => Icons.replay_10,
      (10, false) => Icons.forward_10,
      (30, true) => Icons.replay_30,
      (30, false) => Icons.forward_30,
      (_, true) => Icons.fast_rewind,
      (_, false) => Icons.fast_forward,
    }, semanticLabel: back ? l10n.playerBack(n) : l10n.playerForward(n));
    return IconButton(
      key: Key(back ? 'player.back10' : 'player.forward10'),
      style: desktop
          ? IconButton.styleFrom(foregroundColor: Colors.white)
          : glassButtonStyle,
      tooltip: back ? l10n.playerBack(n) : l10n.playerForward(n),
      iconSize: desktop ? 28 : 36,
      icon: n == 15
          ? Row(mainAxisSize: MainAxisSize.min, children: [icon, Text('$n')])
          : icon,
      onPressed: () => _seekBy(secs),
    );
  }

  void _say(String text) =>
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(text)));

  /// The next episode, without waiting for the end.
  Widget _nextButton({required bool desktop}) => _barButton(
    desktop: desktop,
    key: const Key('player.next'),
    icon: Icons.skip_next,
    label: AppLocalizations.of(context).nextEpisode,
    onPressed: _nextEpisode,
  );

  Future<void> _nextEpisode() async {
    final key = _current.key;
    final UpNext? next;
    try {
      next = await widget.session.episodeAfter(_current);
    } catch (e) {
      // The broadcaster doesn't answer (the provider's episodes come from the database).
      if (mounted) _say(AppLocalizations.of(context).syncFailed('$e'));
      return;
    }
    if (!mounted || _current.key != key) {
      return; // stopped or switched meanwhile
    }
    if (next != null) {
      await widget.session.playNext(next);
    } else {
      _say(AppLocalizations.of(context).lastEpisode);
    }
  }

  /// The running speed ("1.25×"), with the others one tap away.
  Widget _speedButton() => StreamBuilder<double>(
    stream: widget.session.player.stream.rate,
    builder: (context, _) {
      final rate = widget.session.player.state.rate;
      return PopupMenuButton<double>(
        key: const Key('player.speedButton'),
        tooltip: AppLocalizations.of(context).playbackSpeed,
        initialValue: rate,
        onSelected: widget.session.setSpeed,
        itemBuilder: (_) => [
          for (final r in speeds)
            PopupMenuItem(value: r, child: Text(speedLabel(r))),
        ],
        child: Padding(
          padding: const EdgeInsets.all(Tokens.space),
          child: Text(
            speedLabel(rate),
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(color: Colors.white),
          ),
        ),
      );
    },
  );

  /// The bottom row's utilities, in this order on every form factor: episodes, audio and subtitles (when the stream
  /// has any), speed, the panel's More, Stop, fullscreen. An upright phone has the first ones below the picture
  /// ([_belowActions]).
  List<Widget> _utilityButtons({required bool desktop}) {
    final l10n = AppLocalizations.of(context);
    final p = widget.session.player;
    final roomy = MediaQuery.sizeOf(context).width >= 600;
    return [
      if (!_upright) ...[
        if (_current.kind == ItemKind.episode)
          _barButton(
            desktop: desktop,
            key: const Key('player.episodes'),
            icon: Icons.format_list_numbered,
            label: l10n.playerEpisodes,
            on: _menu == PlayerTab.episodes,
            onPressed: () => _toggleMenu(PlayerTab.episodes),
          ),
        StreamBuilder<Tracks>(
          stream: p.stream.tracks,
          initialData: p.state.tracks,
          builder: (context, snap) => _hasTracks(snap.data!)
              ? _barButton(
                  desktop: desktop,
                  key: const Key('player.tracks'),
                  icon: Icons.subtitles_outlined,
                  label: l10n.playerTracks,
                  on: _menu == PlayerTab.subtitles || _menu == PlayerTab.audio,
                  onPressed: () => _toggleMenu(PlayerTab.subtitles),
                )
              : const SizedBox.shrink(),
        ),
        if (roomy && _current.kind != ItemKind.live) _speedButton(),
        _barButton(
          desktop: desktop,
          key: const Key('player.buffer'),
          icon: Icons.tune,
          label: l10n.playerMore,
          on: _menu == PlayerTab.more || _menu == PlayerTab.picture,
          onPressed: () => _toggleMenu(PlayerTab.more),
        ),
      ],
      _barButton(
        desktop: desktop,
        key: const Key('player.stop'),
        icon: Icons.stop,
        label: l10n.stop,
        onPressed: _stop,
      ),
      desktop
          ? const MaterialDesktopFullscreenButton()
          : const MaterialFullscreenButton(),
    ];
  }

  /// An upright phone (not in fullscreen, not for an upright video): the picture at the top, the rest below it.
  bool get _upright {
    final size = MediaQuery.sizeOf(context);
    return !TvScope.of(context) &&
        !_full &&
        size.width < 600 &&
        size.height > size.width * 1.25 &&
        (_pictureRatio ?? 16 / 9) >= 1;
  }

  /// The chips below the picture on an upright phone.
  List<PanelAction> _belowActions(AppLocalizations l10n) {
    final it = _current;
    return [
      if (_hasTracks(widget.session.player.state.tracks))
        (
          key: const Key('player.tracks'),
          icon: Icons.subtitles_outlined,
          label: l10n.playerTracks,
          onTap: () => _toggleMenu(PlayerTab.subtitles),
        ),
      if (hasNext(it))
        (
          key: const Key('player.next'),
          icon: Icons.skip_next,
          label: l10n.nextEpisode,
          onTap: _nextEpisode,
        )
      else
        (
          key: const Key('player.favourite'),
          icon: widget.session.favourites.contains(it.key)
              ? Icons.star
              : Icons.star_border,
          label: l10n.favourite,
          onTap: () => setState(() => widget.session.toggleFavourite(it)),
        ),
      (
        key: const Key('player.buffer'),
        icon: Icons.tune,
        label: l10n.playerMore,
        onTap: () => _toggleMenu(PlayerTab.more),
      ),
    ];
  }

  /// Below the picture: the open menu, else what plays with its actions and the list to go on with.
  Widget _below(AppLocalizations l10n) => _menu != null
      ? _menuPanel(l10n)
      : PlayerBelow(
          // A film's plot is asked per title.
          key: ValueKey(_current.key),
          session: widget.session,
          item: _current,
          nowNext: _nowNext[_current.key],
          facts: () => _factsLine(l10n),
          actions: _belowActions(l10n),
          onProgramme: _programmeSheet,
          channels: _current.kind == ItemKind.live && _channels.length > 1
              ? _ChannelPanel(
                  session: widget.session,
                  channels: _channels,
                  current: _current,
                  nowNext: _nowNext,
                  embedded: true,
                  onPick: (c, _) => _switchTo(c),
                )
              : null,
        );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    // Turned upright with the channel list open: the page below the picture has it now.
    if (_panel && _upright) _panel = false;
    // The overlays below keep the screen's padding (a notch, a TV's overscan margin, TvScope.overscan) clear.
    // A remote's Back (Android TV, phones) arrives as the system's pop, not as Escape: route it through _back too,
    // so it closes the channel list or leaves D-pad mode first instead of the whole player.
    return PopScope(
      canPop:
          !_panel &&
          !_remote &&
          !_guide &&
          !_backSwitches &&
          !_full &&
          !_locked &&
          !_nextUpOfferKeys &&
          _menu == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): _back,
          const SingleActivator(LogicalKeyboardKey.keyP): _toggleMini,
          const SingleActivator(LogicalKeyboardKey.keyF): _toggleFull,
          const SingleActivator(LogicalKeyboardKey.space): _togglePause,
          const SingleActivator(LogicalKeyboardKey.keyS): _stop,
          if (isDesktop)
            const SingleActivator(LogicalKeyboardKey.keyM): _toggleMute,
          if (isDesktop)
            const SingleActivator(LogicalKeyboardKey.keyI): () =>
                setState(() => _facts = !_facts),
          // Only while the channel list is closed: inside it these keys move the focus and pick a channel.
          if (!_panel &&
              !_remote &&
              !_guide &&
              _menu == null &&
              !_nextUpKeys) ...{
            const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                _tvLive ? _openPanel() : _zap(-1),
            // A movie or episode has nothing to zap: with a remote, Down brings up its controls; so does a live
            // channel on TV, which zaps through its list.
            const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                _tvLive || (_remoteKeys && _current.kind != ItemKind.live)
                ? _controls()
                : _zap(1),
            // A remote's channel keys: CH+ is the next one, as on a TV (Up is the one above in the list).
            const SingleActivator(LogicalKeyboardKey.channelUp): () => _zap(1),
            const SingleActivator(LogicalKeyboardKey.channelDown): () =>
                _zap(-1),
            const SingleActivator(LogicalKeyboardKey.mediaLast): _lastChannel,
            // The remote's digits pick a channel by number (_digit).
            if (_channels.length > 1)
              for (final (i, keys) in _digitKeys.indexed)
                for (final k in keys) SingleActivator(k): () => _digit(i),
            const SingleActivator(LogicalKeyboardKey.backspace): _lastChannel,
            // A remote's OK, held OK and the menu key are LongOk's (below); the desktop's Enter opens the list.
            if (!_remoteKeys) ...{
              const SingleActivator(LogicalKeyboardKey.enter): _ok,
              const SingleActivator(LogicalKeyboardKey.select): _ok,
            },
            const SingleActivator(LogicalKeyboardKey.info): _controls,

            // The D-pad on TV (and arrow keys on phones): timeshift 10 s per press, a movie or episode scrubs with
            // growing steps in the seek bar (_scrubFromPicture); desktop keeps media_kit's 2 s.
            if (_remoteKeys && _current.kind != ItemKind.live) ...{
              const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                  _scrubFromPicture(-1),
              const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                  _scrubFromPicture(1),
            } else if (_remoteKeys && _shiftable && !_backupKeys) ...{
              const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                  _seekBy(-_skip),
              const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                  _seekBy(_skip),
            },
          },
        },
        // A remote: OK is the channel list (live, TV) or the controls; held OK or the menu key (≡, the game pad's A
        // too) the controls. Only while the picture itself has the focus: the controls and lists take OK themselves.
        child: LongOk(
          enabled:
              _remoteKeys &&
              !_panel &&
              !_remote &&
              !_guide &&
              _menu == null &&
              !_nextUpKeys &&
              !_backupKeys,
          onTap: _ok,
          onLong: _controls,
          child: Focus(
            focusNode: _rootFocus,
            autofocus: true,
            child: ListenableBuilder(
              // The engine too: its picture is another controller (session.video).
              listenable: Listenable.merge([
                widget.session.pictureMode,
                widget.session.pictureRoute,
                widget.session.onAvPlayer,
                widget.session.pictureFormat,
              ]),
              builder: (context, _) => widget.session.pictureMode.value
                  ? _pictureOnly(l10n)
                  // Apple's player is a native view, which Flutter's blur can't read: still glass over it.
                  : GlassStill(
                      on: widget.session.onAvPlayer.value,
                      child: Scaffold(
                        // The page below shows around the shrinking player.
                        backgroundColor: _morph == null
                            ? Colors.black
                            : Colors.transparent,
                        // The top bar fades out after 3 s without a touch, mouse movement or key (owner decision: the
                        // picture comes first); paused, with the channel list open or the focus in it, it stays.
                        body: ActivityScope(
                          hideAfter: _controlsTime,
                          builder: (context, active) => _page(context, active),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }

  /// The picture with everything over it ([_stage]), on an upright phone with the rest of the page below it. One
  /// tree for both, so turning the phone or going fullscreen keeps the same Video.
  Widget _page(BuildContext context, bool active) {
    final l10n = AppLocalizations.of(context);
    final screen = MediaQuery.of(context);
    final upright = _upright;
    final top = upright ? screen.padding.top : 0.0;
    final height = upright ? screen.size.width * 9 / 16 : screen.size.height;
    // What lies over the picture measures itself by the picture's box.
    final stage = MediaQuery(
      data: upright
          ? screen.copyWith(
              size: Size(screen.size.width, height),
              padding: EdgeInsets.zero,
            )
          : screen,
      child: AppFullscreen(
        on: _full,
        onToggle: _toggleFull,
        child: Builder(
          builder: (context) => _stage(context, l10n, active, upright),
        ),
      ),
    );
    final below = !upright
        ? null
        : MediaQuery.removePadding(
            context: context,
            removeTop: true,
            child: _below(l10n),
          );
    final lock = !_locked
        ? null
        : Positioned.fill(
            child: GestureDetector(
              key: const Key('player.locked'),
              behavior: HitTestBehavior.opaque,
              onTap: _showUnlock,
              child: Center(
                child: !_unlockShown
                    ? null
                    : FilledButton.icon(
                        key: const Key('player.unlock'),
                        icon: const Icon(Icons.lock_open),
                        label: Text(l10n.playerUnlock),
                        onPressed: () => setState(() => _locked = false),
                      ),
              ),
            ),
          );
    if (_morph case final route?) {
      return PlayerMorph(
        route: route,
        stage: Rect.fromLTWH(0, top, screen.size.width, height),
        ratio: widget.session.pictureFormat.value.boxFit == BoxFit.contain
            ? _pictureRatio
            : null,
        picture: _stagePull(stage),
        below: below,
        over: lock,
      );
    }
    return Stack(
      children: [
        Positioned(top: top, left: 0, right: 0, height: height, child: stage),
        if (below != null)
          Positioned(
            top: top + height,
            left: 0,
            right: 0,
            bottom: 0,
            child: below,
          ),
        ?lock,
      ],
    );
  }

  /// The picture and what lies over it.
  Widget _stage(
    BuildContext context,
    AppLocalizations l10n,
    bool active,
    bool upright,
  ) {
    final adapter = widget.session.adapter;
    final tv = TvScope.of(context);
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    // The panel beside the picture: above the bar, or over the whole height where there is little (a phone on its
    // side, TV); a small window gives it everything.
    final beside = _menu != null && !upright;
    final low = tv || size.height < 500;
    final panelWidth = tv ? TvScope.panelWidth : 380.0;
    final narrow = size.width < 600;
    final picture = _guide ? _guidePicture(context) : Offset.zero & size;
    final layers = Stack(
      children: [
        // The guide overlay (TV): over the whole screen but the picture's corner.
        if (_guide)
          Positioned.fill(
            // Material, not a ColoredBox: the group list's tiles paint their selection on it.
            child: Material(
              color: Theme.of(context).colorScheme.surface,
              child: SafeArea(
                child: GuideScreen(
                  key: const Key('player.guide'),
                  session: widget.session,
                  start: _current,
                  played: _closeGuide,
                  picture: _guidePicture(context).size,
                ),
              ),
            ),
          ),
        AnimatedPositioned.fromRect(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : Tokens.motion,
          curve: Curves.easeOutCubic,
          rect: picture,
          child: MaterialVideoControlsTheme(
            normal: _mobileControls,
            fullscreen: _mobileControls,
            child: MaterialDesktopVideoControlsTheme(
              normal: _desktopControls,
              fullscreen: _desktopControls,
              child: _picture(
                // TV: no touch bar; the remote's own controls (RemoteControls) replace it.
                controls: tv || _locked || _moving
                    ? NoVideoControls
                    : AdaptiveVideoControls,
                format: widget.session.pictureFormat.value,
                // Beside the open panel, not under it.
                subtitles: _subtitlesIn(
                  picture.height,
                  beside && !narrow ? panelWidth + Tokens.space * 2 : 0,
                ),
              ),
            ),
          ),
        ),
        // A tap or click outside an open menu or channel list only closes it, without toggling pause or media_kit's
        // controls underneath. Below _TopBar (its buttons stay clickable) and below both panels; on an upright phone
        // the menu sits below the picture (_below), so tapping the picture closes it.
        if (!tv && (_menu != null || _panel))
          Positioned.fill(
            child: GestureDetector(
              key: const Key('player.outside'),
              behavior: HitTestBehavior.opaque,
              onTap: _menu != null ? _closeMenu : _closePanel,
            ),
          ),
        // TV: its buttons are in the remote's controls.
        if (!tv && !_locked)
          _TopBar(
            shown: active || _paused || _panel || _menu != null,
            // A scrim from the top instead of a dim over the whole picture: the title and buttons
            // read on any picture, the picture stays bright.
            child: DecoratedBox(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [_scrim, Color(0x00000000)],
                ),
              ),
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(Tokens.space),
                  // Back, the title and what leaves the device (as the streaming apps have it);
                  // the playback controls are in the bottom bar (_bottomArea).
                  child: Row(
                    children: [
                      IconButton(
                        key: const Key('player.back'),
                        style: glassButtonStyle,
                        tooltip: l10n.back,
                        icon: const Icon(Icons.arrow_back),
                        onPressed: _back,
                      ),
                      const SizedBox(width: Tokens.space),
                      // Below the picture on an upright phone, with more beside it.
                      Expanded(
                        child: upright ? const SizedBox.shrink() : _title(),
                      ),
                      ..._topActions(l10n),
                    ],
                  ),
                ),
              ),
            ),
          ),
        // A D-pad can't bring media_kit's bar up (it takes a tap): OK brings these up instead.
        if (_remote && !_panel) ...[
          // The clock, as on a set-top box.
          Positioned(
            top: pad.top + Tokens.space * 2,
            right: pad.right + Tokens.space * 3,
            child: EverySecond(
              builder: (context) => Text(
                clockText(DateTime.now()),
                key: const Key('player.clock'),
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  color: Colors.white,
                  shadows: const [Shadow(blurRadius: 8)],
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: EverySecond(builder: (_) => _remoteControls(l10n)),
          ),
        ],
        // Skip recap and Skip intro: while one runs whose end is known (OK does it too).
        Positioned(
          right: Tokens.space * 2 + MediaQuery.paddingOf(context).right,
          bottom:
              _controlsHeight +
              Tokens.space * 2 +
              MediaQuery.paddingOf(context).bottom,
          child: EverySecond(
            builder: (_) => switch (_skipOffer) {
              final offer? => FilledButton.icon(
                key: const Key('player.skipIntro'),
                icon: const Icon(Icons.skip_next),
                label: Text(offer.recap ? l10n.skipRecap : l10n.skipIntro),
                onPressed: () => _skipTo(offer),
              ),
              null => const SizedBox.shrink(),
            },
          ),
        ),
        if (widget.session.nextUp.value case final next?)
          Positioned(
            right: Tokens.space * 2 + MediaQuery.paddingOf(context).right,
            bottom: _controlsHeight + MediaQuery.paddingOf(context).bottom,
            child: NextUpCard(
              // The countdown after an offer is a new card, which takes the focus anew.
              key: ValueKey(next.seconds == null),
              next: next,
              // Not away from controls or a list that are open.
              focused:
                  _nextUpKeys &&
                  !_panel &&
                  !_remote &&
                  !_guide &&
                  _menu == null,
              onPlay: widget.session.nextUp.playNow,
              onCancel: widget.session.nextUp.cancel,
            ),
          ),
        // An upright phone has all of it below the picture.
        if (_banner && !_panel && !_remote && !_guide && !beside && !upright)
          Positioned(
            // Above the controls and the buffer readout, so all can show at once.
            bottom:
                _controlsHeight +
                (_readout || _buffering ? Tokens.space * 3 : 0) +
                MediaQuery.paddingOf(context).bottom,
            left: Tokens.space * 2 + MediaQuery.paddingOf(context).left,
            right: Tokens.space * 2 + MediaQuery.paddingOf(context).right,
            child: ValueListenableBuilder<int>(
              valueListenable: widget.session.overlayTranslucency,
              builder: (context, percent, _) => NowNextBanner(
                channel: _current,
                nowNext: _nowNext[_current.key],
                // Keys are named where there are keys: not on a phone or tablet.
                showHint: _channels.length > 1 && (tv || isDesktop),
                tv: tv,
                translucency: percent,
                tags: _tags,
              ),
            ),
          ),
        if (_panel && !upright)
          Positioned(
            // Below the top bar; on TV there is none, only the overscan margin.
            top: tv ? MediaQuery.paddingOf(context).top : 72,
            // The overscan margin too: its last row sat in it on TV (the screen check).
            bottom: Tokens.space * 2 + MediaQuery.paddingOf(context).bottom,
            right: Tokens.space * 2 + MediaQuery.paddingOf(context).right,
            // TV: the groups beside the channels (the channels keep 380).
            width: tv ? GroupColumn.width + 380 : 360,
            // Positioned clear of the screen's edges already: the rows inside would add the
            // screen's padding again (a TV's 48 px overscan per side, through ListTile's SafeArea).
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              removeBottom: true,
              removeLeft: true,
              removeRight: true,
              child: _ChannelPanel(
                session: widget.session,
                groups: tv,
                channels: _channels,
                current: _current,
                nowNext: _nowNext,
                onPick: (c, list) {
                  widget.session.zapList = list;
                  _closePanel();
                  _switchTo(c);
                },
              ),
            ),
          ),
        // Below the top bar's height, at the left (the number card is at the right).
        if (_facts)
          Positioned(
            left: Tokens.space * 2 + MediaQuery.paddingOf(context).left,
            top: Tokens.space * 9 + MediaQuery.paddingOf(context).top,
            child: StreamFactsLine(
              read: (l10n) => streamFactsLine(widget.session, l10n),
            ),
          ),
        if (_digits.isNotEmpty)
          Positioned(
            top: Tokens.space * 3 + MediaQuery.paddingOf(context).top,
            right: Tokens.space * 3 + MediaQuery.paddingOf(context).right,
            child: Glass(
              key: const Key('player.number'),
              tint: _overVideo(context),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.space * 3,
                  vertical: Tokens.space,
                ),
                child: DigitsPreview(
                  digits: _digits,
                  tags: _tags,
                  channel: channelByNumber(_channels, int.parse(_digits)),
                ),
              ),
            ),
          ),
        // Buffered seconds vs. the target: while buffering always ("Buffering 3 / 8 s"), else if switched
        // on ("Buffer 9 / 8 s"). Above the controls: on them it took Stop's clicks. Hidden under the
        // channel list, which reaches that corner on a phone (the screen check found them overlapping).
        if ((_readout || _buffering) && !_panel)
          Positioned(
            left: Tokens.space * 2 + MediaQuery.paddingOf(context).left,
            bottom: _controlsHeight + MediaQuery.paddingOf(context).bottom,
            child: _BufferBuilder(
              session: widget.session,
              builder: (context, buffered, target) => Text(
                _buffering
                    ? l10n.bufferingProgress(buffered, target)
                    : l10n.bufferReadout(buffered, target),
                key: Key(
                  _buffering ? 'player.bufferingLabel' : 'player.bufferReadout',
                ),
                style: Theme.of(context).textTheme.labelMedium
                    ?.copyWith(color: Colors.white70),
              ),
            ),
          ),
        // The buffering bar along the bottom edge, filling toward the target (in place of media_kit's
        // spinner). Clicks go through to the controls underneath.
        if (_buffering)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: IgnorePointer(
              child: _BufferBuilder(
                session: widget.session,
                builder: (context, buffered, target) => LinearProgressIndicator(
                  key: const Key('player.bufferingBar'),
                  value: target > 0
                      ? (buffered / target).clamp(0.0, 1.0)
                      : null,
                  minHeight: 4,
                ),
              ),
            ),
          ),
        // Centred: the banner is at the bottom (both show when a channel fails right after zapping).
        Align(
          child: Padding(
            padding: const EdgeInsets.all(Tokens.space * 4),
            child: ListenableBuilder(
              listenable: Listenable.merge([
                adapter.failure,
                adapter.reconnecting,
                widget.session.bufferRaisedTo,
              ]),
              builder: (context, _) {
                final failure = adapter.failure.value;
                final attempt = adapter.reconnecting.value;
                final raised = widget.session.bufferRaisedTo.value;
                return Builder(
                  builder: (context) {
                    final text =
                        failure ??
                        (attempt > 0
                            ? l10n.playerReconnecting(attempt)
                            : raised != null
                            ? l10n.bufferRaised(raised)
                            : null);
                    if (text == null) {
                      return const SizedBox.shrink();
                    }
                    return Glass(
                      key: const Key('player.notice'),
                      child: Padding(
                        padding: const EdgeInsets.all(Tokens.space * 2),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(text),
                            if (_backups.isNotEmpty)
                              BackupOffer(
                                channels: _backups,
                                focused:
                                    _backupKeys &&
                                    !_panel &&
                                    !_remote &&
                                    !_guide &&
                                    _menu == null,
                                onPick: _switchTo,
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
        if (beside)
          Positioned(
            key: const Key('player.menu'),
            top: pad.top + (low ? Tokens.space : 72),
            bottom: pad.bottom + (low ? Tokens.space : _controlsHeight),
            right: pad.right + Tokens.space * 2,
            left: narrow ? Tokens.space * 2 : null,
            width: narrow ? null : panelWidth,
            // Clear of the screen's edges already (as the channel list above).
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              removeBottom: true,
              removeLeft: true,
              removeRight: true,
              child: _menuPanel(l10n),
            ),
          ),
      ],
    );
    // The picture is the first of them (the guide overlay before it is the TV's).
    return _moving ? Stack(children: [layers.children.first]) : layers;
  }

  /// The remote's controls (Android TV, keys on a phone): what plays, how far, and every action of the top bar.
  Widget _remoteControls(AppLocalizations l10n) {
    final p = widget.session.player;
    final live = _current.kind == ItemKind.live;
    final behind = _shiftable
        ? _liveEdge.behind(_position, DateTime.now(), slack: _slack)
        : 0;
    final text = Theme.of(context).textTheme
        .apply(bodyColor: Colors.white, displayColor: Colors.white);
    final now = _nowNext[_current.key]?.now;
    final Widget info = live
        ? Row(
            children: [
              if (now != null)
                Expanded(
                  child: Text(
                    now.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.titleMedium,
                  ),
                )
              else
                const Spacer(),
              if (behind > 0)
                Text(
                  behindLabel(behind),
                  key: const Key('player.behind'),
                  style: text.titleMedium,
                ),
            ],
          )
        // A movie or episode: how far, of how long, as a bar and in numbers; the remote's seek bar (onScrub).
        : ListenableBuilder(
            listenable: _scrub,
            builder: (context, _) => StreamBuilder<Duration>(
              stream: _seconds,
              initialData: p.state.position,
              builder: (context, snap) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _factsLine(l10n),
                    style: text.bodyMedium?.copyWith(color: Colors.white70),
                  ),
                  const SizedBox(height: Tokens.space),
                  ScrubBar(
                    position: snap.data!.inSeconds,
                    duration: p.state.duration.inSeconds,
                    target: _scrub.target,
                  ),
                ],
              ),
            ),
          );
    return RemoteControls(
      // The TV's controls carry the channel's name (no top bar there): its quality tags too.
      title: ChannelName(
        _current,
        tags: _tags && _current.kind == ItemKind.live,
      ),
      info: info,
      paused: _paused,
      hideAfter: _controlsTime,
      onHide: _hideRemote,
      onDown: _channels.length > 1 || _tvLive ? _openPanel : null,
      onScrub: live ? null : _scrubBy,
      above: _tvLive && _recent.any((c) => c.key != _current.key)
          ? (first) => RecentRow(
              channels: [
                for (final c in _recent)
                  if (c.key != _current.key) c,
              ],
              nowNext: _nowNext,
              first: first,
              onPick: (c) {
                _hideRemote();
                _switchTo(c);
              },
            )
          : null,
      actions: [
        (
          key: const Key('player.remote.pause'),
          icon: _paused ? Icons.play_arrow : Icons.pause,
          label: _paused ? l10n.playerPlay : l10n.playerPause,
          onPressed: _togglePause,
        ),
        if (behind > 0)
          (
            key: const Key('player.live'),
            icon: Icons.skip_next,
            label: l10n.goLive,
            onPressed: _goLive,
          ),
        // TV live: the list is OK or Up away, the guide takes its place here.
        if (_channels.length > 1 && !_tvLive)
          (
            key: const Key('player.remote.channels'),
            icon: Icons.list,
            label: l10n.playerChannels,
            onPressed: _openPanel,
          ),
        if (_hasTracks(p.state.tracks))
          (
            key: const Key('player.tracks'),
            icon: Icons.subtitles_outlined,
            label: l10n.playerTracks,
            onPressed: () => _toggleMenu(PlayerTab.subtitles),
          ),
        if (_current.kind == ItemKind.episode)
          (
            key: const Key('player.episodes'),
            icon: Icons.format_list_numbered,
            label: l10n.playerEpisodes,
            onPressed: () => _toggleMenu(PlayerTab.episodes),
          ),
        if (hasNext(_current))
          (
            key: const Key('player.next'),
            icon: Icons.skip_next,
            label: l10n.nextEpisode,
            onPressed: _nextEpisode,
          ),
        if (_tvLive)
          (
            key: const Key('player.remote.guide'),
            icon: Icons.grid_view,
            label: l10n.navGuide,
            onPressed: _openGuide,
          ),
        (
          key: const Key('player.buffer'),
          icon: Icons.tune,
          label: l10n.playerMore,
          onPressed: () => _toggleMenu(PlayerTab.more),
        ),
        (
          key: const Key('player.stop'),
          icon: Icons.stop,
          label: l10n.stop,
          onPressed: _stop,
        ),
      ],
    );
  }

  /// Picture mode: only the video; on desktop with [MiniControls].
  Widget _pictureOnly(AppLocalizations l10n) {
    final player = widget.session.player;
    final video = _picture(controls: NoVideoControls);
    return Scaffold(
      backgroundColor: Colors.black,
      body: !isDesktop
          ? SizedBox.expand(child: video)
          : StreamBuilder<double>(
              stream: player.stream.volume,
              builder: (context, _) => MiniControls(
                muted: player.state.volume == 0,
                onDrag: _miniWindow.startDragging,
                onMute: _toggleMute,
                onRestore: _toggleMini,
                onStop: () async {
                  _toggleMini();
                  await _stop();
                },
                child: video,
              ),
            ),
    );
  }
}

/// Whether the user is doing something in the player: true at the start and for [hideAfter] after every pointer
/// event (touch, click, mouse movement) or key, anywhere below it (pointers) or anywhere at all (keys: the hardware
/// keyboard's handler sees them before the player's shortcuts take them). Nothing is consumed.
/// Debugging a bar that never hides: something keeps sending pointer moves (a trackpad resting) or key repeats.
class ActivityScope extends StatefulWidget {
  const ActivityScope({
    super.key,
    required this.builder,
    this.hideAfter = const Duration(seconds: 3),
  });
  final Widget Function(BuildContext context, bool active) builder;
  final Duration hideAfter;

  @override
  State<ActivityScope> createState() => _ActivityScopeState();
}

class _ActivityScopeState extends State<ActivityScope> {
  bool _active = true;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_key);
    _wake();
  }

  bool _key(KeyEvent _) {
    _wake();
    return false; // not handled: the key goes on to whoever wants it
  }

  void _wake() {
    _timer?.cancel();
    _timer = Timer(widget.hideAfter, () {
      if (mounted) setState(() => _active = false);
    });
    if (!_active) setState(() => _active = true);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_key);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: (_) => _wake(),
    onPointerMove: (_) => _wake(),
    onPointerHover: (_) => _wake(),
    child: widget.builder(context, _active),
  );
}

/// The player's top bar, faded out and untouchable while not [shown]; the keyboard's focus inside it keeps it.
class _TopBar extends StatefulWidget {
  const _TopBar({required this.shown, required this.child});
  final bool shown;
  final Widget child;

  @override
  State<_TopBar> createState() => _TopBarState();
}

class _TopBarState extends State<_TopBar> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final visible = widget.shown || _focused;
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : Tokens.motion,
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (on) => setState(() => _focused = on),
          child: widget.child,
        ),
      ),
    );
  }
}

/// The desktop mini player: [child] (the picture) drags the window, and Mute, Restore and Stop show for 3 s after a
/// tap or a mouse movement; a second tap hides them at once.
/// Not window_manager's DragToMoveArea: it also listens for double taps, which holds every tap back for 300 ms.
class MiniControls extends StatefulWidget {
  const MiniControls({
    super.key,
    required this.muted,
    required this.onDrag,
    required this.onMute,
    required this.onRestore,
    required this.onStop,
    required this.child,
  });
  final bool muted;
  final VoidCallback onDrag, onMute, onRestore, onStop;
  final Widget child;

  @override
  State<MiniControls> createState() => _MiniControlsState();
}

class _MiniControlsState extends State<MiniControls> {
  bool _shown = false;

  /// A mouse moves before it clicks, so hover has usually shown the buttons already: a tap hides only what a tap
  /// showed, else every click would be a "hide".
  bool _byTap = false;

  /// After a tap hid them: the mouse, still there, doesn't bring them back until it left the picture.
  bool _quiet = false;

  /// The keyboard is on one of the buttons: they stay.
  bool _focused = false;
  Timer? _timer;

  void _show({bool byTap = false}) {
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 3), _hide);
    setState(() {
      _shown = true;
      _byTap = _byTap || byTap;
    });
  }

  void _hide() {
    _timer?.cancel();
    setState(() => _shown = _byTap = false);
  }

  void _tap() {
    _quiet = _byTap;
    _byTap ? _hide() : _show(byTap: true);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final visible = _shown || _focused;
    return MouseRegion(
      onHover: (_) {
        if (!_quiet) _show();
      },
      onExit: (_) => _quiet = false,
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              key: const Key('player.picture'),
              behavior: HitTestBehavior.opaque,
              onTap: _tap,
              onPanStart: (_) => widget.onDrag(),
              child: widget.child,
            ),
          ),
          Positioned(
            top: Tokens.space,
            right: Tokens.space,
            child: IgnorePointer(
              ignoring: !visible,
              child: AnimatedOpacity(
                opacity: visible ? 1 : 0,
                duration: const Duration(milliseconds: 150),
                child: Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onFocusChange: (on) => setState(() => _focused = on),
                  child: Shortcuts(
                    shortcuts: pressKeys,
                    child: Row(
                      children: [
                        IconButton.filledTonal(
                          key: const Key('player.mute'),
                          tooltip: widget.muted ? l10n.unmute : l10n.mute,
                          icon: Icon(
                            widget.muted ? Icons.volume_off : Icons.volume_up,
                          ),
                          onPressed: () {
                            widget.onMute();
                            _show();
                          },
                        ),
                        const SizedBox(width: Tokens.space),
                        IconButton.filledTonal(
                          key: const Key('player.restore'),
                          tooltip: l10n.restore,
                          icon: const Icon(Icons.open_in_full),
                          onPressed: widget.onRestore,
                        ),
                        const SizedBox(width: Tokens.space),
                        IconButton.filledTonal(
                          key: const Key('player.miniStop'),
                          tooltip: l10n.stop,
                          icon: const Icon(Icons.stop),
                          onPressed: widget.onStop,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The digit keys 0–9, on the top row and the number pad (a remote sends either).
const _digitKeys = [
  [LogicalKeyboardKey.digit0, LogicalKeyboardKey.numpad0],
  [LogicalKeyboardKey.digit1, LogicalKeyboardKey.numpad1],
  [LogicalKeyboardKey.digit2, LogicalKeyboardKey.numpad2],
  [LogicalKeyboardKey.digit3, LogicalKeyboardKey.numpad3],
  [LogicalKeyboardKey.digit4, LogicalKeyboardKey.numpad4],
  [LogicalKeyboardKey.digit5, LogicalKeyboardKey.numpad5],
  [LogicalKeyboardKey.digit6, LogicalKeyboardKey.numpad6],
  [LogicalKeyboardKey.digit7, LogicalKeyboardKey.numpad7],
  [LogicalKeyboardKey.digit8, LogicalKeyboardKey.numpad8],
  [LogicalKeyboardKey.digit9, LogicalKeyboardKey.numpad9],
];

/// The stream facts line's text (stream_facts.dart): mpv's facts, or on Apple's player only the picture's size.
Future<String> streamFactsLine(Session session, AppLocalizations l10n) async {
  if (session.onAvPlayer.value) {
    final st = session.player.state;
    final (w, h) = (st.width ?? 0, st.height ?? 0);
    return [if (w > 0 && h > 0) '$w×$h', l10n.streamFactsApple].join(' · ');
  }
  return streamFacts(
    await session.streamFactProperties(),
    dropped: l10n.streamFactsDropped,
  );
}

/// The stream facts line over the picture, [read] once a second while shown (the first read after the first frame:
/// the localisations aren't reachable from initState).
class StreamFactsLine extends StatefulWidget {
  const StreamFactsLine({super.key, required this.read});
  final Future<String> Function(AppLocalizations l10n) read;

  @override
  State<StreamFactsLine> createState() => _StreamFactsLineState();
}

class _StreamFactsLineState extends State<StreamFactsLine> {
  String _line = '';
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _read());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _read());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _read() async {
    if (!mounted) return;
    final line = await widget.read(AppLocalizations.of(context));
    if (mounted && line != _line) setState(() => _line = line);
  }

  @override
  Widget build(BuildContext context) => DecoratedBox(
    key: const Key('player.facts'),
    decoration: BoxDecoration(
      color: Colors.black54,
      borderRadius: BorderRadius.circular(Tokens.radius / 2),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.space,
        vertical: Tokens.space / 2,
      ),
      child: Text(
        _line,
        style: Theme.of(context).textTheme.labelMedium
            ?.copyWith(color: Colors.white),
      ),
    ),
  );
}

/// The digits typed so far, big, and the channel they'd switch to (its logo and name), so a wrong number shows
/// before it is taken; digits alone while none matches.
class DigitsPreview extends StatelessWidget {
  const DigitsPreview({
    super.key,
    required this.digits,
    required this.channel,
    required this.tags,
  });
  final String digits;
  final ItemInfo? channel;

  /// The channel's quality tags after its name (Session.qualityTags).
  final bool tags;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final c = channel;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(digits, style: text.displayMedium?.copyWith(color: Colors.white)),
        if (c != null)
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 240),
            child: Row(
              key: const Key('player.number.channel'),
              mainAxisSize: MainAxisSize.min,
              children: [
                Logo.item(c, size: 32),
                const SizedBox(width: Tokens.space),
                Flexible(
                  child: ChannelName(
                    c,
                    tags: tags,
                    style: text.titleMedium?.copyWith(color: Colors.white),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// The channel a typed number means: the provider's channel number first (unique in a good list, the first one
/// wins otherwise), else the place in [channels] counted from 1; null when neither fits.
ItemInfo? channelByNumber(List<ItemInfo> channels, int n) {
  for (final c in channels) {
    if (c.number == n) return c;
  }
  return n >= 1 && n <= channels.length ? channels[n - 1] : null;
}

/// One button of [RemoteControls]: a big icon with its name under it, so a remote user reads what OK will do.
typedef RemoteAction = ({
  Key key,
  IconData icon,
  String label,
  VoidCallback onPressed,
});

/// The player's controls for a remote (Android TV, or keys on a phone): OK on the picture shows them along the
/// bottom with the first button focused, so every action is one or two presses away (media_kit's own bar opens
/// only with a tap, and its top-bar buttons were out of the D-pad's reach). Left/Right walk the buttons, Up (or
/// Back, in the player) hides them, Down calls [onDown] (the channel list), and after [hideAfter] without a key they
/// hide themselves unless [paused].
/// A movie or episode ([onScrub] set) gets its [info] as a seek bar above the buttons, focused first: Left/Right call
/// [onScrub] with -1 or 1 (player/scrub.dart moves the target), Down goes to the buttons, Up from the buttons back to
/// the bar, Up on the bar hides them (owner request: the seek bar was out of the remote's reach).
/// Debugging: buttons that show but take no key mean the focus stayed on the player's root; initState focuses the
/// seek bar or the first button.
class RemoteControls extends StatefulWidget {
  const RemoteControls({
    super.key,
    required this.title,
    required this.actions,
    required this.onHide,
    this.info,
    this.above,
    this.paused = false,
    this.onDown,
    this.onScrub,
    this.hideAfter = const Duration(seconds: 8),
  });

  /// The playing title's name, drawn in the headline style (a [ChannelName] for a channel's quality tags).
  final Widget title;

  /// Under the title: how far a movie got, or nothing (live shows its now/next banner above).
  final Widget? info;

  /// A row above the buttons (live on TV: the channels watched last), given the focus node of its first entry. The
  /// controls open on it, except while paused (OK resumes then); Down goes to the buttons.
  final Widget Function(FocusNode first)? above;
  final List<RemoteAction> actions;
  final VoidCallback onHide;
  final VoidCallback? onDown;

  /// Left/Right on the seek bar (-1 back, 1 forward); null: no seek bar ([info] is only shown).
  final ValueChanged<int>? onScrub;
  final bool paused;
  final Duration hideAfter;

  @override
  State<RemoteControls> createState() => _RemoteControlsState();
}

class _RemoteControlsState extends State<RemoteControls> {
  final _first = FocusNode();
  final _seek = FocusNode(debugLabel: 'player.seek');

  /// [RemoteControls.above]: its first entry, and the row as a whole (never focused itself).
  final _aboveFirst = FocusNode(debugLabel: 'player.above');
  final _aboveRow = FocusNode(skipTraversal: true, canRequestFocus: false);
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_key);
    _wake();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      (widget.onScrub != null
              ? _seek
              : widget.above != null && !widget.paused
              ? _aboveFirst
              : _first)
          .requestFocus();
    });
  }

  /// Up: from the buttons to the seek bar or the row above, from there (or without one) away.
  void _up() {
    if (widget.onScrub != null && !_seek.hasFocus) {
      _seek.requestFocus();
    } else if (widget.above != null && !_aboveRow.hasFocus) {
      _aboveFirst.requestFocus();
    } else {
      widget.onHide();
    }
  }

  /// The seek bar's keys, held ones too (their repeats speed the step up): Left/Right scrub, Down to the buttons.
  KeyEventResult _seekKey(FocusNode _, KeyEvent e) {
    final scrub = widget.onScrub;
    if (scrub == null || e is KeyUpEvent) return KeyEventResult.ignored;
    switch (e.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        scrub(-1);
      case LogicalKeyboardKey.arrowRight:
        scrub(1);
      case LogicalKeyboardKey.arrowDown when e is KeyDownEvent:
        _first.requestFocus();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Any key keeps the controls up for another [RemoteControls.hideAfter]; the key itself goes on.
  bool _key(KeyEvent _) {
    _wake();
    return false;
  }

  void _wake() {
    _timer?.cancel();
    _timer = Timer(widget.hideAfter, () {
      if (mounted && !widget.paused) widget.onHide();
    });
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_key);
    _timer?.cancel();
    _first.dispose();
    _seek.dispose();
    _aboveFirst.dispose();
    _aboveRow.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme
        .apply(bodyColor: Colors.white, displayColor: Colors.white);
    final down = widget.onDown;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowUp): _up,
        const SingleActivator(LogicalKeyboardKey.arrowDown): ?down,
      },
      // A focus group of its own: Left/Right stay on the buttons, nothing behind the picture is reachable.
      child: FocusTraversalGroup(
        child: DecoratedBox(
          key: const Key('player.remote'),
          // Dark toward the bottom edge, so white text reads on any picture.
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.black87],
            ),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.space * 3,
                Tokens.space * 6,
                Tokens.space * 3,
                Tokens.space * 2,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DefaultTextStyle.merge(
                    style: text.headlineSmall,
                    child: widget.title,
                  ),
                  if (widget.info case final info?) ...[
                    const SizedBox(height: Tokens.space),
                    if (widget.onScrub == null)
                      info
                    else
                      Focus(
                        key: const Key('player.seek'),
                        focusNode: _seek,
                        onKeyEvent: _seekKey,
                        child: info,
                      ),
                  ],
                  const SizedBox(height: Tokens.space * 2),
                  if (widget.above case final above?) ...[
                    Focus(
                      focusNode: _aboveRow,
                      onKeyEvent: (_, e) {
                        if (e is! KeyDownEvent ||
                            e.logicalKey != LogicalKeyboardKey.arrowDown) {
                          return KeyEventResult.ignored;
                        }
                        _first.requestFocus();
                        return KeyEventResult.handled;
                      },
                      child: above(_aboveFirst),
                    ),
                    const SizedBox(height: Tokens.space * 2),
                  ],
                  Wrap(
                    spacing: Tokens.space * 2,
                    runSpacing: Tokens.space,
                    children: [
                      for (final (i, a) in widget.actions.indexed)
                        _RemoteButton(
                          action: a,
                          focusNode: i == 0 ? _first : null,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A round button with its label below; focused it grows and turns to the accent (seen from the couch).
class _RemoteButton extends StatefulWidget {
  const _RemoteButton({required this.action, this.focusNode});
  final RemoteAction action;
  final FocusNode? focusNode;

  @override
  State<_RemoteButton> createState() => _RemoteButtonState();
}

class _RemoteButtonState extends State<_RemoteButton> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final a = widget.action;
    return AnimatedScale(
      scale: _focused ? 1.12 : 1,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Tokens.motion,
      child: SizedBox(
        width: 96,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Hears the button's focus (IconButton has no onFocusChange); not focusable itself.
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onFocusChange: (f) => setState(() => _focused = f),
              child: IconButton.filled(
                key: a.key,
                focusNode: widget.focusNode,
                iconSize: 32,
                style: IconButton.styleFrom(
                  backgroundColor: _focused
                      ? scheme.primary
                      : Colors.white.withValues(alpha: 0.16),
                  foregroundColor: _focused ? scheme.onPrimary : Colors.white,
                  padding: const EdgeInsets.all(Tokens.space * 1.5),
                ),
                icon: Icon(a.icon, semanticLabel: a.label),
                onPressed: a.onPressed,
              ),
            ),
            const SizedBox(height: Tokens.space / 2),
            Text(
              a.label,
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium
                  ?.copyWith(color: _focused ? Colors.white : Colors.white70),
            ),
          ],
        ),
      ),
    );
  }
}

/// Room for media_kit's bottom bar (56) and the seek bar above it.
const _controlsHeight = 96.0;

/// What's on now (with progress) and next on the playing channel: white on black in both themes, because the
/// picture shows through by [translucency] percent (Settings → Appearance → Player banner).
class NowNextBanner extends StatelessWidget {
  const NowNextBanner({
    super.key,
    required this.channel,
    required this.nowNext,
    required this.showHint,
    required this.translucency,
    required this.tags,
    this.tv = false,
  });
  final ItemInfo channel;
  final NowNext? nowNext;
  final bool showHint;

  /// The channel's quality tags after its name (Session.qualityTags).
  final bool tags;

  /// A remote drives the player: the hint names its keys (OK shows the controls, digits pick a channel).
  final bool tv;
  final int translucency;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme
        .apply(bodyColor: Colors.white, displayColor: Colors.white);
    final now = nowNext?.now;
    final next = nowNext?.next;
    final lines = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        ChannelName(channel, tags: tags, style: text.titleMedium),
        if (now != null) ...[
          const SizedBox(height: Tokens.space / 2),
          Text(
            now.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.bodyMedium,
          ),
          const SizedBox(height: Tokens.space / 2),
          LinearProgressIndicator(
            value: progressOf(now, DateTime.now()),
            minHeight: 3,
          ),
        ],
        if (next != null)
          Padding(
            padding: const EdgeInsets.only(top: Tokens.space / 2),
            child: Text(
              l10n.playerNext(next.title),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall,
            ),
          ),
        if (showHint)
          Padding(
            padding: const EdgeInsets.only(top: Tokens.space / 2),
            child: Text(
              tv ? l10n.playerZapHintTv : l10n.playerZapHint,
              style: text.labelSmall,
            ),
          ),
      ],
    );
    return Glass(
      key: const Key('player.banner'),
      shadow: false, // it would darken the picture around it
      tint: Colors.black.withValues(alpha: 1 - translucency / 100),
      child: Padding(
        padding: const EdgeInsets.all(Tokens.space * 2),
        // The running programme's picture from the guide to the left, where it has one.
        child: now == null || !hasProgrammePicture(now)
            ? lines
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ProgrammePicture(programme: now, width: 112),
                  const SizedBox(width: Tokens.space * 1.5),
                  Flexible(child: lines),
                ],
              ),
      ),
    );
  }
}

/// The channel list beside the picture: each channel with what's on now; the playing one is selected and focused.
/// TV ([groups]): the groups beside it (GroupColumn, as in the guide overlay); a focused group shows its channels
/// after a short pause, Right or OK goes into them, Left comes back, and a channel picked there zaps within its group.
class _ChannelPanel extends StatefulWidget {
  const _ChannelPanel({
    required this.session,
    required this.channels,
    required this.current,
    required this.nowNext,
    required this.onPick,
    this.groups = false,
    this.embedded = false,
  });
  final Session session;

  /// Below the picture of an upright phone: part of the page, not a card over it.
  final bool embedded;
  final List<ItemInfo> channels;
  final ItemInfo current;
  final Map<String, NowNext> nowNext;

  /// A channel picked, with the list it was picked from (the zap list from then on).
  final void Function(ItemInfo channel, List<ItemInfo> list) onPick;
  final bool groups;

  @override
  State<_ChannelPanel> createState() => _ChannelPanelState();
}

class _ChannelPanelState extends State<_ChannelPanel> {
  /// A channel row: its logo, name and what's on with how far it got, two lines and a bar with compact density
  /// (scroll offset and itemExtent), grown with the system's text size so larger text isn't cut off.
  double get _rowExtent => MediaQuery.textScalerOf(context).scale(60);
  late final bool _tags = widget.session.qualityTags;

  // Created once (opens at the playing channel), so a rebuild after now/next loads keeps the scroll position.
  late final _scroll = ScrollController(
    initialScrollOffset:
        widget.channels
            .indexWhere((c) => c.key == widget.current.key)
            .clamp(0, 1 << 30) *
        _rowExtent,
  );

  List<CategoryInfo> _groups = const [];
  CategoryInfo? _favourites, _group;

  /// Another group's channels and what's on them; null: [_ChannelPanel.channels], the zap list.
  List<ItemInfo>? _list;
  final Map<String, NowNext> _nowNext = {};
  Timer? _preview;
  final _channelsFocus = FocusNode(skipTraversal: true, canRequestFocus: false);
  final Map<CategoryInfo, FocusNode> _groupFocus = {};

  @override
  void initState() {
    super.initState();
    if (widget.groups) _loadGroups();
    _nowTick = VisibleTicker(
      const Duration(minutes: 1),
      () => unawaited(_loadNowNext()),
    );
  }

  @override
  void dispose() {
    _preview?.cancel();
    _nowTick.cancel();
    _scroll.dispose();
    _channelsFocus.dispose();
    for (final n in _groupFocus.values) {
      n.dispose();
    }
    super.dispose();
  }

  /// The groups, the playing channel's own one marked (its list is the zap list shown).
  Future<void> _loadGroups() async {
    final groups = await liveGroups(context, widget.session);
    if (!mounted || groups == null) return;
    final (:all, :favourites) = groups;
    setState(() {
      _groups = all;
      _favourites = favourites;
      _group = all
          .where(
            (g) => g.id == widget.current.category && !identical(g, favourites),
          )
          .firstOrNull;
    });
    // Nothing to focus in the list (opened without a zap list: from search, Surprise me, the launcher): the groups.
    if (!widget.channels.any((c) => c.key == widget.current.key)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        (_groupFocus[_group] ?? _groupFocus.values.firstOrNull)?.requestFocus();
      });
    }
  }

  /// The group asked for last: a slower load of an earlier one (the preview's, then OK on another) is dropped.
  CategoryInfo? _asked;

  /// Shows [g]'s channels; false when a later group was asked for meanwhile. The group shown already stays as it is
  /// (Left back onto it keeps the list and its scroll position, the zap list included).
  Future<bool> _show(CategoryInfo g) async {
    _preview?.cancel();
    if (identical(g, _group)) return true;
    _asked = g;
    final items = await liveChannels(
      widget.session,
      g,
      favourites: identical(g, _favourites),
    );
    if (!mounted || !identical(g, _asked)) return false;
    setState(() {
      _group = g;
      _list = items;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    await _loadNowNext();
    return true;
  }

  /// What's on the other group's channels: when it shows, then every minute (the zap list's comes from the player).
  late final VisibleTicker _nowTick;
  Future<void> _loadNowNext() async {
    final items = _list;
    if (items == null) return;
    final rows = await widget.session.library!.nowNext(
      keys: [for (final c in items) c.key],
    );
    if (!mounted || !identical(items, _list)) return;
    setState(() {
      for (final (i, c) in items.indexed) {
        _nowNext[c.key] = rows[i];
      }
    });
  }

  /// Into the channels, onto the playing one when it is there.
  Future<void> _enter(CategoryInfo g) async {
    if (!await _show(g) || !mounted) return;
    enterPane(
      _channelsFocus,
      prefer: (n) =>
          keyedAncestor(n, 'player.panel.') ==
          'player.panel.${widget.current.key}',
      only: (n) => keyedAncestor(n, 'player.panel.') != null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final channels = _list ?? widget.channels;
    final current = widget.current;
    final list = Column(
      children: [
        ListTile(
          title: Text(
            _list == null ? l10n.playerChannels : _group!.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        Expanded(
          child: ListView.builder(
            controller: _scroll,
            itemExtent: _rowExtent,
            itemCount: channels.length,
            itemBuilder: (context, i) {
              final c = channels[i];
              final on = (_nowNext[c.key] ?? widget.nowNext[c.key])?.now;
              // Focus and hover: a ring, no tint (the accent tint under the selected accent title was 3.1:1).
              return FocusRing(
                colour: Theme.of(context).colorScheme.onSurface,
                child: ListTile(
                  key: Key('player.panel.${c.key}'),
                  autofocus:
                      !widget.embedded && _list == null && c.key == current.key,
                  selected: c.key == current.key,
                  focusColor: Colors.transparent,
                  hoverColor: Colors.transparent,
                  // Match the fixed itemExtent and drop default vertical padding so ListTile centres leading and text
                  // within the exact row height on every form factor (including without VisualDensity.compact).
                  minTileHeight: _rowExtent,
                  minVerticalPadding: 0,
                  titleAlignment: ListTileTitleAlignment.center,
                  // The logo: channels are found by it faster than by name from the couch (as in the lists).
                  leading: Logo.item(c, size: 32),
                  title: ChannelName(c, tags: _tags),
                  // What's on and how far it got; the bar keeps its room, so every row reads the same.
                  // mainAxisSize.min is required inside itemExtent: otherwise Column fills the full row height and
                  // pushes ListTile's unclamped height past _rowExtent, dropping the centred logo below the text.
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        on?.title ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      SizedBox(
                        height: 3,
                        child: on == null
                            ? null
                            : LinearProgressIndicator(
                                value: progressOf(on, DateTime.now()),
                                minHeight: 3,
                              ),
                      ),
                    ],
                  ),
                  onTap: () => widget.onPick(c, channels),
                ),
              );
            },
          ),
        ),
      ],
    );
    if (widget.embedded) return list;
    return Glass(
      key: const Key('player.panel'),
      child: !widget.groups
          ? list
          : Row(
              children: [
                TvPaneList(
                  onRight: () {
                    final focused = _groupFocus.entries
                        .where((e) => e.value.hasFocus)
                        .firstOrNull
                        ?.key;
                    if (focused != null) {
                      _enter(focused);
                    } else {
                      enterPane(_channelsFocus);
                    }
                  },
                  child: GroupColumn(
                    keyPrefix: 'player.groups.',
                    groups: _groups,
                    favourites: _favourites,
                    selected: _group,
                    focusNode: (g) => _groupFocus.putIfAbsent(g, FocusNode.new),
                    onFocus: (g) {
                      _preview?.cancel();
                      _preview = Timer(
                        const Duration(milliseconds: 300),
                        () => _show(g),
                      );
                    },
                    onTap: _enter,
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  child: TvPane(
                    focusNode: _channelsFocus,
                    back: () => _groupFocus[_group],
                    child: list,
                  ),
                ),
              ],
            ),
    );
  }
}

/// "Next episode in 10 s" with Play now and Cancel; while the credits run "Next episode" with Play now and Close.
/// [focused]: Play now takes the focus (for the remote).
class NextUpCard extends StatefulWidget {
  const NextUpCard({
    super.key,
    required this.next,
    required this.focused,
    required this.onPlay,
    required this.onCancel,
  });
  final NextUpState next;
  final bool focused;
  final VoidCallback onPlay;
  final VoidCallback onCancel;

  @override
  State<NextUpCard> createState() => _NextUpCardState();
}

class _NextUpCardState extends State<NextUpCard> {
  final _play = FocusNode();

  /// Asked for, as autofocus gives way to the player, which has the focus already.
  @override
  void initState() {
    super.initState();
    if (widget.focused) _play.requestFocus();
  }

  /// The controls or a list that were open when the card came are closed: now the keys are its own.
  @override
  void didUpdateWidget(NextUpCard old) {
    super.didUpdateWidget(old);
    if (widget.focused && !old.focused) _play.requestFocus();
  }

  @override
  void dispose() {
    _play.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final next = widget.next;
    return Glass(
      key: const Key('player.nextUp'),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Padding(
          padding: const EdgeInsets.all(Tokens.space * 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(switch (next.seconds) {
                final s? => l10n.nextEpisodeIn(s),
                null => l10n.nextEpisode,
              }),
              Text(
                next.item.label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: Tokens.space),
              Wrap(
                spacing: Tokens.space,
                children: [
                  FilledButton(
                    key: const Key('player.nextUp.play'),
                    focusNode: _play,
                    onPressed: widget.onPlay,
                    child: Text(l10n.nextEpisodePlay),
                  ),
                  TextButton(
                    key: const Key('player.nextUp.cancel'),
                    onPressed: widget.onCancel,
                    child: Text(
                      next.seconds == null ? l10n.close : l10n.cancel,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The buttons of a dead channel's other copies ([_PlayerScreenState._backups]), named as the provider names them, as
/// the quality or country in the name is what tells them apart.
class BackupOffer extends StatefulWidget {
  const BackupOffer({
    super.key,
    required this.channels,
    required this.focused,
    required this.onPick,
  });
  final List<ItemInfo> channels;

  /// A remote's OK belongs to the first button (asked for as in [NextUpCard]).
  final bool focused;
  final void Function(ItemInfo channel) onPick;

  @override
  State<BackupOffer> createState() => _BackupOfferState();
}

class _BackupOfferState extends State<BackupOffer> {
  final _first = FocusNode();

  @override
  void initState() {
    super.initState();
    if (widget.focused) _first.requestFocus();
  }

  @override
  void didUpdateWidget(BackupOffer old) {
    super.didUpdateWidget(old);
    if (widget.focused && !old.focused) _first.requestFocus();
  }

  @override
  void dispose() {
    _first.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      const SizedBox(height: Tokens.space * 1.5),
      Text(
        AppLocalizations.of(context).playerBackup,
        style: Theme.of(context).textTheme.bodySmall,
      ),
      const SizedBox(height: Tokens.space),
      // One row where they fit: a remote walks it with Left/Right, as Up/Down zap. A narrow phone wraps them.
      Shortcuts(
        shortcuts: pressKeys,
        child: LayoutBuilder(
          builder: (context, box) {
            final buttons = [
              for (final (i, c) in widget.channels.indexed)
                FilledButton.tonal(
                  key: Key('player.backup.${c.key}'),
                  focusNode: i == 0 ? _first : null,
                  onPressed: () => widget.onPick(c),
                  child: Text(
                    c.group.isEmpty ? c.name : '${c.name} · ${c.group}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ];
            return box.maxWidth < 600
                ? Wrap(
                    spacing: Tokens.space,
                    runSpacing: Tokens.space,
                    alignment: WrapAlignment.center,
                    children: buttons,
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: Tokens.space,
                    children: [for (final b in buttons) Flexible(child: b)],
                  );
          },
        ),
      ),
    ],
  );
}

/// Rebuilds with the seconds buffered ahead ([bufferedSeconds]) and the buffer's target whenever either changes.
class _BufferBuilder extends StatelessWidget {
  const _BufferBuilder({required this.session, required this.builder});
  final Session session;
  final Widget Function(BuildContext context, int buffered, int target) builder;

  @override
  Widget build(BuildContext context) => StreamBuilder<int>(
    // Whole seconds are shown: mpv's buffer moves many times in one, and each would draw a frame.
    stream: session.player.stream.buffer
        .map((_) => bufferedSeconds(session.player.state))
        .distinct(),
    builder: (context, _) => ValueListenableBuilder<int>(
      valueListenable: session.adapter.target,
      builder: (context, target, _) =>
          builder(context, bufferedSeconds(session.player.state), target),
    ),
  );
}

/// Dark glass for white text straight on the video, whatever the theme (more covering where nothing is blurred).
Color _overVideo(BuildContext context) => Colors.black.withValues(
  alpha: glassMode(context) == GlassMode.blur ? 0.6 : 0.87,
);
