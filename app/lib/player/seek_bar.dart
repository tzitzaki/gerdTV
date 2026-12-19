// The seek bar of movies and episodes for touch and mouse, one for every platform: what played, what is buffered, and
// under a finger or the mouse the time it would jump to, with a small picture where that part was already seen
// (seek_previews.dart). The jump comes on release. The remote's bar is scrub.dart's, timeshift's is a Slider.

import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import 'live_edge.dart' show clockLabel;

class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.position,
    required this.buffer,
    required this.duration,
    required this.onSeek,
    required this.preview,
    this.step = 10,
  });

  /// Seconds.
  final int position, buffer, duration;
  final ValueChanged<int> onSeek;
  final ui.Image? Function(int secs) preview;

  /// What a screen reader's increase and decrease jump by.
  final int step;

  static const track = 4.0;

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  /// Where the mouse is or the finger drags, as a share of the bar.
  double? _hover, _drag;

  @override
  void didUpdateWidget(SeekBar old) {
    super.didUpdateWidget(old);
    // Another title starts under the finger: the gesture ends without its end.
    if (widget.duration == 0) _drag = null;
  }

  int _secs(double share) => (share * widget.duration).round();

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final known = widget.duration > 0;
    double share(int secs) =>
        known ? (secs / widget.duration).clamp(0.0, 1.0) : 0;
    final thumb = _drag ?? share(widget.position);
    // A screen reader's steps, and how it reads them.
    String at(int secs) =>
        '${clockLabel(secs)} / ${clockLabel(widget.duration)}';
    int stepped(int by) => (widget.position + by).clamp(0, widget.duration);
    final later = stepped(widget.step), earlier = stepped(-widget.step);
    return LayoutBuilder(
      builder: (context, c) {
        double x(Offset p) =>
            c.maxWidth > 0 ? (p.dx / c.maxWidth).clamp(0.0, 1.0) : 0;
        final pointed = _drag ?? _hover;
        Widget line(double share, Color colour) => FractionallySizedBox(
          widthFactor: share,
          child: Container(
            height: pointed == null ? SeekBar.track : SeekBar.track * 1.5,
            decoration: BoxDecoration(
              color: colour,
              borderRadius: BorderRadius.circular(SeekBar.track),
            ),
          ),
        );
        return Semantics(
          slider: true,
          value: at(widget.position),
          increasedValue: known ? at(later) : null,
          decreasedValue: known ? at(earlier) : null,
          onIncrease: known ? () => widget.onSeek(later) : null,
          onDecrease: known ? () => widget.onSeek(earlier) : null,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onHover: (e) => setState(() => _hover = x(e.localPosition)),
            onExit: (_) => setState(() => _hover = null),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: known
                  ? (d) => widget.onSeek(_secs(x(d.localPosition)))
                  : null,
              onHorizontalDragStart: known
                  ? (d) => setState(() => _drag = x(d.localPosition))
                  : null,
              onHorizontalDragUpdate: known
                  ? (d) => setState(() => _drag = x(d.localPosition))
                  : null,
              onHorizontalDragEnd: known
                  ? (_) {
                      widget.onSeek(_secs(_drag!));
                      setState(() => _drag = null);
                    }
                  : null,
              onHorizontalDragCancel: () => setState(() => _drag = null),
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.centerLeft,
                children: [
                  line(1, Colors.white24),
                  line(share(widget.buffer), Colors.white38),
                  line(thumb, accent),
                  Positioned(
                    left: thumb * c.maxWidth - 7,
                    child: Container(
                      width: 14,
                      height: 14,
                      decoration: BoxDecoration(
                        color: accent,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                  if (known && pointed != null)
                    Positioned(
                      // Above the bar, centred on the pointer but never past the bar's ends.
                      bottom: c.maxHeight,
                      left: (pointed * c.maxWidth - _Bubble.width / 2).clamp(
                        0.0,
                        (c.maxWidth - _Bubble.width).clamp(
                          0.0,
                          double.infinity,
                        ),
                      ),
                      child: _Bubble(
                        time: clockLabel(_secs(pointed)),
                        image: widget.preview(_secs(pointed)),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.time, required this.image});
  final String time;
  final ui.Image? image;
  static const width = 160.0;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: SizedBox(
      key: const Key('player.seek.bubble'),
      width: width,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (image case final i?)
            ClipRRect(
              borderRadius: BorderRadius.circular(Tokens.radius / 2),
              child: RawImage(image: i, width: width),
            ),
          Container(
            margin: const EdgeInsets.only(top: Tokens.space / 2),
            padding: const EdgeInsets.symmetric(horizontal: Tokens.space),
            decoration: BoxDecoration(
              color: Colors.black87,
              borderRadius: BorderRadius.circular(Tokens.radius / 2),
            ),
            child: Text(
              time,
              style: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(color: Colors.white),
            ),
          ),
        ],
      ),
    ),
  );
}
