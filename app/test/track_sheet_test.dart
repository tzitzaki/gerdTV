// New, because nothing owned the audio/subtitle choice (and later the subtitles found online): the button shows only when there is one (mpv's "auto" and
// "no" don't count), tracks are named by language, title and codec (or "Track n"), and a tap applies the track;
// extended: night mode's filter and the subtitle colour; a series' remembered language passes as the stream named it.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/player/track_prefs.dart';
import 'package:gerdtv/screens/track_sheet.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/playback.dart' show MpvOption;
import 'package:gerdtv/src/rust/api/subtitles.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'support/fake_core.dart';

class _Settings extends Fake implements Library {
  final values = <String, String>{};
  @override
  String? setting({required String key}) => values[key];
  @override
  void setSetting({required String key, required String value}) =>
      values[key] = value;
}

void main() {
  final auto = AudioTrack.auto(), no = AudioTrack.no();
  const de = AudioTrack('1', null, 'ger', codec: 'aac');
  const en = AudioTrack('2', 'Commentary', 'eng', codec: 'ac3');
  const subEn = SubtitleTrack('3', null, 'eng');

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
    expect(
      subtitleLook(size: '200').style.fontSize,
      2 * subtitleLook().style.fontSize!,
    );
    expect(subtitleLook(colour: 'yellow').style.color, const Color(0xFFFFE500));
    expect(subtitleLook().style.color, const Color(0xFFFFFFFF));
  });

  testWidgets('labels and picking', (tester) async {
    final picked = <String>[];
    final delays = TrackDelays();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showTrackSheet(
                context,
                tracks: Tracks(
                  audio: [auto, no, de, en, const AudioTrack('4', null, null)],
                  subtitle: [SubtitleTrack.no(), subEn],
                ),
                current: const Track(audio: de),
                onAudio: (a) => picked.add('audio ${a.id}'),
                onSubtitle: (s) => picked.add('subtitle ${s.id}'),
                onDelay: ({audioMs, subtitleMs}) async =>
                    picked.add('delay $audioMs $subtitleMs'),
                delays: delays,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    Future<void> open() async {
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    await open();
    expect(find.text('ger · aac'), findsOneWidget);
    expect(find.text('eng (Commentary) · ac3'), findsOneWidget);
    expect(find.text('Track 3'), findsOneWidget, reason: 'nothing named');
    expect(find.text('Off'), findsOneWidget);
    await tester.tap(find.byKey(const Key('track.audio.2')));
    await tester.pumpAndSettle();
    expect(find.text('Off'), findsNothing, reason: 'the sheet closed');
    await open();
    await tester.tap(find.byKey(const Key('track.subtitle.no')));
    await tester.pumpAndSettle();
    expect(picked, ['audio 2', 'subtitle no']);

    // A delay step applies at once and keeps the sheet open; reopened, the sheet shows it.
    picked.clear();
    await open();
    await tester.ensureVisible(find.byKey(const Key('delay.subtitle.less')));
    await tester.tap(find.byKey(const Key('delay.audio.more')));
    await tester.tap(find.byKey(const Key('delay.audio.more')));
    await tester.tap(find.byKey(const Key('delay.subtitle.less')));
    await tester.pump();
    expect(picked, ['delay 50 null', 'delay 100 null', 'delay null -50']);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await open();
    expect(find.text('100 ms'), findsOneWidget);
    expect(find.text('-50 ms'), findsOneWidget);
    expect(
      find.byKey(const Key('track.find')),
      findsNothing,
      reason: 'no OpenSubtitles key',
    );
  });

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
}
