// New, because nothing owned "two engines behind one player": on Apple platforms live channels play in AVPlayer
// and the rest in mpv, while every screen listens to one Player (lib/player/switch_player.dart). Owns: the switching
// player follows only the active engine and sends commands to it; AVPlayer's native state becomes media_kit's state
// (position, the live edge as the buffer end, tracks, errors) and its commands reach the channel in AVPlayer's units;
// AVPlayer's picture is one native view (the layer Picture-in-Picture lifts), and a restore is confirmed once it shows.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show TextureLayer;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/player/av_player.dart';
import 'package:gerdtv/player/switch_player.dart';
import 'package:gerdtv/player/watchdog_adapter.dart';
import 'package:gerdtv/screens/player_screen.dart' show playerVideo;
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/playback.dart';
import 'package:gerdtv/src/rust/api/tracking.dart';
import 'package:gerdtv_avplayer/gerdtv_avplayer.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
// ignore: implementation_imports
import 'package:media_kit_video/src/video/video_hole.dart';

import 'support/fake_core.dart';
import 'support/memory_secrets.dart';

class _RecordingAdapter extends Fake implements WatchdogAdapter {
  @override
  final ValueNotifier<int> target = ValueNotifier(8);
  @override
  final ValueNotifier<int> reconnecting = ValueNotifier(0);
  @override
  final ValueNotifier<String?> failure = ValueNotifier(null);
  final played = <String>[];
  final starts = <Duration?>[];
  int pauses = 0;

  /// What Apple's player is given for a film, null when the server can't (then mpv plays it).
  String? film = 'http://127.0.0.1:1/film';
  @override
  Future<String?> filmAddress(String url, String userAgent) async => film;

  @override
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
    played.add(urlFor(hls: false));
    starts.add(start);
  }

  @override
  Future<void> pause() async => pauses++;
  @override
  Future<void> resume() async {}
  @override
  Future<void> stop() async {}
}

class _PlayLibrary extends Fake implements Library {
  final prepareGate = <String, Completer<void>>{};
  final settings = <String, String>{};
  int? resumeAt;
  final saved = <(String, int, int)>[];

  @override
  Future<void> prepareStream({required String key}) async {
    await prepareGate[key]?.future;
  }

  @override
  String streamUrl({required String key, required bool preferHls}) =>
      'http://example.invalid/$key';

  @override
  String? catchupUrl({
    required String key,
    required int start,
    required int stop,
  }) => 'http://example.invalid/catchup/$key/$start';

  @override
  BufferChoice bufferFor({required String key}) =>
      const BufferChoice(preset: BufferPreset.balanced, seconds: 5);

  @override
  BigInt bitrate({required String key}) => BigInt.zero;

  @override
  bool preferHls({required String key}) => false;

  @override
  String? setting({required String key}) => settings[key];

  @override
  Future<void> touchRecent({required String key}) async {}

  @override
  int? resumePosition({required String key}) => resumeAt;

  @override
  Future<bool> saveProgress({
    required String key,
    required int position,
    required int duration,
  }) async {
    saved.add((key, position, duration));
    return false;
  }

  @override
  Future<List<NowNext>> nowNext({required List<String> keys}) async => [
    for (final _ in keys) const NowNext(),
  ];

  @override
  Future<TrackItem?> trackItem({required String key}) async =>
      key.startsWith('movie:')
      ? TrackItem(
          movie: true,
          name: key,
          year: 2024,
          show_: '',
          season: 0,
          number: 0,
          tmdb: null,
        )
      : null;

  @override
  Future<(String, double)> trackStep({
    required String key,
    required String action,
    required int position,
    required int duration,
  }) async => (action, 0.0);
}

class _PlaySession extends Session {
  _PlaySession(_PlayLibrary lib)
    : super(secrets: MemorySecrets(), appDir: '/nonexistent') {
    library = lib;
  }
  final engine = _Engine();
  @override
  late final Player player = Player(platformPlayer: engine);
  final fakeAdapter = _RecordingAdapter();
  @override
  WatchdogAdapter get adapter => fakeAdapter;
}

/// An engine that records commands and emits positions on demand.
class _Engine extends PlatformPlayer {
  _Engine() : super(configuration: const PlayerConfiguration());
  final calls = <String>[];

  void at(int secs) {
    state = state.copyWith(position: Duration(seconds: secs));
    positionController.add(state.position);
  }

  @override
  Future<void> seek(Duration d) async => calls.add('seek ${d.inSeconds}');
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<Uint8List?> screenshot({
    String? format = 'image/jpeg',
    bool includeLibassSubtitles = false,
  }) async {
    calls.add('screenshot $format');
    return Uint8List(4);
  }

