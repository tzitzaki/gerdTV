// Home, the first section with a provider (docs/DESIGN.md, form factors; SPEC "Home"): a greeting with the time, then
// rows: Continue watching, My list, Favourite channels (with what's on), Recently watched channels, Films on now, Sport on
// now, Tonight at 20:15 (before then; a tile opens the programme), Trending this week (TMDB, with a key), Favourite
// movies and series. The on-now rows
// come from the guide (epg::on_at in the core): without a guide, or one without categories, they stay away. First, on
// every form factor (owner decision: a hub everywhere), Jump in: TV, the guide, Movies and Series in their section
// colours (after Search everything, search_all_screen.dart), Surprise me and, with a TMDB key, Discover (discover_screen.dart); last, Recently added (the newest movies and series), so Home is never just a sentence. In
// the TV layout also the focused item big over a blurred picture of it (touch and the mouse focus nothing); on phones
// the spotlight is a full-bleed picture behind the status bar with the logo and greeting on it (phone_hero.dart).
// Rows that would be empty don't show; with no personal row at all, a hint says how favourites get here. Down moves from row
// to row, Left/Right along a row (the focused tile is scrolled into view, revealFocus in main.dart), OK opens or
// plays, holding OK or the menu key opens a channel's menu or toggles a movie's or series' favourite (LongOk).
//
// Debugging: a load failure shows EmptyState with Retry (TMDB rows swallow their own errors and stay empty);
// the backdrop not following the focus means a tile without the _Spot wrapper.

import 'dart:async';
import 'dart:math' show min;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;

import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../main.dart' show revealFocus;
import '../refresh.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/mediathek.dart' show MtKept, MtList;
import '../theme.dart';
import 'app_logo.dart';
import 'browse_screen.dart' show openItem, surpriseMe, tmdbLanguage;
import 'downloads_screen.dart';
import 'pick_sheet.dart' show showPickSheet;
import 'discover_screen.dart';
import 'mediathek_show.dart' show keptCard;
import 'multiview_screen.dart' show MultiviewScreen;
import 'search_all_screen.dart';
import 'settings_screen.dart' show YourWeek;
import 'sport_screen.dart' show SportScreen, sportDays;
import 'details_screen.dart'
    show DetailsBackdrop, WatchlistButton, detailsFacts;
import 'programme_sheet.dart' show showProgrammeSheet;
import 'group_menus.dart';
import 'list_modes.dart';
import 'logo.dart';
import 'now_playing_bar.dart';
import 'phone_hero.dart';
import 'remote_sheet.dart';
import 'section_search.dart' show sectionKinds, SearchSection;
import 'tv_hero.dart';
import 'update_hint.dart';
import 'names.dart';
import 'premiumize_library.dart' show CloudCard, CloudEntry, cloudResume;

/// A Jump in tile: a section to go to, in its colours.
typedef HomeJump = ({
  IconData icon,
  String label,
  Key key,
  Section section,
  VoidCallback onTap,
});

/// "Good evening": by the hour (morning 5–11, afternoon 12–17, evening 18–22, else night).
String greeting(AppLocalizations l10n, int hour) => switch (hour) {
  >= 5 && < 12 => l10n.homeMorning,
  >= 12 && < 18 => l10n.homeAfternoon,
  >= 18 && < 23 => l10n.homeEvening,
  _ => l10n.homeNight,
};

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.session, required this.jumps});
  final Session session;
  final List<HomeJump> jumps;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

/// The rows' contents, loaded together (one rebuild when they arrive).
typedef _Rows = ({
  List<ResumeItem> resume,
  List<ItemInfo> watchlist,
  List<ItemInfo> channels,
  List<ItemInfo> recent,
  List<ItemInfo> titles,
  Map<String, NowNext> nowNext,
  List<OnNow> films,
  List<OnNow> sport,
  List<OnNow> tonight,
  List<OnNow> missed,
  List<ItemInfo> added,
  List<ItemInfo> newEpisodes,

  /// The Mediathek's started titles and those on My list.
  List<MtKept> mtStarted,
  List<MtKept> mtListed,
});

/// Home's TMDB rows (with the user's key): trending in the catalogue, "Because you watched" and the next air dates
/// of followed series.
typedef _TmdbRows = ({
  List<ItemInfo> trending,
  BecauseRow? because,
  List<ComingUp> coming,
});

/// The evening's start in German TV (the main programmes begin at 20:15), today in local time.
DateTime tonight(DateTime now) =>
    DateTime(now.year, now.month, now.day, 20, 15);

class _HomeScreenState extends State<HomeScreen> {
  Session get session => widget.session;

  /// The focused tile's item: its name and picture fill the top.
  final _spot = ValueNotifier<ItemInfo?>(null);

  /// Favourites, My list and Sport follows reload all rows; playing something only its own ([_reloadPlayback]).
  late final _changes = Listenable.merge([
    session.favouritesChanged,
    session.watchlistChanged,
    session.followedChanged,
  ]);
  late final _played = Listenable.merge([
    session.progressChanged,
    session.recentsChanged,
    session.watchedChanged, // a finished episode gives way to the next
  ]);
  late Future<_Rows> _rows = _load();

  /// The TMDB rows: apart from the others, so a slow TMDB never holds them back; asked again after a sync (TMDB's
  /// answers are cached a day). Each failure only empties its own row.
  late Future<_TmdbRows> _tmdb = _loadTmdb();
  Future<_TmdbRows> _loadTmdb() async {
    final (lib, language) = (session.library!, tmdbLanguage(context));
    final key = await session.tmdbKeyRead();
    if (key == null) {
      return (trending: <ItemInfo>[], because: null, coming: <ComingUp>[]);
    }
    final (trending, because, coming) = await (
      lib
          .trending(tmdbKey: key, language: language, limit: 20)
          .catchError((Object _) => <ItemInfo>[]),
      lib.because(tmdbKey: key, limit: 20).catchError((Object _) => null),
      lib.comingUp(tmdbKey: key).catchError((Object _) => <ComingUp>[]),
    ).wait;
    // Only what still lies ahead (TMDB's next episode can be yesterday's until its cache day ends).
    final today = DateUtils.dateOnly(DateTime.now());
    return (
      trending: trending,
      because: because,
      coming: [
        for (final c in coming)
          if (!(DateTime.tryParse(c.airDate)?.isBefore(today) ?? true)) c,
      ],
    );
  }

