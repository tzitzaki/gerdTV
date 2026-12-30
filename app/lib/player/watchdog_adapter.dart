// The Dart half of the playback watchdog (docs/ARCHITECTURE.md, "Playback pipeline"). It owns no policy: it sets
// the buffer preset's mpv options on media_kit's player, translates media_kit's streams (and app resume) into
// watchdog events, and runs the commands the Rust watchdog returns. All decisions live in
// crates/gerdtv-core/src/playback.rs.
//
// Debug hints: `reconnecting` > 0 means the watchdog is between reloads; `failure` set means it stopped on a hard
// error (login refused, blocked). Set PlayerConfiguration.logLevel to MPVLogLevel.debug to see mpv's own reconnect
// attempts (FFmpeg's stream-lavf-o reconnect runs before ours).

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';

import '../services/diagnostics.dart';
import '../src/rust/api/diag.dart';
import '../src/rust/api/film.dart';
import '../src/rust/api/playback.dart';

/// Builds the play URL: `hls` asks for the `.m3u8` form of a live channel (it holds credentials: never log it).
typedef UrlFor = String Function({required bool hls});

/// One finished recovery episode, for stream_health.
typedef OnHealth = void Function(
  String trigger,
  int attempts,
  bool recovered,
  int secs,
);

class WatchdogAdapter {
  WatchdogAdapter(
    this.player, {
    this.onHealth,
    this.onRememberHls,
    this.onRaiseBuffer,
    this.onBitrate,
    this.cacheDir,
    this.filmCacheBytes,
    this.mayReadAhead,
    this.userPaused,
  });

  /// Whether the film cache may read ahead of mpv now (not while a recording shares the line).
  final bool Function()? mayReadAhead;

  /// Whether the user paused. A stream opens paused then: a pause pressed while a channel was still opening (or before
  /// a reload) was lost, and it played on under a "paused" player.
  final bool Function()? userPaused;
  bool get _paused => userPaused?.call() ?? false;

  /// The folder for a buffer kept on disk (large presets); without one mpv keeps it in RAM.
  final Future<String> Function()? cacheDir;

  /// The disk budget of the film cache (core filmcache.rs); without it films play from their own address.
  final Future<int> Function()? filmCacheBytes;

  /// Adaptive mode asked for more buffer on this channel; returns the new target seconds (applied at once).
  final int Function()? onRaiseBuffer;

  /// mpv measured the stream's video bitrate (bit/s): stored per channel to size the cache next time.
  final void Function(int bps)? onBitrate;

  /// The current buffer target in seconds (the overlay shows buffered vs. this).
  final ValueNotifier<int> target = ValueNotifier(8);

  /// Create every player with this: the watchdog needs mpv's warnings, because FFmpeg reports HTTP status
  /// errors ("HTTP error 403 Forbidden") at warn level, and media_kit only asks for errors by default.
  static const playerConfiguration = PlayerConfiguration(
    logLevel: MPVLogLevel.warn,
  );

  final Player player;
  final OnHealth? onHealth;

  /// The other URL form worked after a switch: store it for this channel (Library.setPreferHls).
  final void Function(bool hls)? onRememberHls;

  /// The current reconnect attempt, or 0 while playback is healthy (the overlay shows "Reconnecting (n)…").
  final ValueNotifier<int> reconnecting = ValueNotifier(0);

  /// Set when the watchdog gave up (a message for the user); null while playing or retrying.
  final ValueNotifier<String?> failure = ValueNotifier(null);

  Watchdog? _watchdog;
  BufferPreset _preset = BufferPreset.balanced;
  int _customSeconds = 0;
  int _timeshiftSeconds = 0;
  int _freeDiskBytes = 0;

  /// The running stream's bitrate, stored or measured (bit/s); null until known.
  int? _bitrate;
  bool _live = true;

  /// The running stream stuttered (CommandKind.fullBuffer): its pauses now fill the whole target.
  bool _waited = false;

  /// The film cache of what plays, null for a live channel or a film that plays from its own address.
  FilmStream? _film;

  /// How much of the film (0–1) lies on disk right after what mpv holds itself.
  double get ahead => _film?.ahead() ?? 0;

  /// Counts every start and stop, so a start that waited for the provider knows it was overtaken.
  int _starts = 0;
  bool _bitrateReported = false;

