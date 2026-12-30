// Design tokens (docs/DESIGN.md): one accent colour (orange unless the user picks another), dark by default, high
// contrast, one font (the platform's), a small type scale, generous spacing, visible focus. Widgets read these, never
// raw values. The look the user chose (Settings → Appearance → Theme) is a [ThemePrefs], applied by gerdTheme.

import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoPageTransitionsBuilder;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kBackMouseButton;
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart'
    show
        HardwareKeyboard,
        KeyDownEvent,
        KeyEvent,
        KeyRepeatEvent,
        LogicalKeyboardKey,
        SystemChannels;
import 'package:material_ui/material_ui.dart';

import 'glass.dart';
import 'main.dart' show revealFocus;
import 'screens/mini_player.dart' show MiniPlayer, MiniRoom;

class Tokens {
  static const accent = Color(
    0xFFFF7A1A,
  ); // orange: the logo's and the app's default accent

  /// The accent presets (owner decision), orange first; every one keeps AA contrast in both brightnesses
  /// (test/theme_test.dart). The logo stays orange whatever the pick.
  static const accents = [
    accent, // orange
    Color(0xFFE5484D), // red
    Color(0xFFE93D82), // pink
    Color(0xFF8E4EC6), // violet
    Color(0xFF3E63DD), // blue
    Color(0xFF12A594), // teal
    Color(0xFF30A46C), // green
    Color(0xFFFFB224), // gold
  ];

  /// The logo's tile and the Android TV banner's background.
  static const ink = Color(0xFF12121A);
  static const space = 8.0; // the spacing unit: paddings are multiples of it
  static const radius = 12.0;

  /// Every animation's length (owner decision: the cinematic look, about 200–250 ms; none with reduced motion).
  static const motion = Duration(milliseconds: 220);

  /// Lists switch to the sidebar layout above this width.
  static const wideLayout = 720.0;
}

/// The app's sections, each with its own colours (owner decision, the playful look): a gradient from the first
/// colour to the second, used for its menu indicator, the wash behind its top, its Jump in tile, the running
/// programme in the guide and the focus glow inside it. The colours come from the [SectionPreset] picked in Settings →
/// Appearance; read them with [sectionGradient] / [sectionColour]. The user's accent stays for buttons and selections.
enum Section {
  home,
  tv,
  guide,
  movies,
  series,
  mediathek,
  premiumize,
  settings,
}

/// The section colour presets (Settings → Appearance; owner decision). Every colour is dark enough for white text
/// (AA, test/theme_test.dart), so any preset works with any accent and brightness.
enum SectionPreset {
  playful({
    Section.home: [Color(0xFFBE185D), Color(0xFF6D28D9)], // pink → violet
    Section.tv: [Color(0xFFC2410C), Color(0xFFBE185D)], // orange → pink
    Section.guide: [Color(0xFFB45309), Color(0xFFB91C1C)], // amber → red
    Section.movies: [Color(0xFF6D28D9), Color(0xFF1D4ED8)], // violet → blue
    Section.series: [Color(0xFF0F766E), Color(0xFF15803D)], // teal → green
    Section.mediathek: [Color(0xFF9F1239), Color(0xFFB45309)], // ruby → amber
    Section.premiumize: [Color(0xFF1D4ED8), Color(0xFF0E7490)], // blue → cyan
    Section.settings: _slate,
  }),
  // Cool blues and greens only.
  ocean({
    Section.home: [Color(0xFF0E7490), Color(0xFF1D4ED8)], // cyan → blue
    Section.tv: [Color(0xFF0369A1), Color(0xFF4338CA)], // sky → indigo
    Section.guide: [Color(0xFF1D4ED8), Color(0xFF6D28D9)], // blue → violet
    Section.movies: [Color(0xFF4338CA), Color(0xFF0E7490)], // indigo → cyan
    Section.series: [Color(0xFF047857), Color(0xFF0E7490)], // emerald → cyan
    Section.mediathek: [
      Color(0xFF155E75),
      Color(0xFF047857),
    ], // petrol → emerald
    Section.premiumize: [Color(0xFF0F766E), Color(0xFF1D4ED8)], // teal → blue
    Section.settings: _slate,
  }),
  // One quiet slate everywhere: the look before the playful colours.
  calm({
    Section.home: _slate,
    Section.tv: _slate,
    Section.guide: _slate,
    Section.movies: _slate,
    Section.series: _slate,
    Section.mediathek: _slate,
    Section.premiumize: _slate,
    Section.settings: _slate,
  });

  const SectionPreset(this.gradients);
  final Map<Section, List<Color>> gradients;

  static const _slate = [Color(0xFF475569), Color(0xFF334155)];
}

/// The picked [SectionPreset], carried by the theme (gerdTheme), so every widget reads it without plumbing.
class SectionColours extends ThemeExtension<SectionColours> {
  const SectionColours(this.preset);
  final SectionPreset preset;

  @override
  SectionColours copyWith({SectionPreset? preset}) =>
      SectionColours(preset ?? this.preset);

  /// No blend between presets: a theme change switches at once.
  @override
  SectionColours lerp(SectionColours? other, double t) =>
      t < 0.5 || other == null ? this : other;
}

/// [s]'s gradient in the picked preset (Playful without a gerdTheme, e.g. a bare test app).
List<Color> sectionGradient(BuildContext context, Section s) =>
    (Theme.of(context).extension<SectionColours>()?.preset ??
            SectionPreset.playful)
        .gradients[s]!;

/// The main colour (the gradient's start) of [s], or of the section around [context] (SectionScope).
Color sectionColour(BuildContext context, [Section? s]) =>
    sectionGradient(context, s ?? SectionScope.of(context)).first;

/// How strongly a section's colour lights the top of its page (GlassBackdrop) and marks the TV menu's shown section.
const sectionWashAlpha = 0.28;

/// Which section [child] belongs to (the shell sets it per page): its colour for anything inside that follows the
/// section (the focus glow, headers). Outside a section (dialogs from the root, tests) it is Home.
class SectionScope extends InheritedWidget {
  const SectionScope({super.key, required this.section, required super.child});
  final Section section;

  static Section of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SectionScope>()?.section ??
      Section.home;

  @override
  bool updateShouldNotify(SectionScope old) => old.section != section;
}

/// Lively motion (owner decision): a list's first screenful fades and slides in, one item after the other. [index]
/// is the item's place in its list; from the 12th on (off screen anyway) and with reduced motion it shows at once.
/// Debugging: an item that stays invisible means its controller never ran (a missing TickerMode); one that replays
/// on scrolling back was built anew (left the scroll view's cache), which is expected.
class Entrance extends StatefulWidget {
  const Entrance({super.key, required this.index, required this.child});
  final int index;
  final Widget child;

  /// Items after this many show at once.
  static const staggered = 12;

  /// The gap between two items' starts, and each item's own run (together at most 250 ms on screen per item).
  static const gap = Duration(milliseconds: 30),
      run = Duration(milliseconds: 200);

  @override
  State<Entrance> createState() => _EntranceState();
}

