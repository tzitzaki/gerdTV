// The app's half of the diagnostics log (crates/gerdtv-core/src/diag.rs holds the file, the redaction and the
// heartbeat watcher). It starts the log, pings the core's heartbeat once a second while the app is in front (the
// core logs "UI stalled" when the pings stop, which is what a frozen app looks like from outside), and counts the
// frames Flutter drew, so the once-a-minute playback line (WatchdogAdapter) tells a blocked UI isolate (no frames,
// no heartbeat) from a blocked raster thread (heartbeat on, frames gone) or a stuck video (both fine).
//
// Debugging: no file in the support folder means [start] never ran; widget tests don't start it, so [log] is a
// no-op there.

import 'dart:async';
import 'dart:io';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../src/rust/api/diag.dart';

abstract final class Diagnostics {
  static bool _on = false;
  static Timer? _beat;
  static int _frames = 0;
  static Duration _worstBuild = Duration.zero;
  static Duration _worstRaster = Duration.zero;

  /// Starts the log in the app's support folder; once, at start-up.
  static Future<void> start(String supportDir) async {
    await diagInit(dir: supportDir);
    _on = true;
    SchedulerBinding.instance.addTimingsCallback(_timings);
    _beating(true);
    // In the background timers may pause (a phone's screen off): no heartbeat expected there. The listener
    // registers itself with the binding and lives as long as the app.
    AppLifecycleListener(
      onHide: () => _beating(false),
      onShow: () => _beating(true),
    );
    log(
      'app on ${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
    );
  }

  /// One line into the log (redacted by the core). Never throws.
  static void log(String line) {
    if (!_on) return;
    unawaited(diagAppend(line: line).catchError((Object _) {}));
  }

  /// The frames drawn since the last call and their worst build and raster times, then counting starts over.
  static String takeFrames() {
    final s =
        'frames $_frames, worst build ${_worstBuild.inMilliseconds} ms, '
        'raster ${_worstRaster.inMilliseconds} ms';
    _frames = 0;
    _worstBuild = Duration.zero;
    _worstRaster = Duration.zero;
    return s;
  }

  /// This process's resident memory in MB.
  static int rssMb() => ProcessInfo.currentRss ~/ (1024 * 1024);

  static void _beating(bool on) {
    _beat?.cancel();
    diagBeat(active: on);
    if (on) {
      _beat = Timer.periodic(
        const Duration(seconds: 1),
        (_) => diagBeat(active: true),
      );
    }
  }

  static void _timings(List<FrameTiming> timings) {
    for (final t in timings) {
      _frames++;
      if (t.buildDuration > _worstBuild) _worstBuild = t.buildDuration;
      if (t.rasterDuration > _worstRaster) _worstRaster = t.rasterDuration;
    }
  }
}
