// A movie's page and a series' header (owner request: "feel like a popular streaming service"): the panel's
// backdrop (or the poster, blurred), after a moment the trailer muted in its place, then the title, a line of facts
// (year, length, rating, genre), Play and Trailer, the plot and the people. The details come from the panel when the
// page opens (Library.details, Xtream's get_vod_info / get_series_info) and may be partly or wholly empty: M3U
// sources have none, and the page then shows the title and Play only. Continue watching plays a movie directly.

import 'dart:async';
import 'dart:io';
import 'dart:math' show min;

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/logos.dart';
import '../theme.dart';
import 'browse_screen.dart' show PersonScreen;
import 'item_tile.dart' show WatchedButton;
import 'list_modes.dart' show kindIcon;
import 'logo.dart';
import 'names.dart';
import 'phone_hero.dart' show HeroTitle, PhoneHero, PhoneHeroFade;
import 'trailer.dart';

/// How long the backdrop shows before the muted trailer takes its place.
const trailerPreviewDelay = Duration(seconds: 2);

/// "1 h 52 min", or "25 min" under an hour: a length everywhere it is shown (pages, Your week).
String hoursMinutes(int secs) => secs >= 3600
    ? '${secs ~/ 3600} h ${secs % 3600 ~/ 60} min'
    : '${secs ~/ 60} min';

/// The year in a release date of any format, or null.
String? releaseYear(ItemDetails d) =>
    RegExp(r'\d{4}').firstMatch(d.release)?.group(0);

/// "2019 · 1 h 52 min · ★ 7.4 · Drama, Crime": what the panel knows, in that order.
String detailsFacts(ItemDetails d) {
  final year = releaseYear(d);
  final secs = d.durationSecs ?? 0;
  final length = secs < 60 ? null : hoursMinutes(secs);
  final rating = d.rating == null ? null : '★ ${d.rating!.toStringAsFixed(1)}';
  return [
    ?year,
    ?length,
    ?rating,
    if (d.genre.trim().isNotEmpty) d.genre.trim(),
  ].join(' · ');
}

/// The page's top: the backdrop, and the trailer over it once [trailerPreviewDelay] passed (where the app plays
/// trailers, the trailer exists, motion isn't reduced and [active]: not while another page covers this one). It
/// plays once with TrailerControls (sound, then Replay), and stops when the app goes to the background.
class DetailsBackdrop extends StatefulWidget {
  const DetailsBackdrop({
    super.key,
    required this.session,
    required this.item,
    required this.details,
    required this.active,
    required this.fallback,
    this.quiet = false,
    this.controlsTop,
  });
  final Session session;
  final ItemInfo item;
  final ItemDetails? details;
  final bool active;

  /// Always muted and without controls: a picture in the TV's hero over the rows (tv_hero.dart TvHero), where the
  /// remote moves along the tiles and couldn't reach buttons.
  final bool quiet;

  /// Top offset for [TrailerControls] (top right); null keeps them at the bottom right.
  final double? controlsTop;

  /// Shown when the panel has no backdrop (the series page's blurred poster).
  final Widget fallback;

  @override
  State<DetailsBackdrop> createState() => _DetailsBackdropState();
}

class _DetailsBackdropState extends State<DetailsBackdrop> {
  Timer? _timer;
  bool _preview = false; // the web view is there
  bool _playing = false; // YouTube said it plays: the sound toggle shows
  bool _ended = false; // it ended (or the app was hidden): the backdrop again, with Replay
  bool _refused = false;
  // A new web view per start or Replay (an ended one shows YouTube's end screen).
  int _run = 0;

  /// The sound for this run: the device's choice, but muted while a stream plays in the now-playing bar (two
  /// sounds at once); the toggle still unmutes it then. Read again at each start ([_start]): a stream may have
  /// started under the player meanwhile.
  bool _sound = false;
  bool get _soundDefault =>
      !widget.quiet &&
      widget.session.trailerSound.value &&
      widget.session.nowPlaying.value == null;

  // A trailer with sound must not go on behind the lock screen or another app; nor start there (a pending timer).
  late final _lifecycle = AppLifecycleListener(
    onHide: () {
      if (_preview || _timer?.isActive == true) {
        _timer?.cancel();
        _stop(ended: true);
      }
    },
  );

  @override
  void didUpdateWidget(DetailsBackdrop old) {
    super.didUpdateWidget(old);
    _schedule();
  }

  @override
  void initState() {
    super.initState();
    _lifecycle;
    _schedule();
  }

