// New, because nothing owns the "Still watching?" idle guard: asks after 4 h without input, input restarts the 4 h,
// unanswered stops playback once after 60 s, answering keeps watching, cancel leaves no timer, and the dialog fits
// the mini player window, focuses Keep watching, answers on any key/tap except Stop, and closes when asking clears.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/player/still_watching.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('asks after 4 h and stops once if unanswered for 60 s', (
    tester,
  ) async {
    var stops = 0;
    final sw = StillWatching(() => stops++, now: tester.binding.clock.now);
    sw.start();
    await tester.pump(const Duration(hours: 3, minutes: 59, seconds: 59));
    expect(sw.asking.value, isFalse);
    expect(stops, 0);

    await tester.pump(const Duration(seconds: 1));
    expect(sw.asking.value, isTrue);
    expect(sw.secondsLeft, 60);
    expect(stops, 0);

    await tester.pump(const Duration(seconds: 59));
    expect(sw.asking.value, isTrue);
    expect(sw.secondsLeft, 1);
    expect(stops, 0);

    await tester.pump(const Duration(seconds: 1));
    expect(sw.asking.value, isFalse);
    expect(stops, 1);

    // Does not fire a second time.
    await tester.pump(const Duration(hours: 5));
    expect(stops, 1);
  });

  testWidgets('input restarts the 4 h without asking early', (tester) async {
    var stops = 0;
    final sw = StillWatching(() => stops++, now: tester.binding.clock.now);
    sw.start();
    await tester.pump(const Duration(hours: 2));
    sw.active();
    // At the original 4 h mark the single timer re-arms for the remaining 2 h.
    await tester.pump(const Duration(hours: 2));
    expect(sw.asking.value, isFalse);
    await tester.pump(const Duration(hours: 1, minutes: 59, seconds: 59));
    expect(sw.asking.value, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(sw.asking.value, isTrue);
    sw.cancel();
  });

  testWidgets('answering keeps playback running and restarts the 4 h', (
    tester,
  ) async {
    var stops = 0;
    final sw = StillWatching(() => stops++, now: tester.binding.clock.now);
    sw.start();
    await tester.pump(const Duration(hours: 4));
    expect(sw.asking.value, isTrue);

    await tester.pump(const Duration(seconds: 30));
    sw.active();
    expect(sw.asking.value, isFalse);
    // Past the old 60 s deadline: does not stop.
    await tester.pump(const Duration(minutes: 2));
    expect(stops, 0);
    expect(sw.asking.value, isFalse);

    // Asks again 4 h after the answer.
    await tester.pump(const Duration(hours: 3, minutes: 58));
    expect(sw.asking.value, isTrue);
    sw.cancel();
  });

  testWidgets('cancel leaves no timer and never stops playback', (
    tester,
  ) async {
    var stops = 0;
    final sw = StillWatching(() => stops++, now: tester.binding.clock.now);
    // Input before start does nothing.
    sw.active();
    sw.start();
    await tester.pump(const Duration(hours: 1));
    sw.cancel();
    await tester.pump(const Duration(hours: 5));
    expect(sw.asking.value, isFalse);
    expect(stops, 0);

    // Cancel while asking also clears the prompt and grace timer.
    sw.start();
    await tester.pump(const Duration(hours: 4));
    expect(sw.asking.value, isTrue);
    sw.cancel();
    expect(sw.asking.value, isFalse);
    await tester.pump(const Duration(minutes: 2));
    expect(stops, 0);
  });

  testWidgets(
    'dialog fits mini player, counts down, handles Keep watching / Stop / keys / external close',
    (tester) async {
      // Desktop mini player size (480 × 270, and smaller down to 320 × 180).
      tester.view.physicalSize = const Size(320, 180);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var stops = 0;
      final nav = GlobalKey<NavigatorState>();
      final sw = StillWatching(() => stops++, now: tester.binding.clock.now);
      sw.asking.addListener(() {
        if (sw.asking.value) {
          unawaited(showStillWatchingDialog(nav, sw, onStop: () => stops++));
        }
      });

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          locale: const Locale('en'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: SizedBox.expand()),
        ),
      );

      // 1) Opens after 4 h, counts down, Keep watching is autofocused (OK / Enter answers).
      sw.start();
      await tester.pump(const Duration(hours: 4));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsOneWidget);
      expect(find.text('Still watching?'), findsOneWidget);
      expect(
        tester.takeException(),
        isNull,
        reason: 'fits 320x180 mini player',
      );
      await tester.pump(const Duration(seconds: 5));
      expect(find.textContaining('55'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsNothing);
      expect(sw.asking.value, isFalse);
      expect(stops, 0);

      // 2) Any key (other than focus navigation) answers as Keep watching.
      await tester.pump(const Duration(hours: 4));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsNothing);
      expect(sw.asking.value, isFalse);
      expect(stops, 0);

      // 3) Closes itself when asking becomes false (e.g. remote command).
      await tester.pump(const Duration(hours: 4));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsOneWidget);
      sw.active();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsNothing);
      expect(stops, 0);

      // 4) A remote reaches Stop with the arrows, and its OK stops.
      await tester.pump(const Duration(hours: 4));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsNothing);
      expect(stops, 1);
      sw.start();

      // ... and a keyboard with Shift+Tab: Shift alone is no answer.
      await tester.pump(const Duration(hours: 4));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(stops, 2);
      sw.start();

      // 5) Answered or timed out before it was drawn (the app in the background): it closes itself.
      await tester.pump(const Duration(hours: 4));
      sw.active();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsNothing);

      // 6) Stop button stops playback and closes the dialog.
      await tester.pump(const Duration(hours: 4));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('stillWatching.stop')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stillWatching.dialog')), findsNothing);
      expect(sw.asking.value, isFalse);
      expect(stops, 3);
    },
  );
}
