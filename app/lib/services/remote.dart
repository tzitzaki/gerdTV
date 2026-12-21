// Phone as remote: another paired gerdTV (a phone, usually) steers this one, or this one steers another. The command
// and the answer travel over the pairing channel (core pairing.rs `remote`, a remembered device's key only: LAN first,
// then the relay), as opaque JSON the core never reads:
// - a command: {"c": <what>, …}; see [RemoteTarget.handle] for the list. "status" only asks.
// - the answer: the target's status as it was when the command came ([RemoteStatus]); a command's effect shows in the
//   next answer, so the remote sheet asks again shortly after every press.
//
// How the pieces connect:
// - Target: Devices' listener (devices.dart) hands every command to [RemoteTarget.handle] and answers with the status
//   [RemoteTarget] keeps in the core up to date (what plays, paused or not, where it stands).
// - Playback commands that need the player screen (channel −/+, ±10 s with timeshift) go to the handler it registers
//   ([Session.playerRemote]); without the player open, the rest act on the session (pause, stop, seek).
// - The D-pad sends key events into this app's focus tree as a real remote's keys would arrive ([pressKey]), so every
//   screen reacts exactly as to its own remote; Back pops the top route the way the system's Back does.
// - Volume is the system's (owner decision): Android's media stream, macOS' output volume, Linux' default sink
//   (PlatformBridge.systemVolume). iOS has no public API for it: there the player's own volume moves.
// - Client: the top bar's remote button and sheet (screens/remote_sheet.dart) and Play on… send through
//   Devices.remote.
//
// Debugging: a command that does nothing on the target: is gerdTV running there (the listener only runs while it
// does), and is the same account open there (Play on… finds the item by its key in the target's catalogue)?

import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../platform/platform_bridge.dart';
import '../src/rust/api/library.dart';
import 'session.dart';
import '../screens/names.dart';
import '../screens/search_all_screen.dart';

/// What a target answers: what plays there ([item]: its key; empty [title]: nothing), and where it stood when it answered. The remote
/// moves [pos] on by the time since the answer came while it plays ([at] is the remote's own clock: two devices'
/// clocks may differ).
typedef RemoteStatus = ({
  String item,
  String title,
  String sub,
  bool playing,
  bool live,
  double pos,
  double dur,
  DateTime at,
});

/// Reads a target's answer; an unreadable one (a newer gerdTV's) reads as nothing playing.
RemoteStatus parseRemoteStatus(String raw, DateTime at) {
  Map<String, Object?> m;
  try {
    m = jsonDecode(raw) as Map<String, Object?>;
  } catch (_) {
    m = const {};
  }
  double n(Object? v) => v is num ? v.toDouble() : 0;
  return (
    item: m['item'] as String? ?? '',
    title: m['title'] as String? ?? '',
    sub: m['sub'] as String? ?? '',
    playing: m['playing'] == true,
    live: m['live'] == true,
    pos: n(m['pos']),
    dur: n(m['dur']),
    at: at,
  );
}

/// Where the target's playback stands at [now], moved on from the answer while it plays (never past the end).
double remotePosition(RemoteStatus s, DateTime now) {
  if (!s.playing) return s.pos;
  final p = s.pos + now.difference(s.at).inMilliseconds / 1000;
  return s.dur > 0 && p > s.dur ? s.dur : p;
}

/// This device as a remote's target: runs the commands and keeps the status the listener answers with.
class RemoteTarget {
  RemoteTarget(this._session);
  final Session _session;

  /// Where the status was last published from: a position that drifts further than [_drift] from what the remote
  /// extrapolates (a seek, a stall) publishes again; otherwise only a change of item or pause does.
  double _pos = 0;
  DateTime _posAt = DateTime.now();
  static const _drift = 2.0;
  StreamSubscription<Duration>? _positionSub, _durationSub;
  String _sub = '';
  bool _attached = false;

  /// The player's volume before a remote's mute, for iOS (no system volume there).
  double _unmuteTo = 100;

