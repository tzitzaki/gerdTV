// Settings → Player engine (owner decision): Linux offers the system's libmpv.so.2 (media_kit's default) or
// gerdTV's own build (libgerdmpv.so, scripts/build-libmpv.sh), chosen app-wide and applied at the next start.
// Android and Apple carry media_kit's bundled libmpv only (owner decision: app size).
// - Linux: media_kit's video plugin links libmpv itself, so the whole process has to load the own build.
//   linux/runner/main.cc does that before Flutter starts: it restarts gerdTV once with lib/gerdmpv/ in
//   LD_LIBRARY_PATH when the marker file below exists. The marker is the setting itself, so the C++ side can read it
//   without parsing app.json. GERDTV_ENGINE_SET=1 in the process environment means the own engine is loaded.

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

/// Switches of Settings → Playback that are on until switched off: the marker file in the support folder says "off",
/// where native code reads it too. Applied at the next start, like the players above.
/// Apple: movies and episodes that are MP4 files play in AVPlayer (owner decision).
const filmsOffMarker = 'films-gerdtv-player';

/// Android TV: mpv draws on a surface of its own behind the interface (owner decision; MainActivity.kt reads it).
const tvPictureOffMarker = 'tv-picture-flutter';

bool readSwitch(String supportDir, String offMarker) =>
    !File('$supportDir/$offMarker').existsSync();

void writeSwitch(String supportDir, String offMarker, bool on) {
  final marker = File('$supportDir/$offMarker');
  if (!on) {
    marker.writeAsStringSync('');
  } else if (marker.existsSync()) {
    marker.deleteSync();
  }
}

/// Everything above as stored now: what runs is what this said at the start (Session.runningPlayers).
typedef Players = ({
  PlayerEngine engine,
  LivePlayer live,
  bool films,
  bool tvPicture,
});

Players readPlayers(String supportDir) => (
  engine: readEngine(supportDir),
  live: readLivePlayer(supportDir),
  films: readSwitch(supportDir, filmsOffMarker),
  tvPicture: readSwitch(supportDir, tvPictureOffMarker),
);

/// Whether the running engine has all of FFmpeg's sound filters: Linux only.
/// media_kit's libmpv for Android and Apple is built with two filters only (overlay, equalizer), so night mode's is
/// missing there. Set by [startEngine].
bool allFilters = true;

/// Starts media_kit. On Linux the runner already chose the library (see above); Android and Apple carry media_kit's
/// bundled libmpv only.
void startEngine() {
  allFilters = Platform.isLinux;
  MediaKit.ensureInitialized();
}
