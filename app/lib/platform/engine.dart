// Settings → Player engine (owner decision): the libmpv media_kit loads by default (bundled on Android and Apple,
// the system's libmpv.so.2 on Linux) or gerdTV's own build (libgerdmpv: scripts/build-libmpv.sh for Linux,
// scripts/build-libmpv-apple.sh for Apple). Chosen app-wide and applied at the next start. Android has media_kit's
// only (owner decision: the APK carries one engine).
// - Linux: media_kit's video plugin links libmpv itself, so the whole process has to load the own build.
//   linux/runner/main.cc does that before Flutter starts: it restarts gerdTV once with lib/gerdmpv/ in
//   LD_LIBRARY_PATH when the marker file below exists. The marker is the setting itself, so the C++ side can read it
//   without parsing app.json. GERDTV_ENGINE_SET=1 in the process environment means the own engine is loaded.
// - macOS, iOS: gerdTV's GerdMpv.framework sits in the app's Frameworks folder, copied in but not linked
//   (scripts/embed-libmpv-apple.sh); media_kit is told to open it, and GERDTV_LIBMPV tells the vendored video plugin
//   which library to call (third_party/README.md).
// Debugging (Apple): "MPV: …" lines in the system log come from the video plugin's lookup.

import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

enum PlayerEngine { standard, gerdtv }

/// The marker in the app's support folder (getApplicationSupportDirectory) that selects the own engine.
const engineMarker = 'player-engine-gerdtv';

/// gerdTV's own libmpv in this installation (a path), or null where there is none.
String? ownLibmpv({
  String? executable,
  bool Function(String path)? exists,
  String? os,
}) {
  os ??= Platform.operatingSystem;
  if (os == 'macos' || os == 'ios') {
    // The executable is in gerdTV.app/Contents/MacOS (macOS) or Runner.app (iOS); frameworks beside it.
    final dir = File(executable ?? Platform.resolvedExecutable).parent.path;
    final frameworks = os == 'macos' ? '$dir/../Frameworks' : '$dir/Frameworks';
    final found = (exists ?? (p) => Directory(p).existsSync())(
      '$frameworks/GerdMpv.framework',
    );
    return found ? 'GerdMpv.framework/GerdMpv' : null;
  }
  if (os != 'linux') return null;
  final path =
      '${File(executable ?? Platform.resolvedExecutable).parent.path}/lib/libgerdmpv.so';
  return (exists ?? (p) => File(p).existsSync())(path) ? path : null;
}

/// The chosen engine (the marker's presence in [supportDir]).
PlayerEngine readEngine(String supportDir) =>
    File('$supportDir/$engineMarker').existsSync()
    ? PlayerEngine.gerdtv
    : PlayerEngine.standard;

/// Stores the choice; it applies at the next start.
void writeEngine(String supportDir, PlayerEngine engine) {
  final marker = File('$supportDir/$engineMarker');
  if (engine == PlayerEngine.gerdtv) {
    marker.writeAsStringSync('');
  } else if (marker.existsSync()) {
    marker.deleteSync();
  }
}

/// Settings → Playback → Live channels play in (iPhone, iPad, Mac; owner decision): Apple's AVPlayer over the core's
/// local HLS (the default on iPhone and iPad: iOS floats its very layer, so leaving the app never interrupts the
/// picture, where mpv has to restart its video in software) or gerdTV's player (mpv, the Mac's default: every format).
/// App-wide like the engine, a marker file per choice in the support folder, read once at start (Session), so a change
/// applies after closing and reopening gerdTV. Without a marker the default holds.
enum LivePlayer { gerdtv, apple }

LivePlayer get defaultLivePlayer => defaultTargetPlatform == TargetPlatform.iOS
    ? LivePlayer.apple
    : LivePlayer.gerdtv;

File _livePlayerMarker(String supportDir, LivePlayer player) =>
    File('$supportDir/live-player-${player.name}');

LivePlayer readLivePlayer(String supportDir) =>
    LivePlayer.values
        .where((p) => _livePlayerMarker(supportDir, p).existsSync())
        .firstOrNull ??
    defaultLivePlayer;

void writeLivePlayer(String supportDir, LivePlayer player) {
  for (final p in LivePlayer.values) {
    final marker = _livePlayerMarker(supportDir, p);
    if (p == player && p != defaultLivePlayer) {
      marker.writeAsStringSync('');
    } else if (marker.existsSync()) {
      marker.deleteSync();
    }
  }
}

/// Whether the running engine has all of FFmpeg's sound filters: every engine on Linux and gerdTV's own build.
/// media_kit's libmpv for Android and Apple is built with two filters only (overlay, equalizer), so night mode's is
/// missing there. Set by [startEngine].
bool allFilters = true;

/// Starts media_kit with the chosen engine. On Linux the runner already chose (see above); on Apple media_kit is
/// told which library to open, and the video plugin learns it from GERDTV_LIBMPV.
void startEngine(String supportDir) {
  final own = ownLibmpv();
  if (Platform.isLinux ||
      own == null ||
      readEngine(supportDir) != PlayerEngine.gerdtv) {
    allFilters = Platform.isLinux;
    MediaKit.ensureInitialized();
    return;
  }
  final setenv = DynamicLibrary.process()
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, Pointer<Uint8>, Int32),
        int Function(Pointer<Uint8>, Pointer<Uint8>, int)
      >('setenv');
  setenv(_cString('GERDTV_LIBMPV'), _cString(own), 1);
  MediaKit.ensureInitialized(libmpv: own);
}

/// [s] as a NUL-terminated C string from libc's malloc (ASCII only; never freed: setenv copies it, and it is two small
/// strings once per process).
Pointer<Uint8> _cString(String s) {
  final malloc = DynamicLibrary.process()
      .lookupFunction<
        Pointer<Uint8> Function(IntPtr),
        Pointer<Uint8> Function(int)
      >('malloc');
  final p = malloc(s.length + 1);
  for (var i = 0; i < s.length; i++) {
    p[i] = s.codeUnitAt(i);
  }
  p[s.length] = 0;
  return p;
}
