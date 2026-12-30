// New, because nothing owns the shape of Settings: the search filter (every word must match an entry's title,
// keywords, subcategory or category, accents folded) and the two layouts (categories beside the content on wide windows, a list
// that opens a page on phones), with the search narrowing the visible entries as you type; picking a logo stores it
// app-wide; the player choices are stored for the next start, and say so only for a real
// change; extended: Web player shows without a paired host, saying what it needs; every category's entries sit in
// cards; extended: the focused row has the focus ring (FocusFrame); extended: Your week draws a bar per day (today
// last, the longest full height) with the top channels, and a hint when nothing was watched; its days are local
// calendar days; extended: the sections' colour preset is stored app-wide (Appearance).
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/platform/engine.dart';
import 'package:gerdtv/theme.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/app_logo.dart';
import 'package:gerdtv/screens/player_settings.dart';
import 'package:gerdtv/screens/settings_model.dart';
import 'package:gerdtv/screens/settings_screen.dart';
import 'package:gerdtv/screens/your_year.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:intl/date_symbol_data_local.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

/// Your week's answer, the day it was asked for, and what was removed from history (gone from the next answer).
class _WeekLibrary extends Fake implements Library {
  _WeekLibrary(this.days, {this.yearData});
  final List<int> days;
  WatchYear? yearData;
  int? asked;
  List<int>? askedMonths;
  final forgotten = <String>[];
  final list = <Followed>[];
  final settings = <String, String>{};

  @override
  String? setting({required String key}) => settings[key];

  @override
  void setSetting({required String key, required String value}) =>
      settings[key] = value;

  @override
  Future<List<HealthInfo>> health({required int limit}) async => const [];

  @override
  List<Followed> followed() => List.of(list);

  @override
  Future<void> setFollowed({
    required FollowKind kind,
    required String name,
    required bool on_,
  }) async {
    list.removeWhere((f) => f.kind == kind && f.name == name);
    if (on_) list.add(Followed(kind: kind, name: name));
  }

  @override
  Future<void> forgetWatched({required String key}) async => forgotten.add(key);

  @override
  Future<WatchYear> watchYear({
    required Int64List months,
    required int top,
  }) async {
    askedMonths = [for (final m in months) m.toInt()];
    return yearData ??
        WatchYear(
          totalSecs: 0,
          months: Int64List.fromList(List.filled(12, 0)),
          movies: 0,
          series: 0,
          busiestSecs: 0,
          streak: 0,
          channels: const [],
          titles: const [],
        );
  }

  @override
  Future<WatchWeek> watchWeek({required int today}) async {
    asked = today;
    return WatchWeek(
      days: Int64List.fromList(days),
      channels: [
        if (days.any((d) => d > 0))
          const WatchedChannel(
            item: ItemInfo(
              key: 'live:1',
              kind: ItemKind.live,
              name: 'Channel One',
              category: 'g',
              logo: '',
              archiveDays: 0,
              group: '',
            ),
            secs: 5400,
          ),
      ],
      titles: [
        if (days.any((d) => d > 0) && !forgotten.contains('movie:1'))
          const WatchedChannel(
            item: ItemInfo(
              key: 'movie:1',
              kind: ItemKind.movie,
              name: 'A Film',
              category: 'g',
              logo: '',
              archiveDays: 0,
              group: '',
            ),
            secs: 1800,
          ),
      ],
    );
  }
}

SettingsEntry entry(
  String id,
  String title, [
  String keywords = '',
  String? section,
]) => SettingsEntry(
  id: id,
  title: title,
  keywords: keywords,
  section: section,
  build: (_) => Text('entry $id'),
);

