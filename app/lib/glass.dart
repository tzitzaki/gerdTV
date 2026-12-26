// The glass look (docs/DESIGN.md, Glass; owner decision): what floats (bars, menus, sheets, dialogs, the player's
// buttons and panels) is a pane of glass, and cards are thin glass on a page's soft colours ([GlassBackdrop]).
//
// Glass is drawn in one of three ways ([GlassMode]), so that one place decides what a device can carry:
// - blur: what lies behind shows through blurred (phones, tablets, desktop).
// - still: the same tint, edge and shadow without a live blur (Android TV: a blur over running video is computed for
//   every frame, too much for a 2017 box; also over native views, which Flutter can't read: Apple's player, trailers).
// - solid: opaque surfaces (the system's high contrast, or Apple's Reduce Transparency).
//
// Cards never blur: behind them is only the backdrop's slow colour fade, and blurring a fade gives the same fade. A
// blur per tile would cost a pass each while scrolling, for nothing.
//
// On iOS and macOS the small panes over a picture, and on iOS sheets and dialogs too, are Apple's own Liquid Glass
// (native_glass.dart); what is drawn here is their fallback and stands in whenever something covers them.
//
// The colours come with the theme ([GlassLook], set by gerdTheme), so a widget needs no plumbing. Without a gerdTheme
// (a bare test app) everything is solid.
// Debugging: a pane that looks flat grey is in still or solid mode; a blurred edge that bleeds means a missing clip.

import 'dart:math' show min;
import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import 'native_glass.dart';
import 'theme.dart';

enum GlassMode { blur, still, solid }

/// The glass colours of a theme: carried by ThemeData.
class GlassLook extends ThemeExtension<GlassLook> {
  const GlassLook({
    required this.on,
    required this.pane,
    required this.stillPane,
    required this.card,
    required this.raisedCard,
    required this.edge,
    required this.sheen,
  });

  /// The look for [s]; [on] false: solid surfaces everywhere (high contrast, Reduce Transparency).
  factory GlassLook.of(ColorScheme s, {bool on = true}) {
    final dark = s.brightness == Brightness.dark;
    return GlassLook(
      on: on,
      pane: s.surfaceContainerHigh.withValues(alpha: on ? paneAlpha : 1),
      stillPane: s.surfaceContainerHigh.withValues(alpha: on ? stillAlpha : 1),
      // Thin glass: a little lighter than what is behind it, in both brightnesses.
      card: on
          ? Colors.white.withValues(alpha: dark ? 0.07 : 0.55)
          : s.surfaceContainerLow,
      raisedCard: on
          ? Colors.white.withValues(alpha: dark ? 0.13 : 0.8)
          : s.surfaceContainerHigh,
      edge: !on
          ? s.outlineVariant
          : dark
          ? Colors.white.withValues(alpha: 0.16)
          : Colors.black.withValues(alpha: 0.10),
      sheen: Colors.white.withValues(
        alpha: !on
            ? 0
            : dark
            ? 0.08
            : 0.45,
      ),
    );
  }

  /// How much of a pane is its own colour. Text on it keeps AA over the worst picture, plain white under dark glass or
  /// black under light glass (test/theme_test.dart).
  static const paneAlpha = 0.76;

  /// Without a blur the picture behind stays sharp, so the pane covers more of it.
  static const stillAlpha = 0.93;

  final bool on;

  /// Fill of a floating pane, with a blur behind it and without.
  final Color pane, stillPane;

  /// Fill of a card, and of the open or picked one.
  final Color card, raisedCard;

  /// The line around cards; a pane's own edge is brighter at the top left ([_EdgePainter]).
  final Color edge;

  /// Light falling on the pane's upper half.
  final Color sheen;

  static GlassLook from(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<GlassLook>() ??
        GlassLook.of(theme.colorScheme, on: false);
  }

  @override
  GlassLook copyWith() => this;

  /// No blend between looks: a theme change switches at once (as SectionColours).
  @override
  GlassLook lerp(GlassLook? other, double t) =>
      t < 0.5 || other == null ? this : other;
}

/// Everything in [child] draws its glass without a live blur while [on]: it lies over a native view (Apple's player,
/// a trailer's web view), whose picture Flutter's blur can't read.
class GlassStill extends InheritedWidget {
  const GlassStill({super.key, this.on = true, required super.child});
  final bool on;

  /// Whether [context] lies under one that is on: read before a route (a sheet, a dialog) opens and set again inside
  /// it, since a route hangs off the navigator, not off the page that opened it, which may go meanwhile.
  static bool at(BuildContext context) =>
      context.getInheritedWidgetOfExactType<GlassStill>()?.on ?? false;

