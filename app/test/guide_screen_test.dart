// New, because nothing owned the guide grid's order (shared with Live TV) or a guide refresh asked for while one runs;
// extended: a running programme's title stays visible when it began left of the view (sticky titles) and no header
// above the grid repeats it (its description is the sheet's); extended: the guide opens on a Favourites group with the
// favourites' programmes, and an unstarred channel leaves it; extended: the running cell's title keeps AA contrast on
// its fill in every theme; extended: a focused cell shows its ring (3:1 to the fill) and no tint; extended: the
// player's guide overlay (TV) opens on the playing channel's running programme with its details above the grid, and
// the groups are one step Left; extended: Surprise me beside the groups' sort opens its pick or says there is none;
// extended: the details show the guide's picture of the programme only for a fetchable (http) one;
// extended: one text line per row (cells and channel names); extended: a film carries its genre's stripe, and the
// ⋮'s genre filter dims what isn't of it, and its Tonight goes back to the favourites; extended: scrolling moves only
// the title padding without rebuilding cells, TV focus moves update details without rebuilding grid rows, loading
// shows SkeletonRow placeholders, and a failed guideWindow page stays loadable on the next build.
import 'dart:async';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/browse_screen.dart';
import 'package:gerdtv/screens/details_screen.dart' show MovieScreen;
import 'package:gerdtv/screens/guide_screen.dart';
import 'package:gerdtv/screens/list_modes.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'support/contrast.dart';
import 'support/fake_core.dart';

class _Library implements Library {
  final settings = <String, String>{};
  final sorts = <String>[];
  final refreshes = <Completer<List<GuideSourceInfo>>>[];

  /// The group's channels and each one's programmes (the sticky-title test).
  List<ItemInfo> channels = const [];
  List<GuideRow> rows = const [];

  /// The favourite channels' keys (the Favourites group); the guide window asked for each time.
  final favs = <String>{};
  final windows = <List<String>>[];

  @override
  Future<List<ItemInfo>> favourites({
    required List<ItemKind> kinds,
    required String sort,
  }) async => [
    for (final c in channels)
      if (favs.contains(c.key)) c,
  ];

  @override
  List<String> favouriteKeys() => favs.toList();

  @override
  List<String> watchlistKeys() => const [];

  @override
  List<String> notInterestedKeys() => const [];

  @override
  Future<List<ItemInfo>> versions({required String key}) async => const [];

  @override
  Future<List<ItemInfo>> watchlist({
    required List<ItemKind> kinds,
    required String sort,
  }) async => const [];

  @override
  Future<void> setFavourite({
    required String key,
    required bool favourite,
  }) async => favourite ? favs.add(key) : favs.remove(key);

  @override
  String? setting({required String key}) => settings[key];

  @override
  void setSetting({required String key, required String value}) =>
      settings[key] = value;

  /// Optional completers to hold group/channel loads for skeleton-state tests, and a one-shot guideWindow failure.
  Completer<List<CategoryInfo>>? pendingCategories;
  Completer<List<ItemInfo>>? pendingItems;
  bool failNextGuideWindow = false;
  List<CategoryInfo> groups = const [
    CategoryInfo(id: 'g', name: 'Group', count: 1),
  ];

  @override
  Future<List<CategoryInfo>> categories({
    required ItemKind kind,
    required String sort,
  }) async => pendingCategories != null ? pendingCategories!.future : groups;

  @override
  Future<List<ItemInfo>> items({
    required ItemKind kind,
    required String category,
    required String sort,
    required int limit,
    required int offset,
  }) async {
    sorts.add(sort);
    return pendingItems != null ? pendingItems!.future : channels;
  }

  @override
  Future<List<GuideRow>> guideWindow({
    required List<String> keys,
    required int from,
    required int to,
  }) async {
    windows.add(keys);
    if (failNextGuideWindow) {
      failNextGuideWindow = false;
      throw 'guide window failed';
    }
    // One row per channel, as the core answers (empty without set rows).
    return rows.isEmpty
        ? [for (final _ in keys) GuideRow(programmes: [])]
        : rows;
  }

