// Owns: the platform channel: the multicast lock is counted across its users, picture mode follows the system's Picture-in-Picture, every start and stop of
// playback reaches the native side (Android's foreground service and auto-PiP depend on it), setLogo hands it the
// logo's name plus, on desktop, its PNG, openUrl reaches the phone side, the macOS menu bar
// gets its setting and channels (again once a profile opens, and when the first listed programme ends) and calls back (a channel too), the Linux tray's switch reaches the native side, iOS PiP's window buttons (and its X) come back as commands, and voice search exists only on Android and returns what was heard.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/platform/menu_bar.dart';
import 'package:gerdtv/platform/platform_bridge.dart';
import 'package:gerdtv/platform/tray.dart';
import 'package:gerdtv/screens/app_logo.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';

/// The menu bar's channels: one favourite, nothing recent, no guide.
class _MenuLibrary extends Fake implements Library {
  _MenuLibrary(this.favourite);
  final ItemInfo favourite;

  @override
  Future<List<ItemInfo>> favourites({
    required List<ItemKind> kinds,
    required String sort,
  }) async => [favourite];

  @override
  Future<List<ItemInfo>> recentChannels({required int limit}) async => [];

  @override
  Future<List<NowNext>> nowNext({required List<String> keys}) async => [
    for (final _ in keys) const NowNext(),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('native pictureMode calls drive Session.pictureMode', () async {
    final mode = ValueNotifier(false);
    PlatformBridge(pictureMode: mode).attach();
    Future<void> send(bool on) => TestDefaultBinaryMessengerBinding
        .instance
        .defaultBinaryMessenger
        .handlePlatformMessage(
          PlatformBridge.channel.name,
          PlatformBridge.channel.codec.encodeMethodCall(
            MethodCall('pictureMode', on),
          ),
          (_) {},
        );
    await send(true);
    expect(mode.value, isTrue);
    await send(false);
    expect(mode.value, isFalse);
  });

  test(
    "free space from df: also a name with spaces, and the system's reserve",
    () {
      const head =
          'Filesystem 1024-blocks Used Available Capacity Mounted on\n';
      for (final (line, want) in [
        ('/dev/a 100 40 60 40% /', 60 * 1024),
        ('my disk 100 40 60 40% /media/my disk', 60 * 1024),
        ('/dev/a 100 104 -4 104% /', 0),
        ('', null),
      ]) {
        expect(PlatformBridge.parseDf('$head$line'), want);
      }
    },
  );

  test('the multicast lock is shared: off only after its last user', () {
    expect(PlatformBridge.countMulticast(true), isTrue); // the listener: on
    expect(PlatformBridge.countMulticast(true), isFalse); // a cast discovery
    expect(PlatformBridge.countMulticast(false), isFalse); // … ends: kept
    expect(PlatformBridge.countMulticast(false), isTrue); // the last: off
    expect(PlatformBridge.countMulticast(false), isFalse); // an extra off
  });

  test(
    'every start and stop of playback is announced to the platform',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final calls = <Object?>[];
      final cards = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(PlatformBridge.channel, (call) async {
            if (call.method == 'setPlaying') calls.add(call.arguments);
            if (call.method.endsWith('owPlaying')) cards.add(call);
            return null;
          });
      final session = Session(appDir: '/nonexistent');
      session.nowPlaying.value = ItemInfo(
        key: 'live:1',
        kind: ItemKind.live,
        name: 'Channel One',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      session.nowPlaying.value = null;
      await Future<void>.delayed(Duration.zero);
      expect(calls, [
        {'playing': true, 'title': 'Channel One'},
        {'playing': false, 'title': ''},
      ]);
      // The lock screen's card follows, without the stream's URL; its play/pause comes back.
      expect(cards.map((c) => c.method), ['nowPlaying', 'clearNowPlaying']);
      expect(cards.first.arguments, {
        'title': 'Channel One',
        'subtitle': '',
        'artwork': null,
        'playing': true,
        'position': 0.0,
        'duration': 0.0,
        'live': true,
      });
      final actions = <String>[];
      PlatformBridge(pictureMode: ValueNotifier(false))
        ..onMediaCommand = actions.add
        ..attach();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            PlatformBridge.channel.name,
            PlatformBridge.channel.codec.encodeMethodCall(
              const MethodCall('mediaCommand', 'pause'),
            ),
            (_) {},
          );
      expect(actions, ['pause']);
    },
  );