  void _schedule() {
    final trailer = widget.details?.trailer ?? '';
    if (!widget.active || trailer.isEmpty || _refused || !trailersInApp) {
      _timer?.cancel();
      _timer = null;
      if (_preview) _stop(ended: false);
      return;
    }
    if (_ended) return; // only Replay starts it again
    _timer ??= Timer(trailerPreviewDelay, () {
      if (mounted) _start();
    });
  }

  void _start() => setState(() {
    _sound = _soundDefault;
    _ended = false;
    _run++;
    _preview = true;
  });

  void _stop({required bool ended}) => setState(() {
    _preview = false;
    _playing = false;
    _ended = ended;
    // Covered by another page: it starts again on return.
    if (!ended) _timer = null;
  });

  /// The page's messages; a late one from a run Replay replaced (still fading out) is ignored.
  void _event(int run, String e) {
    if (!mounted || run != _run) return;
    if (e == 'playing') {
      setState(() => _playing = true);
    } else if (e == 'ended') {
      _stop(ended: true);
    } else if (e.startsWith('error')) {
      _refused = true;
      _stop(ended: false);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final backdrop = widget.details?.backdrop ?? '';
    final surface = Theme.of(context).colorScheme.surface;
    final still = MediaQuery.disableAnimationsOf(context);
    final run = _run;
    final tv = TvScope.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        if (backdrop.startsWith('http'))
          Logo(
            url: backdrop,
            size: 1280,
            icon: kindIcon(widget.item.kind),
            fill: true,
            placeholder: widget.fallback,
          )
        else
          widget.fallback,
        // Without controls of its own: a picture, so it takes no taps and no focus (TrailerControls and the
        // Trailer button do). The web view is a native view that can take focus on macOS, where a remote's
        // arrows would otherwise land on it and get stuck.
        AnimatedSwitcher(
          duration: Tokens.motion * 2,
          child: _preview && !still
              ? IgnorePointer(
                  key: ValueKey(_run),
                  child: ExcludeFocus(
                    // Narrower than 16:9 (portrait phone hero): scale to full height and crop the sides instead of
                    // showing black bars.
                    child: LayoutBuilder(
                      builder: (context, c) {
                        final view = TrailerView(
                          key: const Key('details.preview'),
                          id: widget.details!.trailer,
                          muted: true,
                          sound: _sound,
                          onEvent: (e) => _event(run, e),
                        );
                        final wide =
                            !c.maxWidth.isFinite ||
                            !c.maxHeight.isFinite ||
                            c.maxWidth >= c.maxHeight * 16 / 9;
                        if (wide) return view;
                        final width = c.maxHeight * 16 / 9;
                        return ClipRect(
                          child: OverflowBox(
                            minWidth: width,
                            maxWidth: width,
                            minHeight: c.maxHeight,
                            maxHeight: c.maxHeight,
                            child: view,
                          ),
                        );
                      },
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        // The page's colour rises from the bottom, so the title below reads on any picture.
        IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.center,
                end: Alignment.bottomCenter,
                colors: [surface.withValues(alpha: 0), surface],
              ),
            ),
          ),
        ),
        if (!widget.quiet)
          Positioned(
            // On a TV the picture fills the screen (TitlePage), so its buttons keep the overscan margin themselves.
            right: tv ? TvScope.overscan.right : Tokens.space * 2,
            top: widget.controlsTop,
            bottom: widget.controlsTop != null
                ? null
                : tv
                ? TvScope.overscan.bottom
                : Tokens.space,
            child: TrailerControls(
              playing: _preview && _playing,
              // Reduced motion shows no trailer, so nothing to replay.
              ended: _ended && !_refused && !still,
              sound: _sound,
              onSound: (on) {
                setState(() => _sound = on);
                unawaited(widget.session.setTrailerSound(on));
              },
              onReplay: _start,
            ),
          ),
      ],
    );
  }
}

/// Title, facts, the buttons ([onPlay] null: none, as on a series, whose episodes play), plot and people.
class DetailsInfo extends StatelessWidget {
  const DetailsInfo({
    super.key,
    required this.session,
    required this.item,
    required this.details,
    this.onPlay,
    this.watched = false,
    this.onWatched,
    this.playOn,
  });
  final Session session;
  final ItemInfo item;
  final ItemDetails? details;
  final VoidCallback? onPlay;

  /// Beside Play: Play on… another paired app (remote_sheet.dart PlayOnButton).
  final Widget? playOn;

