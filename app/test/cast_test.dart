// New, because nothing owns Cast on the app side: what can be cast, and the bar that shows a running cast with Stop.
// Extended: the bar is pumped where the app puts it (GerdTvApp's builder, outside the navigator), where its buttons'
// tooltips need an overlay of their own.
// Extended: where the frame (AppFrame) puts the bar and the screen's insets: under the status bar on a phone, at the
// bottom elsewhere, and the pages never keep the inset of the side a bar took (the gap above an iPhone's mini player).
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/services/casting.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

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
}
