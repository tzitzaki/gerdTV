// Watch together: a movie or episode runs on two paired gerdTVs at the same place. The device it was started on leads:
// it tells the other one (remote.dart's channel, command "sync") what plays, where it stands and whether it is paused,
// every few seconds and at once when that changes; the other one follows ([follow]). Pausing works on both: the answer
// to each command is the other device's status as it was before it, so a paused state there that wasn't sent from here
// was its user's doing, and this device follows that one.
//
// Each device plays its own stream from the provider, so the account needs two connections.
//
// Debugging: the two drift apart by more than [drift]: one of them buffers (the leader's shows as a pause on the
// other), or their answers take the relay instead of the local network (Devices.remote).

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../src/rust/api/library.dart';
import '../src/rust/api/pairing.dart';
import 'session.dart';

class Together {
  Together(this._session);
  final Session _session;

  /// The device that follows this one, null while nothing is watched together.
  final peer = ValueNotifier<PeerInfo?>(null);

  /// Why it ended, for a note in the player: the other device stopped or no longer answers.
  final ended = ValueNotifier<PeerInfo?>(null);

  /// How often the leader says where it stands, and how far (seconds) the follower may be off before it seeks: less
  /// would seek for the network's own delay.
  static const every = Duration(seconds: 5);
  static const drift = 1.5;

  Timer? _timer;
  String _item = '';

  /// This start, so the follower opens an item once per start: after its user stopped it there, the next "sync" must
  /// not bring it back, but a new start must.
  int _id = 0;

  /// What was last sent as "playing"; whether the other device was seen playing the item, and doing as it was told
  /// (only then is a difference its user's doing, not a command it hasn't carried out yet).
  bool? _sent;
  bool _joined = false, _agreed = false;
  bool _busy = false, _again = false;
  int _silent = 0;

  /// A live channel has no common place to keep, and the rest exists only on this device.
  static bool possible(ItemInfo it) =>
      it.kind == ItemKind.movie && it.key.startsWith('movie:') ||
      it.kind == ItemKind.episode && !it.key.startsWith('premiumize:');

  void start(PeerInfo with_) {
    stop();
    final it = _session.nowPlaying.value;
    if (it == null) return;
    ended.value = null;
    peer.value = with_;
    _item = it.key;
    _id = DateTime.now().millisecondsSinceEpoch;
    _sent = null;
    _joined = _agreed = false;
    _silent = 0;
    _session.userPaused.addListener(_now);
    _session.nowPlaying.addListener(_onItem);
    _timer = Timer.periodic(every, (_) => _now());
    _now();
  }

  /// Ends it; the other device plays on by itself.
  void stop() {
    if (peer.value == null) return;
    _timer?.cancel();
    _session.userPaused.removeListener(_now);
    _session.nowPlaying.removeListener(_onItem);
    peer.value = null;
  }

  /// The next episode goes on together; stopping ends it.
  void _onItem() {
    final it = _session.nowPlaying.value;
    if (it == null || !possible(it)) return stop();
    if (it.key == _item) return;
    _item = it.key;
    _sent = null;
    _joined = _agreed = false;
    _now();
  }

  void _now() => unawaited(_sync());

  Future<void> _sync() async {
    final to = peer.value;
    if (to == null) return;
    if (_busy) {
      _again =
          true; // a pause while the last one is on its way: sent right after it
      return;
    }
    _busy = true;
    final st = _session.player.state;
    final id = _id, item = _item, before = _sent;
    // While this one buffers the other one waits, instead of running ahead and seeking back.
    final playing = !_session.userPaused.value && !st.buffering;
    try {
      final a = await _session.devices.remote(to, {
        'c': 'sync',
        'id': id,
        'item': item,
        'pos': st.position.inMilliseconds / 1000,
        'playing': playing,
      });
      if (peer.value != to || id != _id || item != _item) return;
      _sent = playing;
      _silent = 0;
      if (a.item == item) {
        _joined = true;
        if (a.playing == before) {
          _agreed = true;
        } else if (_agreed && before == playing) {
          await _session.userPause(!a.playing); // its user paused, or went on
        }
      } else if (_joined) {
        _end(to); // stopped there, or something else plays
      }
    } catch (_) {
      // One lost answer is nothing; three in a row: it's gone.
      if (peer.value == to && id == _id && ++_silent >= 3) _end(to);
    } finally {
      _busy = false;
      if (_again) {
        _again = false;
        _now();
      }
    }
  }

  void _end(PeerInfo who) {
    stop();
    ended.value = who;
  }

  /// The other device's side: what the leader's "sync" asks for. [open] plays an item from a place (RemoteTarget).
  String _opened = '';
  Future<void> follow(
    Map<String, Object?> m,
    Future<void> Function(String item, Object? pos) open,
  ) async {
    final item = m['item'], pos = m['pos'], playing = m['playing'] == true;
    if (item is! String || pos is! num) return;
    final s = _session;
    final start = '${m['id']} $item', known = _opened == start;
    _opened = start; // also what already played here: stopping it must not bring it back
    if (s.nowPlaying.value?.key != item) {
      if (!known) await open(item, pos);
      return;
    }
    final p = s.player;
    if (s.userPaused.value == playing) await s.userPause(!playing);
    // Not while it loads: a seek then starts the loading over.
    if (p.state.buffering || p.state.duration == Duration.zero) return;
    final at = p.state.position.inMilliseconds / 1000;
    if ((at - pos).abs() > drift) {
      await p.seek(Duration(milliseconds: (pos * 1000).round()));
    }
  }
}
