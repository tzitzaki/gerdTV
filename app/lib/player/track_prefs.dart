// The profile's audio and subtitle wishes (Settings → Playback) as mpv properties, and the subtitles' look.
// One mpv plays everything and keeps its properties, so all of them are set at every start, also back to the default:
// a track picked by hand or a delay set for one item must not follow into the next. (A watchdog reload is no start:
// it keeps them.) Text subtitles are drawn by media_kit's SubtitleView (its libass is off), so their size and
// background are Flutter's, not mpv's sub-scale; picture subtitles (DVB, PGS) keep the stream's look.
// Night mode evens out loud and quiet passages (mpv's `af` with FFmpeg's dynaudnorm), set at every start like the rest.
// A series remembers the languages last picked by hand in one of its episodes (Session.rememberTracks); they win over
// the profile's for its episodes.
// Apple's player gets the languages for movies ([languageTags]); on live channels it picks its own tracks (the
// device's language).

import 'package:flutter/painting.dart';
import 'package:media_kit/media_kit.dart' show SubtitleTrack;
import 'package:media_kit_video/media_kit_video.dart';

import '../platform/engine.dart' show allFilters;
import '../src/rust/api/playback.dart';

const settingAudioLanguage = 'audio_language';
const settingSubtitleLanguage = 'subtitle_language';
const settingSubtitleSize = 'subtitle_size';
const settingSubtitleBackground = 'subtitle_background';
const settingSubtitleColour = 'subtitle_colour';
const settingSubtitlePosition = 'subtitle_position';
const settingSubtitleFont = 'subtitle_font';
const settingSubtitleOutline = 'subtitle_outline';
const settingNightMode = 'night_mode';
const settingClearSpeech = 'clear_speech';

/// A second subtitle language shown with the first (learning a language); '' for none. Matched to the stream's
/// tracks once they are known (secondSubtitle).
const settingSecondSubtitle = 'second_subtitle_language';

/// A series' remembered languages: "audio|subtitle" (either may be empty: no choice; subtitle "off": switched off).
String seriesTracksSetting(String seriesKey) => 'series_tracks:$seriesKey';

/// Night mode's filter: the dynamic audio normaliser, quick to lift quiet speech and hold back explosions (frame
/// 150 ms, gain at most 15×). Only where the engine has it ([allFilters]).
const nightFilter = 'lavfi=[dynaudnorm=f=150:g=15]';

/// Clearer speech: rumble below voices lowered, the range that carries consonants (about 2–4 kHz) lifted. Equalizer
/// alone: the one sound filter every engine has ([allFilters]).
const speechFilter =
    'lavfi=[equalizer=f=50:t=o:w=2:g=-12,equalizer=f=2800:t=q:w=0.8:g=6]';

/// mpv's `af` for the two sound switches, in this order: speech is lifted first, then levels are evened out.
String audioFilters({required bool night, required bool speech}) =>
    [if (speech) speechFilter, if (night && allFilters) nightFilter].join(',');

/// The subtitle colours offered (stored value → ARGB); white is the default.
const subtitleColours = {'white': 0xFFFFFFFF, 'yellow': 0xFFFFE500};

/// The subtitle choice that switches them off.
const subtitlesOff = 'off';

/// The offered languages: ISO 639-1 code → its name in itself. Streams name them by two or three letters.
const trackLanguages = {
  'de': 'Deutsch',
  'en': 'English',
  'es': 'Español',
  'fr': 'Français',
  'it': 'Italiano',
  'nl': 'Nederlands',
  'pl': 'Polski',
  'pt': 'Português',
  'tr': 'Türkçe',
};

const _threeLetters = {
  'de': 'deu,ger',
  'en': 'eng',
  'es': 'spa',
  'fr': 'fra,fre',
  'it': 'ita',
  'nl': 'nld,dut',
  'pl': 'pol',
  'pt': 'por',
  'tr': 'tur',
};

/// A setting's code with its three-letter forms; any other tag (a series' remembered one, as the stream named it)
/// as it is.
String _languages(String? code) => _threeLetters.containsKey(code)
    ? '$code,${_threeLetters[code]}'
    : (code == null || code == subtitlesOff ? '' : code);

/// The same choice for Apple's player: null leaves the track to it, an empty list means none (subtitles off).
List<String>? languageTags(String? code) => code == subtitlesOff
    ? const []
    : switch (_languages(code)) {
        '' => null,
        final tags => tags.split(','),
      };

