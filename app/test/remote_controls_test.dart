// New, because nothing owned it: with a remote, the player's controls (play/pause, the channel list, audio and
// subtitles, more, Stop) come up on OK with the first one focused, Left/Right walk them, Up and Down leave them (Down
// to the channel list), and they hide by themselves after a while without a key unless paused. Before, the top
// bar's buttons were out of the D-pad's reach on Android TV. And a typed number picks the channel with that number,
// else the one at that place in the list. Extended: on TV Back twice quickly switches to the channel before, a single
// Back leaves once the beat passed (owner decision); the typed digits show the channel they'd pick. Extended: a movie's
// seek bar takes the focus first and scrubs with growing steps, jumping once the keys rest (owner request).
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/platform/video_window.dart';
import 'package:gerdtv/player/scrub.dart';
import 'package:gerdtv/player/watchdog_adapter.dart';
import 'package:gerdtv/screens/player_screen.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/playback.dart';
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'support/fake_core.dart';

class _FakeEngine extends PlatformPlayer {
  _FakeEngine() : super(configuration: const PlayerConfiguration());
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

class _PlayerLibrary extends Fake implements Library {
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

class _PlayerSession extends Session {
  _PlayerSession() : super(appDir: '/nonexistent') {
    library = _PlayerLibrary();
  }
  final engine = _FakeEngine();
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

void main() {
  Future<List<String>> pump(
    WidgetTester tester, {
    bool paused = false,
    bool seek = false,
  }) async {
    final log = <String>[];
    RemoteAction action(String name, IconData icon) => (
      key: Key(name),
      icon: icon,
      label: name,
      onPressed: () => log.add(name),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: RemoteControls(
              title: const Text('Channel 1'),
              paused: paused,
              hideAfter: const Duration(seconds: 8),
              onHide: () => log.add('hide'),
              onDown: () => log.add('down'),
              info: seek ? const Text('bar') : null,
              onScrub: seek ? (d) => log.add('scrub $d') : null,
              actions: [
                action('pause', Icons.pause),
                action('channels', Icons.list),
                action('stop', Icons.stop),
              ],
            ),
          ),
        ),
      ),
    );
    await tester
        .pump(); // the first button takes the focus after the first frame
    return log;
  }

