// New, because nothing owns Cast on the app side: what can be cast, and the bar that shows a running cast with Stop.
// Extended: the bar is pumped where the app puts it (GerdTvApp's builder, outside the navigator), where its buttons'
// tooltips need an overlay of their own.
// Extended: where the frame (AppFrame) puts the bar and the screen's insets: under the status bar on a phone, at the
// bottom elsewhere, and the pages never keep the inset of the side a bar took (the gap above an iPhone's mini player).
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/services/casting.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/cast.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

class _FakeCastHandle extends Fake implements CastHandle {
  _FakeCastHandle({this.playingError});
  Object? playingError;
  int playingCalls = 0;
  int stopped = 0;

  @override
  Future<bool> playing() async {
    playingCalls++;
    if (playingError != null) throw playingError!;
    return true;
  }

  @override
  Future<void> stop() async {
    stopped++;
  }
}

class _CastSession extends Session {
  _CastSession(Library lib) : super(appDir: '/nonexistent') {
    library = lib;
  }

  @override
  Future<void> stopPlayback() async {}
}

class _CastLibrary extends Fake implements Library {
  final starts = <String, Completer<CastHandle>>{};

  @override
  Future<CastHandle> castStart({
    required CastDeviceInfo device,
    required String key,
    required String title,
    required String cacheDir,
  }) => starts[device.name]!.future;
}

ItemInfo item(String key) => ItemInfo(
  key: key,
  kind: ItemKind.live,
  name: 'Channel One',
  category: 'g',
  logo: '',
  archiveDays: 0,
  group: '',
);

void main() {
  setUpAll(useFakeCore);

  test('the library\'s items can be cast, archives and files can\'t', () {
    for (final (key, want) in [
      ('live:1', true),
      ('movie:2', true),
      ('catchup:live:1:100', false),
      ('premiumize:abc', false),
      ('recording:3', false),
    ]) {
      expect(castable(item(key)), want, reason: key);
    }
  });

  testWidgets('the bar shows the cast and Stop ends it', (tester) async {
    final session = Session(appDir: '/nonexistent');
    await tester.pumpWidget(GerdTvApp(session: session));
    expect(find.byKey(const Key('cast.bar')), findsNothing);
    session.casting.active.value = (
      device: 'Living room',
      item: item('live:1'),
      paused: false,
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('On Living room'), findsOneWidget);
    await tester.tap(find.byKey(const Key('cast.stop')));
    await tester.pump();
    expect(find.byKey(const Key('cast.bar')), findsNothing);
  });

  for (final (form, platform, size, top) in [
    ('phone', TargetPlatform.android, const Size(390, 800), true),
    ('tablet', TargetPlatform.android, const Size(1024, 768), false),
    ('desktop', TargetPlatform.macOS, const Size(1280, 800), false),
  ]) {
    testWidgets(
      '$form: the bar sits ${top ? 'under the status bar' : 'at the bottom'} and takes its inset',
      (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.view.padding = const FakeViewPadding(top: 40, bottom: 30);
        addTearDown(tester.view.reset);
        final session = Session(appDir: '/nonexistent');
        await tester.pumpWidget(GerdTvApp(session: session));
        session.casting.active.value = (
          device: 'Living room',
          item: item('live:1'),
          paused: false,
        );
        await tester.pump();
        final bar = tester.getRect(find.byKey(const Key('cast.bar')));
        final pages = MediaQuery.paddingOf(
          session.navigatorKey.currentContext!,
        );
        if (top) {
          expect(bar.top, 40, reason: 'right under the status bar');
          expect(pages.top, 0, reason: 'the bar took the status bar');
          expect(pages.bottom, 30);
        } else {
          expect(bar.bottom, size.height, reason: 'at the bottom');
          expect(pages.bottom, 0, reason: 'the bar took the home indicator');
          expect(pages.top, 40);
        }
        debugDefaultTargetPlatformOverride = null;
      },
    );
  }

  testWidgets(
    'overtaken start stops its late handle instead of installing it, and watch timer handles playing() errors',
    (tester) async {
      // Ensure getTemporaryDirectory resolves in tests without hitting a missing plugin channel.
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        pathChannel,
        (_) async => '/tmp',
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          pathChannel,
          null,
        ),
      );

      final lib = _CastLibrary();
      final session = _CastSession(lib);
      addTearDown(session.dispose);

      const dev1 = CastDeviceInfo(
        name: 'Living room',
        host: '1.1.1.1',
        port: 1,
      );
      const dev2 = CastDeviceInfo(name: 'Bedroom', host: '1.1.1.2', port: 1);
      final c1 = lib.starts['Living room'] = Completer<CastHandle>();
      final c2 = lib.starts['Bedroom'] = Completer<CastHandle>();
      final h1 = _FakeCastHandle();
      final h2 = _FakeCastHandle();

      // Start dev1, then start dev2 before dev1 finishes connecting.
      final f1 = session.casting.start(dev1, item('live:1'));
      await tester.pump(); // it asks dev1 now
      final f2 = session.casting.start(dev2, item('live:2'));
      c2.complete(h2);
      await f2;
      expect(session.casting.active.value?.device, 'Bedroom');

      // dev1's late handle must be stopped instead of replacing dev2.
      c1.complete(h1);
      await f1;
      expect(h1.stopped, 1);
      expect(h2.stopped, 0);
      expect(session.casting.active.value?.device, 'Bedroom');

      // Starting again cancels the previous watch timer before installing a new one.
      final c3 = lib.starts['Living room'] = Completer<CastHandle>();
      final h3 = _FakeCastHandle(playingError: 'socket closed');
      final f3 = session.casting.start(dev1, item('live:3'));
      c3.complete(h3);
      await f3;
      expect(h2.stopped, 1);
      expect(session.casting.active.value?.device, 'Living room');

      // Watch timer tick: h2 is no longer polled, and h3.playing() throwing ends the cast without crashing.
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
      expect(h2.playingCalls, 0);
      expect(h3.playingCalls, 1);
      expect(h3.stopped, 1);
      expect(session.casting.active.value, isNull);

      // Start overtaken by stop() stops the late handle instead of installing it.
      final c4 = lib.starts['Bedroom'] = Completer<CastHandle>();
      final h4 = _FakeCastHandle();
      final f4 = session.casting.start(dev2, item('live:4'));
      await tester.pump();
      await session.casting.stop();
      c4.complete(h4);
      await f4;
      expect(h4.stopped, 1);
      expect(session.casting.active.value, isNull);
    },
  );
}
