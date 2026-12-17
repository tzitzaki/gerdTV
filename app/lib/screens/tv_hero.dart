// The TV's hero (docs/DESIGN.md, TV; owner decision after the streaming apps: Google TV, Disney+, Prime Video,
// Apple TV): one calm picture across the top of Home, Movies and Series. Its height never changes, so nothing below it
// moves; when the focus walks a row only the picture and the texts inside it cross-fade. While no tile has the focus
// it shows [TvHero.idle] (Home's spotlight with its buttons) or the greeting; otherwise the focused tile: its picture,
// name, facts and a short synopsis (a channel: what runs now), fetched after a short linger, so walking a row fast asks
// nothing. Exactly one muted trailer plays, inside the picture, once the focus stays on a movie or series
// (DetailsBackdrop's delay); the trailer with sound is on the title's page.
// The picture reaches past the safe area to the screen's edges, under the see-through menu (the shell's Stack doesn't
// clip); the texts keep to the section.
//
// Debugging: a hero that jumps means something inside changed its height (everything here sits in fixed boxes); a
// picture that starts at the wrong place means _origin wasn't measured (it is, after each frame that built the hero);
// a trailer that never starts: no TMDB trailer for the item, or no web view (Linux never has one).

import 'dart:async';
import 'dart:math' show min;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'details_screen.dart' show DetailsBackdrop, detailsFacts;
import 'logo.dart';
import 'names.dart';
import 'programme_text.dart';

/// What the hero shows while no tile has the focus: Home's spotlight with its buttons (My list, More info, Play).
typedef TvHeroIdle = ({ItemInfo item, ItemDetails? details, Widget buttons});

/// The current time, built again every 20 s (to the minute is enough for a clock and a greeting).
class NowBuilder extends StatefulWidget {
  const NowBuilder({super.key, required this.builder});
  final Widget Function(BuildContext context, DateTime now) builder;

  @override
  State<NowBuilder> createState() => _NowBuilderState();
}

class _NowBuilderState extends State<NowBuilder> {
  DateTime _now = DateTime.now();
  late final Timer _tick = Timer.periodic(const Duration(seconds: 20), (_) {
    if (mounted) setState(() => _now = DateTime.now());
  });

  @override
  void initState() {
    super.initState();
    _tick;
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _now);
}