  /// Your matches and the cloud's started files ask the network (up to 5 s each): they join when they arrive, and the
  /// rows from the database never wait for them. A reload shows the last ones until the new ones are there.
  List<OnNow> _followed = const [];
  List<CloudEntry> _cloud = const [];
  Library? _networkOf;
  int _followedAsk = 0; // a slow older answer must not replace a newer one
  int _cloudAsk = 0;

  /// Not interested: TMDB's rows leave the title out too (their answers are cached, so this asks only the core).
  void _onNotInterested() {
    if (session.library == null) return;
    setState(() {
      _tmdb = _loadTmdb();
    });
  }

  void _loadNetwork() {
    final lib = session.library!;
    if (!identical(lib, _networkOf)) {
      _networkOf = lib;
      _followed = const [];
      _cloud = const [];
    }
    unawaited(_loadFollowed(lib));
    unawaited(_loadCloud(lib));
  }

  Future<void> _loadFollowed(Library lib) async {
    final ask = ++_followedAsk;
    final rows = await _followedSport(
      lib,
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    if (!mounted || ask != _followedAsk) return;
    if (rows.isEmpty && _followed.isEmpty) return;
    _keepFocusInView();
    setState(() => _followed = rows);
  }

  Future<void> _loadCloud(Library lib) async {
    final ask = ++_cloudAsk;
    final rows = await _cloudResume(lib);
    if (!mounted || ask != _cloudAsk) return;
    if (rows.isEmpty && _cloud.isEmpty) return;
    _keepFocusInView();
    setState(() => _cloud = rows);
  }

  /// The catalogue or guide changed (a sync, a guide refresh, another profile): the rows, the on-now ones above all,
  /// load again.
  late int _generation; // set in initState: a lazy initialiser would first run in _onSession, after the change
  late int _guide;
  void _onSession() {
    if (session.library == null) return;
    if (session.generation != _generation) {
      _generation = session.generation;
      _guide = session.guideGeneration;
      _reload();
      _tmdb = _loadTmdb();
    } else if (session.guideGeneration != _guide) {
      _guide = session.guideGeneration;
      _reload();
    }
  }

  /// Every minute: the progress bars move on, and once a programme shown as running has ended (or the next one began,
  /// or Tonight's evening did) the rows load again. Only then: a load asks the core a dozen things.
  VisibleTicker? _tick;
  Future<void> _onMinute() async {
    final rows = await _rows.then<_Rows?>(
      (r) => r,
      onError: (Object _) => null,
    );
    if (!mounted || rows == null || session.library == null) return;
    _outdated(rows, DateTime.now()) ? _reload() : setState(() {});
  }

  bool _outdated(_Rows r, DateTime now) {
    final t = now.millisecondsSinceEpoch ~/ 1000;
    return [
          ...r.films,
          ...r.sport,
          ..._followed,
        ].any((o) => o.programme.stop <= t) ||
        r.nowNext.values.any(
          (n) =>
              (n.now?.stop ?? t + 1) <= t ||
              n.now == null && (n.next?.start ?? t + 1) <= t,
        ) ||
        r.tonight.isNotEmpty && !now.isBefore(tonight(now));
  }

  // A block, not an arrow: setState must not get the Future back (an assertion when favourites or playback changed).
  void _reload() {
    setState(() {
      _rows = _load();
    });
    _loadNetwork();
    // After this frame, so after the FutureBuilder took the new rows on: it hears of them first, and the frame that
    // shows them is the next one.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(
        _rows.then((_) => _keepFocusInView(), onError: (Object _) {}),
      ),
    );
  }

  /// A row that came above the focused tile (a remote's, a keyboard's) pushes it out of view: the list follows it,
  /// unless it was scrolled away from already (with the mouse or a finger). Called before the frame with the new rows.
  void _keepFocusInView() {
    final node = FocusManager.instance.primaryFocus;
    final tile = node?.context;
    if (!mounted ||
        tile == null ||
        tile.findAncestorStateOfType<_HomeScreenState>() != this) {
      return;
    }
    final list = Scrollable.maybeOf(tile, axis: Axis.vertical)?.context;
    final box = list?.findRenderObject();
    if (box is! RenderBox ||
        !(box.localToGlobal(Offset.zero) & box.size).overlaps(node!.rect)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && node.hasPrimaryFocus) revealFocus(node);
    });
  }

  /// Starting or stopping a stream: Jump in's Now playing tile comes or goes.
  void _onNowPlaying() {
    if (mounted) setState(() {});
  }

  /// What was played is written: only the rows that show it (Continue watching, the cloud's, Recently watched) are
  /// read again, not all of Home's.
  void _reloadPlayback() {
    if (session.library case final lib?) unawaited(_loadCloud(lib));
    final current = _rows;
    setState(() {
      // A failed read keeps the rows shown; after a failed first load everything is asked again.
      _rows = current.then(
        (prev) => _refreshPlayback(prev).catchError((Object _) => prev),
        onError: (Object _) => _load(),
      );
    });
  }

  Future<_Rows> _refreshPlayback(_Rows prev) async {
    if (!mounted || session.library == null) return prev;
    final lib = session.library!;
    final (resume, recent, newEpisodes, mtStarted) = await (
      lib.continueWatching(
        kinds: const [ItemKind.movie, ItemKind.episode],
        limit: 20,
      ),
      lib.recentChannels(limit: 20),
      lib.newEpisodes(limit: 20), // a finished one leaves
      lib.mtKept(list: MtList.started),
    ).wait;
    // Ask now/next only for newly recent channels not already in the map.
    final missing = [
      for (final c in recent)
        if (!prev.nowNext.containsKey(c.key)) c.key,
    ];
    final extra = missing.isEmpty
        ? const <NowNext>[]
        : await lib.nowNext(keys: missing);
    return (
      resume: resume,
      watchlist: prev.watchlist,
      channels: prev.channels,
      recent: recent,
      titles: prev.titles,
      nowNext: missing.isEmpty
          ? prev.nowNext
          : {
              ...prev.nowNext,
              for (var i = 0; i < missing.length; i++) missing[i]: extra[i],
            },
      films: prev.films,
      sport: prev.sport,
      tonight: prev.tonight,
      missed: prev.missed,
      added: prev.added,
      newEpisodes: _notContinued(newEpisodes, resume),
      mtStarted: mtStarted,
      mtListed: prev.mtListed,
    );
  }

  /// New episodes without the series that stand in Continue watching already: one tile per series.
  static List<ItemInfo> _notContinued(
    List<ItemInfo> episodes,
    List<ResumeItem> resume,
  ) {
    final series = {
      for (final r in resume)
        if (r.item.kind == ItemKind.episode) r.item.category,
    };
    return [
      for (final e in episodes)
        if (!series.contains(e.category)) e,
    ];
  }

  @override
  void initState() {
    super.initState();
    _generation = session.generation;
    _guide = session.guideGeneration;
    _loadNetwork();
    _tick = VisibleTicker(
      const Duration(minutes: 1),
      () => unawaited(_onMinute()),
    );
    _changes.addListener(_reload);
    session.online.offline.addListener(_onOffline);
    session.notInterestedChanged.addListener(_onNotInterested);
    session.nowPlaying.addListener(_onNowPlaying);
    _played.addListener(_reloadPlayback);
    session.addListener(_onSession);
  }

  @override
  void dispose() {
    _changes.removeListener(_reload);
    session.online.offline.removeListener(_onOffline);
    session.notInterestedChanged.removeListener(_onNotInterested);
    session.nowPlaying.removeListener(_onNowPlaying);
    _played.removeListener(_reloadPlayback);
    session.removeListener(_onSession);
    _tick?.cancel();
    _spot.dispose();
    super.dispose();
  }

  Future<_Rows> _load() async {
    final lib = session.library!;
    final sort =
        lib.setting(key: sortSetting(ItemKind.live, groups: false)) ??
        ListSort.provider.value;
    final now = DateTime.now();
    final evening = tonight(now);
    int secs(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
    final results = await Future.wait([
      lib.continueWatching(
        kinds: const [ItemKind.movie, ItemKind.episode],
        limit: 20,
      ),
      lib.favourites(kinds: sectionKinds(SearchSection.live), sort: sort),
      lib.recentChannels(limit: 20),
      lib.favourites(
        kinds: const [ItemKind.movie, ItemKind.series],
        sort: ListSort.provider.value,
      ),
      lib.onNow(at: secs(now), genre: ProgrammeGenre.film, limit: 20),
      lib.onNow(at: secs(now), genre: ProgrammeGenre.sport, limit: 20),
      // After 20:15 the row would show what started hours ago: gone until tomorrow.
      if (now.isBefore(evening))
        lib.onNow(at: secs(evening), limit: 20)
      else
        Future.value(const <OnNow>[]),
      lib.recentlyAdded(kind: ItemKind.movie, limit: 10),
      lib.recentlyAdded(kind: ItemKind.series, limit: 10),
      lib.watchlist(
        kinds: const [ItemKind.movie, ItemKind.series],
        sort: ListSort.provider.value,
      ),
      lib.missed(limit: 20),
      lib.newEpisodes(limit: 20),
      lib.mtKept(list: MtList.started),
      lib.mtKept(list: MtList.watchlist),
    ]);
    final channels = results[1] as List<ItemInfo>;
    final recent = results[2] as List<ItemInfo>;
    final keys = {
      for (final c in [...channels, ...recent]) c.key,
    }.toList();
    final rows = keys.isEmpty
        ? const <NowNext>[]
        : await lib.nowNext(keys: keys);
    return (
      resume: results[0] as List<ResumeItem>,
      watchlist: results[9] as List<ItemInfo>,
      channels: channels,
      recent: recent,
      titles: results[3] as List<ItemInfo>,
      nowNext: {for (var i = 0; i < keys.length; i++) keys[i]: rows[i]},
      films: results[4] as List<OnNow>,
      sport: results[5] as List<OnNow>,
      tonight: results[6] as List<OnNow>,
      missed: results[10] as List<OnNow>,
      added: [...results[7] as List<ItemInfo>, ...results[8] as List<ItemInfo>],
      newEpisodes: _notContinued(
        results[11] as List<ItemInfo>,
        results[0] as List<ResumeItem>,
      ),
      mtStarted: results[12] as List<MtKept>,
      mtListed: results[13] as List<MtKept>,
    );
  }

  /// Followed sport events in the next [sportDays] days that have a channel (first of `channels`, else `maybe`):
  /// skipped when nothing is followed (no fixture network fetch), and a failure or a slow network empties only this
  /// row.
  Future<List<OnNow>> _followedSport(Library lib, int nowSecs) async {
    if (lib.followed().isEmpty) return const [];
    await session.keysRead;
    try {
      // At most 5 s: the fixture lists come from the network (cached 6 h). A slow answer still fills the cache, so the
      // next reload shows the row.
      final events = await lib
          .sport(footballData: session.footballDataToken, days: sportDays)
          .timeout(const Duration(seconds: 5));
      // One tile per programme on a channel: league follows put several fixtures on one conference programme.
      final seen = <String>{};
      return [
        for (final e in events)
          if (e.followed && e.stop > nowSecs)
            if (e.channels.firstOrNull ?? e.maybe.firstOrNull case final o?)
              if (seen.add('${o.channel.key} ${o.programme.start}'))
                OnNow(programme: o.programme, channel: o.channel),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Started Premiumize files for Continue watching (after the provider's): the cloud's list is asked only when one
  /// was started (one listall, shared with the Premiumize page); a cloud that can't answer within 5 s is left out,
  /// so it never holds up Home's other rows.
  Future<List<CloudEntry>> _cloudResume(Library lib) async {
    await session.keysRead;
    if (session.premiumizeToken == null || lib.pmResume().isEmpty) {
      return const [];
    }
    try {
      final cloud = await session.cloudLibrary().timeout(
        const Duration(seconds: 5),
      );
      return cloudResume(session, cloud);
    } catch (_) {
      return const [];
    }
  }

  /// The Downloads tile changes its place.
  void _onOffline() => setState(() {});

  Future<void> _surprise() => showPickSheet(context, session);

  Widget _downloadsTile(BuildContext context, AppLocalizations l10n) =>
      _JumpTile((
        icon: Icons.download_outlined,
        label: l10n.downloads,
        key: const Key('home.downloads'),
        section: Section.home,
        onTap: () => openDownloads(context, session),
      ));

  /// Jump in: big tiles to the sections and Home's pages. Smaller off the TV: a phone shows two tiles and a half, so
  /// the row reads as swipeable; on the TV slimmer than a poster row, so the hero and a row of posters still show.
  Widget _jumps(
    BuildContext context,
    AppLocalizations l10n,
    bool tv,
  ) => SizedBox(
    height: tv ? 112 : 96,
    child: ListView(
      key: const Key('home.jumps'),
      scrollDirection: Axis.horizontal,
      padding: spotRowPadding,
      children: [
        // Offline: what still plays comes first.
        if (session.online.offline.value) _downloadsTile(context, l10n),
        // The running stream first: OK goes back to it (rebuilt on nowPlaying, _changes).
        if (session.nowPlaying.value case final playing?)
          _JumpTile((
            icon: Icons.play_circle_filled,
            label: '${l10n.navNowPlaying}: ${playing.label}',
            key: const Key('home.jump.playing'),
            section: Section.home,
            onTap: () => reopenPlayer(session),
          )),
        // One field across channels, the guide, movies, series, people and the cloud.
        _JumpTile((
          icon: Icons.search,
          label: l10n.navSearch, // one word: the full name didn't fit the tile
          key: const Key('home.search'),
          section: Section.home,
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => SearchAllScreen(session: session),
            ),
          ),
        )),
        for (final j in widget.jumps) _JumpTile(j),
        if (!session.online.offline.value) _downloadsTile(context, l10n),
        // Pick a movie or series by mood and time.
        _JumpTile((
          icon: Icons.casino_outlined,
          label: l10n.pickTitle,
          key: const Key('home.surprise'),
          section: Section.home,
          onTap: _surprise,
        )),
        // A channel with something on right now, a favourite first (core db.rs surprise).
        _JumpTile((
          icon: Icons.shuffle,
          label: l10n.surpriseChannel,
          key: const Key('home.surpriseChannel'),
          section: Section.home,
          onTap: () => surpriseMe(context, session, ItemKind.live),
        )),
        // TMDB's trending and popular titles beyond the catalogue (only with a TMDB key).
        if (session.tmdbKey != null)
          _JumpTile((
            icon: Icons.explore_outlined,
            label: l10n.discover,
            key: const Key('home.discover'),
            section: Section.home,
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => DiscoverScreen(session: session),
              ),
            ),
          )),
        // Four free channels at once (one plays, the others show what runs).
        _JumpTile((
          icon: Icons.grid_view,
          label: l10n.multiview,
          key: const Key('home.multiview'),
          section: Section.home,
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => MultiviewScreen(session: session),
            ),
          ),
        )),
        // Your week: watch time, the channels and titles watched most, and Remove from history.
        _JumpTile((
          icon: Icons.insights_outlined,
          label: l10n.yourWeek,
          key: const Key('home.week'),
          section: Section.home,
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (context) => Scaffold(
                appBar: AppBar(title: Text(l10n.yourWeek)),
                body: SingleChildScrollView(
                  child: YourWeek(
                    library: session.library!,
                    onForgot: session.forgotWatched,
                  ),
                ),
              ),
            ),
          ),
        )),
        // Sport now and in the next days on the profile's channels, with the free fixture lists.
        _JumpTile((
          icon: Icons.sports_soccer,
          label: l10n.sport,
          key: const Key('home.sport.page'),
          section: Section.home,
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => SportScreen(session: session),
            ),
          ),
        )),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    // The rows stay while they reload (FutureBuilder keeps the last data), so the focus stays on its tile.
    return FutureBuilder<_Rows>(
      future: _rows,
      builder: (context, snap) {
        final rows = snap.data;
        final tv = TvScope.of(context);
        final phone = phoneLayout(context);
        final padding = MediaQuery.paddingOf(context);
        // Off the TV a banner under the greeting; on the TV the hero over the rows (TvHero), whose buttons the remote
        // reaches with Up. It picks again after a sync itself (_SpotlightState._onSession), keeping its card meanwhile.
        final spotlight = Spotlight(session: session, spot: tv ? _spot : null);
        // On phones the greeting sits over the hero's top under the status bar and scrolls away with it; without a
        // spotlight candidate, the Stack shrinks to the greeting row so it stands alone under the status bar.
        final phoneGreeting = phone
            ? Padding(
                padding: EdgeInsets.fromLTRB(
                  Tokens.space * 2,
                  padding.top,
                  Tokens.space * 2,
                  0,
                ),
                child: SizedBox(
                  height: phoneBarHeight(context),
                  child: Row(
                    children: [
                      ListenableBuilder(
                        listenable: session,
                        builder: (context, _) => AppLogoMark(
                          key: const Key('home.logo'),
                          logo: session.logo,
                          size: 32,
                        ),
                      ),
                      const SizedBox(width: Tokens.space * 1.5),
                      Expanded(
                        child: NowBuilder(
                          // One line, smaller when a large system text leaves no room: the trailer's buttons
                          // start right below this row.
                          builder: (context, now) => FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: AlignmentDirectional.centerStart,
                            child: Text(
                              greeting(l10n, now.hour),
                              key: const Key('home.greeting'),
                              style: Theme.of(context).textTheme.headlineSmall
                                  ?.copyWith(fontWeight: FontWeight.w800),
                            ),
                          ),
                        ),
                      ),
                      RemoteButton(session: widget.session),
                      // Phones have Settings here, not in their bar (owner decision). A sync runs round it as a ring:
                      // the sections' line would cut across the hero's picture.
                      Stack(
                        children: [
                          SettingsButton(
                            key: const Key('home.settings'),
                            session: session,
                            glass: true,
                          ),
                          Positioned.fill(
                            child: IgnorePointer(
                              child: Watch(
                                listenable: session,
                                value: () => session.syncing,
                                builder: (context, syncing) => syncing
                                    ? const CircularProgressIndicator(
                                        key: Key('home.syncing'),
                                        strokeWidth: 2,
                                      )
                                    : const SizedBox.shrink(),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              )
            : null;
        final children = <Widget>[
          if (phone)
            Stack(
              clipBehavior: Clip.none,
              children: [spotlight, phoneGreeting!],
            )
          else if (!tv) ...[
            SpotHeader(
              spot: _spot,
              name: false, // touch and the mouse focus nothing to name
              // The phone as remote (the TV is what it steers): in the greeting's row, as Home has no search bar.
              trailing: RemoteButton(session: widget.session),
            ),
            spotlight,
          ],
          // Jump in's tiles aren't titles: on the TV the hero shows the spotlight again while one has the focus.
          Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onFocusChange: (on) {
              if (on && tv) _spot.value = null;
            },
            child: TvRowAnchor(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  RowLabel(l10n.homeJumpIn),
                  _jumps(context, l10n, tv),
                ],
              ),
            ),
          ),
        ];
        if (snap.hasError) {
          children.add(
            EmptyState(
              l10n.syncFailed('${snap.error}'),
              icon: Icons.cloud_off,
              action: (l10n.retry, _reload),
            ),
          );
        } else if (rows == null) {
          for (var i = 0; i < 6; i++) {
            children.add(const SkeletonRow());
          }
        } else {
          if (rows.resume.isNotEmpty ||
              _cloud.isNotEmpty ||
              rows.mtStarted.isNotEmpty) {
            children.add(
              spotRow(label: RowLabel(l10n.continueWatching), poster: true, [
                for (final r in rows.resume)
                  spotCard(
                    context,
                    session,
                    _spot,
                    r.item,
                    poster: true,
                    page: false,
                    continued: r,
                  ),
                for (final e in _cloud)
                  CloudCard(
                    brief: true,
                    session: session,
                    spot: _spot,
                    entry: e,
                    onPlayed: _reloadPlayback,
                  ),
                for (final k in rows.mtStarted)
                  keptCard(context, session, _spot, k.tile, play: true),
              ]),
            );
          }
          // New episodes of the series the user follows (arrived since they last watched one).
          if (rows.newEpisodes.isNotEmpty) {
            children.add(
              spotRow(
                label: RowLabel(
                  l10n.homeNewEpisodes,
                  key: const Key('home.newEpisodes'),
                ),
                poster: true,
                [
                  for (final e in rows.newEpisodes)
                    spotCard(
                      context,
                      session,
                      _spot,
                      e,
                      poster: true,
                      page: false,
                    ),
                ],
              ),
            );
          }
          // My list: what the user saved to watch later, right after what they're in the middle of.
          if (rows.watchlist.isNotEmpty || rows.mtListed.isNotEmpty) {
            children.add(
              spotRow(
                label: RowLabel(l10n.watchlist, key: const Key('home.mylist')),
                poster: true,
                [
                  for (final t in rows.watchlist)
                    spotCard(context, session, _spot, t, poster: true),
                  for (final k in rows.mtListed)
                    keptCard(context, session, _spot, k.tile),
                ],
              ),
            );
          }
          for (final (label, list) in [
            (l10n.homeFavouriteChannels, rows.channels),
            (l10n.homeRecent, rows.recent),
          ]) {
            if (list.isEmpty) continue;
            children.add(
              spotRow(label: RowLabel(label), poster: false, [
                for (final c in list)
                  spotCard(
                    context,
                    session,
                    _spot,
                    c,
                    channels: list,
                    nowNext: rows.nowNext[c.key],
                  ),
              ]),
            );
          }
          // Films and sport play at a tap; tonight's and missed tiles open the programme (a reminder, a recording or the
          // archive from there); a followed match (later: null) plays while its programme runs, else opens the
          // programme, judged at the tap (Home may stay open across a kick-off).
          for (final (label, list, key, later) in [
            (l10n.homeFilmsOnNow, rows.films, 'home.films', false),
            (l10n.homeYourMatches, _followed, 'home.followed', null),
            (l10n.homeSportOnNow, rows.sport, 'home.sport', false),
            (l10n.homeTonight, rows.tonight, 'home.tonight', true),
            // Films of the last week the channels' archive still plays: the sheet's Watch plays from there.
            (l10n.homeMissed, rows.missed, 'home.missed', true),
          ]) {
            if (list.isEmpty) continue;
            // Once per channel: several followed matches may share one, and zapping steps to the next channel.
            final channels = {for (final o in list) o.channel.key: o.channel}
                .values
                .toList();
            children.add(
              spotRow(label: RowLabel(label, key: Key(key)), poster: false, [
                for (final o in list)
                  spotCard(
                    context,
                    session,
                    _spot,
                    o.channel,
                    channels: channels,
                    nowNext: NowNext(now: o.programme),
                    onTap: () {
                      final n = DateTime.now().millisecondsSinceEpoch ~/ 1000;
                      final running =
                          o.programme.start <= n && n < o.programme.stop;
                      if (!(later ?? !running)) {
                        return openItem(
                          context,
                          session,
                          o.channel,
                          channels: channels,
                        );
                      }
                      showProgrammeSheet(
                        context,
                        session,
                        o.programme,
                        o.channel,
                        channels: channels,
                      );
                    },
                  ),
              ]),
            );
          }
          // TMDB's rows: what everyone watches this week, more like the last finished title, and air dates ahead.
          children.add(
            FutureBuilder<_TmdbRows>(
              key: const Key('home.tmdb'), // keeps its place among the rows
              future: _tmdb,
              builder: (context, snap) {
                final t = snap.data;
                if (t == null) return const SizedBox.shrink();
                final locale = Localizations.localeOf(context).toString();
                Widget row(String label, String key, List<Widget> cards) =>
                    spotRow(
                      label: RowLabel(label, key: Key(key)),
                      poster: true,
                      cards,
                    );
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (t.because case final b? when b.items.isNotEmpty)
                      row(l10n.homeBecause(b.title.name), 'home.because', [
                        for (final i in b.items)
                          spotCard(context, session, _spot, i, poster: true),
                      ]),
                    if (t.trending.isNotEmpty)
                      row(l10n.homeTrending, 'home.trending', [
                        for (final i in t.trending)
                          spotCard(context, session, _spot, i, poster: true),
                      ]),
                    if (t.coming.isNotEmpty)
                      row(l10n.homeComingUp, 'home.comingUp', [
                        for (final c in t.coming)
                          spotCard(
                            context,
                            session,
                            _spot,
                            c.item,
                            poster: true,
                            caption:
                                'S${c.season} E${c.number} · ${DateFormat.MMMEd(locale).format(DateTime.parse(c.airDate))}',
                          ),
                      ]),
                  ],
                );
              },
            ),
          );
          if (rows.titles.isNotEmpty) {
            children.add(
              spotRow(label: RowLabel(l10n.homeFavouriteTitles), poster: true, [
                for (final t in rows.titles)
                  spotCard(context, session, _spot, t, poster: true),
              ]),
            );
          }
          if (rows.added.isNotEmpty) {
            children.add(
              spotRow(
                label: RowLabel(l10n.sortAdded, key: const Key('home.added')),
                poster: true,
                [
                  for (final t in rows.added)
                    spotCard(context, session, _spot, t, poster: true),
                ],
              ),
            );
          }
          if (rows.resume.isEmpty &&
              _cloud.isEmpty &&
              rows.mtStarted.isEmpty &&
              rows.mtListed.isEmpty &&
              rows.watchlist.isEmpty &&
              rows.channels.isEmpty &&
              rows.recent.isEmpty &&
              rows.films.isEmpty &&
              _followed.isEmpty &&
              rows.sport.isEmpty &&
              rows.tonight.isEmpty &&
              rows.missed.isEmpty &&
              rows.titles.isEmpty) {
            children.add(
              Padding(
                padding: const EdgeInsets.all(Tokens.space * 3),
                child: Text(
                  l10n.homeEmpty,
                  key: const Key('home.empty'),
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            );
          }
        }
        // No poster Heroes here: one title stands in several rows (Trending, Recently added), and two Heroes with
        // one tag in a route are an error.
        final list = HeroMode(
          enabled: false,
          child: ListView(
            key: const Key('home'),
            padding: EdgeInsets.only(
              bottom: Tokens.space * 4 + (phone ? padding.bottom : 0),
            ),
            children: children,
          ),
        );
        // The TV: the hero stays put at the top and the rows scroll under it (the focused one to the top).
        if (tv) {
          return Column(
            children: [
              spotlight,
              Expanded(child: list),
            ],
          );
        }
        if (phone) {
          return HeroScaffold(
            bar: const SizedBox.shrink(),
            barHeight: padding.top,
            child: list,
          );
        }
        return list;
      },
    );
  }
}

/// Room around a row's tiles for the focused one's lift (up to 8 % larger) and edge, so nothing of it is cut off.
const spotRowPadding = EdgeInsets.symmetric(
  horizontal: Tokens.space * 2,
  vertical: Tokens.space * 2,
);

/// A row of tiles (posters or channel cards) under its [label], walked with Left/Right, swiped, or dragged with the
/// mouse ([_DragRow]). On the TV the posters are smaller (TvScope.posterWidth: a row fits under the hero) and the row
/// scrolls to the top of the list when the focus comes into it (TvRowAnchor).
/// The row and its tiles have keys (the label's text, the item's), so a reload that adds or removes a row or a tile
/// moves the others instead of building them anew: the remote's focus stays on its tile.
/// [tile]: another tile's size (the Mediathek's 16:9 ones).
Widget spotRow(
  List<Widget> cards, {
  required bool poster,
  Widget? label,
  Size? tile,
}) => Builder(
  key: label is RowLabel ? ValueKey('row.${label.text}') : null,
  builder: (context) {
    // One channel can stand in a row twice (two of its programmes): only its first tile has the key.
    final seen = <Key>{};
    final tv = TvScope.of(context);
    final width =
        tile?.width ?? (poster ? (tv ? TvScope.posterWidth : 140.0) : 168.0);
    // The cards' own 4 px margin counts on phones, so the tiles start where their heading does. Elsewhere it stays
    // room for the focused tile's lift.
    final padding = phoneLayout(context)
        ? spotRowPadding.copyWith(left: Tokens.space * 1.5)
        : spotRowPadding;
    final row = SizedBox(
      // A 2:3 poster (on the TV) or the card's own height, plus the padding for the lift.
      height: tile != null
          ? tile.height + 32
          : poster
          ? (tv ? width * 1.5 + 32 : 252)
          : 212,
      child: ScrollConfiguration(
        behavior: const _DragRow(),
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: padding,
          children: [
            for (final c in cards)
              Padding(
                // Around the tile's key, not the key itself: two widgets would answer to it.
                key: switch (c.key) {
                  final k? when seen.add(k) => ValueKey(k),
                  _ => null,
                },
                padding: const EdgeInsets.only(right: Tokens.space * 1.5),
                child: SizedBox(width: width, child: c),
              ),
          ],
        ),
      ),
    );
    if (label == null) return row;
    return TvRowAnchor(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [label, row],
      ),
    );
  },
);

