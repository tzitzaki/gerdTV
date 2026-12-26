// New, because nothing owns search everything: one field lists the catalogue's hits grouped by kind (channels,
// movies, series, episodes) and the guide's programmes at once, and after a pause TMDB's people (with a key) and the
// Premiumize cloud's playable files (while linked) and the Mediathek's films; a cleared field empties the page.
// The Mediathek's own page (the same service, browsed) is checked here too, and a phone's remote typing into it.
// Extended: no "nothing found" while local or debounced remote searches run (loading bar shows, errors end loading),
// plus the shared Clear and Android voice buttons.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/platform/platform_bridge.dart';
import 'package:gerdtv/screens/mediathek_search.dart';
import 'package:gerdtv/screens/search_all_screen.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/mediathek.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart';
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

ItemInfo item(String key, ItemKind kind) => ItemInfo(
  key: key,
  kind: kind,
  name: 'Tatort $key',
  category: 'g',
  logo: '',
  archiveDays: 0,
  group: '',
);

MediathekFilm film(int i, String channel) => MediathekFilm(
  id: 'f$i',
  channel: channel,
  topic: 'Tatort',
  title: 'Tatort film $i',
  description: 'About it.',
  timestamp: 1700000000,
  duration: 5400,
  url: 'https://cdn.example.invalid/$i.mp4',
  website: '',
);

class _Library extends Fake implements Library {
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
    hits: [
      item('live:1', ItemKind.live),
      item('movie:1', ItemKind.movie),
      item('episode:1', ItemKind.episode),
    ],
    counts: const [],
    groups: const [],
  );

  @override
  Future<List<ProgrammeHit>> searchProgrammes({
    required String query,
    required int limit,
    required ProgrammeWhen when,
    String? category,
  }) async => when == ProgrammeWhen.live
      ? [
          ProgrammeHit(
            programme: const ProgrammeInfo(
              id: 1,
              channel: 'c',
              start: 0,
              stop: 3600,
              title: 'Tatort live',
              subTitle: '',
              desc: '',
              category: '',
              episode: '',
              icon: '',
            ),
            item: item('live:1', ItemKind.live),
          ),
        ]
      : const [];
}

