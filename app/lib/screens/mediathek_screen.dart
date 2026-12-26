// The Mediathek (owner request, "like Zapp"): the catalogues of ARD, ZDF and arte as one page of rows
// (gerdtv_core::catalogue joins them), by chips: Home, Series, Films, Documentaries, Kids. Home starts with the user's
// own rows: Continue watching, My list, followed series and saved searches. The field at the top opens the search
// (mediathek_search.dart), which also covers the other public broadcasters.
//
// Debugging: a broadcaster missing from the rows didn't answer: "catalogue:" in the core's log says why.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../glass.dart';
import '../l10n/gen/app_localizations.dart';
import '../services/mediathek.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/mediathek.dart';
import '../theme.dart';
import 'home_screen.dart';
import 'list_modes.dart' show Skeleton;
import 'logo.dart';
import 'mediathek_search.dart';
import 'mediathek_show.dart';
import 'tv_hero.dart';

class MediathekScreen extends StatefulWidget {
  const MediathekScreen({super.key, required this.session});
  final Session session;

  @override
  State<MediathekScreen> createState() => _MediathekScreenState();
}

/// The user's own rows.
typedef _Own = ({
  List<MtKept> started,
  List<MtKept> listed,
  List<MtKept> followed,
});

class _MediathekScreenState extends State<MediathekScreen> {
  Session get session => widget.session;
  final _spot = ValueNotifier<ItemInfo?>(null);
  var _page = MtPage.home;

  /// Each page's rows, asked once while this screen is open (Retry and pulling ask again).
  final _pages = <MtPage, Future<List<MtRow>>>{};
  late Future<_Own> _own = _loadOwn();

  /// The saved searches' matches, asked once per search while this screen is open.
  final _searches = <String, Future<List<MtShow>>>{};

  /// The titles shown, for the TV's hero: it asks the library for a tile's texts, which knows no Mediathek title.
  final _shown = <String, MtShow>{};

  late final _changes = Listenable.merge([
    session.watchlistChanged,
    session.followingChanged,
    session.progressChanged,
    session.watchedChanged,
  ]);

  @override
  void initState() {
    super.initState();
    _changes.addListener(_reread);
  }

  @override
  void dispose() {
    _changes.removeListener(_reread);
    _spot.dispose();
    super.dispose();
  }

  void _reread() {
    if (!mounted) return;
    setState(() {
      _own = _loadOwn();
    });
  }

  Future<_Own> _loadOwn() async {
    final lib = session.library;
    if (lib == null) {
      return (started: <MtKept>[], listed: <MtKept>[], followed: <MtKept>[]);
    }
    final (started, listed, followed) = await (
      lib.mtKept(list: MtList.started),
      lib.mtKept(list: MtList.watchlist),
      lib.mtKept(list: MtList.followed),
    ).wait;
    for (final k in [...started, ...listed, ...followed]) {
      _shown[k.tile.key] = k.tile;
    }
    return (started: started, listed: listed, followed: followed);
  }

  Future<List<MtRow>> _rowsOf(MtPage page) =>
      _pages[page] ??= mtPage(page: page).then((rows) {
        for (final r in rows) {
          for (final s in r.shows) {
            _shown[s.key] = s;
          }
        }
        return rows;
      });

  Future<void> _refresh() async {
    setState(() {
      _pages.remove(_page);
      _searches.clear();
      _own = _loadOwn();
    });
    await _rowsOf(_page).catchError((Object _) => <MtRow>[]);
  }