  /// Sets a preset's mpv options (sized for [bitrate] when known) and the target the overlay compares with.
  Future<void> _applyBuffer(
    NativePlayer native,
    BufferPreset preset,
    int customSeconds,
  ) async {
    // Always the whole set, timeshift included (core mpv_options): set apart, a re-applied preset once turned the
    // back buffer's disk off and it grew in RAM.
    final options = bufferOptions(
      preset: preset,
      customSeconds: customSeconds,
      bitrateBps: _bitrate == null ? null : BigInt.from(_bitrate!),
      cacheDir: await cacheDir?.call() ?? '',
      live: _live,
      waited: _waited,
      timeshiftSeconds: _timeshiftSeconds,
      freeDiskBytes: BigInt.from(_freeDiskBytes),
    );
    for (final o in options) {
      await native.setProperty(o.name, o.value);
      if (o.name == 'cache-pause-wait') target.value = int.parse(o.value);
    }
  }

  /// One mpv property of the running stream (the next [play] sets its own).
  Future<void> setProperty(String name, String value) =>
      (player.platform as NativePlayer).setProperty(name, value);

  UrlFor? _urlFor;
  final List<StreamSubscription<Object?>> _subs = [];
  Timer? _ticker;

  /// When the last tick ran: a frozen app (sleep, suspended) misses ticks, one playing in the background doesn't.
  DateTime _lastTick = DateTime.now();
  AppLifecycleListener? _lifecycle;
  Duration _lastPosition = Duration.zero;

