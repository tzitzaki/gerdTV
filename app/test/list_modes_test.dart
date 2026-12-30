// New, because nothing owns how the list modes render: every mode at phone and desktop width lays out without
// overflow (stars included), shows the name (without the channel number), and shows what's on now where the mode has room for it (list and tiles,
// not compact). Favourites: a star marks one; a right click, the hover ⋮, a long press or long OK opens the menu; a
// short OK opens. Extended: a star pops in once when its item becomes a favourite where it is shown, never when a
// favourite scrolls or opens into view, and not with reduced motion; a picture is decoded at the size it shows at
// (device pixels), not the file's (providers ship 1000 px logos); a row of posters drags with the mouse too (desktop
// has no touch to swipe it); extended: rows hug their content (compact 32 px, list 60 px); extended: a channel without
// a logo shows its monogram (clean initials on its name's colour); extended: a movie shows its clean name (owner
// decision A1), never the provider's, with its rating, year, quality and country as one line where the mode has
// room, and "New" on its poster while the provider added it in the last week (A2).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/home_screen.dart' show spotRow;
import 'package:gerdtv/screens/list_modes.dart';
import 'package:gerdtv/screens/logo.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart' show PmResume;
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

ItemInfo channel(int i) => ItemInfo(
  key: 'live:$i',
  kind: ItemKind.live,
  name: 'Channel $i with a rather long name HD',
  category: 'g',
  logo: '', // no URL: the icon shows, no core call
  number: i,
  archiveDays: 0,
  group: '',
);

ProgrammeInfo prog(String title, DateTime start, Duration length) =>
    ProgrammeInfo(
      id: title.hashCode,
      channel: 'c',
      start: start.millisecondsSinceEpoch ~/ 1000,
      stop: start.add(length).millisecondsSinceEpoch ~/ 1000,
      title: title,
      subTitle: '',
      desc: '',
      category: '',
      episode: '',
      icon: '',
    );