void main() {
  testWidgets('search everything: every kind, then people and the cloud', (
    tester,
  ) async {
    final core = useFakeCore()
      ..people = const [
        PersonInfo(id: 7, name: 'Tatort Kommissar', role: 'Acting'),
      ]
      ..cloud = [
        PmEntry(
          id: 'f1',
          name: 'Tatort.mkv',
          folder: false,
          size: BigInt.one,
          playable: true,
          link: 'https://example.invalid/f1',
        ),
        PmEntry(
          id: 'f2',
          name: 'Tatort.txt',
          folder: false,
          size: BigInt.one,
          playable: false,
          link: '',
        ),
      ]
      ..films = [film(1, 'ARD')];
    // Tall enough for every group at once.
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final session = Session(appDir: 'unused-by-the-fake')
      ..library = _Library()
      ..tmdbKey = 'k'
      ..premiumizeToken = 't';
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: SearchAllScreen(session: session),
      ),
    );
    await tester.enterText(find.byKey(const Key('searchAll.field')), 'tat');
    await tester.pump();
    for (final label in ['TV', 'Movies', 'Episodes', 'Programmes']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('Series'), findsNothing, reason: 'no series hit');
    expect(find.text('Tatort live'), findsOneWidget);
    expect(find.text('People'), findsNothing, reason: 'after a pause');
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Tatort Kommissar'), findsOneWidget);
    expect(find.text('Tatort.mkv'), findsOneWidget);
    expect(find.text('Tatort.txt'), findsNothing, reason: 'nothing to play');
    expect(find.text('Tatort film 1'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('searchAll.field')), '');
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Tatort Kommissar'), findsNothing);
    expect(core.people, isNotEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a phone\'s remote types: the page opens with the text, then follows it',
    (tester) async {
      useFakeCore();
      final session = Session(appDir: 'unused-by-the-fake')
        ..library = _Library();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: session.navigatorKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const SizedBox(),
        ),
      );
      await session.remote.handle('{"c":"search","q":"Tat"}');
      await tester.pumpAndSettle();
      expect(find.text('Tatort movie:1'), findsOneWidget, reason: 'searched');
      await session.remote.handle('{"c":"search","q":"Tatort"}');
      await tester.pumpAndSettle();
      expect(
        find.byType(SearchAllScreen),
        findsOneWidget,
        reason: 'no second page',
      );
      expect(find.text('Tatort'), findsOneWidget, reason: 'the field follows');
      session.navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(
        session.typeSearch,
        isNull,
        reason: 'the next one opens a page again',
      );
    },
  );

  testWidgets('the Mediathek: newest first, a broadcaster, More, a failure', (
    tester,
  ) async {
    final core = useFakeCore()
      ..films = [
        for (var i = 0; i < MediathekResults.page; i++) film(i, 'ARD'),
        film(99, 'ZDF'),
      ];
    final query = TextEditingController();
    addTearDown(query.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: MediathekResults(
            session: Session(appDir: 'unused-by-the-fake'),
            query: query,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Opened: the newest films, no query, a full page so More follows.
    expect(core.mediathekCalls.last, ('', null, 0));
    expect(find.text('Tatort film 0'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const Key('mediathek.more')),
      300,
      scrollable: find.descendant(
        of: find.byKey(const Key('mediathek.films')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.ensureVisible(find.byKey(const Key('mediathek.more')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('mediathek.more')));
    await tester.pumpAndSettle();
    expect(core.mediathekCalls.last, ('', null, MediathekResults.page));
    expect(find.byKey(const Key('mediathek.more')), findsNothing);
    // A broadcaster narrows it; typing searches after a pause, within it.
    await tester.tap(find.byKey(const Key('mediathek.channel.ZDF')));
    await tester.pumpAndSettle();
    expect(find.text('Tatort film 99'), findsOneWidget);
    expect(find.text('Tatort film 0'), findsNothing);
    query.text = 'krimi';
    await tester.pump(const Duration(milliseconds: 500));
    expect(core.mediathekCalls.last, ('krimi', 'ZDF', 0));
    // Down: the error and Retry, which asks again.
    core.mediathekDown = true;
    await tester.tap(find.byKey(const Key('mediathek.channel.all')));
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 503'), findsOneWidget);
    core.mediathekDown = false;
    await tester.tap(find.byKey(const Key('empty.action')));
    await tester.pumpAndSettle();
    expect(find.text('Tatort film 0'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'loading hides "nothing found" until local and remote settle, errors end loading, clear and voice work',
    (tester) async {
      final core = useFakeCore()
        ..people = const []
        ..cloud = const []
        ..films = const [];
      final localGate = Completer<SearchPage>();
      final lib = _PendingLibrary(localGate);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        PlatformBridge.channel,
        (call) async => switch (call.method) {
          'voiceAvailable' => true,
          'listen' => 'spoken',
          _ => null,
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          PlatformBridge.channel,
          null,
        ),
      );
      final session = Session(appDir: 'unused-by-the-fake')..library = lib;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: SearchAllScreen(session: session),
        ),
      );
      await tester.pump();
      // Empty field with Android voice recognizer available shows the mic button.
      expect(find.byKey(const Key('search.voice')), findsOneWidget);
      expect(find.byKey(const Key('search.clear')), findsNothing);

      // Typing a 3+ letter query starts local search and schedules debounced remote search.
      core.mediathekDown = true; // remote error must still end loading
      addTearDown(() => core.mediathekDown = false);
      await tester.enterText(find.byKey(const Key('searchAll.field')), 'zzz');
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.byType(EmptyState), findsNothing);
      expect(find.byKey(const Key('search.clear')), findsOneWidget);
      expect(find.byKey(const Key('search.voice')), findsNothing);

      // Local completes empty, but debounced remote hasn't fired yet: still loading, no "nothing found".
      localGate.complete(
        SearchPage(
          seq: BigInt.one,
          hits: const [],
          counts: const [],
          groups: const [],
        ),
      );
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.byType(EmptyState), findsNothing);

      // Remote runs after the debounce and fails (HTTP 503): error ends loading and EmptyState shows.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byType(EmptyState), findsOneWidget);

      // Clear resets the field and brings back the voice button.
      await tester.tap(find.byKey(const Key('search.clear')));
      await tester.pump();
      expect(find.byType(EmptyState), findsNothing);
      expect(find.byKey(const Key('search.voice')), findsOneWidget);

      // Voice fills the field and triggers search.
      core.mediathekDown = false;
      await tester.tap(find.byKey(const Key('search.voice')));
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('searchAll.field')))
            .controller!
            .text,
        'spoken',
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    },
  );
}

class _PendingLibrary extends Fake implements Library {
  _PendingLibrary(this.first);
  final Completer<SearchPage> first;

  @override
  Future<SearchPage> search({
    required BigInt seq,
    required String query,
    required List<ItemKind> kinds,
    String? category,
    required int limit,
    required int offset,
  }) => first.isCompleted
      ? Future.value(
          SearchPage(
            seq: seq,
            hits: const [],
            counts: const [],
            groups: const [],
          ),
        )
      : first.future;

  @override
  Future<List<ProgrammeHit>> searchProgrammes({
    required String query,
    required int limit,
    required ProgrammeWhen when,
    String? category,
  }) async => const [];
}