  @override
  Future<void> setVolume(double volume) async =>
      calls.add('volume ${volume.round()}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the switching player follows only the active engine', () async {
    final mpv = _Engine(), av = _Engine();
    final front = SwitchPlatformPlayer(mpv);
    final seen = <int>[];
    front.stream.position.listen((p) => seen.add(p.inSeconds));
    mpv.at(5);
    await pumpEventQueue();
    front.switchTo(av);
    mpv.at(6); // the old engine is no longer heard
    av.at(100);
    await pumpEventQueue();
    expect(seen, [5, 100]);
    expect(front.state.position, const Duration(seconds: 100));
    await front.seek(const Duration(seconds: 90));
    await front.pause();
    // The seek bar's previews: not forwarded, they stayed empty without a word.
    expect(await front.screenshot(format: null), hasLength(4));
    expect(av.calls, ['seek 90', 'pause', 'screenshot null']);
    expect(mpv.calls, isEmpty);

    // A muted player stays muted when the other engine takes over.
    av.state = av.state.copyWith(volume: 0);
    front.state = av.state;
    front.switchTo(mpv);
    expect(mpv.calls, ['volume 0']);
  });

  test('AVPlayer state and commands map onto media_kit', () async {
    final calls = <MethodCall>[];
    const channel = MethodChannel(avPlayerChannel);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
    final av = AvPlatformPlayer();
    final errors = <String>[];
    av.stream.error.listen(errors.add);
    await av.openUrl(
      'http://127.0.0.1:1/t/index.m3u8',
      bufferSecs: 8,
      userAgent: 'Player/1.0',
    );
    expect(calls.single.arguments, {
      'url': 'http://127.0.0.1:1/t/index.m3u8',
      'bufferSecs': 8.0,
      'userAgent': 'Player/1.0',
    });

    Future<void> native(Map<String, Object?> state) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              avPlayerChannel,
              const StandardMethodCodec().encodeMethodCall(
                MethodCall('state', state),
              ),
              (_) {},
            );
    await native({
      'position': 1200.5,
      'duration': 0.0,
      'seekStart': 0.0,
      'seekEnd': 1210.0,
      'playing': true,
      'buffering': false,
      'width': 1920.0,
      'height': 1080.0,
      'pip': true,
      'audio': ['Deutsch', 'English'],
      'audioIndex': 1,
      'subtitles': ['Deutsch'],
      'subtitleIndex': -1,
      'audioLanguages': ['de', 'und'],
      'completed': false,
    });
    final s = av.state;
    expect(s.position, const Duration(milliseconds: 1200500));
    expect(s.buffer, const Duration(seconds: 1210), reason: 'the live edge');
    expect((s.playing, s.width, s.height), (true, 1920, 1080));
    expect(av.pip.value, isTrue);
    expect(s.tracks.audio.map((t) => t.id), ['auto', 'no', 'av:0', 'av:1']);
    expect(s.track.audio.title, 'English');
    expect(s.tracks.audio.map((t) => t.language), [null, null, 'de', null]);
    expect(s.track.subtitle.id, 'no');

    calls.clear();
    await av.seek(const Duration(milliseconds: 1195500));
    await av.setVolume(50);
    await av.setSubtitleTrack(const SubtitleTrack('av:0', 'Deutsch', null));
    await av.setAudioTrack(AudioTrack.auto()); // AVPlayer's own choice stays
    expect(calls.map((c) => [c.method, c.arguments]), [
      [
        'seek',
        {'secs': 1195.5},
      ],
      [
        'setVolume',
        {'volume': 0.5},
      ],
      [
        'selectTrack',
        {'kind': 'subtitle', 'index': 0},
      ],
    ]);

    // Stop and the next channel keep the volume: the native side makes a new player, at full volume, per open.
    calls.clear();
    await av.stop();
    await av.openUrl('http://127.0.0.1:1/t/index.m3u8', bufferSecs: 8);
    expect(av.state.volume, 50);
    expect(calls.map((c) => c.method), ['stop', 'open', 'setVolume']);
    expect(calls.last.arguments, {'volume': 0.5});

    // The floating window's restore button (or back in the app) and its X (ends playback: Session.stopPlayback).
    var restored = 0, closed = 0;
    av.onPipRestore = () => restored++;
    av.onPipClosed = () => closed++;
    for (final c in const [MethodCall('pipRestore'), MethodCall('pipClosed')]) {
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            avPlayerChannel,
            const StandardMethodCodec().encodeMethodCall(c),
            (_) {},
          );
    }
    expect((restored, closed), (1, 1));