void main() {
  final now = DateTime(2026, 11, 22, 20, 30);
  // The core takes the provider's name apart (tracking::name_parts); the lists show the parts.
  const movie = ItemInfo(
    key: 'movie:1',
    kind: ItemKind.movie,
    name: 'CH | Classic Krimi (2020) HEVC',
    category: 'g',
    logo: '',
    archiveDays: 0,
    group: '',
    title: 'Classic Krimi',
    year: 2020,
    country: 'CH',
    tags: 'HEVC',
    fresh: true,
    rating: 7.4,
  );
  final items = [channel(1), movie, for (var i = 2; i <= 30; i++) channel(i)];
  final nowNext = {
    'live:1': NowNext(
      now: prog(
        'News at eight',
        DateTime(2026, 11, 22, 20),
        const Duration(hours: 1),
      ),
      next: prog(
        'Late film',
        DateTime(2026, 11, 22, 21),
        const Duration(hours: 2),
      ),
    ),
  };
  // (mode, shows the now title)
  const cases = [
    (ListMode.compact, false),
    (ListMode.list, true),
    (ListMode.tiles, true),
    (ListMode.largeTiles, true),
  ];
  for (final size in const [Size(360, 740), Size(1280, 800)]) {
    for (final (mode, showsNow) in cases) {
      testWidgets('${mode.name} at ${size.width.toInt()} px', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            theme: gerdTheme(Brightness.dark), // the app's density and paddings
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(
              body: ItemsView(
                mode: mode,
                items: items,
                nowNext: nowNext,
                now: now,
                onTap: (_) {},
                favourites: const {'live:1'},
                onFavourite: (_) {},
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull, reason: 'no overflow');
        // The name alone: no channel number in front (owner decision), though channel(1) has number 1.
        expect(
          find.text('Channel 1 with a rather long name HD'),
          findsOneWidget,
        );
        expect(
          find.textContaining('News at eight', findRichText: true),
          showsNow ? findsOneWidget : findsNothing,
        );
        expect(
          find.textContaining('Classic Krimi', findRichText: true),
          findsOneWidget,
        );
        expect(find.textContaining('CH |', findRichText: true), findsNothing);
        expect(
          find.text('★ 7.4 · 2020 · HEVC · CH'),
          mode == ListMode.compact ? findsNothing : findsOneWidget,
        );
        expect(
          find.text('New'),
          mode == ListMode.tiles || mode == ListMode.largeTiles
              ? findsOneWidget
              : findsNothing,
        );
        // Rows hug their content (owner decision: as little scrolling as possible): compact is one 32 px line, the
        // list's row (now and next on one line, the bar) within 60 px.
        if (mode == ListMode.compact || mode == ListMode.list) {
          final h = tester.getSize(find.byKey(const Key('item.live:1'))).height;
          expect(h, lessThanOrEqualTo(mode == ListMode.compact ? 32 : 60));
        }
        if (mode == ListMode.list) {
          final bar = tester.widget<LinearProgressIndicator>(
            find.byType(LinearProgressIndicator),
          );
          expect(bar.value, closeTo(0.5, 0.01));
          expect(
            find.textContaining('Late film', findRichText: true),
            findsOneWidget,
          );
        }
      });
    }
  }

  testWidgets(
    'a right click or the hover ⋮ opens the menu, long press and long OK too; short OK opens; the star only marks',
    (tester) async {
      final opened = <String>[], starred = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: ItemsView(
              mode: ListMode.list,
              items: [channel(1), channel(2)],
              nowNext: const {},
              now: now,
              onTap: (it) => opened.add(it.key),
              favourites: const {'live:2'},
              onFavourite: (it) => starred.add(it.key),
            ),
          ),
        ),
      );
      // The star is a mark on the favourite's row, not a button.
      expect(
        find.descendant(
          of: find.byKey(const Key('item.live:2')),
          matching: find.byType(FavouriteMark),
        ),
        findsOneWidget,
      );
      expect(find.byType(FavouriteMark), findsOneWidget);
      await tester.tap(
        find.byKey(const Key('item.live:1')),
        buttons: kSecondaryButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('channel.favourite')));
      await tester.pumpAndSettle();
      expect(starred, ['live:1'], reason: 'a right click opens the menu');
      // Desktop (tests run on one): the ⋮ shows while the pointer is over the row.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(
        tester.getCenter(find.byKey(const Key('item.live:1'))),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('item.menu.live:1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('channel.watch')), findsOneWidget);
      await tester.tapAt(Offset.zero); // closes the sheet
      await tester.pumpAndSettle();
      await mouse.moveTo(Offset.zero);
      await tester.longPress(find.byKey(const Key('item.live:2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('channel.favourite')));
      await tester.pumpAndSettle();
      expect(starred, ['live:1', 'live:2'], reason: 'a hold opens the menu');
      expect(opened, isEmpty);
      await tester.longPress(find.byKey(const Key('item.live:2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('channel.watch')));
      await tester.pumpAndSettle();
      expect(opened, ['live:2']);
      opened.clear();
      // The remote: Tab focuses the first row, then OK briefly (opens) and held (toggles).
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      expect(opened, ['live:1']);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      expect(opened, ['live:1'], reason: 'held OK does not open');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('channel.favourite')), findsOneWidget);
      // The remote's menu key opens the same menu at once (extended: Android TV's options were only behind a hold).
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('channel.favourite')), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('channel.favourite')), findsOneWidget);
      expect(opened, ['live:1']);
    },
  );

  /// New, because nothing owns the watched marks on tiles: a finished series says so in words, a watched movie keeps
  /// its check, and both posters dim; an unwatched one has neither. Extended: a started movie shows its bar and where
  /// it stopped, as a tile and as a list row.
  testWidgets('a finished series says so, watched posters dim', (tester) async {
    ItemInfo title(String key, ItemKind kind) => ItemInfo(
      key: key,
      kind: kind,
      name: key,
      category: 'g',
      logo: '',
      archiveDays: 0,
      group: '',
    );
    Future<void> show(ListMode mode) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: ItemsView(
              mode: mode,
              items: [
                title('series:1', ItemKind.series),
                title('movie:1', ItemKind.movie),
                title('series:2', ItemKind.series),
                title('movie:2', ItemKind.movie),
              ],
              nowNext: const {},
              now: now,
              onTap: (_) {},
              watched: const {'series:1', 'movie:1'},
              resumes: const {
                'movie:2': PmResume(
                  key: 'movie:2',
                  position: 3725,
                  duration: 7200,
                ),
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Finder on(String key, Finder f) =>
        find.descendant(of: find.byKey(Key('item.$key')), matching: f);
    await show(ListMode.list);
    expect(on('movie:2', find.text('Stopped at 1:02:05')), findsOneWidget);
    expect(on('movie:1', find.byKey(const Key('resume'))), findsNothing);
    await show(ListMode.tiles);
    expect(on('movie:2', find.text('Stopped at 1:02:05')), findsOneWidget);
    expect(on('movie:2', find.byType(LinearProgressIndicator)), findsOneWidget);
    expect(on('series:1', find.text('Finished')), findsOneWidget);
    expect(on('movie:1', find.byType(WatchedMark)), findsOneWidget);
    expect(on('series:2', find.byType(FinishedMark)), findsNothing);
    double dim(String key) =>
        tester.widget<Opacity>(on(key, find.byType(Opacity)).first).opacity;
    expect([dim('series:1'), dim('movie:1'), dim('series:2')], [0.55, 0.55, 1]);

    // In Continue watching only the name, the bar and the time left: not the year, not the caption.
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Center(
          child: SizedBox(
            width: 140,
            height: 220,
            child: ItemCard(
              item: const ItemInfo(
                key: 'movie:3',
                kind: ItemKind.movie,
                name: 'Film',
                category: 'g',
                logo: '',
                archiveDays: 0,
                group: '',
                year: 2020,
              ),
              nowNext: null,
              large: false,
              brief: true,
              caption: 'arte',
              resume: const PmResume(
                key: 'movie:3',
                position: 1800,
                duration: 7200,
              ),
              onTap: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.textContaining('left'), findsOneWidget);
    expect(find.text('2020'), findsNothing);
    expect(find.text('arte'), findsNothing);
  });

  // Sort: each list offers only the orders that make sense for it, and the menu reports the pick.
  testWidgets('the star pops in only when the item becomes a favourite', (
    tester,
  ) async {
    Future<void> show(Set<String> favourites, {bool still = false}) =>
        tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: MediaQuery(
              data: MediaQueryData(disableAnimations: still),
              child: Scaffold(
                body: ItemsView(
                  mode: ListMode.tiles,
                  items: [channel(1), channel(2)],
                  nowNext: const {},
                  now: now,
                  onTap: (_) {},
                  favourites: favourites,
                  onFavourite: (_) {},
                ),
              ),
            ),
          ),
        );
    final pop = find.byKey(const Key('favourite.pop'));
    await show(const {'live:2'});
    expect(find.byType(FavouriteMark), findsOneWidget);
    expect(pop, findsNothing, reason: 'shown as a favourite already');
    await show(const {'live:1', 'live:2'});
    expect(pop, findsOneWidget, reason: 'live:1 just became one');
    await tester.pumpAndSettle();
    await show(const {'live:2'});
    await show(const {'live:1', 'live:2'}, still: true);
    expect(pop, findsNothing, reason: 'reduced motion');
  });

  testWidgets('a row of posters drags with the mouse', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: spotRow([
            for (var i = 0; i < 20; i++) Text('poster $i'),
          ], poster: true),
        ),
      ),
    );
    await tester.drag(
      find.text('poster 1'),
      const Offset(-300, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(
      tester.state<ScrollableState>(find.byType(Scrollable)).position.pixels,
      greaterThan(0),
    );
  });

  testWidgets('a picture is decoded at the size it shows at', (tester) async {
    final file =
        File('${Directory.systemTemp.createTempSync('logo').path}/p.png')
          ..writeAsBytesSync(
            base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
            ),
          );
    addTearDown(() => file.parent.deleteSync(recursive: true));
    useFakeCore().logoPath = file.path;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ItemsView(
            mode: ListMode.list,
            items: [
              ItemInfo(
                key: 'live:9',
                kind: ItemKind.live,
                name: 'With a logo',
                category: 'g',
                logo: 'http://example.invalid/logo.png',
                archiveDays: 0,
                group: '',
              ),
            ],
            nowNext: const {},
            now: now,
            onTap: (_) {},
            favourites: const {},
            onFavourite: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final logo = tester.widget<Logo>(find.byType(Logo));
    final image = tester.widget<Image>(find.byType(Image)).image;
    expect((image as ResizeImage).width, (logo.size * 2).round());
  });

  testWidgets('without a logo, a channel shows its monogram', (tester) async {
    // Initials without the country prefix and quality tags; an acronym whole.
    for (final (name, want) in [
      ('DE | Das Erste HD', 'DE'),
      ('[UK] Sky Sport 1 FHD', 'SS'),
      ('ZDF', 'ZDF'),
      ('arte 4K', 'A'),
      ('', '?'),
    ]) {
      expect(monogram(name), want, reason: name);
    }
    // A row without a logo URL: the initials on the name's colour, not the kind's grey icon.
    await tester.pumpWidget(
      MaterialApp(
        home: Logo.item(
          const ItemInfo(
            key: 'live:1',
            kind: ItemKind.live,
            name: 'DE: Das Erste',
            category: 'g',
            logo: '',
            archiveDays: 0,
            group: '',
          ),
          size: 40,
        ),
      ),
    );
    expect(find.text('DE'), findsOneWidget);
    expect(find.byType(Icon), findsNothing);
    final box = tester.widget<DecoratedBox>(find.byType(DecoratedBox).first);
    expect(
      (box.decoration as BoxDecoration).color,
      monogramColour('DE: Das Erste'),
    );
  });

  test('sort options per list', () {
    const p = ListSort.provider, a = ListSort.nameAsc, z = ListSort.nameDesc;
    for (final (kind, groups, xtream, want) in [
      (ItemKind.live, true, true, [p, a, z]),
      (ItemKind.live, false, true, [p, a, z, ListSort.number]),
      (ItemKind.movie, true, true, [p, a, z]),
      (
        ItemKind.movie,
        false,
        true,
        [
          p,
          a,
          z,
          ListSort.yearDesc,
          ListSort.yearAsc,
          ListSort.added,
          ListSort.rating,
        ],
      ),
      (
        ItemKind.series,
        false,
        false,
        [p, a, z, ListSort.yearDesc, ListSort.yearAsc],
      ),
    ]) {
      expect(
        sortOptions(kind, groups: groups, xtream: xtream),
        want,
        reason: '$kind groups=$groups xtream=$xtream',
      );
    }
    expect(parseSort('rating'), ListSort.rating);
    expect(parseSort(null), ListSort.provider);
    expect(parseSort('gone'), ListSort.provider);
  });

  testWidgets('the sort menu checks the current order and reports the pick', (
    tester,
  ) async {
    final picked = <ListSort>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          appBar: AppBar(
            actions: [
              SortButton(
                value: ListSort.provider,
                options: sortOptions(
                  ItemKind.live,
                  groups: false,
                  xtream: false,
                ),
                onSelected: picked.add,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('list.sort')));
    await tester.pumpAndSettle();
    expect(find.text('Channel number'), findsOneWidget);
    expect(find.text('Rating'), findsNothing);
    await tester.tap(find.byKey(const Key('sort.number')));
    await tester.pumpAndSettle();
    expect(picked, [ListSort.number]);
  });

  // The cinematic tiles: a focused or hovered tile lifts (5 % larger), never with reduced motion, which shows a ring
  // instead; a poster's name sits on the picture in white, a channel's below its logo.
  for (final still in [false, true]) {
    testWidgets(
      'a focused tile lifts${still ? ', not with reduced motion' : ''}',
      (tester) async {
        final movie = ItemInfo(
          key: 'movie:1',
          kind: ItemKind.movie,
          name: 'A film',
          category: 'g',
          logo: '',
          number: null,
          archiveDays: 0,
          group: '',
        );
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(disableAnimations: still),
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: Scaffold(
                body: ItemsView(
                  mode: ListMode.tiles,
                  items: [movie, channel(2)],
                  nowNext: const {},
                  now: now,
                  onTap: (_) {},
                ),
              ),
            ),
          ),
        );
        double scaleOf(String key) => tester
            .widget<AnimatedScale>(
              find.ancestor(
                of: find.byKey(Key(key)),
                matching: find.byType(AnimatedScale),
              ),
            )
            .scale;
        expect(scaleOf('item.movie:1'), 1.0);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(scaleOf('item.movie:1'), still ? 1.0 : 1.05);
        expect(scaleOf('item.live:2'), 1.0);
        // Reduced motion: an accent ring around the focused tile instead (the focus tint hides under the poster).
        final ring = find.ancestor(
          of: find.byKey(const Key('item.movie:1')),
          matching: find.byType(FocusRing),
        );
        expect(ring, still ? findsOneWidget : findsNothing);
        if (still) {
          final box = tester.widget<DecoratedBox>(
            find
                .descendant(of: ring, matching: find.byType(DecoratedBox))
                .first,
          );
          expect((box.decoration as BoxDecoration).border, isNotNull);
        }
        final name = tester.widget<RichText>(
          find
              .descendant(
                of: find.byKey(const Key('item.movie:1')),
                matching: find.byType(RichText),
              )
              .last,
        );
        expect(name.text.style?.color, Colors.white, reason: 'on the poster');
      },
    );
  }

  testWidgets(
    'accessibility: item row and card merge into one node with marks and progress labels',
    (tester) async {
      final semantics = tester.ensureSemantics();
      const started = ItemInfo(
        key: 'movie:2',
        kind: ItemKind.movie,
        name: 'Started Film',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      const watchedMovie = ItemInfo(
        key: 'movie:3',
        kind: ItemKind.movie,
        name: 'Watched Film',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      const finishedSeries = ItemInfo(
        key: 'series:1',
        kind: ItemKind.series,
        name: 'Finished Show',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      Future<void> show(ListMode mode) async {
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(
              body: ItemsView(
                mode: mode,
                items: [
                  channel(1),
                  movie,
                  started,
                  watchedMovie,
                  finishedSeries,
                ],
                nowNext: nowNext,
                now: now,
                onTap: (_) {},
                favourites: const {'live:1'},
                watched: const {'movie:3', 'series:1'},
                resumes: const {
                  'movie:2': PmResume(
                    key: 'movie:2',
                    position: 3600,
                    duration: 7200,
                  ),
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // List mode: row merges name, now/next, favourite mark, and progress bar (50%) without monogram initials.
      await show(ListMode.list);
      final rowNode = tester.getSemantics(find.byKey(const Key('item.live:1')));
      expect(rowNode.label, contains('Channel 1 with a rather long name HD'));
      expect(rowNode.label, contains('News at eight'));
      expect(rowNode.label, contains('Favourites'));
      expect(rowNode.label, contains('Progress'));
      expect(rowNode.value, '50%');
      expect(rowNode.childrenCount, 0);
      final rowBar = tester.widget<LinearProgressIndicator>(
        find.descendant(
          of: find.byKey(const Key('item.live:1')),
          matching: find.byType(LinearProgressIndicator),
        ),
      );
      expect(rowBar.semanticsLabel, 'Progress');
      expect(rowBar.semanticsValue, '50%');

      // Tiles mode: each poster merges into one semantics node with its marks and progress.
      await show(ListMode.tiles);
      // What a screen reader hears of the keyed tile: its own node's text with everything merged into it.
      Finder merged(String key) => find.byKey(Key(key));
      final freshCard = tester.getSemantics(merged('item.movie:1'));
      expect(freshCard.getSemanticsData().label, contains('Classic Krimi'));
      expect(freshCard.getSemanticsData().label, contains('New'));
      expect(freshCard.mergeAllDescendantsIntoThisNode, isTrue);

      final watchedCard = tester.getSemantics(merged('item.movie:3'));
      expect(watchedCard.getSemanticsData().label, contains('Watched Film'));
      expect(watchedCard.getSemanticsData().label, contains('Watched'));
      expect(watchedCard.mergeAllDescendantsIntoThisNode, isTrue);

      final finishedCard = tester.getSemantics(merged('item.series:1'));
      expect(finishedCard.getSemanticsData().label, contains('Finished Show'));
      expect(finishedCard.getSemanticsData().label, contains('Finished'));
      expect(finishedCard.mergeAllDescendantsIntoThisNode, isTrue);

      final startedCard = tester.getSemantics(merged('item.movie:2'));
      expect(startedCard.getSemanticsData().label, contains('Started Film'));
      expect(
        startedCard.getSemanticsData().label,
        contains('Stopped at 1:00:00'),
      );
      expect(startedCard.getSemanticsData().value, '50%');
      expect(startedCard.mergeAllDescendantsIntoThisNode, isTrue);
      semantics.dispose(); // checked before any tear-down runs
    },
  );
}
