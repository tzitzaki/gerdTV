// New, because nothing owns the home screen's entries: one that started the app waits for the profile to open, and one
// of another profile opens nothing. Extended: on a phone the same update sets the app icon's quick actions: the last
// channel, the first of Continue watching and a favourite channel not already there, each once, and again when a
// favourite changes. And Android's home-screen widget: Continue watching, then the favourite channels with now and next.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/platform/platform_bridge.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/services/tv_home.dart';
import 'package:gerdtv/src/rust/api/library.dart';

ItemInfo item(String key) => ItemInfo(
  key: key,
  kind: key.startsWith('live') ? ItemKind.live : ItemKind.movie,
  name: 'Item $key',
  category: 'g',
  logo: '',
  archiveDays: 0,
  group: '',
);

class _Library extends Fake implements Library {
  @override
  Future<List<ItemInfo>> recentChannels({required int limit}) async => [
    item('live:1'),
  ];

  @override
  Future<List<ResumeItem>> continueWatching({
    required List<ItemKind> kinds,
    required int limit,
  }) async => [
    ResumeItem(item: item('movie:1'), position: 600, duration: 6000),
  ];

  @override
  Future<List<ItemInfo>> favourites({
    required List<ItemKind> kinds,
    required String sort,
  }) async => [item('live:1'), item('live:2')];

  @override
  Future<List<NowNext>> nowNext({required List<String> keys}) async => [
    for (final k in keys)
      NowNext(
        now: ProgrammeInfo(
          id: 1,
          channel: k,
          start: 0,
          stop: 3600,
          title: 'News on $k',
          subTitle: '',
          desc: '',
          category: '',
          episode: '',
          icon: '',
        ),
      ),
  ];
}

ProfileInfo profile(String id) => ProfileInfo(
  id: id,
  name: id,
  source: SourceKind.xtream,
  server: '',
  userAgent: '',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (open, want) in [
    ('a', ['live:1']),
    ('b', <String>[]),
  ]) {
    test('an entry of profile a with profile $open open', () async {
      final quick = <Object?>[], widget = <Object?>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(PlatformBridge.channel, (call) async {
            if (call.method == 'setQuickActions') quick.add(call.arguments);
            if (call.method == 'setHomeWidget') widget.add(call.arguments);
            return call.method == 'takeOpenItem'
                ? {'profile': 'a', 'key': 'live:1'}
                : null;
          });
      final opened = <String>[];
      final session = Session(appDir: '/nonexistent');
      // Tests run as Android (Flutter's default), so the platform is asked.
      await TvHome(session, onOpen: opened.add).init();
      expect(opened, isEmpty, reason: 'no profile yet');
      session.library = _Library();
      session.profile = profile(open);
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      expect(opened, want);
      // Not a TV (the mock answers nothing to isTv): the quick actions instead of the home screen.
      await pumpEventQueue();
      final args = quick.single as Map;
      expect(args['profile'], open);
      expect(
        [for (final i in args['items'] as List) (i as Map)['key']],
        ['live:1', 'movie:1', 'live:2'],
      );
      final rows = (widget.single as Map)['rows'] as List;
      expect(
        [for (final r in rows) (r as Map)['key']],
        ['movie:1', 'live:1', 'live:2'],
      );
      expect(((rows[1] as Map)['programmes'] as List).single, {
        'title': 'News on live:1',
        'start': 0,
        'stop': 3600,
      });
      // A favourite toggled: the quick actions are set again (they offer one).
      session.favouritesChanged.value++;
      await pumpEventQueue();
      expect(quick, hasLength(2));
    });
  }
}
