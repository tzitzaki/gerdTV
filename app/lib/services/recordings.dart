// Recordings (core: recorder.rs): planned from a programme's sheet or started by hand in the player, they run while
// gerdTV runs (desktop, also in the menu bar; Android with its background service; none on iOS). A timer here starts
// the due ones and notes the ended ones. Each takes a provider connection: with the account's limit reached, a notice
// comes a minute before (owner decision: the recording wins unless skipped), and at the start playback stops.
// Files: a folder the user chose (desktop: a path; Android: the system's folder picker, written through a descriptor),
// else a gerdTV folder (desktop: Movies/gerdTV; Android: the app's own storage, deleted on uninstall).
// Android while gerdTV is closed: an exact alarm shows a notification at the start, and a tap opens gerdTV, which then
// starts it (a hidden engine started by an alarm alone is left for a device check: owner decision for now).
// Debugging: a planned recording that didn't start: is the profile open, the stop time still ahead? `check()` runs
// every 20 s; the list shows each one's state and why it ended.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:path_provider/path_provider.dart';

import '../platform/platform_bridge.dart';
import '../src/rust/api/library.dart';
import 'session.dart';

/// Margins around a programme: guide times are rarely exact.
const recordingLead = Duration(minutes: 2);
const recordingLag = Duration(minutes: 10);

/// The app-wide setting with the chosen folder: a path, or (Android) a folder's tree URI.
const settingRecordingsFolder = 'recordings_folder';

/// Whether this platform records (owner decision: not iOS, which suspends apps in the background).
bool get canRecord => !kIsWeb && !Platform.isIOS;

/// [title] without the characters some file systems refuse, and short enough for all of them (255 bytes with the
/// ending and what lies beside the file).
String safeFileName(String title) {
  var safe = title.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ').trim();
  while (utf8.encode(safe).length > 180) {
    safe = safe.characters.skipLast(1).toString().trimRight();
  }
  return safe.isEmpty ? 'gerdTV' : safe;
}

/// "Tagesschau 2026-11-26 20.00.ts".
String recordingFileName(String title, DateTime start) {
  String two(int n) => n.toString().padLeft(2, '0');
  final when =
      '${start.year}-${two(start.month)}-${two(start.day)} ${two(start.hour)}.${two(start.minute)}';
  return '${safeFileName(title)} $when.ts';
}

/// Free TV (public broadcasters, Pluto TV; gerdtv_core::free) streams from its own servers, never the provider's.
bool isFreeTv(String key) => key.startsWith('free:');

/// Whether starting [key] needs a provider connection that the running [recording]s and what is [playing] (item keys)
/// already hold, against the account's [limit] (null: unknown, so no check). Free TV counts on neither side, and what
/// plays from a file isn't [playing] here ([Session.providerStream]).
bool needsConnection({
  required int? limit,
  required String key,
  required Iterable<String> recording,
  required String? playing,
}) {
  if (limit == null || isFreeTv(key)) return false;
  final held = [...recording, ?playing].where((k) => !isFreeTv(k)).length;
  return held >= limit;
}

/// The bitrate a recording is reckoned with while its channel was never measured (bit/s): a good HD channel.
const _usualBitrate = 8000000;

/// Bytes the [planned] recordings still write: (seconds, bit/s) each, 0 for an unknown bitrate.
int recordingBytes(Iterable<(int secs, int bps)> planned) => planned.fold(
  0,
  (sum, r) => sum + r.$1 * (r.$2 > 0 ? r.$2 : _usualBitrate) ~/ 8,
);

class Recordings extends ChangeNotifier {
  Recordings(this._session);
  final Session _session;
  Timer? _timer;

  /// A planned recording that will take the connection from what plays: (its title, its start), shown by the shell;
  /// [skip] keeps playing.
  final conflict = ValueNotifier<({int id, String title})?>(null);
  final Set<int> _skipped = {};

  /// How many run now.
  int running = 0;

  /// The planned and running recordings may need more room than is left ([_measure]); the page shows it.
  ({int need, int free})? tooLittleSpace;

  /// From here on the due recordings start by themselves.
  void startTimer() {
    if (_timer != null) return;
    _lookEvery(_soon);
    unawaited(check());
  }

  /// Every 20 s while a recording runs or is planned. With none the timer is only the net for one planned past
  /// [plan] and [recordNow] (both look at once), so it wakes the app every 5 min.
  static const _soon = Duration(seconds: 20), _seldom = Duration(minutes: 5);
  Duration? _every;
  void _lookEvery(Duration every) {
    if (every == _every) return;
    _every = every;
    _timer?.cancel();
    _timer = Timer.periodic(every, (_) => check());
  }

  List<RecordingInfo> list() {
    try {
      return _session.library?.recordings() ?? const [];
    } catch (_) {
      return const [];
    }
  }

  int? get _limit {
    final lib = _session.library;
    return int.tryParse(lib?.setting(key: 'account_limit') ?? '') ??
        _session.profile?.maxConnections;
  }

  /// Plans a programme's recording (lead and lag added).
  Future<void> plan(ItemInfo channel, ProgrammeInfo p) async {
    final lib = _session.library;
    if (lib == null) return;
    final start = p.start - recordingLead.inSeconds;
    await lib.scheduleRecording(
      itemKey: channel.key,
      title: p.title,
      start: start,
      stop: p.stop + recordingLag.inSeconds,
    );
    await _session.reminders?.recordingAlarm(
      DateTime.fromMillisecondsSinceEpoch(start * 1000),
      p.title,
    );
    notifyListeners();
    await check();
  }

