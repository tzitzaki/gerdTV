// When leaving the app floats the picture (owner decision: only while something really plays; docs/SPEC.md). Session
// evaluates this on every player event and tells the native side about changes (setFloating), which arms or disarms
// the system's automatic Picture-in-Picture. Disarming never closes a window that is already open: pausing inside it
// leaves it there, to play on.
// Debugging a window that appears with nothing playing: log the five inputs in Session._updateFloating.

import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter/painting.dart' show BoxFit, applyBoxFit, Alignment;
import 'package:flutter/rendering.dart' show RenderBox;
import 'package:flutter/widgets.dart' show GlobalObjectKey, MediaQuery;

/// [selected]: a stream is now playing as far as the app is concerned (Stop clears it). [playing]: not paused.
/// [completed]: it ran to its end. [position]: past 0 once it has really started. [failed]: the watchdog gave up.
bool floatsOnLeave({
  required bool selected,
  required bool playing,
  required bool completed,
  required Duration position,
  required bool failed,
}) => selected && playing && !completed && !failed && position > Duration.zero;

/// The key of the one picture widget on touch devices, by its [controller] (one per engine).
GlobalObjectKey pictureKey(Object controller) => GlobalObjectKey(controller);

/// Android: the shape of the floating window (the picture's, within 1:2.39 to 2.39:1, outside which Android throws) and
/// where the picture is on the screen in physical pixels, from which the system lets the window shrink; without it the
/// whole app shrinks and jumps to the picture at the end. Null while no picture is shown.
({double ratio, Rect from})? floatingSpot(Object controller, int? w, int? h) {
  final context = pictureKey(controller).currentContext;
  final box = context?.findRenderObject();
  if (context == null || box is! RenderBox || !box.attached || !box.hasSize) {
    return null;
  }
  if (w == null || h == null || w <= 0 || h <= 0) return null;
  // What is seen of it: without the black bars.
  final seen = applyBoxFit(
    BoxFit.contain,
    Size(w.toDouble(), h.toDouble()),
    box.size,
  ).destination;
  final at = box.localToGlobal(
    Alignment.center.inscribe(seen, Offset.zero & box.size).topLeft,
  );
  final scale = MediaQuery.devicePixelRatioOf(context);
  Rect whole(Rect r) => Rect.fromLTRB(
    r.left.roundToDouble(),
    r.top.roundToDouble(),
    r.right.roundToDouble(),
    r.bottom.roundToDouble(),
  );
  return (
    ratio: (w / h).clamp(0.42, 2.39),
    from: whole(at * scale & seen * scale),
  );
}
