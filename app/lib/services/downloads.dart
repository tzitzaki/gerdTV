// Downloads: movies, episodes and catch-up programmes kept on this device for watching without a network (core:
// downloads.rs fetches one film, library.rs keeps the list; both on this device only, never synced).
//
// Who goes first (owner decision; most accounts allow one stream): a download runs only while nothing plays from the
// provider, records or is cast, and pauses by itself when that starts ([makeRoom], called before every such start).
// The title being downloaded is the exception: it plays from its own download ([localUrl]), one connection for both.
// A finished one plays from its file and needs no connection at all ([Session.playsLocally]). A download goes by
// itself once it was watched, and a series' rule keeps the next three unwatched episodes there.
//
// Where: desktop: a folder the user can choose, else Movies/gerdTV/Downloads; phones and TVs: the app's own storage
// (deleted with the app; iOS moves it with every update, so the core notes only the file's name there). Beside a file
// lie its picture (.img) and the subtitles chosen online (.srt).
//
// Phones: Wi-Fi only unless switched off (Settings → Playback). Android keeps running through the same service as a
// recording. iOS suspends the app, so on leaving it the missing byte ranges go to the system's downloader
// ([_handOver], AppDelegate.swift), which brings them back as files the core takes in ([_takeIn]).
//
// Debugging: nothing downloads: [waitingFor] says why, and the page shows it.

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState, WidgetsBinding;
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../platform/platform_bridge.dart';
import '../src/rust/api/film.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/logos.dart';
import '../src/rust/api/pairing.dart' show PeerInfo;
import '../screens/names.dart';
import 'recordings.dart' show safeFileName;
import 'session.dart';

/// App-wide settings: the chosen folder (desktop), and '1' to download over mobile data too.
const settingDownloadsFolder = 'downloads_folder';
const settingDownloadsMobile = 'downloads_mobile';

/// Left free on the disk: a full one breaks more than the download.
const spaceToSpare = 1000000000;

/// iOS: the size of one range for the system's downloader; an interruption costs at most one.
const _segment = 64 * 1024 * 1024;

/// How many downloads iOS's downloader gets when gerdTV is left (each needs its size asked first).
const _handedOver = 5;

/// Why no download runs although some are queued.
enum DownloadWait { nothing, playing, wifi, space }

/// What may run now, in the order the reasons count.
DownloadWait downloadWait({
  required bool busy,
  required bool metered,
  required bool mobileAllowed,
  required int? freeBytes,
}) {
  if (busy) return DownloadWait.playing;
  if (metered && !mobileAllowed) return DownloadWait.wifi;
  if (freeBytes != null && freeBytes < spaceToSpare) return DownloadWait.space;
  return DownloadWait.nothing;
}

/// Has an address of its own, so it takes nothing of the provider's: a copy from a paired device, or a Mediathek film.
bool _notProviders(DownloadInfo d) => d.source.startsWith('http');

/// Goes on while the provider's connection is taken; on mobile data ([wifiOnly]) only a copy from a paired device,
/// which comes over the local network (a Mediathek film comes from the internet).
bool runsAnyway(DownloadInfo d, {required bool wifiOnly}) => wifiOnly
    ? d.source.startsWith('http://') && !d.key.startsWith('mediathek:')
    : _notProviders(d);

/// "Show S01E02.mkv", "Film (2024).mp4": the file's name; [taken] ones get a number.
String downloadFileName(
  DownloadInfo d,
  String ending,
  bool Function(String) taken,
) {
  String two(int n) => n.toString().padLeft(2, '0');
  final name = safeFileName(
    d.episode && d.series.isNotEmpty && d.number > 0
        ? '${d.series} S${two(d.season)}E${two(d.number)}'
        : d.title,
  );
  var file = '$name.$ending';
  for (var n = 2; taken(file); n++) {
    file = '$name ($n).$ending';
  }
  return file;
}

/// The finished downloads' keys, for the mark on every tile and row: those know their item but not the session (as
/// they are given their other marks one by one, through every list).
final downloadedKeys = ValueNotifier<Set<String>>(const {});

class Downloads extends ChangeNotifier {
  Downloads(this._session);
  final Session _session;
  Timer? _timer;
  AppLifecycleListener? _lifecycle;
  Future<void>? _checking;
  bool _again = false;

