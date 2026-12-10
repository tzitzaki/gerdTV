// New, because nothing owns Discover: TMDB's trending titles show as posters, the catalogue's with a check; a genre
// chip asks for that genre; a title from elsewhere opens a sheet with its plot and where it streams (JustWatch
// credited), and nothing asks TMDB without a key (Home hides the entry then: tv_layout_test).

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/discover_screen.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

DiscoverTitle title(int id, String name, {ItemInfo? item}) => DiscoverTitle(
  id: BigInt.from(id),
  series: false,
  title: name,
  year: 2024,
  poster: '',
  plot: 'Plot of $name.',
  rating: 7.1,
  item: item,
);

class _Library extends Fake implements Library {
  /// The genres Discover asked for, in order (null: trending).
  final asked = <int?>[];

  @override
  Future<List<TmdbGenre>> tmdbGenres({
    required String tmdbKey,
    required bool series,
    required String language,
  }) async => const [TmdbGenre(id: 18, name: 'Drama')];

  @override
  Future<List<DiscoverTitle>> discover({
    required String tmdbKey,
    required bool series,
    int? genre,
    required String language,
  }) async {
    asked.add(genre);
    return genre == null
        ? [
            title(
              1,
              'Here',
              item: const ItemInfo(
                key: 'movie:1',
                kind: ItemKind.movie,
                name: 'Here',
                category: 'g',
                logo: '',
                archiveDays: 0,
                group: '',
              ),
            ),
            title(2, 'Elsewhere'),
          ]
        : const [];
  }

  @override
  Future<WatchInfo?> watchById({
    required String tmdbKey,
    required bool series,
    required BigInt id,
    required String region,
  }) async => const WatchInfo(
    link: 'https://example.invalid/watch',
    services: [WatchService(name: 'Flix', logo: '', kind: 'stream')],
  );
}

void main() {
  setUpAll(useFakeCore);

  testWidgets('Discover: trending, a genre, a title from elsewhere', (
    tester,
  ) async {
    // A device country, so the sheet asks where to watch.
    tester.platformDispatcher.localesTestValue = const [Locale('en', 'DE')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    final lib = _Library();
    final session = Session(appDir: 'unused-by-the-fake')
      ..library = lib
      ..tmdbKey = 'k';
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: DiscoverScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Here (2024)'), findsOneWidget);
    expect(find.byKey(const Key('discover.have')), findsOneWidget);
    // A title from elsewhere: its sheet with the plot and the service.
    await tester.tap(find.text('Elsewhere (2024)'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('discover.sheet')), findsOneWidget);
    expect(find.text('Plot of Elsewhere.'), findsOneWidget);
    expect(find.byTooltip('Flix'), findsOneWidget);
    expect(find.text('Streaming data by JustWatch'), findsOneWidget);
    Navigator.of(tester.element(find.byKey(const Key('discover.sheet')))).pop();
    await tester.pumpAndSettle();
    // A genre chip asks for that genre.
    await tester.tap(find.byKey(const Key('discover.genre.18')));
    await tester.pumpAndSettle();
    expect(lib.asked.last, 18);
    expect(find.text('TMDB lists nothing here.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
