// The sleep timer (the player's tune sheet): playback stops a chosen number of minutes after it was set. Owned by
// Session, so it keeps running while the player is closed to the now-playing bar and across zapping (as on a TV);
// Stop ends it (Session.stopPlayback). Debugging: a stream that stops early or late: [at] says when it was due.

import 'dart:async';

import 'package:flutter/foundation.dart';

class SleepTimer {
  SleepTimer(this.onDone);

  /// Ends playback (Session.stopPlayback).
  final VoidCallback onDone;

  /// When playback stops; null while off. The sheet shows the minutes left from it.
  final at = ValueNotifier<DateTime?>(null);

  /// The choices offered, in minutes (0 is off).
  static const choices = [0, 15, 30, 60, 90];

  /// The minutes last chosen (0: off), for the sheet's picker.
  int minutes = 0;
  Timer? _timer;

  /// Starts it for [minutes] from now (again from now when it ran already), or turns it off with 0.
  void set(int minutes) {
    cancel();
    if (minutes <= 0) return;
    this.minutes = minutes;
    final d = Duration(minutes: minutes);
    at.value = DateTime.now().add(d);
    _timer = Timer(d, () {
      cancel();
      onDone();
    });
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    minutes = 0;
    at.value = null;
  }
}