  /// Opens a stream with [preset]'s buffer options and starts watching it.
  Future<void> play(
    UrlFor urlFor, {
    required bool live,
    BufferPreset preset = BufferPreset.balanced,
    int customSeconds = 0,
    int? bitrate,
    bool adaptive = false,
    bool preferHls = false,
    int timeshiftSeconds = 0,
    int freeDiskBytes = 0,
    List<MpvOption> extraOptions = const [],
    String userAgent = '',
    Duration? start,
  }) async {
    final stopped = stop();
    final run = _starts; // this start's number, taken before any wait: a later one's made both think they were last
    await stopped;
    final url = live
        ? null
        : await _throughCache(urlFor(hls: false), userAgent, run);
    if (url != null) urlFor = ({required hls}) => url;
    await _inTurn(() async {
      // Zapped or stopped while the provider was asked, or while an earlier start was set up.
      if (run != _starts) return;
      _live = live;
      _waited = false;
      _urlFor = urlFor;
      _preset = preset;
      _customSeconds = customSeconds;
      _timeshiftSeconds = timeshiftSeconds;
      _freeDiskBytes = freeDiskBytes;
      _bitrate = (bitrate ?? 0) > 0 ? bitrate : null;
      final native = player.platform as NativePlayer;
      await _applyBuffer(native, preset, customSeconds);
      for (final o in extraOptions) {
        await native.setProperty(o.name, o.value);
      }
      // One mpv plays everything and keeps its properties, so the profile's own User-Agent is set or put back to mpv's
      // default ("libmpv") at every start.
      await native.setProperty(
        'user-agent',
        userAgent.isEmpty ? 'libmpv' : userAgent,
      );
      _watchdog = Watchdog(
        live: live,
        // The preset's own seconds, not the shorter wait at the start.
        targetSeconds: parseBuffer(
          key: bufferKey(preset: preset, customSeconds: customSeconds),
        ).seconds,
        preferHls: preferHls,
        adaptive: adaptive,
      );
      if (_paused) _run(_watchdog?.onUserPause(paused: true));
      _bitrateReported = false;
      // mpv's measured video bitrate (bit/s): reported once per stream; the cache is resized for it right away.
      await native.observeProperty('video-bitrate', (v) async {
        final bps = double.tryParse(v)?.round() ?? 0;
        if (bps > 0 && !_bitrateReported) {
          _bitrateReported = true;
          onBitrate?.call(bps);
          _bitrate = bps;
          await _applyBuffer(
            native,
            _preset,
            _customSeconds,
          ); // demuxer-max-bytes can change while playing
        }
      });
      for (final p in _diagProperties) {
        await native.observeProperty(p, (v) async => _diag[p] = v);
      }
      // Until the stream is open, positions are the last channel's, which plays on while this one is set up: taken as
      // this one playing, its first loading looked like a stutter and waited for the whole target.
      var opened = false;
      _subs.addAll([
        // Position moving forward is the only reliable sign that playback really advances.
        player.stream.position.listen((p) {
          if (opened && p > _lastPosition) {
            _run(
              _watchdog?.onPosition(positionMs: BigInt.from(p.inMilliseconds)),
            );
          }
          _lastPosition = p;
        }),
        player.stream.buffering.listen(
          (b) => _run(_watchdog?.onBuffering(active: b)),
        ),
        player.stream.completed.listen((done) {
          if (done) _run(_watchdog?.onEndOfFile());
        }),
        player.stream.error.listen((e) async {
          // A sound filter this libmpv lacks ("Audio filter initialized failed!"): mpv gives up the sound, and every
          // reload failed the same way. Without the filter the reload below plays.
          if (e.startsWith('Audio filter')) await native.setProperty('af', '');
          _run(_watchdog?.onError(message: e));
        }),
        // FFmpeg reports HTTP status errors ("http: HTTP error 403 Forbidden") as warnings, which media_kit
        // never puts on `error`; read them from mpv's log (needs [playerConfiguration]).
        player.stream.log.listen((l) {
          // Every mpv warning or error goes into the diagnostics log (redacted there; repeats are counted).
          Diagnostics.log('mpv ${l.level} ${l.prefix}: ${l.text.trim()}');
          if (l.prefix == 'ffmpeg' && l.text.startsWith('http: HTTP error')) {
            _run(_watchdog?.onError(message: l.text));
          }
        }),
      ]);
      _lastTick = DateTime.now();
      var ticks = 0;
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        _lastTick = DateTime.now();
        _run(_watchdog?.onTick());
        _film?.setAhead(on_: mayReadAhead?.call() ?? true);
        if (++ticks % 60 == 0) unawaited(_diagnosticsLine());
      });
      // Back from sleep or the background: the core reloads live only if the app was frozen (seconds since the
      // last tick), since a stream that kept playing in the background is fine.
      _lifecycle = AppLifecycleListener(onResume: wake);
      // Overtaken during the setup: the old channel isn't opened any more (it would take the account's connection);
      // the stop waiting behind this turn clears what was set up.
      if (run != _starts) return;
      await player.open(
        Media(urlFor(hls: preferHls), start: start), // start: continue watching
        play: !_paused,
      );
      opened = true;
    });
  }

  /// One setup or teardown of the player after the other: each takes several steps in mpv, and two at once mixed
  /// theirs (fast zapping: the last channel's start failed on the one before it).
  Future<void> _turn = Future.value();
  Future<void> _inTurn(Future<void> Function() step) {
    final mine = _turn.then((_) => step());
    // A failure is its caller's to hear of; the next one goes on.
    _turn = mine.catchError((Object _) {});
    return mine;
  }

  /// The film's address on this device (core filmcache.rs: a switched track or a short skip is then read from disk),
  /// or its own when it can't be cached: a recording, a running download (which serves itself from this device), a
  /// playlist, a server without ranges, a refusal (which mpv then runs into itself, so the watchdog shows why).
  Future<String> _throughCache(String url, String userAgent, int run) async {
    final bytes = await filmCacheBytes?.call();
    final path = Uri.tryParse(url);
    if (bytes == null ||
        run != _starts ||
        path == null ||
        !path.scheme.startsWith('http') ||
        path.host == '127.0.0.1' ||
        path.path.endsWith('.m3u8')) {
      return url;
    }
    try {
      final film = await startFilm(
        url: url,
        userAgent: userAgent.isEmpty ? 'libmpv' : userAgent,
        cacheDir: await cacheDir?.call() ?? '',
        maxBytes: BigInt.from(bytes),
      );
      if (run != _starts) {
        film.stop();
        return url;
      }
      _film = film;
      return film.url();
    } catch (e) {
      Diagnostics.log('film cache: $e; playing directly');
      return url;
    }
  }

  /// The same for Apple's player, which would ask the provider several times at once (the account may allow a single
  /// connection): the film's address on this device, until [stop]. null when it can't be served that way or another
  /// start overtook this one.
  Future<String?> filmAddress(String url, String userAgent) async {
    final stopped = stop();
    final run = _starts;
    await stopped;
    final address = await _throughCache(url, userAgent, run);
    if (run != _starts || address == url) return null;
    _ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _film?.setAhead(on_: mayReadAhead?.call() ?? true),
    );
    return address;
  }

  /// A new buffer for the running stream (the player's "Buffer for this channel"); mpv applies it at once.
  Future<void> applyBuffer(BufferPreset preset, int customSeconds) async {
    _preset = preset;
    _customSeconds = customSeconds;
    await _applyBuffer(player.platform as NativePlayer, preset, customSeconds);
  }

  /// User pause/resume: a paused stream is never treated as stalled.
  Future<void> pause() async {
    _run(_watchdog?.onUserPause(paused: true));
    await player.pause();
  }

  Future<void> resume() async {
    _run(_watchdog?.onUserPause(paused: false));
    await player.play();
  }

  /// Platform code calls these on resume and on connectivity changes.
  void wake() => _run(
    _watchdog?.onWake(
      frozenSecs: BigInt.from(DateTime.now().difference(_lastTick).inSeconds),
    ),
  );
  void networkChanged() => _run(_watchdog?.onNetworkChanged());

  Future<void> stop() async {
    _starts++;
    _film?.stop();
    _film = null;
    await _inTurn(_tearDown);
  }

  Future<void> _tearDown() async {
    _ticker?.cancel();
    for (final p in ['video-bitrate', ..._diagProperties]) {
      try {
        await (player.platform as NativePlayer).unobserveProperty(p);
      } catch (_) {
        // Not observed yet.
      }
    }
    _diag.clear();
    _lifecycle?.dispose();
    _lifecycle = null;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    _watchdog = null;
    reconnecting.value = 0;
    failure.value = null;
  }

  /// The running stream's frame rate, 0 until mpv knows it (Android TV: the display's mode follows it).
  double get fps => double.tryParse(_diag['container-fps'] ?? '') ?? 0;

  /// mpv properties the once-a-minute diagnostics line shows, kept up to date by mpv's observers. Never read with
  /// getProperty: media_kit answers that synchronously on the UI isolate, so a stuck mpv would freeze the app inside
  /// the very line meant to show the freeze.
  static const _diagProperties = [
    'hwdec-current',
    'cache-on-disk',
    'demuxer-max-back-bytes',
    'paused-for-cache',
    'frame-drop-count',
    'decoder-frame-drop-count',
    'container-fps', // [fps]
  ];
  final _diag = <String, String>{};

  /// Once a minute while playing, one line in the diagnostics log: memory (this process and the device), what mpv
  /// holds (cache on disk or in RAM), where playback stands and how much is buffered, the decoder and dropped
  /// frames, and the frames Flutter drew (none while the heartbeat runs: the raster thread or the video surface is
  /// stuck, not the UI isolate).
  Future<void> _diagnosticsLine() async {
    final free = await diagMemAvailableKib().catchError((Object _) => null);
    final s = player.state;
    Diagnostics.log(
      'playing: rss ${Diagnostics.rssMb()} MB, device free '
      '${free == null ? '?' : '${free ~/ BigInt.from(1024)} MB'}, '
      '${Diagnostics.takeFrames()}, position ${s.position.inSeconds} s, '
      'buffered ${(s.buffer - s.position).inSeconds} s, '
      '${[for (final e in _diag.entries) '${e.key}=${e.value}'].join(' ')}',
    );
  }

  void _run(List<WatchdogCommand>? commands) {
    for (final c in commands ?? const <WatchdogCommand>[]) {
      if (c.kind != CommandKind.health) {
        Diagnostics.log('watchdog: ${c.kind.name} attempt ${c.attempt}');
      }
      switch (c.kind) {
        case CommandKind.reload:
          _lastPosition = Duration.zero;
          // Live: reopening joins at the live edge. VOD: continue where it stopped.
          final ms = c.resumeMs;
          unawaited(
            player.open(
              Media(
                _urlFor!(hls: c.hls),
                start: ms == null ? null : Duration(milliseconds: ms.toInt()),
              ),
              play: !_paused,
            ),
          );
        case CommandKind.showReconnecting:
          reconnecting.value = c.attempt;
        case CommandKind.raiseBuffer:
          final secs = onRaiseBuffer?.call();
          if (secs != null) {
            _preset = BufferPreset.custom;
            _customSeconds = secs;
            unawaited(
              _applyBuffer(player.platform as NativePlayer, _preset, secs),
            );
          }
        case CommandKind.fullBuffer:
          _waited = true;
          unawaited(applyBuffer(_preset, _customSeconds));
        case CommandKind.hideReconnecting:
          reconnecting.value = 0;
        case CommandKind.fail:
          failure.value = c.message;
          unawaited(player.stop());
        case CommandKind.rememberHls:
          onRememberHls?.call(c.hls);
        case CommandKind.health:
          onHealth?.call(c.trigger, c.attempt, c.recovered, c.secs.toInt());
      }
    }
  }
}