  /// Starts publishing the status (once the listener runs; Devices calls it).
  void attach() {
    if (_attached) return;
    _attached = true;
    _session.nowPlaying.addListener(_onItem);
    _session.userPaused.addListener(publish);
    _onItem();
  }

  /// A new item (or none): its programme for live, and the position's watch while something plays. The player exists
  /// only once something played (Session creates it on demand), so it's watched only then; again per item, as the
  /// session may play it in another player (Apple's for live).
  void _onItem() {
    final it = _session.nowPlaying.value;
    _sub = '';
    unawaited(_positionSub?.cancel());
    unawaited(_durationSub?.cancel());
    _positionSub = it == null
        ? null
        : _session.player.stream.position.listen(_onPosition);
    // The length is known only once the stream opened (after nowPlaying changed): the remote's bar needs it.
    _durationSub = it == null
        ? null
        : _session.player.stream.duration.listen((_) => publish());
    if (it != null && it.kind == ItemKind.live) unawaited(_loadSub(it));
    publish();
  }

  Future<void> _loadSub(ItemInfo it) async {
    final nn = await _session.library?.nowNext(keys: [it.key]);
    final now = nn?.firstOrNull?.now?.title;
    if (now == null || _session.nowPlaying.value?.key != it.key) return;
    _sub = now;
    publish();
  }

  void _onPosition(Duration p) {
    final secs = p.inMilliseconds / 1000;
    final expected = _session.userPaused.value
        ? _pos
        : _pos + DateTime.now().difference(_posAt).inMilliseconds / 1000;
    if ((secs - expected).abs() > _drift) publish();
  }

  /// The status as the listener answers it from now on.
  void publish() => _session.devices.setRemoteStatus(jsonEncode(status()));

  @visibleForTesting
  Map<String, Object?> status() {
    final it = _session.nowPlaying.value;
    if (it == null) return const {'title': ''};
    final st = _session.player.state;
    _pos = st.position.inMilliseconds / 1000;
    _posAt = DateTime.now();
    return {
      'item': it.key,
      'title': it.label,
      'sub': _sub,
      'playing': !_session.userPaused.value,
      'live': it.kind == ItemKind.live,
      'pos': _pos,
      'dur': st.duration.inMilliseconds / 1000,
    };
  }

  /// Runs a remote's command (JSON; an unknown or unreadable one is ignored, e.g. from a newer gerdTV):
  /// toggle, stop, next, prev, back10, fwd10, volUp, volDown, mute, key (up, down, left, right, ok, back),
  /// play (item: key, pos: seconds), sync (item, pos, playing: watch together, together.dart), search (q: the text typed on the remote; opens the search page), take
  /// (url, item: a download this device fetches from the other one, downloads.dart), status (only asks).
  Future<void> handle(String raw) async {
    Map<String, Object?> m;
    try {
      m = jsonDecode(raw) as Map<String, Object?>;
    } catch (_) {
      return;
    }
    final s = _session;
    // Any real user command from a phone remote counts as activity (passive status polls, watch-together heartbeats
    // and stop itself do not).
    final cmd = m['c'];
    if (cmd is String &&
        !const {'status', 'sync', 'stop', 'take'}.contains(cmd)) {
      s.stillWatching.active();
    }
    switch (cmd) {
      case 'toggle':
        if (s.nowPlaying.value != null) await s.userPause(!s.userPaused.value);
      case 'stop':
        // The player screen closes itself when playback ends.
        if (s.nowPlaying.value != null) await s.stopPlayback();
      case final String c when c == 'next' || c == 'prev':
        s.playerRemote?.call(
          c,
        ); // only with the player open: its list is what zaps
      case final String c when c == 'back10' || c == 'fwd10':
        if (s.playerRemote?.call(c) != true && s.nowPlaying.value != null) {
          final p = s.player;
          await p.seek(
            p.state.position + Duration(seconds: c == 'fwd10' ? 10 : -10),
          );
        }
      case final String c when c == 'volUp' || c == 'volDown' || c == 'mute':
        if (!await PlatformBridge.systemVolume(c)) await _playerVolume(c);
      case 'key':
        final key = m['key'];
        if (key == 'back') {
          // As the system's Back arrives (WidgetsApp's didPopRoute): the top route may hold it (PopScope).
          await s.navigatorKey.currentState?.maybePop();
        } else if (key is String) {
          pressKey(key);
        }
      case 'play':
        final key = m['item'];
        if (key is String) await _play(key, m['pos']);
      case 'sync':
        await s.together.follow(m, _play);
      case 'take':
        await s.downloads.take(m);
      case 'search':
        final q = m['q'];
        if (q is! String) return;
        final type = s.typeSearch;
        if (type != null) {
          type(q);
        } else {
          // No search page open: one opens on top with the text (its field registers itself as typeSearch).
          unawaited(
            s.navigatorKey.currentState?.push(
              MaterialPageRoute<void>(
                builder: (_) => SearchAllScreen(session: s, query: q),
              ),
            ),
          );
        }
    }
  }