class _EntranceState extends State<Entrance>
    with SingleTickerProviderStateMixin {
  // Only the first screenful animates: later items get no controller at all (no ticker running for them).
  late final _animates = widget.index < Entrance.staggered;
  late final _c = AnimationController(
    vsync: this,
    duration: Entrance.run + Entrance.gap * widget.index,
  );
  late final _in = CurvedAnimation(
    parent: _c,
    curve: Interval(
      Entrance.gap.inMilliseconds * widget.index / _c.duration!.inMilliseconds,
      1,
      curve: Curves.easeOutCubic,
    ),
  );

  @override
  void initState() {
    super.initState();
    if (_animates) _c.forward();
  }

  @override
  void dispose() {
    if (_animates) {
      _in.dispose();
      _c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_animates || MediaQuery.disableAnimationsOf(context)) {
      return widget.child;
    }
    return FadeTransition(
      opacity: _in,
      child: SlideTransition(
        position: Tween(
          begin: const Offset(0, 0.15),
          end: Offset.zero,
        ).animate(_in),
        child: widget.child,
      ),
    );
  }
}

/// A screen or list with nothing to show: a friendly icon in the section's colour that pops in (Lively motion; still
/// with reduced motion) above the [text]. [icon] defaults to a sparkle; errors pass their own.
class EmptyState extends StatelessWidget {
  const EmptyState(
    this.text, {
    super.key,
    this.icon = Icons.auto_awesome_outlined,
    this.action,
  });
  final String text;
  final IconData icon;

  /// The one thing to do next (label, what it does): a button under the text, focused on a TV by the remote.
  final (String, VoidCallback)? action;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Tokens.space * 3),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TweenAnimationBuilder<double>(
              tween: Tween(begin: still ? 1 : 0.4, end: 1),
              duration: still
                  ? Duration.zero
                  : const Duration(milliseconds: 250),
              curve: Curves.easeOutBack,
              builder: (context, scale, child) =>
                  Transform.scale(scale: scale, child: child),
              child: Icon(icon, size: 48, color: sectionColour(context)),
            ),
            const SizedBox(height: Tokens.space),
            Text(text, textAlign: TextAlign.center),
            if (action case (final label, final onPressed)) ...[
              const SizedBox(height: Tokens.space * 2),
              FilledButton.tonal(
                key: const Key('empty.action'),
                onPressed: onPressed,
                child: Text(label),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Monogram backgrounds for channels and titles without artwork: twelve dark hues, each with white text at AA
/// (test/theme_test.dart). A name always gets the same one ([monogramColour]).
const monogramPalette = [
  Color(0xFFB91C1C), // red
  Color(0xFFC2410C), // orange
  Color(0xFFA16207), // amber
  Color(0xFF15803D), // green
  Color(0xFF047857), // emerald
  Color(0xFF0F766E), // teal
  Color(0xFF0E7490), // cyan
  Color(0xFF1D4ED8), // blue
  Color(0xFF4338CA), // indigo
  Color(0xFF6D28D9), // violet
  Color(0xFFA21CAF), // fuchsia
  Color(0xFFBE185D), // pink
];

/// [name]'s monogram colour: the same on every run and platform (FNV-1a over its UTF-16 units, not String.hashCode,
/// which Dart doesn't promise to keep stable).
Color monogramColour(String name) {
  var h = 0x811c9dc5;
  for (final u in name.codeUnits) {
    h = ((h ^ u) * 0x01000193) & 0xffffffff;
  }
  return monogramPalette[h % monogramPalette.length];
}

/// Android TV's 10-foot layout (docs/DESIGN.md, form factors): true on a TV (PlatformBridge.isTv), or when the app
/// is started with `--dart-define=GERDTV_TV=true`, so the Linux desktop build and the screen check can show and walk
/// the TV layout. Widgets ask [TvScope.of] instead of the platform, so one place decides.
/// Debugging: a TV screen showing the desktop layout means a route built outside MaterialApp.builder (no TvScope).
class TvScope extends InheritedWidget {
  const TvScope({super.key, required this.tv, required super.child});
  final bool tv;

  /// Forces the TV layout off a TV (tests and the Linux build).
  static const forced = bool.fromEnvironment('GERDTV_TV');

  /// Google's TV layout guide: content stays 5 % inside each edge, 48 × 27 dp on the 960 × 540 dp screen, because
  /// some TVs crop the picture's edge (overscan). Given as the screen's padding, so every SafeArea keeps it while
  /// backgrounds and the video still fill the screen.
  static const overscan = EdgeInsets.symmetric(horizontal: 48, vertical: 27);

  /// A panel from the right (showSheet): wide enough for a programme's text, leaving most of the screen visible.
  static const panelWidth = 440.0;

  /// How much a focused tile grows on the TV, every kind of tile alike (with its accent edge and glow): the TV
  /// guides' 1.025–1.1 range; more made rows of big tiles overlap and look busy from the couch.
  static const focusScale = 1.06;

  /// The share of the screen's height the TV's hero takes from the top (TvHero: Home, Movies, Series): fixed, so
  /// nothing below it moves while the focus walks the rows, and one row of posters fits under it with the next one's
  /// name peeking in.
  static const heroShare = 0.44;

  /// A poster's width in the TV's rows (2:3, so 180 high): six and a bit fit beside the menu.
  static const posterWidth = 120.0;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TvScope>()?.tv ?? false;

  @override
  bool updateShouldNotify(TvScope old) => tv != old.tv;
}

/// The TV's additions to the theme (TvScope): every button (icon, text, filled, outlined) gets a 3 px ring in the
/// accent while focused. Material's own focus mark on a button is a faint tint (about 10 %), invisible from the couch,
/// so a remote user lost track of where the focus was (the back arrow, a page's sort or mode button).
ThemeData tvTheme(ThemeData base) {
  final ring = ButtonStyle(
    side: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.focused)
          ? BorderSide(color: base.colorScheme.primary, width: 3)
          : null,
    ),
  );
  return base.copyWith(
    iconButtonTheme: IconButtonThemeData(
      style: ring.merge(base.iconButtonTheme.style),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ring.merge(base.textButtonTheme.style),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ring.merge(base.filledButtonTheme.style),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ring.merge(base.outlinedButtonTheme.style),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ring.merge(base.segmentedButtonTheme.style),
    ),
  );
}

