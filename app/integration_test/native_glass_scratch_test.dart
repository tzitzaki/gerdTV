// TEMPORARY (removed before the merge): walks to every kind of native glass and holds still while the workflow takes
// a picture of the simulator's or the Mac's screen; Flutter's own pictures don't contain native views.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/screens/section_bar.dart';
import 'package:gerdtv/screens/settings_screen.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/theme.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('native glass', (tester) async {
    await initCore();
    MediaKit.ensureInitialized();
    final dir = await Directory.systemTemp.createTemp('gerdtv-glass');
    final session = Session(secrets: MemorySecrets(), appDir: dir.path);
    Future<void> hold(int ms) async {
      final end = DateTime.now().add(Duration(milliseconds: ms));
      while (DateTime.now().isBefore(end)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
      }
    }

    Future<void> shot(String name) async {
      await hold(1200);
      debugPrint('SHOT $name');
      await hold(12000); // simctl's first pictures take seconds
    }

    tester.platformDispatcher.localesTestValue = [const Locale('en')];
    await tester.runAsync(session.start);
    await tester.pumpWidget(GerdTvApp(session: session, tv: false));
    await waitFor(tester, find.text('Welcome to gerdTV'));
    await tester.runAsync(
      () => session.addProfile(
        const ProfileInfo(
          id: '',
          name: 'Mock',
          source: SourceKind.xtream,
          server: mockXc,
          userAgent: '',
        ),
        const ['testuser', 'testpass'],
      ),
    );
    await waitFor(tester, find.byKey(const Key('home.greeting')));
    const channel = MethodChannel('gerdtv/glass');
    Future<void> probe() async => debugPrint(
      'PROBE ${await tester.runAsync(() => channel.invokeMethod<String>('probe'))}',
    );
    final size = tester.view.physicalSize / tester.view.devicePixelRatio;
    final ipad = size.width > 600;
    Finder bar = find.byType(SectionBar);
    Offset tab(int i, int n) {
      final r = tester.getRect(bar);
      return Offset(r.left + r.width * (i + 0.5) / n, r.center.dy);
    }

    void where(String what) => debugPrint(
      'WHERE $what: ${tester.widget<SectionBar>(bar).selected} ${tester.getRect(bar)} of $size',
    );
    await shot('home');
    await probe();
    where('start');
    // A real tap on Movies.
    var at = tab(2, 5);
    debugPrint('IDB tap ${at.dx.round()} ${at.dy.round()}');
    await hold(6000);
    where('after a tap on 2');
    await shot('tapped');
    // A real drag from there to the last one.
    final to = tab(4, 5);
    debugPrint(
      'IDB swipe ${at.dx.round()} ${at.dy.round()} ${to.dx.round()} ${to.dy.round()} --duration 4',
    );
    await hold(2500);
    debugPrint('SHOT dragging');
    await hold(7000);
    where('after a drag to 4');
    await shot('mediathek');
    // A tap through the empty middle reaches Flutter.
    final nav = session.navigatorKey;
    session.showSettings!();
    await shot('settings');
    nav.currentState!.pop();
    await hold(1000);
    showSheet<void>(
      context: nav.currentContext!,
      showDragHandle: true,
      builder: (_) => const SizedBox(height: 260, child: Text('A sheet')),
    );
    await shot('sheet');
    nav.currentState!.pop();
    await hold(1000);
    session.premiumizeToken = 'x';
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    session.notifyListeners();
    await shot('six');
    await probe();
    final first = tab(0, 6);
    debugPrint('IDB tap ${first.dx.round()} ${first.dy.round()}');
    await hold(5000);
    where('after a tap on 0 of 6');
    if (!ipad) {
      await tester.tap(find.byKey(const Key('home.settings')));
      await hold(1500);
      debugPrint(
        'WHERE settings page: ${find.byType(SettingsScreen).evaluate().length}',
      );
    }
    debugPrint('SHOT end');
    await hold(4000);
    await tester.runAsync(session.stopPlayback);
  }, timeout: const Timeout(Duration(minutes: 12)));
}
