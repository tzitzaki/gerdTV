// New, because nothing owned linking a service: Settings → Account links Premiumize with a key only once
// Premiumize accepted it (a refused one shows the reason and stores nothing), keeps the token per profile in the
// secure storage, and unlinks; sizes read in metric units.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/premiumize_library.dart';
import 'package:gerdtv/screens/premiumize_screen.dart';
import 'package:gerdtv/screens/shell.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';
import 'support/memory_secrets.dart';

PmFile _file(String id, String name, int at) => PmFile(
  id: id,
  name: name,
  path: name,
  size: BigInt.from(1000000000),
  createdAt: at,
);

/// The cloud as the core sorts it: a film and a series of two episodes, one of them started, one watched.
class _Cloud extends Fake implements Library {
  int asked = 0;

  @override
  Future<PmLibrary> pmLibrary({required String token}) async {
    asked++;
    return PmLibrary(
      movies: [
        PmMovie(
          title: 'A Film',
          year: 2019,
          foreign: false,
          file: _file('f1', 'A.Film.2019.mkv', 30),
        ),
        // The newest, but in a language the user doesn't speak.
        PmMovie(
          title: 'Piękni',
          foreign: true,
          file: _file('f9', 'Piekni.mkv', 40),
        ),
      ],
      shows: [
        PmShow(
          title: 'Dark',
          foreign: false,
          added: 20,
          episodes: [
            PmEpisode(
              season: 1,
              episode: 1,
              file: _file('e1', 'Dark.S01E01.mkv', 10),
            ),
            PmEpisode(
              season: 1,
              episode: 2,
              file: _file('e2', 'Dark.S01E02.mkv', 20),
            ),
          ],
        ),
      ],
    );
  }

  @override
  List<PmResume> pmResume() => const [
    PmResume(key: 'premiumize:e2', position: 600, duration: 2400),
    PmResume(key: 'premiumize:gone', position: 600, duration: 2400),
  ];

  int resumesRead = 0;

  @override
  List<PmResume> resumes() {
    resumesRead++;
    return pmResume();
  }

  @override
  List<String> watchedKeys() => ['premiumize:e1'];

  @override
  List<String> favouriteKeys() => const [];
}