  /// Records [channel] now, until the running programme's end plus the lag (2 h without a guide).
  Future<void> recordNow(ItemInfo channel) async {
    final lib = _session.library;
    if (lib == null) return;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final running = (await lib.nowNext(keys: [channel.key])).firstOrNull?.now;
    await lib.scheduleRecording(
      itemKey: channel.key,
      title: running?.title ?? channel.name,
      start: now,
      stop: running == null
          ? now + 7200
          : running.stop + recordingLag.inSeconds,
    );
    notifyListeners();
    await check();
  }

  void skip(int id) {
    _skipped.add(id);
    conflict.value = null;
    unawaited(_session.library?.stopRecording(id: id));
    notifyListeners();
  }

  Future<void> stop(int id) async {
    await _session.library?.stopRecording(id: id);
    notifyListeners();
  }

  /// Forgets a recording and deletes its file.
  Future<void> delete(RecordingInfo r) async {
    await _session.library?.deleteRecording(id: r.id);
    if (r.file.startsWith('content://')) {
      await PlatformBridge.deleteDocument(r.file);
    } else if (r.file.isNotEmpty) {
      final f = File(r.file);
      if (f.existsSync()) await f.delete();
    }
    notifyListeners();
  }

  /// Starts the due recordings, warns a minute ahead of a conflict, notes the ended ones.
  /// One round at a time: a second one meanwhile counted the recording just starting as not running. It looks again.
  Future<void> check() {
    _again = true;
    return _checking ??= _rounds();
  }

  Future<void>? _checking;
  bool _again = false;
  Future<void> _rounds() async {
    try {
      while (_again) {
        _again = false;
        await _check();
      }
    } finally {
      _checking = null; // at once: a call right after this begins a new round
    }
  }

  Future<void> _check() async {
    final lib = _session.library;
    if (lib == null || !canRecord) return;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final ended = running;
    final short = tooLittleSpace;
    try {
      running = await lib.checkRecordings();
    } catch (_) {}
    final all = list();
    if (_timer != null) {
      final due = all.any(
        (r) => const {'scheduled', 'recording'}.contains(r.state),
      );
      _lookEvery(due ? _soon : _seldom);
    }
    for (final r in all) {
      if (r.state != 'scheduled' || r.stop <= now || _skipped.contains(r.id)) {
        continue;
      }
      final busy = needsConnection(
        limit: _limit,
        key: r.itemKey,
        recording: all
            .where((o) => o.state == 'recording')
            .map((o) => o.itemKey),
        playing: _session.providerStream,
      );
      if (r.start > now) {
        if (busy && r.start - now <= 60) {
          conflict.value = (id: r.id, title: r.title);
        }
        continue;
      }
      // Owner decision: the recording wins.
      running++; // from here on no download may start
      if (busy) await _session.stopPlayback();
      await _session.downloads.makeRoom();
      if (conflict.value?.id == r.id) conflict.value = null;
      try {
        await _start(lib, r);
      } catch (e) {
        running--;
        debugPrint('recording ${r.id}: $e');
      }
    }
    await _session.keepRunning();
    await _measure(lib, all, now);
    if (ended != running || short != tooLittleSpace) notifyListeners();
  }

  /// Whether what is planned for the next day still fits: said when it is planned and on the page, hours before a
  /// recording would end early on a full disk. Not for Android's picked folder, whose free space nobody tells.
  Future<void> _measure(Library lib, List<RecordingInfo> all, int now) async {
    final need = recordingBytes([
      for (final r in all)
        if (const {'scheduled', 'recording'}.contains(r.state) &&
            r.stop > now &&
            r.start < now + 86400)
          (
            r.stop - (r.start > now ? r.start : now),
            lib.bitrate(key: r.itemKey).toInt(),
          ),
    ]);
    if (need == 0) return tooLittleSpace = null;
    final folder = await this.folder();
    if (folder.startsWith('content://')) return tooLittleSpace = null;
    try {
      await Directory(folder).create(recursive: true);
    } on FileSystemException {
      return tooLittleSpace =
          null; // an unplugged drive: the recording itself says so
    }
    final free = await PlatformBridge.freeBytes(folder);
    tooLittleSpace = free != null && free < need
        ? (need: need, free: free)
        : null;
  }

  Future<void> _start(Library lib, RecordingInfo r) async {
    final name = recordingFileName(
      r.title,
      DateTime.fromMillisecondsSinceEpoch(r.start * 1000),
    );
    final folder = await this.folder();
    if (folder.startsWith('content://')) {
      final doc = await PlatformBridge.createDocument(folder, name);
      await lib.startRecordingFd(id: r.id, fd: doc.fd, place: doc.uri);
    } else {
      await Directory(folder).create(recursive: true);
      await lib.startRecordingPath(id: r.id, path: '$folder/$name');
    }
  }

  /// Where recordings go: the chosen folder, else gerdTV's own.
  Future<String> folder() async {
    final dir = _session.appDir;
    final chosen = dir == null
        ? null
        : appSetting(dir: dir, key: settingRecordingsFolder);
    if (chosen != null && chosen.isNotEmpty) return chosen;
    if (Platform.isAndroid) {
      return (await getExternalStorageDirectory() ??
              await getApplicationDocumentsDirectory())
          .path;
    }
    final home = Platform.environment['HOME'] ?? '.';
    return '$home/Movies/gerdTV';
  }

  void setFolder(String folder) {
    final dir = _session.appDir;
    if (dir != null) {
      setAppSetting(dir: dir, key: settingRecordingsFolder, value: folder);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null; // a round still running sets no new one
    super.dispose();
  }
}