/// What mpv gets before each start; null or an unknown language means mpv's own choice.
List<MpvOption> trackOptions({
  String? audio,
  String? subtitle,
  bool night = false,
  bool speech = false,
}) => [
  MpvOption(
    name: 'af',
    value: audioFilters(night: night, speech: speech),
  ),
  MpvOption(name: 'alang', value: _languages(audio)),
  MpvOption(name: 'slang', value: _languages(subtitle)),
  const MpvOption(name: 'aid', value: 'auto'),
  MpvOption(name: 'sid', value: subtitle == subtitlesOff ? 'no' : 'auto'),
  // The second subtitle is picked once the tracks are known (Session._pickSecondSubtitle).
  const MpvOption(name: 'secondary-sid', value: 'no'),
  const MpvOption(name: 'audio-delay', value: '0'),
  const MpvOption(name: 'sub-delay', value: '0'),
];

/// Subtitle sizes in percent of media_kit's default.
const subtitleSizes = [75, 100, 125, 150, 200];

/// How far above the picture's bottom edge subtitles sit, in percent of its height.
const subtitlePositions = [2, 5, 10, 15, 20, 30];

/// The fonts offered: the system's own families, so none is bundled (the fallbacks cover the platforms' names).
const subtitleFonts = {
  '': <String>[],
  'bold': <String>[],
  'serif': ['serif', 'Georgia', 'Noto Serif', 'DejaVu Serif'],
  'mono': ['monospace', 'Menlo', 'Roboto Mono', 'DejaVu Sans Mono'],
};

/// The outline's width in pixels at the base size.
const subtitleOutlines = {'': 0.0, 'thin': 1.5, 'thick': 3.0};

/// The text subtitles' look from its settings ([setting] reads one by its key). [height]: of the box the picture is
/// in, for the position; [right]: kept clear at that side (the player's panel).
SubtitleViewConfiguration subtitleLook(
  String? Function(String key) setting, {
  double height = 0,
  double right = 0,
}) {
  const base = SubtitleViewConfiguration();
  final percent = int.tryParse(setting(settingSubtitleSize) ?? '');
  final position = int.tryParse(setting(settingSubtitlePosition) ?? '');
  final plate = setting(settingSubtitleBackground) != '0';
  final font = setting(settingSubtitleFont) ?? '';
  final families = subtitleFonts[font] ?? const <String>[];
  final outline = subtitleOutlines[setting(settingSubtitleOutline)] ?? 0;
  return SubtitleViewConfiguration(
    padding: base.padding.copyWith(
      right: base.padding.right + right,
      bottom: subtitlePositions.contains(position)
          ? height * position! / 100
          : null,
    ),
    style: base.style.copyWith(
      color: Color(
        subtitleColours[setting(settingSubtitleColour)] ??
            subtitleColours['white']!,
      ),
      fontSize:
          base.style.fontSize! *
          (subtitleSizes.contains(percent) ? percent! : 100) /
          100,
      fontWeight: font == 'bold' ? FontWeight.bold : null,
      fontFamily: families.firstOrNull,
      fontFamilyFallback: families.isEmpty ? null : families,
      backgroundColor: plate
          ? base.style.backgroundColor
          : const Color(0x00000000),
      shadows: outline > 0
          ? [
              // An outline is the text's shadow once in each of eight directions (a stroked copy would need a second
              // text, which media_kit's view has no room for).
              for (final (x, y) in const [
                (-1.0, 0.0),
                (1.0, 0.0),
                (0.0, -1.0),
                (0.0, 1.0),
                (-0.7, -0.7),
                (0.7, -0.7),
                (-0.7, 0.7),
                (0.7, 0.7),
              ])
                Shadow(offset: Offset(x * outline, y * outline)),
            ]
          : plate
          ? null
          // Without plate or outline a soft shadow keeps white text readable on white pictures.
          : const [Shadow(blurRadius: 6), Shadow(blurRadius: 3)],
    ),
  );
}

/// The second subtitle's track: the first one in [language] that isn't the [first] one shown; null when the stream
/// has none.
SubtitleTrack? secondSubtitle(
  List<SubtitleTrack> tracks, {
  required String language,
  required String first,
}) {
  final tags = _languages(language).split(',');
  for (final t in tracks) {
    if (t.id != first && tags.contains(t.language)) return t;
  }
  return null;
}

/// The delays of what plays, in milliseconds.
class TrackDelays {
  int audio = 0;
  int subtitle = 0;
}
