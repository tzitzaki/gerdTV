// New, because nothing owned it: with a remote, the player's controls (play/pause, the channel list, audio and
// subtitles, more, Stop) come up on OK with the first one focused, Left/Right walk them, Up and Down leave them (Down
// to the channel list), and they hide by themselves after a while without a key unless paused. Before, the top
// bar's buttons were out of the D-pad's reach on Android TV. And a typed number picks the channel with that number,
// else the one at that place in the list. Extended: on TV Back twice quickly switches to the channel before, a single
// Back leaves once the beat passed (owner decision); the typed digits show the channel they'd pick. Extended: a movie's
// seek bar takes the focus first and scrubs with growing steps, jumping once the keys rest (owner request).
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/player/scrub.dart';
import 'package:gerdtv/screens/player_screen.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:material_ui/material_ui.dart';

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
}