/// A sheet of choices or a small form (an item's menu, the player's tune sheet, audio and subtitles, a programme):
/// from the bottom on phones and desktop, on a TV a panel sliding in from the right over the dimmed screen (the
/// 10-foot pattern: the list stays beside what it acts on, and Up/Down walk it). Every sheet goes through here, so
/// one place decides. Back, Esc or a tap beside it closes it. Debugging: a TV sheet that comes from the bottom was
/// opened with showModalBottomSheet directly.
Future<T?> showSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool showDragHandle = false,
}) {
  if (!TvScope.of(context)) {
    // The sheet itself is see-through; the pane (Glass) lies inside it and brings its own handle, because Material's
    // sits outside the sheet's child, where the pane wouldn't reach.
    final still = GlassStill.at(context);
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: isScrollControlled,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (route) => GlassStill(
        on: still,
        child: Glass(
          key: const Key('sheet.pane'),
          sheet: true,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(Tokens.radius * 2),
          ),
          child: showDragHandle
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 32,
                      height: 4,
                      margin: const EdgeInsets.symmetric(
                        vertical: Tokens.space * 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: Theme.of(route).colorScheme.onSurfaceVariant,
                        borderRadius: Glass.pill,
                      ),
                    ),
                    Flexible(child: Builder(builder: builder)),
                  ],
                )
              : Builder(builder: builder),
        ),
      ),
    );
  }
  final still = MediaQuery.disableAnimationsOf(context);
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black54,
    transitionDuration: still ? Duration.zero : Tokens.motion,
    pageBuilder: (context, _, _) => Align(
      alignment: Alignment.centerRight,
      child: SizedBox(
        width: TvScope.panelWidth,
        height: double.infinity,
        child: Glass(
          key: const Key('sheet.panel'),
          borderRadius: const BorderRadius.horizontal(
            left: Radius.circular(Tokens.radius * 2),
          ),
          // The panel keeps clear of the screen's edges itself (TvScope.overscan; its left side is far from one), so
          // the SafeAreas inside it add nothing more.
          child: Padding(
            padding: EdgeInsets.only(
              top: TvScope.overscan.top,
              bottom: TvScope.overscan.bottom,
              right: TvScope.overscan.right,
            ),
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              removeBottom: true,
              removeLeft: true,
              removeRight: true,
              child: Builder(builder: builder),
            ),
          ),
        ),
      ),
    ),
    transitionBuilder: (context, animation, _, child) => SlideTransition(
      position: Tween(
        begin: const Offset(1, 0),
        end: Offset.zero,
      ).animate(CurvedAnimation(parent: animation, curve: Curves.easeOutCubic)),
      child: child,
    ),
  );
}

/// OK on a remote or keyboard: Enter, Select and the game pad's A. One set for every place that tells OK apart
/// (LongOk's hold, the sheets' held-OK guard below).
final okKeys = {
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.numpadEnter,
  LogicalKeyboardKey.select,
  LogicalKeyboardKey.gameButtonA,
};

/// TV: every sheet and dialog opens with the obvious choice focused, so OK acts at once instead of needing an arrow
/// first (docs/DESIGN.md, keyboard and remote). One observer on the app's navigator, so no sheet or dialog can forget
/// it: after a pop-up route's first frame, if nothing inside it took the focus (a builder's own `autofocus` wins), it
/// focuses the current choice (the first `ListTile` with `selected: true`: a track, a buffer, a setting's value),
/// else the first control in reading order (a menu's first action; a confirmation's first action, Cancel). An OK
/// still held from opening it (held OK opens an item's menu) would press what is now focused: its repeats and its
/// release are swallowed until it is let go. Phones and desktop: nothing changes.
/// Debugging a sheet that opens unfocused: it was pushed on another navigator, or nothing in it was focusable yet
/// after ~1 s (content still loading).
class OpeningFocus extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final context = route.navigator?.context;
    if (route is! PopupRoute || context == null || !TvScope.of(context)) {
      return;
    }
    _swallowHeldOk();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _focusFirst(route as ModalRoute<dynamic>, 10),
    );
  }

  static void _focusFirst(ModalRoute<dynamic> route, int tries) {
    final content = route.subtreeContext;
    if (!route.isActive || content == null) return;
    final scope = FocusScope.of(
      content,
    ); // the route's own scope (its content sits right inside it)
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null &&
        primary != scope &&
        primary.ancestors.contains(scope)) {
      return; // the sheet focused something itself
    }
    final nodes = scope.traversalDescendants
        .where((n) => n.canRequestFocus && n.context != null)
        .toList();
    if (nodes.isEmpty) {
      // Still loading (a list filled from the core): look again shortly.
      if (tries > 0) {
        Future<void>.delayed(
          const Duration(milliseconds: 100),
          () => _focusFirst(route, tries - 1),
        );
      }
      return;
    }
    final ordered = ReadingOrderTraversalPolicy().sortDescendants(nodes, scope);
    final current = ordered.where((n) => _isCurrent(n.context!));
    revealFocus(current.isEmpty ? ordered.first : current.first);
  }

  /// The current choice: a selected `ListTile` (TvChoice's rows, the track sheet), or a radio row whose value is its
  /// group's (the player's buffer sheet). `is` with the raw types matches any `RadioListTile<T>`.
  static bool _isCurrent(BuildContext context) {
    if (context.findAncestorWidgetOfExactType<ListTile>()?.selected ?? false) {
      return true;
    }
    Object? value;
    var radio = false;
    var current = false;
    context.visitAncestorElements((e) {
      final w = e.widget;
      if (!radio && w is RadioListTile) {
        radio = true;
        value = w.value;
      } else if (radio && w is RadioGroup) {
        current = w.groupValue == value;
        return false;
      }
      return true;
    });
    return current;
  }

  /// Swallows the repeats and the release of OK keys held while the route opened. An early focus handler: it runs
  /// before the focused control (a HardwareKeyboard handler can't stop the focus system).
  static void _swallowHeldOk() {
    final held = HardwareKeyboard.instance.logicalKeysPressed.intersection(
      okKeys,
    );
    if (held.isEmpty) return;
    late final OnKeyEventCallback handler;
    handler = (event) {
      if (!held.contains(event.logicalKey)) return KeyEventResult.ignored;
      // A release ends it; a new press means the release was missed, and that press counts.
      if (event is! KeyRepeatEvent) held.remove(event.logicalKey);
      if (held.isEmpty) {
        FocusManager.instance.removeEarlyKeyEventHandler(handler);
      }
      return event is KeyDownEvent
          ? KeyEventResult.ignored
          : KeyEventResult.handled;
    };
    FocusManager.instance.addEarlyKeyEventHandler(handler);
  }
}

/// The first control under [root] in reading order (the descendants' own order is when each was built: a tile added
/// later, like Now playing, would come last), text fields left out (a search field is one Up away), and only those
/// [only] accepts when given (Live TV's channel rows, not the header's buttons). Only one in view counts while there
/// is one: a scrolled list keeps rows built above its view (its cache), and those came first, so the focus went out
/// of sight. Where the remote enters a section (the TV menu's Right) or a Settings category.
FocusNode? firstControlIn(FocusNode root, {bool Function(FocusNode)? only}) {
  final all = root.traversalDescendants
      .where((n) => n.canRequestFocus && (only?.call(n) ?? true))
      .toList();
  bool field(FocusNode n) =>
      n.context?.findAncestorWidgetOfExactType<EditableText>() != null;
  // A pane of only text fields (a service's key before anything is set up) still lets the remote in.
  final nodes = all.any((n) => !field(n))
      ? [
          for (final n in all)
            if (!field(n)) n,
        ]
      : all;
  if (nodes.isEmpty) return null;
  final inView = [
    for (final n in nodes)
      if (n.rect.overlaps(root.rect)) n,
  ];
  return ReadingOrderTraversalPolicy()
      .sortDescendants(inView.isEmpty ? nodes : inView, root)
      .first;
}

