// TEMPORARY (removed before the merge): walks to every kind of native glass and holds still while the workflow takes
// a picture of the simulator's or the Mac's screen; Flutter's own pictures don't contain native views.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/glass.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/screens/player_screen.dart';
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
    await shot('home');
    await tapReady(tester, find.text('Movies').first);
    await shot('movies');
    final nav = session.navigatorKey;
    BuildContext page() => nav.currentContext!;

    showSheet<void>(
      context: page(),
      showDragHandle: true,
      builder: (_) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final t in ['Play', 'My list', 'Download', 'Not interested'])
            ListTile(leading: const Icon(Icons.play_arrow), title: Text(t)),
          const SizedBox(height: 32),
        ],
      ),
    );
    await shot('sheet');
    nav.currentState!.pop();
    await hold(800);
    showGlassDialog<void>(
      context: page(),
      builder: (_) => AlertDialog(
        title: const Text('Remove the account?'),
        content: const Text('Favourites and history on this device go too.'),
        actions: [
          TextButton(onPressed: () {}, child: const Text('Cancel')),
          FilledButton(onPressed: () {}, child: const Text('Remove')),
        ],
      ),
    );
    await shot('dialog');
    nav.currentState!.pop();
    await shot('after');
    final channels = (await tester.runAsync(() async {
      final lib = session.library!;
      final group = (await lib.categories(
        kind: ItemKind.live,
        sort: 'provider',
      )).first;
      return lib.items(
        kind: ItemKind.live,
        category: group.id,
        sort: 'provider',
        limit: 5,
        offset: 0,
      );
    }))!;
    nav.currentState!.push(PlayerScreen.route(session, channels.first));
    await hold(6000);
    await tester.tapAt(tester.getCenter(find.byType(PlayerScreen)));
    await hold(1000);
    debugPrint('SHOT player');
    await hold(9000);
    debugPrint('SHOT end');
    await tester.runAsync(session.stopPlayback);
  }, timeout: const Timeout(Duration(minutes: 12)));
}