    await native({'position': 0.0, 'error': 'Cannot decode'});
    await pumpEventQueue();
    expect(errors, ['Cannot decode']);
  });
  testWidgets(
    'AVPlayer\'s picture is its native view, and a restore is confirmed once it shows',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(const MethodChannel(avPlayerChannel), (
        c,
      ) async {
        calls.add(c.method);
        return null;
      });
      // Flutter's own platform-view channel: creating the native view just succeeds here.
      messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      Future<void> native(String method, [Object? args]) =>
          messenger.handlePlatformMessage(
            avPlayerChannel,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall(method, args),
            ),
            (_) {},
          );
      final av = AvPlatformPlayer();
      final video = VideoController(
        Player(platformPlayer: av),
        create: avVideoController,
      );
      await native('state', {'width': 1920.0, 'height': 1080.0, 'pip': true});
      // The window's restore button: native waits for the player to show the picture again.
      await native('pipRestore');
      expect(
        av.restoring,
        isTrue,
        reason: 'the reopened player must not stop the window again',
      );

      for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
        debugDefaultTargetPlatformOverride = platform;
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: SizedBox(
                key: ValueKey(platform), // a new view per platform
                width: 400,
                height: 300,
                child: playerVideo(video, controls: NoVideoControls),
              ),
            ),
          ),
        );
        await tester.pump();
        final view = find.byWidgetPredicate(
          (w) => platform == TargetPlatform.iOS
              ? w is UiKitView && w.viewType == avPlayerViewType
              : w is AppKitView && w.viewType == avPlayerViewType,
        );
        expect(view, findsOneWidget, reason: '$platform');
        expect(find.byType(Texture), findsNothing, reason: '$platform');
        // Laid out at its final size (no scaling, PiP animates from there): 16:9 fitted into 400 × 300.
        expect(tester.getSize(view), const Size(400, 225));
      }
      // A zero-sized box (a parent mid-animation, a tiny window): no NaN size for the native view (0 / 0).
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox(
              width: 0,
              height: 0,
              child: playerVideo(video, controls: NoVideoControls),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      debugDefaultTargetPlatformOverride = null;
      expect(
        calls.where((c) => c == 'pipRestored'),
        hasLength(1),
        reason: 'only the first view after the restore confirms it',
      );
      expect(av.restoring, isFalse);
    },
  );

  test('switching titles quickly drops overtaken starts without opening or tracking them', () async {
    final core = useFakeCore();
    core.scrobbles.clear();
    final lib = _PlayLibrary();
    final session = _PlaySession(lib);
    addTearDown(session.dispose);

    // Link Simkl so _track('start') records into core.scrobbles when a start finishes.
    final simkl = session.tracking.services.firstWhere((s) => s.id == 'simkl');
    await session.tracking.load('p1', session.tracking.read('p1'));
    await session.tracking.setApp(simkl, ('cid', ''));
    await session.tracking.link(simkl, '{"access":"tok"}');

    ItemInfo movie(String key) => ItemInfo(
      key: key,
      kind: ItemKind.movie,
      name: key,
      category: 'g',
      logo: '',
      archiveDays: 0,
      group: '',
    );

    final gateA = lib.prepareGate['movie:a'] = Completer<void>();
    final playA = session.play(movie('movie:a'));
    // While movie:a is still awaiting prepareStream, switch to movie:b.
    await session.play(movie('movie:b'));
    expect(session.fakeAdapter.played, ['http://example.invalid/movie:b']);
    await pumpEventQueue();
    expect(core.scrobbles.where((s) => s.contains('start')), hasLength(1));

    // Now movie:a's prepareStream finishes: it must NOT open over movie:b or track 'start'.
    gateA.complete();
    await playA;
    await pumpEventQueue();
    expect(session.nowPlaying.value?.key, 'movie:b');
    expect(session.fakeAdapter.played, ['http://example.invalid/movie:b']);
    expect(core.scrobbles.where((s) => s.contains('start')), hasLength(1));

    // A start overtaken by stopPlayback also does not open or track 'start'.
    final gateC = lib.prepareGate['movie:c'] = Completer<void>();
    final playC = session.play(movie('movie:c'));
    await session.stopPlayback();
    gateC.complete();
    await playC;
    await pumpEventQueue();
    expect(session.nowPlaying.value, isNull);
    expect(session.fakeAdapter.played, ['http://example.invalid/movie:b']);
    expect(core.scrobbles.where((s) => s.contains('start')), hasLength(1));
  });

  test(
    'userPause(true) saves the running movie position immediately',
    () async {
      useFakeCore();
      final lib = _PlayLibrary();
      final session = _PlaySession(lib);
      addTearDown(session.dispose);
      session.playerOpen.value = true;
      await session.play(
        const ItemInfo(
          key: 'movie:save',
          kind: ItemKind.movie,
          name: 'Movie',
          category: 'g',
          logo: '',
          archiveDays: 0,
          group: '',
        ),
      );
      session.engine.state = session.engine.state.copyWith(
        position: const Duration(seconds: 320),
        duration: const Duration(seconds: 3600),
      );
      lib.saved.clear();
      await session.userPause(true);
      await pumpEventQueue();
      expect(lib.saved, [('movie:save', 320, 3600)]);
      // Resuming does not save again.
      lib.saved.clear();
      await session.userPause(false);
      await pumpEventQueue();
      expect(lib.saved, isEmpty);
    },
  );

  test(
    'Apple: MP4 movies play in AVPlayer, the rest and its failures in mpv',
    () async {
      useFakeCore();
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final opened = <Object?>[];
      messenger.setMockMethodCallHandler(const MethodChannel(avPlayerChannel), (
        c,
      ) async {
        if (c.method == 'open') opened.add(c.arguments);
        return null;
      });
      final lib = _PlayLibrary()..resumeAt = 600;
      final session = _PlaySession(lib);
      addTearDown(session.dispose);
      session.playerOpen.value = true;
      final adapter = session.fakeAdapter;
      Future<void> play(String key) => session.play(
        ItemInfo(
          key: key,
          kind: ItemKind.movie,
          name: key,
          category: 'g',
          logo: '',
          archiveDays: 0,
          group: '',
        ),
      );

      lib.settings.addAll({'audio_language': 'de', 'subtitle_language': 'off'});
      await play('a.mp4');
      expect(opened.single, {
        'url': 'http://127.0.0.1:1/film',
        'bufferSecs': 5.0,
        'userAgent': '',
        'film': true,
        'start': 600.0,
        'audio': ['de', 'deu', 'ger'],
        'subtitles': <String>[],
      });
      expect(session.onAvPlayer.value, isTrue);
      expect(adapter.played, isEmpty);

      // A file it can't play goes on in mpv where it is (also where no place is saved: 0:30), and stays there.
      await messenger.handlePlatformMessage(
        avPlayerChannel,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('state', {'position': 30.0, 'error': 'No codec'}),
        ),
        (_) {},
      );
      await pumpEventQueue();
      expect(session.onAvPlayer.value, isFalse);
      expect(adapter.played, ['http://example.invalid/a.mp4']);
      expect(adapter.starts, [const Duration(seconds: 30)]);
      await play('b.mkv');
      await play('a.mp4');
      expect(adapter.played, hasLength(3));

      // What only mpv does, and a server that can't be read in pieces.
      lib.settings['volume_boost'] = '6';
      await play('c.mp4');
      lib.settings.remove('volume_boost');
      adapter.film = null;
      await play('d.mp4');
      expect(adapter.played, hasLength(5));
      expect(opened, hasLength(1));
    },
  );

  testWidgets('a picture behind Flutter follows its hole on the screen', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(800, 600);
    addTearDown(tester.view.reset);
    final bounds = <Rect?>[];
    final holes = VideoHoles(bounds.add);
    Widget at(double x, {bool two = false}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        children: [
          // Moved by a transform, as a page transition does: nothing is painted anew.
          Transform.translate(
            offset: Offset(x, 0),
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 160,
                height: 90,
                child: VideoHole(holes: holes),
              ),
            ),
          ),
          if (two) Positioned.fill(child: VideoHole(holes: holes)),
        ],
      ),
    );
    await tester.pumpWidget(at(0));
    await tester.pumpWidget(at(10.2));
    await tester.pumpWidget(at(10.2, two: true)); // the newest has the picture
    await tester.pumpWidget(at(10.2));
    // No layer above it may be kept as an image, which would close the hole: one with a texture never is.
    expect(tester.layers.whereType<TextureLayer>(), hasLength(1));
    await tester.pumpWidget(const SizedBox());
    expect(bounds, const [
      Rect.fromLTRB(0, 0, 320, 180),
      Rect.fromLTRB(20, 0, 341, 180),
      Rect.fromLTRB(0, 0, 800, 600),
      Rect.fromLTRB(20, 0, 341, 180),
      null,
    ]);
  });
}