  testWidgets('OK, Left/Right, Up and Down on the remote controls', (
    tester,
  ) async {
    final log = await pump(tester);
    for (final key in [
      LogicalKeyboardKey.select, // the first button is focused
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.select,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowUp,
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pump();
    }
    expect(log, ['pause', 'stop', 'channels', 'down', 'hide']);
  });

  testWidgets('a movie: the seek bar first, Down to the buttons, Up back', (
    tester,
  ) async {
    final log = await pump(tester, seek: true);
    for (final key in [
      LogicalKeyboardKey.arrowRight, // the seek bar is focused
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowDown, // to the buttons, not the channel list
      LogicalKeyboardKey.select,
      LogicalKeyboardKey.arrowUp, // back to the bar
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowUp, // on the bar: away
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pump();
    }
    expect(log, ['scrub 1', 'scrub -1', 'pause', 'scrub 1', 'hide']);
  });

  testWidgets('scrubbing: steps grow in a run, one jump once the keys rest', (
    tester,
  ) async {
    final jumps = <int>[];
    final scrub = Scrub(commit: jumps.add);
    // 20 presses forward from 1:00 in a two-hour film: 5 × 10 s, 10 × 30 s, 5 × 60 s.
    for (var i = 0; i < 20; i++) {
      scrub.step(1, position: 60, duration: 7200);
    }
    expect(scrub.target, 60 + 50 + 300 + 300);
    expect(jumps, isEmpty);
    // The other way starts a new run with small steps.
    scrub.step(-1, position: 60, duration: 7200);
    expect(scrub.target, 700);
    await tester.pump(scrub.wait);
    expect(jumps, [700]);
    expect(scrub.target, isNull);
    // Right after the jump the player may still report the old place: the next press starts from the jump's.
    scrub.step(1, position: 60, duration: 7200);
    expect(scrub.target, 710);
    scrub.cancel();
    await tester.pump(Scrub.landingTime);
    // Never before the start, nor onto the end (that would finish and mark it watched).
    scrub.step(-1, position: 4, duration: 7200);
    expect(scrub.target, 0);
    scrub.cancel();
    for (var i = 0; i < 30; i++) {
      scrub.step(1, position: 7000, duration: 7200);
    }
    expect(scrub.target, 7195);
    scrub.cancel();
    await tester.pump(scrub.wait);
    expect(jumps, [700]); // cancelled: no jump
    scrub.dispose();
  });

  testWidgets('they hide after a while without a key, not while paused', (
    tester,
  ) async {
    var log = await pump(tester);
    await tester.pump(const Duration(seconds: 5));
    await tester.sendKeyEvent(
      LogicalKeyboardKey.arrowRight,
    ); // a key starts the wait again
    await tester.pump(const Duration(seconds: 5));
    expect(log, isEmpty);
    await tester.pump(const Duration(seconds: 4));
    expect(log, ['hide']);
    log = await pump(tester, paused: true);
    await tester.pump(const Duration(seconds: 20));
    expect(log, isEmpty);
  });

  testWidgets('a typed number: the channel number first, else the place', (
    tester,
  ) async {
    ItemInfo ch(String key, int? number) => ItemInfo(
      key: key,
      kind: ItemKind.live,
      name: key,
      category: '',
      logo: '',
      number: number,
      archiveDays: 0,
      group: '',
    );
    final numbered = [ch('a', 101), ch('b', 7), ch('c', null)];
    expect(channelByNumber(numbered, 7)?.key, 'b');
    expect(channelByNumber(numbered, 101)?.key, 'a');
    expect(channelByNumber(numbered, 3)?.key, 'c'); // no channel 3: the third
    expect(channelByNumber(numbered, 4), isNull);
    expect(channelByNumber(numbered, 0), isNull);
    // While typing, the card shows the channel the digits would pick (none: digits only).
    for (final (digits, name) in [('7', 'b'), ('4', null)]) {
      await tester.pumpWidget(
        MaterialApp(
          home: DigitsPreview(
            digits: digits,
            channel: channelByNumber(numbered, int.parse(digits)),
            tags: true,
          ),
        ),
      );
      expect(find.text(digits), findsOneWidget);
      expect(
        find.byKey(const Key('player.number.channel')),
        name == null ? findsNothing : findsOneWidget,
      );
      if (name != null) expect(find.text(name), findsOneWidget);
    }
  });

  testWidgets(
    'Back twice quickly: the channel before; once: leave after the beat',
    (tester) async {
      final log = <String>[];
      final back = BackTwice(
        onTwice: () => log.add('before'),
        onOnce: () => log.add('leave'),
      );
      expect(back.press(), isTrue); // the first: the hint shows
      await tester.pump(BackTwice.window ~/ 2);
      expect(back.press(), isFalse);
      expect(log, ['before']);
      await tester.pump(BackTwice.window * 2);
      expect(log, ['before']); // the second Back cancelled the leave
      expect(back.press(), isTrue);
      await tester.pump(BackTwice.window);
      expect(log, ['before', 'leave']);
    },
  );

  testWidgets(
    'tapping outside an open menu or channel list only closes it, leaving the top bar clickable',
    (tester) async {
      useFakeCore();
      ItemInfo live(String key) => ItemInfo(
        key: key,
        kind: ItemKind.live,
        name: 'Channel $key',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      final channels = [live('live:1'), live('live:2')];
      final session = _PlayerSession()..zapList = channels;
      addTearDown(session.dispose);
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: Text('home')),
        ),
      );
      navKey.currentState!.push(PlayerScreen.route(session, channels.first));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Hover over the picture to reveal media_kit's desktop bottom controls (it picks them by the platform).
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: const Offset(400, 300));
      await mouse.moveTo(const Offset(420, 300));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('player.outside')), findsNothing);
      await tester.tap(find.byKey(const Key('player.buffer')));
      await tester.pump();
      expect(find.byKey(const Key('player.menu')), findsOneWidget);
      expect(find.byKey(const Key('player.outside')), findsOneWidget);

      // Clicking outside the menu closes it without toggling pause.
      await tester.tapAt(const Offset(100, 360));
      await tester.pump();
      expect(find.byKey(const Key('player.menu')), findsNothing);
      expect(find.byKey(const Key('player.outside')), findsNothing);
      expect(session.pauseCalls, 0);

      // Clicking over the bottom controls while the menu is open only closes the menu (no pause/stop).
      await tester.tap(find.byKey(const Key('player.buffer')));
      await tester.pump();
      await tester.tapAt(
        tester.getCenter(find.byKey(const Key('player.stop'))),
      );
      await tester.pump();
      expect(find.byKey(const Key('player.menu')), findsNothing);
      expect(session.stopCalls, 0);
      expect(session.pauseCalls, 0);

      // The top bar sits above player.outside and stays clickable (Back closes the menu, not the screen).
      await tester.tap(find.byKey(const Key('player.buffer')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('player.back')));
      await tester.pump();
      expect(find.byKey(const Key('player.menu')), findsNothing);
      expect(find.byType(PlayerScreen), findsOneWidget);

      // Channel list (_panel): Enter opens it on desktop; clicking outside closes it without pausing.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.byKey(const Key('player.panel')), findsOneWidget);
      expect(find.byKey(const Key('player.outside')), findsOneWidget);
      await tester.tapAt(const Offset(100, 360));
      await tester.pump();
      expect(find.byKey(const Key('player.panel')), findsNothing);
      expect(find.byKey(const Key('player.outside')), findsNothing);
      expect(session.pauseCalls, 0);

      // Clean up the player route so its timers are cancelled before tearDown.
      navKey.currentState!.pop();
      await tester.pumpAndSettle();
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'upright phone: tapping the picture closes the menu below it; TV has no outside overlay',
    (tester) async {
      useFakeCore();
      const ch1 = ItemInfo(
        key: 'live:1',
        kind: ItemKind.live,
        name: 'Channel 1',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      const ch2 = ItemInfo(
        key: 'live:2',
        kind: ItemKind.live,
        name: 'Channel 2',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      final session = _PlayerSession()..zapList = const [ch1, ch2];
      addTearDown(session.dispose);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: PlayerScreen(session: session, item: ch1),
        ),
      );
      await tester.pump();
      // Beside the other chips, further than the test font leaves room for.
      await tester.ensureVisible(
        find.byKey(const Key('player.buffer'), skipOffstage: false),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('player.buffer')));
      await tester.pump();
      expect(find.byKey(const Key('player.sheet')), findsOneWidget);
      expect(find.byKey(const Key('player.outside')), findsOneWidget);
      // Tapping the picture box (below the top bar) closes the menu below without pausing.
      await tester.tapAt(const Offset(195, 160));
      await tester.pump();
      expect(find.byKey(const Key('player.sheet')), findsNothing);
      expect(find.byKey(const Key('player.outside')), findsNothing);
      expect(session.pauseCalls, 0);

      // TV: opening the channel list does not mount player.outside.
      tester.view.physicalSize = const Size(960, 540);
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('tv'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => TvScope(tv: true, child: child!),
          home: PlayerScreen(session: session, item: ch1),
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(find.byKey(const Key('player.panel')), findsOneWidget);
      expect(find.byKey(const Key('player.outside')), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3)); // media_kit's hide timer
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'PopScope holds Back while the next-up offer has the keys and cancels it instead of popping',
    (tester) async {
      useFakeCore();
      const ep1 = ItemInfo(
        key: 'episode:1',
        kind: ItemKind.episode,
        name: 'Show S01E01',
        category: 'series:1',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      const ep2 = ItemInfo(
        key: 'episode:2',
        kind: ItemKind.episode,
        name: 'Show S01E02',
        category: 'series:1',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      final session = _PlayerSession();
      addTearDown(session.dispose);
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => TvScope(tv: true, child: child!),
          home: const Scaffold(body: Text('home')),
        ),
      );
      navKey.currentState!.push(PlayerScreen.route(session, ep1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      PopScope popScope() => tester.widget<PopScope>(
        find.descendant(
          of: find.byType(PlayerScreen),
          matching: find.byWidgetPredicate((w) => w is PopScope),
        ),
      );

      expect(popScope().canPop, isTrue);
      session.nextUp.offer(ep2);
      await tester.pump();
      expect(popScope().canPop, isFalse);

      // System back (maybePop) cancels the offer instead of closing the player.
      await navKey.currentState!.maybePop();
      await tester.pump();
      expect(session.nextUp.value, isNull);
      expect(find.byType(PlayerScreen), findsOneWidget);
      expect(popScope().canPop, isTrue);

      // A second Back now pops the player.
      await navKey.currentState!.maybePop();
      await tester.pumpAndSettle();
      expect(find.byType(PlayerScreen), findsNothing);
    },
  );
}
