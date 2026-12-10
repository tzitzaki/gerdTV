// New, because nothing owns search everything: one field lists the catalogue's hits grouped by kind (channels,
// movies, series, episodes) and the guide's programmes at once, and after a pause TMDB's people (with a key) and the
// Premiumize cloud's playable files (while linked); a cleared field empties the page.

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/search_all_screen.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart';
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
      ];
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
    await tester.enterText(find.byKey(const Key('searchAll.field')), '');
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Tatort Kommissar'), findsNothing);
    expect(core.people, isNotEmpty);
    expect(tester.takeException(), isNull);
  });
}
