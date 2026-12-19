// Small pictures for the seek bar: what a movie or episode showed around a moment. Taken from the picture that plays
// (mpv's screenshot of the frame on screen), so only parts already played have one. Reading ahead would take a second
// decoder on a second stream, which most accounts don't allow.
// Not on TV (its flash and memory are small) nor for pictures above 1080p (a 4K frame is 33 MB to copy).
// Debugging: no previews at all means mpv's frame didn't have the size media_kit reported (a rotated or cropped
// picture): [add] drops those.

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

class SeekPreviews {
  final Map<int, ui.Image> _images = {};

  /// Moments asked for: one try each. A frame mpv can't give (a decoder that keeps it on the GPU) or one of another
  /// size would otherwise be copied again at every position event, several times a second.
  final Set<int> _tried = {};

  /// Counts [reset]s: a picture still being made belongs to the title before.
  int _title = 0;

  /// Seconds one picture stands for: 10, more in a long film, so at most [most] are kept (about 14 MB).
  int slot = 10;
  static const most = 240, width = 160;

  /// Starts over for a title of [duration] seconds.
  void reset(int duration) {
    for (final i in _images.values) {
      i.dispose();
    }
    _images.clear();
    _tried.clear();
    _title++;
    slot = duration ~/ most < 10 ? 10 : duration ~/ most + 1;
  }

  /// Whether to take the moment's picture now: true once per moment.
  bool wants(int secs) => _tried.add(secs ~/ slot);

  /// Keeps mpv's raw frame ([bgr0], [w] × [h]) for the moment, made small.
  Future<void> add(int secs, Uint8List bgr0, int w, int h) async {
    final title = _title;
    if (w <= 0 || h <= 0 || bgr0.length != w * h * 4) return;
    // mpv leaves the fourth byte 0, which would read as fully transparent.
    final pixels = Uint32List.sublistView(bgr0);
    for (var i = 0; i < pixels.length; i++) {
      pixels[i] |= 0xFF000000;
    }
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      bgr0,
      w,
      h,
      ui.PixelFormat.bgra8888,
      done.complete,
      targetWidth: width,
    );
    final image = await done.future;
    if (title != _title) return image.dispose();
    _images[secs ~/ slot] = image;
  }

  /// The picture at (or just before) the moment; null where nothing played yet.
  ui.Image? at(int secs) => _images[secs ~/ slot] ?? _images[secs ~/ slot - 1];
}