void main() {
  setUpAll(useFakeCore);

  // New, because nothing owned the cloud as a library: films and series in rows (Recently added newest first), a
  // started episode in Continue watching (a file gone from the cloud left out), a series opening its episodes by
  // season with the watched one marked and the started one's progress, and one listall shared until a pull.
  // Extended: where a started file stopped, on its tile and in the episodes; a series counts its watched episodes;
  // the Folders list marks watched and started files too.
  testWidgets('the cloud as a library', (tester) async {
    // Tall enough for every row at once.
    tester.view.physicalSize = const Size(1000, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final cloud = _Cloud();
    final query = TextEditingController();
    addTearDown(query.dispose);
    final session = Session(secrets: MemorySecrets(), appDir: '/nonexistent')
      ..library = cloud
      ..premiumizeToken = 't';
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: PremiumizeLibraryScreen(session: session, query: query),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final row in ['new', 'movies', 'series']) {
      expect(find.byKey(Key('premiumize.row.$row')), findsOneWidget);
    }
    expect(find.text('Continue watching'), findsOneWidget);
    // Recently added (each tile's first copy): the film (30) before the series (its newest episode, 20), the
    // foreign film (40) last; Continue watching: episode 2.
    double x(String key) =>
        tester.getTopLeft(find.byKey(ValueKey(key)).first).dx;
    expect(x('premiumize:f1'), lessThan(x('pmshow:Dark')));
    expect(x('pmshow:Dark'), lessThan(x('premiumize:f9')));
    expect(find.byKey(const ValueKey('premiumize:e2')), findsOneWidget);
    expect(find.byKey(const ValueKey('premiumize:gone')), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('premiumize:e2')),
        matching: find.text('Stopped at 10:00'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('pmshow:Dark')).first,
        matching: find.text('1 of 2 watched'),
      ),
      findsOneWidget,
    );

    // Its search finds films and series by every word of the title; Clear brings the rows back.
    final field = find.byKey(const Key('premiumize.search'));
    Finder found(String key) => find.descendant(
      of: find.byKey(const Key('premiumize.results')),
      matching: find.byKey(ValueKey(key)),
    );
    await tester.enterText(field, 'film a');
    await tester.pumpAndSettle();
    expect(found('premiumize:f1'), findsOneWidget);
    expect(found('pmshow:Dark'), findsNothing);
    await tester.enterText(field, 'nothing here');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('premiumize.results')), findsNothing);
    await tester.tap(find.byKey(const Key('search.clear')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('pmshow:Dark')).first);
    await tester.pumpAndSettle();
    expect(find.text('Season 1'), findsOneWidget);
    final watched = find.byKey(const Key('premiumize.episode.e1'));
    expect(
      find.descendant(
        of: watched,
        matching: find.byIcon(Icons.check_circle_outline),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('premiumize.episode.e2')),
        matching: find.text('Stopped at 10:00'),
      ),
      findsOneWidget,
    );
    expect(cloud.asked, 1);
    await tester.runAsync(() => session.cloudLibrary());
    expect(cloud.asked, 1, reason: 'shared until a pull');
    await tester.runAsync(() => session.cloudLibrary(fresh: true));
    expect(cloud.asked, 2);

    // The times are read once, and again after the core changed them (Remove from history, a sync, an import).
    final reads = cloud.resumesRead;
    session.resumes;
    expect(cloud.resumesRead, reads);
    session.forgotWatched();
    session.resumes;
    expect(cloud.resumesRead, reads + 1);

    // Folders: the same marks by the file's id.
    PmEntry file(String id) => PmEntry(
      id: id,
      name: '$id.mkv',
      folder: false,
      size: BigInt.from(1000000000),
      playable: true,
      link: 'http://example.invalid/$id',
    );
    useFakeCore().folder = [file('e1'), file('e2'), file('f1')];
    addTearDown(() => useFakeCore().folder = []);
    await tester.pumpWidget(
      MaterialApp(
        key: const Key('folders'), // a new app: the episodes page above leaves
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: PremiumizeScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();
    Finder entry(String id, Finder f) => find.descendant(
      of: find.byKey(Key('premiumize.entry.$id')),
      matching: f,
    );
    expect(entry('e1', find.byIcon(Icons.check_circle_outline)), findsOne);
    expect(entry('e2', find.text('Stopped at 10:00')), findsOne);
    expect(entry('f1', find.text('1.0 GB')), findsOne);
    expect(entry('f1', find.byIcon(Icons.check_circle_outline)), findsNothing);
  });

  testWidgets('link with a key, refused key, unlink', (tester) async {
    final secrets = MemorySecrets();
    final session = Session(secrets: secrets, appDir: '/nonexistent')
      ..profile = const ProfileInfo(
        id: 'p1',
        name: 'P',
        source: SourceKind.xtream,
        server: 'http://p.example.invalid',
        userAgent: '',
      );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(body: PremiumizeSettings(session: session)),
      ),
    );
    // The code login needs the user's own client id (none ships with gerdTV): it shows once one is typed.
    final code = find.byKey(const Key('premiumize.code'));
    expect(code, findsNothing);
    await tester.enterText(find.byKey(const Key('premiumize.clientId')), 'id');
    await tester.pump();
    expect(code, findsOneWidget);
    await tester.runAsync(() => session.setPremiumizeApp(' my-id '));
    expect(secrets.services, {'premiumize-app.p1': 'my-id'});
    await tester.runAsync(() => session.setPremiumizeApp(''));
    expect(secrets.services, isEmpty);

    final key = find.byKey(const Key('premiumize.key'));
    await tester.enterText(key, 'bad');
    await tester.tap(find.byKey(const Key('premiumize.link')));
    await tester.pumpAndSettle();
    expect(find.textContaining('authentication_failed'), findsOneWidget);
    expect(secrets.services, isEmpty, reason: 'a refused key is not stored');

    await tester.enterText(key, ' good-key ');
    await tester.tap(find.byKey(const Key('premiumize.link')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('premiumize.linked')), findsOneWidget);
    expect(secrets.services, {'premiumize.p1': 'good-key'});
    expect(session.premiumizeToken, 'good-key');
    // Linked, it is a section of its own after Series.
    expect(shellPages(provider: true, premiumize: true).map((p) => p.name), [
      'home',
      'tv',
      'movies',
      'series',
      'mediathek',
      'premiumize',
      'settings',
    ]);
    expect(
      shellPages(provider: true, premiumize: false),
      isNot(contains(ShellPage.premiumize)),
    );
    await tester.tap(find.byKey(const Key('premiumize.unlink')));
    await tester.pumpAndSettle();
    expect(secrets.services, isEmpty);
    expect(find.byKey(const Key('premiumize.key')), findsOneWidget);
  });
}
