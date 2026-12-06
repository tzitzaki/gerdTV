// The player's stream facts (I on desktop, or the tune sheet): what the stream really is, from mpv's properties, to
// judge a channel ("is the HD one really 1080p?") and to debug a stutter (dropped frames, software decoding).
// One line, read once a second while shown (player_screen.dart's _StreamFacts). Apple's player (AVPlayer) exposes
// none of these: there the line says so beside the picture's size.
//
// Debugging: a fact missing from the line is a property mpv answered empty for (before the first frame, or a
// stream without video); `mpv --list-properties` names them all.

import 'package:media_kit/media_kit.dart' show NativePlayer;

/// The mpv properties [streamFacts] reads.
const streamFactProperties = [
  'video-params/w',
  'video-params/h',
  'video-codec',
  'estimated-vf-fps',
  'container-fps',
  'video-bitrate',
  'hwdec-current',
  'frame-drop-count',
  'decoder-frame-drop-count',
];

/// Reads [streamFactProperties] from mpv (an empty answer where one has none yet).
Future<Map<String, String>> readStreamFacts(NativePlayer mpv) async => {
  for (final p in streamFactProperties) p: await mpv.getProperty(p),
};

/// "1920×1080 · h264 · 50 fps · 6.2 Mbit/s · hw vaapi · 3 dropped": the facts there are, in that order.
/// [dropped] words the dropped frames' count (localised).
String streamFacts(
  Map<String, String> props, {
  required String Function(int count) dropped,
}) {
  String? p(String name) {
    final v = props[name]?.trim() ?? '';
    return v.isEmpty ? null : v;
  }

  final w = int.tryParse(p('video-params/w') ?? '');
  final h = int.tryParse(p('video-params/h') ?? '');
  // mpv names the codec with its long form in brackets ("h264 (H.264 / AVC / …)"): the short name is enough.
  final codec = p('video-codec')?.split(' ').first;
  // What reaches the screen, else what the container claims (before the filters measured it).
  final fps =
      double.tryParse(p('estimated-vf-fps') ?? '') ??
      double.tryParse(p('container-fps') ?? '');
  final bitrate = double.tryParse(p('video-bitrate') ?? '');
  final hwdec = p('hwdec-current');
  final drops =
      (int.tryParse(p('frame-drop-count') ?? '') ?? 0) +
      (int.tryParse(p('decoder-frame-drop-count') ?? '') ?? 0);
  return [
    if (w != null && h != null && w > 0 && h > 0) '$w×$h',
    ?codec,
    if (fps != null && fps > 0)
      '${fps.toStringAsFixed(fps % 1 == 0 ? 0 : 2)} fps',
    if (bitrate != null && bitrate > 0)
      '${(bitrate / 1e6).toStringAsFixed(1)} Mbit/s',
    // "no" is mpv's word for software decoding.
    if (hwdec != null) hwdec == 'no' ? 'sw' : 'hw $hwdec',
    if (drops > 0) dropped(drops),
  ].join(' · ');
}
