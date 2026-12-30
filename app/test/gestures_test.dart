// New, because nothing owned touch gestures (owner decision): on phones a fast horizontal fling switches to the
// neighbouring section (none where the shell turns it off, the Guide), and the player gestures follow their setting
// (seek only in movies and episodes, nothing when off; no volume or brightness swipe, the way down belongs to the mini
// player: mini_player_test.dart). With timeshift a double tap seeks too, through the player's own seek
// (onDoubleTapSeek).
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/screens/player_screen.dart';
import 'package:gerdtv/screens/shell.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';

void main() {
  for (final (enabled, offset, want) in [
    (true, const Offset(-300, 0), 'next'),
    (true, const Offset(300, 0), 'previous'),
    (false, const Offset(-300, 0), null), // the Guide
  ]) {
    testWidgets('fling $offset, enabled $enabled → $want', (tester) async {
      final got = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: SectionSwipe(
            enabled: enabled,
            onNext: () => got.add('next'),
            onPrevious: () => got.add('previous'),
            child: const SizedBox.expand(child: Text('section')),
          ),
        ),
      );
      await tester.fling(find.text('section'), offset, 1500);
      await tester.pumpAndSettle();
      expect(got, [?want]);
    });
  }

  testWidgets('a slow drag does not switch', (tester) async {
    final got = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: SectionSwipe(
          onNext: () => got.add('next'),
          child: const SizedBox.expand(child: Text('section')),
        ),
      ),
    );
    await tester.timedDrag(
      find.text('section'),
      const Offset(-200, 0),
      const Duration(seconds: 2),
    );
    await tester.pumpAndSettle();
    expect(got, isEmpty);
  });

  test('player gestures follow the setting and the kind', () {
    for (final (enabled, vod, shiftable, seek, doubleTap) in [
      (true, true, false, true, true),
      (true, false, false, false, false), // live: no seek swipe
      (true, false, true, false, true), // timeshift: the double tap
      (false, true, false, false, false),
    ]) {
      final seeks = <Duration>[];
      final t = withGestures(
        kDefaultMaterialVideoControlsThemeData,
        enabled: enabled,
        vod: vod,
        shiftable: shiftable,
        onSeek: seeks.add,
      );
      expect(
        (
          t.seekGesture,
          t.seekOnDoubleTap,
          t.volumeGesture,
          t.brightnessGesture,
        ),
        (seek, doubleTap, false, false),
        reason: 'enabled $enabled vod $vod shiftable $shiftable',
      );
      t.onDoubleTapSeek!(const Duration(seconds: -10));
      expect(seeks, [const Duration(seconds: -10)]);
    }
  });
}