  @override
  bool updateShouldNotify(GlassStill old) => on != old.on;
}

/// How glass is drawn at [context].
GlassMode glassMode(BuildContext context) => !GlassLook.from(context).on
    ? GlassMode.solid
    : TvScope.of(context) ||
          (context.dependOnInheritedWidgetOfExactType<GlassStill>()?.on ??
              false)
    ? GlassMode.still
    : GlassMode.blur;

/// How much of a pane's colour Apple's glass is tinted with: it frosts and shades what lies behind by itself.
const nativeTintShare = 0.5;

/// The blur behind a pane, in logical pixels.
const glassBlur = 20.0;

/// A pane of glass around [child]: blurred picture, tint, light from the top, a bright edge and a soft shadow.
class Glass extends StatelessWidget {
  const Glass({
    super.key,
    this.borderRadius = const BorderRadius.all(
      Radius.circular(Tokens.radius * 1.5),
    ),
    this.margin = EdgeInsets.zero,
    this.tint,
    this.blur = true,
    this.shadow = true,
    this.native = false,
    this.sheet = false,
    required this.child,
  });

  /// A pill or a circle: rounder than any bar is high.
  static const pill = BorderRadius.all(Radius.circular(999));

  final BorderRadius borderRadius;
  final EdgeInsetsGeometry margin;

  /// Instead of the theme's pane colour (the player's dark buttons, whatever the theme).
  final Color? tint;

  /// False where only the backdrop lies behind (the desktop's rail): the blur would show nothing.
  final bool blur;
  final bool shadow;

  /// Apple's own glass on iOS and macOS (native_glass.dart): small panes over a picture.
  final bool native;

  /// A sheet standing on the screen's lower edge: Apple's own glass under it on iOS.
  final bool sheet;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final look = GlassLook.from(context);
    final mode = glassMode(context);
    final fill = tint ?? (mode == GlassMode.still ? look.stillPane : look.pane);
    // Ink and the theme's text style, as a Card gives them.
    final content = Material(type: MaterialType.transparency, child: child);
    final apple = mode != GlassMode.solid;
    final dark =
        tint != null || Theme.of(context).brightness == Brightness.dark;
    final nativeTint = fill.withValues(alpha: fill.a * nativeTintShare);
    final Widget pane;
    if (apple && native && nativePanes) {
      pane = NativePane(
        radius: borderRadius.topLeft.x,
        dark: dark,
        tint: nativeTint,
        backdrop: (drawn, content) =>
            _pane(look, mode, fill, content, drawn: drawn),
        content: content,
      );
    } else if (apple && sheet && nativeSheets) {
      pane = Stack(
        children: [
          Positioned.fill(
            child: NativeSheetGlass(
              radius: borderRadius.topLeft.x,
              dark: dark,
              tint: nativeTint,
              bottom: false,
            ),
          ),
          ClipRRect(borderRadius: borderRadius, child: content),
        ],
      );
    } else {
      pane = _pane(look, mode, fill, content);
    }
    return Padding(padding: margin, child: pane);
  }

  /// Flutter's own pane around [content]; [drawn] false leaves only the content, in the same place of the tree.
  Widget _pane(
    GlassLook look,
    GlassMode mode,
    Color fill,
    Widget content, {
    bool drawn = true,
  }) {
    Widget pane = CustomPaint(
      painter: drawn ? _FillPainter(fill, look.sheen) : null,
      foregroundPainter: drawn ? _EdgePainter(borderRadius, look) : null,
      child: content,
    );
    // The filter and the shadow's box stay in the tree when off: the mode changes while a panel is open (Apple's
    // player to mpv on a zap), and the panel must keep its state and focus.
    if (blur) {
      pane = BackdropFilter(
        enabled: drawn && mode == GlassMode.blur,
        filter: ImageFilter.blur(sigmaX: glassBlur, sigmaY: glassBlur),
        child: pane,
      );
    }
    pane = ClipRRect(borderRadius: borderRadius, child: pane);
    if (!shadow) return pane;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        // Outer: only around the pane; a normal shadow would show through it and dirty the glass.
        boxShadow: mode == GlassMode.solid || !drawn
            ? null
            : const [
                BoxShadow(
                  blurRadius: 20,
                  color: Colors.black38,
                  blurStyle: BlurStyle.outer,
                ),
              ],
      ),
      child: pane,
    );
  }
}

