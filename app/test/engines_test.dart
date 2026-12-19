// New, because nothing owned "two engines behind one player": on Apple platforms live channels play in AVPlayer
// and the rest in mpv, while every screen listens to one Player (lib/player/switch_player.dart). Owns: the switching
// player follows only the active engine and sends commands to it; AVPlayer's native state becomes media_kit's state
// (position, the live edge as the buffer end, tracks, errors) and its commands reach the channel in AVPlayer's units;
// AVPlayer's picture is one native view (the layer Picture-in-Picture lifts), and a restore is confirmed once it shows.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/player/av_player.dart';
import 'package:gerdtv/player/switch_player.dart';
import 'package:gerdtv/screens/player_screen.dart' show playerVideo;
import 'package:gerdtv_avplayer/gerdtv_avplayer.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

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
    });
    final s = av.state;
    expect(s.position, const Duration(milliseconds: 1200500));
    expect(s.buffer, const Duration(seconds: 1210), reason: 'the live edge');
    expect((s.playing, s.width, s.height), (true, 1920, 1080));
    expect(av.pip.value, isTrue);
    expect(s.tracks.audio.map((t) => t.id), ['auto', 'no', 'av:0', 'av:1']);
    expect(s.track.audio.title, 'English');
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
}
