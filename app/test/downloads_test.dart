// Owns: downloads (services/downloads.dart, screens/downloads_screen.dart): who may run, when one gives way to
// playback and goes on, what plays from this device, the watched ones leaving, a file's name, the page with its
// buttons, and the offline bar (services/online.dart). The files and the list themselves: core downloads.rs, library.rs.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/downloads_screen.dart';
import 'package:gerdtv/screens/offline_bar.dart';
import 'package:gerdtv/services/downloads.dart';
import 'package:gerdtv/services/online.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

ItemInfo _movie(String key) => ItemInfo(
  key: key,
  kind: ItemKind.movie,
  name: key,
  category: '',
  logo: '',
  archiveDays: 0,
  group: '',
);

DownloadInfo _d(
  String key, {
  String state = 'queued',
  String source = '',
  String file = '',
  int bytes = 0,
  int size = 0,
  String series = '',
  int number = 0,
}) => DownloadInfo(
  key: key,
  episode: series.isNotEmpty,
  seriesKey: series.isEmpty ? '' : 'series:1',
  series: series,
  season: 1,
  number: number,
  title: 'Title $key',
  logo: '',
  source: source,
  state: state,
  file: file,
  bytes: bytes,
  size: size,
);

/// The core's list, kept in memory: one runs at a time, as there.
class _Library extends Fake implements Library {
  final list = <String, DownloadInfo>{};
  final log = <String>[];
  final rules = <DownloadRule>[];
  List<String> watched = [];

  /// Held back: the provider hasn't answered a start yet.
  Completer<void>? answer;

  void put(DownloadInfo d) => list[d.key] = d;
  void _state(String key, String state) {
    final d = list[key]!;
    put(
      DownloadInfo(
        key: key,
        episode: d.episode,
        seriesKey: d.seriesKey,
        series: d.series,
        season: d.season,
        number: d.number,
        title: d.title,
        logo: d.logo,
        source: d.source,
        state: state,
        file: d.file,
        bytes: d.bytes,
        size: d.size,
      ),
    );
  }

  String? get _running =>
      list.values.where((d) => d.state == 'running').firstOrNull?.key;

  @override
  List<String> watchedKeys() => const [];
  @override
  List<DownloadInfo> downloads() => list.values.toList();
  @override
  List<DownloadRule> downloadRules() => rules;
  @override
  Future<void> fillDownloadRules() async => log.add('fill');
  @override
  Future<void> addDownload({required DownloadInfo d}) async => put(d);
  @override
  Future<DownloadSource> downloadSource({required String key}) async =>
      const DownloadSource(url: 'http://example.invalid/1.mkv', ending: 'mkv');
  @override
  Future<String?> checkDownload({required String folder}) async => _running;
  @override
  Future<List<String>> watchedDownloads() async => watched;
  @override
  Future<void> startDownload({
    required String key,
    required String path,
    required String file,
  }) async {
    if (_running case final r?) _state(r, 'queued');
    log.add('start $key');
    await answer?.future;
    _state(key, 'running');
  }

  @override
  Future<void> pauseDownload() async {
    if (_running case final r?) {
      log.add('pause $r');
      _state(r, 'queued');
    }
  }

  @override
  Future<void> setDownload({
    required String key,
    required String state,
    required String message,
    required int bytes,
  }) async => _state(key, state);
  @override
  Future<void> deleteDownload({
    required String key,
    required String folder,
    required bool byUser,
  }) async {
    log.add('delete $key${byUser ? '' : ' (watched)'}');
    list.remove(key);
  }

