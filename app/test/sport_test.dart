// New, because nothing owns the Sport page or gerdtv://play links: the page lists the core's events under Live now
// and per day, with chips only for the sports that have something, a fixture's channels (a later one opens the
// programme), "possibly" channels, and "Not in your guide"; a play link plays its channel by key, or the best live
// search hit for its name (also when it came before a profile was open), and a name nothing matches plays nothing.

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/sport_screen.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/pairing.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

ItemInfo channel(int i) => ItemInfo(
  key: 'live:$i',
  kind: ItemKind.live,
  name: 'Sport Kanal $i',
  category: 'Sport',
  logo: '',
  archiveDays: 0,
  group: '',
);

ProgrammeInfo programme(String title, int start, int stop) => ProgrammeInfo(
  id: start,
  channel: 'c',
  start: start,
  stop: stop,
  title: title,
  subTitle: '',
  desc: '',
  category: '',
  episode: '',
  icon: '',
);

SportEvent event(
  String title,
  SportKind kind,
  int start, {
  List<int> on = const [],
  List<int> maybe = const [],
  bool fixture = true,
}) => SportEvent(
  kind: kind,
  competition: fixture ? 'Bundesliga' : '',
  title: title,
  home: '',
  away: '',
  start: start,
  stop: start + 7200,
  fixture: fixture,
  followed: false,
  channels: [
    for (final i in on)
      OnNow(
        programme: programme(title, start, start + 7200),
        channel: channel(i),
      ),
  ],
  maybe: [
    for (final i in maybe)
      OnNow(
        programme: programme('Bundesliga live', start - 600, start + 7200),
        channel: channel(i),
      ),
  ],
);

class _Library extends Fake implements Library {
  _Library(this.events);
  final List<SportEvent> events;
  String? token;
  final searched = <String>[];

  @override
  Future<List<SportEvent>> sport({
    String? footballData,
    required int days,
  }) async {
    token = footballData;
    return events;
  }

  @override
  Future<List<ReminderInfo>> reminders() async => const [];

  @override
  List<SeriesRuleRow> seriesRules() => const [];

  @override
  String? catchupUrl({
    required String key,
    required int start,
    required int stop,
  }) => null;

  @override
  Future<SearchPage> search({
    required BigInt seq,
    required String query,
    required List<ItemKind> kinds,
    String? category,
    required int limit,
    required int offset,
  }) async {
    searched.add(query);
    return SearchPage(
      seq: seq,
      hits: [if (query == 'Sport Kanal 2') channel(2)],
      counts: const [],
      groups: const [],
    );
  }
}

class _LinkCore extends FakeCore {
  @override
  PlayLink? crateApiPairingPlayParseLink({required String link}) {
    final q = Uri.tryParse(link);
    if (q == null || q.scheme != 'gerdtv' || q.host != 'play') return null;
    return PlayLink(
      id: q.queryParameters['id'],
      channel: q.queryParameters['channel'],
    );
  }
}

void main() {
  testWidgets('the Sport page: live and per day, sports as chips, channels', (
    tester,
  ) async {
    useFakeCore(_LinkCore());
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final tomorrow = DateTime.now().add(const Duration(days: 1));
    final later =
        DateTime(
          tomorrow.year,
          tomorrow.month,
          tomorrow.day,
          15,
          30,
        ).millisecondsSinceEpoch ~/
        1000;
    final lib = _Library([
      // Ended since the core listed it (the page stayed open): gone, its sport's chip too.
      event('Golf Open', SportKind.golf, now - 3 * 3600, fixture: false),
      event('Nordstadt – Südhafen', SportKind.football, now - 600, on: [1, 2]),
      event('Altdorf – Neuberg', SportKind.football, later, maybe: [3]),
      event('Weststadt – Oststadt', SportKind.iceHockey, later + 60),
      event(
        'Spieler Eins – Spieler Zwei',
        SportKind.tennis,
        later + 120,
        on: [4],
        fixture: false,
      ),
    ]);
    final session = Session(appDir: 'unused-by-the-fake')
      ..library = lib
      ..footballDataToken = 'fd';
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: SportScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();
    // The token goes to the core; the running match under Live now, the rest under Tomorrow.
    expect(lib.token, 'fd');
    expect(find.text('Live now'), findsOneWidget);
    expect(find.text('Tomorrow'), findsOneWidget);
    expect(
      find.byKey(Key('sport.channel.${now - 600}.live:1')),
      findsOneWidget,
    );
    // A fixture no programme names: the possible channel with a "?", or "Not in your guide".
    expect(find.text('Possibly on'), findsOneWidget);
    expect(find.text('Sport Kanal 3?'), findsOneWidget);
    expect(find.text('Not in your guide'), findsOneWidget);
    // Chips only for the sports that have something; one narrows the list.
    expect(find.text('Golf Open'), findsNothing);
    expect(find.byKey(const Key('sport.kind.golf')), findsNothing);
    await tester.tap(find.byKey(const Key('sport.kind.tennis')));
    await tester.pumpAndSettle();
    expect(find.text('Nordstadt – Südhafen'), findsNothing);
    expect(find.text('Spieler Eins – Spieler Zwei'), findsOneWidget);
    // A later programme opens its sheet (reminder, recording) instead of playing.
    await tester.tap(find.byKey(Key('sport.channel.${later + 120}.live:4')));
    await tester.pumpAndSettle();
    expect(find.text('Remind me'), findsOneWidget);
  });

  test('a play link plays its channel by key or by name', () async {
    useFakeCore(_LinkCore());
    final lib = _Library(const []);
    final played = <String>[];
    final session = Session(appDir: 'unused-by-the-fake')
      ..openKey = (key) async => played.add(key);
    // Before a profile is open (a cold start, the profile chooser) the link waits for one.
    expect(session.openPlayLink('gerdtv://play?id=live:5'), isTrue);
    await pumpEventQueue();
    expect(played, isEmpty);
    session.library = lib;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    session.notifyListeners();
    await pumpEventQueue();
    expect(played, ['live:5']);
    played.clear();
    expect(session.openPlayLink('gerdtv://play?id=live:7'), isTrue);
    expect(session.openPlayLink('gerdtv://play?channel=Sport Kanal 2'), isTrue);
    expect(session.openPlayLink('gerdtv://play?channel=Nichts'), isTrue);
    expect(session.openPlayLink('gerdtv://pair?a=1&c=2'), isFalse);
    await pumpEventQueue();
    expect(lib.searched, ['Sport Kanal 2', 'Nichts']);
    expect(played, ['live:7', 'live:2']);
  });
}
