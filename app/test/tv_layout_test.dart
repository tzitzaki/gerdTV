// New, because nothing owned the TV layout (TvScope): it starts on Home with the remote in the menu, which widens
// over the section while focused (the section stays where it is), and narrows once Right goes into the section, Back
// comes back to it; Search in the menu lands in TV's search field; TV (with the guide inside, as elsewhere) is entered
// on its group picker, Favourites; a group opens with its first item focused and that channel's details beside the list, the groups staying beside them (three panes: Left back, a focused group previewed, the playing channel focused on the way in); Up/Down never leave a section for the
// menu (only Left does); Home's Jump in tiles go into their section (movies and series as rows of posters: Recently added,
// a row per group) and its rows show favourites; a running stream heads
// the menu and Home's Jump in as Now playing (the bar under the app is out of the remote's reach); every sheet slides
// in from the right on a TV and stays a bottom sheet elsewhere; the spot's cross-fade takes a quick back and forth. Before, the TV had the desktop's layout.
// Extended: phones and desktop start on Home too, with its rows, Jump in (a hub everywhere: TV, the guide, Movies,
// Series, Surprise me), My list and Recently added, but without the TV's focused name; the spotlight leads it
// when there is a pick (its My list button and More info work); Movies show rows there too, switched to the groups
// and back by the section's toggle;
// the guide's on-now rows show where they have something (tonight's only before 20:15), and load again after a sync;
// TitleRows skips core queries on unrelated session notifications and recovers from errors; HomeScreen shows skeletons
// during first load, recovers from errors, and stream start/stop refreshes only playback-dependent rows.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/main.dart' show AppFrame, revealFocus;
import 'package:gerdtv/screens/browse_screen.dart';
import 'package:gerdtv/screens/home_screen.dart';
import 'package:gerdtv/screens/library_screen.dart';
import 'package:gerdtv/screens/list_modes.dart'
    show ItemCard, ListSort, SkeletonRow;
import 'package:gerdtv/screens/names.dart' show Pill;
import 'package:gerdtv/screens/phone_hero.dart' show PhoneTitleHero;
import 'package:gerdtv/screens/search_all_screen.dart';
import 'package:gerdtv/screens/search_field.dart' show SearchField;
import 'package:gerdtv/screens/section_bar.dart';
import 'package:gerdtv/screens/settings_screen.dart';
import 'package:gerdtv/screens/shell.dart';
import 'package:gerdtv/screens/title_rows.dart' show TitleRows;
import 'package:gerdtv/screens/tv_hero.dart' show TvHero;
import 'package:gerdtv/screens/tv_menu.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/mediathek.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart' show PmResume;
import 'package:gerdtv/src/rust/api/update.dart' show UpdateInfo;
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

ItemInfo _item(String key, ItemKind kind) => ItemInfo(
  key: key,
  kind: kind,
  name: 'Item $key',
  category: 'g',
  logo: '',
  archiveDays: 0,
  group: '',
);

class _Library extends Fake implements Library {
  final favs = <String>{'live:1', 'movie:1'};

  final settings = <String, String>{};

  @override
  List<String> mtSearches() => const [];

  @override
  String? setting({required String key}) => settings[key];

  @override
  void setSetting({required String key, required String value}) =>
      settings[key] = value;

  @override
  List<String> favouriteKeys() => favs.toList();

  @override
  Future<void> setFavourite({
    required String key,
    required bool favourite,
  }) async => favourite ? favs.add(key) : favs.remove(key);

  @override
  List<String> watchedKeys() => const [];

  @override
  List<PmResume> resumes() => const [];

  /// The order the favourites were last asked in.
  String? favouritesSort;

  /// Call counters and optional failure/delay hooks for reload-efficiency and error-recovery tests.
  int categoriesCalls = 0;
  int continueWatchingCalls = 0;
  int recentlyAddedCalls = 0;
  int favouritesCalls = 0;
  int watchlistCalls = 0;
  int genresCalls = 0;
  int recentChannelsCalls = 0;
  final nowNextAsked = <List<String>>[];
  int missedCalls = 0;
  int newEpisodesCalls = 0;
  bool failCategories = false;
  Completer<List<CategoryInfo>>? pendingCategories;
  Completer<List<ResumeItem>>? pendingContinueWatching;

  @override
  Future<List<ItemInfo>> favourites({
    required List<ItemKind> kinds,
    required String sort,
  }) async {
    favouritesCalls++;
    favouritesSort = sort;
    return [
      for (final k in favs)
        if (kinds.contains(_item(k, _kind(k)).kind)) _item(k, _kind(k)),
    ];
  }

  /// Home's spotlight: none unless a test picks one; its details are the panel's empty ones.
  ItemInfo? spot;

  int spotCalls = 0;

  @override
  Future<ItemInfo?> spotlight({required int day}) async {
    spotCalls++;
    return spot;
  }

  /// "What should I watch?" picks returned and calls recorded as (kind, mood, maxMinutes, count).
  List<Pick> pickResults = const [];
  final pickCalls = <(ItemKind, Mood, int?, int)>[];

  @override
  Future<List<Pick>> pick({
    required ItemKind kind,
    required Mood mood,
    int? maxMinutes,
    String? tmdbKey,
    required int count,
  }) async {
    pickCalls.add((kind, mood, maxMinutes, count));
    return pickResults;
  }

  @override
  Future<List<ItemInfo>> similar({required String key}) async => const [];

  @override
  Future<WatchInfo?> watch({
    required String key,
    required String region,
  }) async => null;

  @override
  Future<CollectionInfo?> collection({
    required String key,
    required String tmdbKey,
  }) async => null;

  @override
  Future<ItemDetails> details({required String key, String? tmdbKey}) async =>
      const ItemDetails(
        plot: '',
        genre: 'Drama',
        cast: '',
        director: '',
        release: '2020',
        rating: 7.5,
        backdrop: '',
        trailer: '',
        people: [],
      );

  /// My list (Home's row, the section's group): empty unless a test puts something on it.
  final listed = <String>{};

  /// The Mediathek's kept titles, by list.
  var kept = <MtList, List<MtKept>>{};
  @override
  Future<List<MtKept>> mtKept({required MtList list}) async =>
      kept[list] ?? const [];

  @override
  List<String> seriesFollows() => const [];

  @override
  List<String> watchlistKeys() => listed.toList();

  @override
  List<String> notInterestedKeys() => const [];

  @override
  Future<List<ItemInfo>> versions({required String key}) async => const [];

  @override
  Future<void> setWatchlist({
    required String key,
    required bool listed,
  }) async => listed ? this.listed.add(key) : this.listed.remove(key);

  @override
  Future<List<ItemInfo>> watchlist({
    required List<ItemKind> kinds,
    required String sort,
  }) async {
    watchlistCalls++;
    return [
      for (final k in listed)
        if (kinds.contains(_kind(k))) _item(k, _kind(k)),
    ];
  }

  List<ResumeItem> resume = const [];
  final forgotten = <String>[];

  @override
  Future<void> forgetWatched({required String key}) async {
    forgotten.add(key);
    resume = [
      for (final r in resume)
        if (r.item.key != key) r,
    ];
  }

  static ItemKind _kind(String key) =>
      key.startsWith('live') ? ItemKind.live : ItemKind.movie;

  @override
  Future<List<ResumeItem>> continueWatching({
    required List<ItemKind> kinds,
    required int limit,
  }) async {
    continueWatchingCalls++;
    if (pendingContinueWatching != null) {
      return pendingContinueWatching!.future;
    }
    return resume;
  }

  @override
  Future<List<ItemInfo>> recentChannels({required int limit}) async {
    recentChannelsCalls++;
    return const [];
  }

  @override
  Future<List<NowNext>> nowNext({required List<String> keys}) async {
    nowNextAsked.add(keys);
    return [for (final _ in keys) const NowNext()];
  }

  @override
  Future<List<CategoryInfo>> categories({
    required ItemKind kind,
    required String sort,
  }) async {
    categoriesCalls++;
    if (failCategories) throw 'categories failed';
    if (pendingCategories != null) return pendingCategories!.future;
    return [
      const CategoryInfo(id: 'g', name: 'Group', count: 1),
      // Movies: groups of two countries, the DE one between AT's, for the country headers (byCountry).
      if (kind == ItemKind.movie) ...const [
        CategoryInfo(
          id: 'a1',
          name: 'VOD AT | Drama',
          count: 1,
          title: 'Drama',
          country: 'AT',
        ),
        CategoryInfo(
          id: 'd1',
          name: 'VOD DE | Krimi',
          count: 1,
          title: 'Krimi',
          country: 'DE',
        ),
        CategoryInfo(
          id: 'a2',
          name: 'VOD AT | Kids',
          count: 1,
          title: 'Kids',
          country: 'AT',
        ),
      ],
    ];
  }

  // Trending this week in the catalogue (Home's row, with a TMDB key).
  @override
  Future<List<ItemInfo>> trending({
    required String tmdbKey,
    required String language,
    required int limit,
  }) async => [_item('movie:7', ItemKind.movie)];

