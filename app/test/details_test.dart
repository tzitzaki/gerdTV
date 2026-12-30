// New, because nothing owned the movie page: the facts line keeps what the panel knows in order, the page shows the
// details with Play and Trailer, and a panel without details (M3U, an error) still leaves title and Play. The
// trailer's HTML carries the id and mutes only the preview. The web view itself is a device check.
// Extended: the preview plays once and reports playing/ended; its controls show the sound toggle while it plays and
// Replay once it ended, and the sound choice is kept on this device (an app setting, not synced). My list's button
// puts the title on the list and off again; TMDB's people are chips that open their page with their titles; a
// collection's films show under its name once the details loaded (this one marked "You're here", out of reach),
// and nothing without a TMDB key; where to watch shows its services above it the same way, a logo opening the
// watch page, with JustWatch credited.
// Extended: "More like this" shows the catalogue's recommendations once the details loaded, and nothing without any;
// a star toggled on one of them shows at once.
// Extended: a series' page leads with Continue (the started episode, else the one after the last watched, else Play
// S1 E1), picks the season Continue points into, and lists that season's episodes with TMDB's names and plots.
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/browse_screen.dart'
    show
        CollectionRow,
        EpisodesScreen,
        PersonScreen,
        SimilarRow,
        WatchRow,
        nextEpisode;
import 'package:gerdtv/screens/details_screen.dart';
import 'package:gerdtv/screens/list_modes.dart' show ItemCard;
import 'package:gerdtv/screens/trailer.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart' show PmResume;
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

ItemDetails details({
  String plot = '',
  String genre = '',
  String release = '',
  int? secs,
  double? rating,
  String trailer = '',
  List<PersonInfo> people = const [],
}) => ItemDetails(
  plot: plot,
  genre: genre,
  cast: '',
  director: '',
  release: release,
  durationSecs: secs,
  rating: rating,
  backdrop: '',
  trailer: trailer,
  people: people,
);

class _Library implements Library {
  _Library(this.answer, {this.like = const []});
  final ItemDetails? answer;
  final List<ItemInfo> like;

  /// Asked only after the details: TMDB's answer is cached by then.
  var detailsDone = false;

  @override
  Future<List<ItemInfo>> similar({required String key}) async {
    expect(detailsDone, isTrue);
    return like;
  }

  @override
  List<String> favouriteKeys() => const [];

  @override
  List<String> seriesFollows() => told.toList();

  final told = <String>{};

  @override
  List<String> watchlistKeys() => listed.toList();

  @override
  List<String> notInterestedKeys() => out.toList();

  final out = <String>{};

  @override
  Future<void> setNotInterested({
    required String key,
    required bool on_,
  }) async => on_ ? out.add(key) : out.remove(key);

  /// Started titles (the version left part-way).
  List<PmResume> started = const [];

  @override
  Future<List<ItemInfo>> versions({required String key}) async => copies;
  List<ItemInfo> copies = const [];

  final listed = <String>{};

  @override
  Future<void> setWatchlist({
    required String key,
    required bool listed,
  }) async => listed ? this.listed.add(key) : this.listed.remove(key);

  @override
  Future<void> setFavourite({
    required String key,
    required bool favourite,
  }) async {}

  @override
  List<String> watchedKeys() => watchedList;

  @override
  List<PmResume> resumes() => started;
  List<String> watchedList = const [];

  /// The series' episodes: two seasons, S1 E2 started.
  @override
  Future<List<EpisodeInfo>> episodeGuide({
    required String seriesKey,
    String? tmdbKey,
  }) async => [ep(1, 1), ep(1, 2, position: 600), ep(2, 1)];

  /// The page's collection: this film and the other one, for movie:1 only.
  @override
  Future<CollectionInfo?> collection({
    required String key,
    required String tmdbKey,
  }) async {
    expect(detailsDone, isTrue);
    return key == 'movie:1'
        ? const CollectionInfo(name: 'The Film Series', items: [movie, movie2])
        : null;
  }

