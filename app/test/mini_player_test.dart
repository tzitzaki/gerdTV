// New, because nothing owned the mini player (owner decision, touch devices): leaving the player shrinks it into the
// pane above the tabs and a pull or a tap brings it back, always with the same picture widget (the same Video state:
// a new one would be a new texture and a black moment), and the picture is never on screen twice. Android's floating
// window shows nothing but the picture, and is told where it starts from.
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/player/floating.dart';
import 'package:gerdtv/screens/mini_player.dart';
import 'package:gerdtv/screens/now_playing_bar.dart';
import 'package:gerdtv/screens/player_screen.dart';
import 'package:gerdtv/screens/section_bar.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'support/fake_core.dart';
import 'support/fake_player.dart';

ItemInfo channel(int n) => ItemInfo(
  key: 'live:$n',
  kind: ItemKind.live,
  name: 'Channel $n',
  category: 'g',
  logo: '',
  archiveDays: 0,
  group: '',
);

void main() {
  const screen = Size(390, 844);
  final mini = find.byKey(const Key('nowPlaying.bar'));
  final player = find.byType(PlayerScreen);
  // Offstage too: twice in the tree is what must not happen.
  final video = find.byType(Video, skipOffstage: false);
  var pageTaps = 0;

  /// The app's frame on a phone with a page that opens the player.
  Future<PlayerSession> pump(
    WidgetTester tester, {
    TargetPlatform platform = TargetPlatform.android,
  }) async {
    useFakeCore();
    debugDefaultTargetPlatformOverride = platform;
    tester.view.physicalSize = screen;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final session = PlayerSession()..zapList = [channel(1), channel(2)];
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: session.navigatorKey,
        navigatorObservers: [session.pages],
        theme: gerdTheme(
          Brightness.dark,
        ), // its page transitions leave the room
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => AppFrame(
          tv: false,
          navigator: session.navigatorKey,
          mini: (
            player: MiniPlayer(session: session),
            playing: session.nowPlaying,
          ),
          child: child!,
        ),
        home: Scaffold(
          body: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => pageTaps++,
            child: const SizedBox.expand(child: Text('home')),
          ),
        ),
      ),
    );
    return session;
  }

  void open(PlayerSession session, int n) => session.navigatorKey.currentState!
      .push(PlayerScreen.route(session, channel(n)));

  State<Video> picture(WidgetTester tester) =>
      tester.state<State<Video>>(video);

  /// Ends the test: the platform must be back before the framework checks it.
  Future<void> done(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 4)); // media_kit's hide timer
    debugDefaultTargetPlatformOverride = null;
  }

  testWidgets('a pull down shrinks the player, a pull up or a tap reopens it, '
      'with the same picture throughout', (tester) async {
    final session = await pump(tester);
    open(session, 1);
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    expect(mini, findsNothing);
    final first = picture(tester);

    // Held on the way: the page below shows, the picture is smaller and where the finger took it.
    final finger = await tester.startGesture(const Offset(195, 120));
    for (var i = 0; i < 10; i++) {
      await finger.moveBy(const Offset(0, 40));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(picture(tester), same(first));
    final held = tester.getRect(video);
    expect(held.width, lessThan(screen.width));
    expect(held.top, greaterThan(100));
    await tester.pump(const Duration(seconds: 1)); // no fling
    await finger.up();
    await tester.pumpAndSettle();
    expect(player, findsNothing);
    expect(mini, findsOneWidget);
    expect(picture(tester), same(first));
    expect(session.nowPlaying.value, channel(1), reason: 'plays on');
    expect(session.playerOpen.value, isFalse);

    // Above the tabs on the first page.
    expect(
      tester.getRect(mini).bottom,
      closeTo(screen.height - GlassTabBar.height - 2 * Tokens.space, 1),
    );

    await tester.fling(mini, const Offset(0, -200), 1500);
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    expect(mini, findsNothing);
    expect(picture(tester), same(first));

    session.navigatorKey.currentState!.pop(); // the back button's way
    await tester.pumpAndSettle();
    await tester.tap(find.text('Channel 1'));
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    expect(picture(tester), same(first));
    await done(tester);
  });

  testWidgets('a short slow pull springs back either way', (tester) async {
    final session = await pump(tester);
    open(session, 1);
    await tester.pumpAndSettle();
    await tester.timedDragFrom(
      const Offset(195, 120),
      const Offset(0, 90),
      const Duration(seconds: 1),
    );
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    session.navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    await tester.timedDrag(
      mini,
      const Offset(0, -70),
      const Duration(seconds: 1),
    );
    await tester.pumpAndSettle();
    expect(player, findsNothing);
    expect(mini, findsOneWidget);
    await done(tester);
  });

  testWidgets('another channel while the player shrinks: its page has the one '
      'picture, and Stop ends the mini player', (tester) async {
    final session = await pump(tester);
    open(session, 1);
    await tester.pumpAndSettle();
    session.navigatorKey.currentState!.pop();
    await tester.pump(const Duration(milliseconds: 50));
    open(session, 2);
    await tester.pump();
    expect(video, findsOneWidget);
    await tester.pumpAndSettle();
    expect(video, findsOneWidget);
    expect(session.playerOpen.value, isTrue);
    expect(session.nowPlaying.value, channel(2));

    session.navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    final place = tester.getCenter(mini);
    await tester.tap(find.byKey(const Key('nowPlaying.stop')));
    await tester.pumpAndSettle();
    expect(session.stopCalls, 1);
    expect(mini, findsNothing);
    expect(video, findsNothing);
    // Where it was the page has its touches again.
    pageTaps = 0;
    await tester.tapAt(place);
    expect(pageTaps, 1);
    await done(tester);
  });

  testWidgets('the stream ends or a dialog opens under the finger', (
    tester,
  ) async {
    final session = await pump(tester);
    open(session, 1);
    await tester.pumpAndSettle();
    Future<TestGesture> pull() async {
      final finger = await tester.startGesture(const Offset(195, 120));
      for (var i = 0; i < 10; i++) {
        await finger.moveBy(const Offset(0, 40));
        await tester.pump(const Duration(milliseconds: 16));
      }
      return finger;
    }

    // The dialog stays, the player goes back up behind it.
    var finger = await pull();
    final dialog = DialogRoute<void>(
      context: tester.element(player),
      builder: (_) => const Text('dialog'),
    );
    session.navigatorKey.currentState!.push(dialog);
    await tester.pump(const Duration(milliseconds: 300));
    await finger.up();
    await tester.pumpAndSettle();
    expect(find.text('dialog'), findsOneWidget);
    expect(tester.getSize(video).width, screen.width);
    expect(tester.getTopLeft(video).dx, 0);
    session.navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();

    finger = await pull();
    session.nowPlaying.value = null; // Stop from elsewhere closes the page
    await tester.pumpAndSettle();
    await finger.moveBy(const Offset(0, 40));
    await finger.up();
    await tester.pumpAndSettle();
    expect(player, findsNothing);
    expect(video, findsNothing);
    expect(find.text('home'), findsOneWidget);
    await done(tester);
  });

  testWidgets('a page above the tabs: the mini player goes to the lower edge, '
      'the page ends above it; '
      'desktop opens the player as a plain page', (tester) async {
    final session = await pump(tester);
    session.nowPlaying.value = channel(1);
    session.navigatorKey.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: SizedBox.expand(key: Key('list'))),
      ),
    );
    await tester.pumpAndSettle();
    double end() => tester.getRect(find.byKey(const Key('list'))).bottom;
    expect(end(), tester.getRect(mini).top);
    // The keyboard covers the mini player: the page ends at it, without the room on top.
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(end(), screen.height - 300);
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(
      tester.getRect(mini).bottom,
      closeTo(screen.height - Tokens.space, 1),
    );
    expect(hasMiniPlayer(tv: true), isFalse);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(hasMiniPlayer(tv: false), isFalse);
    await done(tester);
  });

  testWidgets("Android's floating window shows only the picture, from where "
      'it was', (tester) async {
    final session = await pump(tester);
    session.nowPlaying.value = channel(1);
    await tester.pumpAndSettle();
    final box = tester.getRect(video);
    final spot = floatingSpot(session.video, 1920, 1080)!;
    expect(spot.ratio, closeTo(16 / 9, 0.01));
    expect(spot.from.center.dx, closeTo(box.center.dx, 1));
    expect(spot.from.width, closeTo(box.width, 1));
    expect(floatingSpot(session.video, 4000, 1000)!.ratio, 2.39);
    // Android throws outside 1:2.39 to 2.39:1.
    expect(floatingSpot(session.video, 100, 1000)!.ratio, 0.42);
    expect(floatingSpot(session.video, 0, 0), isNull);

    session.pictureMode.value = true;
    await tester.pump();
    expect(tester.getSize(video), screen);
    expect(mini, findsNothing);
    session.pictureMode.value = false;
    await tester.pumpAndSettle();
    expect(mini, findsOneWidget);

    // Reopening is a no-op while nothing plays.
    session.nowPlaying.value = null;
    expect(reopenPlayer(session), isNull);
    await done(tester);
  });
}
