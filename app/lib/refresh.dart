// When things are drawn again, in one place: only for a value that changed ([Watch]), and by the clock only while
// somebody can see it ([VisibleTicker]).
// Debugging: a page that misses a change of the session reads something its Watch doesn't name; a clock that stands
// still in the open app means the system never said it is shown again (AppLifecycleListener.onShow).

import 'dart:async';

import 'package:flutter/widgets.dart';

/// Builds again when [value] changed, not each time [listenable] speaks up: the session notifies for a sync's and a
/// guide refresh's start and end too, and a ListenableBuilder redid the whole page for each. Give [value] a record of
/// everything the page reads: records compare field by field, a list only by identity.
class Watch<T> extends StatefulWidget {
  const Watch({
    super.key,
    required this.listenable,
    required this.value,
    required this.builder,
  });
  final Listenable listenable;
  final T Function() value;
  final Widget Function(BuildContext context, T value) builder;

  @override
  State<Watch<T>> createState() => _WatchState<T>();
}

class _WatchState<T> extends State<Watch<T>> {
  late T _value = widget.value();

  void _changed() {
    final value = widget.value();
    if (value != _value) setState(() => _value = value);
  }

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_changed);
  }

  @override
  void didUpdateWidget(Watch<T> old) {
    super.didUpdateWidget(old);
    if (old.listenable != widget.listenable) {
      old.listenable.removeListener(_changed);
      widget.listenable.addListener(_changed);
    }
    _value = widget
        .value(); // the parent builds us anyway: with what is true now
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}

/// Calls [onTick] every [every] while the app can be seen: hidden or minimised nothing wakes the processor for a clock
/// nobody reads; back on screen it ticks at once, so what shows is right. For what is drawn only: work that must go on
/// in the background (recordings, sync) keeps a plain Timer.
class VisibleTicker {
  VisibleTicker(this.every, this.onTick) {
    _lifecycle = AppLifecycleListener(
      onHide: _stop,
      onShow: () {
        _start();
        onTick();
      },
    );
    // No state yet (a start, tests) counts as visible.
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused) {
      _start();
    }
  }
  final Duration every;
  final VoidCallback onTick;
  Timer? _timer;
  late final AppLifecycleListener _lifecycle;

  void _start() {
    _timer?.cancel();
    _timer = Timer.periodic(every, (_) => onTick());
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
  }

  void cancel() {
    _stop();
    _lifecycle.dispose();
  }
}