/// TV: moves the focus into a pane beside a list (Settings' category, Live TV's channels): to the first node [prefer]
/// accepts (the playing channel), else its first control in view ([only]: see [firstControlIn]), after the frame that
/// builds it. The frame is asked for: a Right on what is already shown changes nothing, so none would come. A pane
/// still loading (a group's channels come a moment later) is tried again every 100 ms for a second.
void enterPane(
  FocusNode root, {
  bool Function(FocusNode)? prefer,
  bool Function(FocusNode)? only,
  int tries = 10,
  FocusNode? from,
}) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    // A retry gives up once the remote went elsewhere since the first try (or the pane closed): it must not pull
    // the focus back later. The first try always goes: the tap or key that asked for it may have moved the focus.
    if (root.context?.mounted != true ||
        (from != null && FocusManager.instance.primaryFocus != from)) {
      return;
    }
    final preferred = prefer == null
        ? null
        : root.traversalDescendants
              .where((n) => n.canRequestFocus && prefer(n))
              .firstOrNull;
    if (preferred ?? firstControlIn(root, only: only) case final target?) {
      revealFocus(target);
    } else if (tries > 0) {
      final now = FocusManager.instance.primaryFocus;
      Timer(
        const Duration(milliseconds: 100),
        () => enterPane(
          root,
          prefer: prefer,
          only: only,
          tries: tries - 1,
          from: now,
        ),
      );
    }
  });
  WidgetsBinding.instance.ensureVisualUpdate();
}

/// The key (a `Key('<prefix>…')`) of the nearest widget above [n] whose key starts with [prefix], or null: which
/// list row a focus node sits in (a row's own focus is inside its tile), for [enterPane]'s filters.
String? keyedAncestor(FocusNode n, String prefix) {
  String? found;
  n.context?.visitAncestorElements((e) {
    if (e.widget.key case ValueKey<String>(:final value)
        when value.startsWith(prefix)) {
      found = value;
      return false;
    }
    return true;
  });
  return found;
}

/// Whether [n] or any ancestor widget carries `Key(key)`.
bool _hasKey(FocusNode n, String key) {
  final ctx = n.context;
  if (ctx == null) return false;
  final target = ValueKey<String>(key);
  if (ctx.widget.key == target) return true;
  var found = false;
  ctx.visitAncestorElements((e) {
    if (e.widget.key == target) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

/// TV: after removing a row from a list, moves focus to the first mounted control matching [targets] in order (the
/// next row's control, else the previous one's), else to the nearest focusable control of the page. [removed] is the
/// removed row or control's key: while it is still mounted (e.g. a FutureBuilder reload hasn't rebuilt yet), the move
/// waits a frame instead of landing back on the doomed row. Pass [origin] when a dialog or await ran since the press.
void focusAfterRemove(
  BuildContext context, {
  required List<String> targets,
  String? removed,
  Rect? origin,
  int tries = 10,
}) {
  if (!TvScope.of(context)) return;
  final scope = FocusScope.of(context);
  final from = origin ?? FocusManager.instance.primaryFocus?.rect;
  _focusAfterRemove(scope, targets, removed, from, tries);
}

void _focusAfterRemove(
  FocusScopeNode scope,
  List<String> targets,
  String? removed,
  Rect? origin,
  int tries,
) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (scope.context?.mounted != true) return;
    final nodes = scope.traversalDescendants
        .where((n) => n.canRequestFocus && n.context != null)
        .toList();
    // Wait for an async reload (FutureBuilder) to drop the removed row before picking a fallback.
    if (removed != null && tries > 0 && nodes.any((n) => _hasKey(n, removed))) {
      _focusAfterRemove(scope, targets, removed, origin, tries - 1);
      return;
    }
    for (final key in targets) {
      final match = nodes.where((n) => _hasKey(n, key)).firstOrNull;
      if (match != null) {
        revealFocus(match);
        return;
      }
    }
    final rest = [
      for (final n in nodes)
        if (removed == null || !_hasKey(n, removed)) n,
    ];
    if (rest.isEmpty) return;
    final laid = [
      for (final n in rest)
        if (!n.rect.isEmpty) n,
    ];
    final pool = laid.isEmpty ? rest : laid;
    if (origin == null || origin.isEmpty) {
      revealFocus(
        ReadingOrderTraversalPolicy().sortDescendants(pool, scope).first,
      );
      return;
    }
    final p = origin.center;
    double dist2(FocusNode n) {
      final r = n.rect;
      final dx = p.dx - p.dx.clamp(r.left, r.right);
      final dy = p.dy - p.dy.clamp(r.top, r.bottom);
      return dx * dx + dy * dy;
    }

    // Level with a row's button lies the row itself too: then the one whose middle is nearer.
    double middle(FocusNode n) => (n.rect.center - p).distanceSquared;
    pool.sort((a, b) {
      final d = dist2(a).compareTo(dist2(b));
      return d != 0 ? d : middle(a).compareTo(middle(b));
    });
    revealFocus(pool.first);
  });
  WidgetsBinding.instance.ensureVisualUpdate();
}

/// TV: a pane beside a list ([enterPane] goes in). Left inside it still moves inside (a card's ⋮ back to its
/// header); a Left that would leave it lands on [back] (the list's shown row: the category or group it belongs to),
/// not on whichever row happens to be level with the focus. Sliders and text fields take their own Left first.
class TvPane extends StatelessWidget {
  const TvPane({
    super.key,
    required this.focusNode,
    required this.back,
    required this.child,
  });

  /// The pane's root: not focusable itself (FocusNode(skipTraversal: true, canRequestFocus: false)).
  final FocusNode focusNode;
  final FocusNode? Function() back;
  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: focusNode,
    onKeyEvent: (_, e) {
      if (!TvScope.of(context) ||
          e is! KeyDownEvent ||
          e.logicalKey != LogicalKeyboardKey.arrowLeft) {
        return KeyEventResult.ignored;
      }
      // A text field's Left moves its caret (its shortcuts sit above the navigator, after this handler); at its
      // start FieldDpadKeys leaves it.
      if (FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<EditableText>() !=
          null) {
        return KeyEventResult.ignored;
      }
      final moved =
          FocusManager.instance.primaryFocus?.focusInDirection(
            TraversalDirection.left,
          ) ??
          false;
      // The move applies in a microtask; where it went is checked in the next one.
      scheduleMicrotask(() {
        final now = FocusManager.instance.primaryFocus;
        if (!moved || !(now?.ancestors.contains(focusNode) ?? false)) {
          back()?.requestFocus();
        }
      });
      return KeyEventResult.handled;
    },
    // Tab sorts the pane's controls among themselves, as on a page of their own: in the section's reading order a
    // scrolled grid's tile built but not painted (no place on screen) scrambled the whole section's order, and Tab
    // skipped the search field and the groups. The arrows still cross the pane's edges.
    child: FocusTraversalGroup(
      policy: ReadingOrderTraversalPolicy(requestFocusCallback: revealFocus),
      child: child,
    ),
  );
}

/// TV: the list beside a pane; Right enters the pane ([enterPane]) wherever the focus is level with ([onRight] null:
/// Right moves as anywhere else).
class TvPaneList extends StatelessWidget {
  const TvPaneList({super.key, required this.onRight, required this.child});
  final VoidCallback? onRight;
  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, e) {
      final right = onRight;
      if (!TvScope.of(context) ||
          right == null ||
          e is! KeyDownEvent ||
          e.logicalKey != LogicalKeyboardKey.arrowRight) {
        return KeyEventResult.ignored;
      }
      right();
      return KeyEventResult.handled;
    },
    child: child,
  );
}