  test('the Now Playing card goes to the Mac too, not to Linux', () async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(PlatformBridge.channel, (call) async {
          calls.add('${defaultTargetPlatform.name} ${call.method}');
          return null;
        });
    final bridge = PlatformBridge(pictureMode: ValueNotifier(false));
    for (final p in [TargetPlatform.macOS, TargetPlatform.linux]) {
      debugDefaultTargetPlatformOverride = p;
      await bridge.clearNowPlaying();
      await bridge.setPlaying(null); // the phones' audio session and service
    }
    expect(calls, ['macOS clearNowPlaying']);
  });

  test(
    'openUrl hands the address to the phone side, false without one',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final urls = <Object?>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(PlatformBridge.channel, (call) async {
        if (call.method == 'openUrl') urls.add(call.arguments);
        return true;
      });
      expect(await PlatformBridge.openUrl('https://example.invalid/r'), isTrue);
      expect(urls, [
        {'url': 'https://example.invalid/r'},
      ]);
      messenger.setMockMethodCallHandler(PlatformBridge.channel, null);
      expect(
        await PlatformBridge.openUrl('https://example.invalid/r'),
        isFalse,
        reason: 'no native side: the caller shows the address',
      );
    },
  );

  test(
    'macOS menu bar: the setting goes native with labels, its menu calls back',
    () async {
      expect(
        [menuBarOn(null), menuBarOn('on'), menuBarOn('off')],
        [true, true, false],
      );
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final sent = <Object?>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(PlatformBridge.channel, (call) async {
        if (call.method == 'setMenuBar') sent.add(call.arguments);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(PlatformBridge.channel, null),
      );
      ItemInfo ch(int i) => ItemInfo(
        key: 'live:$i',
        kind: ItemKind.live,
        name: 'Channel $i',
        category: 'g',
        logo: '',
        archiveDays: 0,
        group: '',
      );
      // Favourites first, then recent ones not among them, ten at most.
      final picks = menuBarPicks(
        [ch(1), ch(2)],
        [for (var i = 2; i < 20; i++) ch(i)],
      );
      expect(picks.map((c) => c.key).take(4), [
        'live:1',
        'live:2',
        'live:3',
        'live:4',
      ]);
      expect(picks.length, menuBarMax);
      // What's on goes stale at the earliest end among the listed programmes: the menu is sent again then (a second
      // later, so the guide has the next one); no programme, no wake.
      ProgrammeInfo prog(int stop, {int start = 0}) => ProgrammeInfo(
        id: 1,
        channel: 'c',
        start: start,
        stop: stop,
        title: 't',
        subTitle: '',
        desc: '',
        category: '',
        episode: '',
        icon: '',
      );
      final at = DateTime.fromMillisecondsSinceEpoch(1000 * 1000);
      expect(
        menuBarRefreshIn([
          NowNext(now: prog(1600)),
          const NowNext(),
          NowNext(now: prog(1300)),
        ], at),
        const Duration(seconds: 301),
      );
      expect(menuBarRefreshIn([const NowNext()], at), isNull);
      expect(
        menuBarRefreshIn([NowNext(next: prog(1300, start: 1100))], at),
        const Duration(seconds: 101),
        reason: 'a channel between programmes: the next one starts',
      );
      expect(
        menuBarRefreshIn([NowNext(now: prog(900))], at),
        isNull,
        reason: 'already over: no busy loop',
      );
      await applyMenuBar(
        true,
        channels: [(key: 'live:1', title: 'Channel 1', subtitle: 'News')],
      );
      final args = sent.single as Map;
      expect(args['enabled'], isTrue);
      expect(args['channels'], [
        {'key': 'live:1', 'title': 'Channel 1', 'subtitle': 'News'},
      ]);
      expect(
        (args['labels'] as Map).keys,
        containsAll([
          ...['open', 'toggle', 'stop', 'quit'],
          // gerdTV's entries in the Mac's main menu (MainMenu in MainFlutterWindow.swift reads these names).
          ...[
            'settings',
            'find',
            'playback',
            'back10',
            'fwd10',
            'prev',
            'next',
          ],
        ]),
      );
      // A profile opening (its library arrives after the session started) fills the menu with its channels.
      sent.clear();
      final session = Session(appDir: '/nonexistent')
        ..library = _MenuLibrary(ch(1));
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      session.notifyListeners();
      await pumpEventQueue();
      expect(
        [
          for (final c in (sent.last as Map)['channels'] as List)
            (c as Map)['key'],
        ],
        ['live:1'],
      );
      final actions = <String>[];
      PlatformBridge(pictureMode: ValueNotifier(false))
        ..onMenuBar = actions.add
        ..attach();
      await messenger.handlePlatformMessage(
        PlatformBridge.channel.name,
        PlatformBridge.channel.codec.encodeMethodCall(
          const MethodCall('menuBar', 'stop'),
        ),
        (_) {},
      );
      await messenger.handlePlatformMessage(
        PlatformBridge.channel.name,
        PlatformBridge.channel.codec.encodeMethodCall(
          const MethodCall('menuBar', 'play:live:1'),
        ),
        (_) {},
      );
      expect(actions, ['stop', 'play:live:1']);
      // Linux: the same setting is the tray; turning it off tells the native side (no hiding on close), and macOS
      // never gets setTray. (On needs nativeapi's library: the integration run starts it.)
      final tray = <Object?>[];
      messenger.setMockMethodCallHandler(PlatformBridge.channel, (call) async {
        if (call.method == 'setTray') tray.add(call.arguments);
        return null;
      });
      Future<void> off() => applyTray(
        false,
        labels: const {},
        png: Uint8List(0),
        onAction: actions.add,
      );
      await off();
      expect(tray, isEmpty, reason: 'not on macOS');
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      await off();
      expect(tray, [
        {'enabled': false},
      ]);
    },
  );

  test('iOS PiP: the floating window\'s buttons arrive as commands, and mpv\'s PiP calls carry no stream URL', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(PlatformBridge.channel, (call) async {
          calls.add(call);
          return call.method == 'startPip' ? true : null;
        });
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final bridge = PlatformBridge(pictureMode: ValueNotifier(false))..attach();
    calls.clear(); // attach asks for Reduce Transparency
    final got = <(String, double)>[];
    bridge.onPipCommand = (a, s) => got.add((a, s));
    for (final c in [
      {'action': 'pause'},
      {'action': 'skip', 'secs': -15.0},
    ]) {
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            PlatformBridge.channel.name,
            PlatformBridge.channel.codec.encodeMethodCall(
              MethodCall('pipCommand', c),
            ),
            (_) {},
          );
    }
    expect(got, [('pause', 0.0), ('skip', -15.0)]);
    // The window itself: shown or not (the app shows no second picture), its restore button, and its X (ends
    // playback: Session.stopPlayback).
    final shown = <bool>[];
    bridge.pip.addListener(() => shown.add(bridge.pip.value));
    var restored = 0, closed = 0;
    bridge.onPipRestore = () => restored++;
    bridge.onPipClosed = () => closed++;
    for (final c in const [
      MethodCall('pip', true),
      MethodCall('pipRestore'),
      MethodCall('pip', false),
      MethodCall('pip', true),
      MethodCall('pip', false),
      MethodCall('pipClosed'),
    ]) {
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            PlatformBridge.channel.name,
            PlatformBridge.channel.codec.encodeMethodCall(c),
            (_) {},
          );
    }
    expect(shown, [true, false, true, false]);
    expect(restored, 1);
    expect(closed, 1);
    await bridge.preparePip(true);
    await bridge.pipState(
      playing: true,
      position: 12,
      duration: 3600,
      live: false,
    );
    expect(await bridge.startApplePip(), isTrue);
    expect(calls.map((c) => c.method), ['preparePip', 'pipState', 'startPip']);
    expect(calls.last.arguments, isNull, reason: 'no hand-over URL');
    // Other platforms send nothing.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await bridge.preparePip(false);
    expect(calls, hasLength(3));
    // Floating on leaving is Android's and iOS's alike, apart from setPlaying; desktop has none.
    await bridge.setFloating(true);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await bridge.setFloating(false);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await bridge.setFloating(true);
    expect(calls.skip(3).map((c) => (c.method, (c.arguments as Map)['on'])), [
      ('setFloating', true),
      ('setFloating', false),
    ]);
  });

  test('setLogo sends the name and, on Linux, a PNG of the logo', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(PlatformBridge.channel, (call) async {
          calls.add(call);
          return null;
        });
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await PlatformBridge(pictureMode: ValueNotifier(false))
        .setLogo(AppLogo.signal);
    expect(calls.single.method, 'setLogo');
    final args = calls.single.arguments as Map;
    expect(args['name'], 'signal');
    // Linux: the window icon arrives as PNG bytes (the PNG signature starts with 0x89 'P' 'N' 'G').
    expect((args['png'] as Uint8List).sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
  });

  test('voice search: Android only, the words heard or null', () async {
    final asked = <String>[];
    String? answer = '  ARD Sport ';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(PlatformBridge.channel, (call) async {
          asked.add(call.method);
          return call.method == 'voiceAvailable' ? true : answer;
        });
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(
      await PlatformBridge(pictureMode: ValueNotifier(false)).voiceAvailable,
      isFalse,
      reason: 'no mic on desktop (dictation elsewhere)',
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final bridge = PlatformBridge(pictureMode: ValueNotifier(false));
    expect(await bridge.voiceAvailable, isTrue);
    expect(await bridge.listen('Search'), 'ARD Sport');
    answer = null; // cancelled
    expect(await bridge.listen('Search'), isNull);
    expect(asked, ['voiceAvailable', 'listen', 'listen']);
  });
}
