// New, because nothing owns what follows an episode: only a file that got to its end counts, the countdown plays the
// next one once, Cancel keeps it away, and Play now doesn't play it a second time when the countdown would have ended.
// Extended: Skip intro learns from a jump forward in an episode's first minutes and shows until shortly before it; the
// services' recap and intro come first. At the credits the card only offers, and takes the focus for a remote alone; so does the
// offer of a dead channel's other copies.
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/player/intro.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/player/next_up.dart';
import 'package:gerdtv/screens/player_screen.dart';
import 'package:gerdtv/src/rust/api/library.dart';

const next = ItemInfo(
  key: 'episode:2',
  kind: ItemKind.episode,
  name: 'Show S01E02',
  category: 'series:1',
  logo: '',
  archiveDays: 0,
  group: '',
);

void main() {
  test('a file ran to its end from 95 %, by the millisecond', () {
    const ms = Duration.new;
    for (final (pos, dur, want) in [
      (ms(milliseconds: 9991), ms(milliseconds: 10005), true),
      (ms(minutes: 43), ms(minutes: 45), true),
      (ms(minutes: 40), ms(minutes: 45), false), // the connection was lost
      (ms(seconds: 5), Duration.zero, false), // no length known
    ]) {
      expect(ranToTheEnd(pos, dur), want, reason: '$pos of $dur');
    }
  });

  for (final (name, act, want) in [
    ('left alone, it plays', (NextUp n) {}, 1),
    ('Cancel', (NextUp n) => n.cancel(), 0),
    ('Play now', (NextUp n) => n.playNow(), 1),
  ]) {
    testWidgets(name, (tester) async {
      var played = 0;
      final n = NextUp((_) => played++)..start(next);
      await tester.pump(const Duration(seconds: 9));
      expect((played, n.value?.seconds), (0, 1));
      act(n);
      await tester.pump(const Duration(seconds: 5));
      expect((played, n.value), (want, null));
      n.dispose();
    });
  }

  test('skip intro: a jump forward early on teaches it, the button shows until then', () {
    for (final (from, to, learns) in [
      (40.0, 95.0, true), // the intro skipped
      (0.0, 1200.0, false), // a resumed episode's start
      (40.0, 50.0, false), // +10 s: too small to tell
      (300.0, 700.0, false), // beyond the first minutes
      (95.0, 40.0, false), // back
    ]) {
      expect(learnsIntro(from, to), learns, reason: '$from → $to');
    }
    const recapAndIntro = SegmentsInfo(
      recapStartMs: 0,
      recapEndMs: 28500,
      introStartMs: 60000,
      introEndMs: 100000,
    );
    const recapOnly = SegmentsInfo(recapStartMs: 0, recapEndMs: 28500);
    for (final (at, times, learned, want) in [
      (10.0, null, 95, (recap: false, to: 95.0)),
      (93.0, null, 95, null), // nearly there
      (10.0, null, null, null), // nothing known
      (10.0, recapAndIntro, 95, (recap: true, to: 28.5)),
      (40.0, recapAndIntro, 95, null), // between the two: known, so not learned
      (60.0, recapAndIntro, null, (recap: false, to: 100.0)),
      (98.0, recapAndIntro, null, null),
      (40.0, recapOnly, 95, (recap: false, to: 95.0)), // its intro only learned
    ]) {
      expect(skipOffer(at, times, learned), want, reason: '$at s');
    }
  });

  testWidgets('at the credits it only offers; a seek back takes that away', (
    tester,
  ) async {
    var played = 0;
    final n = NextUp((_) => played++)..offer(next);
    await tester.pump(const Duration(minutes: 2));
    expect((played, n.value), (0, (item: next, seconds: null)));
    n.start(next); // the episode ended: now it counts down
    expect(n.value?.seconds, NextUp.countdown);
    n.dispose();
  });

  testWidgets(
    'a dead channel\'s other copies: OK on a remote takes the first',
    (tester) async {
      const copies = [
        ItemInfo(
          key: 'live:2',
          kind: ItemKind.live,
          name: 'News HD',
          category: '1',
          logo: '',
          archiveDays: 0,
          group: 'Germany',
        ),
        ItemInfo(
          key: 'live:3',
          kind: ItemKind.live,
          name: 'News SD',
          category: '1',
          logo: '',
          archiveDays: 0,
          group: '',
        ),
      ];
      final picked = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: BackupOffer(
              channels: copies,
              focused: true,
              onPick: (c) => picked.add(c.key),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(picked, isEmpty, reason: 'only an offer');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      expect(picked, ['live:2', 'live:3']);
      expect(find.text('News HD · Germany'), findsOneWidget);
    },
  );

  for (final focused in [true, false]) {
    testWidgets('the card beside a focused player, keys its own: $focused', (
      tester,
    ) async {
      final player = FocusNode();
      addTearDown(player.dispose);
      Widget app(bool card, {bool keys = true}) => MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Focus(
            focusNode: player,
            autofocus: true,
            child: card
                ? NextUpCard(
                    next: (item: next, seconds: null),
                    focused: focused && keys,
                    onPlay: () {},
                    onCancel: () {},
                  )
                : const SizedBox.shrink(),
          ),
        ),
      );
      await tester.pumpWidget(app(false));
      await tester.pump();
      expect(player.hasPrimaryFocus, isTrue);
      // While a list is open the card waits; it takes the focus once that closed.
      await tester.pumpWidget(app(true, keys: false));
      await tester.pump();
      expect(player.hasPrimaryFocus, isTrue);
      await tester.pumpWidget(app(true));
      await tester.pump();
      expect(player.hasPrimaryFocus, !focused);
      await tester.pumpWidget(app(false));
      player.requestFocus();
      await tester.pump();
      await tester.pumpWidget(app(true));
      await tester.pump();
      expect(player.hasPrimaryFocus, !focused, reason: 'from the start');
      expect(find.text('Close'), findsOneWidget);
    });
  }
}
