// A session that plays without mpv, for widget tests of the player's page and the mini player: [PlayerSession.play]
// only says what plays, the picture is an empty video view, and pauses and stops are counted.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/platform/video_window.dart';
import 'package:gerdtv/player/watchdog_adapter.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/playback.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

class FakeEngine extends PlatformPlayer {
  FakeEngine() : super(configuration: const PlayerConfiguration());
  @override
  Future<void> playOrPause() async {}
}

class _FakeVideoController extends PlatformVideoController {
  _FakeVideoController(Player player)
    : super(player, const VideoControllerConfiguration());

  @override
  Future<void> setSize({int? width, int? height}) async {}
}

class _FakeAdapter extends Fake implements WatchdogAdapter {
  @override
  final ValueNotifier<int> target = ValueNotifier(8);
  @override
  final ValueNotifier<int> reconnecting = ValueNotifier(0);
  @override
  final ValueNotifier<String?> failure = ValueNotifier(null);
  @override
  Future<void> stop() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> resume() async {}
}

class _FakeVideoWindow extends Fake implements VideoWindow {
  @override
  bool get isFullScreen => false;
  @override
  VoidCallback onFullScreen(void Function(bool on) changed) => () {};
  @override
  Future<void> follow(double ratio) async {}
  @override
  Future<void> leave() async {}
  @override
  void unlock(String reason) {}
  @override
  Future<void> lock(String reason) async {}
}

class PlayerLibrary extends Fake implements Library {
  @override
  String? setting({required String key}) => null;
  @override
  List<String> favouriteKeys() => const [];
  @override
  Future<List<ItemInfo>> favourites({
    required List<ItemKind> kinds,
    required String sort,
  }) async => const [];
  @override
  BufferChoice bufferFor({required String key}) =>
      const BufferChoice(preset: BufferPreset.balanced, seconds: 5);
  @override
  bool hasChannelBuffer({required String key}) => false;
  @override
  Future<List<NowNext>> nowNext({required List<String> keys}) async => [
    for (final _ in keys) const NowNext(),
  ];
  @override
  Future<List<ItemInfo>> sameChannel({
    required String key,
    required int limit,
  }) async => const [];
  @override
  Future<List<ItemInfo>> recentChannels({required int limit}) async => const [];
  @override
  Future<List<CategoryInfo>> categories({
    required ItemKind kind,
    required String sort,
  }) async => const [];
}

class PlayerSession extends Session {
  PlayerSession() : super(appDir: '/nonexistent') {
    library = PlayerLibrary();
  }
  final engine = FakeEngine();
  @override
  late final Player player = Player(platformPlayer: engine);
  @override
  late final VideoController video = VideoController(
    player,
    create: (p) async => _FakeVideoController(p),
  );
  @override
  late final WatchdogAdapter adapter = _FakeAdapter();
  @override
  // ignore: overridden_fields
  late final VideoWindow videoWindow = _FakeVideoWindow();
  int pauseCalls = 0;
  int stopCalls = 0;

  @override
  Future<void> play(
    ItemInfo item, {
    bool finished = false,
    bool auto = false,
  }) async {
    nowPlaying.value = item;
  }

  @override
  Future<void> userPause(bool pause) async {
    pauseCalls++;
    userPaused.value = pause;
  }

  @override
  Future<({String audio, String subtitle})> playingTracks() async =>
      (audio: 'auto', subtitle: 'no');

  @override
  Future<void> stopPlayback() async {
    stopCalls++;
    nowPlaying.value = null;
  }
}