/// A choice's value, its label, and one line about it ('' for none).
typedef TvOption<T> = (T value, String label, String hint);

/// TV: one setting as one row, "Buffer · Balanced ›" (owner decision), instead of a radio group, dropdown or segmented
/// button the remote has to walk through. OK opens the choices in the side panel (showSheet) with the current one
/// focused (OpeningFocus); picking one closes it. Off TV it is [child] unchanged, so phones and desktop keep their
/// own controls; each setting keeps its logic in one place (the same [onChanged]).
class TvChoice<T> extends StatelessWidget {
  const TvChoice({
    super.key,
    required this.title,
    required this.value,
    required this.options,
    required this.onChanged,
    required this.child,
  });
  final String title;
  final T value;
  final List<TvOption<T>> options;
  final ValueChanged<T> onChanged;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!TvScope.of(context)) return child;
    final label = options.where((o) => o.$1 == value).firstOrNull?.$2 ?? '';
    return ListTile(
      title: Text(title),
      subtitle: Text(label),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => showSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (sheet) => SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  title: Text(
                    title,
                    style: Theme.of(sheet).textTheme.titleMedium,
                  ),
                ),
                for (final (v, l, hint) in options)
                  ListTile(
                    key: Key('choice.$l'),
                    leading: Icon(v == value ? Icons.check : null),
                    title: Text(l),
                    subtitle: hint.isEmpty ? null : Text(hint),
                    selected: v == value,
                    onTap: () {
                      Navigator.of(sheet).pop();
                      if (v != value) onChanged(v);
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The look the user picked (app-wide, Settings → Appearance → Theme; stored by the session in app.json).
/// Defaults (owner decision): dark, orange, neutral surfaces, no pure black.
class ThemePrefs {
  const ThemePrefs({
    this.mode = ThemeMode.dark,
    this.accent = 0,
    this.tinted = false,
    this.black = false,
    this.sections = SectionPreset.playful,
  });

  final ThemeMode mode;

  /// Index into [Tokens.accents].
  final int accent;

  /// Surfaces tinted by the accent (warm brown-black with orange) instead of neutral grey-black.
  final bool tinted;

  /// Pure black backgrounds in the dark theme (OLED screens).
  final bool black;

  /// The sections' colours.
  final SectionPreset sections;

  /// From the stored strings; anything unknown keeps the default.
  factory ThemePrefs.parse({
    String? mode,
    String? accent,
    String? tinted,
    String? black,
    String? sections,
  }) => ThemePrefs(
    mode: ThemeMode.values.firstWhere(
      (m) => m.name == mode,
      orElse: () => ThemeMode.dark,
    ),
    accent: (int.tryParse(accent ?? '') ?? 0).clamp(
      0,
      Tokens.accents.length - 1,
    ),
    tinted: tinted == 'true',
    black: black == 'true',
    sections: SectionPreset.values.firstWhere(
      (p) => p.name == sections,
      orElse: () => SectionPreset.playful,
    ),
  );

  ThemePrefs copyWith({
    ThemeMode? mode,
    int? accent,
    bool? tinted,
    bool? black,
    SectionPreset? sections,
  }) => ThemePrefs(
    mode: mode ?? this.mode,
    accent: accent ?? this.accent,
    tinted: tinted ?? this.tinted,
    black: black ?? this.black,
    sections: sections ?? this.sections,
  );
}

/// The colour scheme for [prefs]: Material's scheme from the accent (fidelity: the accent stays close to the pick
/// instead of a pastel), with the surfaces of a grey scheme unless tinted, and black backgrounds on request (dark).
ColorScheme gerdScheme(Brightness brightness, ThemePrefs prefs) {
  final scheme = ColorScheme.fromSeed(
    seedColor: Tokens.accents[prefs.accent],
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
  );
  final grey = ColorScheme.fromSeed(
    seedColor: const Color(0xFF808080),
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.monochrome,
  );
  var s = prefs.tinted
      ? scheme
      : scheme.copyWith(
          surface: grey.surface,
          onSurface: grey.onSurface,
          onSurfaceVariant: grey.onSurfaceVariant,
          surfaceDim: grey.surfaceDim,
          surfaceBright: grey.surfaceBright,
          surfaceContainerLowest: grey.surfaceContainerLowest,
          surfaceContainerLow: grey.surfaceContainerLow,
          surfaceContainer: grey.surfaceContainer,
          surfaceContainerHigh: grey.surfaceContainerHigh,
          surfaceContainerHighest: grey.surfaceContainerHighest,
          outline: grey.outline,
          outlineVariant: grey.outlineVariant,
          inverseSurface: grey.inverseSurface,
          onInverseSurface: grey.onInverseSurface,
          surfaceTint: Colors.transparent, // no accent haze on raised surfaces
        );
  if (prefs.black && brightness == Brightness.dark) {
    s = s.copyWith(
      surface: Colors.black,
      surfaceDim: Colors.black,
      surfaceContainerLowest: Colors.black,
    );
  }
  return s;
}

/// The app's one font, bundled (pubspec.yaml, assets/fonts/; its licence on the Licences screen).
const appFont = 'Nunito';

/// [glass] false: solid surfaces (the system's high contrast or Reduce Transparency; glass.dart).
ThemeData gerdTheme(
  Brightness brightness, [
  ThemePrefs prefs = const ThemePrefs(),
  bool glass = true,
]) {
  final scheme = gerdScheme(brightness, prefs);
  final look = GlassLook.of(scheme, on: glass);
  final edge = BorderSide(color: look.edge);
  // Menus and notices are Material's own surfaces, where no blur fits behind just their shape: the pane that covers
  // more. Dialogs lie over a blurred screen (showGlassDialog).
  RoundedRectangleBorder rounded(double radius) => RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(radius),
    side: edge,
  );
  return ThemeData(
    colorScheme: scheme,
    brightness: brightness,
    // Nunito everywhere (owner decision: one rounded font, the same on every platform; pubspec.yaml bundles it).
    fontFamily: appFont,
    extensions: [SectionColours(prefs.sections), look],
    // Pages are see-through and lie on a GlassBackdrop (RouteTransitions, the shell), so the glass on them has colour
    // to catch. A page with a picture of its own that fades into the surface sets the surface itself.
    scaffoldBackgroundColor: glass ? Colors.transparent : scheme.surface,
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
    ),
    cardTheme: CardThemeData(
      color: look.card,
      elevation: 0,
      shape: rounded(Tokens.radius),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: look.stillPane,
      shape: rounded(Tokens.radius * 2),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: look.stillPane,
      shape: rounded(Tokens.radius * 1.5),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: scheme.inverseSurface.withValues(
        alpha: glass ? GlassLook.stillAlpha : 1,
      ),
      shape: rounded(Tokens.radius * 1.5),
    ),
    chipTheme: ChipThemeData(backgroundColor: look.card, side: edge),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(backgroundColor: look.card, side: edge),
    ),
    // Compact rows and controls on every platform, phones and the TV too (owner decision: as little vertical
    // scrolling as possible); buttons keep their 48 px tap target on touch screens (materialTapTargetSize).
    visualDensity: VisualDensity.compact,
    // A clearly visible focus ring for keyboard and remote navigation.
    focusColor: scheme.primary.withValues(alpha: 0.35),
    // Screen changes (docs/DESIGN.md, motion): a short fade, or on phones the iOS-style slide with edge swipe-back.
    pageTransitionsTheme: PageTransitionsTheme(
      builders: {
        for (final p in TargetPlatform.values) p: const RouteTransitions(),
      },
    ),
    listTileTheme: const ListTileThemeData(
      contentPadding: EdgeInsets.symmetric(horizontal: Tokens.space * 2),
      // Rows hug their text: 4 px above and below instead of Material's 8.
      minVerticalPadding: Tokens.space / 2,
    ),
    inputDecorationTheme: InputDecorationTheme(
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(Tokens.radius),
      ),
    ),
  );
}

