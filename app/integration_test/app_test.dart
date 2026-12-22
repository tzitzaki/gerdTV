// The MVP journey on the Linux desktop build, against the testkit's mock Xtream Codes panel: first-run setup →
// sync → browse a group → play a channel → search in the sections (typing starts it, across groups, Enter plays the
// top result, programmes, Also in, typos, recent searches, a group with All groups, the guide) → remove the account. Needs the mock panel: `just test-integration` starts it (GERDTV_MOCK_XC).
import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/platform/mac_keychain.dart';
import 'package:gerdtv/platform/mini_window.dart';
import 'package:gerdtv/screens/app_logo.dart';
import 'package:gerdtv/screens/guide_settings.dart';
import 'package:gerdtv/screens/programme_sheet.dart';
import 'package:gerdtv/screens/list_modes.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart' show Video;
import 'package:media_kit_video/media_kit_video_controls/media_kit_video_controls.dart'
    show AppFullscreen;

import 'support.dart';

void main() {
  // A hang fails the test after 5 minutes, with its name and output, instead of running into CI's job limit
  // (the integration binding's default is no timeout at all; the CLI's --timeout doesn't reach it).
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().defaultTestTimeout =
      const Timeout(Duration(minutes: 5));
  setUpAll(() async {
    await initCore();
    MediaKit.ensureInitialized();
  });

  // The real security tool against a keychain of its own, never the user's (test/secrets_test.dart has the rules,
  // against a fake one): the command line, the exit code for "not found" and the base64 round trip.
  test('macOS: a secret round-trips through the security tool', () async {
    final dir = await Directory.systemTemp.createTemp('gerdtv-keychain');
    final file = '${dir.path}/test.keychain-db';
    Future<void> security(List<String> args) async {
      final r = await Process.run('/usr/bin/security', args);
      expect(r.exitCode, 0, reason: '${args.first}: ${r.stderr}');
    }

    await security(['create-keychain', '-p', 'test', file]);
    addTearDown(() async {
      await security(['delete-keychain', file]);
      await dir.delete(recursive: true);
    });
    final keychain = MacKeychain(keychain: file);
    expect(await keychain.read('k'), isNull);
    await keychain.delete('k'); // a missing item is fine
    await keychain.write('k', 'p"ä\\ss');
    expect(await keychain.read('k'), 'p"ä\\ss');
    // Replaces, close to the tool's line limit.
    await keychain.write('k', 'x' * 2900);
    expect(await keychain.read('k'), 'x' * 2900);
    await keychain.delete('k');
    expect(await keychain.read('k'), isNull);
  }, skip: !Platform.isMacOS);

  testWidgets('skip setup, add the account, browse, play, search, remove', (
    tester,
  ) async {
    expect(mockXc, isNotEmpty, reason: 'run through `just test-integration`');
    tester.platformDispatcher.localesTestValue = [const Locale('en')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    final dir = await Directory.systemTemp.createTemp('gerdtv-journey');
    // Also after a failure: a failed or killed run left its 50 MB folder in /tmp (96 of them filled a disk).
    addTearDown(() => dir.delete(recursive: true));
    final session = Session(secrets: MemorySecrets(), appDir: dir.path);
    await tester.runAsync(() async {
      await session.start();
      // Headless: no audio device; a null audio output keeps mpv from ending the file.
      await (session.mpvPlayer.platform as NativePlayer).setProperty(
        'ao',
        'null',
      );
    });
    await tester.pumpWidget(GerdTvApp(session: session));
    await tester.pumpAndSettle();

    debugPrint('JOURNEY: welcome screen');
    // First run: skipped, so only Settings shows (no navigation), and the provider is added there.
    expect(find.text('Welcome to gerdTV'), findsOneWidget);
    // Outside a small window until scrolled to (macOS CI's is 800×600).
    await tester.ensureVisible(find.byKey(const Key('welcome.skip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('welcome.skip')));
    await waitFor(tester, find.byKey(const Key('settings.search')));
    expect(find.byType(NavigationRail), findsNothing);
    await tester.enterText(
      find.byKey(const Key('settings.search')),
      'provider',
    );
    await tester.pumpAndSettle();
    await tapReady(tester, find.byKey(const Key('settings.profileEdit')));
    await waitFor(tester, find.byKey(const Key('setup.server')));
    await tester.enterText(find.byKey(const Key('setup.server')), mockXc);
    await tester.enterText(find.byKey(const Key('setup.username')), 'testuser');
    await tester.enterText(find.byKey(const Key('setup.password')), 'testpass');
    // Below the form (with its Name field): outside a small window until scrolled to.
    await tester.ensureVisible(find.byKey(const Key('setup.connect')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('setup.connect')));
    await waitFor(tester, find.byType(NavigationRail));
    // The catalogue syncs in the background once the new login is saved.
    await waitFor(
      tester,
      find.byWidgetPredicate((_) => session.lastSync != null),
    );
    expect(session.lastSync!.entries, greaterThan(1000));
    await tester.enterText(find.byKey(const Key('settings.search')), '');
    await tester.pumpAndSettle();

    debugPrint('JOURNEY: synced, shell shown');
    // Settings → Playback: Fast zap for the whole profile.
    await tester.tap(find.text('Settings'));
    await waitFor(tester, find.byKey(const Key('settings.cat.playback')));
    await tester.tap(find.byKey(const Key('settings.cat.playback')));
    await waitFor(tester, find.byKey(const Key('buffer.fastZap')));
    await tester.tap(find.byKey(const Key('buffer.fastZap')));
    await tester.pump();
    // Settings → Appearance: another logo, stored app-wide and sent to the Linux window as its icon.
    await tapReady(tester, find.byKey(const Key('settings.cat.appearance')));
    // The theme's card is open first in Appearance; the logos are in their own card, below it.
    await waitFor(tester, find.byKey(const Key('settings.themeMode')));
    await tapReady(tester, find.byKey(const Key('settings.section.Logo')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings.logo.signal')),
      200,
      scrollable: find
          .descendant(
            of: find.byKey(const Key('settings.content')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tapReady(tester, find.byKey(const Key('settings.logo.signal')));
    await tester.pump();
    expect(session.logo, AppLogo.signal);
    expect(appSetting(dir: dir.path, key: Session.settingAppLogo), 'signal');
    // The rail's TV (Appearance lists the sections by name too).
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationRail),
        matching: find.text('TV'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    // Browse: the first live group, then its first channel plays.
    await waitFor(tester, find.byType(ListTile));
    await tester.tap(find.byType(ListTile).first);
    // Live TV opens as a list with what's on now (the mock guide covers most channels) and its progress.
    await waitFor(
      tester,
      find.descendant(
        of: find.byType(ItemRow),
        matching: find.byType(LinearProgressIndicator),
      ),
    );
    // The list bar's toggle cycles list → tiles → large tiles → compact → list, remembered per section.
    for (final want in [ItemCard, ItemCard, ItemRow, ItemRow]) {
      await tapReady(tester, find.byKey(const Key('list.mode')));
      await tester.pump();
      expect(find.byType(want), findsWidgets);
    }
    expect(session.library!.setting(key: 'list_mode_live'), 'list');
    await tapReady(tester, find.byType(ItemRow));
    await waitFor(tester, find.byKey(const Key('player.back')));
    debugPrint('JOURNEY: player opened');
    final end = DateTime.now().add(const Duration(seconds: 30));
    while (session.player.state.position < const Duration(seconds: 1)) {
      if (DateTime.now().isAfter(end)) fail('no playback');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
    }
    // The profile's Fast zap reached the engine (how far mpv reads ahead: 5 s past the preset; for a live channel in
    // AVPlayer on the Mac, its forward buffer, which the readout's target follows); the channel's own buffer applies
    // at once.
    Future<double> bufferSecs() async => session.onAvPlayer.value
        ? session.adapter.target.value.toDouble()
        : double.parse(
                await tester.runAsync(
                      () => (session.mpvPlayer.platform as NativePlayer)
                          .getProperty('cache-secs'),
                    ) ??
                    '0',
              ) -
              5;
    expect(await bufferSecs(), 2);
    await tapControl(tester, find.byKey(const Key('player.buffer')));
    await tapReady(tester, find.byKey(const Key('buffer.smooth')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    await tester.pump();
    expect(await bufferSecs(), 30);
    await waitFor(
      tester,
      find.byKey(const Key('buffer.default'), skipOffstage: false),
    );
    await tester.ensureVisible(find.byKey(const Key('buffer.default')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('buffer.default')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    await tester.pump();
    expect(await bufferSecs(), 2);
    await tester.tap(find.byKey(const Key('player.sheet.close')));
    await tester.pump();
    // The start's 1 s, or Fast zap's own 2 s after a stutter (and in AVPlayer): no longer Smooth's.
    expect(session.adapter.target.value, inInclusiveRange(1, 2));

    // Fullscreen stays on while a menu is open and used (its page once lay over the player's, so every menu left it):
    // Escape closes the menu first, then fullscreen, and the player stays.
    bool full() => tester.widget<AppFullscreen>(find.byType(AppFullscreen)).on;
    final windowed = MiniWindow().size.width;
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pump();
    expect(full(), isTrue);
    await tapControl(tester, find.byKey(const Key('player.buffer')));
    await tapReady(tester, find.byKey(const Key('player.tab.audio')));
    await tapReady(tester, find.byKey(const Key('sound.speech')));
    await tester.pump();
    expect(full(), isTrue);
    toFront(tester);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const Key('player.sheet')), findsNothing);
    expect(full(), isTrue);
    toFront(tester);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(full(), isFalse);
    expect(find.byKey(const Key('player.back')), findsOneWidget);
    // macOS animates the window back, also when Escape came while it was still growing; what follows measures it.
    final window = session.videoWindow;
    for (
      var i = 0;
      i < 200 && (window.isFullScreen || MiniWindow().size.width != windowed);
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }
    expect(window.isFullScreen, isFalse);
    expect(MiniWindow().size.width, windowed);
    toFront(tester);

    // Desktop mini player: the window shrinks to the floating player, playback continues, Restore brings it back.
    final mini = MiniWindow();
    final fullWidth = mini.size.width;
    // In the top row, beside Cast.
    await tapControl(tester, find.byKey(const Key('player.mini')));
    await waitFor(tester, find.byKey(const Key('player.picture')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 800)),
    );
    expect(mini.size.width, closeTo(MiniWindow.miniWidth, 1));
    // Its buttons are hidden until a tap; Mute, and M, switch the sound.
    expect(find.byKey(const Key('player.mute')).hitTestable(), findsNothing);
    await tester.tap(find.byKey(const Key('player.picture')));
    await tapReady(tester, find.byKey(const Key('player.mute')));
    for (var i = 0; i < 50 && session.player.state.volume != 0; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
    }
    expect(session.player.state.volume, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
    for (var i = 0; i < 50 && session.player.state.volume != 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
    }
    expect(session.player.state.volume, 100);
    final inMini = session.player.state.position;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 2)),
    );
    await tester.pump();
    expect(
      session.player.state.position,
      greaterThan(inMini),
      reason: 'plays on in the mini player',
    );
    // (The 3 s may be over: shown again if so.)
    if (find
        .byKey(const Key('player.restore'))
        .hitTestable()
        .evaluate()
        .isEmpty) {
      await tester.tap(find.byKey(const Key('player.picture')));
      await tester.pump();
    }
    await tester.tap(find.byKey(const Key('player.restore')));
    await waitFor(tester, find.byKey(const Key('player.back')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 800)),
    );
    expect(mini.size.width, closeTo(fullWidth, 1));

    // Zapping: Down plays the next channel of the group and shows what's on; OK opens the channel list, Esc closes
    // it and stays in the player.
    final before = session.nowPlaying.value!.key;
    final i = session.zapList.indexWhere((c) => c.key == before);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await waitFor(tester, find.byKey(const Key('player.banner')));
    // The buffer readout is off unless switched on (on: the guide's Watch below).
    expect(find.byKey(const Key('player.bufferReadout')), findsNothing);
    expect(session.nowPlaying.value!.key, session.zapList[i + 1].key);
    // A remote's keys: last channel goes back and forth, CH- and CH+ step through the list.
    for (final (key, at) in [
      (LogicalKeyboardKey.backspace, i),
      (LogicalKeyboardKey.backspace, i + 1),
      (LogicalKeyboardKey.channelDown, i),
      (LogicalKeyboardKey.channelUp, i + 1),
    ]) {
      // As an Android remote sends them (Linux has no channel keys to simulate).
      await tester.sendKeyEvent(key, platform: 'android');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 500)),
      );
      await tester.pump();
      expect(session.nowPlaying.value!.key, session.zapList[at].key);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await waitFor(tester, find.byKey(const Key('player.panel')));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const Key('player.panel')), findsNothing);
    expect(find.byKey(const Key('player.back')), findsOneWidget);

    // Pause live TV (timeshift: 60 min on desktop by default): after a few seconds the player says how far behind live
    // it is and offers Live, which plays from the live edge again.
    expect(session.timeshiftWindow.value, greaterThan(0));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await waitFor(tester, find.byKey(const Key('player.behind')));
    await tapReady(tester, find.byKey(const Key('player.live')));
    final liveBy = DateTime.now().add(const Duration(seconds: 10));
    while (find.byKey(const Key('player.behind')).evaluate().isNotEmpty) {
      if (DateTime.now().isAfter(liveBy)) fail('still behind live after Live');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
    }
    expect(session.player.state.playing, isTrue);

    // Leaving the player keeps the stream playing in the now-playing bar; tapping the bar reopens it, no restart.
    await tapControl(tester, find.byKey(const Key('player.back')));
    await waitFor(tester, find.byKey(const Key('nowPlaying.bar')));
    // While Apple's window floats the stream, the bar shows the logo, not a second picture.
    session.floating.value = true;
    await waitFor(tester, find.byKey(const Key('nowPlaying.floating')));
    session.floating.value = false;
    await tester.pump();
    expect(find.byKey(const Key('nowPlaying.floating')), findsNothing);
    final atLeave = session.player.state.position;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 2)),
    );
    await tester.pump();
    final st = session.player.state;
    final mpv = session.mpvPlayer.platform as NativePlayer;
    final props = <String>[];
    for (final p in [
      'time-pos',
      'demuxer-cache-time',
      'paused-for-cache',
      'cache-buffering-state',
      'demuxer-cache-idle',
    ]) {
      props.add('$p ${await tester.runAsync(() => mpv.getProperty(p))}');
    }
    debugPrint('JOURNEY: after leaving: ${props.join(', ')}');
    expect(
      st.position,
      greaterThan(atLeave),
      // The state names the kind of stall when this fails (it was flaky: open work in docs/HANDOVER.md).
      reason:
          'keeps playing after leaving the player (playing ${st.playing}, '
          'buffering ${st.buffering}, cache to ${st.buffer}, completed ${st.completed})',
    );
    await tester.tap(find.byKey(const Key('nowPlaying.bar')));
    await waitFor(tester, find.byKey(const Key('player.back')));
    expect(
      session.player.state.position,
      greaterThanOrEqualTo(atLeave),
      reason: 'reopening does not restart',
    );
    await tapControl(tester, find.byKey(const Key('player.back')));
    await waitFor(tester, find.byKey(const Key('nowPlaying.bar')));
    await tester.pageBack();
    await tester.pump(const Duration(milliseconds: 500));

    debugPrint('JOURNEY: played, back in browse');
    // Search in Live TV: typing a letter anywhere starts it (no tap on the field), and the field takes the focus;
    // each further keystroke narrows (a test's key events don't reach a text field's input, so enterText types on).
    // The hits come from every group (not just one); Enter plays the top result.
    await tester.pumpAndSettle();
    final liveField = find.byKey(const Key('search.live'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS, character: 's');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
    await tester.pump();
    expect(tester.widget<TextField>(liveField).controller!.text, 's');
    expect(tester.widget<TextField>(liveField).focusNode!.hasFocus, isTrue);
    var previous = 1 << 30;
    for (final q in ['s', 'sp', 'spo', 'sport']) {
      if (q != 's') await tester.enterText(liveField, q);
      await waitFor(tester, find.byType(ItemRow));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
      final n = find.byType(ItemRow).evaluate().length;
      expect(n, lessThanOrEqualTo(previous), reason: '"$q" must not widen');
      previous = n;
    }
    final liveGroups = {
      for (final r in tester.widgetList<ItemRow>(find.byType(ItemRow)))
        r.item.category,
    };
    expect(liveGroups.length, greaterThan(1), reason: 'hits from every group');
    expect(
      find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('search.group.'),
      ),
      findsWidgets,
      reason: 'groups named "… Sport …" are results too',
    );
    await tester.sendKeyEvent(
      LogicalKeyboardKey.enter,
    ); // the field has the focus since typing started
    await tester.pump();
    await waitFor(tester, find.byKey(const Key('player.back')));
    await tapControl(tester, find.byKey(const Key('player.back')));
    await waitFor(tester, find.byKey(const Key('nowPlaying.bar')));
    // Stop is the way playback ends: the bar goes away.
    await tester.tap(find.byKey(const Key('nowPlaying.stop')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const Key('nowPlaying.bar')), findsNothing);
    expect(session.nowPlaying.value, isNull);

    debugPrint('JOURNEY: search played top result');
    // Programmes under the channels (the guide loaded in the background after setup); a hit plays its channel.
    final programmeHit = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('search.programme.'),
    );
    // (Scrolled to the programmes' header, the one unique widget there: a programme row isn't built until it is
    // near the screen, and a finder for "the first of none" throws.)
    // The list is pinned by its element: a finder relative to the first row loses it once that row scrolls away.
    await waitFor(tester, find.byType(ItemRow));
    final resultsElement = find
        .ancestor(
          of: find.byType(ItemRow).first,
          matching: find.byType(Scrollable),
        )
        .evaluate()
        .first;
    final results = find.byElementPredicate((e) => e == resultsElement);
    await tester.scrollUntilVisible(
      find.byKey(const Key('search.showEarlier')),
      400,
      scrollable: results,
      maxScrolls: 60,
    );
    await tester.drag(results, const Offset(0, -200));
    await tester.pump();
    await tapReady(tester, programmeHit);
    // The programme's sheet: the top hit is running, Watch plays its channel live.
    await tapReady(tester, find.byKey(const Key('guide.sheet.watch')));
    // Paused, then out of the player: a paused stream doesn't wait in the bar, it ends (owner rule).
    await waitFor(tester, find.byKey(const Key('player.back')));
    await tester.runAsync(() => session.userPause(true));
    expect(session.nowPlaying.value, isNotNull, reason: 'paused in the player');
    await tapControl(tester, find.byKey(const Key('player.back')));
    // Back in search for real (the field also exists underneath an open player).
    await waitFor(tester, liveField.hitTestable());
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const Key('nowPlaying.bar')), findsNothing);
    expect(session.nowPlaying.value, isNull);

    debugPrint('JOURNEY: programme search played its channel');
    // Catch-up: a programme that ended on a channel with an archive (every 13th mock channel) plays from the archive.
    final lib = session.library!;
    // An episode that plays to its end is marked as watched and counts down to the next one; Cancel keeps it away.
    final episodes = await tester.runAsync(() async {
      for (final g in await lib.categories(
        kind: ItemKind.series,
        sort: 'provider',
      )) {
        for (final s in await lib.items(
          kind: ItemKind.series,
          category: g.id,
          sort: 'provider',
          limit: 20,
          offset: 0,
        )) {
          final eps = await lib.episodes(seriesKey: s.key);
          if (eps.length > 1) return eps;
        }
      }
      return null;
    });
    await tester.runAsync(() => session.play(episodes!.first));
    await waitFor(tester, find.byKey(const Key('nowPlaying.bar')));
    await tester.tap(find.byKey(const Key('nowPlaying.bar')));
    await waitFor(tester, find.byKey(const Key('player.nextUp')));
    expect(session.nextUp.value!.item.key, episodes![1].key);
    expect(session.watched, contains(episodes.first.key));
    await tapReady(tester, find.byKey(const Key('player.nextUp.cancel')));
    await tester.pump();
    expect(find.byKey(const Key('player.nextUp')), findsNothing);
    expect(session.nowPlaying.value!.key, episodes.first.key);
    // The mouse over a part of the seek bar that played shows its picture (mpv's own frame).
    final bar = find.byKey(const Key('player.seekBar'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.byType(Video)));
    await mouse.moveBy(const Offset(5, 5)); // the bar comes up
    await waitFor(tester, bar.hitTestable());
    await mouse.moveTo(tester.getRect(bar).centerLeft + const Offset(20, 0));
    await waitFor(
      tester,
      find.descendant(
        of: find.byKey(const Key('player.seek.bubble')),
        matching: find.byType(RawImage),
      ),
    );
    // Left alone on the picture, the pointer goes with the controls; a movement brings it back.
    MouseCursor? pointer() => tester.binding.mouseTracker
        .debugDeviceActiveCursor(1); // the test mouse's device
    await mouse.moveTo(tester.getCenter(find.byType(Video)));
    await tester.pump();
    expect(pointer(), isNot(SystemMouseCursors.none));
    for (var i = 0; i < 80 && pointer() != SystemMouseCursors.none; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }
    expect(pointer(), SystemMouseCursors.none);
    await mouse.moveBy(const Offset(5, 5));
    await tester.pump();
    expect(pointer(), isNot(SystemMouseCursors.none));
    await mouse.removePointer();
    // A stop from outside the player (the floating window's X, the menu bar) closes the player as well.
    await tester.runAsync(session.stopPlayback);
    await waitFor(tester, liveField.hitTestable());
    debugPrint('JOURNEY: an episode ended, the next one was cancelled');

    final groups = await tester.runAsync(
      () => lib.categories(kind: ItemKind.live, sort: 'provider'),
    );
    // (The first such channel may have no guide: the mock panel, like real ones, leaves some epg ids empty.)
    final nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    ProgrammeInfo? found;
    ItemInfo? onChannel;
    for (final g in groups!) {
      final items = await tester.runAsync(
        () => lib.items(
          kind: ItemKind.live,
          category: g.id,
          sort: 'provider',
          limit: 500,
          offset: 0,
        ),
      );
      final keys = [
        for (final i in items!)
          if (i.archiveDays > 0) i.key,
      ];
      if (keys.isEmpty) continue;
      final rows = await tester.runAsync(
        () => lib.guideWindow(
          keys: keys,
          from: nowSecs - 6 * 3600,
          to: nowSecs - 3600,
        ),
      );
      for (var r = 0; r < rows!.length && found == null; r++) {
        found = rows[r].programmes
            .where((p) => p.stop < nowSecs - 600)
            .firstOrNull;
        if (found != null) {
          onChannel = items.firstWhere((i) => i.key == keys[r]);
        }
      }
      if (found != null) break;
    }
    if (found == null) fail('no past programme on a channel with an archive');
    final past = found;
    // Its sheet (the guide grid and search open the same one; each is covered above): Watch plays the archive. Skip
    // times left by an episode go (its Skip intro showed over the archive).
    session.segments = const SegmentsInfo(introStartMs: 0, introEndMs: 60000);
    unawaited(
      showProgrammeSheet(
        session.navigatorKey.currentContext!,
        session,
        past,
        onChannel!,
      ),
    );
    await tapReady(tester, find.byKey(const Key('programme.catchup')));
    await waitFor(tester, find.byKey(const Key('player.back')));
    expect(session.nowPlaying.value!.key, startsWith('catchup:'));
    expect(session.segments, isNull);
    final archiveEnd = DateTime.now().add(const Duration(seconds: 30));
    while (session.player.state.position < const Duration(seconds: 1)) {
      if (DateTime.now().isAfter(archiveEnd)) fail('no catch-up playback');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
    }
    await tapStop(tester);
    // Back in search for real (the field also exists underneath the closing player).
    await waitFor(tester, liveField.hitTestable());

    debugPrint('JOURNEY: catch-up played a past programme');
    // Live now and Upcoming come first; "Show earlier" loads the ended ones under "Earlier" (missed shows on demand,
    // never mixed into what's on). The field still holds "sport", whose ended programmes exist in the mock guide.
    // The list is still scrolled down to that button from the programme step, so the channel rows above it are no
    // longer built: wait for the button itself (the results load after the player closed).
    final showEarlier = find.byKey(const Key('search.showEarlier'));
    await waitFor(tester, showEarlier);
    final resultListElement = find
        .ancestor(of: showEarlier, matching: find.byType(Scrollable))
        .evaluate()
        .first;
    final resultList = find.byElementPredicate((e) => e == resultListElement);
    expect(find.byKey(const Key('search.earlier')), findsNothing);
    await tester.scrollUntilVisible(
      showEarlier,
      400,
      scrollable: resultList,
      maxScrolls: 60,
    );
    await tapReady(tester, showEarlier);
    await waitFor(tester, find.byKey(const Key('search.earlier')));
    expect(
      find.descendant(
        of: resultList,
        matching: find.textContaining(
          RegExp(r'^(Mon|Tue|Wed|Thu|Fri|Sat|Sun) |\d\d:\d\d–'),
        ),
      ),
      findsWidgets,
    );

    debugPrint('JOURNEY: search lists ended programmes under Earlier');
    // "Also in": Movies with the same query; a typo still finds movies; each section keeps its own query. The line
    // is at the end of the same result list, below Earlier.
    final also = find.byKey(const Key('search.also.movies'));
    await tester.scrollUntilVisible(
      also,
      400,
      scrollable: resultList,
      maxScrolls: 60,
    );
    await tapReady(tester, also);
    final moviesField = find.byKey(const Key('search.movies'));
    await waitFor(tester, moviesField);
    expect(tester.widget<TextField>(moviesField).controller!.text, 'sport');
    await waitFor(tester, find.byType(ItemCard)); // movies show as tiles
    await tester.enterText(moviesField, 'sprot'); // two letters swapped
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    await tester.pump();
    expect(find.byType(ItemCard), findsWidgets, reason: 'typo matches');
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationRail),
        matching: find.text('TV'),
      ),
    );
    await waitFor(tester, liveField);
    expect(tester.widget<TextField>(liveField).controller!.text, 'sport');
    // Cleared and focused, the field lists the recent searches (opened results above recorded "sport").
    await tester.tap(find.byKey(const Key('search.clear')));
    await tester.pump();
    await tester.tap(liveField);
    await waitFor(tester, find.byKey(const Key('search.recent.0')));
    expect(
      find.descendant(
        of: find.byKey(const Key('search.recent.0')),
        matching: find.text('sport'),
      ),
      findsOneWidget,
    );
    // Inside a group: the search covers that group only, "All groups" widens it to the whole section.
    await tester.tap(find.byKey(const Key('search.recent.0')));
    await waitFor(tester, find.byType(ItemRow));
    await tester.tap(find.byKey(const Key('search.clear')));
    await tester.pump();
    final groupTile = find.byWidgetPredicate(
      (w) => w is ListTile && w.trailing is Text && w.onTap != null,
    );
    await tapReady(tester, groupTile);
    await waitFor(tester, find.byType(ItemRow));
    final groupId = tester
        .widget<ItemRow>(find.byType(ItemRow).first)
        .item
        .category;
    final inGroup = liveField.hitTestable();
    await tester.enterText(inGroup, 'sport');
    await waitFor(tester, find.byKey(const Key('search.allGroups')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    final groupHits = tester.widgetList<ItemRow>(find.byType(ItemRow));
    expect(groupHits.map((r) => r.item.category).toSet(), {groupId});
    await tester.tap(find.byKey(const Key('search.allGroups')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    expect(
      tester
          .widgetList<ItemRow>(find.byType(ItemRow))
          .map((r) => r.item.category)
          .toSet()
          .length,
      greaterThan(1),
      reason: 'All groups widens to the section',
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    // The guide's field lists channels, then programmes, instead of the grid; it starts across all groups, and the
    // group chip limits it to the guide's shown group.
    await tapReady(tester, find.byKey(const Key('tv.guide')));
    final guideField = find.byKey(const Key('search.guide'));
    await waitFor(tester, guideField.hitTestable());
    // The group picker shows once the groups are loaded and has a value only once the first group's channels are:
    // reading it earlier failed on slower runners (no picker yet, or a null value).
    final groupPicked = find.byWidgetPredicate(
      (w) =>
          w is DropdownButton<CategoryInfo> &&
          w.key == const Key('guide.group') &&
          w.value != null,
    );
    await waitFor(tester, groupPicked);
    final guideGroup = tester
        .widget<DropdownButton<CategoryInfo>>(groupPicked)
        .value!
        .id;
    await tester.enterText(guideField, 'sport');
    await waitFor(tester, find.byType(ItemRow)); // channels first
    await tester.tap(find.byKey(const Key('search.thisGroup')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    expect(
      tester
          .widgetList<ItemRow>(find.byType(ItemRow))
          .every((r) => r.item.category == guideGroup),
      isTrue,
      reason: 'the chip keeps the guide group only',
    );
    await tester.tap(find.byKey(const Key('search.allGroups')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('search.clear')));
    await tester.pump();
    expect(lib.setting(key: 'tv_view'), 'guide', reason: 'remembered');
    await tapReady(tester, find.byKey(const Key('tv.list')));
    await tester.pumpAndSettle();

    debugPrint('JOURNEY: search in sections, groups and the guide');
    // Favourites: a channel's menu (a right click) puts it into a Favourites group on top of Live TV.
    await tapReady(
      tester,
      find.byWidgetPredicate(
        (w) => w is ListTile && w.trailing is Text && w.onTap != null,
      ),
    );
    await waitFor(tester, find.byType(ItemRow).hitTestable());
    await tester.tap(
      find.byType(ItemRow).hitTestable().first,
      buttons: kSecondaryButton,
    );
    await tapReady(tester, find.byKey(const Key('channel.favourite')));
    // A channel's menu puts it into a new group of the user's own, which then shows above the provider's.
    // (The favourite's menu is still sliding out: its rows once they take taps again.)
    await waitFor(tester, find.byType(ItemRow).hitTestable());
    await tester.longPress(find.byType(ItemRow).hitTestable().first);
    await tapReady(tester, find.byKey(const Key('channel.addToGroup')));
    await tapReady(tester, find.byKey(const Key('menu.group.new')));
    await waitFor(tester, find.byKey(const Key('name.field')));
    await tester.enterText(find.byKey(const Key('name.field')), 'My group');
    await tapReady(tester, find.byKey(const Key('name.save')));
    await waitFor(tester, find.byType(ItemRow).hitTestable());
    await tester.pageBack();
    await tester.pumpAndSettle();
    await waitFor(tester, find.byKey(const Key('browse.favourites')));
    await tapReady(tester, find.text('My group'));
    await waitFor(tester, find.byType(ItemRow).hitTestable());
    expect(find.byType(ItemRow), findsOneWidget);
    await tester.pageBack();
    await waitFor(
      tester,
      find.byKey(const Key('browse.favourites')).hitTestable(),
    );
    // Its menu deletes it again (the guide below starts with the first group, which it would be).
    // (The group's page slides out with the name as its title: its row, once settled.)
    await tester.pumpAndSettle();
    await tester.longPress(find.widgetWithText(ListTile, 'My group'));
    await tapReady(tester, find.byKey(const Key('menu.delete')));
    await tester.pumpAndSettle();
    expect(find.text('My group'), findsNothing);
    debugPrint('JOURNEY: a favourite shows in its group');

    // Reminders: a programme that hasn't started gets Remind me; the reminder is stored, and a second tap clears it.
    final soon = await tester.runAsync(
      () => lib.guideWindow(
        keys: [onChannel!.key],
        from: nowSecs + 3600,
        to: nowSecs + 6 * 3600,
      ),
    );
    final upcoming = soon!.first.programmes.firstWhere(
      (p) => p.start > nowSecs + 3600,
    );
    unawaited(
      showProgrammeSheet(
        session.navigatorKey.currentContext!,
        session,
        upcoming,
        onChannel,
      ),
    );
    // Every episode: the rule sets this programme's reminder at once (and each later one of the title as the guide
    // brings it); removed again, with the reminder it set. Before the reminder by hand: one turned off by hand stays
    // off for a rule (series_rule_due).
    await tapReady(tester, find.byKey(const Key('programme.rule.remind')));
    await waitFor(tester, find.text('Reminder set'));
    final rule = lib.seriesRules().single.rule;
    expect(
      (rule.itemKey, rule.title, rule.record),
      (onChannel.key, upcoming.title, false),
    );
    lib.setSeriesRule(rule: rule, on_: false);
    await tapReady(tester, find.byKey(const Key('programme.remind')));
    await waitFor(tester, find.text('Remind me'));
    // By hand: set and cleared.
    await tapReady(tester, find.byKey(const Key('programme.remind')));
    await waitFor(tester, find.text('Reminder set'));
    final set = await tester.runAsync(lib.reminders);
    expect(
      set!.map((r) => (r.itemKey, r.start)),
      contains((onChannel.key, upcoming.start)),
    );
    await tapReady(tester, find.byKey(const Key('programme.remind')));
    await waitFor(tester, find.text('Remind me'));
    expect(await tester.runAsync(lib.reminders), isEmpty);
    await tester.tapAt(const Offset(10, 10)); // close the sheet
    await tester.pumpAndSettle();

    debugPrint('JOURNEY: a reminder was set and cleared');
    // Recording: the player's Record now writes the channel into the chosen folder; the TV section then lists it,
    // and it stops and deletes from there.
    final recDir = await Directory.systemTemp.createTemp('gerdtv-rec');
    session.recordings.setFolder(recDir.path);
    await tester.runAsync(() => session.recordings.recordNow(onChannel!));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 2)),
    );
    final recs = session.recordings.list();
    expect(recs.single.state, 'recording');
    await tester.runAsync(() => session.recordings.stop(recs.single.id));
    final done = session.recordings.list().single;
    expect(done.state, 'done');
    expect(File(done.file).lengthSync(), greaterThan(0));
    // The TV list: the Favourites group first, the recordings below it (owner decision).
    await waitFor(tester, find.byKey(const Key('browse.recordings')));
    expect(
      tester.getTopLeft(find.byKey(const Key('browse.favourites'))).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const Key('browse.recordings'))).dy,
      ),
    );
    await tester.runAsync(() => session.recordings.delete(done));
    expect(File(done.file).existsSync(), isFalse);
    expect(session.recordings.list(), isEmpty);
    await recDir.delete(recursive: true);
    debugPrint('JOURNEY: a recording ran, stopped and was deleted');
    // The guide grid: it opens on the favourites, with their programmes (a channel with a guide joins the one starred
    // above), Now, a running programme's sheet, Watch plays its channel.
    if (!session.favourites.contains(onChannel.key)) {
      session.toggleFavourite(onChannel);
    }
    await tapReady(tester, find.byKey(const Key('tv.guide')));
    await waitFor(
      tester,
      find.byWidgetPredicate(
        (w) =>
            w is DropdownButton<CategoryInfo> && w.value?.name == 'Favourites',
      ),
    );
    await tapReady(tester, find.byKey(const Key('guide.now')));
    // The order, in the ⋮: it is Live TV's too; back to the provider's.
    for (final order in ['name_desc', 'provider']) {
      await tapReady(tester, find.byKey(const Key('guide.more')));
      await tapReady(tester, find.byKey(Key('sort.$order')));
      await tester.pumpAndSettle();
      expect(lib.setting(key: 'sort_live_items'), order);
    }
    // The starred channel's running programme (an ended one beside it has no Watch without catch-up).
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final today = await tester.runAsync(
      () => lib.guideWindow(keys: [onChannel!.key], from: now, to: now + 1),
    );
    final onNow = today!.first.programmes.firstWhere(
      (p) => p.start <= now && now < p.stop,
    );
    // A cell spans its whole programme, but the grid opens 30–60 min before now: a long programme that is mostly over
    // has its centre off-screen to the left (it failed depending on the time of day). Checked and tapped where now is,
    // which is always in view.
    final frac = ((now - onNow.start) / (onNow.stop - onNow.start)).clamp(
      0.02,
      0.98,
    );
    final running = find.byKey(Key('guide.cell.${onNow.id}'));
    await waitFor(tester, running.hitTestable(at: Alignment(frac * 2 - 1, 0)));
    final cell = tester.getRect(running);
    await tester.tapAt(Offset(cell.left + cell.width * frac, cell.center.dy));
    lib.setSetting(key: 'player_buffer_readout', value: 'on');
    // A line slower than the stream (25 kB/s for a ~33 kB/s clip): the start waits for the buffer with the bar at
    // the bottom and "Buffering x / 8 s" where the readout sits (no spinner). Back to full speed (the cut makes
    // FFmpeg reconnect without the throttle), it plays and the readout returns.
    await tester.runAsync(() => control('/_fault/set?kind=throttle&n=25000'));
    await tapReady(tester, find.byKey(const Key('guide.sheet.watch')));
    await waitFor(tester, find.byKey(const Key('player.back')));
    await waitFor(tester, find.byKey(const Key('player.bufferingBar')));
    // The throttle reached the stream: the bar is from the slow line, not just the normal start (the bar shows
    // there too). The panel's streams once came from a second fault server, and this step passed only by timing.
    expect(await tester.runAsync(() => faultStat('faulted')), greaterThan(0));
    expect(find.byKey(const Key('player.bufferingLabel')), findsOneWidget);
    expect(find.byKey(const Key('player.bufferReadout')), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.runAsync(() async {
      await control('/_fault/set?kind=none');
      await control('/_fault/cut');
    });
    await waitFor(tester, find.byKey(const Key('player.bufferReadout')));
    expect(find.byKey(const Key('player.bufferingBar')), findsNothing);
    lib.setSetting(key: 'player_buffer_readout', value: 'off');
    expect(session.nowPlaying.value, isNotNull);
    await tapStop(tester);
    await waitFor(tester, find.byKey(const Key('guide.now')).hitTestable());
    expect(session.nowPlaying.value, isNull);

    debugPrint('JOURNEY: guide played a channel');
    // Settings → Guide: the provider's guide imported; an extra XMLTV URL imports too and can be removed again.
    // (The stopped player is still closing: wait until the rail can take the tap.)
    await tapReady(tester, find.text('Settings'));
    await tester.pumpAndSettle();
    await tapReady(tester, find.byKey(const Key('settings.cat.guide')));
    await tester.pumpAndSettle();
    // The category's entries (the categories beside them scroll separately).
    final settingsList = find
        .descendant(
          of: find.byKey(const Key('settings.content')),
          matching: find.byType(Scrollable),
        )
        .first;
    // The sources' card is the first one, open.
    expect(
      find.descendant(
        of: find.byKey(const Key('guide.source.builtin')),
        matching: find.textContaining('programmes'),
      ),
      findsOneWidget,
    );
    await tester.ensureVisible(find.byKey(const Key('guide.add')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const Key('guide.url')),
      '$mockXc/xmltv.php?username=testuser&password=testpass',
    );
    await tester.pumpAndSettle(); // the focused field scrolls itself into view
    await tapReady(tester, find.byKey(const Key('guide.add')));
    await waitFor(
      tester,
      find.byWidgetPredicate(
        (w) =>
            w is ListTile &&
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('guide.source.') &&
            w.key != const ValueKey('guide.source.builtin') &&
            w.subtitle is Text &&
            ((w.subtitle! as Text).data ?? '').contains('programmes'),
      ),
    );
    final sources = await tester.runAsync(session.library!.guideSources);
    expect(sources!.length, 2);
    await tester.ensureVisible(find.byTooltip('Remove'));
    await tester.pump();
    await tester.tap(find.byTooltip('Remove'));
    await tester.pump(const Duration(milliseconds: 300));
    // Mapping by hand: a channel without a guide id gets a guide channel and leaves the list (its card first).
    await tapReady(
      tester,
      find.byKey(const Key('settings.section.Channels without guide')),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('guide.unmatched')),
      200,
      scrollable: settingsList,
    );
    await tester.tap(find.byKey(const Key('guide.unmatched')));
    final unmatched = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('guide.unmatched.'),
    );
    await waitFor(tester, unmatched.hitTestable());
    final first = tester.widget(unmatched.first).key!;
    await tester.tap(find.byKey(first));
    final guideChannel = find.descendant(
      of: find.byType(PickGuideChannelScreen),
      matching: find.byType(ListTile),
    );
    await tapReady(tester, guideChannel);
    await waitFor(tester, unmatched.hitTestable());
    expect(find.byKey(first), findsNothing);
    await tester.pumpAndSettle(); // the picker is still sliding out (two Back buttons until then)
    await tester.pageBack();
    await tester.pumpAndSettle();

    debugPrint('JOURNEY: guide settings');
    // Settings: found by search, remove the account → back to the welcome screen.
    await tester.enterText(find.byKey(const Key('settings.search')), 'remove');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('guide.unmatched')), findsNothing);
    await tapReady(tester, find.byKey(const Key('settings.providerMenu')));
    await tapReady(tester, find.byKey(const Key('settings.remove')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await waitFor(tester, find.text('Welcome to gerdTV'));
    debugPrint('JOURNEY: account removed');
    debugPrint('JOURNEY: done');
  });
}