/// Flutter drags lists only by touch, stylus and trackpad: a mouse moved a row only by its wheel (sideways, or with
/// Shift) or the keys. Rows of tiles drag with the mouse too (owner decision); a click without moving still opens the tile.
class _DragRow extends MaterialScrollBehavior {
  const _DragRow();

  @override
  Set<ui.PointerDeviceKind> get dragDevices => {
    ...super.dragDevices,
    ui.PointerDeviceKind.mouse,
  };
}

/// A tile whose focus fills [spot] (the header and backdrop): OK opens (a movie its page unless [page] is false: Continue watching plays on), a channel plays with
/// [channels] to zap through, or [onTap] instead; held OK or ≡ the menu or the favourite ([hold] false: neither;
/// [continued], a tile of Continue watching: the menu, which takes it off the row).
/// A started movie, episode or cloud file shows how far it got (Session.resumes). [brief]: [ItemCard.brief].
Widget spotCard(
  BuildContext context,
  Session session,
  ValueNotifier<ItemInfo?> spot,
  ItemInfo item, {
  bool poster = false,
  bool page = true,
  List<ItemInfo>? channels,
  NowNext? nowNext,
  VoidCallback? onTap,
  String? caption,
  bool hold = true,
  ResumeItem? continued,
  bool brief = false,
}) {
  final open =
      onTap ??
      () => openItem(context, session, item, channels: channels, page: page);
  final favourite = session.favourites.contains(item.key);
  void onHold() => continued != null
      ? showContinueMenu(context, session, continued)
      : item.kind == ItemKind.live
      ? showChannelMenu(
          context,
          item,
          favourite: favourite,
          onWatch: open,
          onFavourite: () => session.toggleFavourite(item),
        )
      : session.toggleFavourite(item);
  final card = ItemCard(
    item: item,
    nowNext: nowNext,
    large: false,
    onTap: open,
    favourite: favourite,
    watched: session.watched.contains(item.key),
    resume: session.resumes[item.key],
    continued: continued,
    brief: brief,
    // [hold] false: no menu and no favourite (a cloud file has no place on the lists).
    onHold: hold ? onHold : null,
    onMenu: hold ? onHold : null,
    caption: caption,
  );
  // The focus (remote, keys) or the mouse pointer over it fills the spot (the hero on every form factor).
  return Focus(
    key: ValueKey('spot.${item.key}'),
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: (on) {
      if (on) spot.value = item;
    },
    child: MouseRegion(
      onEnter: (_) => spot.value = item,
      child: LongOk(onTap: open, onLong: hold ? onHold : () {}, child: card),
    ),
  );
}