/// The pane's colour with light falling on its upper part. The light is a short band, not a share of the pane: Linux
/// (Impeller on OpenGL) cuts a gradient off after some 100 px, which showed as a step across tall panes.
class _FillPainter extends CustomPainter {
  const _FillPainter(this.fill, this.sheen);
  final Color fill, sheen;

  static const _band = 64.0;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = fill);
    if (sheen.a == 0) return;
    final band = Offset.zero & Size(size.width, min(_band, size.height * 0.6));
    canvas.drawRect(
      band,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            sheen.withValues(alpha: sheen.a * fill.a),
            sheen.withValues(alpha: 0),
          ],
        ).createShader(band),
    );
  }

  @override
  bool shouldRepaint(_FillPainter old) =>
      (fill, sheen) != (old.fill, old.sheen);
}

/// The pane's edge: light catches it at the top left and, weaker, at the bottom right.
class _EdgePainter extends CustomPainter {
  const _EdgePainter(this.radius, this.look);
  final BorderRadius radius;
  final GlassLook look;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final edge = look.edge;
    canvas.drawRRect(
      radius.toRRect(rect).deflate(0.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            edge.withValues(alpha: (edge.a * 2.2).clamp(0, 1)),
            edge.withValues(alpha: edge.a * 0.5),
            edge.withValues(alpha: (edge.a * 1.3).clamp(0, 1)),
          ],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_EdgePainter old) =>
      old.radius != radius || old.look != look;
}

/// Round buttons on a picture (the player's, a trailer's): dark glass whatever the theme, so white icons read on any
/// picture. The pane is the button's own background, so its size, ink and focus stay Material's.
final glassButtonStyle =
    IconButton.styleFrom(
      backgroundColor: Colors.transparent,
      foregroundColor: Colors.white,
    ).copyWith(
      backgroundBuilder: (context, states, child) => Glass(
        borderRadius: Glass.pill,
        tint: Colors.black.withValues(
          alpha: glassMode(context) == GlassMode.blur ? 0.36 : 0.54,
        ),
        shadow: false,
        native: true,
        // Material's own ink lies under the button, where Apple's glass hides it: focus and press show on the pane.
        child: ColoredBox(
          color: Colors.white.withValues(
            alpha: !nativePanes
                ? 0
                : states.contains(WidgetState.pressed)
                ? 0.3
                : states.contains(WidgetState.focused)
                ? 0.25
                : states.contains(WidgetState.hovered)
                ? 0.12
                : 0,
          ),
          child: child,
        ),
      ),
    );

/// How strongly the backdrop's lights shine: [sectionWashAlpha] at the top left, the others weaker.
const glassGlowAlpha = 0.2;

/// What a page lies on: the theme's surface with soft lights in a section's two colours, so the glass on it has
/// something to catch. Opaque: pages have transparent Scaffolds and get this below them (RouteTransitions, the shell).
/// Plain on the TV (its pictures carry the colour) and in solid mode; with pure black only the light at the top, so an
/// OLED screen stays dark.
class GlassBackdrop extends StatelessWidget {
  const GlassBackdrop({super.key, this.section, required this.child});

  /// Whose colours; the section around [context] by default.
  final Section? section;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    final mode = glassMode(context);
    // List tiles paint their ink on the nearest Material: here above the backdrop, not hidden under it.
    final Widget child = Material(
      type: MaterialType.transparency,
      child: this.child,
    );
    if (mode == GlassMode.solid || TvScope.of(context)) {
      return ColoredBox(color: surface, child: child);
    }
    final [first, second] = sectionGradient(
      context,
      section ?? SectionScope.of(context),
    );
    // The page repaints on its own (scrolling, ink): the lights' large blurs are not computed again each time.
    return CustomPaint(
      painter: _Lights(surface, first, second),
      child: RepaintBoundary(child: child),
    );
  }
}

/// The backdrop: [surface] with a light at the top in the section's first colour, and at the right and the bottom left
/// (not on pure black). Blurred discs, not gradients: Linux (Impeller on OpenGL) cuts a large gradient off after some
/// 100 px, which showed as circles with a hard rim.
class _Lights extends CustomPainter {
  const _Lights(this.surface, this.first, this.second);
  final Color surface, first, second;