  /// Where to watch movie:1: one service to stream (any region: the test's locale decides nothing here).
  @override
  Future<WatchInfo?> watch({
    required String key,
    required String region,
  }) async {
    expect(detailsDone, isTrue);
    return key == 'movie:1'
        ? const WatchInfo(
            link: 'https://example.invalid/watch',
            services: [WatchService(name: 'Flix', logo: '', kind: 'stream')],
          )
        : null;
  }

  /// Person 7's titles: the other film.
  @override
  Future<List<ItemInfo>> person({
    required int id,
    required String tmdbKey,
  }) async => id == 7 ? [movie2] : const [];

  @override
  Future<ItemDetails> details({required String key, String? tmdbKey}) async {
    detailsDone = true;
    return answer ?? (throw 'no panel');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const movie = ItemInfo(
  key: 'movie:1',
  kind: ItemKind.movie,
  name: 'A film',
  category: 'g',
  logo: '',
  archiveDays: 0,
  group: '',
);

const movie2 = ItemInfo(
  key: 'movie:2',
  kind: ItemKind.movie,
  name: 'Another film',
  category: 'g',
  logo: '',
  archiveDays: 0,
  group: '',
);

EpisodeInfo ep(int season, int number, {int position = 0}) => EpisodeInfo(
  item: ItemInfo(
    key: 'episode:$season$number',
    kind: ItemKind.episode,
    name: 'S$season E$number',
    category: 'series:1',
    logo: '',
    archiveDays: 0,
    group: '',
  ),
  season: season,
  number: number,
  position: position,
  duration: position > 0 ? 2400 : 0,
  title: 'Folge $season.$number',
  plot: 'Plot $season.$number',
  still: '',
);

void main() {
  setUpAll(useFakeCore);

  test('facts: year, length, rating, genre — what there is', () {
    expect(
      detailsFacts(
        details(
          release: '2019-05-01',
          secs: 6720,
          rating: 7.44,
          genre: 'Drama',
        ),
      ),
      '2019 · 1 h 52 min · ★ 7.4 · Drama',
    );
    expect(detailsFacts(details(secs: 1500)), '25 min');
    expect(detailsFacts(details()), '');
  });

  test('the trailer page plays the id; only the preview is muted', () {
    expect(
      trailerHtml('abcDEF12_-x', muted: true),
      contains("videoId: 'abcDEF12_-x'"),
    );
    expect(trailerHtml('abcDEF12_-x', muted: true), contains('mute: 1'));
    // Once, then the backdrop again with Replay: no loop.
    expect(trailerHtml('abcDEF12_-x', muted: true), isNot(contains('loop')));
    expect(
      trailerHtml('abcDEF12_-x', muted: true),
      contains("Trailer.postMessage('ended')"),
    );
    expect(trailerHtml('abcDEF12_-x', muted: false), contains('mute: 0'));
    expect(
      trailerUrl('abcDEF12_-x'),
      'https://www.youtube.com/watch?v=abcDEF12_-x',
    );
  });

  testWidgets('trailer controls: sound while it plays, Replay once ended', (
    tester,
  ) async {
    final session = Session(appDir: 'unused-by-the-fake');
    Future<void> show({required bool playing, required bool ended}) =>
        tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: ValueListenableBuilder(
              valueListenable: session.trailerSound,
              builder: (context, sound, _) => TrailerControls(
                playing: playing,
                ended: ended,
                sound: sound,
                onSound: session.setTrailerSound,
                onReplay: () {},
              ),
            ),
          ),
        );
    await show(playing: true, ended: false);
    expect(find.byKey(const Key('trailer.replay')), findsNothing);
    await tester.tap(find.byKey(const Key('trailer.sound')));
    await tester.pump();
    expect(session.trailerSound.value, isTrue);
    expect(useFakeCore().appSettings[Session.settingTrailerSound], 'true');
    await show(playing: false, ended: true);
    expect(find.byKey(const Key('trailer.sound')), findsNothing);
    expect(find.byKey(const Key('trailer.replay')), findsOneWidget);
  });

