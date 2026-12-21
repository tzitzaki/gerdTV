// New, because nothing owns multiview: four free channels (favourites first) as cells with what runs on each, and a
// cell's ⋮ puts another free channel in its place. (Playing in a cell needs the real player: a device check.)
// Extended: right click, held OK and the cell's multiview.pick.<i> button (with tooltip, hidden on TV) all open the
// picker.
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/multiview_screen.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/theme.dart';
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
  bool failItems = false;

  @override
  Future<List<ItemInfo>> items({
    required ItemKind kind,
    required String category,
    required String sort,
    required int limit,
    required int offset,
  }) async {
    if (failItems) throw 'database locked';
    return [
      for (final k in [
        'free:1',
        'free:2',
        'free:3',
        'free:pluto:4',
        'free:pluto:5',
      ])
        if (channel(k).category == category) channel(k),
    ];
  }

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
    // The cell's ⋮ button also carries key multiview.pick.<i> and a tooltip.
    final pickBtn = tester.widget<IconButton>(
      find.byKey(const Key('multiview.pick.1')),
    );
    expect(pickBtn.tooltip, isNotEmpty);
    await tester.tap(find.byKey(const Key('multiview.pick.1')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('multiview.pick.free:pluto:4')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    // Right click on a cell opens the picker too.
    await tester.tap(
      find.byKey(const Key('multiview.cell.0')),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('multiview.pick.free:pluto:4')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('TV hides the cell ⋮ button and opens the picker on held OK', (
    tester,
  ) async {
    useFakeCore();
    final session = Session(appDir: 'unused-by-the-fake')..library = _Library();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        builder: (context, child) => TvScope(tv: true, child: child!),
        home: MultiviewScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('multiview.pick.0')), findsNothing);
    expect(find.byIcon(Icons.more_vert), findsNothing);
    // Focus the first cell (inside its InkWell, below LongOk) and hold OK: opens the channel picker.
    final inside = find
        .descendant(
          of: find.byKey(const Key('multiview.cell.0')),
          matching: find.byType(Text),
        )
        .first;
    Focus.of(tester.element(inside)).requestFocus();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('multiview.pick.free:pluto:4')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a load error ends the spinner and Retry recovers', (
    tester,
  ) async {
    useFakeCore();
    final lib = _Library()..failItems = true;
    final session = Session(appDir: 'unused-by-the-fake')..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: MultiviewScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(EmptyState), findsOneWidget);
    expect(find.textContaining('database locked'), findsOneWidget);
    lib.failItems = false;
    await tester.tap(find.byKey(const Key('empty.action')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('multiview.grid')), findsOneWidget);
  });
}