void main() {
  final categories = [
    SettingsCategory(
      id: 'playback',
      icon: Icons.abc,
      title: 'Wiedergabe',
      entries: [
        entry('buffer', 'Puffer', 'Cache Verzögerung'),
        entry('timeshift', 'Timeshift', 'Pause zurückspulen'),
      ],
    ),
    SettingsCategory(
      id: 'about',
      icon: Icons.abc,
      title: 'Über',
      entries: [entry('licences', 'Lizenzen')],
    ),
    SettingsCategory(
      id: 'account',
      icon: Icons.abc,
      title: 'Konto',
      entries: [
        entry('sync', 'Jetzt aktualisieren', '', 'Mein Anbieter'),
        entry('remove', 'Entfernen', '', 'Mein Anbieter'),
        entry('trakt', 'Verbinden', '', 'Trakt'),
      ],
    ),
  ];

  test(
    'the account line shows what the provider tells, in the app language',
    () async {
      final en = await AppLocalizations.delegate.load(const Locale('en'));
      final de = await AppLocalizations.delegate.load(const Locale('de'));
      await initializeDateFormatting();
      // Noon UTC, so the date is the same in every time zone the tests run in.
      const end = '1804852800'; // 2027-03-12
      for (final (l10n, expires, limit, want) in [
        (en, end, '2', 'Expires Mar 12, 2027 · 2 streams at once'),
        (de, end, '1', 'Läuft ab am 12. März 2027 · 1 Stream gleichzeitig'),
        (en, '', '1', 'No expiry date · 1 stream at once'),
        (en, null, null, ''), // M3U, or never synced
      ]) {
        expect(accountLine(l10n, expires: expires, limit: limit), want);
      }
    },
  );

  test('filterSettings keeps matching entries under their category', () {
    String ids(String q) => [
      for (final c in filterSettings(categories, q))
        '${c.id}:${c.entries.map((e) => e.id).join(',')}',
    ].join(' ');
    for (final (query, want) in [
      (
        '',
        'playback:buffer,timeshift about:licences account:sync,remove,trakt',
      ), // nothing typed: all
      (
        '  ',
        'playback:buffer,timeshift about:licences account:sync,remove,trakt',
      ),
      ('trakt', 'account:trakt'), // the subcategory's heading
      ('puff', 'playback:buffer'), // title, any case
      ('CACHE', 'playback:buffer'), // keyword
      ('verzogerung', 'playback:buffer'), // umlaut folded
      ('uber', 'about:licences'), // category title, folded
      ('wiedergabe pause', 'playback:timeshift'), // every word must match
      ('pause lizenz', ''), // words from two entries match none
      ('xyz', ''),
    ]) {
      expect(ids(query), want, reason: 'query "$query"');
    }
  });

  test('a local day runs from midnight to midnight', () {
    final day = localDay(DateTime(2026, 12, 6, 0, 1));
    expect(localDay(DateTime(2026, 12, 6, 23, 59)), day);
    expect(localDay(DateTime(2026, 12, 7, 0, 1)), day + 1);
    expect(
      localDay(DateTime(2026, 3, 29, 12)),
      localDay(DateTime(2026, 3, 28, 12)) + 1,
    ); // summer time starts
  });

  for (final (name, days) in [
    ('with watch time', [0, 600, 0, 3600, 1800, 0, 1200]),
    ('without', [0, 0, 0, 0, 0, 0, 0]),
  ]) {
    testWidgets('Your week $name, and Remove from history', (tester) async {
      final lib = _WeekLibrary(days);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(body: YourWeek(library: lib)),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(lib.asked, localDay(DateTime.now()));
      final empty = days.every((d) => d == 0);
      expect(
        find.text('Nothing watched in the last 7 days'),
        empty ? findsOneWidget : findsNothing,
      );
      if (empty) return;
      expect(find.text('2 h 0 min this week'), findsOneWidget);
      double height(int i) =>
          tester.getSize(find.byKey(Key('settings.week.bar$i'))).height;
      expect(height(3), YourWeek.barHeight, reason: 'the longest day');
      expect(height(4), YourWeek.barHeight / 2);
      expect(height(0), 2, reason: 'an empty day still shows');
      expect(find.text('Channel One'), findsOneWidget);
      expect(find.text('1 h 30 min'), findsOneWidget);
      // Removed from history: asked again, and gone.
      expect(find.text('A Film'), findsOneWidget);
      await tester.tap(find.byKey(const Key('week.menu.movie:1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('week.forget.movie:1')));
      await tester.pumpAndSettle();
      expect(lib.forgotten, ['movie:1']);
      expect(find.text('A Film'), findsNothing);
    });
  }

  testWidgets(
    'Your year opens from Your week and shows monthly bars, facts and empty state',
    (tester) async {
      await initializeDateFormatting();
      final year = DateTime.now().year;
      final busiest = localDay(DateTime(year, 5, 14));
      final months = [0, 3600, 0, 7200, 3600, 0, 0, 0, 0, 0, 0, 0];
      final lib = _WeekLibrary(
        const [0, 0, 0, 3600, 0, 0, 1200],
        yearData: WatchYear(
          totalSecs: 14400,
          months: Int64List.fromList(months),
          movies: 3,
          series: 2,
          busiestDay: busiest,
          busiestSecs: 5400,
          streak: 4,
          channels: const [
            WatchedChannel(
              item: ItemInfo(
                key: 'live:1',
                kind: ItemKind.live,
                name: 'Channel One',
                category: 'g',
                logo: '',
                archiveDays: 0,
                group: '',
              ),
              secs: 9000,
            ),
          ],
          titles: const [
            WatchedChannel(
              item: ItemInfo(
                key: 'movie:1',
                kind: ItemKind.movie,
                name: 'A Film',
                category: 'g',
                logo: '',
                archiveDays: 0,
                group: '',
              ),
              secs: 5400,
            ),
          ],
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(body: YourWeek(library: lib)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('week.year')));
      await tester.pumpAndSettle();

      expect(lib.askedMonths, [for (final d in yearMonthDays(year)) d.toInt()]);
      expect(lib.askedMonths!.length, 13);
      expect(find.text('Your year $year'), findsOneWidget);
      expect(find.text('4 h 0 min in $year'), findsOneWidget);
      double height(int i) =>
          tester.getSize(find.byKey(Key('year.bar$i'))).height;
      expect(height(3), WatchBars.defaultBarHeight, reason: 'tallest month');
      expect(height(1), WatchBars.defaultBarHeight / 2);
      expect(height(0), 2, reason: 'empty month sliver');
      expect(find.text('3 films'), findsOneWidget);
      expect(find.text('2 series'), findsOneWidget);
      expect(find.text('4 days in a row'), findsOneWidget);
      expect(find.textContaining('1 h 30 min'), findsAtLeastNWidgets(1));
      expect(find.text('Channel One'), findsOneWidget);
      expect(find.text('A Film'), findsOneWidget);
      expect(find.textContaining('since this version'), findsOneWidget);

      // Empty state shows the same empty text as Your week.
      final emptyLib = _WeekLibrary(const [0, 0, 0, 0, 0, 0, 0]);
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('emptyYear'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: YourYear(library: emptyLib, year: year),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Nothing watched in the last 7 days'), findsOneWidget);
    },
  );

  testWidgets('Sport following lists entries, adds a word and removes it', (
    tester,
  ) async {
    final lib = _WeekLibrary(const [0, 0, 0, 0, 0, 0, 0]);
    var changed = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: SportFollowing(library: lib, onChanged: () => changed++),
        ),
      ),
    );
    expect(find.textContaining('You follow nothing yet'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('settings.followWord')),
      'Darts',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('settings.followWord.save')));
    await tester.pumpAndSettle();
    expect(lib.list, [const Followed(kind: FollowKind.word, name: 'Darts')]);
    expect(changed, 1);
    expect(find.text('Darts'), findsOneWidget);
    expect(find.text('Word'), findsOneWidget);
    // The field cleared after saving so the next word can be typed straight away.
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('settings.followWord')))
          .controller!
          .text,
      isEmpty,
    );
    await tester.tap(
      find.byKey(const Key('settings.follow.remove.word.Darts')),
    );
    await tester.pumpAndSettle();
    expect(lib.list, isEmpty);
    expect(changed, 2);
    expect(find.textContaining('You follow nothing yet'), findsOneWidget);
  });

  testWidgets(
    'TV: removing a followed item moves focus to next, prev, then nearest control',
    (tester) async {
      final lib = _WeekLibrary(const [0, 0, 0, 0, 0, 0, 0])
        ..list.addAll(const [
          Followed(kind: FollowKind.word, name: 'Alpha'),
          Followed(kind: FollowKind.word, name: 'Beta'),
          Followed(kind: FollowKind.word, name: 'Gamma'),
        ]);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          builder: (context, child) => TvScope(tv: true, child: child!),
          home: Scaffold(body: SportFollowing(library: lib)),
        ),
      );
      bool focusedIn(Key key) => find
          .descendant(
            of: find.byKey(key),
            matching: find.byWidgetPredicate(
              (w) => w == FocusManager.instance.primaryFocus?.context?.widget,
            ),
          )
          .evaluate()
          .isNotEmpty;

      // Focus Beta's remove button and press OK -> moves to Gamma (next).
      Focus.of(
        tester.element(
          find.descendant(
            of: find.byKey(const Key('settings.follow.remove.word.Beta')),
            matching: find.byType(Icon),
          ),
        ),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('settings.follow.remove.word.Gamma')), isTrue);

      // Press OK on Gamma (now last) -> moves to Alpha (previous).
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('settings.follow.remove.word.Alpha')), isTrue);

      // Press OK on Alpha (only remaining) -> moves to nearest focusable control (the add-word field).
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('settings.followWord')), isTrue);
    },
  );

  group('SettingsScreen', () {
    setUpAll(useFakeCore);

    // Without an open library only Account, Stream health and About exist; enough to see layout and search.
    // [beside]: a rail of that width left of Settings, as in the shell.
    Future<Session> pump(
      WidgetTester tester,
      Size size, {
      double beside = 0,
      String appDir = 'unused-by-the-fake',
      bool tv = false,
      Library? library,
    }) async {
      final session = Session(appDir: appDir)..library = library;
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          navigatorObservers: [OpeningFocus()],
          builder: (context, child) => TvScope(tv: tv, child: child!),
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(width: beside),
                Expanded(child: SettingsScreen(session: session)),
              ],
            ),
          ),
        ),
      );
      return session;
    }

    testWidgets('wide: categories beside the content, search narrows it', (
      tester,
    ) async {
      await pump(tester, const Size(1280, 800));
      // Seven categories (owner decision), in this order; the guide needs an open library (none here).
      final ids = [
        for (final w in tester.widgetList<ListTile>(find.byType(ListTile)))
          if ((w.key as ValueKey<String>?)?.value.startsWith('settings.cat.') ??
              false)
            (w.key! as ValueKey<String>).value.substring(13),
      ];
      expect(ids, [
        'streaming',
        'services',
        'devices',
        'playback',
        'appearance',
        'about',
      ]);
      // The first category shows: the provider's card ("Provider" without one) once, its rare actions in a menu.
      expect(
        find.byKey(const Key('settings.section.Provider')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('settings.remove')), findsNothing);
      // The remote reaches the menu: Right from the card's header. The menu lies inside the header's width, so
      // directional focus alone saw nothing to the right of it (found by the TV screen check).
      // The header's own node: the Focus nearest above its title.
      final header = Focus.of(
        tester.element(
          find
              .descendant(
                of: find.byKey(const Key('settings.section.Provider')),
                matching: find.byType(Text),
              )
              .first,
        ),
      );
      header.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      final focused = FocusManager.instance.primaryFocus?.context;
      expect(
        focused != null &&
            find
                .descendant(
                  of: find.byKey(const Key('settings.providerMenu')),
                  matching: find.byElementPredicate((e) => e == focused),
                )
                .evaluate()
                .isNotEmpty,
        isTrue,
        reason: 'Right from the header focuses its menu',
      );
      await tester.tap(find.byKey(const Key('settings.providerMenu')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('settings.profileAdd')), findsOneWidget);
      expect(find.byKey(const Key('settings.remove')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      // Web player shows without a paired host too, saying what it needs (it was hidden, so hard to find).
      await tester.tap(find.byKey(const Key('settings.cat.devices')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('settings.section.Web player')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('settings.web.none')), findsOneWidget);
      expect(find.textContaining('Needs a gerdTV host'), findsOneWidget);
      await tester.tap(find.byKey(const Key('settings.cat.about')));
      await tester.pump();
      expect(find.byKey(const Key('settings.providerMenu')), findsNothing);
      expect(find.text('Licences'), findsOneWidget);
      // The diagnostics log is saved from About (found by "freeze" too, below).
      expect(find.byKey(const Key('settings.diagnostics')), findsOneWidget);
      await tester.tap(find.byKey(const Key('settings.section.Updates')));
      await tester.pumpAndSettle();
      expect(find.text('Check for updates'), findsOneWidget);

      // Search across categories: the menu's actions are found through their card, which shows open.
      await tester.enterText(
        find.byKey(const Key('settings.search')),
        'logout',
      );
      await tester.pump();
      expect(find.byKey(const Key('settings.providerMenu')), findsOneWidget);
      expect(find.text('Licences'), findsNothing);

      await tester.enterText(
        find.byKey(const Key('settings.search')),
        'freeze',
      );
      await tester.pump();
      expect(find.byKey(const Key('settings.diagnostics')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('settings.search')), 'zzz');
      await tester.pump();
      expect(find.text('No settings match.'), findsOneWidget);

      await tester.tap(find.byTooltip('Clear'));
      await tester.pump();
      expect(find.text('No settings match.'), findsNothing);
      expect(
        find.text('Licences'),
        findsOneWidget,
      ); // back to the chosen category
    });

    // Owner decision: one card open at a time, the first one to start with; the open one closes again on a tap.
    // Closed cards show their current state in the header; open ones don't.
    testWidgets('cards: opening one closes the other', (tester) async {
      await pump(tester, const Size(1280, 800));
      await tester.tap(find.byKey(const Key('settings.cat.appearance')));
      await tester.pumpAndSettle();
      final theme = find.byKey(const Key('settings.themeMode'));
      final logo = find.byKey(const Key('settings.logo.signal'));
      final themeState = find.byKey(const Key('settings.state.Theme'));
      final logoState = find.byKey(const Key('settings.state.Logo'));
      expect(theme, findsOneWidget);
      expect(logo, findsNothing);
      expect(themeState, findsNothing);
      expect(tester.widget<Text>(logoState).data, 'TV screen');
      await tester.tap(find.byKey(const Key('settings.section.Logo')));
      await tester.pumpAndSettle();
      expect(theme, findsNothing);
      expect(logo, findsOneWidget);
      expect(tester.widget<Text>(themeState).data, 'Dark');
      expect(logoState, findsNothing);
      // Re-open Theme, pick another mode, then fold it by opening Logo: the closed header re-reads the new state.
      await tester.tap(find.byKey(const Key('settings.section.Theme')));
      await tester.pumpAndSettle();
      expect(themeState, findsNothing);
      await tester.tap(find.text('Light'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('settings.section.Logo')));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(themeState).data, 'Light');
      await tester.tap(find.byKey(const Key('settings.section.Logo')));
      await tester.pumpAndSettle();
      expect(theme, findsNothing);
      expect(logo, findsNothing);
      expect(tester.widget<Text>(logoState).data, 'TV screen');
    });

    // Owner decision: every category shows its entries in cards, Devices and About too (they were bare rows). Only
    // the open card builds its entries, so every entry built must sit in a card.
    testWidgets('every category\'s entries sit in cards', (tester) async {
      await pump(tester, const Size(1280, 800));
      final cats = [
        for (final w in tester.widgetList<ListTile>(find.byType(ListTile)))
          if ((w.key as ValueKey<String>?)?.value.startsWith('settings.cat.') ??
              false)
            w.key!,
      ];
      expect(cats, isNotEmpty);
      for (final cat in cats) {
        await tester.tap(find.byKey(cat));
        await tester.pumpAndSettle();
        final entries = find.byWidgetPredicate(
          (w) =>
              w is KeyedSubtree &&
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('settings.entry.'),
        );
        expect(entries, findsWidgets, reason: '$cat: its first card is open');
        for (final e in entries.evaluate()) {
          expect(
            find.ancestor(
              of: find.byElementPredicate((x) => x == e),
              matching: find.byType(Card),
            ),
            findsWidgets,
            reason: '$cat: ${e.widget.key} outside a card',
          );
        }
      }
    });

    // Regression (macOS CI, 800 px window): the shell shows its rail, so Settings must be wide too, though it gets
    // less than 720 px beside the rail; it opened full pages over the rail instead.
    testWidgets('wide window with the rail: categories beside the content', (
      tester,
    ) async {
      await pump(tester, const Size(800, 600), beside: 81);
      expect(find.byKey(const Key('settings.providerMenu')), findsOneWidget);
    });

    // Owner decision (TV): moving over the categories shows each, OK or Right enters it, Left comes back; inside,
    // one row per setting with its value, its choices in the side panel on the current one; no folding cards.
    testWidgets('TV: categories by the remote, a setting as one row', (
      tester,
    ) async {
      final session = await pump(tester, const Size(960, 540), tv: true);
      bool focusIn(Finder f) => find
          .descendant(
            of: f,
            matching: find.byWidgetPredicate(
              (w) => w == FocusManager.instance.primaryFocus?.context?.widget,
            ),
          )
          .evaluate()
          .isNotEmpty;
      Focus.of(
        tester.element(
          find
              .descendant(
                of: find.byKey(const Key('settings.cat.streaming')),
                matching: find.byType(Text),
              )
              .first,
        ),
      ).requestFocus();
      await tester.pumpAndSettle();
      for (var i = 0; i < 4; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      // Focus alone shows Appearance: Theme, Section colours and Logo as rows with their values, the cards open, no
      // radio list (Logo below the fold).
      expect(focusIn(find.byKey(const Key('settings.cat.appearance'))), isTrue);
      expect(find.byType(TvChoice<ThemeMode>), findsOneWidget);
      expect(find.byType(TvChoice<SectionPreset>), findsOneWidget);
      expect(
        find.byType(TvChoice<AppLogo>, skipOffstage: false),
        findsOneWidget,
      );
      expect(find.byType(SegmentedButton<ThemeMode>), findsNothing);
      expect(find.byKey(const Key('settings.logo.signal')), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(focusIn(find.byType(TvChoice<ThemeMode>)), isTrue);
      // The focused row has the ring (FocusFrame), around that row only, inside its edge.
      final frame = find.byType(FocusFrame);
      final row = tester
          .getRect(
            find.descendant(
              of: find.byType(TvChoice<ThemeMode>),
              matching: find.byType(ListTile),
            ),
          )
          .shift(-tester.getTopLeft(frame));
      expect(
        tester.renderObject(frame),
        paints..something(
          (m, args) =>
              m == #drawRect &&
              args[0] == row.deflate(1.5) &&
              (args[1] as Paint).strokeWidth == 3,
        ),
      );
      // OK: the choices, on the current one (dark); Down and OK pick Light, the panel closes, the row shows it.
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusIn(find.byKey(const Key('choice.Dark'))), isTrue);
      // The sheet lies outside the frame: no ring around anything there.
      expect(
        tester.renderObject(find.byType(FocusFrame)),
        isNot(
          paints..something(
            (m, args) => m == #drawRect && (args[1] as Paint).strokeWidth == 3,
          ),
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('choice.Dark')), findsNothing);
      expect(session.theme.value.mode, ThemeMode.light);
      expect(
        find.descendant(
          of: find.byType(TvChoice<ThemeMode>),
          matching: find.text('Light'),
        ),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(focusIn(find.byKey(const Key('settings.cat.appearance'))), isTrue);
    });

    testWidgets(
      'TV search: Right enters results, Left returns to search field, OK on category enters its results without clearing',
      (tester) async {
        await pump(tester, const Size(960, 540), tv: true);
        bool focusIn(Finder f) => find
            .descendant(
              of: f,
              matching: find.byWidgetPredicate(
                (w) => w == FocusManager.instance.primaryFocus?.context?.widget,
              ),
            )
            .evaluate()
            .isNotEmpty;
        // 'e' matches multiple categories including Streaming, Services, Devices, Appearance, About.
        await tester.enterText(
          find.byKey(const Key('settings.search')),
          'licen',
        );
        await tester.pumpAndSettle();
        // Focus the matching About category tile and press Right: enters results pane.
        Focus.of(
          tester.element(
            find
                .descendant(
                  of: find.byKey(const Key('settings.cat.about')),
                  matching: find.byType(Text),
                )
                .first,
          ),
        ).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(focusIn(find.byKey(const Key('settings.content'))), isTrue);
        // Left from results returns focus to the search field.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(focusIn(find.byKey(const Key('settings.search'))), isTrue);

        // Query matching two categories: OK on the second category tile enters its results without clearing the query.
        await tester.enterText(find.byKey(const Key('settings.search')), 'a');
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('settings.cat.about')), findsOneWidget);
        await tester.tap(find.byKey(const Key('settings.cat.about')));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('settings.search')))
              .controller!
              .text,
          'a',
          reason: 'TV keeps the search query',
        );
        expect(
          focusIn(find.byKey(const Key('settings.result.about'))),
          isTrue,
          reason: 'OK on a category jumps into that category\'s results',
        );
      },
    );

    testWidgets(
      'gestures only on touch devices; matchFrameRate only on Android TV',
      (tester) async {
        final cases = [
          (TargetPlatform.android, false, true, false),
          (TargetPlatform.iOS, false, true, false),
          (TargetPlatform.android, true, false, true),
          (TargetPlatform.linux, false, false, false),
          (TargetPlatform.linux, true, false, false),
        ];
        for (final (platform, tv, wantGestures, wantFrameRate) in cases) {
          debugDefaultTargetPlatformOverride = platform;
          addTearDown(() => debugDefaultTargetPlatformOverride = null);
          await tester.pumpWidget(
            const SizedBox(),
          ); // nothing open from the case before
          await pump(
            tester,
            const Size(1280, 900),
            tv: tv,
            library: _WeekLibrary(const [0, 0, 0, 0, 0, 0, 0]),
          );
          await tester.tap(find.byKey(const Key('settings.cat.playback')));
          await tester.pumpAndSettle();
          if (!tv) {
            await tester.tap(find.byKey(const Key('settings.section.Player')));
            await tester.pumpAndSettle();
          }
          expect(
            find.byKey(const Key('settings.gestures'), skipOffstage: false),
            wantGestures ? findsOneWidget : findsNothing,
            reason: '$platform tv=$tv gestures',
          );
          expect(
            find.byKey(
              const Key('settings.matchFrameRate'),
              skipOffstage: false,
            ),
            wantFrameRate ? findsOneWidget : findsNothing,
            reason: '$platform tv=$tv matchFrameRate',
          );
          if (wantFrameRate) {
            expect(
              find.textContaining('Android TV only', skipOffstage: false),
              findsNothing,
            );
          }
        }
        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets('phone: a category list that opens a page', (tester) async {
      await pump(tester, const Size(390, 844));
      expect(find.byKey(const Key('settings.providerMenu')), findsNothing);
      await tester.tap(find.byKey(const Key('settings.cat.streaming')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('settings.providerMenu')), findsOneWidget);
      expect(find.widgetWithText(AppBar, 'Streaming'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const Key('settings.search')), 'licen');
      await tester.pump();
      expect(find.text('Licences'), findsOneWidget);
      expect(find.byKey(const Key('settings.cat.streaming')), findsNothing);
    });

    testWidgets('Appearance: picking a logo stores it app-wide', (
      tester,
    ) async {
      final core = useFakeCore();
      final session = await pump(tester, const Size(1280, 800));
      await tester.tap(find.byKey(const Key('settings.cat.appearance')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('settings.section.Logo')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings.logo.signal')));
      await tester.pump();
      expect(session.logo, AppLogo.signal);
      expect(core.appSettings[Session.settingAppLogo], 'signal');
    });

    // [own]: gerdTV's own libmpv is installed (a 320 px phone: nothing may overflow).
    Future<String> pumpPlayers(
      WidgetTester tester, {
      bool own = true,
      TargetPlatform on = TargetPlatform.iOS,
    }) async {
      debugDefaultTargetPlatformOverride = on;
      final dir = Directory.systemTemp.createTempSync('gerdtv-settings');
      addTearDown(() => dir.deleteSync(recursive: true));
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('de'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TvScope(
              tv: on == TargetPlatform.android,
              child: PlayerSettings(
                key: ValueKey(on), // another platform starts afresh
                session: Session(appDir: dir.path),
                hasOwnEngine: own,
              ),
            ),
          ),
        ),
      );
      return dir.path;
    }

    Future<void> pick(WidgetTester tester, String key) async {
      await tester.tap(find.byKey(Key(key)));
      await tester.pumpAndSettle();
    }

    final tvPicture = find.byKey(const Key('settings.tvPicture'));
    final notice = find.byKey(const Key('settings.restartNotice'));

    testWidgets(
      'Player: each platform offers its own choices and stores them',
      (tester) async {
        final dir = await pumpPlayers(tester);
        expect(readLivePlayer(dir), LivePlayer.apple, reason: 'iOS default');
        await pick(tester, 'settings.live.gerdtv');
        expect(readLivePlayer(dir), LivePlayer.gerdtv);
        await pick(tester, 'settings.films');
        expect(readPlayers(dir).films, isFalse);
        expect(tvPicture, findsNothing);
        // The Mac's default is the other one, stored the same way.
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        writeLivePlayer(dir, LivePlayer.gerdtv);
        expect(readLivePlayer(dir), LivePlayer.gerdtv);
        expect(File('$dir/live-player-gerdtv').existsSync(), isFalse);

        final linux = await pumpPlayers(tester, on: TargetPlatform.linux);
        expect(find.byKey(const Key('settings.films')), findsNothing);
        await pick(tester, 'settings.engine.gerdtv');
        expect(readEngine(linux), PlayerEngine.gerdtv);

        final tv = await pumpPlayers(
          tester,
          on: TargetPlatform.android,
          own: false,
        );
        expect(find.byKey(const Key('settings.films')), findsNothing);
        await tester.tap(tvPicture);
        await tester.pumpAndSettle();
        expect(readPlayers(tv).tvPicture, isFalse);
        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets('Player: the restart notice shows only for a real change', (
      tester,
    ) async {
      await pumpPlayers(tester);
      await pick(tester, 'settings.live.apple'); // what it is already
      expect(notice, findsNothing);
      await pick(tester, 'settings.live.gerdtv');
      expect(notice, findsOneWidget);
      await pick(tester, 'settings.live.apple'); // back to what runs
      expect(notice, findsNothing);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
      'Appearance: the theme applies at once and is stored app-wide',
      (tester) async {
        final core = useFakeCore();
        final session = await pump(tester, const Size(1280, 800));
        await tester.tap(find.byKey(const Key('settings.cat.appearance')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('settings.accent.4')));
        await tester.pump();
        await tester.tap(find.text('Light'));
        await tester.pump();
        expect(session.theme.value.accent, 4);
        expect(session.theme.value.mode, ThemeMode.light);
        expect(core.appSettings[Session.settingThemeAccent], '4');
        expect(core.appSettings[Session.settingThemeMode], 'light');
        // The sections' colour preset: stored (the theme carries it, theme_test.dart).
        await tester.tap(find.text('Ocean'));
        await tester.pump();
        expect(session.theme.value.sections, SectionPreset.ocean);
        expect(core.appSettings[Session.settingThemeSections], 'ocean');
        // Pure black is for the dark theme only.
        final black = tester.widget<SwitchListTile>(
          find.byKey(const Key('settings.black')),
        );
        expect(black.onChanged, isNull);
        // The player banner's translucency: stored at once; unknown values keep the default, others stay readable.
        final overlay = tester.widget<Slider>(
          find.byKey(const Key('settings.overlay')),
        );
        overlay.onChanged!(60);
        await tester.pump();
        expect(session.overlayTranslucency.value, 60);
        expect(core.appSettings[Session.settingOverlayTranslucency], '60');
        expect(find.text('60 %'), findsOneWidget);
        expect(Session.parseOverlayTranslucency('?'), 40);
        expect(Session.parseOverlayTranslucency('100'), 80);
        // Stored values come back; unknown ones keep the defaults.
        expect(
          ThemePrefs.parse(mode: 'light', accent: '4', tinted: 'true').tinted,
          isTrue,
        );
        final odd = ThemePrefs.parse(
          mode: 'neon',
          accent: '99',
          sections: 'disco',
        );
        expect(
          (odd.mode, odd.accent, odd.sections),
          (ThemeMode.dark, Tokens.accents.length - 1, SectionPreset.playful),
        );
      },
    );
  });
}