  /// By item key, in the list's order.
  Map<String, DownloadInfo> _all = const {};

  /// Why the queue stands still.
  DownloadWait waitingFor = DownloadWait.nothing;

  /// Free bytes where the downloads go; null while unknown.
  int? freeBytes;

  /// iOS: the system's downloader may have ranges to fetch (they outlive the app: looked after at the start too).
  bool _handed = !kIsWeb && Platform.isIOS;

  /// Series whose rule was filled in this run (again after each sync and each watched episode).
  int? _filledAt;

  Iterable<DownloadInfo> get all => _all.values;
  DownloadInfo? of(String key) => _all[key];
  bool isDone(String key) => _all[key]?.state == 'done';
  bool get running => _running != null;
  DownloadInfo? get _running =>
      _all.values.where((d) => d.state == 'running').firstOrNull;

  List<DownloadRule> get rules {
    try {
      return _session.library?.downloadRules() ?? const [];
    } catch (_) {
      return const [];
    }
  }

  bool keeps(String seriesKey) => rules.any((r) => r.seriesKey == seriesKey);

  /// Starts with the open profile (its database holds the list).
  void start() {
    _every = null;
    _pace();
    if (!kIsWeb && Platform.isIOS) {
      _lifecycle ??= AppLifecycleListener(
        onHide: () => unawaited(_handOver()),
        onShow: () => unawaited(check()),
      );
    }
    _filledAt = null;
    unawaited(check());
  }

  /// Looks every 3 s only while a download moves; else every 20 s, like the recordings, so an idle app sleeps.
  void _pace() {
    final every = Duration(seconds: running || _handed ? 3 : 20);
    if (every == _every) return;
    _every = every;
    _timer?.cancel();
    _timer = Timer.periodic(every, (_) => check());
  }

  Duration? _every;

  void _read() {
    try {
      final list = _session.library?.downloads() ?? const <DownloadInfo>[];
      _all = {for (final d in list) d.key: d};
    } catch (_) {
      _all = const {};
    }
    _mark();
  }

  void _mark() {
    final done = {
      for (final d in _all.values)
        if (d.state == 'done') d.key,
    };
    if (!setEquals(done, downloadedKeys.value)) downloadedKeys.value = done;
  }

  // ---- the list ----

  /// Puts titles on the list and starts at once when nothing is in the way.
  Future<void> add(Iterable<DownloadInfo> wanted) async {
    final lib = _session.library;
    if (lib == null) return;
    for (final d in wanted) {
      if (!isDone(d.key)) await lib.addDownload(d: d);
    }
    await check();
  }

  /// A movie, or an episode by its page's entry.
  static DownloadInfo movie(ItemInfo item, {String plot = ''}) => DownloadInfo(
    key: item.key,
    episode: false,
    title: item.label,
    logo: item.logo,
    plot: plot,
  );

  static DownloadInfo episode(EpisodeInfo e, {required String series}) =>
      DownloadInfo(
        key: e.item.key,
        episode: true,
        seriesKey: e.item.category,
        series: series,
        season: e.season,
        number: e.number,
        title: e.title.isNotEmpty ? e.title : e.item.label,
        logo: e.still.isNotEmpty ? e.still : e.item.logo,
        plot: e.plot,
      );

  /// A past programme of a channel's archive, under the key it plays with ([Session.catchupItem]).
  static DownloadInfo catchup(ItemInfo channel, ProgrammeInfo p) {
    final item = Session.catchupItem(channel, p);
    return DownloadInfo(
      key: item.key,
      episode: false,
      title: item.name,
      logo: item.logo,
      plot: p.desc,
      source: 'until:${p.stop}',
    );
  }

  /// Keeps the next unwatched episodes of a series here, or no longer (what is there stays).
  Future<void> keep(String seriesKey, String series, bool on) async {
    await _session.library?.setDownloadRule(
      seriesKey: seriesKey,
      series: series,
      on_: on,
    );
    _filledAt = null;
    notifyListeners();
    await check();
  }

  Future<void> pause(String key) => _set(key, 'paused');
  Future<void> resume(String key) => _set(key, 'queued');