  @override
  void paint(Canvas canvas, Size size) {
    final box = Offset.zero & size;
    canvas.clipRect(box);
    canvas.drawRect(box, Paint()..color = surface);
    final r = size.shortestSide * 0.4;
    void light(Alignment at, Color c, double alpha) => canvas.drawCircle(
      at.withinRect(box),
      r,
      Paint()
        ..color = c.withValues(alpha: alpha)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, r / 2),
    );
    light(const Alignment(-0.3, -1.2), first, sectionWashAlpha);
    if (surface == Colors.black) return;
    light(const Alignment(1.1, 0.1), second, glassGlowAlpha);
    light(const Alignment(-0.9, 1.2), first, glassGlowAlpha);
  }

  @override
  bool shouldRepaint(_Lights old) =>
      (surface, first, second) != (old.surface, old.first, old.second);
}

/// A dialog over a softly blurred screen; its own pane is the theme's (dialogTheme). Every dialog goes through here.
Future<T?> showGlassDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  Widget page(BuildContext context) => glassMode(context) == GlassMode.blur
      ? BackdropFilter(
          filter: ImageFilter.blur(
            sigmaX: glassBlur / 2,
            sigmaY: glassBlur / 2,
          ),
          child: Builder(builder: builder),
        )
      : builder(context);
  final still = GlassStill.at(context);
  return showDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    builder: (_) => GlassStill(
      on: still,
      child: Builder(
        builder: (context) =>
            nativeSheets && glassMode(context) != GlassMode.solid
            ? _NativeDialog(child: Builder(builder: builder))
            : page(context),
      ),
    ),
  );
}

/// A dialog on Apple's own glass (iOS). Material's Dialog sizes and places its surface itself, so the glass follows
/// it: after each frame it takes that surface's place, under a surface made see-through.
class _NativeDialog extends StatefulWidget {
  const _NativeDialog({required this.child});
  final Widget child;

  @override
  State<_NativeDialog> createState() => _NativeDialogState();
}

class _NativeDialogState extends State<_NativeDialog> {
  final _child = GlobalKey();
  Rect? _surface;

  @override
  void initState() {
    super.initState();
    _watch();
  }

  /// After every frame that is drawn anyway: the keyboard moves the dialog, its content resizes it.
  void _watch() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    final at = _find();
    if (at != _surface) setState(() => _surface = at);
    _watch();
  });

  Rect? _find() {
    RenderBox? surface;
    void visit(Element e) {
      if (surface != null) return;
      // The first Material in a Dialog is its surface.
      if (e.widget is Material) {
        surface = e.renderObject as RenderBox?;
      } else {
        e.visitChildren(visit);
      }
    }

    _child.currentContext?.visitChildElements(visit);
    final box = surface;
    if (box == null || !box.hasSize) return null;
    return box.localToGlobal(
          Offset.zero,
          ancestor: context.findRenderObject(),
        ) &
        box.size;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final look = GlassLook.from(context);
    return Stack(
      children: [
        if (_surface case final at?)
          Positioned.fromRect(
            rect: at,
            child: NativeSheetGlass(
              radius: Tokens.radius * 2,
              dark: theme.brightness == Brightness.dark,
              tint: look.pane.withValues(alpha: look.pane.a * nativeTintShare),
            ),
          ),
        Positioned.fill(
          child: Theme(
            data: theme.copyWith(
              dialogTheme: theme.dialogTheme.copyWith(
                backgroundColor: Colors.transparent,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(Tokens.radius * 2),
                ),
              ),
            ),
            child: KeyedSubtree(key: _child, child: widget.child),
          ),
        ),
      ],
    );
  }
}

/// A bar that frosts over by [amount] (0: clear, 1: glass): the phones' top bar as the rows slide under it.
class GlassFade extends StatelessWidget {
  const GlassFade({super.key, required this.amount, required this.child});
  final double amount;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final look = GlassLook.from(context);
    final blur = glassMode(context) == GlassMode.blur;
    final fill = blur ? look.pane : look.stillPane;
    // The filter stays in the tree when clear (enabled: false): the search field inside must not be remounted.
    return ClipRect(
      child: BackdropFilter(
        enabled: blur && amount > 0,
        filter: ImageFilter.blur(
          sigmaX: glassBlur * amount,
          sigmaY: glassBlur * amount,
        ),
        child: ColoredBox(
          color: fill.withValues(alpha: fill.a * amount),
          child: child,
        ),
      ),
    );
  }
}

/// A bar around the app (now playing, casting): a rounded pane with air around it. Nothing lies behind it (the frame
/// gives it a place of its own), so no blur.
class BarPane extends StatelessWidget {
  const BarPane({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Theme.of(context).colorScheme.surface,
    child: Glass(
      blur: false,
      shadow: false,
      margin: const EdgeInsets.all(Tokens.space / 2),
      child: child,
    ),
  );
}
