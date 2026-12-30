// The phone's hero (Home, Movies, Series and library pages): a full-bleed backdrop reaching behind the status bar,
// shaded at the top for the status icons and bar, and fading at the bottom through the poster's main colour
// (PosterTint.colourOf) into the page surface. As the surrounding vertical list scrolls, the picture moves at 40 %
// speed (parallax) and dims toward the surface; on overscroll (iOS bounce) it grows upward so no gap opens. Reduced
// motion turns off the parallax and dim while keeping the overscroll growth.
//
// [HeroScaffold] sits around a hero screen so its floating bar (status-bar inset, search row, or app bar) starts
// transparent at the top of the list and fades to solid surface after 120 px of vertical scroll, without remounting
// either the bar or the child when [HeroScaffold.solid] flips.
//
// Debugging: a hero that doesn't move on scroll has no vertical Scrollable ancestor (it must be a child of a vertical
// ListView); a bar that stays opaque after a list rebuild means the new list wasn't at depth 0 or didn't emit a
// ScrollMetricsNotification; a search field that loses focus on typing means its slot changed above HeroScaffold.bar.

import 'dart:math' show max;

import 'package:material_ui/material_ui.dart';

import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../glass.dart';
import '../theme.dart';
import 'details_screen.dart'
    show DetailsBackdrop, PosterTint, detailsFacts, releaseYear;
import 'home_screen.dart' show HeroMenu, spotlightButtons;
import 'logo.dart';
import 'names.dart';

/// Fixed height of the phone's search row (without the status bar), so heroes and lists keep clear of it.
double phoneBarHeight(BuildContext context) =>
    Tokens.space * 2 + chipRowHeight(context);

/// A row of buttons or chips: a thumb's 48, more with a large system font.
double chipRowHeight(BuildContext context) =>
    max(48.0, MediaQuery.textScalerOf(context).scale(24) + 24);

/// Full-bleed hero for the top of a phone's vertical [ListView].
class PhoneHero extends StatelessWidget {
  const PhoneHero({
    super.key,
    required this.session,
    required this.item,
    this.details,
    this.buttons,
    this.topBar = 0,
  });

  final Session session;
  final ItemInfo item;
  final ItemDetails? details;
  final Widget? buttons;

  /// What lies over the picture below the top inset (Home's greeting). A floating bar is in the inset already
  /// ([HeroScaffold.barHeight]).
  final double topBar;

  /// At least 320 px, or half the screen height on taller phones.
  static double height(BuildContext context) =>
      max(320.0, MediaQuery.sizeOf(context).height / 2);

  @override
  Widget build(BuildContext context) {
    final heroHeight = height(context);
    final topInset = MediaQuery.paddingOf(context).top;
    final still = MediaQuery.disableAnimationsOf(context);
    final surface = Theme.of(context).colorScheme.surface;

    final backdrop = DetailsBackdrop(
      key: ValueKey('${item.key} ${details?.trailer}'),
      session: session,
      item: item,
      details: details,
      active: ModalRoute.of(context)?.isCurrent ?? true,
      fallback: Logo.item(item, size: 640, fill: true),
      controlsTop: topInset + topBar + Tokens.space,
    );
    // Kept as one instance outside AnimatedBuilder so the fade element is not rebuilt on scroll ticks.
    final fade = PhoneHeroFade(
      url: item.logo,
      topShade: topInset + topBar + Tokens.space * 3,
    );

    Widget frame(double pixels, Widget child) {
      final stretch = pixels < 0 ? -pixels : 0.0;
      final shift = still || pixels <= 0 ? 0.0 : 0.4 * pixels;
      final dim = still || pixels <= 0
          ? 0.0
          : (pixels / heroHeight).clamp(0.0, 1.0) * 0.6;
      // Inner Stack keeps Positioned a direct Stack child while still letting top: -stretch escape on overscroll.
      return Stack(
        fit: StackFit.expand,
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: 0,
            right: 0,
            top: -stretch,
            bottom: 0,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRect(
                  child: Transform.translate(
                    offset: Offset(0, shift),
                    child: child,
                  ),
                ),
                fade,
                if (dim > 0)
                  IgnorePointer(
                    child: ColoredBox(color: surface.withValues(alpha: dim)),
                  ),
              ],
            ),
          ),
        ],
      );
    }

    final position = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
    return SizedBox(
      height: heroHeight,
      child: Stack(
        fit: StackFit.expand,
        clipBehavior: Clip.none,
        children: [
          if (position == null)
            frame(0, backdrop)
          else
            AnimatedBuilder(
              animation: position,
              builder: (_, child) =>
                  frame(position.hasPixels ? position.pixels : 0, child!),
              child: backdrop,
            ),
          HeroTitle(item: item, details: details, buttons: buttons),
        ],
      ),
    );
  }
}

/// The texts at the bottom left of a hero or a title page's picture: the title, the facts, then the badges (a page;
/// without the year the facts already show) or the hero's [buttons]. For a Stack.
class HeroTitle extends StatelessWidget {
  const HeroTitle({
    super.key,
    required this.item,
    required this.details,
    this.buttons,
    this.badges = false,
  });
  final ItemInfo item;
  final ItemDetails? details;
  final Widget? buttons;
  final bool badges;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final soft = Theme.of(context).colorScheme.onSurfaceVariant;
    final d = details;
    final facts = d == null ? '' : detailsFacts(d);
    final year = d == null ? null : releaseYear(d);
    return Positioned(
      left: Tokens.space * 2,
      right: Tokens.space * 2,
      bottom: Tokens.space * 2,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            item.label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: text.headlineMedium?.copyWith(fontWeight: FontWeight.w800),
          ),
          if (facts.isNotEmpty)
            Text(
              facts,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.bodyMedium?.copyWith(color: soft),
            )
          else if (!badges)
            BadgeLine(item, color: soft),
          if (badges)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.space / 2),
              child: Wrap(
                spacing: Tokens.space / 2,
                children: [
                  for (final b in item.badges)
                    if (b != year) Pill(b),
                ],
              ),
            ),
          if (buttons case final buttons?) ...[
            const SizedBox(height: Tokens.space * 1.5),
            buttons,
          ],
        ],
      ),
    );
  }
}

