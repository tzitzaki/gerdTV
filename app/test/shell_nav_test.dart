// New, because nothing owned the shell's remote navigation: after a section switch the D-pad must still reach a
// control (focus sat on the shell's own full-window node, where no arrow finds a target: the Shield looked frozen in
// Settings).
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/main.dart' show revealFocus;
import 'package:gerdtv/screens/settings_screen.dart';
import 'package:gerdtv/screens/shell.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/theme.dart';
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
        builder: (context, child) => FocusTraversalGroup(
          policy: ReadingOrderTraversalPolicy(
            requestFocusCallback: revealFocus,
          ),
          child: Shortcuts(
            shortcuts: fieldDpadKeys,
            child: BackKeys(navigator: session.navigatorKey, child: child!),
          ),
        ),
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
}
