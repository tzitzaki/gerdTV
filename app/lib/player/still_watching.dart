// "Still watching?" idle guard: after 4 h of playback without a key press, pointer event or remote command it
// asks, and 60 s later without an answer it stops playback (Session.stopPlayback) so the provider's single
// connection is free again. Owned by Session next to SleepTimer; autoplay of a next episode does not reset it.
//
// Performance: [StillWatching.active] runs on every pointer move and key press, so it only records the timestamp
// instead of cancelling and recreating a Timer; the single timer re-arms itself for the remaining time when it fires.
// Debugging: a stream that stopped unexpectedly after 4 h: check Settings → Playback → "Still watching?".

import 'dart:async';

import 'package:flutter/services.dart'
    show KeyDownEvent, KeyEvent, LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../glass.dart';
import '../theme.dart';

class StillWatching {
  StillWatching(this.onDone, {DateTime Function()? now})
    : now = now ?? DateTime.now;

  /// Ends playback (Session.stopPlayback) when the prompt goes unanswered.
  final VoidCallback onDone;

  /// The clock (overridden in tests to advance with fake time).
  @visibleForTesting
  DateTime Function() now;

  /// True while the 60 s "Still watching?" prompt is up.
  final asking = ValueNotifier<bool>(false);

  static const idle = Duration(hours: 4);
  static const grace = Duration(seconds: 60);

  bool _running = false;
  DateTime _lastActive = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _askUntil;
  Timer? _timer;

  /// Whole seconds left before playback stops (0 when not asking), for the dialog's countdown.
  int get secondsLeft {
    final until = _askUntil;
    if (until == null) return 0;
    final ms = until.difference(now()).inMilliseconds;
    return ms <= 0 ? 0 : (ms + 999) ~/ 1000;
  }

  /// Playback started (or the user started/zapped to another stream): arms the 4 h timer.
  void start() {
    cancel();
    _running = true;
    _lastActive = now();
    _timer = Timer(idle, _onIdle);
  }

  /// Any user input: restarts the 4 h clock cheaply (without recreating the timer), or answers the prompt.
  void active() {
    if (!_running) return;
    _lastActive = now();
    if (asking.value) {
      _timer?.cancel();
      _askUntil = null;
      asking.value = false;
      _timer = Timer(idle, _onIdle);
    }
  }

  /// Playback stopped (or setting turned off): clears the prompt and leaves no timer behind.
  void cancel() {
    _timer?.cancel();
    _timer = null;
    _running = false;
    _askUntil = null;
    if (asking.value) asking.value = false;
  }

  void _onIdle() {
    if (!_running) return;
    final remaining = idle - now().difference(_lastActive);
    if (remaining > Duration.zero) {
      _timer = Timer(remaining, _onIdle);
      return;
    }
    _askUntil = now().add(grace);
    asking.value = true;
    _timer = Timer(grace, _onGrace);
  }

  void _onGrace() {
    cancel();
    onDone();
  }
}

final _openDialogs = <StillWatching>{};

/// Opens the "Still watching?" prompt on [navigator] while [timer.asking] is true; closes itself when
/// [timer.asking] becomes false (Keep watching, Stop, remote input, or timeout).
Future<void> showStillWatchingDialog(
  GlobalKey<NavigatorState> navigator,
  StillWatching timer, {
  required VoidCallback onStop,
}) async {
  if (_openDialogs.contains(timer) || !timer.asking.value) return;
  final context = navigator.currentContext;
  if (context == null || !context.mounted) return;
  _openDialogs.add(timer);
  try {
    await showGlassDialog<void>(
      context: context,
      builder: (_) => StillWatchingDialog(timer: timer, onStop: onStop),
    );
  } finally {
    _openDialogs.remove(timer);
    // Dismissed by barrier tap or back/Esc while still asking: treat as "Keep watching".
    if (timer.asking.value) timer.active();
  }
}

/// Compact "Still watching?" dialog sized to fit even the desktop mini player window (480 × 270 and smaller).
/// Any key or tap answers as Keep watching except the Stop button (arrows and Tab still reach Stop on keyboard/TV).
class StillWatchingDialog extends StatefulWidget {
  const StillWatchingDialog({
    super.key,
    required this.timer,
    required this.onStop,
  });

  final StillWatching timer;
  final VoidCallback onStop;

  @override
  State<StillWatchingDialog> createState() => _StillWatchingDialogState();
}

class _StillWatchingDialogState extends State<StillWatchingDialog> {
  /// Left to the focused button: the keys that move to Stop, and the ones that press it. (The press comes from the
  /// app's Shortcuts, above this dialog: taken here, Stop would never hear it.)
  static final _buttonKeys = {
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.space,
    LogicalKeyboardKey.gameButtonA,
    LogicalKeyboardKey.tab,
    LogicalKeyboardKey.shiftLeft, // Shift+Tab
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
  };

  Timer? _tick;

  @override
  void initState() {
    super.initState();
    widget.timer.asking.addListener(_onAsking);
    // Over already, while the app was in the background and drew nothing: close at the first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => _onAsking());
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    widget.timer.asking.removeListener(_onAsking);
    super.dispose();
  }

  void _onAsking() {
    if (!mounted || widget.timer.asking.value) return;
    final route = ModalRoute.of(context);
    // Close only our own dialog route, never a route below it (e.g. if playback already closed the player).
    if (route != null && route.isCurrent) {
      Navigator.of(context).pop();
    } else if (route != null && route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  void _keep() => widget.timer.active();

  void _stop() {
    widget.timer.cancel();
    widget.onStop();
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    // Every other key answers as Keep watching.
    if (_buttonKeys.contains(e.logicalKey)) return KeyEventResult.ignored;
    _keep();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onKey,
      child: Dialog(
        key: const Key('stillWatching.dialog'),
        // Small inset so the dialog fits inside the mini player without overflowing.
        insetPadding: const EdgeInsets.all(Tokens.space),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          // Tapping anywhere in the dialog except the Stop button (which wins the gesture arena) keeps watching.
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _keep,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(Tokens.space * 2),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(l10n.stillWatching, style: theme.textTheme.titleMedium),
                  const SizedBox(height: Tokens.space),
                  Text(
                    l10n.stillWatchingCountdown(widget.timer.secondsLeft),
                    key: const Key('stillWatching.countdown'),
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: Tokens.space * 2),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: Tokens.space,
                    runSpacing: Tokens.space,
                    children: [
                      TextButton(
                        key: const Key('stillWatching.stop'),
                        onPressed: _stop,
                        child: Text(l10n.stop),
                      ),
                      FilledButton(
                        key: const Key('stillWatching.keep'),
                        autofocus: true,
                        onPressed: _keep,
                        child: Text(l10n.stillWatchingKeep),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
