// New, because nothing owned the stream facts' line (player/stream_facts.dart): the facts mpv knows in a fixed
// order, the codec's short name, measured fps over the container's, software decoding as "sw", dropped frames only
// when there are any, and nothing for a property mpv answered empty for. Extended: the line over the picture shows
// its first read without an error.
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/player_screen.dart' show StreamFactsLine;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/player/stream_facts.dart';

void main() {
  String line(Map<String, String> props) =>
      streamFacts(props, dropped: (n) => '$n dropped');

  test('the facts there are, in their order', () {
    for (final (props, expected) in [
      (
        {
          'video-params/w': '1920',
          'video-params/h': '1080',
          'video-codec': 'h264 (H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10)',
          'estimated-vf-fps': '50.000000',
          'container-fps': '25.000000',
          'video-bitrate': '6200000',
          'hwdec-current': 'vaapi',
          'frame-drop-count': '2',
          'decoder-frame-drop-count': '1',
        },
        '1920×1080 · h264 · 50 fps · 6.2 Mbit/s · hw vaapi · 3 dropped',
      ),
      (
        {
          'video-params/w': '1280',
          'video-params/h': '720',
          'video-codec': 'hevc',
          'estimated-vf-fps': '',
          'container-fps': '29.970000',
          'hwdec-current': 'no',
          'frame-drop-count': '0',
        },
        '1280×720 · hevc · 29.97 fps · sw',
      ),
      // Before the first frame mpv knows nothing yet.
      (<String, String>{'video-params/w': '', 'video-bitrate': ''}, ''),
    ]) {
      expect(line(props), expected);
    }
  });

  // Regression: the first read ran from initState, where the localisations can't be looked up yet (an error as soon
  // as the line showed).
  testWidgets('the line shows what it read, from its first frame on', (
    tester,
  ) async {
    var reads = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: StreamFactsLine(read: (l10n) async => '1920×1080 · ${++reads}'),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('1920×1080 · 1'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('1920×1080 · 2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); // stops the timer
  });
}
