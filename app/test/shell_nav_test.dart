// New, because nothing owned the shell's remote navigation: after a section switch the D-pad must still reach a
// control (focus sat on the shell's own full-window node, where no arrow finds a target: the Shield looked frozen in
// Settings); and the remote's Back ladder: a section's content → the menu → on Android "press Back again" → exit.
// Extended: a player closed from outside while it is already leaving never reaches the shell's Back (its loop kept
// popping, and on Android three pops within 2 s would have closed the app).
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/main.dart' show AppFrame;
import 'package:gerdtv/screens/keyboard_help.dart';
import 'package:gerdtv/screens/player_screen.dart' show closeFromOutside;
import 'package:gerdtv/screens/search_all_screen.dart';
import 'package:gerdtv/screens/settings_screen.dart';
import 'package:gerdtv/screens/shell.dart';
import 'package:gerdtv/services/session.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

void main() {
  setUpAll(useFakeCore);

  /// The shell as the app builds it (main.dart): one focus policy, Up/Down out of fields, Esc closing pages.
  /// Premiumize linked and no provider: two sections (Premiumize, Settings), so the menu shows.
  Future<Session> pump(WidgetTester tester, Size size) async {
    final session = Session(appDir: 'unused-by-the-fake')
      ..premiumizeToken = 'key';
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: session.navigatorKey,
        locale: const Locale('en'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) =>
            AppFrame(tv: false, navigator: session.navigatorKey, child: child!),
        home: Shell(session: session),
      ),
    );
    await tester.pumpAndSettle();
    return session;
  }

  bool focusIn(Finder f) {
    final ctx = FocusManager.instance.primaryFocus?.context;
    return ctx != null &&
        find
            .ancestor(of: find.byElementPredicate((e) => e == ctx), matching: f)
            .evaluate()
            .isNotEmpty;
  }

  for (final (form, size, menu) in [
    ('wide', const Size(1280, 800), find.byType(NavigationRail)),
    ('phone', const Size(390, 844), find.byType(NavigationBar)),
  ]) {
    testWidgets(
      '$form: the D-pad reaches the menu and the section after a switch',
      (tester) async {
        await pump(tester, size);
        // At start the menu has the focus (its selected section), not an invisible node.
        expect(focusIn(menu), isTrue, reason: 'focus starts on the menu');
        // OK on Settings switches to it; the focus stays on the menu, and an arrow goes into the section.
        final settings = find.descendant(
          of: menu,
          matching: find.text('Settings'),
        );
        Focus.of(tester.element(settings)).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(focusIn(menu), isTrue, reason: 'OK keeps the focus on the menu');
        await tester.sendKeyEvent(
          form == 'wide'
              ? LogicalKeyboardKey.arrowRight
              : LogicalKeyboardKey.arrowUp,
        );
        await tester.pumpAndSettle();
        expect(
          focusIn(find.byType(SettingsScreen)),
          isTrue,
          reason: 'an arrow from the menu lands in Settings',
        );
      },
    );
  }

  testWidgets('Back: content → menu → on Android twice to exit', (
    tester,
  ) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        calls.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pump(tester, const Size(1280, 800));
    final rail = find.byType(NavigationRail);
    final hint = find.text('Press Back again to exit');
    Future<void> back() async {
      await tester.binding.handlePopRoute();
      await tester.pump();
    }

    // Into a section's content, then Back: the menu has the focus again.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focusIn(rail), isFalse, reason: 'the arrow left the menu');
    await back();
    expect(focusIn(rail), isTrue, reason: 'Back leads to the menu');

    // Not Android: Back on the menu does nothing (flutter_test runs as Android by default).
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await back();
    expect(hint, findsNothing);
    expect(calls, isNot(contains('SystemNavigator.pop')));

    // Android: the first Back on the menu asks, the second one within the window closes the app.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await back();
    expect(hint, findsOneWidget);
    expect(calls, isNot(contains('SystemNavigator.pop')));
    await back();
    expect(calls, contains('SystemNavigator.pop'));
    debugDefaultTargetPlatformOverride = null;
    await tester.pumpAndSettle(); // the hint times out
  });

  testWidgets('a player closed from outside while leaving stays out of Back', (
    tester,
  ) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        calls.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final session = await pump(tester, const Size(1280, 800));
    // Focus in a section's content, as when a channel was started from a list.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    final rail = find.byType(NavigationRail);
    expect(focusIn(rail), isFalse);
    // The player (a plain page here) is leaving when the stream ends from outside.
    final nav = session.navigatorKey.currentState!;
    final player = MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('player')),
    );
    unawaited(nav.push(player));
    await tester.pumpAndSettle();
    nav.pop();
    await tester.pump();
    await closeFromOutside(nav, player);
    await tester.pumpAndSettle();
    expect(find.text('Press Back again to exit'), findsNothing);
    expect(calls, isNot(contains('SystemNavigator.pop')));
    expect(focusIn(rail), isFalse, reason: 'the focus stays where it was');
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets("the Mac menu's Settings… closes what is on top", (tester) async {
    final session = await pump(tester, const Size(1280, 800));
    unawaited(
      session.navigatorKey.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const Text('on top')),
      ),
    );
    await tester.pumpAndSettle();
    session.showSettings!();
    await tester.pumpAndSettle();
    expect(find.text('on top'), findsNothing);
    expect(find.byType(SettingsScreen), findsOneWidget);
  });

  testWidgets('/, Ctrl+F and typing on Premiumize open SearchAllScreen', (
    tester,
  ) async {
    await pump(tester, const Size(1280, 800));
    // Starts on Premiumize (no provider, Premiumize linked).
    await tester.sendKeyEvent(LogicalKeyboardKey.slash);
    await tester.pumpAndSettle();
    expect(find.byType(SearchAllScreen), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('searchAll.field')))
          .controller!
          .text,
      isEmpty,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byType(SearchAllScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.keyT, character: 't');
    await tester.pumpAndSettle();
    expect(find.byType(SearchAllScreen), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('searchAll.field')))
          .controller!
          .text,
      't',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '?: opens keyboard help once, ignored in text fields, Esc closes',
    (tester) async {
      await pump(tester, const Size(1280, 800));
      // Matches by typed character ('?'), not key code, so any keyboard layout works.
      await tester.sendKeyEvent(LogicalKeyboardKey.slash, character: '?');
      await tester.pumpAndSettle();
      expect(find.byType(KeyboardHelpDialog), findsOneWidget);
      expect(find.text('Everywhere'), findsOneWidget);
      expect(find.text('Player'), findsOneWidget);
      expect(find.text('Ctrl+F'), findsOneWidget);

      // A second '?' while open must not stack a second dialog (different key code, same character: German layout).
      await tester.sendKeyEvent(LogicalKeyboardKey.minus, character: '?');
      await tester.pumpAndSettle();
      expect(find.byType(KeyboardHelpDialog), findsOneWidget);

      // Esc closes it.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(KeyboardHelpDialog), findsNothing);

      // macOS shows Cmd instead of Ctrl.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await tester.sendKeyEvent(LogicalKeyboardKey.minus, character: '?');
      await tester.pumpAndSettle();
      expect(find.text('Cmd+F'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(KeyboardHelpDialog), findsNothing);
      debugDefaultTargetPlatformOverride = null;

      // Inside a text field, '?' is left unhandled so it types into the field instead of opening help.
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.pumpAndSettle();
      expect(find.byType(SearchAllScreen), findsOneWidget);
      final field = find.byKey(const Key('searchAll.field'));
      await tester.tap(field);
      await tester.pump();
      final handled = await tester.sendKeyEvent(
        LogicalKeyboardKey.slash,
        character: '?',
      );
      await tester.pumpAndSettle();
      expect(handled, isFalse, reason: 'text field keeps ?');
      expect(find.byType(KeyboardHelpDialog), findsNothing);
    },
  );
}
