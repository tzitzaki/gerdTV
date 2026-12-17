// New, because nothing owned what the Licences screen lists beyond Flutter's own packages: the native libmpv/FFmpeg
// builds, gerdTV's own licence with its source, every bundled Rust crate (the crate list itself is kept current by
// scripts/licences.sh); extended: the bundled font (Nunito, SIL OFL), every licence's full text (the crates' own
// files, gerdTV's GPL), and the screen's walk from a group to a text.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/l10n/gen/app_localizations_en.dart';
import 'package:gerdtv/licences.dart';
import 'package:gerdtv/screens/licences_screen.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the Licences screen has every group with full texts', () async {
    final groups = await loadLicences(AppLocalizationsEn());
    Licence find(String name) =>
        groups.expand((g) => g.items).firstWhere((l) => l.name == name);
    for (final want in [
      'gerdTV',
      'libmpv, FFmpeg (Android)',
      'libmpv, FFmpeg (macOS, iPhone, iPad)',
      'libmpv (Linux)',
      'tokio',
      'rusqlite',
      'Nunito',
    ]) {
      expect(find(want), isNotNull);
    }
    // A crate's own licence file, with its authors' copyright, not just its SPDX id.
    final tokio = await find('tokio').text();
    expect(tokio, contains('Permission is hereby granted'));
    expect(tokio, contains('Copyright'));
    // A crate without a licence file names its licence and where its source is.
    expect(
      await find('flutter_rust_bridge').text(),
      allOf(contains('MIT'), contains('https://github.com/')),
    );
    expect(await find('Nunito').text(), contains('SIL Open Font License'));
    // gerdTV's own licence in full and where its source is (GPL-3.0 asks for that).
    final own = await find('gerdTV').text();
    expect(own, contains('GPL-3.0-only'));
    expect(own, contains('GNU GENERAL PUBLIC LICENSE'));
    expect(own, contains('https://github.com/tzitzaki/gerdTV'));
  });

  testWidgets('a remote reaches a crate\'s text from the groups', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: LicencesScreen(),
      ),
    );
    // The texts load from the asset bundle in real time; the spinner meanwhile never settles.
    Future<void> until(Finder f) async {
      for (var i = 0; f.evaluate().isEmpty; i++) {
        if (i == 100) fail('never showed $f');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
    }

    await until(find.byKey(const Key('licences.Rust core')));
    await tester.tap(find.byKey(const Key('licences.Rust core')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('tokio'), 300);
    await tester.tap(find.text('tokio'));
    await tester.pump(const Duration(milliseconds: 400)); // the page's slide
    await until(find.textContaining('Permission is hereby granted'));
    expect(find.textContaining('Permission is hereby granted'), findsOneWidget);
    // The text's first paragraph has the focus, so Up/Down move through it.
    final focused = FocusManager.instance.primaryFocus!.context!.widget;
    expect(
      find.descendant(
        of: find.byWidget(focused),
        matching: find.textContaining(
          'LICENSE',
        ), // the first paragraph: the file's name
      ),
      findsOneWidget,
    );
  });
}