/// "20:15": the 24 h clock.
String clockText(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

class TvHero extends StatefulWidget {
  const TvHero({
    super.key,
    required this.session,
    required this.spot,
    this.idle,
    this.greeting,
  });
  final Session session;

  /// The focused tile's item (null: none). Focusing the idle buttons clears it, so the idle item shows again.
  final ValueNotifier<ItemInfo?> spot;
  final TvHeroIdle? idle;

  /// The title while there is neither a focused tile nor an [idle] item (Home's "Good evening").
  final String Function(DateTime now)? greeting;

  /// The hero's height inside the safe area: [TvScope.heroShare] of the screen, measured from its top edge.
  static double height(BuildContext context) =>
      MediaQuery.sizeOf(context).height * TvScope.heroShare -
      TvScope.overscan.top;

  @override
  State<TvHero> createState() => _TvHeroState();
}

class _TvHeroState extends State<TvHero> {
  Session get session => widget.session;

  /// Details (movies, series) and what runs now (channels) of the tiles the focus stayed on, so coming back shows
  /// them at once. Small: emptied when it grows past [_keep] entries.
  final _details = <String, ItemDetails?>{};
  final _now = <String, ProgrammeInfo?>{};
  static const _keep = 60;
  Timer? _linger;

  /// The hero's top left on the screen (the picture starts that far up and left): measured after each frame, first
  /// guessed as the safe area's corner.
  Offset _origin = TvScope.overscan.topLeft;

  @override
  void initState() {
    super.initState();
    widget.spot.addListener(_onSpot);
    _onSpot();
  }

  @override
  void didUpdateWidget(TvHero old) {
    super.didUpdateWidget(old);
    if (old.spot != widget.spot) {
      old.spot.removeListener(_onSpot);
      widget.spot.addListener(_onSpot);
      _onSpot();
    }
  }

  @override
  void dispose() {
    widget.spot.removeListener(_onSpot);
    _linger?.cancel();
    super.dispose();
  }

  /// The focus moved: show the item at once with what its tile knows, and after 600 ms on it ask for the rest.
  void _onSpot() {
    _linger?.cancel();
    final item = widget.spot.value;
    if (mounted) setState(() {});
    if (item == null || item.kind == ItemKind.episode) return;
    final live = item.kind == ItemKind.live;
    // Known already: details stay (a page's worth, TMDB caches them a day); what runs only until it ends.
    final secs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (live
        ? (_now[item.key]?.stop ?? 0) > secs
        : _details[item.key] != null) {
      return;
    }
    _linger = Timer(const Duration(milliseconds: 600), () async {
      final lib = session.library;
      if (lib == null) return;
      if (_details.length + _now.length > _keep) {
        _details.clear();
        _now.clear();
      }
      if (live) {
        final rows = await lib
            .nowNext(keys: [item.key])
            .catchError((Object _) => <NowNext>[]);
        _now[item.key] = rows.firstOrNull?.now;
      } else {
        _details[item.key] = await lib
            .details(key: item.key, tmdbKey: session.tmdbKey)
            .then<ItemDetails?>((d) => d)
            .catchError((Object _) => null);
      }
      if (mounted) setState(() {});
    });
  }

  /// Each build measures again after its frame; a change builds again, so a page that slides or zooms in (the
  /// route's transition) is followed until it stands still.
  void _measure(Duration _) {
    if (!mounted) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    final at = box.localToGlobal(Offset.zero);
    if ((at - _origin).distance > 0.01) setState(() => _origin = at);
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback(_measure);
    final size = MediaQuery.sizeOf(context);
    final focused = widget.spot.value;
    final idle = focused == null ? widget.idle : null;
    final item = focused ?? idle?.item;
    final details = idle?.details ?? _details[item?.key];
    final programme = _now[item?.key];
    final still = MediaQuery.disableAnimationsOf(context);
    final fade = still ? Duration.zero : const Duration(milliseconds: 400);
    final surface = Theme.of(context).colorScheme.surface;
    // The picture reaches the screen's left and right edges, and its top edge only where the hero starts the page:
    // under a search bar or an app bar it starts at the hero, or it would paint over them (the hero is painted
    // after what lies above it). It ends a little past the hero, where it fades into the page.
    final up = _origin.dy <= TvScope.overscan.top + 1 ? _origin.dy : 0.0;
    final hero = TvHero.height(context);
    Widget bleed(Widget child) => Positioned(
      left: -_origin.dx,
      top: -up,
      width: size.width,
      height: up + hero + Tokens.space * 4,
      child: IgnorePointer(child: child),
    );
    return SizedBox(
      key: const Key('tv.hero'),
      height: hero,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          bleed(
            ExcludeFocus(
              child: RepaintBoundary(
                child: AnimatedSwitcher(
                  duration: fade,
                  layoutBuilder: (current, previous) =>
                      _layout(current, previous, Alignment.center),
                  child: item == null
                      ? const SizedBox.expand()
                      : DetailsBackdrop(
                          // One per item and trailer: a new focus starts its own wait for the trailer, the same
                          // one goes on; the details arriving after the linger fade the backdrop in over the blur.
                          key: ValueKey('${item.key} ${details?.trailer}'),
                          session: session,
                          item: item,
                          details: details,
                          // Not under a page or the player.
                          active: ModalRoute.of(context)?.isCurrent ?? true,
                          fallback: _Fallback(item: item, programme: programme),
                          quiet: true,
                        ),
                ),
              ),
            ),
          ),
          // The scrims: the page's colour rises from the left (behind the texts) and from the bottom (into the rows),
          // so the texts read on any picture.
          bleed(
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    surface,
                    surface.withValues(alpha: 0.75),
                    surface.withValues(alpha: 0),
                  ],
                  stops: const [0.12, 0.42, 0.75],
                ),
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [surface.withValues(alpha: 0), surface],
                    stops: const [0.55, 1],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            right: Tokens.space * 2,
            child: NowBuilder(
              builder: (context, now) => Text(
                clockText(now),
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
          ),
          Positioned(
            left: Tokens.space * 2,
            top: Tokens.space * 3,
            bottom: Tokens.space,
            width: min(size.width * 0.5, 480),
            child: AnimatedSwitcher(
              duration: fade,
              layoutBuilder: (current, previous) =>
                  _layout(current, previous, Alignment.topLeft),
              child: KeyedSubtree(
                key: ValueKey(item?.key),
                child: _Texts(
                  item: item,
                  details: details,
                  programme: programme,
                  greeting: widget.greeting,
                  // Focusing them shows the idle item again (the focus left the rows).
                  buttons: idle == null
                      ? null
                      : Focus(
                          canRequestFocus: false,
                          skipTraversal: true,
                          onFocusChange: (on) {
                            if (on) widget.spot.value = null;
                          },
                          child: idle.buttons,
                        ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// AnimatedSwitcher's own layout minus fading copies of the item shown now: a quick Left, Right focuses an item again
/// while its last copy still fades out, and two children with one key in a Stack is an error. What fades out takes
/// neither the focus nor taps (the idle buttons would stay reachable for the fade's 400 ms). The shown child is
/// wrapped the same way with the flags off: a different wrapper would remount it as it starts to fade, restarting
/// its backdrop.
Widget _layout(
  Widget? current,
  List<Widget> previous,
  AlignmentGeometry alignment,
) {
  final fading = <Key?, Widget>{for (final w in previous) w.key: w}
    ..remove(current?.key);
  Widget wrap(Widget w, {required bool out}) => KeyedSubtree(
    key: w.key,
    child: IgnorePointer(
      ignoring: out,
      child: ExcludeFocus(excluding: out, child: w),
    ),
  );
  return Stack(
    alignment: alignment,
    fit: StackFit.expand,
    children: [
      for (final w in fading.values) wrap(w, out: true),
      if (current != null) wrap(current, out: false),
    ],
  );
}

/// The picture when TMDB has no backdrop: a channel's programme picture from the guide, else the item's poster or
/// logo blurred and faint (decoded small: no detail survives the blur, and the TV's GPU is slow), else nothing.
class _Fallback extends StatelessWidget {
  const _Fallback({required this.item, required this.programme});
  final ItemInfo item;
  final ProgrammeInfo? programme;

  @override
  Widget build(BuildContext context) {
    if (programme case final p? when hasProgrammePicture(p)) {
      return Logo(url: p.icon, size: 640, icon: Icons.tv, fill: true);
    }
    if (!item.logo.startsWith('http')) return const SizedBox.expand();
    return Opacity(
      opacity: 0.4,
      child: ImageFiltered(
        imageFilter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
        child: Logo(
          url: item.logo,
          size: Logo.blurred,
          icon: Icons.tv,
          fill: true,
        ),
      ),
    );
  }
}

/// The hero's texts, top left: a channel's name over what runs, else the title; the facts; a short synopsis; the idle
/// item's buttons at the bottom. The title sits at the top, so it never moves when the rest arrives.
class _Texts extends StatelessWidget {
  const _Texts({
    required this.item,
    required this.details,
    required this.programme,
    required this.greeting,
    required this.buttons,
  });
  final ItemInfo? item;
  final ItemDetails? details;
  final ProgrammeInfo? programme;
  final String Function(DateTime now)? greeting;
  final Widget? buttons;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final soft = Theme.of(context).colorScheme.onSurfaceVariant;
    final item = this.item;
    final title = text.headlineMedium?.copyWith(fontWeight: FontWeight.w700);
    if (item == null) {
      final greeting = this.greeting;
      if (greeting == null) return const SizedBox.shrink();
      return Align(
        alignment: Alignment.topLeft,
        child: NowBuilder(
          builder: (context, now) => Text(
            greeting(now),
            key: const Key('home.greeting'),
            style: title?.copyWith(fontWeight: FontWeight.w800),
          ),
        ),
      );
    }
    final p = programme;
    final d = details;
    final facts = p != null
        ? programmeWhen(l10n, l10n.localeName, p)
        : d != null
        ? detailsFacts(d)
        : null;
    final synopsis = p?.desc ?? d?.plot ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // A channel: its name small above what runs on it.
        if (p != null)
          Text(
            item.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.titleSmall?.copyWith(color: soft),
          ),
        Text(
          p?.title ?? item.label,
          key: const Key('tv.hero.title'),
          // One line beside the buttons, so title, facts and buttons fit the hero at a larger system text size too.
          maxLines: buttons == null ? 2 : 1,
          overflow: TextOverflow.ellipsis,
          style: title,
        ),
        const SizedBox(height: Tokens.space / 2),
        if (facts != null && facts.isNotEmpty)
          Text(
            facts,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.bodyMedium?.copyWith(color: soft),
          )
        else
          BadgeLine(item, color: soft),
        // The synopsis takes what room is left (a long title or bigger system text leaves less), cut at a line.
        Expanded(
          child: synopsis.isEmpty
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.only(top: Tokens.space),
                  child: ClipRect(
                    child: Text(
                      synopsis,
                      maxLines: buttons == null ? 3 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodyMedium,
                    ),
                  ),
                ),
        ),
        ?buttons,
      ],
    );
  }
}

/// A row on the TV (a label over its tiles): when the focus comes into it, the list scrolls it to the top of what
/// shows below the hero, as the streaming apps do, so the focused row always sits at the same place. Off the TV it is
/// only its child (revealFocus keeps the focus in view there).
class TvRowAnchor extends StatelessWidget {
  const TvRowAnchor({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!TvScope.of(context)) return child;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (on) {
        if (!on) return;
        final row = context.findRenderObject();
        final position = Scrollable.maybeOf(context)?.position;
        final focused = FocusManager.instance.primaryFocus?.context
            ?.findRenderObject();
        if (row is! RenderBox ||
            !row.attached ||
            focused == null ||
            !focused.attached ||
            position == null ||
            !position.hasContentDimensions) {
          return;
        }
        // The row's top at the list's top, but never so far that the focused tile leaves the view: a row a little
        // taller than the room under the hero shows its tiles whole, and a tall wrap of chips keeps the focused one.
        final viewport = RenderAbstractViewport.of(row);
        final bottom = viewport.getOffsetToReveal(focused, 1).offset;
        final top = viewport.getOffsetToReveal(focused, 0).offset;
        final target = viewport
            .getOffsetToReveal(row, 0)
            .offset
            .clamp(min(bottom, top), top)
            .clamp(position.minScrollExtent, position.maxScrollExtent)
            .toDouble();
        if (MediaQuery.disableAnimationsOf(context)) {
          position.jumpTo(target);
        } else {
          position.animateTo(
            target,
            duration: Tokens.motion,
            curve: Curves.easeOutCubic,
          );
        }
      },
      child: child,
    );
  }
}