/// The phone layout: iOS or Android below [Tokens.wideLayout] (a tablet or the TV is wider). One rule for the
/// swipe-back slide and for what only a phone leaves out (the welcome screen's phone download QR).
bool isPhone(BuildContext context) =>
    (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android) &&
    MediaQuery.sizeOf(context).width < Tokens.wideLayout;

/// Whether [context] uses the narrow phone layout (not TV, and narrower than [Tokens.wideLayout]).
bool phoneLayout(BuildContext context) =>
    !TvScope.of(context) &&
    MediaQuery.sizeOf(context).width < Tokens.wideLayout;

/// One-hand use on phones (owner decision; Settings → Appearance → One-hand use, this device only): which hand holds
/// the phone, and whether the search field sits at the bottom. Read through [isPhone], so tablets, desktop and the
/// TV never change. Placed above the navigator (GerdTvApp); without one (most widget tests): right hand, search on top.
class Reach extends InheritedWidget {
  const Reach({
    super.key,
    this.leftHand = false,
    this.searchBottom = false,
    required super.child,
  });
  final bool leftHand, searchBottom;

  static Reach? _of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<Reach>();

  /// A phone in the hand, upright or sideways: iOS or Android whose short side is below 600 (Material's phone
  /// breakpoint). Not [isPhone]: that is the layout, and a phone turned sideways (~850 wide, the usual way to watch)
  /// gets the wide one, but is still held in one hand. Tablets, desktop and the TV are never handheld here (a TV at
  /// 1080p and density 2 is 540 short, hence the explicit [TvScope]).
  static bool handheld(BuildContext context) =>
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android) &&
      !TvScope.of(context) &&
      MediaQuery.sizeOf(context).shortestSide < 600;

  /// A phone held in the right hand: rows of buttons go to the right edge ([thumbRow]).
  static bool rightThumb(BuildContext context) =>
      handheld(context) && !(_of(context)?.leftHand ?? false);

  /// A phone held in the left hand: the player's bottom row is mirrored (player_screen.dart `_bottomArea`).
  static bool leftThumb(BuildContext context) =>
      handheld(context) && (_of(context)?.leftHand ?? false);

  /// A phone with the search field at the bottom ([searchAndBody]).
  static bool searchAtBottom(BuildContext context) =>
      isPhone(context) && (_of(context)?.searchBottom ?? false);

  @override
  bool updateShouldNotify(Reach old) =>
      leftHand != old.leftHand || searchBottom != old.searchBottom;
}

/// A row of buttons, main one first. Right-handed on a phone ([Reach]) it is mirrored to the right edge, so the main
/// button sits rightmost, nearest the thumb; left-handed and on wider windows it stays as given (left, main first).
/// Used for media_kit's bars (which take a plain list) and by [ButtonRow]. Debugging: a row still on the wrong side
/// is a Row or Wrap that skips this.
List<Widget> thumbRow(BuildContext context, List<Widget> buttons) =>
    Reach.rightThumb(context) ? buttons.reversed.toList() : buttons;

/// A wrapping row of action buttons (a page's Play and Trailer, a form's Link), on the thumb's side ([thumbRow]).
class ButtonRow extends StatelessWidget {
  const ButtonRow({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final right = Reach.rightThumb(context);
    // A Wrap is only as wide as its buttons, so its alignment alone moves nothing unless the parent stretches it (a
    // Column with stretch did, a page body or a start-aligned Column didn't: the buttons stayed left). The Align
    // takes the full width and puts the row on the thumb's side; heightFactor keeps it as tall as the buttons.
    return Align(
      alignment: right
          ? AlignmentDirectional.centerEnd
          : AlignmentDirectional.centerStart,
      heightFactor: 1,
      child: Wrap(
        alignment: right ? WrapAlignment.end : WrapAlignment.start,
        // Icon buttons (My list, Watched) level with the taller text buttons beside them.
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: Tokens.space,
        runSpacing: Tokens.space,
        children: thumbRow(context, children),
      ),
    );
  }
}

/// A page's search field above what it searches, or below it on a phone set to search at the bottom ([Reach]), with
/// a gap above the bottom bar. For a Column that fills the page.
List<Widget> searchAndBody(
  BuildContext context, {
  required Widget search,
  required Widget body,
}) => Reach.searchAtBottom(context)
    ? [
        Expanded(child: body),
        Padding(
          padding: const EdgeInsets.only(bottom: Tokens.space),
          child: search,
        ),
      ]
    : [search, Expanded(child: body)];

/// Every route's transition, in [Tokens.motion] (instead of the platform's 300–500 ms slides):
/// - phones (iOS and Android below [Tokens.wideLayout], the shell's phone layout): the iOS slide, whose left-edge
///   swipe closes the page (owner decision: swipe-back on phones; Android's system back keeps working too);
/// - everything else (desktop, tablet, TV): a fade with a slight zoom;
/// - none when the system asks for reduced motion (then the page just appears; Back still closes it).
/// Debugging: a page that won't swipe back usually isn't a PageRoute, or the window is wider than the phone layout.
/// A page that fills the whole screen, a TV's overscan margin included (the player: RouteTransitions).
const fullScreenRoute = 'fullscreen';

class RouteTransitions extends PageTransitionsBuilder {
  const RouteTransitions();

  static const _slide = CupertinoPageTransitionsBuilder();

  @override
  Duration get transitionDuration => Tokens.motion;