  Future<void> _search([String query = '']) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MediathekSearchScreen(session: session, query: query),
      ),
    );
    _reread(); // a search may have been saved or taken off
  }

  Widget _row(String label, List<MtShow> shows, {Key? key}) => spotRow(
    label: RowLabel(label, key: key),
    poster: false,
    tile: ShowCard.size(context),
    [
      for (final s in shows)
        ShowCard(key: ValueKey(s.key), session: session, spot: _spot, show: s),
    ],
  );

  /// Continue watching, My list, the followed series and the saved searches.
  Widget _ownRows(AppLocalizations l10n) => FutureBuilder<_Own>(
    key: const Key('mediathek.own'),
    future: _own,
    builder: (context, snap) {
      final own = snap.data;
      if (own == null) return const SizedBox.shrink();
      Widget row(
        String label,
        List<MtKept> list,
        String id, {
        bool play = false,
      }) => spotRow(
        label: RowLabel(label, key: Key('mediathek.row.$id')),
        poster: true,
        [
          for (final k in list)
            keptCard(context, session, _spot, k.tile, play: play),
        ],
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (own.started.isNotEmpty)
            row(l10n.continueWatching, own.started, 'started', play: true),
          if (own.listed.isNotEmpty) row(l10n.watchlist, own.listed, 'listed'),
          if (own.followed.isNotEmpty)
            row(l10n.followedSeries, own.followed, 'followed'),
          for (final q in session.library?.mtSearches() ?? const [])
            _searchRow(q),
        ],
      );
    },
  );

  Widget _searchRow(String query) => FutureBuilder<List<MtShow>>(
    key: ValueKey('search.$query'),
    future: _searches[query] ??= mtSearch(query: query).then((shows) async {
      // Nothing in the three catalogues: the other broadcasters' newest.
      final found = shows.isNotEmpty
          ? shows
          : [
              for (final f in await mediathekSearch(
                query: query,
                offset: 0,
                size: 20,
              ))
                filmShow(f),
            ];
      for (final s in found) {
        _shown[s.key] = s;
      }
      return found;
    }),
    builder: (context, snap) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: RowLabel(query, key: Key('mediathek.search.$query')),
            ),
            // The search itself: more matches, and taking the row off.
            Padding(
              padding: const EdgeInsets.only(top: Tokens.space * 2),
              child: IconButton(
                key: Key('mediathek.search.$query.open'),
                tooltip: AppLocalizations.of(context).mediathekSearch,
                icon: const Icon(Icons.search),
                onPressed: () => _search(query),
              ),
            ),
          ],
        ),
        if (snap.data case final shows? when shows.isNotEmpty)
          spotRow(poster: false, tile: ShowCard.size(context), [
            for (final s in shows.take(20))
              ShowCard(
                key: ValueKey(s.key),
                session: session,
                spot: _spot,
                show: s,
              ),
          ]),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tv = TvScope.of(context);
    final chips = SizedBox(
      height: 56,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.space * 2,
          vertical: Tokens.space,
        ),
        children: [
          for (final (page, label) in [
            (MtPage.home, l10n.navHome),
            (MtPage.series, l10n.navSeries),
            (MtPage.films, l10n.mediathekPageFilms),
            (MtPage.documentaries, l10n.mediathekPageDocs),
            (MtPage.kids, l10n.mediathekPageKids),
          ])
            Padding(
              padding: const EdgeInsets.only(right: Tokens.space),
              child: ChoiceChip(
                key: Key('mediathek.page.${page.name}'),
                label: Text(label),
                selected: page == _page,
                onSelected: (_) => setState(() => _page = page),
              ),
            ),
        ],
      ),
    );
    final list = FutureBuilder<List<MtRow>>(
      // A new page starts at its top, without the last one's rows.
      key: ValueKey(_page),
      future: _rowsOf(_page),
      builder: (context, snap) {
        final rows = snap.data;
        final hero = rows?.firstOrNull?.shows.firstOrNull;
        if (hero != null) {
          // The TV's hero has a title before the first focus.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _spot.value ??= showItem(hero, wide: true);
          });
        }
        return RefreshIndicator(
          onRefresh: _refresh,
          // One title may stand in several rows, and two Heroes with one tag are an error (as on Home).
          child: HeroMode(
            enabled: false,
            child: ListView(
              key: const Key('mediathek'),
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.only(bottom: Tokens.space * 4),
              children: [
                chips,
                if (hero != null && !tv) _Hero(session: session, show: hero),
                if (_page == MtPage.home) _ownRows(l10n),
                if (snap.hasError)
                  EmptyState(
                    l10n.syncFailed('${snap.error}'),
                    icon: Icons.cloud_off,
                    action: (l10n.retry, _refresh),
                  )
                else if (rows == null)
                  for (var i = 0; i < 3; i++)
                    Padding(
                      padding: const EdgeInsets.all(Tokens.space * 2),
                      child: Skeleton(height: ShowCard.size(context).height),
                    )
                else if (rows.isEmpty)
                  EmptyState(l10n.mediathekEmpty, icon: Icons.search_off),
                for (final r in rows ?? const <MtRow>[]) _row(r.title, r.shows),
              ],
            ),
          ),
        );
      },
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.mediathek),
        actions: [
          IconButton(
            key: const Key('mediathek.search'),
            tooltip: l10n.mediathekSearch,
            icon: const Icon(Icons.search),
            onPressed: _search,
          ),
        ],
      ),
      body: tv
          ? Column(
              children: [
                TvHero(
                  session: session,
                  spot: _spot,
                  detailsOf: (key) => switch (_shown[key]) {
                    final s? => showDetails(s),
                    null => null,
                  },
                ),
                Expanded(child: list),
              ],
            )
          : Stack(
              children: [
                Positioned.fill(child: SpotBackdrop(spot: _spot)),
                list,
              ],
            ),
    );
  }
}

/// The page's first title, large: its picture with the name on a pane of glass; a tap opens it.
class _Hero extends StatelessWidget {
  const _Hero({required this.session, required this.show});
  final Session session;
  final MtShow show;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final height = phoneLayout(context) ? 220.0 : 320.0;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Tokens.space * 2),
      child: SizedBox(
        height: height,
        child: Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const Key('mediathek.hero'),
            onTap: () => unawaited(openShow(context, session, show)),
            child: Stack(
              fit: StackFit.expand,
              children: [
                ExcludeSemantics(
                  child: Logo.item(
                    showItem(show, wide: true),
                    size: MediaQuery.sizeOf(context).width,
                    fill: true,
                  ),
                ),
                Align(
                  alignment: Alignment.bottomLeft,
                  child: Glass(
                    margin: const EdgeInsets.all(Tokens.space),
                    child: Padding(
                      padding: const EdgeInsets.all(Tokens.space * 1.5),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            show.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: text.titleLarge,
                          ),
                          if (show.subtitle.isNotEmpty ||
                              show.channel.isNotEmpty)
                            Text(
                              [
                                show.channel,
                                show.subtitle,
                              ].where((t) => t.isNotEmpty).join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: text.bodyMedium,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
