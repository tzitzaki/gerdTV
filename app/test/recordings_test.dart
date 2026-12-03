// New, because nothing owns the recordings' rules on the app side: file names every file system takes, and when a
// start needs the connection something else holds.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/screens/recordings_screen.dart' show sizeLabel;
import 'package:gerdtv/services/recordings.dart';

void main() {
  test('file names lose what file systems refuse', () {
    final at = DateTime(2026, 11, 26, 20, 5);
    for (final (title, want) in [
      ('Tagesschau', 'Tagesschau 2026-11-26 20.05.ts'),
      ('AC/DC: Live?', 'AC DC  Live 2026-11-26 20.05.ts'),
      ('  ', 'gerdTV 2026-11-26 20.05.ts'),
    ]) {
      expect(recordingFileName(title, at), want, reason: title);
    }
  });

  test('a start needs the connection only when the account is full', () {
    const free = 'free:de:zdf', pluto = 'free:pluto:p1';
    for (final (limit, key, recording, playing, want) in [
      (
        1,
        'live:1',
        <String>[],
        'live:2',
        true,
      ), // watching takes the one connection
      (1, 'live:1', <String>[], null, false),
      (2, 'live:1', <String>[], 'live:2', false),
      (2, 'live:1', ['live:3'], 'live:2', true),
      (
        null,
        'live:1',
        ['live:3', 'live:4', 'live:5'],
        'live:2',
        false,
      ), // M3U without a known limit: no check
      (
        1,
        free,
        <String>[],
        'live:2',
        false,
      ), // free TV needs no provider connection …
      (1, 'live:1', [pluto], free, false), // … and holds none
    ]) {
      expect(
        needsConnection(
          limit: limit,
          key: key,
          recording: recording,
          playing: playing,
        ),
        want,
        reason: '$limit $key $recording $playing',
      );
    }
    expect((sizeLabel(350000000), sizeLabel(1400000000)), ('350 MB', '1.4 GB'));
  });
}
