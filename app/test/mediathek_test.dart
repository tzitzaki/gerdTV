// The Mediathek as a catalogue (new file: nothing owned the broadcasters' catalogue page, its titles' page or what the
// user keeps of them; the search page is in search_all_test.dart): the rows with the user's own first, a page per
// chip, a saved search as a row, a failure with Retry; a series' page with Play, Follow and My list; "last day".

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/l10n/gen/app_localizations_en.dart';
import 'package:gerdtv/screens/mediathek_screen.dart';
import 'package:gerdtv/screens/mediathek_search.dart';
import 'package:gerdtv/screens/mediathek_show.dart';
import 'package:gerdtv/services/mediathek.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/mediathek.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart' show PmResume;
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';
import 'support/memory_secrets.dart';

MtShow _show(
  String id,
  String title, {
  bool series = false,
  int? until,
  int? season,
  int? episode,
  String partOf = '',
  String url = '',
}) => MtShow(
  key: 'mediathek:ard:${series ? 'series' : 'video'}:$id',
  series: series,
  title: title,
  subtitle: '',
  description: '',
  channel: 'WDR',
  image: '',
  poster: '',
  duration: 2700,
  availableUntil: until,
  season: season,
  episode: episode,
  url: url,
  partOf: partOf,
);

class _Library extends Fake implements Library {
  final kept = <MtList, List<MtKept>>{};
  final told = <String>[], searches = <String>[], listed = <String>[];

  /// What was kept, listed and followed, in order.
  final log = <String>[];

  @override
  Future<List<MtKept>> mtKept({required MtList list}) async =>
      kept[list] ?? const [];
  MtShow? next;
  @override
  Future<MtShow?> mtNext({required String key}) async => next;
  @override
  Future<void> mtKeep({required MtShow tile}) async => log.add('keep');
  @override
  List<String> mtSearches() => searches;
  @override
  List<String> seriesFollows() => told;
  @override
  bool follows({required FollowKind kind, required String name}) =>
      searches.contains(name);
  @override
  Future<void> setFollowed({
    required FollowKind kind,
    required String name,
    required bool on_,
  }) async {
    log.add('${kind.name} $on_');
    if (kind == FollowKind.search) searches.add(name);
  }

  @override
  Future<List<NewEpisodes>> checkFollows() async {
    log.add('check');
    return const [];
  }

  @override
  List<String> watchlistKeys() => listed;
  @override
  Future<void> setWatchlist({
    required String key,
    required bool listed,
  }) async => log.add('list');
  @override
  Future<void> fetchShows() async {}
  @override
  List<PmResume> resumes() => const [];
  @override
  List<String> watchedKeys() => const [];
  @override
  List<String> favouriteKeys() => const [];
}