class RowLabel extends StatelessWidget {
  const RowLabel(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      Tokens.space * 2,
      Tokens.space * 2,
      Tokens.space * 2,
      0,
    ),
    child: Text(text, style: Theme.of(context).textTheme.titleLarge),
  );
}

/// The greeting and the clock (current to the minute), and below them the focused item's name.
class SpotHeader extends StatelessWidget {
  const SpotHeader({
    super.key,
    required this.spot,
    this.greet = true,
    this.name = true,
    this.trailing,
  });
  final ValueListenable<ItemInfo?> spot;

  /// After the clock (Home's remote button).
  final Widget? trailing;

  /// Home's greeting and clock above the name (Movies' and Series' rows show only the name).
  final bool greet;

  /// The focused or hovered item's name (off on Home, which greets only: the TV's Home has TvHero instead).
  final bool name;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.space * 2,
        Tokens.space,
        Tokens.space * 2,
        0,
      ),
      // NowBuilder keeps the greeting and the clock current (to the minute).
      child: NowBuilder(
        builder: (context, now) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (greet)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      greeting(l10n, now.hour),
                      key: const Key('home.greeting'),
                      // The rounded font's heavy weight, big: the hub's friendly hello.
                      style: text.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  Text(clockText(now), style: text.titleMedium),
                  ?trailing,
                ],
              ),
            // The focused item, big: room for two lines, so the rows below don't jump as the focus moves.
            if (name)
              SizedBox(
                height: 76,
                child: ValueListenableBuilder<ItemInfo?>(
                  valueListenable: spot,
                  builder: (context, item, _) => AnimatedSwitcher(
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : Tokens.motion,
                    layoutBuilder: (current, previous) =>
                        spotLayout(current, previous, Alignment.centerLeft),
                    child: Text(
                      item?.label ?? 'gerdTV',
                      key: ValueKey(item?.key),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: text.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The spot's cross-fade (SpotHeader's name, SpotBackdrop's picture): AnimatedSwitcher's own layout, minus fading
/// copies of the item shown now or of each other. A quick Left, Right on the D-pad focuses an item again while its last
/// copy still fades out, and two children with one key in a Stack is an error (seen in CI's arrow sweep over the rows).
/// What fades out takes neither the focus nor taps (TvHero's idle buttons would stay reachable for the fade); the
/// shown child has the same wrapper with the flags off, as another wrapper would remount it when it starts to fade.
Widget spotLayout(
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
    children: [
      for (final w in fading.values) wrap(w, out: true),
      if (current != null) wrap(current, out: false),
    ],
  );
}

/// The focused or hovered item's picture, blurred and faint behind the top of Movies, Series and the library pages off
/// the TV; it cross-fades as the focus moves. No trailer: a pointer crossing the rows would start videos. The TV
/// shows TvHero (tv_hero.dart) instead, with the muted trailer inside its picture.
class SpotBackdrop extends StatelessWidget {
  const SpotBackdrop({super.key, required this.spot});
  final ValueListenable<ItemInfo?> spot;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: ValueListenableBuilder<ItemInfo?>(
        valueListenable: spot,
        builder: (context, item, _) => AnimatedSwitcher(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 400),
          layoutBuilder: (current, previous) =>
              spotLayout(current, previous, Alignment.center),
          child: item == null || !item.logo.startsWith('http')
              ? const SizedBox.expand()
              : Stack(
                  key: ValueKey(item.key),
                  fit: StackFit.expand,
                  children: [
                    // Fades out toward the rows, so their texts keep their contrast; into the page's backdrop (a
                    // mask), not into a flat surface colour over it.
                    ShaderMask(
                      blendMode: BlendMode.dstIn,
                      shaderCallback: const LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0x47000000), Color(0x00000000)],
                        stops: [0, 0.6],
                      ).createShader,
                      child: BlurredPicture(url: item.logo),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

/// The spotlight and phone hero actions: a movie's Play and More info, a series' Episodes (its page, where they play),
/// and My list. Not interested is on the title's page and in its menu ([HeroMenu]): too rare for here.
/// On phones the main button comes first because [ButtonRow] mirrors the list for the right hand; elsewhere the
/// existing order (My list, More info, Play) stays unchanged.
Widget spotlightButtons(BuildContext context, Session session, ItemInfo item) {
  final l10n = AppLocalizations.of(context);
  final movie = item.kind == ItemKind.movie;
  final buttons = [
    WatchlistButton(session: session, item: item),
    if (movie)
      OutlinedButton.icon(
        key: const Key('spotlight.more'),
        icon: const Icon(Icons.info_outline),
        label: Text(l10n.spotlightMore),
        onPressed: () => openItem(context, session, item),
      ),
    FilledButton.icon(
      key: Key(movie ? 'spotlight.play' : 'spotlight.episodes'),
      icon: Icon(movie ? Icons.play_arrow : Icons.video_library_outlined),
      label: Text(movie ? l10n.detailsPlay : l10n.playerEpisodes),
      onPressed: () => openItem(context, session, item, page: !movie),
    ),
  ];
  return ButtonRow(
    children: phoneLayout(context) ? buttons.reversed.toList() : buttons,
  );
}

/// A phone's hero of a title of the catalogue: a long press opens the title's menu, as in the lists (Not interested,
/// Watched, the favourite, …).
class HeroMenu extends StatelessWidget {
  const HeroMenu({
    super.key,
    required this.session,
    required this.item,
    required this.child,
  });
  final Session session;
  final ItemInfo item;
  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onLongPress: () => showChannelMenu(
      context,
      item,
      favourite: session.favourites.contains(item.key),
      onWatch: null,
      onFavourite: () => session.toggleFavourite(item),
      extra: itemMenu(context, session, item),
    ),
    child: child,
  );
}

/// Home's spotlight (owner request: a media hub): one new, well-rated movie or series the user hasn't watched
/// (core db.rs spotlight, the same all day) with its backdrop and trailer (DetailsBackdrop: sound and Replay), the
/// facts, Play (movies), More info (its page) and My list. Nothing when there is no candidate. On the TV it is the
/// idle state of the hero (TvHero), which shows the focused tile instead while there is one.
class Spotlight extends StatefulWidget {
  const Spotlight({super.key, required this.session, this.spot});
  final Session session;

  /// The TV's focused tile: given, the spotlight is the TV's hero (TvHero).
  final ValueNotifier<ItemInfo?>? spot;

  @override
  State<Spotlight> createState() => _SpotlightState();
}

class _SpotlightState extends State<Spotlight> {
  Session get session => widget.session;
  late Future<(ItemInfo, ItemDetails?)?> _spot = _pick();

  // A failed pick shows nothing (like no candidate), never an error.
  Future<(ItemInfo, ItemDetails?)?> _pick() => () async {
    final lib = session.library!;
    final item = await lib.spotlight(day: localDay(DateTime.now()));
    if (item == null) return null;
    final tmdb = await session.tmdbKeyRead();
    final details = await lib
        .details(key: item.key, tmdbKey: tmdb)
        .then<ItemDetails?>((d) => d)
        .catchError(
          (Object _) => null,
        ); // no details: the poster and the buttons still work
    return (item, details);
  }().catchError((Object _) => null);

  /// After a sync (another profile, a first catalogue) it picks again. The generation goes up several times in the
  /// first seconds after launch (the profile opens, the sync, Pluto TV, a paired device): a new State each time made
  /// the card vanish while picking, the rows jump up and back, and the trailer's wait start over. FutureBuilder keeps
  /// the last card while the new pick loads, and the backdrop (keyed by the item) goes on when the pick is the same.
  late int _generation; // set in initState: a lazy initialiser would first run in _onSession, after the change
  void _onSession() {
    if (session.generation == _generation || session.library == null) return;
    _generation = session.generation;
    _again();
  }

  /// Also right after Not interested: the next candidate takes its place.
  void _again() {
    if (session.library == null) return;
    // A block, not an arrow: setState must not get the Future back.
    setState(() {
      _spot = _pick();
    });
  }

  /// The first pick is done: from then on a pick without a candidate takes no room while picking again.
  bool _picked = false;

  @override
  void initState() {
    super.initState();
    _generation = session.generation;
    _spot.whenComplete(() => _picked = true);
    session.addListener(_onSession);
    session.notInterestedChanged.addListener(_again);
  }

  @override
  void dispose() {
    session.removeListener(_onSession);
    session.notInterestedChanged.removeListener(_again);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _spot,
    builder: (context, snap) {
      final spot = snap.data;
      final size = MediaQuery.sizeOf(context);
      final l10n = AppLocalizations.of(context);
      final phone = phoneLayout(context);
      // The TV: the hero over Home's rows, always the same height; the greeting until there is a pick (or none).
      if (widget.spot case final focused? when TvScope.of(context)) {
        return TvHero(
          session: session,
          spot: focused,
          idle: spot == null
              ? null
              : (
                  item: spot.$1,
                  details: spot.$2,
                  buttons: KeyedSubtree(
                    key: const Key('home.spotlight'),
                    child: spotlightButtons(context, session, spot.$1),
                  ),
                ),
          greeting: (now) => greeting(l10n, now.hour),
        );
      }
      // A full-bleed hero on phones; on wider screens a 16:9 banner capped at 55 % of the height, so Jump in still
      // shows below it.
      final height = phone
          ? PhoneHero.height(context)
          : min(size.width * 9 / 16, size.height * 0.55);
      if (spot == null) {
        // The first pick still loading: its room is kept, so the rows don't jump down when it arrives (owner
        // decision). Only a finished pick without a candidate takes the room away.
        return snap.connectionState == ConnectionState.done || _picked
            ? const SizedBox.shrink()
            : SizedBox(height: height);
      }
      final (item, details) = spot;
      if (phone) {
        return HeroMenu(
          key: const Key('home.spotlight'),
          session: session,
          item: item,
          child: PhoneHero(
            session: session,
            item: item,
            details: details,
            buttons: spotlightButtons(context, session, item),
            topBar: phoneBarHeight(context),
          ),
        );
      }
      final text = Theme.of(context).textTheme;
      final facts = details == null ? '' : detailsFacts(details);
      return Column(
        key: const Key('home.spotlight'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The backdrop's own gradient rises into the page's colour at the bottom, which is where the title
          // sits, so it reads on any picture.
          SizedBox(
            height: height,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DetailsBackdrop(
                  // A new pick gets a fresh backdrop and trailer; the same pick after a sync keeps them running.
                  key: ValueKey('${item.key} ${details?.trailer}'),
                  session: session,
                  item: item,
                  details: details,
                  // Not under a page or the player.
                  active: ModalRoute.of(context)?.isCurrent ?? true,
                  fallback: Logo.item(item, size: 640, fill: true),
                ),
                Positioned(
                  left: Tokens.space * 2,
                  // Clear of the trailer's sound and Replay buttons at the bottom right.
                  right: Tokens.space * 2 + 112,
                  bottom: Tokens.space,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.label,
                        style: text.headlineMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (facts.isNotEmpty)
                        Text(
                          facts,
                          style: text.bodyMedium,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      const SizedBox(height: Tokens.space),
                      spotlightButtons(context, session, item),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

/// A big, colourful tile for a section, in its gradient (white text reads on every section colour, theme_test.dart);
/// focused it grows and gets a white edge.
class _JumpTile extends StatefulWidget {
  // Keyed: a tile coming or going before it (Discover, once the TMDB key is read) leaves the focus where it was.
  _JumpTile(this.jump) : super(key: ValueKey(jump.key));
  final HomeJump jump;

  @override
  State<_JumpTile> createState() => _JumpTileState();
}

class _JumpTileState extends State<_JumpTile> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final tv = TvScope.of(context);
    return Padding(
      padding: const EdgeInsets.only(right: Tokens.space * 1.5),
      child: AnimatedScale(
        scale: _focused && !still ? (tv ? TvScope.focusScale : 1.08) : 1,
        duration: still ? Duration.zero : Tokens.motion,
        child: Container(
          width: tv ? 184 : 152,
          // With the edge always 3 px in all, so the content stays put as the focus comes.
          padding: EdgeInsets.all(_focused ? 0 : 2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(Tokens.radius * 1.5),
            gradient: LinearGradient(
              colors: sectionGradient(context, widget.jump.section),
            ),
            border: Border.all(
              // Coloured glass: a fine bright edge at rest, the thick white one while focused.
              color: _focused ? Colors.white : Colors.white24,
              width: _focused ? 3 : 1,
            ),
            boxShadow: _focused
                ? [
                    BoxShadow(
                      blurRadius: 16,
                      color: sectionColour(context, widget.jump.section),
                    ),
                  ]
                : null,
          ),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: widget.jump.key,
              borderRadius: BorderRadius.circular(Tokens.radius * 1.5),
              focusColor: Colors.transparent,
              onFocusChange: (f) => setState(() => _focused = f),
              onTap: widget.jump.onTap,
              child: Padding(
                // Slim at the sides, so "Downloads" (88 px) fits the tile unbroken.
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.space,
                  vertical: Tokens.space * 1.5,
                ),
                child: Row(
                  children: [
                    Icon(
                      widget.jump.icon,
                      color: Colors.white,
                      size: tv ? 32 : 28,
                    ),
                    const SizedBox(width: Tokens.space),
                    Expanded(
                      child: Text(
                        widget.jump.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        // One size on every form factor: on the TV's narrower tile a larger one cut long names.
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w800,
                              // Two lines fit the tile ("What should I watch?"); at the theme's 1.5 the second
                              // was cut off.
                              height: 1.1,
                            ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