  // No series rules (TV's recordings entry shows for them too).
  @override
  List<SeriesRuleRow> seriesRules() => const [];

  // Home's personal rows: new episodes of followed series (none unless a test sets them: the row would push the
  // TV's first rows down), more like a finished film, and an air date ahead (plus one already past, which Home
  // leaves out).
  List<ItemInfo> fresh = const [];
  @override
  Future<List<ItemInfo>> newEpisodes({required int limit}) async {
    newEpisodesCalls++;
    return fresh;
  }

  @override
  Future<BecauseRow?> because({
    required String tmdbKey,
    required int limit,
  }) async => BecauseRow(
    title: _item('movie:1', ItemKind.movie),
    items: [_item('movie:8', ItemKind.movie)],
  );

  @override
  Future<List<ComingUp>> comingUp({required String tmdbKey}) async => [
    ComingUp(
      item: _item('series:3', ItemKind.series),
      airDate: '2001-01-01',
      season: 1,
      number: 9,
    ),
    ComingUp(
      item: _item('series:2', ItemKind.series),
      airDate: '2099-01-15',
      season: 3,
      number: 1,
    ),
  ];

  // Movies: one genre across two countries' groups (the core's genres), for the chips above the group rows.
  @override
  Future<List<CategoryInfo>> genres({required ItemKind kind}) async {
    genresCalls++;
    return [
      if (kind == ItemKind.movie)
        const CategoryInfo(id: 'genre:Drama', name: 'Drama', count: 2),
    ];
  }

  /// Each list asked for (group id, sort, offset): the library page's lists and the A–Z rail's jumps.
  final itemsAsked = <(String, String, int)>[];
  bool itemsFail = false;
  bool itemsEmpty = false;
  Completer<void>? pendingItems;

  @override
  Future<List<ItemInfo>> items({
    required ItemKind kind,
    required String category,
    required String sort,
    required int limit,
    required int offset,
  }) async {
    itemsAsked.add((category, sort, offset));
    if (pendingItems != null) await pendingItems!.future;
    if (itemsFail) throw 'catalogue offline';
    if (itemsEmpty) return const [];
    return offset > 0
        ? const []
        : [for (var i = 1; i < 4; i++) _item('live:$i', ItemKind.live)];
  }

  @override
  Future<List<GuideRow>> guideWindow({
    required List<String> keys,
    required int from,
    required int to,
  }) async => [for (final _ in keys) const GuideRow(programmes: [])];

  // The library page of a movie group: one decade (no genres: movies), two letters for the rail, and no service
  // logos (none known: the tiles show the names).
  final decade = 'facet:decade\u{1f}1990\u{1f}g';
  bool failFacets = false;

  @override
  Future<List<CategoryInfo>> groupDecades({
    required ItemKind kind,
    required String category,
    required int min,
  }) async {
    if (failFacets) throw 'disk error';
    return [CategoryInfo(id: decade, name: '1990', count: 9)];
  }

  @override
  Future<List<LetterInfo>> groupLetters({
    required ItemKind kind,
    required String category,
  }) async => const [
    LetterInfo(letter: 'A', offset: 0),
    LetterInfo(letter: 'B', offset: 5),
  ];

  @override
  Future<List<String>> serviceLogos({
    required String tmdbKey,
    required String region,
    required List<String> groups,
  }) async => [for (final _ in groups) ''];

  @override
  List<String> recentSearches({required String section, required int limit}) =>
      const [];

  /// The guide's films now (one), no sport, and tonight's 20:15 (asked only before then).
  var askedTonight = false;
  var onNowCalls = 0;

  /// How long the films on now still run when asked.
  var filmRuns = 3600;
  var noGuide = false;

  @override
  Future<List<OnNow>> onNow({
    required int at,
    ProgrammeGenre? genre,
    required int limit,
  }) async {
    onNowCalls++;
    if (genre == null) askedTonight = true;
    if (genre == ProgrammeGenre.sport || noGuide) return const [];
    return [
      OnNow(
        programme: ProgrammeInfo(
          id: 1,
          channel: 'ch',
          start: at,
          stop: at + filmRuns,
          title: genre == null ? 'Evening film' : 'A film now',
          subTitle: '',
          desc: '',
          category: 'Spielfilm',
          episode: '',
          icon: '',
        ),
        channel: _item('live:5', ItemKind.live),
      ),
    ];
  }

  /// Missed it?: a film of yesterday that the archive plays (only once a test asks: the row would push the TV's
  /// first rows down).
  List<OnNow> missedFilms = const [];
  @override
  Future<List<OnNow>> missed({required int limit}) async {
    missedCalls++;
    return missedFilms;
  }

  /// Followed sport on Home ("Your matches"): empty by default so no fixture fetch runs when nothing is followed.
  List<Followed> list = const [];
  List<SportEvent> sportEvents = const [];
  var sportCalls = 0;

  /// Holds the fixtures back (a slow network).
  Completer<void>? sportWait;

  @override
  List<Followed> followed() => list;

  @override
  Future<List<SportEvent>> sport({
    String? footballData,
    required int days,
  }) async {
    sportCalls++;
    await sportWait?.future;
    return sportEvents;
  }

  /// A search finds one movie (the TV search's results replace the rows).
  @override
  Future<List<ProgrammeHit>> searchProgrammes({
    required String query,
    required int limit,
    required ProgrammeWhen when,
    String? category,
  }) async => const [];

  @override
  Future<SearchPage> search({
    required BigInt seq,
    required String query,
    required List<ItemKind> kinds,
    String? category,
    required int limit,
    required int offset,
  }) async => SearchPage(
    seq: seq,
    // Enough to scroll: the grid then keeps tiles built above its view.
    hits: offset > 0 || query == 'nothing'
        ? const []
        : [
            // A provider name with its clean title: a hit given its group's name keeps the clean title.
            const ItemInfo(
              key: 'movie:9',
              kind: ItemKind.movie,
              name: 'AT | Clean Film (2011) HEVC',
              title: 'Clean Film',
              category: 'g',
              logo: '',
              archiveDays: 0,
              group: '',
            ),
            for (var i = 100; i < 160; i++) _item('movie:$i', ItemKind.movie),
          ],
    counts: const [],
    groups: const [],
  );

  @override
  Future<List<ItemInfo>> recentlyAdded({
    required ItemKind kind,
    required int limit,
  }) async {
    recentlyAddedCalls++;
    return [_item('movie:7', ItemKind.movie)];
  }
}

