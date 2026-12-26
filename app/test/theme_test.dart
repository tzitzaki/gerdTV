// New, because nothing owned the theme's contrast (owner decision: every accent, both brightnesses, neutral or tinted
// surfaces, pure black): text on surfaces and on the accent stays at WCAG AA (4.5:1), and the accent stands out from
// the background (3:1, for focus rings, the now line and selected states); extended: the favourite star on its dark
// disc (3:1); extended: the text of focused, hovered and selected rows and buttons (4.5:1); extended: one bundled
// font for every text style, on every platform; extended: white text on every section colour and monogram colour
// (AA) in every section preset, and a name keeps its monogram colour; extended: compact density on every platform; extended: Lively motion (a list's first items come in staggered, later ones
// and everything with reduced motion at once; an empty state's icon in the section's colour, from the picked preset).
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/glass.dart';
import 'package:gerdtv/screens/app_logo.dart';
import 'package:gerdtv/screens/list_modes.dart';
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'support/contrast.dart';

void main() {
  test('white text reads on every section and monogram colour', () {
    for (final c in [
      for (final preset in SectionPreset.values)
        for (final g in preset.gradients.values) ...g,
      ...monogramPalette,
    ]) {
      expect(
        contrast(Colors.white, c),
        greaterThanOrEqualTo(4.5),
        reason: '$c',
      );
    }
    // Text on a section's wash (the top of its page, the TV menu's shown section) keeps AA in both themes.
    for (final b in Brightness.values) {
      final scheme = gerdScheme(b, const ThemePrefs());
      for (final (sec, g) in [
        for (final preset in SectionPreset.values)
          for (final e in preset.gradients.entries) (e.key, e.value),
      ]) {
        // The page's lights (GlassBackdrop) at their brightest, all in one spot, and the open card on them.
        var lit = scheme.surface;
        for (final (c, a) in [
          (g.first, sectionWashAlpha),
          (g.last, glassGlowAlpha),
          (g.first, glassGlowAlpha),
        ]) {
          lit = Color.alphaBlend(c.withValues(alpha: a), lit);
        }
        final look = GlassLook.of(scheme);
        for (final ground in [
          lit,
          Color.alphaBlend(look.card, lit),
          Color.alphaBlend(look.raisedCard, lit),
        ]) {
          expect(
            contrast(scheme.onSurface, ground),
            greaterThanOrEqualTo(4.5),
            reason: '$b $sec',
          );
        }
      }
    }
    // Stable per name (not String.hashCode), and names spread over the palette.
    expect(monogramColour('Das Erste'), monogramColour('Das Erste'));
    expect(
      {
        for (final n in [
          'ARD',
          'ZDF',
          'RTL',
          'SAT.1',
          'ProSieben',
          'VOX',
          'arte',
          '3sat',
        ])
          monogramColour(n),
      }.length,
      greaterThan(4),
    );
  });

  test('compact density on every platform', () {
    for (final p in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = p;
      try {
        expect(
          gerdTheme(Brightness.dark).visualDensity,
          VisualDensity.compact,
          reason: '$p',
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  });

  test('one bundled font for every text style', () {
    for (final b in Brightness.values) {
      final t = gerdTheme(b).textTheme;
      for (final style in [
        t.displayLarge,
        t.titleLarge,
        t.titleMedium,
        t.bodyMedium,
        t.bodySmall,
        t.labelLarge,
        t.labelSmall,
      ]) {
        expect(style?.fontFamily, appFont);
      }
    }
  });

  test('every accent keeps AA contrast in every variant', () {
    for (var accent = 0; accent < Tokens.accents.length; accent++) {
      for (final brightness in Brightness.values) {
        for (final tinted in [false, true]) {
          for (final black in [false, true]) {
            final s = gerdScheme(
              brightness,
              ThemePrefs(accent: accent, tinted: tinted, black: black),
            );
            final what =
                'accent $accent $brightness tinted $tinted black $black';
            expect(
              contrast(Colors.white, AppLogoMark.tileFor(s)),
              greaterThanOrEqualTo(3),
              reason: 'the logo\'s white letters, $what',
            );
            expect(
              contrast(s.onSurface, s.surface),
              greaterThanOrEqualTo(4.5),
              reason: what,
            );
            expect(
              contrast(s.onSurfaceVariant, s.surfaceContainerHigh),
              greaterThanOrEqualTo(4.5),
              reason: what,
            );
            // A pane over the worst picture behind it: plain white under dark glass, black under light.
            final look = GlassLook.of(s);
            final behind = brightness == Brightness.dark
                ? Colors.white
                : Colors.black;
            for (final pane in [look.pane, look.stillPane]) {
              expect(
                contrast(s.onSurface, Color.alphaBlend(pane, behind)),
                greaterThanOrEqualTo(4.5),
                reason: 'text on glass, $what',
              );
            }
            // Focused, hovered and selected rows (guide cells, the guide's and the player's channel lists): a
            // FocusRing in the text's colour instead of a tint, so every state keeps these normal pairs: the
            // guide cell's title on its fill, the player list's title, selected title and subtitle on its card.
            for (final (fg, bg, name) in [
              (s.onSurface, s.surfaceContainerHigh, 'guide cell'),
              (s.onSurface, s.surfaceContainerLow, 'channel list'),
              (s.primary, s.surfaceContainerLow, 'selected channel'),
              (s.onSurfaceVariant, s.surfaceContainerLow, 'channel subtitle'),
              // The programme sheet's buttons, focused or hovered: Material 3's 10 % state layer of the text colour.
              (
                s.onPrimary,
                Color.alphaBlend(s.onPrimary.withValues(alpha: 0.1), s.primary),
                'focused filled button',
              ),
              (
                s.primary,
                Color.alphaBlend(
                  s.primary.withValues(alpha: 0.1),
                  s.surfaceContainerLow,
                ),
                'focused outlined button',
              ),
            ]) {
              expect(
                contrast(fg, bg),
                greaterThanOrEqualTo(4.5),
                reason: '$name, $what',
              );
            }
            expect(
              contrast(s.onPrimary, s.primary),
              greaterThanOrEqualTo(4.5),
              reason: what,
            );
            expect(
              contrast(s.onPrimaryContainer, s.primaryContainer),
              greaterThanOrEqualTo(4.5),
              reason: what,
            );
            // Also the guide's now line against its surface-coloured edge.
            expect(
              contrast(s.primary, s.surface),
              greaterThanOrEqualTo(3),
              reason: what,
            );
            // The favourite star on its dark disc (60 % black), over a white or a black poster.
            for (final under in [Colors.white, Colors.black]) {
              expect(
                contrast(
                  FavouriteMark.starColour(s),
                  Color.alphaBlend(const Color(0x99000000), under),
                ),
                greaterThanOrEqualTo(3),
                reason: 'the favourite star, $what',
              );
            }
          }
        }
      }
    }
  });

  test('neutral surfaces are grey, pure black is black (dark only)', () {
    final neutral = gerdScheme(Brightness.dark, const ThemePrefs());
    final c = neutral.surface;
    expect(
      (c.r - c.g).abs() < 0.02 && (c.g - c.b).abs() < 0.02,
      isTrue,
      reason: '$c',
    );
    expect(
      gerdScheme(Brightness.dark, const ThemePrefs(black: true)).surface,
      Colors.black,
    );
    expect(
      gerdScheme(Brightness.light, const ThemePrefs(black: true)).surface,
      isNot(Colors.black),
    );
  });

  testWidgets('lively motion: staggered entrance, still with reduced motion', (
    tester,
  ) async {
    double? opacity() {
      final fade = find.descendant(
        of: find.byType(Entrance),
        matching: find.byType(FadeTransition),
      );
      return fade.evaluate().isEmpty
          ? null
          : tester.widget<FadeTransition>(fade).opacity.value;
    }

    Future<void> show(int index, {bool still = false}) => tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(disableAnimations: still),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Entrance(
            key: UniqueKey(),
            index: index,
            child: const Text('item'),
          ),
        ),
      ),
    );

    // The third item waits for the two before it, then fades in fully.
    await show(2);
    expect(opacity(), 0);
    await tester.pump(Entrance.gap * 2);
    expect(opacity(), 0);
    await tester.pump(Entrance.run);
    expect(opacity(), 1);
    // Past the first screenful, and with reduced motion: no animation at all.
    await show(Entrance.staggered);
    expect(opacity(), isNull);
    await show(0, still: true);
    expect(opacity(), isNull);
    // An empty state's icon takes its section's colour.
    await tester.pumpWidget(
      MaterialApp(
        home: SectionScope(
          section: Section.movies,
          child: const EmptyState('Nothing here'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<Icon>(find.byType(Icon)).color,
      SectionPreset.playful.gradients[Section.movies]!.first,
    );
    // Another preset (Settings → Appearance) recolours it through the theme.
    await tester.pumpWidget(
      MaterialApp(
        theme: gerdTheme(
          Brightness.dark,
          const ThemePrefs(sections: SectionPreset.ocean),
        ),
        home: SectionScope(
          section: Section.movies,
          child: const EmptyState('Nothing here'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<Icon>(find.byType(Icon)).color,
      SectionPreset.ocean.gradients[Section.movies]!.first,
    );
    // Its one action (Update now, Retry) is a button under the text.
    var pressed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: EmptyState(
          'Nothing here',
          action: ('Update now', () => pressed++),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('empty.action')));
    expect(pressed, 1);
  });
}