  /// A movie's watched check mark (null: none, as on a series).
  final bool watched;
  final VoidCallback? onWatched;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final phone = phoneLayout(context);
    final d = details;
    final facts = d == null ? '' : detailsFacts(d);
    final trailer = d?.trailer ?? '';
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.space * 2,
        0,
        Tokens.space * 2,
        Tokens.space * 2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // On phones TitlePage draws the title, facts and badges over the hero backdrop.
          if (!phone) ...[
            Text(item.label, style: text.headlineSmall),
            // The provider's own name, small, so two versions (HEVC, 4K) stay apart; and the badges as pills.
            if (item.label != item.name) Text(item.name, style: text.bodySmall),
            if (item.badges.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: Tokens.space / 2),
                child: Wrap(
                  spacing: Tokens.space / 2,
                  children: [for (final b in item.badges) Pill(b)],
                ),
              ),
            if (facts.isNotEmpty) ...[
              const SizedBox(height: Tokens.space / 2),
              Text(facts, style: text.bodyMedium),
            ],
            const SizedBox(height: Tokens.space * 1.5),
          ],
          ButtonRow(
            children: [
              if (onPlay != null)
                FilledButton.icon(
                  key: const Key('details.play'),
                  autofocus: true, // TV: OK plays at once
                  icon: const Icon(Icons.play_arrow),
                  label: Text(l10n.detailsPlay),
                  onPressed: onPlay,
                ),
              ?playOn,
              if (trailer.isNotEmpty)
                OutlinedButton.icon(
                  key: const Key('details.trailer'),
                  icon: const Icon(Icons.movie_outlined),
                  label: Text(l10n.trailer),
                  onPressed: () => playTrailer(context, trailer),
                ),
              WatchlistButton(session: session, item: item),
              if (onWatched != null)
                WatchedButton(
                  item: item,
                  watched: watched,
                  onPressed: onWatched!,
                ),
            ],
          ),
          if (d != null && d.plot.trim().isNotEmpty) ...[
            const SizedBox(height: Tokens.space * 1.5),
            Text(d.plot.trim(), style: text.bodyLarge),
          ],
          // With TMDB the people are links to their titles (PersonScreen); the panel's names are plain text.
          if (d != null && d.people.isNotEmpty) ...[
            const SizedBox(height: Tokens.space),
            Wrap(
              spacing: Tokens.space,
              runSpacing: Tokens.space / 2,
              children: [
                for (final p in d.people)
                  ActionChip(
                    key: Key('details.person.${p.id}'),
                    label: Text(p.name),
                    tooltip: p.role.isEmpty ? null : p.role,
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            PersonScreen(session: session, person: p),
                      ),
                    ),
                  ),
              ],
            ),
          ] else
            for (final people in [d?.director ?? '', d?.cast ?? ''])
              if (people.trim().isNotEmpty) ...[
                const SizedBox(height: Tokens.space),
                Text(
                  people.trim(),
                  style: text.bodySmall,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
          // On phones the provider's own name moves to the bottom, small and muted, so two versions stay apart.
          if (phone && item.label != item.name) ...[
            const SizedBox(height: Tokens.space * 1.5),
            Text(
              item.name,
              style: text.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// My list's button (Session.watchlist) on a page and Home's spotlight: a bookmark, filled while on the list.
class WatchlistButton extends StatelessWidget {
  const WatchlistButton({super.key, required this.session, required this.item});
  final Session session;
  final ItemInfo item;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ValueListenableBuilder(
      valueListenable: session.watchlistChanged,
      builder: (context, _, _) {
        final listed = session.watchlist.contains(item.key);
        return IconButton(
          key: const Key('details.watchlist'),
          tooltip: listed ? l10n.watchlistRemove : l10n.watchlistAdd,
          isSelected: listed,
          icon: const Icon(Icons.bookmark_add_outlined),
          selectedIcon: const Icon(Icons.bookmark_added),
          onPressed: () => session.toggleWatchlist(item),
        );
      },
    );
  }
}

/// A movie's page: backdrop (with the muted trailer), details, Play.
/// A title's page washed in its poster's colour: a gradient from the poster's main colour (Material's
/// `ColorScheme.fromImageProvider`, which quantises the picture) at the top fading out by the middle, behind the page.
/// The colour comes from the cached poster file once per URL and run; until then, or without a poster, nothing shows.
/// Buttons keep the user's accent (DESIGN.md).
class PosterTint extends StatelessWidget {
  const PosterTint({super.key, required this.url, required this.child});
  final String url;
  final Widget child;

  static final Map<String, Future<Color?>> _colours = {};
  static final Future<Color?> _none = Future<Color?>.value();

  static Future<Color?> _colour(String url, Brightness brightness) async {
    final path = await logoFile(url: url);
    if (path == null) return null;
    final scheme = await ColorScheme.fromImageProvider(
      provider: ResizeImage(FileImage(File(path)), width: 64),
      brightness: brightness,
    );
    return scheme.primaryContainer;
  }

  /// Cached main colour of the poster at [url] for [context]'s brightness, shared with [PhoneHeroFade].
  static Future<Color?> colourOf(BuildContext context, String url) {
    if (!url.startsWith('http')) return _none;
    final brightness = Theme.of(context).brightness;
    return _colours.putIfAbsent(
      '$url ${brightness.name}',
      () => _colour(url, brightness).catchError((Object _) => null),
    );
  }

  @override
  Widget build(BuildContext context) {
    // On phones PhoneHeroFade already carries the poster's colour.
    if (phoneLayout(context) || !url.startsWith('http')) return child;
    return FutureBuilder<Color?>(
      future: colourOf(context, url),
      builder: (context, snap) => DecoratedBox(
        decoration: BoxDecoration(
          gradient: switch (snap.data) {
            final c? => LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.center,
              colors: [c.withValues(alpha: 0.5), c.withValues(alpha: 0)],
            ),
            null => null,
          },
        ),
        child: child,
      ),
    );
  }
}

/// A title's page (a movie's, a series'): its picture, then [head] (the title, facts, buttons and plot) and the rest
/// ([slivers]: seasons, episodes, similar titles). On phones the picture is the hero's (phone_hero.dart) with the title
/// on it, and the bar names the title once it collapsed; on desktop and tablets the picture is a collapsing app bar [expandedHeight]
/// high with the content below it. On the TV (owner decision, the streaming apps' detail page) the picture fills the
/// page behind everything and stays put, the page's colour rises from the left behind [head], which starts a third
/// down and keeps to the left 60 % (the picture shows beside it), and the rest scrolls over the picture. Before, the
/// TV showed the phone's page: a band of picture and the plot below the screen's edge.
class TitlePage extends StatelessWidget {
  const TitlePage({
    super.key,
    required this.backdrop,
    required this.expandedHeight,
    this.title,
    required this.item,
    required this.details,
    required this.head,
    this.slivers = const [],
  });
  final Widget backdrop;
  final double expandedHeight;
  final Widget? title;

  /// The phone's title block over the picture (HeroTitle) and the bar's title once collapsed.
  final ItemInfo item;
  final ItemDetails? details;
  final List<Widget> head;
  final List<Widget> slivers;

  /// Phones: 0…1 over the 60 px of collapsing that end [from] px before the bar is closed. The title on the picture
  /// is gone at 90 px, where it would run under the back arrow; the bar's own title only comes after that, so the
  /// two never show at once.
  static double _shownAbove(BuildContext context, double from) {
    final bar = context
        .dependOnInheritedWidgetOfExactType<FlexibleSpaceBarSettings>()!;
    return ((bar.currentExtent - bar.minExtent - from) / 60).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    if (phoneLayout(context)) {
      final top = MediaQuery.paddingOf(context).top;
      return CustomScrollView(
        slivers: [
          SliverAppBar(
            pinned: true,
            expandedHeight: PhoneHero.height(context) - top,
            flexibleSpace: FlexibleSpaceBar(
              expandedTitleScale: 1,
              // Pinned: the title and the fade at the picture's lower edge scroll with the page. The default parallax
              // pushed them out of the bar, and the picture ended in a hard line above the buttons.
              collapseMode: CollapseMode.pin,
              // The bar names the title as the big one on the picture fades (below), before that meets the arrow.
              title: Builder(
                builder: (context) {
                  final shown = 1 - _shownAbove(context, 10);
                  // Not built while hidden: it would lie unseen over the facts on the picture.
                  if (shown == 0) return const SizedBox.shrink();
                  return Opacity(
                    opacity: shown,
                    child: Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  );
                },
              ),
              background: Stack(
                fit: StackFit.expand,
                children: [
                  backdrop,
                  PhoneHeroFade(
                    url: item.logo,
                    topShade: top + kToolbarHeight + Tokens.space * 3,
                  ),
                  Builder(
                    builder: (context) => Opacity(
                      opacity: _shownAbove(context, 90),
                      child: Stack(
                        children: [
                          HeroTitle(item: item, details: details, badges: true),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          for (final h in head) SliverToBoxAdapter(child: h),
          ...slivers,
        ],
      );
    }
    if (!TvScope.of(context)) {
      return CustomScrollView(
        slivers: [
          SliverAppBar(
            pinned: true,
            expandedHeight: expandedHeight,
            title: title,
            flexibleSpace: FlexibleSpaceBar(background: backdrop),
          ),
          for (final h in head) SliverToBoxAdapter(child: h),
          ...slivers,
        ],
      );
    }
    final size = MediaQuery.sizeOf(context);
    final surface = Theme.of(context).colorScheme.surface;
    // The picture and its scrim reach the screen's edges, past the overscan margin the page itself keeps.
    const o = TvScope.overscan;
    Widget bleed(Widget child) => Positioned(
      left: -o.left,
      top: -o.top,
      right: -o.right,
      bottom: -o.bottom,
      child: child,
    );
    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        bleed(backdrop),
        bleed(
          IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    surface,
                    surface.withValues(alpha: 0.8),
                    surface.withValues(alpha: 0),
                  ],
                  stops: const [0.15, 0.45, 0.75],
                ),
              ),
            ),
          ),
        ),
        CustomScrollView(
          slivers: [
            // The back arrow and the name over the picture (every pushed page has one).
            SliverAppBar(
              backgroundColor: Colors.transparent,
              surfaceTintColor: Colors.transparent,
              title: title,
            ),
            SliverToBoxAdapter(child: SizedBox(height: size.height * 0.16)),
            for (final h in head)
              SliverToBoxAdapter(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: SizedBox(width: min(size.width * 0.6, 640), child: h),
                ),
              ),
            ...slivers,
          ],
        ),
      ],
    );
  }
}

class MovieScreen extends StatefulWidget {
  const MovieScreen({
    super.key,
    required this.session,
    required this.movie,
    required this.onPlay,
    this.below,
    this.playOn,
  });
  final Session session;

  /// Beside Play (DetailsInfo.playOn).
  final Widget? playOn;

  /// What follows the details (the "More like this" row, browse_screen.dart), given the details' load: TMDB's
  /// answer is cached by then.
  final Widget Function(Future<ItemDetails?> details)? below;
  final ItemInfo movie;

  /// Opens the player (the caller's route, so the player keeps its usual way in).
  final Future<void> Function() onPlay;

  @override
  State<MovieScreen> createState() => _MovieScreenState();
}

class _MovieScreenState extends State<MovieScreen> {
  Session get session => widget.session;
  // TMDB (with the user's key) fills what the panel leaves empty.
  late final Future<ItemDetails?> _details = session.library!
      .details(key: widget.movie.key, tmdbKey: session.tmdbKey)
      .then<ItemDetails?>((d) => d)
      .catchError((Object _) => null); // no details: title and Play still work
  @override
  Widget build(BuildContext context) {
    // The preview runs only while this page is on top, not under the player; ModalRoute.of rebuilds on change.
    final onTop = ModalRoute.of(context)?.isCurrent ?? true;
    return Scaffold(
      body: FutureBuilder<ItemDetails?>(
        future: _details,
        builder: (context, snap) => PosterTint(
          url: widget.movie.logo,
          child: TitlePage(
            expandedHeight: 320,
            item: widget.movie,
            details: snap.data,
            backdrop: DetailsBackdrop(
              session: session,
              item: widget.movie,
              details: snap.data,
              active: onTop,
              controlsTop: phoneLayout(context)
                  ? MediaQuery.paddingOf(context).top +
                        kToolbarHeight +
                        Tokens.space
                  : null,
              // The TV's page is all picture: its poster blurred, not a page-sized monogram.
              fallback: TvScope.of(context)
                  ? BlurredPicture(url: widget.movie.logo)
                  : Logo.item(widget.movie, size: 320, fill: true),
            ),
            head: [
              DetailsInfo(
                session: session,
                item: widget.movie,
                details: snap.data,
                onPlay: widget.onPlay,
                playOn: widget.playOn,
                watched: session.watched.contains(widget.movie.key),
                onWatched: () =>
                    setState(() => session.toggleWatched(widget.movie)),
              ),
            ],
            slivers: [
              if (widget.below case final below?)
                SliverToBoxAdapter(child: below(_details)),
            ],
          ),
        ),
      ),
    );
  }
}