/// Top and bottom scrims over a phone hero or title page backdrop, tinted by the poster's main colour
/// ([PosterTint.colourOf]) blended 50 % over the surface.
class PhoneHeroFade extends StatelessWidget {
  const PhoneHeroFade({super.key, required this.url, required this.topShade});

  final String url;

  /// Height of the top shade fading from surface@0.75 to transparent (status bar + floating bar + 24 px).
  final double topShade;

  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    final still = MediaQuery.disableAnimationsOf(context);
    return FutureBuilder<Color?>(
      future: PosterTint.colourOf(context, url),
      builder: (context, snap) {
        final picked = snap.data;
        final target = picked == null
            ? surface
            : Color.lerp(surface, picked, 0.5)!;
        return TweenAnimationBuilder<Color?>(
          tween: ColorTween(begin: surface, end: target),
          duration: still ? Duration.zero : Tokens.motion,
          builder: (context, tint, _) {
            final c = tint ?? surface;
            return IgnorePointer(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (topShade > 0)
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: topShade,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              surface.withValues(alpha: 0.75),
                              surface.withValues(alpha: 0),
                            ],
                          ),
                        ),
                      ),
                    ),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const [0.3, 0.7, 1],
                        colors: [
                          c.withValues(alpha: 0),
                          c.withValues(alpha: 0.85),
                          surface,
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// Loads [Library.details] for [item] and renders a [PhoneHero] with [spotlightButtons], keeping the hero visible
/// while details load or when [item] changes.
class PhoneTitleHero extends StatefulWidget {
  const PhoneTitleHero({super.key, required this.session, required this.item});

  final Session session;
  final ItemInfo item;

  @override
  State<PhoneTitleHero> createState() => _PhoneTitleHeroState();
}

class _PhoneTitleHeroState extends State<PhoneTitleHero> {
  ItemDetails? _details;
  String? _loadedKey;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(PhoneTitleHero old) {
    super.didUpdateWidget(old);
    if (old.item.key != widget.item.key) {
      _details = null;
      _load();
    }
  }

  Future<void> _load() async {
    final key = widget.item.key;
    _loadedKey = key;
    final lib = widget.session.library;
    if (lib == null) return;
    final tmdb = await widget.session.tmdbKeyRead();
    final details = await lib
        .details(key: key, tmdbKey: tmdb)
        .then<ItemDetails?>((d) => d)
        .catchError((Object _) => null);
    if (!mounted || _loadedKey != key) return;
    setState(() => _details = details);
  }

  @override
  Widget build(BuildContext context) => HeroMenu(
    session: widget.session,
    item: widget.item,
    child: PhoneHero(
      key: const Key('phone.hero'),
      session: widget.session,
      item: widget.item,
      details: _details,
      buttons: spotlightButtons(context, widget.session, widget.item),
    ),
  );
}

/// Lays [bar] ([barHeight] high, the status bar included) across the top of [child] on a surface-coloured backdrop whose alpha fades from 0 at scroll offset 0
/// to 1 after 120 px of vertical scroll (or stays 1 while [solid] is true). Both [bar] and [child] keep their
/// elements when [solid] changes, so a search field inside [bar] keeps its focus. [child] gets [barHeight] as its top
/// inset (MediaQuery padding), so heroes, SafeAreas and revealFocus all keep clear of the bar by the same number.
class HeroScaffold extends StatefulWidget {
  const HeroScaffold({
    super.key,
    required this.bar,
    required this.barHeight,
    required this.child,
    this.solid = false,
  });

  final Widget bar;
  final double barHeight;
  final Widget child;
  final bool solid;

  @override
  State<HeroScaffold> createState() => _HeroScaffoldState();
}

class _HeroScaffoldState extends State<HeroScaffold> {
  static const _fadeDistance = 120.0;
  final _alpha = ValueNotifier<double>(0);

  @override
  void dispose() {
    _alpha.dispose();
    super.dispose();
  }

  void _update(ScrollMetrics metrics) {
    if (metrics.axis != Axis.vertical) return;
    final next = (metrics.pixels / _fadeDistance).clamp(0.0, 1.0);
    if (_alpha.value != next) _alpha.value = next;
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.depth == 0) _update(n.metrics);
        return false;
      },
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (n) {
          if (n.depth == 0) _update(n.metrics);
          return false;
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            MediaQuery(
              data: mq.copyWith(
                padding: mq.padding.copyWith(top: widget.barHeight),
              ),
              child: widget.child,
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: widget.barHeight,
              child: ValueListenableBuilder<double>(
                valueListenable: _alpha,
                // Frosts over as the rows slide under it (solid: at once), so the picture's top stays clear.
                builder: (context, alpha, bar) =>
                    GlassFade(amount: widget.solid ? 1 : alpha, child: bar!),
                child: widget.bar,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