  /// Plays [key] here (as a reminder or the menu bar does) and, for a movie or episode, goes to where the remote's
  /// device stopped once the stream knows its length.
  Future<void> _play(String key, Object? pos) async {
    final open = _session.openKey;
    if (open == null) return;
    if (pos is! num || pos <= 0) return open(key);
    // Watched before the open starts: the new stream's length, once this item is the one playing (the player may
    // still hold the previous item's). openKey isn't awaited: with the player closed it pushes the player's route,
    // which completes only when the player closes.
    final p = _session.player;
    final opened = p.stream.duration
        .firstWhere(
          (d) => d > Duration.zero && _session.nowPlaying.value?.key == key,
        )
        .timeout(const Duration(seconds: 20));
    unawaited(open(key));
    try {
      await opened;
    } on TimeoutException {
      return; // the stream never said its length: it plays from where gerdTV itself starts it
    }
    await p.seek(Duration(milliseconds: (pos * 1000).round()));
  }

  /// iOS: the player's own volume (0–100) in steps of 10; mute remembers the volume before.
  Future<void> _playerVolume(String c) async {
    final p = _session.player;
    final v = p.state.volume;
    if (c == 'mute') {
      if (v > 0) _unmuteTo = v;
      return p.setVolume(v > 0 ? 0 : _unmuteTo);
    }
    await p.setVolume((v + (c == 'volUp' ? 10 : -10)).clamp(0, 100));
  }
}

/// The D-pad's keys as a remote control sends them; OK is the remote's select (the TV's OK, which every screen and
/// Flutter's default shortcuts also take as activate).
const _keys = {
  'up': (LogicalKeyboardKey.arrowUp, PhysicalKeyboardKey.arrowUp),
  'down': (LogicalKeyboardKey.arrowDown, PhysicalKeyboardKey.arrowDown),
  'left': (LogicalKeyboardKey.arrowLeft, PhysicalKeyboardKey.arrowLeft),
  'right': (LogicalKeyboardKey.arrowRight, PhysicalKeyboardKey.arrowRight),
  'ok': (LogicalKeyboardKey.select, PhysicalKeyboardKey.select),
};

/// Presses and releases a D-pad key ([_keys]) here, as the keyboard would: the keyboard's state and its global
/// handlers first (the player's controls stay up on any key), then the focused widget and its ancestors until one
/// handles it (FocusManager's own order; its entry point takes only a native key message, so the walk is done here).
@visibleForTesting
void pressKey(String name) {
  final k = _keys[name];
  if (k == null) return;
  final (logical, physical) = k;
  final at = Duration(microseconds: DateTime.now().microsecondsSinceEpoch);
  for (final e in <KeyEvent>[
    KeyDownEvent(physicalKey: physical, logicalKey: logical, timeStamp: at),
    KeyUpEvent(physicalKey: physical, logicalKey: logical, timeStamp: at),
  ]) {
    if (HardwareKeyboard.instance.handleKeyEvent(e)) continue;
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null) continue;
    for (final node in [focus, ...focus.ancestors]) {
      final r = node.onKeyEvent?.call(node, e) ?? KeyEventResult.ignored;
      if (r != KeyEventResult.ignored) break; // handled, or skip the rest
    }
  }
}
