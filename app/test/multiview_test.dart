// New, because nothing owns multiview: four free channels (favourites first) as cells with what runs on each, and a
// cell's ⋮ puts another free channel in its place. (Playing in a cell needs the real player: a device check.)
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/multiview_screen.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

ItemInfo channel(String key) => ItemInfo(
  key: key,
  kind: ItemKind.live,
  name: 'Channel $key',
  category: key.startsWith('free:pluto') ? 'free:pluto' : 'free:de',
  logo: '',
  archiveDays: 0,
  group: '',
);

class _Library extends Fake implements Library {
  @override
  Future<List<ItemInfo>> items({
    required ItemKind kind,
    required String category,
    required String sort,
    required int limit,
    required int offset,
  }) async => [
    for (final k in [
      'free:1',
      'free:2',
      'free:3',
      'free:pluto:4',
      'free:pluto:5',
    ])
      if (channel(k).category == category) channel(k),
  ];

  @override
  Future<List<NowNext>> nowNext({required List<String> keys}) async => [
    for (final k in keys)
      NowNext(
        now: ProgrammeInfo(
          id: 1,
          channel: k,
          start: 0,
          stop: 4000000000,
          title: 'On $k',
          subTitle: '',
          desc: '',
          category: '',
          episode: '',
          icon: '',
        ),
      ),
  ];

  // A favourite free channel goes first.
  @override
  List<String> favouriteKeys() => ['free:pluto:5'];
}

void main() {
  testWidgets('four free channels, favourites first; ⋮ swaps one', (
    tester,
  ) async {
    useFakeCore();
    final session = Session(appDir: 'unused-by-the-fake')..library = _Library();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: MultiviewScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();
    // The channel's name, the cell's first text after the logo's monogram.
    String cellChannel(int i) => tester
        .widgetList<Text>(
          find.descendant(
            of: find.byKey(Key('multiview.cell.$i')),
            matching: find.byType(Text),
          ),
        )
        .map((t) => t.data!)
        .firstWhere((d) => d.startsWith('Channel '));
    expect(
      [for (var i = 0; i < 4; i++) cellChannel(i)],
      [
        'Channel free:pluto:5',
        'Channel free:1',
        'Channel free:2',
        'Channel free:3',
      ],
    );
    expect(find.text('On free:1'), findsOneWidget);
    await tester.tap(find.byKey(const Key('multiview.menu.free:2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('multiview.pick.free:pluto:4')));
    await tester.pumpAndSettle();
    expect(cellChannel(2), 'Channel free:pluto:4');
    expect(find.text('On free:pluto:4'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
