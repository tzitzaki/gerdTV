// New, because nothing owned the audio/subtitle choice (and later the subtitles found online): the button shows only when there is one (mpv's "auto" and
// "no" don't count), tracks are named by language, title and codec (or "Track n"), and a tap applies the track;
// extended: the player's panel, whose choices apply at once; the second subtitle; night mode's filter and the subtitle colour; a series' remembered language passes as the stream named it; the seek bar.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/platform/engine.dart' show allFilters;
import 'package:gerdtv/player/seek_bar.dart';
import 'package:gerdtv/player/picture.dart';
import 'package:gerdtv/player/player_prefs.dart';
import 'package:gerdtv/player/track_prefs.dart';
import 'package:gerdtv/screens/player_panel.dart';
import 'package:gerdtv/screens/track_sheet.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/playback.dart' show MpvOption;
import 'package:gerdtv/src/rust/api/subtitles.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'support/fake_core.dart';

class _Settings extends Fake implements Library {
  final values = <String, String>{};
  @override
  String? setting({required String key}) => values[key];
  @override
  void setSetting({required String key, required String value}) =>
      values[key] = value;
}

/// The engine behind the panel: what it is told, in order.
class _Engine extends PlatformPlayer {
  _Engine() : super(configuration: const PlayerConfiguration());
  final done = <String>[];
  @override
  Future<void> setAudioTrack(AudioTrack track) async =>
      done.add('audio ${track.id}');
  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) async =>
      done.add('subtitle ${track.id}');
}

class _Session extends Session {
  _Session(this.engine) : super() {
    library = settings;
  }
  final _Engine engine;
  final settings = _Settings();
  List<String> get done => engine.done;

  @override
  late final Player player = Player(platformPlayer: engine);
  @override
  Future<({String audio, String subtitle})> playingTracks() async =>
      (audio: '1', subtitle: 'no');
  @override
  Future<void> setDelay({int? audioMs, int? subtitleMs}) async =>
      done.add('delay $audioMs $subtitleMs');
  @override
  Future<void> setSound(String key, String value) async {
    settings.setSetting(key: key, value: value);
    done.add('$key $value');
  }

  @override
  Future<void> setSecondSubtitle(SubtitleTrack? track) async {
    secondSubtitleId = track?.id ?? 'no';
    done.add('second $secondSubtitleId');
  }

  @override
  Future<void> setPictureAdjust(PictureAdjust a) async {
    pictureAdjust.value = a;
    done.add('adjust ${a.stored}');
  }

  @override
  void setPictureFormat(PictureFormat f) => done.add('format ${f.name}');
}

