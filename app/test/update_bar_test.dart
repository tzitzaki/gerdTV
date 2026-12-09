// New, because nothing owned it: gerdTV tells about a new version by itself. A version found by the update check
// shows the bar under the app with this platform's step; closing it hides it for that version, and a newer one
// shows it again. The checks themselves (signature, version, platform) are the core's tests (update.rs).
// Extended: the bar is pumped where the app puts it (GerdTvApp's builder, outside the navigator). Its close button's
// tooltip needs an overlay there; without one the whole window turned into a grey error box on macOS.
// Extended: the automatic checks run 5 s after the start, then hourly, and on coming back to the front once the last
// one is an hour old (owner decision; it was 30 s and every 12 h), and never outside release builds.
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/services/updater.dart';
import 'package:gerdtv/src/rust/api/update.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';
import 'support/memory_secrets.dart';

/// Counts the automatic rounds instead of checking.
class _CountingUpdater extends Updater {
  int rounds = 0;

  @override
  Future<void> auto() async => rounds++;
}

class _UpdateCore extends FakeCore {
  String version = '0.991231.1';

  @override
  Future<UpdateInfo?> crateApiUpdateCheckUpdate({
    required String platform,
  }) async => UpdateInfo(
    version: version,
    notes: 'Notes',
    asset: 'gerdTV-linux-x64-$version.tar.gz',
    size: BigInt.one,
    sha256: '00',
    minOs: '',
    url: 'https://example.invalid/$version',
  );
}

void main() {
  late _UpdateCore core;
  setUpAll(() => core = useFakeCore(_UpdateCore()) as _UpdateCore);

  testWidgets(
    'a new version shows the bar; closed it stays away until a newer one',
    (tester) async {
      final session = Session(secrets: MemorySecrets(), appDir: '/nonexistent');
      await tester.pumpWidget(GerdTvApp(session: session));
      expect(find.byKey(const Key('update.bar')), findsNothing);
      await session.updater.check();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('Version 0.991231.1 is available'), findsOneWidget);
      // Not fetched yet (the test runs as Linux): the step fetches first.
      expect(find.text('Download'), findsOneWidget);
      // Readable on the bar's colour: the step and the close button use its foreground (the button's default
      // primary-coloured text was nearly invisible on the iPhone).
      final bar = Theme.of(tester.element(find.byKey(const Key('update.bar'))))
          .colorScheme
          .onPrimaryContainer;
      final step = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byKey(const Key('update.bar.action')),
          matching: find.byType(RichText),
        ),
      );
      expect(step.text.style?.color, bar);
      expect(
        IconTheme.of(
          tester.element(
            find.descendant(
              of: find.byKey(const Key('update.bar.close')),
              matching: find.byType(Icon),
            ),
          ),
        ).color,
        bar,
      );
      await tester.tap(find.byKey(const Key('update.bar.close')));
      await tester.pump();
      expect(find.byKey(const Key('update.bar')), findsNothing);
      await session.updater.check(); // the same version again: stays closed
      await tester.pump();
      expect(find.byKey(const Key('update.bar')), findsNothing);
      core.version = '0.991231.2';
      await session.updater.check();
      await tester.pump();
      expect(find.text('Version 0.991231.2 is available'), findsOneWidget);
    },
  );

  testWidgets('checks at start, hourly and on resume', (tester) async {
    var clock = DateTime(2026, 1, 1, 12);
    final u = _CountingUpdater()..now = () => clock;
    u.startAuto(release: false);
    await tester.pump(const Duration(hours: 2));
    expect(u.rounds, 0, reason: 'never outside release builds');

    u.startAuto(release: true);
    await tester.pump(Updater.firstCheck);
    expect(u.rounds, 1, reason: '5 s after the start');
    await tester.pump(Updater.every);
    expect(u.rounds, 2, reason: 'hourly');

    // Back to the front: soon after a check nothing happens; an hour later (the timers stood still) it checks.
    Future<void> resume() async {
      // The steps the platform reports (the listener asserts each transition).
      for (final s in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
      await tester.pump();
    }

    clock = clock.add(const Duration(minutes: 10));
    await resume();
    expect(u.rounds, 2);
    clock = clock.add(Updater.every);
    await resume();
    expect(u.rounds, 3, reason: 'on resume after an hour');
    u.dispose();
  });
}
