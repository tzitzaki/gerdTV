// How the player behaves, per profile: how far a skip goes, how long the controls stay, and the sound's and picture's
// adjustments. Plain values and the mpv options they become; the player's panel (screens/player_panel.dart) and
// Settings → Playback store them, Session sets them at every start and while playing.
// Debugging: an adjustment without effect is usually Apple's player (these are mpv's properties only).

import '../src/rust/api/playback.dart';

/// How far one skip goes (the buttons, J/L, a double tap, a remote's Left/Right in live TV), in seconds.
const settingSkip = 'player_skip';
const skipChoices = [5, 10, 15, 30];
int skipSeconds(String? stored) => _oneOf(stored, skipChoices, 10);

/// How long the controls stay after the last touch, mouse movement or key, in seconds. A TV's stay longer by default:
/// a remote needs a moment per button.
const settingControlsTime = 'player_controls_time';
const controlsTimeChoices = [3, 5, 8, 15];
Duration controlsTime(String? stored, {required bool tv}) =>
    Duration(seconds: _oneOf(stored, controlsTimeChoices, tv ? 8 : 3));

/// Volume boost in dB, for films mixed too quietly. mpv's replay gain for files without a tag: it works on every
/// libmpv (no audio filter needed) and changes while playing without restarting the sound.
const settingVolumeBoost = 'volume_boost';
const boostChoices = [0, 3, 6, 9, 12];
MpvOption boostOption(String? stored) => MpvOption(
  name: 'replaygain-fallback',
  value: '${_oneOf(stored, boostChoices, 0)}',
);

/// A series' playback speed, kept when it is picked in one of its episodes (as its languages are).
String seriesSpeedSetting(String seriesKey) => 'series_speed:$seriesKey';

/// The speeds offered for movies and episodes, and how they read ("1.25", "2").
const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
String speedLabel(double r) => '${r == r.roundToDouble() ? r.toInt() : r}×';

/// What stored text means as one of [choices], else [fallback] (an older version's value, a hand edit).
int _oneOf(String? stored, List<int> choices, int fallback) {
  final n = int.tryParse(stored ?? '');
  return choices.contains(n) ? n! : fallback;
}

/// Brightness, contrast and saturation in mpv's units (−100 to 100, 0: as sent).
class PictureAdjust {
  const PictureAdjust([
    this.brightness = 0,
    this.contrast = 0,
    this.saturation = 0,
  ]);
  final int brightness, contrast, saturation;

  /// How far each goes either way, and one press: beyond ±50 a picture is only blown out.
  static const limit = 50, step = 5;

  /// Stored as "brightness|contrast|saturation"; anything unreadable is the picture as sent.
  static PictureAdjust parse(String? s) {
    final v = [
      for (final p in (s ?? '').split('|'))
        (int.tryParse(p) ?? 0).clamp(-limit, limit),
    ];
    return v.length == 3 ? PictureAdjust(v[0], v[1], v[2]) : none;
  }

  static const none = PictureAdjust();
  bool get isNone => brightness == 0 && contrast == 0 && saturation == 0;

  /// '' for the picture as sent (the setting goes away).
  String get stored => isNone ? '' : '$brightness|$contrast|$saturation';

  /// The profile setting of a channel, a movie or a series (an episode's is its series').
  static String settingFor(String key) => 'adjust:$key';

  List<MpvOption> get options => [
    MpvOption(name: 'brightness', value: '$brightness'),
    MpvOption(name: 'contrast', value: '$contrast'),
    MpvOption(name: 'saturation', value: '$saturation'),
  ];
}