void main() {
  final core = useFakeCore();
  late _Library lib;
  late Session session;

  Future<void> pump(WidgetTester tester, Widget Function(Session) page) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    lib = _Library();
    session = Session(secrets: MemorySecrets(), appDir: '/nonexistent')
      ..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(body: page(session)),
      ),
    );
  }

  testWidgets('the rows: the own ones first, a page per chip, a saved search', (
    tester,
  ) async {
    core
      ..mtRows = {
        MtPage.home: [
          MtRow(title: 'Highlights', shows: [_show('1', 'Krimi am See')]),
        ],
        MtPage.kids: [
          MtRow(title: 'Neu', shows: [_show('2', 'Die Maus')]),
        ],
      }
      ..mtFound = [_show('3', 'Gefundenes')]
      ..films = [];
    final query = TextEditingController();
    addTearDown(query.dispose);
    await pump(tester, (s) {
      lib
        ..searches.add('Tatort')
        ..kept[MtList.started] = [
          MtKept(tile: _show('9', 'Angefangen'), position: 600, duration: 2700),
        ];
      return MediathekScreen(session: s, query: query);
    });
    await tester.pumpAndSettle();
    double y(Finder f) => tester.getTopLeft(f).dy;
    final started = find.byKey(const Key('mediathek.row.started'));
    final search = find.byKey(const Key('mediathek.search.Tatort'));
    expect(y(started), lessThan(y(search)));
    expect(y(search), lessThan(y(find.text('Highlights'))));
    expect(find.text('Gefundenes'), findsOneWidget);

    await tester.tap(find.byKey(const Key('mediathek.page.kids')));
    await tester.pumpAndSettle();
    expect(find.text('Highlights'), findsNothing);
    expect(started, findsNothing, reason: "the user's rows are Home's");
    expect(find.text('Neu'), findsOneWidget);

    // Down: the reason and Retry.
    core.mediathekDown = true;
    addTearDown(() => core.mediathekDown = false);
    await tester.tap(find.byKey(const Key('mediathek.page.films')));
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 503'), findsOneWidget);
    core.mediathekDown = false;
    await tester.tap(find.byKey(const Key('empty.action')));
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 503'), findsNothing);

    // The field searches in place, and the search keeps as a row; Clear brings the page back.
    final field = find.byKey(const Key('mediathek.field'));
    await tester.enterText(field, 'See');
    await tester.pumpAndSettle(const Duration(milliseconds: 500));
    expect(find.byType(MediathekResults), findsOneWidget);
    expect(find.text('Gefundenes'), findsOneWidget);
    await tester.tap(find.byKey(const Key('mediathek.saveSearch')));
    await tester.pumpAndSettle();
    expect(lib.searches, contains('See'));
    await tester.tap(find.byKey(const Key('search.clear')));
    await tester.pumpAndSettle();
    expect(find.byType(MediathekResults), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets("a series' page: goes on in order, follows, keeps on My list", (
    tester,
  ) async {
    final series = _show('s', 'Die Reihe', series: true);
    core.mtSeriesPage = MtSeries(
      tile: series,
      seasons: [
        MtSeason(
          title: 'Staffel 1',
          episodes: [
            _show('e1', 'Anfang', season: 1, episode: 1),
            _show('e2', 'Weiter', season: 1, episode: 2),
          ],
        ),
        MtSeason(
          title: 'Staffel 2',
          episodes: [_show('e3', 'Neuland', season: 2, episode: 1)],
        ),
      ],
    );
    await pump(tester, (s) => MediathekShowScreen(session: s, show: series));
    await tester.pumpAndSettle();
    expect(find.text('Play S1 E1'), findsOneWidget);
    expect(find.text('E2 · Weiter'), findsOneWidget);
    await tester.tap(find.byKey(const Key('season.1')));
    await tester.pumpAndSettle();
    expect(find.text('E1 · Neuland'), findsOneWidget);
    // What the tile shows is kept before the title goes on a list; the first look only takes note.
    await tester.tap(find.byKey(const Key('details.follow')));
    await tester.pumpAndSettle();
    expect(lib.log, ['keep', 'series true', 'check']);
    lib.log.clear();
    await tester.tap(find.byKey(const Key('details.watchlist')));
    await tester.pumpAndSettle();
    expect(lib.log, ['keep', 'list']);

    // A sync brought another device's follow (and this one's end): the button shows it.
    expect(find.byIcon(Icons.notifications_active), findsOneWidget);
    lib.told.clear();
    await session.afterDeviceSync(
      keysChanged: false,
      profile: null,
      loginChanged: false,
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.notifications_active), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test(
    'an episode is followed by the next one with its address, a film by none',
    () async {
      final session = Session(secrets: MemorySecrets(), appDir: '/nonexistent');
      final lib = _Library();
      session.library = lib;
      const url = 'http://vod.example.invalid/2.mp4';
      final one = showItem(
        _show('e1', 'Anfang', partOf: 'mediathek:ard:series:s'),
      );
      expect(hasNext(one), isTrue);
      expect(hasNext(showItem(_show('f', 'Film'))), isFalse);
      expect(await session.episodeAfter(one), isNull, reason: 'the last one');
      lib.next = _show('e2', 'Weiter', partOf: one.category, url: url);
      final next = (await session.episodeAfter(one))!;
      expect((next.item.name, next.address?.url), ('Weiter', url));
      expect(hasNext(next.item), isTrue, reason: 'and so on');
    },
  );

  test('how long a title is there', () {
    final now = DateTime(2030, 1, 10, 12);
    for (final (left, want) in [
      (null, null),
      (const Duration(hours: -1), null),
      (const Duration(hours: 5), 'Last day'),
      (const Duration(days: 1, hours: 2), '1 day left'),
      (const Duration(days: 3), '3 days left'),
      (const Duration(days: 40), null),
    ]) {
      final until = left == null
          ? null
          : now.add(left).millisecondsSinceEpoch ~/ 1000;
      expect(
        daysLeft(AppLocalizationsEn(), _show('1', 'x', until: until), now),
        want,
        reason: '$left',
      );
    }
  });
}