  for (final (name, answer, plot, trailer) in [
    (
      'with details',
      details(plot: 'Someone does something.', trailer: 'abcDEF12_-x'),
      true,
      true,
    ),
    ('without (M3U, an error)', null, false, false),
  ]) {
    testWidgets('the page $name', (tester) async {
      // Linux, as on the desktop build: no web view, so no muted preview after the delay (Flutter's tests stand
      // in for Android otherwise, where the preview would need a real web view).
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var played = 0;
      final session = Session(appDir: 'unused-by-the-fake')
        ..library = _Library(answer);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: MovieScreen(
            session: session,
            movie: movie,
            onPlay: (_) async => played++,
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('A film'), findsOneWidget);
      expect(
        find.text('Someone does something.'),
        plot ? findsOneWidget : findsNothing,
      );
      expect(
        find.byKey(const Key('details.trailer')),
        trailer ? findsOneWidget : findsNothing,
      );
      await tester.tap(find.byKey(const Key('details.play')));
      expect(played, 1);
      await tester.pump(trailerPreviewDelay * 2);
      expect(find.byKey(const Key('details.preview')), findsNothing);
    });
  }

  testWidgets('My list, Not interested and the people on a page', (
    tester,
  ) async {
    final lib = _Library(
      details(
        people: const [
          PersonInfo(id: 7, name: 'Someone Famous', role: 'Director'),
        ],
      ),
    );
    final session = Session(appDir: 'unused-by-the-fake')..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: MovieScreen(session: session, movie: movie, onPlay: (_) async {}),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('details.watchlist')));
    expect(lib.listed, {'movie:1'});
    await tester.tap(find.byKey(const Key('details.watchlist')));
    expect(lib.listed, isEmpty);
    await tester.tap(find.byKey(const Key('details.notInterested')));
    expect(lib.out, {'movie:1'});
    await tester.pump();
    expect(find.byTooltip('Suggest it again'), findsOneWidget);
    await tester.tap(find.byKey(const Key('details.notInterested')));
    expect(lib.out, isEmpty);
    await tester.tap(find.byKey(const Key('details.person.7')));
    await tester.pumpAndSettle();
    expect(find.byType(PersonScreen), findsOneWidget);
    expect(find.text('Another film'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone: the actions fit one row, the rare ones behind ⋮', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final lib = _Library(details(trailer: 'abc'));
    final session = Session(appDir: 'unused-by-the-fake')..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: MovieScreen(session: session, movie: movie, onPlay: (_) async {}),
      ),
    );
    await tester.pump();
    double middle(String key) =>
        tester.getCenter(find.byKey(Key(key)).first).dy;
    for (final key in [
      'details.trailer',
      'details.watchlist',
      'details.more',
    ]) {
      expect(middle(key), closeTo(middle('details.play'), 1), reason: key);
    }
    expect(find.byKey(const Key('details.notInterested')), findsNothing);
    await tester.tap(find.byKey(const Key('details.more')));
    await tester.pump(); // no pumpAndSettle: the trailer's wait runs
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('details.watched')), findsOneWidget);
    await tester.tap(find.byKey(const Key('details.notInterested')));
    await tester.pump(); // the menu answers once it closed
    await tester.pump(const Duration(seconds: 1));
    expect(lib.out, {'movie:1'});
    expect(tester.takeException(), isNull);
  });

  testWidgets('a movie\'s versions: the started one is chosen, Play follows', (
    tester,
  ) async {
    ItemInfo version(String key, String tags) => ItemInfo(
      key: key,
      kind: ItemKind.movie,
      name: 'A film $tags',
      title: 'A film',
      tags: tags,
      category: '1',
      logo: '',
      archiveDays: 0,
      group: '',
    );
    final lib = _Library(details())
      ..copies = [version('movie:2', '4K'), version('movie:1', 'HD')]
      ..started = [const PmResume(key: 'movie:2', position: 9, duration: 99)];
    final played = <String>[];
    final session = Session(appDir: 'unused-by-the-fake')..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: MovieScreen(
          session: session,
          movie: lib.copies.last,
          onPlay: (v) async => played.add(v.key),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('details.play')));
    await tester.tap(find.byKey(const Key('details.version.movie:1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('details.play')));
    expect(played, ['movie:2', 'movie:1']);
    // My list keeps the movie's tile, whichever version is chosen.
    await tester.tap(find.byKey(const Key('details.version.movie:2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('details.watchlist')));
    expect(lib.listed, {'movie:1'});
  });

  for (final tmdb in ['k', null]) {
    testWidgets(
      'where to watch and the collection row ${tmdb == null ? 'need a TMDB key' : 'show'}',
      (tester) async {
        final lib = _Library(details());
        final session = Session(appDir: 'unused-by-the-fake')
          ..library = lib
          ..tmdbKey = tmdb;
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: MovieScreen(
              session: session,
              movie: movie,
              onPlay: (_) async {},
              below: (d) => Column(
                children: [
                  WatchRow(session: session, item: movie, after: d),
                  CollectionRow(session: session, item: movie, after: d),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(
          find.text('The Film Series'),
          tmdb == null ? findsNothing : findsOneWidget,
        );
        expect(
          find.text('Another film'),
          tmdb == null ? findsNothing : findsOneWidget,
        );
        expect(
          find.byKey(const Key('details.here')),
          tmdb == null ? findsNothing : findsOneWidget,
        );
        expect(
          find.byTooltip('Flix'),
          tmdb == null ? findsNothing : findsOneWidget,
        );
        expect(
          find.text('Streaming data by JustWatch'),
          tmdb == null ? findsNothing : findsOneWidget,
        );
      },
    );
  }

  for (final (name, like) in [
    ('with recommendations in the catalogue', [movie2]),
    ('without', <ItemInfo>[]),
  ]) {
    testWidgets('more like this $name', (tester) async {
      final lib = _Library(details(), like: like);
      final session = Session(appDir: 'unused-by-the-fake')..library = lib;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: MovieScreen(
            session: session,
            movie: movie,
            onPlay: (_) async {},
            below: (d) => SimilarRow(session: session, item: movie, after: d),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('details.similar')),
        like.isEmpty ? findsNothing : findsOneWidget,
      );
      expect(
        find.text('Another film'),
        like.isEmpty ? findsNothing : findsOneWidget,
      );
      if (like.isEmpty) return;
      // Favourited (held OK, its menu): the tile's star shows at once.
      await session.toggleFavourite(movie2);
      await tester.pump();
      expect(tester.widget<ItemCard>(find.byType(ItemCard)).favourite, isTrue);
    });
  }

  test('where a series goes on', () {
    final eps = [ep(1, 1), ep(1, 2), ep(2, 1)];
    String? next(Set<String> watched, [List<EpisodeInfo>? list]) =>
        switch (nextEpisode(list ?? eps, watched)) {
          (final e, final going) => '${e.item.key} $going',
          null => null,
        };
    expect(
      next({}),
      'episode:11 false',
      reason: 'nothing seen: play the first',
    );
    expect(next({'episode:11'}), 'episode:12 true');
    expect(next({'episode:11', 'episode:12', 'episode:21'}), isNull);
    expect(
      next({'episode:11'}, [ep(1, 1), ep(1, 2), ep(2, 1, position: 60)]),
      'episode:21 true',
      reason: 'a started one wins',
    );
  });

  testWidgets('a series page: Continue, seasons, episodes', (tester) async {
    // High enough for the season's episodes under the header, chips and buttons.
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final lib = _Library(details())..watchedList = ['episode:11'];
    final session = Session(appDir: 'unused-by-the-fake')..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: EpisodesScreen(
          session: session,
          series: const ItemInfo(
            key: 'series:1',
            kind: ItemKind.series,
            name: 'A show',
            category: 'g',
            logo: '',
            archiveDays: 0,
            group: '',
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Continue S1 E2'), findsOneWidget);
    expect(find.text('E2 · Folge 1.2'), findsOneWidget);
    expect(find.text('Plot 1.2'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('E1 · Folge 2.1'), findsNothing);
    await tester.tap(find.byKey(const Key('season.2')));
    await tester.pump();
    expect(find.text('E1 · Folge 2.1'), findsOneWidget);
    expect(find.text('E2 · Folge 1.2'), findsNothing);
  });
}