  Future<void> _set(String key, String state) async {
    if (_handed) await _cancelHandedOver();
    await _session.library?.setDownload(
      key: key,
      state: state,
      message: '',
      bytes: 0,
    );
    await check();
  }

  Future<void> delete(String key) async {
    if (_handed) await _cancelHandedOver();
    if (_session.nowPlaying.value?.key == key && _session.playsDownload) {
      await _session.stopPlayback();
    }
    if (_all[key] case final d?) _shared.remove(await pathOf(d))?.dispose();
    await _session.library?.deleteDownload(
      key: key,
      folder: await folder(),
      byUser: true,
    );
    await check();
  }

  // ---- playing ----

  /// The item as the player takes it, also when the provider no longer has it.
  static ItemInfo item(DownloadInfo d) => ItemInfo(
    key: d.key,
    kind: d.episode ? ItemKind.episode : ItemKind.movie,
    name: d.title,
    category: d.seriesKey,
    logo: d.logo,
    archiveDays: 0,
    group: d.series,
  );

  /// What plays [key] on this device: its finished file, or its download's own address while that runs (it is started
  /// for it); null: play it from the provider. Subtitles kept with it come along.
  Future<({String url, String? subtitles})?> localUrl(String key) async {
    final lib = _session.library;
    final d = _all[key];
    if (lib == null || d == null) return null;
    final path = await pathOf(d);
    final srt = File('$path.srt');
    final subtitles = srt.existsSync() ? srt.path : null;
    if (d.state == 'done') {
      return File(path).existsSync() ? (url: path, subtitles: subtitles) : null;
    }
    // Paused by the user, or not begun: from the provider as always.
    if (d.file.isEmpty || !const {'queued', 'running'}.contains(d.state)) {
      return null;
    }
    try {
      _handing++;
      if (_handed) await _cancelHandedOver();
      final url = await _inTurn(() async {
        _read(); // as it is now: it may have been paused meanwhile
        final now = _all[key];
        if (now?.state == 'done') return path; // just finished
        if (now == null || _tooBig(now)) return null;
        if (!const {'queued', 'running'}.contains(now.state)) return null;
        if (now.state != 'running') {
          await lib.startDownload(key: key, path: path, file: d.file);
        }
        return lib.playDownload(key: key);
      });
      _read();
      notifyListeners();
      return url == null ? null : (url: url, subtitles: subtitles);
    } catch (e) {
      debugPrint('download: can\'t play it early: $e');
      return null;
    }
  }

  /// Lets go of the provider's connection, before anything else needs it.
  Future<void> makeRoom() async {
    _handing++;
    if (_handed) await _cancelHandedOver();
    await _inTurn(() async {
      _read(); // as it is in the core now
      final now = _running;
      if (now == null || _notProviders(now)) return;
      try {
        await _session.library?.pauseDownload();
      } catch (e) {
        debugPrint('download pause: $e');
      }
      _read();
      notifyListeners();
    });
  }

  /// Keeps a subtitle chosen online with [key]'s download.
  Future<void> keepSubtitles(String key, String file) async {
    final d = _all[key];
    if (d == null || d.file.isEmpty) return;
    try {
      await File(file).copy('${await pathOf(d)}.srt');
    } catch (e) {
      debugPrint('download subtitles: $e');
    }
  }

  // ---- where ----

  /// Where downloads go.
  Future<String> folder() async {
    final chosen = chosenFolder;
    if (chosen != null) return chosen;
    final Directory base;
    if (!kIsWeb && Platform.isAndroid) {
      base =
          await getExternalStorageDirectory() ??
          await getApplicationSupportDirectory();
    } else if (!kIsWeb && Platform.isIOS) {
      base = await getApplicationSupportDirectory();
    } else {
      base = Directory('${Platform.environment['HOME'] ?? '.'}/Movies/gerdTV');
    }
    return '${base.path}/Downloads';
  }

  String? get chosenFolder {
    final dir = _session.appDir;
    final chosen = dir == null
        ? null
        : appSetting(dir: dir, key: settingDownloadsFolder);
    return chosen == null || chosen.isEmpty ? null : chosen;
  }

