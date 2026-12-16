// Seeking a movie or episode with a remote (owner request: 10 s per press was useless for a two-hour film): Left/Right
// move a pending target instead of the picture, the step grows while the key is held or pressed in a row, and the
// player jumps once, [wait] after the last press. Used by the bare picture's Left/Right and by the remote controls'
// seek bar (player_screen.dart), so both scrub alike.
// The step grows by the count of presses in a run, not by the clock: a held key repeats about every 50 ms after half a
// second (Android's key repeat), so a held key reaches 30 s steps after about 0.7 s and 60 s after about 1.2 s; the
// count keeps it testable without a fake clock. A press the other way starts a new run (small steps to correct).
// A press soon after a jump starts from where it went ([landing]), not from the player's position: a stream's seek
// takes a moment, and its old position would snap the new target back.
// Debugging: a jump that never comes means [commit] isn't wired, one that jumps per press means [wait] is zero.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import 'live_edge.dart' show clockLabel;

class Scrub extends ChangeNotifier {
  Scrub({required this.commit, this.wait = const Duration(milliseconds: 600)});

  /// Seeks the player to this second.
  final ValueChanged<int> commit;

  /// How long after the last press the player jumps.
  final Duration wait;

  /// Where the jump goes, in seconds; null while nothing is pending. The seek bar and the label show it.
  int? get target => _target;
  int? _target;

  int _presses = 0;
  int _direction = 0;
  Timer? _timer;

  /// Where the last jump went, for [landingTime] after it (the player may not be there yet).
  int? _landing;
  Timer? _landingTimer;
  static const landingTime = Duration(seconds: 2);

  /// The step for the n-th press of a run: 10 s, after 5 presses 30 s, after 15 presses 60 s.
  @visibleForTesting
  static int stepFor(int presses) => presses <= 5
      ? 10
      : presses <= 15
      ? 30
      : 60;

  /// One press: [direction] -1 back or 1 forward, from [position] (the player's, when nothing is pending) within
  /// 0..[duration] (seconds; 0 when unknown: then only forward has no end).
  void step(int direction, {required int position, required int duration}) {
    if (direction != _direction) _presses = 0;
    _direction = direction;
    _presses++;
    var to = (_target ?? _landing ?? position) + direction * stepFor(_presses);
    if (to < 0) to = 0;
    // A few seconds short of the end, so a jump to the end doesn't finish (and mark watched) by accident.
    if (duration > 0 && to > duration - 5) to = duration > 5 ? duration - 5 : 0;
    _target = to;
    _timer?.cancel();
    _timer = Timer(wait, _commit);
    notifyListeners();
  }

  void _commit() {
    final to = _target;
    _cancel();
    if (to == null) return;
    _landing = to;
    _landingTimer?.cancel();
    _landingTimer = Timer(landingTime, () => _landing = null);
    commit(to);
  }

  void _cancel() {
    _timer?.cancel();
    _timer = null;
    _target = null;
    _presses = 0;
    _direction = 0;
    notifyListeners();
  }

  /// Drops a pending target without jumping, and the last jump's place (another item started, the player closes).
  void cancel() {
    _landingTimer?.cancel();
    _landing = null;
    if (_target != null || _timer != null) _cancel();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _landingTimer?.cancel();
    super.dispose();
  }
}

/// How far a movie or episode got, as a bar and "42:10 / 1:58:00"; while scrubbing the time is the pending [target]
/// (in the accent) and the thumb stands there. Inside the remote controls' seek bar (a Focus) it shows when that has
/// the focus: a thicker track and the thumb, so a remote user sees that Left/Right seek here.
class ScrubBar extends StatelessWidget {
  const ScrubBar({
    super.key,
    required this.position,
    required this.duration,
    this.target,
  });

  /// Seconds.
  final int position, duration;
  final int? target;

  @override
  Widget build(BuildContext context) {
    // Focus.maybeOf depends on the focus, so this rebuilds when the seek bar gains or loses it.
    final focused = Focus.maybeOf(context)?.hasPrimaryFocus ?? false;
    final accent = Theme.of(context).colorScheme.primary;
    final at = target ?? position;
    double share(int secs) => (secs / duration).clamp(0.0, 1.0);
    const thumb = 16.0;
    return Row(
      children: [
        Expanded(
          child: SizedBox(
            height: thumb,
            child: LayoutBuilder(
              builder: (context, c) => Stack(
                alignment: Alignment.centerLeft,
                children: [
                  LinearProgressIndicator(
                    value: duration > 0 ? share(position) : null,
                    minHeight: focused ? 6 : 4,
                    borderRadius: BorderRadius.circular(3),
                    backgroundColor: Colors.white24,
                  ),
                  if (focused && duration > 0)
                    Positioned(
                      left: share(at) * (c.maxWidth - thumb),
                      child: Container(
                        width: thumb,
                        height: thumb,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: accent,
                          border: Border.all(color: Colors.white, width: 2),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(width: Tokens.space * 2),
        Text(
          '${clockLabel(at)} / ${clockLabel(duration)}',
          key: const Key('player.scrub.time'),
          style: Theme.of(context).textTheme.titleMedium
              ?.copyWith(color: target != null ? accent : Colors.white),
        ),
      ],
    );
  }
}