  /// Phones get the slide with swipe-back.
  static bool swipeBack(BuildContext context) => isPhone(context);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // TV: every page but the player keeps the overscan margin (TvScope.overscan) as real padding, on the page's own
    // surface, so no page needs its own SafeArea for it.
    if (TvScope.of(context) && route.settings.name != fullScreenRoute) {
      child = ColoredBox(
        color: Theme.of(context).colorScheme.surface,
        child: SafeArea(child: child),
      );
    } else if (route.settings.name != fullScreenRoute) {
      // Opaque, inside the transition: the page slides in with its own backdrop, never see-through to the last one.
      if (MiniRoom.maybeOf(context) case final on?) {
        // Touch devices: the page ends above the mini player. The shell's phone layout does that itself, as its lists
        // flow behind its tab bar. The wrappers stay either way: a page must not start anew when playback does.
        final media = MediaQuery.of(context);
        final room = on && !(route.isFirst && phoneLayout(context))
            ? MiniPlayer.room + media.viewPadding.bottom
            : 0.0;
        child = Padding(
          padding: EdgeInsets.only(bottom: room),
          child: MediaQuery(
            data: media
                .removePadding(removeBottom: room > 0)
                // The keyboard covers the mini player: the page moves up by what is higher, not by both.
                .copyWith(
                  viewInsets: media.viewInsets.copyWith(
                    bottom: math.max(0, media.viewInsets.bottom - room),
                  ),
                ),
            child: child,
          ),
        );
      }
      child = GlassBackdrop(child: child);
    }
    if (MediaQuery.disableAnimationsOf(context)) return child;
    if (swipeBack(context)) {
      return _slide.buildTransitions(
        route,
        context,
        animation,
        secondaryAnimation,
        child,
      );
    }
    // Wide windows: the new page fades in while growing from 97 % (a calm zoom, not a slide).
    final eased = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
    );
    return FadeTransition(
      opacity: eased,
      child: ScaleTransition(
        scale: Tween(begin: 0.97, end: 1.0).animate(eased),
        child: child,
      ),
    );
  }
}

/// Esc and the mouse's back button (the side button) close the top page on every platform (owner decision: desktop
/// has no swipe-back, and pages like Settings → Edit provider were a dead end). Wrapped around the app's navigator
/// (MaterialApp.builder), so it only hears an Esc that nothing focused below it took: the player binds Esc itself, and
/// a dialog, sheet or menu (a PopupRoute) is left to Flutter's own Esc, which closes it only when it may be dismissed.
/// On the first page maybePop does nothing; a page that must not close (a running login test) says so with PopScope.
/// Not a DismissIntent action: Flutter stops at the page route's own (disabled) dismiss action and goes no further.
/// Debugging: Esc doing nothing on a page usually means the focus is outside the app's navigator.
class BackKeys extends StatelessWidget {
  const BackKeys({super.key, required this.navigator, required this.child});
  final GlobalKey<NavigatorState> navigator;
  final Widget child;

  bool _back() {
    final focused = FocusManager.instance.primaryFocus?.context;
    final route = focused == null ? null : ModalRoute.of(focused);
    if (route is PopupRoute) return false;
    navigator.currentState?.maybePop();
    return true;
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (e) {
      if (e.buttons & kBackMouseButton != 0) _back();
    },
    child: Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) =>
          event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape &&
              _back()
          ? KeyEventResult.handled
          : KeyEventResult.ignored,
      child: child,
    ),
  );
}

/// A slider a remote can pass: Left/Right change it, Up/Down move on to the control above or below. Flutter's
/// slider takes all four arrows (its traditional navigation mode), so Appearance's translucency slider caught the
/// remote for good; Flutter's directional mode, for just this slider, leaves it Left/Right. Debugging: a slider that
/// still eats Up/Down isn't wrapped in this.
class DpadSlider extends StatelessWidget {
  const DpadSlider({super.key, required this.slider});
  final Slider slider;

  @override
  Widget build(BuildContext context) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(navigationMode: NavigationMode.directional),
    child: slider,
  );
}

/// The D-pad and the arrow keys leave a text field, in every form (owner decision: one rule for the whole app).
/// Up/Down always leave for the control above or below; Left/Right leave only at the caret's edge (Left at the start,
/// Right at the end, so an empty field lets both go) and move the caret everywhere else.
/// Without this the Shield's remote was stuck in the setup form's server field, and Settings' search had no way back
/// to the menu: Flutter's text-editing shortcuts (DefaultTextEditingShortcuts, above the app's builder) map the arrows
/// to caret moves inside a single-line field, so focus never left it. This widget wraps the navigator
/// (MaterialApp.builder), so its Shortcuts sit deeper and win. `ignoreTextFields: false` is needed: the default intent
/// does nothing while a field is focused. Left/Right go through [_FieldEdgeAction], which is disabled away from the
/// edge (and outside fields): a disabled action leaves the key unhandled, so the caret move or the normal directional
/// focus above takes it. Focus traversal's default request scrolls the new target into view. Deeper bindings (the
/// player's zap keys, a search's own shortcuts) still win over these.
/// Debugging: arrows stuck in a field again usually means a page built outside the app's navigator (its own
/// Navigator or an Overlay) or a multi-line field, which wants the arrows for its lines.
///
/// [tv] (Android TV): the soft keyboard opens on OK, not when the D-pad merely lands on a field (owner decision).
/// Flutter's EditableText shows the keyboard whenever a field gains focus, and on a TV the keyboard then covers the
/// screen and takes the remote, so walking past a field (or an autofocused one) looked like a hang and cost a Back.
/// Here a field reached by keys (FocusHighlightMode.traditional) hides the keyboard right after its first frame, and
/// OK (select, or a game pad's A) shows it again; a tap still opens it at once. Debugging: a keyboard that flashes
/// up and goes again on focus is this hide; one that never comes on OK means the key arrives as something else
/// (log the KeyDownEvent's logicalKey here).
class FieldDpadKeys extends StatefulWidget {
  const FieldDpadKeys({super.key, required this.child, this.tv = false});
  final Widget child;
  final bool tv;

  static const _keys = <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.arrowUp): DirectionalFocusIntent(
      TraversalDirection.up,
      ignoreTextFields: false,
    ),
    SingleActivator(LogicalKeyboardKey.arrowDown): DirectionalFocusIntent(
      TraversalDirection.down,
      ignoreTextFields: false,
    ),
    SingleActivator(LogicalKeyboardKey.arrowLeft): _FieldEdgeIntent(
      TraversalDirection.left,
    ),
    SingleActivator(LogicalKeyboardKey.arrowRight): _FieldEdgeIntent(
      TraversalDirection.right,
    ),
  };

  @override
  State<FieldDpadKeys> createState() => _FieldDpadKeysState();
}

class _FieldDpadKeysState extends State<FieldDpadKeys> {
  static final _okKeys = {
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.gameButtonA,
  };

  @override
  void initState() {
    super.initState();
    if (widget.tv) FocusManager.instance.addListener(_focusChanged);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_focusChanged);
    super.dispose();
  }

  static bool _inField() =>
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorStateOfType<EditableTextState>() !=
      null;

  void _focusChanged() {
    if (!_inField() ||
        FocusManager.instance.highlightMode != FocusHighlightMode.traditional) {
      return;
    }
    // After the frame: the field opens its input connection (and asks for the keyboard) as it gains focus.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_inField()) {
        unawaited(
          SystemChannels.textInput.invokeMethod<void>('TextInput.hide'),
        );
      }
    });
  }

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (!widget.tv || e is! KeyDownEvent || !_okKeys.contains(e.logicalKey)) {
      return KeyEventResult.ignored;
    }
    if (!_inField()) return KeyEventResult.ignored;
    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.show'));
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Shortcuts(
    shortcuts: FieldDpadKeys._keys,
    child: Actions(
      actions: {_FieldEdgeIntent: _FieldEdgeAction()},
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _key,
        child: widget.child,
      ),
    ),
  );
}