  /// New downloads go there; the others stay where they are.
  void setFolder(String folder) {
    final dir = _session.appDir;
    if (dir == null) return;
    setAppSetting(dir: dir, key: settingDownloadsFolder, value: folder);
    notifyListeners();
    unawaited(check());
  }

  bool get mobileAllowed {
    final dir = _session.appDir;
    return dir != null &&
        appSetting(dir: dir, key: settingDownloadsMobile) == '1';
  }

  void setMobileAllowed(bool on) {
    final dir = _session.appDir;
    if (dir == null) return;
    setAppSetting(dir: dir, key: settingDownloadsMobile, value: on ? '1' : '');
    notifyListeners();
    unawaited(check());
  }

  /// The file of [d]: a path as noted, or a name in the app's own folder.
  Future<String> pathOf(DownloadInfo d) async =>
      d.file.startsWith('/') ? d.file : '${await folder()}/${d.file}';

  // ---- the scheduler ----

  /// Looks after everything: what ended, what was watched, the rules, and what may run now. One at a time; a call
  /// meanwhile makes it look once more and waits for that.
  Future<void> check() {
    _again = true;
    return _checking ??= _rounds();
  }

  Future<void> _rounds() async {
    while (_again) {
      _again = false;
      try {
        await _check();
      } catch (e) {
        debugPrint('downloads: $e');
      }
    }
    _checking = null; // at once: a call right after this begins a new round
    if (_every != null) _pace(); // started, and not ended meanwhile
  }

  /// Everything that takes or frees the provider's connection for a download, one after the other: a start asks the
  /// provider for a moment, and whoever needs the connection meanwhile ([makeRoom]) has to find it running.
  Future<void> _turn = Future.value();
  Future<T> _inTurn<T>(Future<T> Function() step) {
    final mine = _turn.then((_) => step());
    _turn = mine.then<void>((_) {}, onError: (Object _) {});
    return mine;
  }

  Future<void> _check() async {
    final lib = _session.library;
    if (lib == null) {
      _all = const {};
      _mark();
      return;
    }
    final before = _all;
    _read();
    if (_all.isEmpty && rules.isEmpty) {
      waitingFor = DownloadWait.nothing;
      if (_handed) await _cancelHandedOver(); // another profile's, or deleted
      if (before.isNotEmpty) {
        await _session.keepRunning(); // the last one went: Android lets go
        notifyListeners();
      }
      return;
    }
    final dir = await folder();
    await Directory(dir).create(recursive: true);
    // In front again (or started): the core goes on itself, which the page can show; behind, the system does.
    if (_handed) await (_inFront ? _cancelHandedOver() : _takeIn(dir));
    final active = await lib.checkDownload(folder: dir);
    for (final key in await lib.watchedDownloads()) {
      // Not from under the player: it goes once something else plays, or at Stop.
      if (_session.nowPlaying.value?.key == key) continue;
      await lib.deleteDownload(key: key, folder: dir, byUser: false);
    }
    // The rules' next episodes: after each sync, and when an episode's mark changed.
    final now = Object.hash(_session.generation, _session.watched.length);
    if (_filledAt != now && !_session.syncing) {
      _filledAt = now;
      if (rules.isNotEmpty) await lib.fillDownloadRules();
    }
    freeBytes = await PlatformBridge.freeBytes(dir);
    _read();
    await _run(lib, active, dir);
    _read();
    await _session.keepRunning();
    notifyListeners();
  }

  /// Something else has the provider's connection, or is about to take it.
  bool get _busy =>
      _session.providerBusy || _session.recordings.running > 0 || _handed;