void main() {
  setUpAll(useFakeCore);

  /// The shell as the app builds it on a TV (main.dart): TvScope on, the overscan as the screen's padding; with
  /// [tv] false at [size] as on a phone or desktop.
  Future<Session> pump(
    WidgetTester tester, {
    bool tv = true,
    Size size = const Size(960, 540),
    ItemInfo? spot,
    String? tmdb,
    bool guide = false,
  }) async {
    final lib = _Library()..spot = spot;
    if (guide) lib.settings[tvViewSetting] = 'guide';
    final session = Session(appDir: 'unused-by-the-fake')
      ..library = lib
      ..tmdbKey = tmdb
      ..profile = const ProfileInfo(
        id: 'p',
        name: 'Home',
        source: SourceKind.xtream,
        server: 'http://example.invalid',
        userAgent: '',
      );
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: session.navigatorKey,
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) =>
            AppFrame(tv: tv, navigator: session.navigatorKey, child: child!),
        home: Shell(session: session),
      ),
    );
    await tester.pumpAndSettle();
    return session;
  }

  bool focusIn(Finder f) {
    final ctx = FocusManager.instance.primaryFocus?.context;
    return ctx != null &&
        find
            .descendant(of: f, matching: find.byWidget(ctx.widget))
            .evaluate()
            .isNotEmpty;
  }

  double menuWidth(WidgetTester tester) =>
      tester.getSize(find.byKey(const Key('tv.menu'))).width;

  test('country headers keep free TV after the provider\'s groups', () {
    CategoryInfo g(String id, String country) =>
        CategoryInfo(id: id, name: id, count: 1, country: country);
    expect(
      [
        for (final c in byCountry([
          g('x', ''),
          g('a', 'AT'),
          g('free:de', ''),
          g('d', 'DE'),
          g('free:pluto', ''),
        ]))
          c.id,
      ],
      ['x', 'a', 'd', 'free:de', 'free:pluto'],
    );
  });

  testWidgets('a tile whose key arrives late leaves the focus where it is', (
    tester,
  ) async {
    final session = await pump(tester);
    final after = find.byKey(const Key('home.multiview'));
    final discover = find.byKey(const Key('home.discover'));
    await tester.dragUntilVisible(
      after,
      find.byKey(const Key('home.jumps')),
      const Offset(-150, 0),
    );
    Focus.of(
      tester.element(
        find.descendant(of: after, matching: find.byType(Icon)).first,
      ),
    ).requestFocus();
    await tester.pumpAndSettle();
    expect(focusIn(after), isTrue);
    expect(discover, findsNothing);
    session.tmdbKey = 'k';
    tester.element(find.byType(HomeScreen)).markNeedsBuild();
    await tester.pumpAndSettle();
    expect(discover, findsOneWidget);
    expect(focusIn(after), isTrue);
  });

  testWidgets('Home first, the menu widens in focus, Right in, Back out', (
    tester,
  ) async {
    final session = await pump(tester);
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(focusIn(find.byKey(const Key('tv.menu.home'))), isTrue);
    expect(menuWidth(tester), TvMenu.wide);
    // Open, the menu lies over Home, which stays where it is (nothing else moves).
    final homeLeft = tester.getTopLeft(find.byType(HomeScreen)).dx;
    expect(
      homeLeft,
      lessThan(tester.getTopRight(find.byKey(const Key('tv.menu'))).dx),
    );
    // Home's rows: the favourite channel (the favourite movie is further down, checked last).
    expect(find.byKey(const Key('item.live:1')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focusIn(find.byType(HomeScreen)), isTrue);
    expect(menuWidth(tester), TvMenu.narrow);
    expect(tester.getTopLeft(find.byType(HomeScreen)).dx, homeLeft);
    // The hero holds its place and size while the focus walks the rows and a sync starts a new generation: nothing
    // above the rows may jump (the launch flicker), and at most one trailer plays behind it.
    final hero = tester.getRect(find.byType(TvHero));
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 700)); // past the linger
      expect(tester.getRect(find.byType(TvHero)), hero);
    }
    session.generation++;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    session.notifyListeners();
    await tester.pump();
    expect(tester.getRect(find.byType(TvHero)), hero);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(TvHero)), hero);
    expect(
      find.byKey(const Key('details.preview')).evaluate().length,
      lessThan(2),
    );
    await tester.binding.handlePopRoute(); // the remote's Back
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('tv.menu'))), isTrue);
    // After a section with a search bar (TV), Right still enters the next one: its content node had left the tree
    // but kept its context, so the entry looked under a detached node and found nothing (Settings unreachable).
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown); // TV
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(focusIn(find.byType(BrowseScreen)), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    // Movies, Series, Mediathek and down to Settings, apart at the menu's bottom.
    for (var i = 0; i < 4; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(focusIn(find.byType(SettingsScreen)), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('tv.menu.home')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('item.movie:1')),
      200,
      scrollable: find
          .descendant(
            of: find.byKey(const Key('home')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
  });

  testWidgets('Search lands in the TV search field; Jump in goes there', (
    tester,
  ) async {
    await pump(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp); // Search, above Home
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('search.live'))), isTrue);
    expect(find.byType(BrowseScreen), findsOneWidget);
    await tester.tap(find.byKey(const Key('tv.menu.home')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('home.jump.movies')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<BrowseScreen>(find.byType(BrowseScreen)).kind,
      ItemKind.movie,
    );
    // Movies are rows (Netflix): Favourites, then each group; the jump went into them, on the first poster.
    final rows = find.byKey(const Key('rows.movie'));
    expect(rows, findsOneWidget);
    Finder inRows(Finder f) => find.descendant(of: rows, matching: f);
    expect(focusIn(rows), isTrue);
    expect(inRows(find.text('Favourites')), findsOneWidget);
    expect(inRows(find.byKey(const Key('item.movie:1'))), findsOneWidget);
    // The rows below are built as they come into view.
    // Scrolled until built: the TV's rows are low enough that a title in two rows (a favourite in its group) can be
    // built twice, which scrollUntilVisible refuses.
    Future<void> reach(Finder f) async {
      for (var i = 0; i < 30 && inRows(f).evaluate().isEmpty; i++) {
        await tester.drag(
          inRows(find.byType(Scrollable)).first,
          const Offset(0, -200),
        );
        await tester.pump();
      }
      expect(inRows(f), findsWidgets);
    }

    // Under the fixed hero (TvHero) the list shows less, so even Recently added may need a scroll to be built.
    await reach(find.text('Recently added'));
    await reach(find.byKey(const Key('item.movie:7')));
    await reach(find.byKey(const Key('rows.name.g')));
    await reach(find.byKey(const Key('item.live:1')));
    // With a query the results stand in for the rows, and Right from the menu goes into them (it did nothing: the
    // shell looked for the section's first control under the rows' focus node, which the results had replaced).
    await tester.enterText(find.byKey(const Key('search.movies')), 'film');
    await tester.pumpAndSettle();
    expect(rows, findsNothing);
    expect(find.text('Clean Film'), findsOneWidget);
    await tester.binding.handlePopRoute(); // the remote's Back: to the menu
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('tv.menu'))), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('item.movie:9'))), isTrue);
    // Scrolled down and back to the menu: Right enters on a tile in view. The grid keeps tiles built above its view,
    // first in reading order, and Right went to one of those, out of sight above the field.
    for (var i = 0; i < 6; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(find.byKey(const Key('item.movie:9')), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    final field = tester.getRect(find.byKey(const Key('search.movies')));
    expect(
      FocusManager.instance.primaryFocus!.rect.top,
      greaterThanOrEqualTo(field.bottom),
    );
  });

  testWidgets('Down on the last row stays in the list, Left goes to the menu', (
    tester,
  ) async {
    await pump(tester);
    expect(find.byKey(const Key('tv.menu.guide')), findsNothing);
    await tester.tap(find.byKey(const Key('tv.menu.tv')));
    await tester.pumpAndSettle();
    // TV is entered on its group picker: Favourites, not opened.
    expect(focusIn(find.byKey(const Key('browse.favourites'))), isTrue);
    expect(find.byType(BrowseScreen), findsOneWidget);
    for (var i = 0; i < 4; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    }
    await tester.pumpAndSettle();
    expect(focusIn(find.byType(BrowseScreen)), isTrue);
    expect(menuWidth(tester), TvMenu.narrow);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('tv.menu'))), isTrue);
    // Back in the section (the open menu lies over the groups' names, so a tap would land on it).
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    // A group: the remote starts on its first item, not on the back arrow above.
    await tester.tap(find.text('Group'));
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('item.live:1'))), isTrue);
    // Beside the list, the focused channel's details (TiviMate); they follow the focus.
    final details = find.byKey(const Key('channels.details'));
    expect(
      find.descendant(of: details, matching: find.text('Item live:1')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: details, matching: find.text('Item live:2')),
      findsOneWidget,
    );
    // Three panes (owner decision): the groups stay beside the channels, Left goes back to the group shown, and
    // focusing another group shows its channels after a short pause, without leaving the groups.
    final group = find.widgetWithText(ListTile, 'Group');
    final channels = find.byType(ItemsScreen);
    expect(find.byKey(const Key('browse.favourites')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(focusIn(group), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.descendant(of: channels, matching: find.text('Group')),
      findsOneWidget,
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 300));
    expect(
      find.descendant(of: channels, matching: find.text('Favourites')),
      findsOneWidget,
    );
    expect(focusIn(find.byKey(const Key('browse.favourites'))), isTrue);
    // While a channel plays, going into a group lands on it. (Its picture above the details needs the real player:
    // with the player open, as here, it waits for the player to close; the integration screen check shows it.)
    final session = tester
        .widget<BrowseScreen>(find.byType(BrowseScreen))
        .session;
    session.playerOpen.value = true;
    session.nowPlaying.value = _item('live:3', ItemKind.live);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('item.live:3'))), isTrue);
    expect(find.byKey(const Key('channels.picture')), findsNothing);
    session.nowPlaying.value = null;
    session.playerOpen.value = false;
    await tester.pump();
  });

  testWidgets('a running stream heads the menu and Home as Now playing', (
    tester,
  ) async {
    final session = await pump(tester);
    expect(find.byKey(const Key('tv.menu.playing')), findsNothing);
    session.nowPlaying.value = _item('live:2', ItemKind.live);
    await tester.pumpAndSettle();
    // Coming in above, it leaves the focus on Home's entry.
    expect(focusIn(find.byKey(const Key('tv.menu.home'))), isTrue);
    expect(find.byKey(const Key('tv.menu.playing')), findsOneWidget);
    expect(find.byKey(const Key('home.jump.playing')), findsOneWidget);
    // Back on the menu still lands on the section shown, not on Now playing above it.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('home.jump.playing'))), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('tv.menu.home'))), isTrue);
    // Stopping cancels the media card's programme timer (5 min while the guide has nothing).
    session.nowPlaying.value = null;
    await tester.pump();
  });

  testWidgets('the spot survives a quick back and forth along a row', (
    tester,
  ) async {
    // Right, Left faster than the cross-fade: the item comes back while its last copy still fades out.
    final spot = ValueNotifier<ItemInfo?>(null);
    addTearDown(spot.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Stack(
            children: [
              Positioned.fill(child: SpotBackdrop(spot: spot)),
              SpotHeader(spot: spot, greet: false),
            ],
          ),
        ),
      ),
    );
    spot.value = _item('movie:1', ItemKind.movie);
    await tester.pumpAndSettle();
    for (final k in ['movie:2', 'movie:1', 'movie:2', 'movie:1']) {
      spot.value = _item(k, ItemKind.movie);
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect(tester.takeException(), isNull);
    expect(find.text('Item movie:1'), findsWidgets);
    await tester.pumpAndSettle();
    expect(find.text('Item movie:1'), findsOneWidget);
    expect(find.text('Item movie:2'), findsNothing);
  });

  for (final (form, size) in [
    ('phone', const Size(390, 844)),
    ('desktop', const Size(1280, 800)),
  ]) {
    testWidgets('$form: starts on Home with its rows and Jump in', (
      tester,
    ) async {
      final session = await pump(tester, tv: false, size: size, tmdb: 'k');
      expect(find.byType(HomeScreen), findsOneWidget);
      final lib = session.library! as _Library;
      // No spotlight without a candidate.
      expect(find.byKey(const Key('home.spotlight')), findsNothing);
      // A movie on My list: its row shows (the change reloads the rows).
      session.toggleWatchlist(_item('movie:2', ItemKind.movie));
      await tester.pumpAndSettle();
      // My list's row, and taking the movie off empties it at once.
      expect(
        find.byKey(const Key('home.mylist'), skipOffstage: false),
        findsOneWidget,
      );
      session.toggleWatchlist(_item('movie:2', ItemKind.movie));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('home.mylist'), skipOffstage: false),
        findsNothing,
      );
      final evening = DateTime.now().isBefore(tonight(DateTime.now()));
      expect(lib.askedTonight, evening);
      expect(
        find.byKey(const Key('home.films'), skipOffstage: false),
        findsOneWidget,
      );
      expect(find.text('A film now', skipOffstage: false), findsOneWidget);
      expect(
        find.byKey(const Key('home.sport'), skipOffstage: false),
        findsNothing,
      );
      expect(
        find.byKey(const Key('home.followed'), skipOffstage: false),
        findsNothing,
      );
      expect(lib.sportCalls, 0);
      expect(
        find.byKey(const Key('home.tonight'), skipOffstage: false),
        evening ? findsOneWidget : findsNothing,
      );
      expect(find.byKey(const Key('home.greeting')), findsOneWidget);
      expect(find.text('Favourite channels'), findsOneWidget);
      expect(find.text('Item live:1'), findsOneWidget);
      // Jump in leads the hub (swiped along on a phone; Search everything first), Recently added closes it.
      expect(find.byKey(const Key('home.search')), findsOneWidget);
      for (final key in [
        'home.jump.tv',
        'home.jump.guide',
        'home.jump.movies',
        'home.jump.series',
        'home.jump.mediathek',
        'home.surprise',
        'home.discover',
        'home.multiview',
        'home.week',
      ]) {
        await tester.dragUntilVisible(
          find.byKey(Key(key)),
          find.byKey(const Key('home.jumps')),
          const Offset(-150, 0),
        );
      }
      // Down the rows: new episodes (after a sync found some), "Your matches" (only once something is followed),
      // "Because you watched" named after the title, trending (with a TMDB key), only the air date ahead, and
      // Recently added last.
      final soon = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      lib.list = const [Followed(kind: FollowKind.team, name: 'Nordstadt')];
      lib.sportEvents = [
        SportEvent(
          kind: SportKind.football,
          competition: 'Bundesliga',
          title: 'Nordstadt – Südhafen',
          home: 'Nordstadt',
          away: 'Südhafen',
          start: soon,
          stop: soon + 7200,
          fixture: true,
          followed: true,
          channels: [
            OnNow(
              programme: ProgrammeInfo(
                id: 3,
                channel: 'ch',
                start: soon,
                stop: soon + 7200,
                title: 'Nordstadt – Südhafen',
                subTitle: '',
                desc: '',
                category: 'Sport',
                episode: '',
                icon: '',
              ),
              channel: _item('live:6', ItemKind.live),
            ),
          ],
          maybe: const [],
        ),
        // Another followed fixture on the same programme (a league follow, a conference): no second tile.
        SportEvent(
          kind: SportKind.football,
          competition: 'Bundesliga',
          title: 'Weststadt – Ostdorf',
          home: 'Weststadt',
          away: 'Ostdorf',
          start: soon,
          stop: soon + 7200,
          fixture: true,
          followed: true,
          channels: [
            OnNow(
              programme: ProgrammeInfo(
                id: 3,
                channel: 'ch',
                start: soon,
                stop: soon + 7200,
                title: 'Nordstadt – Südhafen',
                subTitle: '',
                desc: '',
                category: 'Sport',
                episode: '',
                icon: '',
              ),
              channel: _item('live:6', ItemKind.live),
            ),
          ],
          maybe: const [],
        ),
        // Followed without a channel: skipped on Home.
        SportEvent(
          kind: SportKind.football,
          competition: 'Bundesliga',
          title: 'No Channel Match',
          home: 'Nordstadt',
          away: 'Oststadt',
          start: soon,
          stop: soon + 7200,
          fixture: true,
          followed: true,
          channels: const [],
          maybe: const [],
        ),
      ];
      lib.fresh = [_item('episode:5', ItemKind.episode)];
      lib.missedFilms = [
        OnNow(
          programme: const ProgrammeInfo(
            id: 2,
            channel: 'ch',
            start: 0,
            stop: 5400,
            title: 'Missed film',
            subTitle: '',
            desc: '',
            category: 'Spielfilm',
            episode: '',
            icon: '',
          ),
          channel: _item('live:5', ItemKind.live),
        ),
      ];
      // A slow network holds back only its own row.
      final slow = lib.sportWait = Completer<void>();
      session.generation++;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      await tester.pumpAndSettle();
      expect(lib.sportCalls, greaterThan(0));
      expect(
        find.byKey(const Key('home.newEpisodes'), skipOffstage: false),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('home.followed'), skipOffstage: false),
        findsNothing,
      );
      slow.complete();
      await tester.pumpAndSettle();
      for (final key in [
        'home.newEpisodes',
        'home.followed',
        'home.missed',
        'home.because',
        'home.trending',
        'home.comingUp',
        'home.added',
      ]) {
        await tester.dragUntilVisible(
          find.byKey(Key(key)),
          find.byKey(const Key('home')),
          const Offset(0, -300),
        );
        if (key == 'home.followed') {
          expect(
            find.text('Nordstadt – Südhafen', skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.text('No Channel Match', skipOffstage: false),
            findsNothing,
          );
        }
        if (key == 'home.missed') {
          expect(find.text('Missed film', skipOffstage: false), findsWidgets);
        }
        if (key == 'home.because') {
          expect(find.text('Because you watched Item movie:1'), findsOneWidget);
        }
        if (key == 'home.comingUp') {
          await tester.pumpAndSettle();
          expect(
            find.textContaining('S3 E1 · ', skipOffstage: false),
            findsOneWidget,
          );
          expect(
            find.textContaining('S1 E9', skipOffstage: false),
            findsNothing,
          );
        }
      }
      expect(find.byType(SpotBackdrop), findsNothing);
      // A sync, a guide refresh or another profile (a new generation): the rows load again.
      final calls = lib.onNowCalls;
      session.generation++;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      await tester.pump();
      expect(lib.onNowCalls, greaterThan(calls));
      // Movies open as rows here too (A3), without the TV's focused name; the toggle shows the groups instead and
      // is remembered, and back to the rows.
      await tester.pumpAndSettle();
      // The menu's Movies (the rail on desktop, the bar on a phone): Home has scrolled its Jump in away.
      await tester.tap(
        find.descendant(
          of: find.byWidgetPredicate(
            (w) => w is GlassTabBar || w is NavigationRail,
          ),
          matching: find.text('Movies'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rows.movie')), findsOneWidget);
      final phone = form == 'phone';
      // The hero on every form factor: on phones a full-bleed PhoneTitleHero; on desktop SpotHeader.
      if (phone) {
        expect(find.byType(PhoneTitleHero), findsOneWidget);
        expect(find.byKey(const Key('phone.hero')), findsOneWidget);
        expect(find.byType(SpotHeader), findsNothing);
      } else {
        expect(find.byType(SpotHeader), findsOneWidget);
      }
      // The rows' own scrollable (the hero above pushes the chips down on a phone).
      final rowsScroll = find
          .descendant(
            of: find.byKey(const Key('rows.movie')),
            matching: find.byType(Scrollable),
          )
          .first;
      // Built below the view counts as found; centre in the viewport so it clears the phone's floating bars.
      Future<void> reveal(Finder f) async {
        await Scrollable.ensureVisible(tester.element(f), alignment: 0.5);
        await tester.pumpAndSettle();
      }

      // A genre chip opens one list across the groups it spans.
      await tester.scrollUntilVisible(
        find.byKey(const Key('genre.Drama')),
        200,
        scrollable: rowsScroll,
      );
      await reveal(find.byKey(const Key('genre.Drama')));
      await tester.tap(find.byKey(const Key('genre.Drama')));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(AppBar, 'Drama'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      // Libraries: a tile per provider group opens its library page: Newest and Top rated (Xtream Codes), and All
      // titles as chips: A–Z and each decade (movies), which open the list sorted by name with the A–Z rail.
      final tile = find.byKey(const Key('library.g'));
      await tester.scrollUntilVisible(tile, 200, scrollable: rowsScroll);
      await reveal(tile);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(AppBar, 'Group'), findsOneWidget);
      expect(find.text('Newest'), findsOneWidget);
      expect(find.text('Top rated'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('library.facet.1990')),
        200,
        scrollable: find
            .descendant(
              of: find.byKey(const Key('library.rows.g')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await reveal(find.byKey(const Key('library.facet.1990')));
      await tester.tap(find.byKey(const Key('library.facet.1990')));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(AppBar, 'Group · 1990s'), findsOneWidget);
      expect(lib.itemsAsked.last, (lib.decade, ListSort.nameAsc.value, 0));
      await tester.tap(find.byKey(const Key('items.rail.B')));
      await tester.pumpAndSettle();
      expect(lib.itemsAsked.last, (
        lib.decade,
        ListSort.nameAsc.value,
        5,
      ), reason: 'B starts at its offset');
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      if (phone) {
        await tester.tap(find.byKey(const Key('section.menu')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const Key('browse.groups')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rows.movie')), findsNothing);
      expect(lib.setting(key: groupsViewSetting(ItemKind.movie)), 'groups');
      // In provider order the groups stand under their country's header, each country's groups together.
      final at = tester.getTopLeft(find.byKey(const Key('browse.country.AT')));
      final de = tester.getTopLeft(find.byKey(const Key('browse.country.DE')));
      final kids = tester.getTopLeft(find.text('Kids'));
      expect(at.dy < kids.dy && kids.dy < de.dy, isTrue);
      expect(find.byType(Pill), findsNothing);
      if (phone) {
        await tester.tap(find.byKey(const Key('section.menu')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const Key('browse.rows')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rows.movie')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('the spotlight leads Home with its facts, My list and Play', (
    tester,
  ) async {
    tester.view.padding = const FakeViewPadding(top: 40);
    tester.view.viewPadding = const FakeViewPadding(top: 40);
    final session = await pump(
      tester,
      tv: false,
      size: const Size(390, 844),
      spot: _item('movie:3', ItemKind.movie),
    );
    expect(find.byKey(const Key('home.spotlight')), findsOneWidget);
    // Phone hero starts at the very top (behind the status bar); the greeting sits below the 40 px inset.
    expect(tester.getRect(find.byKey(const Key('home.spotlight'))).top, 0);
    expect(
      tester.getRect(find.byKey(const Key('home.greeting'))).top,
      greaterThanOrEqualTo(40),
    );
    expect(find.text('2020 · ★ 7.5 · Drama'), findsOneWidget);
    expect(find.byKey(const Key('spotlight.more')), findsOneWidget);
    // A sync is a ring round Settings here, not the sections' line across the hero.
    session.syncing = true;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    session.notifyListeners();
    await tester.pump();
    expect(find.byKey(const Key('home.syncing')), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    session.syncing = false;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    session.notifyListeners();
    await tester.pumpAndSettle();
    // Not interested is no button here: a long press on the hero has it in the title's menu.
    await tester.longPress(find.text('Item movie:3').first);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('channel.notInterested')), findsOneWidget);
    await tester.tapAt(const Offset(195, 20));
    await tester.pumpAndSettle();
    await tester.drag(find.byKey(const Key('home')), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.drag(find.byKey(const Key('home')), const Offset(0, 300));
    await tester.pumpAndSettle();
    // A sync after launch (a new generation) picks again without the card leaving meanwhile: it used to vanish for
    // the pick's duration, the rows jumping up and back and its trailer's wait starting over.
    final lib = session.library! as _Library;
    final calls = lib.spotCalls;
    for (var i = 0; i < 2; i++) {
      session.generation++;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      await tester.pump();
      expect(find.byKey(const Key('home.spotlight')), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('home.spotlight')), findsOneWidget);
    }
    expect(lib.spotCalls, calls + 2); // it did pick again, each time
    await tester.tap(find.byKey(const Key('details.watchlist')));
    await tester.pumpAndSettle();
    expect(session.watchlist, {'movie:3'});
    expect(
      find.byKey(const Key('home.mylist'), skipOffstage: false),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('spotlight.more')));
    await tester.pumpAndSettle();
    expect(find.text('Item movie:3'), findsWidgets); // its page
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Down from the last section reaches Settings, over what lies below',
    (tester) async {
      // Low enough that the last section starts below the menu's scrolled part, behind Settings.
      tester.view.physicalSize = const Size(960, 150);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final menu = FocusNode();
      addTearDown(menu.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Stack(
            children: [
              // The section under the open menu, with a row nearer to the last section than Settings is.
              Positioned(
                left: 120,
                top: 100,
                child: TextButton(onPressed: () {}, child: const Text('row')),
              ),
              Focus(
                focusNode: menu,
                canRequestFocus: false,
                child: TvMenu(
                  focusNode: menu,
                  selected: 0,
                  onSelect: (_) {},
                  entries: const [
                    (icon: Icons.home, label: 'Home', key: Key('first')),
                    (icon: Icons.tv, label: 'TV', key: Key('second')),
                    (icon: Icons.movie, label: 'Movies', key: Key('last')),
                    (icon: Icons.settings, label: 'Settings', key: Key('gear')),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
      menu.traversalDescendants.first.requestFocus();
      await tester.pumpAndSettle();
      for (final (key, entry) in [
        (LogicalKeyboardKey.arrowDown, 'second'),
        (LogicalKeyboardKey.arrowDown, 'last'),
        (LogicalKeyboardKey.arrowDown, 'gear'),
        (LogicalKeyboardKey.arrowDown, 'gear'),
        (LogicalKeyboardKey.arrowUp, 'last'),
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
        expect(focusIn(find.byKey(Key(entry))), isTrue, reason: entry);
      }
    },
  );

  testWidgets('phone: a finger drags the mark; Settings opens from Home', (
    tester,
  ) async {
    final session = await pump(tester, tv: false, size: const Size(390, 844));
    final bar = find.byType(GlassTabBar);
    Finder tab(String label) =>
        find.descendant(of: bar, matching: find.text(label));
    expect(tab('Mediathek'), findsOneWidget);
    expect(tab('Settings'), findsNothing);
    // The mark follows the finger, and the section changes only where it is let go.
    final mark = find.byKey(const Key('nav.mark'));
    final finger = await tester.startGesture(tester.getCenter(tab('Home')));
    for (final to in ['TV', 'Movies', 'Series']) {
      await finger.moveTo(tester.getCenter(tab(to)));
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        tester.getCenter(mark).dx,
        moreOrLessEquals(tester.getCenter(tab(to)).dx, epsilon: 1),
      );
    }
    expect(find.byType(HomeScreen), findsOneWidget);
    await finger.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('rows.series')), findsOneWidget);
    // Settings: a page of its own from Home's button, and back.
    await tester.tap(tab('Home'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('home.settings')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(HomeScreen), findsOneWidget);
    // Every section has a way there, with the update's dot: its own button, or the lists' ⋮.
    session.updater.available.value = UpdateInfo(
      version: '9.0.0',
      notes: '',
      asset: '',
      size: BigInt.one,
      sha256: '',
      minOs: '',
      url: '',
    );
    await tester.pump();
    final dot = find.byKey(const Key('update.dot'));
    expect(dot, findsOneWidget);
    for (final section in ['TV', 'Movies', 'Series', 'Mediathek']) {
      await tester.tap(tab(section));
      await tester.pumpAndSettle();
      expect(dot, findsOneWidget, reason: section);
    }
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);
  });

  testWidgets(
    'phone: headings, tiles, Jump in and the search field share an edge',
    (tester) async {
      await pump(tester, tv: false, size: const Size(390, 844));
      double left(Finder f) => tester.getTopLeft(f.first).dx;
      expect(left(find.text('Jump in')), 16);
      expect(left(find.byKey(const Key('home.search'))), closeTo(16, 3));
      expect(left(find.text('Favourite channels')), 16);
      expect(
        left(
          find.descendant(
            of: find.byType(ItemCard),
            matching: find.byType(InkWell),
          ),
        ),
        16,
      );
      await tester.tap(
        find.descendant(
          of: find.byType(GlassTabBar),
          matching: find.text('Movies'),
        ),
      );
      await tester.pumpAndSettle();
      expect(left(find.byType(SearchField)), 16);
    },
  );

  for (final (form, size) in [
    ('iPhone', const Size(390, 844)),
    ('iPad', const Size(1180, 820)),
  ]) {
    testWidgets("$form: Apple's tab bar leads, and hides under a sheet", (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      const channel = MethodChannel('gerdtv/glass');
      final bars = <Map<Object?, Object?>>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'bar') bars.add(call.arguments as Map);
        return call.method == 'symbols' ? const <Uint8List?>[] : true;
      });
      final session = await pump(tester, tv: false, size: size);
      expect(bars.last['shown'], isTrue);
      expect(bars.last['top'], form == 'iPad');
      expect(
        [for (final i in bars.last['items']! as List) (i as Map)['label']],
        ['Home', 'TV', 'Movies', 'Series', 'Mediathek'],
      );
      // The user picks Movies on the native bar.
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('tab', 2)),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rows.movie')), findsOneWidget);
      expect(bars.last['selected'], 2);
      // Nothing of Flutter's can lie above the native bar: it goes while a sheet is open.
      showSheet<void>(
        context: session.navigatorKey.currentContext!,
        builder: (_) => const SizedBox(height: 200),
      );
      await tester.pumpAndSettle();
      expect(bars.last['shown'], isFalse);
      session.navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(bars.last['shown'], isTrue);
      await tester.pumpWidget(const SizedBox()); // no bar left behind
      expect(bars.last['shown'], isFalse);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      );
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets(
    'phone: typing in Movies keeps the field mounted and focused; results sit below it',
    (tester) async {
      tester.view.padding = const FakeViewPadding(top: 40);
      tester.view.viewPadding = const FakeViewPadding(top: 40);
      await pump(tester, tv: false, size: const Size(390, 844));
      await tester.tap(
        find.descendant(
          of: find.byType(GlassTabBar),
          matching: find.text('Movies'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('phone.hero')), findsOneWidget);
      final field = find.byKey(const Key('search.movies'));
      await tester.tap(field);
      await tester.pump();
      final editable = find.descendant(
        of: field,
        matching: find.byType(EditableText),
      );
      final before = tester.state<EditableTextState>(editable);
      await tester.enterText(field, 'film');
      await tester.pumpAndSettle();
      final after = tester.state<EditableTextState>(editable);
      expect(identical(before, after), isTrue, reason: 'field not remounted');
      expect(focusIn(field), isTrue, reason: 'focus stays in the field');
      expect(after.widget.controller.text, 'film');
      expect(find.byKey(const Key('phone.hero')), findsNothing);
      final fieldRect = tester.getRect(field);
      final hitRect = tester.getRect(find.text('Clean Film'));
      expect(
        hitRect.top,
        greaterThanOrEqualTo(fieldRect.bottom),
        reason: 'results start below the field',
      );
      await tester.tap(find.byKey(const Key('search.clear')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('phone.hero')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  // A pane beside a list (Settings' category, Live TV's channels): a text field in it keeps its Left (it lost the
  // focus to the list instead of moving the caret), and a pane of only text fields can still be entered (a service's
  // key before anything is set up: the remote could not get in).
  testWidgets('a pane keeps a field\'s Left and can be entered on its field', (
    tester,
  ) async {
    final pane = FocusNode(skipTraversal: true, canRequestFocus: false);
    final tile = FocusNode();
    final field = TextEditingController(text: 'abc');
    addTearDown(pane.dispose);
    addTearDown(tile.dispose);
    addTearDown(field.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => TvScope(tv: true, child: child!),
        home: Scaffold(
          body: Row(
            children: [
              SizedBox(
                width: 200,
                child: TvPaneList(
                  onRight: () => enterPane(pane),
                  child: ListTile(
                    focusNode: tile,
                    title: const Text('Category'),
                    onTap: () {},
                  ),
                ),
              ),
              Expanded(
                child: TvPane(
                  focusNode: pane,
                  back: () => tile,
                  child: TextField(key: const Key('key'), controller: field),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    tile.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('key'))), isTrue);
    field.selection = const TextSelection.collapsed(offset: 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('key'))), isTrue);
    expect(field.selection.baseOffset, 1);
  });

  for (final tv in [true, false]) {
    testWidgets('a sheet on ${tv ? 'a TV' : 'a phone'}', (tester) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var pressed = <String>[];
      // A menu (title, two actions) or a choice (the current one marked), or a confirmation dialog.
      Widget menu({bool current = false}) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const ListTile(title: Text('Title')),
          for (final name in ['First', 'Choice'])
            ListTile(
              key: Key('sheet.$name'),
              title: Text(name),
              selected: current && name == 'Choice',
              onTap: () => pressed.add(name),
            ),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [OpeningFocus()],
          builder: (context, child) => TvScope(tv: tv, child: child!),
          home: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  autofocus: true,
                  onPressed: () => showSheet<void>(
                    context: context,
                    builder: (_) => menu(current: true),
                  ),
                  child: const Text('open'),
                ),
                TextButton(
                  onPressed: () =>
                      showSheet<void>(context: context, builder: (_) => menu()),
                  child: const Text('menu'),
                ),
                TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => AlertDialog(
                      title: const Text('Remove?'),
                      actions: [
                        TextButton(
                          onPressed: () {},
                          child: const Text('Cancel'),
                        ),
                        TextButton(
                          onPressed: () {},
                          child: const Text('Remove'),
                        ),
                      ],
                    ),
                  ),
                  child: const Text('confirm'),
                ),
              ],
            ),
          ),
        ),
      );
      bool focused(Finder f) =>
          FocusManager.instance.primaryFocus?.context?.widget ==
              tester.widget(f) ||
          find
              .ancestor(
                of: find.byWidgetPredicate(
                  (w) =>
                      w == FocusManager.instance.primaryFocus?.context?.widget,
                ),
                matching: f,
              )
              .evaluate()
              .isNotEmpty;
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('Choice'), findsOneWidget);
      if (tv) {
        final panel = tester.getRect(find.byKey(const Key('sheet.panel')));
        expect(panel.right, 960, reason: 'along the right edge');
        expect(panel.height, 540, reason: 'full height');
        // The current choice has the focus, so OK picks it at once.
        expect(focused(find.byKey(const Key('sheet.Choice'))), isTrue);
      } else {
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(focused(find.byKey(const Key('sheet.Choice'))), isFalse);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Choice'), findsNothing, reason: 'Esc closes it');
      if (!tv) return;

      // A menu without a current choice: its first action. Opened by an OK that is still held (as held OK opens an
      // item's menu): its repeats and release press nothing; the next OK does.
      FocusManager.instance.primaryFocus?.unfocus();
      Focus.of(tester.element(find.text('menu'))).requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focused(find.byKey(const Key('sheet.First'))), isTrue);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(pressed, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(pressed, ['First']);
      pressed = [];
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // A confirmation: Cancel, its first action, never the destructive one.
      await tester.tap(find.text('confirm'));
      await tester.pumpAndSettle();
      expect(focused(find.widgetWithText(TextButton, 'Cancel')), isTrue);
    });
  }

  testWidgets(
    'an arrow scrolls a control just clear of the bars over the list, not past it',
    (tester) async {
      final nodes = List.generate(20, (_) => FocusNode());
      addTearDown(() {
        for (final n in nodes) {
          n.dispose();
        }
      });
      const bars = EdgeInsets.only(top: 60, bottom: 80);
      final rows = [
        for (final n in nodes)
          Focus(focusNode: n, child: const SizedBox(height: 50, width: 50)),
      ];
      // A list's rects follow a jump only at the next layout, a SingleChildScrollView's at once.
      for (final list in [
        ListView(padding: bars, children: rows),
        SingleChildScrollView(
          padding: bars,
          child: Column(children: rows),
        ),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: const MediaQueryData(padding: bars),
              child: list,
            ),
          ),
        );
        Rect row(int i) => tester.getRect(
          find.byWidgetPredicate((w) => w is Focus && w.focusNode == nodes[i]),
        );
        revealFocus(nodes[12]);
        await tester.pump();
        expect(row(12).bottom, 600 - bars.bottom, reason: '$list');
        revealFocus(nodes[2]);
        await tester.pump();
        expect(row(2).top, bars.top, reason: '$list');
      }
    },
  );

  testWidgets('phone TV shows On now above group cards; desktop omits it', (
    tester,
  ) async {
    Future<void> openTv() async {
      await tester.tap(
        find.descendant(
          of: find.byWidgetPredicate(
            (w) => w is GlassTabBar || w is NavigationRail,
          ),
          matching: find.text('TV'),
        ),
      );
      await tester.pumpAndSettle();
    }

    final session = await pump(tester, tv: false, size: const Size(390, 844));
    await openTv();
    final onNow = find.byKey(const Key('browse.onNow'));
    expect(onNow, findsOneWidget);
    expect(
      find.descendant(of: onNow, matching: find.text('Item live:1')),
      findsOneWidget,
    );
    final favTile = find.byKey(const Key('browse.favourites'));
    expect(
      tester.getBottomLeft(onNow).dy,
      lessThanOrEqualTo(tester.getTopLeft(favTile).dy),
    );
    final favCard = find.ancestor(of: favTile, matching: find.byType(Card));
    expect(favCard, findsOneWidget);
    expect(
      find.descendant(of: favCard, matching: find.text('1 channel')),
      findsOneWidget,
    );
    final groupTile = find.widgetWithText(ListTile, 'Group');
    final groupCard = find.ancestor(of: groupTile, matching: find.byType(Card));
    expect(groupCard, findsOneWidget);
    expect(
      find.descendant(of: groupCard, matching: find.text('1 channel')),
      findsOneWidget,
    );
    await tester.tap(groupTile);
    await tester.pumpAndSettle();
    expect(find.byType(ItemsScreen), findsOneWidget);
    expect(find.widgetWithText(AppBar, 'Group'), findsOneWidget);
    // A new order chosen inside a group: On now and the cards' logos follow on the way back.
    await tester.tap(find.byKey(const Key('list.sort')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key('sort.${ListSort.nameAsc.value}')));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      (session.library! as _Library).favouritesSort,
      ListSort.nameAsc.value,
    );
    expect(tester.takeException(), isNull);

    await pump(tester, tv: false, size: const Size(1280, 800));
    await openTv();
    expect(find.byKey(const Key('browse.onNow')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'TitleRows skips redundant queries on unrelated notifications and recovers from errors',
    (tester) async {
      final lib = _Library()..failCategories = true;
      final session = Session(appDir: 'unused-by-the-fake')
        ..library = lib
        ..profile = const ProfileInfo(
          id: 'p',
          name: 'Home',
          source: SourceKind.m3UUrl,
          server: 'http://example.invalid',
          userAgent: '',
        );
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TitleRows(session: session, kind: ItemKind.movie),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Error shows EmptyState with Retry instead of an endless skeleton.
      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.byKey(const Key('empty.action')), findsOneWidget);
      expect(find.byType(SkeletonRow), findsNothing);
      lib.failCategories = false;
      await tester.tap(find.byKey(const Key('empty.action')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rows.movie')), findsOneWidget);

      (int, int, int, int, int, int) counts() => (
        lib.categoriesCalls,
        lib.continueWatchingCalls,
        lib.recentlyAddedCalls,
        lib.favouritesCalls,
        lib.watchlistCalls,
        lib.genresCalls,
      );
      final before = counts();

      // Unrelated session notifications and live-channel playback must not re-query Movies rows.
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      session.syncing = true;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      session.syncing = false;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      session.guideGeneration++;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      session.nowPlaying.value = _item('live:1', ItemKind.live);
      session.recentsChanged.value++;
      session.nowPlaying.value = null;
      await tester.pumpAndSettle();
      expect(counts(), before, reason: 'unrelated notifications ask nothing');

      // A generation change keeps showing old rows while the new ones load.
      final nextCats = Completer<List<CategoryInfo>>();
      lib.pendingCategories = nextCats;
      session.generation++;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      await tester.pump();
      expect(
        find.byKey(const Key('rows.movie')),
        findsOneWidget,
        reason: 'old rows stay visible during reload',
      );
      expect(find.byType(SkeletonRow), findsNothing);
      nextCats.complete(const [CategoryInfo(id: 'g', name: 'Group', count: 1)]);
      lib.pendingCategories = null;
      await tester.pumpAndSettle();
      expect(lib.categoriesCalls, before.$1 + 1);

      // Favourites, watchlist, watched, sort setting and a film's saved place each reload once.
      var expected = lib.categoriesCalls;
      session.toggleFavourite(_item('movie:2', ItemKind.movie));
      await tester.pumpAndSettle();
      expect(lib.categoriesCalls, ++expected);

      session.toggleWatchlist(_item('movie:2', ItemKind.movie));
      await tester.pumpAndSettle();
      expect(lib.categoriesCalls, ++expected);

      session.reloadWatched();
      await tester.pumpAndSettle();
      expect(lib.categoriesCalls, ++expected);

      lib.setSetting(key: 'sort_movie_items', value: ListSort.nameAsc.value);
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      await tester.pumpAndSettle();
      expect(lib.categoriesCalls, ++expected);

      session.progressChanged.value++; // a film's place was saved
      await tester.pumpAndSettle();
      expect(lib.categoriesCalls, ++expected);
    },
  );

  testWidgets(
    'HomeScreen shows skeletons then retries errors, and stream start/stop refreshes only playback rows',
    (tester) async {
      final firstLoad = Completer<List<ResumeItem>>();
      final lib = _Library()..pendingContinueWatching = firstLoad;
      final session = Session(appDir: 'unused-by-the-fake')
        ..library = lib
        ..profile = const ProfileInfo(
          id: 'p',
          name: 'Home',
          source: SourceKind.xtream,
          server: 'http://example.invalid',
          userAgent: '',
        );
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: HomeScreen(session: session, jumps: const []),
          ),
        ),
      );
      await tester.pump();
      // While the first load runs: SkeletonRows show instead of a blank body.
      expect(find.byType(SkeletonRow), findsWidgets);
      expect(find.byType(EmptyState), findsNothing);

      // First load fails: EmptyState with Retry shows.
      firstLoad.completeError('home load failed');
      await tester.pumpAndSettle();
      expect(find.byType(SkeletonRow), findsNothing);
      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.byKey(const Key('empty.action')), findsOneWidget);

      // Tapping Retry loads the rows.
      lib.pendingContinueWatching = null;
      await tester.tap(find.byKey(const Key('empty.action')));
      await tester.pumpAndSettle();
      expect(find.byType(EmptyState), findsNothing);
      expect(find.byType(SkeletonRow), findsNothing);
      expect(find.text('Favourite channels'), findsOneWidget);

      (int, int, int, int, int, int, int) otherCounts() => (
        lib.favouritesCalls,
        lib.watchlistCalls,
        lib.onNowCalls,
        lib.recentlyAddedCalls,
        lib.missedCalls,
        lib.sportCalls,
        lib.spotCalls,
      );
      final baseResume = lib.continueWatchingCalls;
      final baseRecent = lib.recentChannelsCalls;
      final baseOther = otherCounts();
      lib.nowNextAsked.clear();

      // Unrelated session notifications ask the library nothing.
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      session.syncing = true;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      session.guideRefreshing = true;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      await tester.pumpAndSettle();
      expect(lib.continueWatchingCalls, baseResume);
      expect(lib.recentChannelsCalls, baseRecent);
      expect(otherCounts(), baseOther);
      expect(lib.nowNextAsked, isEmpty);

      // What was played refreshes only continueWatching, recentChannels and newEpisodes, not the other ~12 queries
      // (Session's MediaCard asks nowNext for the playing live channel itself, not Home's favourite channels).
      session.nowPlaying.value = _item('live:2', ItemKind.live);
      session.recentsChanged.value++;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('home.jump.playing')), findsOneWidget);
      expect(lib.continueWatchingCalls, baseResume + 1);
      expect(lib.recentChannelsCalls, baseRecent + 1);
      expect(otherCounts(), baseOther);
      expect(
        lib.nowNextAsked.any((keys) => keys.contains('live:1')),
        isFalse,
        reason: 'favourite channels now/next not re-queried on playback change',
      );

      session.nowPlaying.value = null;
      session.progressChanged.value++;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('home.jump.playing')), findsNothing);
      expect(lib.continueWatchingCalls, baseResume + 2);
      expect(lib.recentChannelsCalls, baseRecent + 2);
      expect(otherCounts(), baseOther);

      // A minute later the film still runs: nothing is asked. A new guide loads the rows again; once a film shown as
      // running has ended, the next minute does.
      await tester.pump(const Duration(minutes: 1));
      expect(otherCounts(), baseOther);
      lib.filmRuns = 0;
      var onNow = lib.onNowCalls;
      session.guideGeneration++;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      await tester.pumpAndSettle();
      expect(lib.onNowCalls, greaterThan(onNow), reason: 'a new guide');
      onNow = lib.onNowCalls;
      lib.filmRuns = 3600;
      await tester.pump(const Duration(minutes: 1));
      await tester.pumpAndSettle();
      expect(lib.onNowCalls, greaterThan(onNow), reason: 'the film ended');
    },
  );

  testWidgets(
    'a series stands in Continue watching once, and its menu takes it off',
    (tester) async {
      ItemInfo episode(String series, int n) => ItemInfo(
        key: 'episode:$series$n',
        kind: ItemKind.episode,
        name: 'Show $series E$n',
        category: 'series:$series',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      final session = await pump(
        tester,
        tv: false,
        size: const Size(1200, 2000),
      );
      final lib = session.library! as _Library
        ..resume = [
          ResumeItem(item: episode('a', 2), position: 0, duration: 0),
          ResumeItem(
            item: episode('c', 4),
            position: 1500,
            duration: 2800,
            show_: 'Long Show',
            season: 1,
            episode: 4,
          ),
          ResumeItem(
            item: episode('d', 1),
            position: 0,
            duration: 0,
            show_: 'Other Show',
            season: 2,
            episode: 1,
            newSeason: true,
          ),
        ]
        ..fresh = [episode('a', 5), episode('b', 1)];
      session.groupsChanged(); // Home loads again
      await tester.pumpAndSettle();
      expect(find.text('Show a E2'), findsOneWidget);
      expect(find.text('Show a E5'), findsNothing, reason: 'has its tile');
      expect(find.text('Show b E1'), findsOneWidget);
      // A tile names the series, then the episode and what's left or why it is there (kept whole on a narrow tile).
      String line(String s) => s.replaceAll(' ', '\u00a0');
      for (final text in [
        line('Next episode'), // no numbers known
        'Long Show',
        '${line('S1 E4 ·')} ${line('21 min left')}',
        'Other Show',
        '${line('S2 E1 ·')} ${line('New season')}',
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      // Started: its menu also plays it from the start.
      final fromStart = find.byKey(const Key('channel.fromStart'));
      await tester.longPress(find.text('Long Show'));
      await tester.pumpAndSettle();
      expect(fromStart, findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Show a E2'));
      await tester.pumpAndSettle();
      expect(fromStart, findsNothing);
      await tester.tap(find.byKey(const Key('channel.forgetWatched')));
      await tester.pumpAndSettle();
      expect(lib.forgotten, ['episode:a2']);
      expect(find.text('Show a E2'), findsNothing);
      // Marked as watched anywhere: the row asks for the next episode.
      final asked = lib.continueWatchingCalls;
      session.watchedChanged.value++;
      await tester.pumpAndSettle();
      expect(lib.continueWatchingCalls, asked + 1);
    },
  );

  for (final tv in [true, false]) {
    testWidgets(
      'a guide update adds a row: the focus stays on its tile (${tv ? 'TV' : 'desktop'})',
      (tester) async {
        final session = await pump(
          tester,
          tv: tv,
          size: tv ? const Size(960, 540) : const Size(1280, 800),
        );
        final lib = session.library! as _Library..noGuide = true;
        void newGuide() {
          session.guideGeneration++;
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          session.notifyListeners();
        }

        newGuide();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('home.films')), findsNothing);
        final tile = find.byKey(const Key('item.movie:7'));
        if (tv) await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight); // in
        for (var i = 0; i < 60 && !focusIn(tile); i++) {
          await tester.sendKeyEvent(
            tv ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.tab,
          );
          await tester.pumpAndSettle();
        }
        expect(focusIn(tile), isTrue);
        final node = FocusManager.instance.primaryFocus;
        lib.noGuide = false;
        newGuide();
        await tester.pumpAndSettle();
        expect(lib.onNowCalls, isPositive);
        expect(FocusManager.instance.primaryFocus, same(node));
        expect(focusIn(tile), isTrue);
      },
    );
  }

  testWidgets('TV Search focuses guide search field when TV shows the guide', (
    tester,
  ) async {
    await pump(tester, guide: true);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp); // Search, above Home
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(focusIn(find.byKey(const Key('search.guide'))), isTrue);
    expect(find.byKey(const Key('search.live')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Right from the menu goes back into a search', (tester) async {
    await pump(tester);
    // Onto the first result, which stands where TV's group picker was; into the field when nothing was found.
    for (final (page, section, query, to) in [
      ('tv', 'live', 'item', 'item.movie:9'),
      ('movies', 'movies', 'nothing', 'search.movies'),
    ]) {
      await tester.tap(find.byKey(Key('tv.menu.$page')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(Key('search.$section')), query);
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(focusIn(find.byKey(const Key('tv.menu'))), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(seconds: 4)); // the wait for a control
      await tester.pumpAndSettle();
      expect(focusIn(find.byKey(Key(to))), isTrue, reason: page);
    }
  });

  testWidgets('/, Ctrl+F and typing on Home open SearchAllScreen', (
    tester,
  ) async {
    await pump(tester, tv: false, size: const Size(1280, 800));
    expect(find.byType(HomeScreen), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.slash);
    await tester.pumpAndSettle();
    expect(find.byType(SearchAllScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byType(SearchAllScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'a');
    await tester.pumpAndSettle();
    expect(find.byType(SearchAllScreen), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('searchAll.field')))
          .controller!
          .text,
      'a',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'ItemsScreen shows EmptyState for an empty group and Retry on a failed load',
    (tester) async {
      final lib = _Library()..itemsEmpty = true;
      final session = Session(appDir: 'unused-by-the-fake')..library = lib;
      const group = CategoryInfo(id: 'g', name: 'Group', count: 0);
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: ItemsScreen(
            session: session,
            kind: ItemKind.live,
            group: group,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.text('Nothing in this group.'), findsOneWidget);

      // Failed page load resets loading and shows EmptyState with Retry that recovers.
      lib
        ..itemsEmpty = false
        ..itemsFail = true;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: ItemsScreen(
            key: const ValueKey('retry'),
            session: session,
            kind: ItemKind.live,
            group: group,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.textContaining('catalogue offline'), findsOneWidget);
      expect(find.byKey(const Key('empty.action')), findsOneWidget);

      lib.itemsFail = false;
      await tester.tap(find.byKey(const Key('empty.action')));
      await tester.pumpAndSettle();
      expect(find.byType(EmptyState), findsNothing);
      expect(find.byKey(const Key('item.live:1')), findsOneWidget);

      // A rename or a new order while the first page loads: asked again once it is in.
      lib.pendingItems = Completer<void>();
      lib.itemsAsked.clear();
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: ItemsScreen(
            key: const ValueKey('reorder'),
            session: session,
            kind: ItemKind.live,
            group: group,
          ),
        ),
      );
      session.orderChanged.value++;
      await tester.pump();
      expect(lib.itemsAsked, hasLength(1));
      lib.pendingItems!.complete();
      lib.pendingItems = null;
      await tester.pumpAndSettle();
      expect(lib.itemsAsked, hasLength(2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'home.surprise opens the What should I watch? sheet, picks by mood and time, and opens the title',
    (tester) async {
      useFakeCore();
      final lib = _Library()
        ..pickResults = [
          Pick(item: _item('movie:42', ItemKind.movie), durationSecs: 5100),
        ];
      final session = Session(appDir: 'unused')..library = lib;
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: gerdTheme(Brightness.dark),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: HomeScreen(session: session, jumps: const []),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.byKey(const Key('home.surprise')),
        find.byKey(const Key('home.jumps')),
        const Offset(-150, 0),
      );
      expect(find.text('What should I watch?'), findsOneWidget);
      await tester.tap(find.byKey(const Key('home.surprise')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('pick.sheet')), findsOneWidget);

      // Series hides the time chips; switching back to Movies restores them.
      await tester.tap(find.byKey(const Key('pick.kind.series')));
      await tester.pump();
      expect(find.byKey(const Key('pick.time.90')), findsNothing);
      await tester.tap(find.byKey(const Key('pick.kind.movie')));
      await tester.pump();
      expect(find.byKey(const Key('pick.time.90')), findsOneWidget);

      // Pick Funny, up to 90 min -> shows poster + runtime and switches button to "Pick again".
      await tester.tap(find.byKey(const Key('pick.mood.funny')));
      await tester.tap(find.byKey(const Key('pick.time.90')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('pick.go')));
      await tester.pumpAndSettle();
      expect(lib.pickCalls, [(ItemKind.movie, Mood.funny, 90, 3)]);
      expect(find.text('Item movie:42'), findsOneWidget);
      expect(find.text('1 h 25 min'), findsOneWidget);
      expect(find.text('Pick again'), findsOneWidget);

      // Nothing found shows the existing surpriseNone message.
      lib.pickResults = const [];
      await tester.tap(find.byKey(const Key('pick.go')));
      await tester.pumpAndSettle();
      expect(lib.pickCalls.length, 2);
      expect(find.text('Nothing left to pick here'), findsOneWidget);

      // Pick again with a result and tap the poster -> closes sheet and opens the title's page.
      lib.pickResults = [
        Pick(item: _item('movie:42', ItemKind.movie), durationSecs: 5100),
      ];
      await tester.tap(find.byKey(const Key('pick.go')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('item.movie:42')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('pick.sheet')), findsNothing);
      expect(find.text('Item movie:42'), findsOneWidget);
    },
  );

  testWidgets(
    'LibraryScreen shows EmptyState with Retry on error and recovers',
    (tester) async {
      useFakeCore();
      final lib = _Library()..failFacets = true;
      final session = Session(appDir: '/nonexistent')..library = lib;
      addTearDown(session.dispose);
      const group = CategoryInfo(
        id: 'g',
        name: 'Group',
        count: 50,
        title: 'Group',
        country: '',
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: LibraryScreen(
            session: session,
            kind: ItemKind.movie,
            group: group,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SkeletonRow), findsNothing);
      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.textContaining('disk error'), findsOneWidget);

      lib.failFacets = false;
      await tester.tap(find.byKey(const Key('empty.action')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('library.rows.g')), findsOneWidget);
    },
  );
}