/// Left or Right out of a single-line text field whose caret sits at that edge ([FieldDpadKeys]).
class _FieldEdgeIntent extends Intent {
  const _FieldEdgeIntent(this.direction);
  final TraversalDirection direction;
}

class _FieldEdgeAction extends Action<_FieldEdgeIntent> {
  @override
  bool isEnabled(_FieldEdgeIntent intent) {
    final field = FocusManager.instance.primaryFocus?.context
        ?.findAncestorStateOfType<EditableTextState>();
    if (field == null || field.widget.maxLines != 1) return false;
    final value = field.textEditingValue;
    final caret = value.selection;
    if (!caret.isValid || !caret.isCollapsed) return false;
    return intent.direction == TraversalDirection.left
        ? caret.baseOffset == 0
        : caret.baseOffset == value.text.length;
  }

  @override
  void invoke(_FieldEdgeIntent intent) =>
      FocusManager.instance.primaryFocus?.focusInDirection(intent.direction);
}

/// Keyboard, D-pad and mouse focus as a 3 px ring inside [child], in [colour] (the text colour of what it frames, so
/// it reads on the fill: at least 4.5:1, test/theme_test.dart). Shown while anything inside has the focus in the
/// keyboard's highlight mode (as Material's own focus tint: never after a touch) or the mouse is over it.
/// Why not the theme's focus tint: the accent at 35 % over a cell changed it by only 1.1–1.7:1 (invisible on a
/// running gold cell on the TV) and pulled the text below AA (2.98:1 on a running cell). So the InkWell or ListTile
/// inside sets its focusColor and hoverColor to transparent and this ring is the only mark.
/// Debugging: no ring on a remote usually means the focus sits outside [child] (Focus.onFocusChange here sees only
/// its subtree); a ring that stays after a tap means the highlight mode didn't switch to touch.
class FocusRing extends StatefulWidget {
  const FocusRing({
    super.key,
    required this.colour,
    required this.child,
    this.radius = 0,
  });
  final Color colour;
  final double radius;
  final Widget child;

  @override
  State<FocusRing> createState() => _FocusRingState();
}

class _FocusRingState extends State<FocusRing> {
  bool _focused = false;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addHighlightModeListener(_modeChanged);
  }

  @override
  void dispose() {
    FocusManager.instance.removeHighlightModeListener(_modeChanged);
    super.dispose();
  }

  void _modeChanged(FocusHighlightMode _) {
    if (_focused) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final on =
        _hovered ||
        (_focused &&
            FocusManager.instance.highlightMode ==
                FocusHighlightMode.traditional);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (f) => setState(() => _focused = f),
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: on
              ? BoxDecoration(
                  border: Border.all(color: widget.colour, width: 3),
                  borderRadius: BorderRadius.circular(widget.radius),
                )
              : const BoxDecoration(),
          child: widget.child,
        ),
      ),
    );
  }
}

/// [FocusRing]'s mark for a whole screen of rows (Settings): the 3 px ring around whichever row inside [child] has
/// the keyboard or remote focus, in [colour] (the rows' text colour), instead of one FocusRing per row. Settings has
/// dozens of rows of every kind (ListTile, switches, TvChoice, card headers), and one entry can hold several rows, so
/// a ring per entry would frame whole lists. The theme's focus tint stays: switching it off here would also reach
/// the sheets opened from inside (themes travel into them), where no ring is drawn.
/// How: after every frame the focused node's box is measured (clipped to its scroll view); when the ring moved, it
/// repaints. Measured after the frame, not while painting: a row removed in this frame can still hold the focus
/// then, and anything that moves a row (scrolling, a card opening, a rebuild) draws a frame anyway.
/// Debugging: no ring means the focus sits outside [child] (a sheet, the rail) or the highlight mode is touch.
class FocusFrame extends StatefulWidget {
  const FocusFrame({super.key, required this.colour, required this.child});
  final Color colour;
  final Widget child;

  @override
  State<FocusFrame> createState() => _FocusFrameState();
}

class _FocusFrameState extends State<FocusFrame> {
  final _box = GlobalKey();

  /// Where the ring is drawn, in this frame's coordinates; null: none.
  final _ring = ValueNotifier<Rect?>(null);

  @override
  void initState() {
    super.initState();
    // A focus or highlight-mode change alone may draw no frame: ask for one, so the check below runs.
    FocusManager.instance.addListener(_frame);
    FocusManager.instance.addHighlightModeListener(_modeChanged);
    SchedulerBinding.instance.addPostFrameCallback(_measure);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_frame);
    FocusManager.instance.removeHighlightModeListener(_modeChanged);
    _ring.dispose();
    super.dispose();
  }

  void _frame() => SchedulerBinding.instance.scheduleFrame();
  void _modeChanged(FocusHighlightMode _) => _frame();

  /// After each frame (a post-frame callback asks for no frame itself): the ring's place now; again next frame.
  void _measure(Duration _) {
    if (!mounted) return;
    _ring.value = _where();
    SchedulerBinding.instance.addPostFrameCallback(_measure);
  }

  Rect? _where() {
    if (FocusManager.instance.highlightMode != FocusHighlightMode.traditional) {
      return null;
    }
    final me = _box.currentContext?.findRenderObject();
    final box = FocusManager.instance.primaryFocus?.context?.findRenderObject();
    if (me is! RenderBox || box is! RenderBox) return null;
    if (!box.attached || !box.hasSize) return null;
    // Inside this frame: its render box is an ancestor (a sheet's or the rail's rows are not).
    RenderObject? up = box;
    while (up != null && up != me) {
      up = up.parent;
    }
    if (up == null) return null;
    var rect = MatrixUtils.transformRect(
      box.getTransformTo(me),
      Offset.zero & box.size,
    );
    // Typed as a RenderObject, so the check below promotes it to a box.
    final RenderObject? view = RenderAbstractViewport.maybeOf(box);
    if (view is RenderBox) {
      rect = rect.intersect(
        MatrixUtils.transformRect(
          view.getTransformTo(me),
          Offset.zero & view.size,
        ),
      );
    }
    // Scrolled almost out (or nothing to frame): the 3 px ring wouldn't fit.
    return rect.width > 3 && rect.height > 3 ? rect : null;
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    key: _box,
    foregroundPainter: _FramePainter(_ring, widget.colour),
    child: widget.child,
  );
}

class _FramePainter extends CustomPainter {
  _FramePainter(this.ring, this.colour) : super(repaint: ring);
  final ValueListenable<Rect?> ring;
  final Color colour;

  @override
  void paint(Canvas canvas, Size size) {
    final r = ring.value;
    if (r == null) return;
    // Inside the row's edge, as FocusRing's border: the 3 px stroke is centred on the rect.
    canvas.drawRect(
      r.deflate(1.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..color = colour,
    );
  }

  @override
  bool shouldRepaint(_FramePainter old) => old.colour != colour;
}

/// A small heading above a group of rows (owner decision: no 56 px ListTile for one word): the label style in the
/// accent. One widget for every such heading (settings search results, recent searches, live now, continue
/// watching, Devices & sync), so they look and space alike.
class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.space * 2,
        Tokens.space * 2,
        Tokens.space * 2,
        Tokens.space / 2,
      ),
      child: Text(
        text,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}