  Future<void> _run(Library lib, String? active, String dir) async {
    // A title that plays from its own download takes no connection of its own.
    final playing = _session.nowPlaying.value?.key;
    final metered = await PlatformBridge.metered();
    waitingFor = downloadWait(
      busy: _busy,
      metered: metered,
      mobileAllowed: mobileAllowed,
      freeBytes: freeBytes,
    );
    bool exempt(DownloadInfo d) =>
        runsAnyway(d, wifiOnly: metered && !mobileAllowed);
    if (active != null) {
      final d = _all[active];
      // Known only now: more than the disk holds.
      if (d != null && _tooBig(d)) waitingFor = DownloadWait.space;
      final goesOn = switch (waitingFor) {
        DownloadWait.nothing => true,
        // Its own playback ends with it, so that goes on, too, until the disk is really full.
        _ when playing == active => true,
        DownloadWait.space => false,
        _ => d != null && exempt(d),
      };
      if (goesOn) return;
      await _inTurn(() async {
        _read();
        // Not one that began to play meanwhile.
        if (_running?.key == active &&
            _session.nowPlaying.value?.key != active) {
          await lib.pauseDownload();
        }
      });
      return;
    }
    if (_handingOver || waitingFor == DownloadWait.space) return;
    var tooBig = false;
    for (final d in _all.values) {
      if (d.state != 'queued') continue;
      if (waitingFor != DownloadWait.nothing && !exempt(d)) continue;
      if (_tooBig(d)) {
        tooBig = true; // a smaller one may fit
        continue;
      }
      if (await _begin(lib, d, dir)) return;
    }
    if (tooBig && waitingFor == DownloadWait.nothing) {
      waitingFor = DownloadWait.space;
    }
  }

  /// More is missing than the disk holds.
  bool _tooBig(DownloadInfo d) => switch (freeBytes) {
    final free? => d.size - d.bytes > free - spaceToSpare,
    null => false,
  };

  /// Starts [d]; false when it couldn't (the core noted why) and the next one may.
  /// [toHandOver]: iOS leaves the app, only the size is asked; it tells whether that was overtaken.
  Future<bool> _begin(
    Library lib,
    DownloadInfo d,
    String dir, {
    bool Function()? toHandOver,
  }) async {
    try {
      final file = await _fileOf(lib, d, dir);
      final path = file.startsWith('/') ? file : '$dir/$file';
      final started = await _inTurn(() async {
        // Playback, a recording or its own download's playback may have begun meanwhile, or the user paused it.
        _read();
        if (_running != null || _all[d.key]?.state != 'queued') return false;
        if (_busy && !_notProviders(d)) return false;
        if (toHandOver == null ? _handingOver || _handed : toHandOver()) {
          return false;
        }
        await lib.startDownload(key: d.key, path: path, file: file);
        // Only its size was wanted, which the core noted: let go again in the same turn.
        if (toHandOver != null) await lib.pauseDownload();
        return true;
      });
      if (!started) return false;
      unawaited(_keepPicture(d, path));
      return true;
    } catch (e) {
      // Usually no network: it stays queued and is tried again at the next look.
      debugPrint('download ${d.key}: $e');
      return false;
    }
  }

  /// The name (on desktop the path) a download has or gets.
  Future<String> _fileOf(Library lib, DownloadInfo d, String dir) async {
    if (d.file.isNotEmpty) return d.file;
    final source = await lib.downloadSource(key: d.key);
    final used = {for (final o in _all.values) o.file.split('/').last};
    final name = downloadFileName(
      d,
      source.ending,
      (n) => used.contains(n) || File('$dir/$n').existsSync(),
    );
    // Desktop: the whole path, as the folder can be changed; phones: the name, as the app's folder moves.
    return isDesktop ? '$dir/$name' : name;
  }

  /// The picture beside the file: the pictures' cache drops old ones.
  Future<void> _keepPicture(DownloadInfo d, String path) async {
    if (d.logo.isEmpty || File('$path.img').existsSync()) return;
    try {
      final file = await logoFile(url: d.logo);
      if (file != null) await File(file).copy('$path.img');
    } catch (e) {
      debugPrint('download picture: $e');
    }
  }

  // ---- iOS in the background ----