  @override
  Future<String?> playDownload({required String key}) async =>
      'http://127.0.0.1:1/$key';
  @override
  Future<void> setDownloadRule({
    required String seriesKey,
    required String series,
    required bool on_,
  }) async {
    rules.removeWhere((r) => r.seriesKey == seriesKey);
    if (on_) rules.add(DownloadRule(seriesKey: seriesKey, series: series));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final core = useFakeCore();

  test('what a download waits for, the first reason first', () {
    for (final (busy, metered, allowed, free, want) in [
      (true, true, false, 0, DownloadWait.playing),
      (false, true, false, 0, DownloadWait.wifi),
      (false, true, true, spaceToSpare - 1, DownloadWait.space),
      (false, true, true, spaceToSpare, DownloadWait.nothing),
      (false, false, false, null, DownloadWait.nothing),
    ]) {
      expect(
        downloadWait(
          busy: busy,
          metered: metered,
          mobileAllowed: allowed,
          freeBytes: free,
        ),
        want,
      );
    }
  });

  test('file names: an episode by its number, refused characters, doubles', () {
    final taken = {'Title a.mkv', 'Title a (2).mkv'};
    for (final (d, want) in [
      (_d('b'), 'Title b.mkv'),
      (_d('a'), 'Title a (3).mkv'),
      (
        _d('e', series: 'Who? Me: a show', number: 3),
        'Who  Me  a show S01E03.mkv',
      ),
    ]) {
      expect(downloadFileName(d, 'mkv', taken.contains), want);
    }
    // 255 bytes is what most file systems take, and .srt and the like come on top.
    final long = DownloadInfo(
      key: 'l',
      episode: false,
      title: 'ä' * 300,
      logo: '',
    );
    final name = downloadFileName(long, 'mkv', (_) => false);
    expect(Uri.encodeComponent(name).length ~/ 3, lessThan(200));
  });

  test("the film cache's budget: the setting, at most a quarter free", () {
    const gb = 1000000000;
    expect(filmCacheBudget(4, 100 * gb), 4 * gb);
    expect(filmCacheBudget(4, 8 * gb), 2 * gb);
    expect(filmCacheBudget(4, null), gb);
  });

  test("the provider's address, for asking whether it is there", () {
    expect(providerAddress('http://example.invalid:8080'), (
      host: 'example.invalid',
      port: 8080,
    ));
    expect(providerAddress('https://example.invalid/x')?.port, 443);
    expect(providerAddress(''), isNull);
  });

  group('one connection', () {
    late Directory dir;
    late _Library lib;
    late Session session;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('gerdtv-downloads');
      core.appSettings[settingDownloadsFolder] = dir.path;
      lib = _Library();
      session = Session(appDir: '/nonexistent')..library = lib;
    });
    tearDown(() {
      session.dispose();
      dir.deleteSync(recursive: true);
      core.appSettings.remove(settingDownloadsFolder);
    });

    test('a download gives way to playback and goes on after it', () async {
      final d = session.downloads;
      await d.add([_d('movie:1')]);
      expect(d.of('movie:1')?.state, 'running');

      session.nowPlaying.value = _movie('movie:9');
      await d.makeRoom();
      expect(lib.log, ['start movie:1', 'pause movie:1']);
      await d.check();
      expect(d.waitingFor, DownloadWait.playing);
      expect(d.running, isFalse);

      // Free TV comes from elsewhere: the provider's line is free.
      session.nowPlaying.value = _movie('free:1');
      await d.check();
      expect(d.of('movie:1')?.state, 'running');
    });

    test('playback that begins while a download starts ends it', () async {
      lib.answer = Completer();
      final added = session.downloads.add([_d('movie:1')]);
      while (lib.log.isEmpty) {
        await pumpEventQueue();
      }
      session.nowPlaying.value = _movie('movie:9');
      final room = session.downloads.makeRoom();
      lib.answer!.complete();
      await room;
      expect(lib.log, ['start movie:1', 'pause movie:1']);
      await added;
      expect(session.downloads.running, isFalse);
    });

    test('a copy from another device needs no line of the provider', () async {
      session.nowPlaying.value = _movie('movie:9');
      await session.downloads.add([
        _d('movie:1'),
        _d('movie:2', source: 'http://192.0.2.1:1/x'),
      ]);
      expect(lib.log, ['start movie:2']);
      await session.downloads.makeRoom();
      expect(lib.log, ['start movie:2']);
      // Nor does a Mediathek film; but it comes from the internet, so mobile data stops it all the same.
      final film = _d(
        'mediathek:ard:video:1',
        source: 'https://cdn.example.invalid/1.mp4',
      );
      for (final (d, wifiOnly, want) in [
        (_d('movie:1'), false, false),
        (_d('movie:2', source: 'http://192.0.2.1:1/x'), true, true),
        (film, false, true),
        (film, true, false),
      ]) {
        expect(runsAnyway(d, wifiOnly: wifiOnly), want, reason: d.key);
      }
    });

    test('a finished one plays from its file, the running one from itself, '
        'a paused one from the provider', () async {
      final film = File('${dir.path}/a.mkv')..writeAsStringSync('x');
      File('${film.path}.srt').writeAsStringSync('x');
      lib
        ..put(_d('movie:1', state: 'done', file: film.path))
        ..put(_d('movie:2', state: 'running', file: '${dir.path}/b.mkv'))
        ..put(_d('movie:3', state: 'paused', file: '${dir.path}/c.mkv'));
      final d = session.downloads;
      await d.check();
      expect(await d.localUrl('movie:1'), (
        url: film.path,
        subtitles: '${film.path}.srt',
      ));
      expect(
        (await d.localUrl('movie:2'))?.url,
        startsWith('http://127.0.0.1'),
      );
      expect(await d.localUrl('movie:3'), isNull);
      expect(await d.localUrl('movie:4'), isNull);
    });

    test('a watched one goes, but not from under the player', () async {
      lib
        ..put(_d('movie:1', state: 'done', file: '${dir.path}/a.mkv'))
        ..watched = ['movie:1'];
      session.nowPlaying.value = _movie('movie:1');
      await session.downloads.check();
      expect(lib.log, isEmpty);
      session.nowPlaying.value = null;
      await session.downloads.check();
      expect(lib.log, ['delete movie:1 (watched)']);
      expect(downloadedKeys.value, isEmpty);
    });
  });

  Widget app(Widget home) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  );

  testWidgets('the page: what waits, runs, failed and is there', (
    tester,
  ) async {
    final lib = _Library()
      ..put(_d('movie:1', state: 'running', bytes: 500, size: 1000))
      ..put(_d('movie:2', state: 'refused'))
      ..put(_d('episode:3', state: 'done', series: 'Show', number: 2))
      ..rules.add(const DownloadRule(seriesKey: 'series:1', series: 'Show'));
    final session = Session(appDir: '/nonexistent')..library = lib;
    addTearDown(session.dispose);
    core.appSettings[settingDownloadsFolder] = Directory.systemTemp.path;
    addTearDown(() => core.appSettings.remove(settingDownloadsFolder));
    await tester.runAsync(session.downloads.check);
    await tester.pumpWidget(app(DownloadsScreen(session: session)));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      0.5,
    );
    expect(find.text('Show · S1 E2 · Title episode:3'), findsOneWidget);
    expect(find.byKey(const Key('download.toggle.movie:1')), findsOneWidget);
    expect(find.byKey(const Key('download.toggle.movie:2')), findsOneWidget);
    expect(find.byKey(const Key('downloads.rule.series:1')), findsOneWidget);

    // A finished one is asked for before it is deleted.
    await tester.tap(find.byKey(const Key('download.delete.episode:3')));
    await tester.pump();
    expect(lib.list, contains('episode:3'));
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('download.deleteConfirm')));
      await tester.pump();
    });
    await tester.pumpAndSettle();
    expect(lib.list, isNot(contains('episode:3')));
  });

  testWidgets('the offline bar comes and goes by itself, with the way to the '
      'downloads', (tester) async {
    final lib = _Library()..put(_d('movie:1', state: 'done'));
    final session = Session(appDir: '/nonexistent')..library = lib;
    session.profile = const ProfileInfo(
      id: 'p',
      name: 'p',
      source: SourceKind.xtream,
      server: 'http://example.invalid',
      userAgent: '',
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(app(Scaffold(body: OfflineBar(session: session))));
    expect(find.byKey(const Key('offline.bar')), findsNothing);
    var there = false;
    session.online.reaches = (_) async => there;
    final asked = session.online.check();
    await tester.pump(const Duration(seconds: 3)); // it asks twice
    await asked;
    await tester.pump();
    expect(find.byKey(const Key('offline.bar')), findsOneWidget);
    there = true;
    await tester.pump(const Duration(seconds: 30));
    await tester.pump();
    expect(find.byKey(const Key('offline.bar')), findsNothing);
  });
}
