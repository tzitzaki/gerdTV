// New, because nothing owned it: gerdTV tells about a new version by itself. A version found by the update check puts
// a dot on the way to Settings and this platform's step on top there; a newer one replaces it. The checks themselves
// (signature, version, platform) are the core's tests (update.rs); every phone section's way to Settings is
// tv_layout_test.dart's.
// Extended: the automatic checks run 5 s after the start, then hourly, and on coming back to the front once the last
// one is an hour old (owner decision; it was 30 s and every 12 h), and never outside release builds.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/settings_screen.dart';
import 'package:gerdtv/screens/update_hint.dart';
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
    'a new version puts a dot on Settings and its step on top there',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final session = Session(secrets: MemorySecrets(), appDir: '/nonexistent');
      addTearDown(session.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            appBar: AppBar(actions: [SettingsButton(session: session)]),
            body: SettingsScreen(session: session),
          ),
        ),
      );
      expect(find.byKey(const Key('update.dot')), findsNothing);
      expect(find.byKey(const Key('update.tile')), findsNothing);
      await session.updater.check();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('update.dot')), findsOneWidget);
      expect(find.text('Version 0.991231.1 is available'), findsOneWidget);
      // Not fetched yet (the test runs as Linux): the step fetches first.
      expect(find.text('Download'), findsOneWidget);
      // Above every category, so the dot leads straight to it.
      expect(
        tester.getBottomLeft(find.byKey(const Key('update.tile'))).dy,
        lessThanOrEqualTo(
          tester.getTopLeft(find.byKey(const Key('settings.cat.services'))).dy,
        ),
      );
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