  /// Leaving the app: the system's downloader gets what is missing of the next few. Their sizes are asked first (each
  /// started and stopped again), within the seconds iOS gives an app that is left.
  Future<void> _handOver() async {
    final lib = _session.library;
    if (lib == null || _handed || _handingOver || _busy) return;
    if (waitingFor != DownloadWait.nothing) return;
    final next = [
      for (final d in _all.values)
        if (const {'queued', 'running'}.contains(d.state)) d,
    ].take(_handedOver).toList();
    if (next.isEmpty) return;
    final mine = ++_handing;
    // Back in front, or something else needs the connection: nothing is handed over.
    bool overtaken() => mine != _handing || _inFront || _busy;
    _handingOver = true;
    await PlatformBridge.downloadTime(true);
    try {
      final dir = await folder();
      // The core's own stops with the app.
      await _inTurn(() async {
        if (!overtaken()) await lib.pauseDownload();
      });
      _read();
      final ranges = <Map<String, Object>>[];
      for (final d in next) {
        if (overtaken()) return;
        if (!await _begin(lib, d, dir, toHandOver: overtaken)) continue;
        _read();
        final file = _all[d.key]?.file ?? '';
        final url = (await lib.downloadSource(key: d.key)).url;
        for (final r in await downloadGaps(
          path: '$dir/$file',
          most: _segment,
        )) {
          ranges.add({'url': url, 'file': file, 'from': r.from, 'to': r.to});
        }
      }
      if (ranges.isEmpty || overtaken()) return;
      _handed = true;
      await PlatformBridge.fetchRanges(
        ranges: ranges,
        userAgent: _session.profile?.userAgent ?? '',
        mobile: mobileAllowed,
      );
    } catch (e) {
      debugPrint('downloads in the background: $e');
    } finally {
      _handingOver = false;
      await PlatformBridge.downloadTime(false);
      if (_inFront) unawaited(check()); // back already: the core goes on
    }
  }

  /// Raised by whatever overtakes a hand-over; one is being prepared.
  int _handing = 0;
  bool _handingOver = false;

  static bool get _inFront => !const {
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.detached,
  }.contains(WidgetsBinding.instance.lifecycleState);

  /// What the system's downloader brought: files named `<file>.<from>.segment` in [dir]. Its work is over once it has
  /// nothing left to fetch; then the core goes on.
  Future<void> _takeIn(String dir) async {
    final left = await PlatformBridge.rangesLeft();
    await for (final f in Directory(dir).list()) {
      final m = RegExp(r'^(.*)\.(\d+)\.segment$')
          .firstMatch(f.path.split('/').last);
      if (m == null) continue;
      try {
        await absorbDownload(
          path: '$dir/${m[1]}',
          segment: f.path,
          from: int.parse(m[2]!),
        );
      } catch (e) {
        debugPrint('download range: $e'); // fetched again by the core
      }
    }
    if (left == 0) _handed = false;
  }

  Future<void> _cancelHandedOver() async {
    await PlatformBridge.cancelRanges();
    _handed = false;
    await _takeIn(await folder());
  }

  // ---- between devices ----

  /// What this device offers, by file: each is served until gerdTV ends.
  final _shared = <String, SharedFilm>{};

  /// Offers a finished download to [device], which fetches it over the local network ([RemoteTarget] "take").
  Future<void> copyTo(PeerInfo device, DownloadInfo d) async {
    final path = await pathOf(d);
    final shared = _shared[path] ??= await shareFilm(path: path);
    await _session.devices.remote(device, {
      'c': 'take',
      'url': shared.url(),
      'item': {
        'key': d.key,
        'episode': d.episode,
        'seriesKey': d.seriesKey,
        'series': d.series,
        'season': d.season,
        'number': d.number,
        'title': d.title,
        'logo': d.logo,
        'plot': d.plot,
      },
    });
  }

  /// A paired device offers a download (its command arrived over the sealed pairing channel).
  Future<void> take(Map<String, Object?> m) async {
    final url = m['url'], i = m['item'];
    if (url is! String || !url.startsWith('http://') || i is! Map) return;
    String s(String k) => i[k] is String ? i[k] as String : '';
    int n(String k) => i[k] is int ? i[k] as int : 0;
    if (s('key').isEmpty) return;
    await add([
      DownloadInfo(
        key: s('key'),
        episode: i['episode'] == true,
        seriesKey: s('seriesKey'),
        series: s('series'),
        season: n('season'),
        number: n('number'),
        title: s('title'),
        logo: s('logo'),
        plot: s('plot'),
        source: url,
      ),
    ]);
  }

  @override
  void dispose() {
    _every = null; // a check still running must not start it again
    _timer?.cancel();
    _lifecycle?.dispose();
    for (final s in _shared.values) {
      s.dispose();
    }
    super.dispose();
  }
}