  @override
  bool syncDue() => true;

  @override
  Future<bool> guideDue() async => true;

  @override
  Future<List<GuideSourceInfo>> refreshGuide({
    required int daysAhead,
    required bool force,
  }) {
    refreshes.add(Completer());
    return refreshes.last.future;
  }

  /// Surprise me's pick (null: nothing left).
  ItemInfo? surprisePick;

  @override
  Future<ItemInfo?> surprise({required ItemKind kind}) async => surprisePick;

  @override
  Future<ItemDetails> details({required String key, String? tmdbKey}) async =>
      throw 'no panel';

  @override
  Future<List<ItemInfo>> similar({required String key}) async => const [];

  @override
  List<String> watchedKeys() => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  // The controls are one row (group, day, Now, ⋮), also on the narrowest phone.
  testWidgets('the ⋮ reorders the guide and Live TV', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final lib = _Library();
    final session = Session(appDir: 'unused')..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(body: GuideScreen(session: session)),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull, reason: 'no overflow');
    expect(
      tester.getTopLeft(find.byKey(const Key('guide.more'))).dy,
      tester.getTopLeft(find.byKey(const Key('guide.now'))).dy,
      reason: 'one row',
    );
    await tester.tap(find.byKey(const Key('guide.more')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sort.name_desc')));
    await tester.pumpAndSettle();
    expect(lib.sorts, ['provider', 'name_desc']);
    // The setting Live TV reads.
    expect(
      lib.settings[sortSetting(ItemKind.live, groups: false)],
      'name_desc',
    );
    await tester.pumpWidget(const SizedBox());
  });

  // The groups' sort sits beside the section's search field (no row of its own above the groups): a pick is stored
  // per section and every list reloads.
  testWidgets('the groups\' sort button stores the order and reloads', (
    tester,
  ) async {
    final lib = _Library();
    final session = Session(appDir: 'unused')..library = lib;
    final before = session.generation;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: GroupSortButton(session: session, kind: ItemKind.movie),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('list.sort')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sort.name_asc')));
    await tester.pumpAndSettle();
    expect(lib.settings[sortSetting(ItemKind.movie, groups: true)], 'name_asc');
    expect(session.generation, greaterThan(before));
  });

