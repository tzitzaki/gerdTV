// New, because nothing owns the picture's shape: an unknown or missing stored format is the normal one, and
// deinterlacing off puts the decoder back. Extended: the player's other stored choices read the same way.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/player/seek_previews.dart';
import 'package:gerdtv/player/picture.dart';
import 'package:gerdtv/player/player_prefs.dart';

void main() {
  test('a seek preview is the frame made small, and opaque', () {
    // mpv's frame: BGR with an empty fourth byte; left half red, right half green with some blue.
    const w = 1920, h = 1080;
    final frame = Uint32List(w * h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        frame[y * w + x] = x < w / 2 ? 0xFF0000 : 0x00FF80;
      }
    }
    final small = SeekPreviews.shrink(frame, w, h);
    expect((small.width, small.height), (160, 90));
    expect(small.pixels.length, 160 * 90);
    for (final (x, colour) in [
      (0, 0xFFFF0000),
      (79, 0xFFFF0000),
      (80, 0xFF00FF80),
      (159, 0xFF00FF80),
    ]) {
      for (final y in [0, 89]) {
        expect(small.pixels[y * 160 + x], colour, reason: '$x, $y');
      }
    }
  });

  test('formats are stored by name; anything else is the normal picture', () {
    for (final f in PictureFormat.values) {
      expect(PictureFormat.parse(f.name), f);
    }
    for (final s in [null, '', 'bogus']) {
      expect(PictureFormat.parse(s), PictureFormat.fit);
    }
  });

  test('stored numbers outside the choices are the default', () {
    for (final (stored, skip, controls) in [
      ('5', 5, 5),
      ('15', 15, 15),
      (null, 10, 3),
      ('7', 10, 3),
      ('x', 10, 3),
    ]) {
      expect(skipSeconds(stored), skip);
      expect(controlsTime(stored, tv: false).inSeconds, controls);
    }
    expect(controlsTime(null, tv: true).inSeconds, 8);
    expect(boostOption('6').value, '6');
    for (final (stored, want) in [
      ('5|-10|50', '5|-10|50'),
      ('90|0|0', '50|0|0'),
      ('5|5', ''),
      (null, ''),
    ]) {
      expect(PictureAdjust.parse(stored).stored, want);
    }
  });

  test('deinterlacing needs copied frames, and off restores the decoder', () {
    for (final (on, want) in [
      (true, {'deinterlace': 'auto', 'hwdec': 'auto-copy'}),
      (false, {'deinterlace': 'no', 'hwdec': 'auto-safe'}),
    ]) {
      expect({
        for (final o in deinterlaceOptions(on: on, defaultHwdec: 'auto-safe'))
          o.name: o.value,
      }, want);
    }
  });
}