void main() {
  final auto = AudioTrack.auto(), no = AudioTrack.no();
  const de = AudioTrack('1', null, 'ger', codec: 'aac');
  const en = AudioTrack('2', 'Commentary', 'eng', codec: 'ac3');
  const subEn = SubtitleTrack('3', null, 'eng');
  const subEn2 = SubtitleTrack('2', 'Full', 'eng');

  test('a choice is more than one audio track or any subtitle', () {
    for (final (audio, subs, want) in [
      ([auto, no, de], <SubtitleTrack>[], false),
      ([auto, no, de, en], <SubtitleTrack>[], true),
      ([auto, no, de], [SubtitleTrack.auto(), SubtitleTrack.no()], false),
      ([auto, no, de], [SubtitleTrack.no(), subEn], true),
    ]) {
      expect(
        hasTrackChoice(Tracks(audio: audio, subtitle: subs)),
        want,
        reason: '$audio $subs',
      );
    }
  });

  test('the wishes become mpv properties, and no wish resets them', () {
    for (final (audio, subtitle, alang, slang, sid) in [
      ('de', 'en', 'de,deu,ger', 'en,eng', 'auto'),
      ('', 'off', '', '', 'no'),
      // A series' remembered tag, as its stream named it: as it is.
      (null, 'ger', '', 'ger', 'auto'),
    ]) {
      final o = {
        for (final o in trackOptions(audio: audio, subtitle: subtitle))
          o.name: o.value,
      };
      expect((o['alang'], o['slang'], o['sid']), (alang, slang, sid));
      expect((o['aid'], o['audio-delay'], o['sub-delay']), ('auto', '0', '0'));
      expect(o['af'], '', reason: 'night mode off: no filter left over');
    }
    String option(List<MpvOption> os, String name) =>
        os.firstWhere((o) => o.name == name).value;
    expect(
      trackLanguages.keys.every(
        (l) => option(trackOptions(audio: l), 'alang').length > 3,
      ),
      isTrue,
    );
    expect(option(trackOptions(night: true), 'af'), nightFilter);
    SubtitleViewConfiguration look(Map<String, String> settings) =>
        subtitleLook((k) => settings[k], height: 400, right: 100);
    final plain = look({});
    expect(
      look({settingSubtitleSize: '200'}).style.fontSize,
      2 * plain.style.fontSize!,
    );
    expect(
      look({settingSubtitleColour: 'yellow'}).style.color,
      const Color(0xFFFFE500),
    );
    expect(plain.style.color, const Color(0xFFFFFFFF));
    // The position is a share of the picture's height; beside the open panel the text keeps clear of it.
    expect(look({settingSubtitlePosition: '10'}).padding.bottom, 40);
    expect(plain.padding.right, greaterThan(100));
    expect(plain.style.shadows, isNull, reason: 'the plate is enough');
    expect(look({settingSubtitleOutline: 'thick'}).style.shadows, hasLength(8));
    // The sound's two filters stand together, speech first.
    expect(
      audioFilters(night: true, speech: true),
      '$speechFilter,$nightFilter',
    );
    // media_kit's Android and Apple engines have the equalizer only: a missing filter stops the stream.
    expect(speechFilter, isNot(matches('highpass|dynaudnorm')));
    allFilters = false;
    addTearDown(() => allFilters = true);
    expect(audioFilters(night: true, speech: true), speechFilter);
    allFilters = true;
    // The second subtitle: the first of its language that isn't the one shown already.
    const tracks = [subEn, subEn2];
    for (final (language, first, want) in [
      ('en', '3', '2'),
      ('en', '2', '3'),
      ('de', '3', null),
    ]) {
      expect(
        secondSubtitle(tracks, language: language, first: first)?.id,
        want,
      );
    }
  });

  testWidgets(
    "the player's panel: every choice applies at once and it stays open",
    (tester) async {
      tester.view.physicalSize = const Size(
        800,
        2400,
      ); // every row without scrolling
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final session = _Session(_Engine());
      session.engine.state = PlayerState(
        tracks: Tracks(
          audio: [auto, no, de, en, const AudioTrack('4', null, null)],
          subtitle: [SubtitleTrack.no(), subEn, subEn2],
        ),
      );
      var tab = PlayerTab.audio, closed = false;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: StatefulBuilder(
            builder: (context, set) => PlayerPanel(
              session: session,
              item: const ItemInfo(
                key: 'movie:1',
                kind: ItemKind.movie,
                name: 'Movie',
                category: '1',
                logo: '',
                archiveDays: 0,
                group: '',
              ),
              tab: tab,
              onTab: (t) => set(() => tab = t),
              onClose: () => closed = true,
              onLook: () {},
              onFind: null,
              actions: const [],
              facts: false,
              onFacts: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      Future<void> tap(String key) async {
        await tester.tap(find.byKey(Key(key)));
        await tester.pump();
      }

      bool on(String key) => tester.widget<CheckRow>(find.byKey(Key(key))).on;
      expect(find.text('ger · aac'), findsOneWidget);
      expect(find.text('eng (Commentary) · ac3'), findsOneWidget);
      expect(find.text('Track 3'), findsOneWidget, reason: 'nothing named');
      expect(on('track.audio.1'), isTrue, reason: 'the one mpv plays');
      await tap('track.audio.2');
      expect(on('track.audio.2'), isTrue);
      await tap('delay.audio.more');
      await tap('delay.audio.more');
      expect(find.text('100 ms'), findsOneWidget);
      await tap('sound.boost.more');
      await tap('sound.speech');
      await tap('player.tab.subtitles');
      expect(
        find.text('Off'),
        findsNWidgets(2),
        reason: 'the first and second',
      );
      expect(find.byKey(const Key('track.find')), findsNothing);
      await tap('track.subtitle.3');
      expect(
        find.byKey(const Key('track.second.3')),
        findsNothing,
        reason: 'shown already',
      );
      await tap('track.second.2');
      await tap('delay.subtitle.less');
      await tap('look.position.more');
      await tap('player.tab.picture');
      await tap('picture.brightness.more');
      expect(find.text('+5'), findsOneWidget);
      await tap('picture.reset');
      await tap('player.format.zoom');
      expect(session.done, [
        'audio 2',
        'delay 50 null',
        'delay 100 null',
        'volume_boost 3',
        'clear_speech 1',
        'subtitle 3',
        'second 2',
        'delay null -50',
        'adjust 5|0|0',
        'adjust ',
        'format zoom',
      ]);
      expect(session.settings.values[settingSubtitlePosition], '5');
      await tap('player.sheet.close');
      expect(closed, isTrue);
    },
  );

  testWidgets(
    'subtitles found online: a tap loads one, an error stays in its row',
    (tester) async {
      final loaded = <BigInt>[];
      SubtitleInfo found(int id) => SubtitleInfo(
        fileId: BigInt.from(id),
        language: 'de',
        release: 'Release $id',
        hearingImpaired: id == 2,
        translated: false,
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showFoundSubtitles(
                  context,
                  found: Future.value([found(1), found(2)]),
                  onPick: (s) async {
                    if (s.fileId == BigInt.two) throw 'quota used up';
                    loaded.add(s.fileId);
                  },
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('de · for the hearing impaired'), findsOneWidget);
      await tester.tap(find.text('Release 2'));
      await tester.pumpAndSettle();
      expect(find.text('quota used up'), findsOneWidget);
      await tester.tap(find.text('Release 1'));
      await tester.pumpAndSettle();
      expect(loaded, [BigInt.one]);
      expect(find.text('Release 1'), findsNothing, reason: 'the sheet closed');
    },
  );

  test('a track picked in an episode is kept for its series', () {
    useFakeCore();
    final lib = _Settings();
    final session = Session(appDir: 'unused-by-the-fake')..library = lib;
    ItemInfo item(String key, ItemKind kind) => ItemInfo(
      key: key,
      kind: kind,
      name: key,
      category: 'series:7',
      logo: '',
      archiveDays: 0,
      group: '',
    );
    session.nowPlaying.value = item('movie:1', ItemKind.movie);
    session.rememberTrack(audio: 'eng');
    expect(lib.values, isEmpty, reason: 'a movie keeps nothing');
    session.nowPlaying.value = item('episode:1', ItemKind.episode);
    session.rememberTrack(audio: 'ger');
    session.rememberTrack(subtitle: subtitlesOff);
    expect(lib.values[seriesTracksSetting('series:7')], 'ger|off');
  });

  testWidgets('the seek bar drags, taps and steps for a screen reader', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final asked = <int>[];
    Widget bar(int duration) => MaterialApp(
      home: Center(
        child: SizedBox(
          width: 400,
          height: 40,
          child: SeekBar(
            position: 60,
            buffer: 90,
            duration: duration,
            step: 10,
            preview: (_) => null,
            onSeek: asked.add,
          ),
        ),
      ),
    );
    // No length yet: nothing to seek in.
    await tester.pumpWidget(bar(0));
    await tester.tap(find.byType(SeekBar));
    expect(asked, isEmpty);

    await tester.pumpWidget(bar(1000));
    await tester.tap(find.byType(SeekBar));
    expect(asked.removeLast(), 500);
    await tester.drag(find.byType(SeekBar), const Offset(100, 0));
    expect(asked.removeLast(), 750);

    // What a screen reader's "increase" and "decrease" lead to is named too (Flutter refuses the actions without).
    final node = tester.getSemantics(
      find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.slider == true,
      ),
    );
    expect(node.value, '1:00 / 16:40');
    expect(node.increasedValue, '1:10 / 16:40');
    expect(node.decreasedValue, '0:50 / 16:40');
    semantics.dispose();
  });
}