  // Surprise me, beside it: the pick opens as a tap would (a movie its page); nothing to pick says so.
  testWidgets('surprise me opens the pick or says there is none', (
    tester,
  ) async {
    final lib = _Library();
    final session = Session(appDir: 'unused')..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: SurpriseButton(session: session, kind: ItemKind.movie),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('surprise.movie')));
    await tester.pumpAndSettle();
    expect(find.text('Nothing left to pick here'), findsOneWidget);
    lib.surprisePick = const ItemInfo(
      key: 'movie:9',
      kind: ItemKind.movie,
      name: 'A surprise',
      category: 'g',
      logo: '',
      archiveDays: 0,
      group: '',
    );
    await tester.tap(find.byKey(const Key('surprise.movie')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(MovieScreen), findsOneWidget);
    expect(find.text('A surprise'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  for (final (icon, width, shown) in [
    ('http://example.invalid/p.jpg', 600.0, true),
    (
      'http://example.invalid/p.jpg',
      228.0,
      false,
    ), // Live TV's details pane on a TV: too narrow for it
    ('', 600.0, false),
    ('/var/guide/p.jpg', 600.0, false), // a path on the guide's machine
  ]) {
    testWidgets(
      'the details show a picture: ${icon.isEmpty ? 'none' : icon} at $width',
      (tester) async {
        useFakeCore();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(
              body: SizedBox(
                width: width,
                height: 200,
                child: GuideDetails(
                  focused: (
                    ProgrammeInfo(
                      id: 1,
                      channel: 'c',
                      start: now - 600,
                      stop: now + 600,
                      title: 'With a picture',
                      subTitle: '',
                      desc: 'About it',
                      category: '',
                      episode: '',
                      icon: icon,
                    ),
                    const ItemInfo(
                      key: 'live:1',
                      kind: ItemKind.live,
                      name: 'Channel',
                      category: 'g',
                      logo: '',
                      archiveDays: 0,
                      group: '',
                    ),
                  ),
                  locale: 'en',
                  now: now,
                  tags: true,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('programme.picture')),
          shown ? findsOneWidget : findsNothing,
        );
        expect(find.text('With a picture'), findsOneWidget);
      },
    );
  }

  testWidgets('a running title sticks to the left edge of the view', (
    tester,
  ) async {
    // Begun 3 h ago and scrolled further right than where the grid opens: the programme's start is left of the view
    // at any hour (just after midnight the grid opens at its start).
    final today = DateTime.now();
    final now = today.millisecondsSinceEpoch ~/ 1000;
    // Around it a half hour each; the far one at the other end of the day: its last in the morning, its first later on.
    final morning = today.hour < 12;
    final midnight =
        DateTime(today.year, today.month, today.day).millisecondsSinceEpoch ~/
        1000;
    ProgrammeInfo halfHour(int i) => ProgrammeInfo(
      id: i == (morning ? 47 : 0) ? 2 : 100 + i,
      channel: 'c',
      start: midnight + i * 1800,
      stop: midnight + (i + 1) * 1800,
      title: 'Half hour $i',
      subTitle: '',
      desc: '',
      category: '',
      episode: '',
      icon: '',
    );
    final lib = _Library()
      ..channels = const [
        ItemInfo(
          key: 'live:1',
          kind: ItemKind.live,
          name: 'Channel',
          category: 'g',
          logo: '',
          archiveDays: 0,
          group: '',
        ),
      ]
      ..rows = [
        GuideRow(
          programmes: [
            for (var i = 0; i < 48; i++)
              if (midnight + (i + 1) * 1800 <= now - 3 * 3600) halfHour(i),
            ProgrammeInfo(
              id: 1,
              channel: 'c',
              start: now - 3 * 3600,
              stop: now + 3 * 3600,
              title: 'Long running show',
              subTitle: '',
              desc: 'About the show',
              category: '',
              episode: '',
              icon: '',
              genre: ProgrammeGenre.film,
            ),
            for (var i = 0; i < 48; i++)
              if (midnight + i * 1800 >= now + 3 * 3600) halfHour(i),
          ],
        ),
      ];
    final session = Session(appDir: 'unused')..library = lib;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(body: GuideScreen(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    // No header above the grid repeats the running programme: its description shows only in the sheet.
    expect(find.text('About the show'), findsNothing);
    final cell = find.byKey(const Key('guide.cell.1'));
    final title = find.descendant(
      of: cell,
      matching: find.text('Long running show'),
    );
    final view = find
        .ancestor(
          of: cell,
          matching: find.byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
          ),
        )
        .first;
    final cellBeforeScroll = tester.widget<InkWell>(cell);
    await tester.drag(view, const Offset(-200, 0));
    await tester.pumpAndSettle();
    // Horizontal scrolling only updates the title's padding, without rebuilding the cell itself.
    expect(identical(cellBeforeScroll, tester.widget<InkWell>(cell)), isTrue);
    final viewLeft = tester.getRect(view).left;
    expect(
      tester.getRect(cell).left,
      lessThan(viewLeft),
      reason: 'the programme begins left of the view',
    );
    expect(tester.getRect(title).left, greaterThanOrEqualTo(viewLeft));
    // Only what is near the view is built: the far programme comes with the scroll to it, the focused one stays.
    final away = find.byKey(const Key('guide.cell.2'), skipOffstage: false);
    expect(away, findsNothing);
    Focus.of(tester.element(title)).requestFocus();
    await tester.pump();
    final h = tester.state<ScrollableState>(view).position;
    final at = h.pixels;
    h.jumpTo(morning ? h.maxScrollExtent : 0);
    await tester.pump();
    expect(away, findsOneWidget);
    expect(Focus.of(tester.element(title)).hasFocus, isTrue);
    h.jumpTo(at);
    await tester.pumpAndSettle();
    // A film: its stripe; only sport: the film dims; all again: it doesn't.
    expect(find.byKey(const Key('guide.stripe.1')), findsOneWidget);
    double opacity() => tester
        .widget<Material>(
          find.ancestor(of: cell, matching: find.byType(Material)).first,
        )
        .color!
        .a;
    expect(opacity(), 1);
    for (final (genre, want) in [('sport', 0.35), ('all', 1.0)]) {
      await tester.tap(find.byKey(const Key('guide.more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('guide.genre.$genre')));
      await tester.pumpAndSettle();
      expect(opacity(), closeTo(want, 0.01), reason: genre);
    }
    // One line per row (owner decision): the cell and the channel's name are one text line plus padding high, not the
    // old 64 px rows with a mostly empty second line.
    final line = tester.getSize(title).height;
    expect(tester.widget<Text>(title).maxLines, 1);
    expect(tester.getSize(cell).height, lessThanOrEqualTo(line + 8));
    expect(
      tester.getSize(find.byKey(const Key('guide.channel.live:1'))).height,
      lessThanOrEqualTo(line + 12),
    );
    // The running cell is filled with the accent's container colour: its title must stay readable on it (AA) in every
    // theme. It once kept the default text colour, dark on the light theme's saturated violet.
    for (var accent = 0; accent < Tokens.accents.length; accent++) {
      for (final mode in [ThemeMode.light, ThemeMode.dark]) {
        final prefs = ThemePrefs(mode: mode, accent: accent);
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey(prefs),
            theme: gerdTheme(Brightness.light, prefs),
            darkTheme: gerdTheme(Brightness.dark, prefs),
            themeMode: mode,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(body: GuideScreen(session: session)),
          ),
        );
        await tester.pumpAndSettle();
        final fill = tester
            .widget<Material>(
              find.ancestor(of: cell, matching: find.byType(Material)).first,
            )
            .color!;
        final fg = tester
            .renderObject<RenderParagraph>(title)
            .text
            .style!
            .color!;
        expect(
          contrast(fg, fill),
          greaterThanOrEqualTo(4.5),
          reason: '$mode, accent $accent',
        );
        // Focused by the remote: a ring at least 3:1 to the fill marks it, and no tint covers the fill (the accent
        // tint pulled the title to 3:1 and changed a dark gold cell by only 1.1:1, so the focus was invisible).
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        Focus.of(tester.element(title)).requestFocus();
        await tester.pump();
        final ring = tester.widget<DecoratedBox>(
          find
              .descendant(
                of: find.ancestor(of: cell, matching: find.byType(FocusRing)),
                matching: find.byType(DecoratedBox),
              )
              .first,
        );
        final border = (ring.decoration as BoxDecoration).border! as Border;
        expect(
          contrast(border.top.color, fill),
          greaterThanOrEqualTo(3),
          reason: 'the focus ring, $mode, accent $accent',
        );
        expect(tester.widget<InkWell>(cell).focusColor, Colors.transparent);
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic;
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the guide opens on Favourites, with their programmes', (
    tester,
  ) async {
    ItemInfo channel(String key) => ItemInfo(
      key: key,
      kind: ItemKind.live,
      name: key,
      category: 'g',
      logo: '',
      archiveDays: 0,
      group: '',
      tags: key == 'live:3'
          ? 'FHD'
          : '', // its quality tag shows after its name
    );
    final lib = _Library()
      ..channels = [channel('live:1'), channel('live:2'), channel('live:3')]
      ..favs.addAll({'live:2', 'live:3'});
    final session = Session(appDir: 'unused')..library = lib;
    final shown = ValueNotifier<CategoryInfo?>(null);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: GuideScreen(session: session, group: shown),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final group = find.byKey(const Key('guide.group'));
    CategoryInfo? value() =>
        tester.widget<DropdownButton<CategoryInfo>>(group).value;
    expect(value()?.name, 'Favourites');
    expect(
      tester
          .widget<DropdownButton<CategoryInfo>>(group)
          .items!
          .map((i) => i.value!.name),
      ['Favourites', 'Group'],
      reason: 'Favourites first',
    );
    // Its rows are the favourites, and their programmes are asked for.
    expect(lib.windows.last, ['live:2', 'live:3']);
    expect(find.byKey(const Key('channel.tags.live:3')), findsOneWidget);
    expect(find.byKey(const Key('channel.tags.live:2')), findsNothing);
    expect(
      shown.value,
      isNull,
      reason: 'no group chip: Favourites spans groups',
    );
    // Another group, then the ⋮'s Tonight: back on the favourites.
    await tester.tap(group);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Group').last);
    await tester.pumpAndSettle();
    expect(value()?.name, 'Group');
    // Settings → Guide switched the tags off: the next build shows the name alone.
    lib.settings[Session.settingQualityTags] = '0';
    await tester.tap(find.byKey(const Key('guide.more')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('guide.tonight')));
    await tester.pumpAndSettle();
    expect(value()?.name, 'Favourites');
    expect(find.byKey(const Key('channel.tags.live:3')), findsNothing);
    // Unstarred, a channel leaves at once; the last one takes the group with it.
    session.toggleFavourite(channel('live:2'));
    await tester.pumpAndSettle();
    expect(lib.windows.last, ['live:3']);
    expect(value()?.count, 1);
    session.toggleFavourite(channel('live:3'));
    await tester.pumpAndSettle();
    expect(value()?.name, 'Group');
    expect(tester.widget<DropdownButton<CategoryInfo>>(group).items!.length, 1);
    await tester.pumpWidget(const SizedBox());
  });

  // Not a widget test: the session's hourly timer outlives it.
  test('a refresh asked for during a refresh runs afterwards, once', () async {
    final lib = _Library();
    final session = Session(appDir: 'unused')..library = lib;
    unawaited(session.refreshGuide());
    await Future<void>.delayed(Duration.zero);
    unawaited(session.refreshGuide(force: true)); // a source was just added
    unawaited(session.refreshGuide(force: true));
    await Future<void>.delayed(Duration.zero);
    expect(lib.refreshes.length, 1);
    lib.refreshes[0].complete(const []);
    await Future<void>.delayed(Duration.zero);
    expect(lib.refreshes.length, 2);
    lib.refreshes[1].complete(const []);
    await Future<void>.delayed(Duration.zero);
    expect((lib.refreshes.length, session.guideRefreshing), (2, false));
  });

  testWidgets(
    'the overlay opens on the playing channel, details on top, groups Left',
    (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      ItemInfo channel(int i) => ItemInfo(
        key: 'live:$i',
        kind: ItemKind.live,
        name: 'Channel $i',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      ProgrammeInfo show(int id, String title) => ProgrammeInfo(
        id: id,
        channel: 'c',
        start: now - 600,
        stop: now + 600,
        title: title,
        subTitle: '',
        desc: 'About $title',
        category: '',
        episode: '',
        icon: '',
      );
      final lib = _Library()
        ..channels = [for (var i = 1; i <= 5; i++) channel(i)];
      lib.rows = [
        for (var i = 1; i <= 5; i++) GuideRow(programmes: [show(i, 'Show $i')]),
      ];
      final session = Session(appDir: 'unused')..library = lib;
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: TvScope(
            tv: true,
            child: Scaffold(
              body: GuideScreen(
                session: session,
                start: channel(3),
                played: () {},
                picture: const Size(288, 162),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      bool focusIn(Finder f) =>
          FocusManager.instance.primaryFocus?.context != null &&
          find
              .descendant(
                of: f,
                matching: find.byWidget(
                  FocusManager.instance.primaryFocus!.context!.widget,
                ),
              )
              .evaluate()
              .isNotEmpty;
      expect(focusIn(find.byKey(const Key('guide.cell.3'))), isTrue);
      final details = find.byKey(const Key('guide.details'));
      expect(
        find.descendant(of: details, matching: find.text('Show 3')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: details, matching: find.text('About Show 3')),
        findsOneWidget,
      );
      // Moving focus updates the details pane via ValueNotifier without rebuilding the grid's rows.
      final cell1Before = tester.widget<InkWell>(
        find.byKey(const Key('guide.cell.1')),
      );
      final cell4Before = tester.widget<InkWell>(
        find.byKey(const Key('guide.cell.4')),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(focusIn(find.byKey(const Key('guide.cell.4'))), isTrue);
      expect(
        find.descendant(of: details, matching: find.text('Show 4')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: details, matching: find.text('About Show 4')),
        findsOneWidget,
      );
      expect(
        identical(
          cell1Before,
          tester.widget<InkWell>(find.byKey(const Key('guide.cell.1'))),
        ),
        isTrue,
        reason: 'moving focus must not rebuild other grid rows',
      );
      expect(
        identical(
          cell4Before,
          tester.widget<InkWell>(find.byKey(const Key('guide.cell.4'))),
        ),
        isTrue,
        reason: 'moving focus must not rebuild the focused grid row',
      );
      // No group picker in the overlay: the groups are a list, reached by Left from the channel names.
      expect(find.byKey(const Key('guide.group')), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(focusIn(find.byKey(const Key('guide.groups.g'))), isTrue);
    },
  );

  testWidgets(
    'shows SkeletonRow while groups/channels load and retries a failed guideWindow page',
    (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      const ch = ItemInfo(
        key: 'live:1',
        kind: ItemKind.live,
        name: 'Channel 1',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      final cats = Completer<List<CategoryInfo>>();
      final items = Completer<List<ItemInfo>>();
      final lib = _Library()
        ..pendingCategories = cats
        ..pendingItems = items
        ..failNextGuideWindow = true
        ..rows = [
          GuideRow(
            programmes: [
              ProgrammeInfo(
                id: 1,
                channel: 'c',
                start: now - 600,
                stop: now + 600,
                title: 'Recovered show',
                subTitle: '',
                desc: '',
                category: '',
                episode: '',
                icon: '',
              ),
            ],
          ),
        ];
      final session = Session(appDir: 'unused')..library = lib;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(body: GuideScreen(session: session)),
        ),
      );
      await tester.pump();
      // Groups still loading: skeletons instead of EmptyState.
      expect(find.byType(SkeletonRow), findsWidgets);
      expect(find.byType(EmptyState), findsNothing);
      cats.complete(const [CategoryInfo(id: 'g', name: 'Group', count: 1)]);
      await tester.pump();
      // Group channels still loading: skeletons stay shown.
      expect(find.byType(SkeletonRow), findsWidgets);
      expect(find.byType(EmptyState), findsNothing);
      items.complete(const [ch]);
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byType(SkeletonRow), findsNothing);
      expect(find.byKey(const Key('guide.channel.live:1')), findsOneWidget);
      // The first guideWindow call failed, so the cell is absent, but page 0 was removed from _loading.
      expect(lib.windows.length, 1);
      expect(find.byKey(const Key('guide.cell.1')), findsNothing);
      // The next minute tick rebuilds without clearing _pages/_loading; page 0 loads cleanly now.
      await tester.pump(const Duration(minutes: 1));
      await tester.pump();
      expect(lib.windows.length, 2);
      expect(find.byKey(const Key('guide.cell.1')), findsOneWidget);
      expect(find.text('Recovered show'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      // Truly empty groups: once loaded, EmptyState shows (not endless skeletons).
      final emptyLib = _Library()..groups = const [];
      final emptySession = Session(appDir: 'unused')..library = emptyLib;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(body: GuideScreen(session: emptySession)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SkeletonRow), findsNothing);
      expect(find.byType(EmptyState), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
