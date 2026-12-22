// Movies and Series (owner decisions, as on Netflix, then a media centre): rows instead of a list of groups. On top
// the focused or hovered title big over a blurred picture of it: on the TV the hero is TvHero (tv_hero.dart), fixed
// above the rows so nothing moves while the focus walks them; elsewhere Home's SpotHeader and SpotBackdrop, which
// scroll with the rows and play no trailer (a hover would start videos while the pointer crosses the rows); on phones
// the newest unwatched title full-bleed behind the search field (phone_hero.dart). Then
// Continue watching, Favourites, My list, Recently added (the
// provider's dates, across groups), the Genres chips, Libraries (a big tile per provider group, with the logo of the
// streaming service it is named after when TMDB knows one), and each group as a row of its first posters (newest
// first where the provider dates them) ending in "Show all". A tile, a row's name or Show all opens the group's
// library page (library_screen.dart). Group rows load as they scroll into view. Up/Down move from row to row,
// Left/Right along one; OK opens, held OK or the menu key toggles the favourite (spotCard).
//
// Debugging: a row that stays empty means its library call failed (print snap.error in GroupRow); a row that never
// comes into view on Down means the focused tile isn't revealed (revealFocus in main.dart); a tile without its logo:
// is a TMDB key set, and does the group's clean name match a service (core tmdb.rs service_logo)?

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'browse_screen.dart';
import 'home_screen.dart';
import 'library_screen.dart';
import 'group_menus.dart';
import 'list_modes.dart';
import 'logo.dart';
import 'phone_hero.dart' show PhoneTitleHero;
import 'section_search.dart';
import 'tv_hero.dart' show TvHero, TvRowAnchor;
import 'names.dart';

class TitleRows extends StatefulWidget {
  const TitleRows({super.key, required this.session, required this.kind});
  final Session session;
  final ItemKind kind;

  /// Posters per group row before its "Show all" tile.
  static const perRow = 20;

  @override
  State<TitleRows> createState() => _TitleRowsState();
}

typedef _TitleData = ({
  List<CategoryInfo> groups,
  List<ResumeItem> resume,
  List<ItemInfo> added,
  List<(PinnedList, List<ItemInfo>)> lists,
  List<CategoryInfo> genres,
});

class _TitleRowsState extends State<TitleRows> {
  Session get session => widget.session;
  final _spot = ValueNotifier<ItemInfo?>(null);

  /// The inputs that require re-querying the core: generation, sort settings/source mode, and open library.
  /// Unrelated session notifications (syncing flag, guide refreshes, logo changes) leave [_future] untouched.
  late (int, String, String, Library?) _loadKey;
  late bool _syncing;
  late Future<_TitleData> _future;

  /// Group rows show the newest first where the provider dates its titles (Xtream Codes); an M3U list keeps the
  /// section's order.
  String _itemSort() {
    final lib = session.library!;
    return session.profile?.source == SourceKind.xtream
        ? ListSort.added.value
        : lib.setting(key: sortSetting(widget.kind, groups: false)) ??
              ListSort.provider.value;
  }

  (int, String, String, Library?) _currentLoadKey() => (
    session.generation,
    _itemSort(),
    groupSort(session, widget.kind).value,
    session.library,
  );

  Future<_TitleData> _load() async {
    final lib = session.library!;
    final kind = widget.kind;
    final sort = _itemSort();
    final data = await Future.wait([
      lib.categories(kind: kind, sort: groupSort(session, kind).value),
      lib.continueWatching(
        kinds: sectionKinds(sectionOf(kind)),
        limit: TitleRows.perRow,
      ),
      lib.recentlyAdded(kind: kind, limit: TitleRows.perRow),
      for (final p in PinnedList.values) p.load(lib, kind, sort),
      lib.genres(kind: kind),
    ]);
    return (
      groups: data[0] as List<CategoryInfo>,
      resume: data[1] as List<ResumeItem>,
      added: data[2] as List<ItemInfo>,
      lists: [
        for (final (i, p) in PinnedList.values.indexed)
          (p, data[3 + i] as List<ItemInfo>),
      ],
      genres: data.last as List<CategoryInfo>,
    );
  }

  void _reload() {
    if (session.library == null) return;
    _loadKey = _currentLoadKey();
    _syncing = session.syncing;
    // A block, not an arrow: setState must not get the Future back.
    setState(() {
      _future = _load();
    });
  }

  void _onSession() {
    if (session.library == null) return;
    if (_currentLoadKey() != _loadKey) {
      _reload();
      return;
    }
    // Only the empty state's syncing message reads session.syncing: rebuild without asking the core again.
    if (session.syncing != _syncing) {
      setState(() => _syncing = session.syncing);
    }
  }

  void _listen(Session s) {
    s.addListener(_onSession);
    s.favouritesChanged.addListener(_reload);
    s.watchlistChanged.addListener(_reload);
    s.watchedChanged.addListener(
      _reload,
    ); // the Finished marks and dimmed posters
    s.progressChanged.addListener(_reload);
  }

  void _unlisten(Session s) {
    s.removeListener(_onSession);
    s.favouritesChanged.removeListener(_reload);
    s.watchlistChanged.removeListener(_reload);
    s.watchedChanged.removeListener(_reload);
    s.progressChanged.removeListener(_reload);
  }

  @override
  void initState() {
    super.initState();
    _loadKey = _currentLoadKey();
    _syncing = session.syncing;
    _future = _load();
    _listen(session);
  }

  @override
  void didUpdateWidget(TitleRows old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session) {
      _unlisten(old.session);
      _listen(widget.session);
    }
    if (session.library != null &&
        (old.session != widget.session ||
            old.kind != widget.kind ||
            _currentLoadKey() != _loadKey)) {
      _loadKey = _currentLoadKey();
      _syncing = session.syncing;
      _future = _load();
    }
  }

  @override
  void dispose() {
    _unlisten(session);
    _spot.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final kind = widget.kind;
    final sort = _itemSort();
    // FutureBuilder keeps the last rows while a reload runs, so focus and scroll stay put.
    return FutureBuilder<_TitleData>(
      future: _future,
      builder: (context, snap) {
        final phone = phoneLayout(context);
        // Under HeroScaffold (SectionSearch.over): the top inset is the floating search row's lower edge.
        final padding = MediaQuery.paddingOf(context);
        // Not while a retry runs: FutureBuilder keeps the last error until then.
        if (snap.hasError && snap.connectionState == ConnectionState.done) {
          final error = EmptyState(
            l10n.syncFailed('${snap.error}'),
            icon: Icons.cloud_off,
            action: (l10n.retry, _reload),
          );
          return phone
              ? Padding(
                  padding: EdgeInsets.only(
                    top: padding.top,
                    bottom: padding.bottom,
                  ),
                  child: error,
                )
              : error;
        }
        final data = snap.data;
        if (data == null) {
          return ListView(
            padding: phone
                ? EdgeInsets.only(top: padding.top, bottom: padding.bottom)
                : null,
            children: [for (var i = 0; i < 6; i++) const SkeletonRow()],
          );
        }
        final (:groups, :resume, :added, :lists, :genres) = data;
        // The libraries: the provider's groups (own groups are the user's lists, not a library).
        final libraries = [
          for (final g in groups)
            if (!isOwnGroup(g.id)) g,
        ];
        // The hero starts on the newest title, so a touch screen (which focuses nothing) shows one too.
        if (_spot.value == null && added.isNotEmpty) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _spot.value ??= added.first;
          });
        }
        if (groups.isEmpty && lists.every((l) => l.$2.isEmpty)) {
          final empty = EmptyState(
            session.syncing ? l10n.syncing : l10n.browseEmpty,
            action: session.syncing
                ? null
                : (l10n.settingsSyncNow, session.sync),
          );
          return phone
              ? Padding(
                  padding: EdgeInsets.only(
                    top: padding.top,
                    bottom: padding.bottom,
                  ),
                  child: empty,
                )
              : empty;
        }
        // The fixed rows first, then one per group (built as they come into view).
        // The focused title big over its picture is the remote's guide on a TV; a touch screen or mouse has no
        // focus to show, so the rows start at once there.
        final tv = TvScope.of(context);
        final hero = added.isEmpty
            ? null
            : added.firstWhere(
                (t) => !session.watched.contains(t.key),
                orElse: () => added.first,
              );
        final fixed = <Widget>[
          if (phone)
            if (hero != null)
              PhoneTitleHero(session: session, item: hero)
            else
              SizedBox(height: padding.top)
          else if (!tv)
            SpotHeader(spot: _spot, greet: false),
          if (resume.isNotEmpty)
            spotRow(label: RowLabel(l10n.continueWatching), poster: true, [
              for (final r in resume)
                spotCard(
                  context,
                  session,
                  _spot,
                  r.item,
                  poster: true,
                  page: false,
                  continued: r,
                ),
            ]),
          // Favourites, then My list.
          for (final (p, items) in lists)
            if (items.isNotEmpty)
              spotRow(label: RowLabel(p.label(l10n)), poster: true, [
                for (final t in items)
                  spotCard(context, session, _spot, t, poster: true),
              ]),
          // Xtream Codes dates its titles; an M3U list has no such row.
          if (added.isNotEmpty)
            spotRow(label: RowLabel(l10n.sortAdded), poster: true, [
              for (final t in added)
                spotCard(context, session, _spot, t, poster: true),
            ]),
          // Genres: the groups' names that several countries share, each one list across them (core genres).
          // Anchored like a row of tiles, so the TV scrolls the chips to the top under the hero too.
          if (genres.isNotEmpty)
            TvRowAnchor(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  RowLabel(l10n.genres),
                  SizedBox(
                    height: 48,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.space * 2,
                      ),
                      children: [
                        for (final g in genres)
                          Padding(
                            padding: const EdgeInsets.only(right: Tokens.space),
                            child: ActionChip(
                              key: Key('genre.${g.name}'),
                              label: Text(g.label),
                              onPressed: () => Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => ItemsScreen(
                                    session: session,
                                    kind: kind,
                                    group: g,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          if (libraries.length > 1)
            TvRowAnchor(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  RowLabel(l10n.libraryServices),
                  _Libraries(
                    // A sync, a reorder or a hidden group: the logos are asked again for the groups now shown.
                    key: ValueKey((
                      session.generation,
                      [for (final g in libraries) g.id].join('\n'),
                    )),
                    session: session,
                    kind: kind,
                    groups: libraries,
                  ),
                ],
              ),
            ),
        ];
        final list = ListView.builder(
          key: Key('rows.${kind.name}'),
          padding: EdgeInsets.only(
            bottom: Tokens.space * 4 + (phone ? padding.bottom : 0),
          ),
          itemCount: fixed.length + groups.length,
          // Group rows show no poster Hero: newest first, their titles also stand in Recently added, and two
          // Heroes with one tag in a route are an error (the fixed rows keep the poster's flight to its page).
          itemBuilder: (context, i) => i < fixed.length
              ? fixed[i]
              : HeroMode(
                  enabled: false,
                  child: GroupRow(
                    // Keyed: a reorder or a sync gives each group its own row state.
                    key: ValueKey((
                      session.generation,
                      groups[i - fixed.length].id,
                    )),
                    session: session,
                    kind: kind,
                    group: groups[i - fixed.length],
                    sort: sort,
                    spot: _spot,
                    // An own group is a plain list; a provider group opens its library page.
                    onAll: isOwnGroup(groups[i - fixed.length].id)
                        ? null
                        : (context) => openLibrary(
                            context,
                            session,
                            kind,
                            groups[i - fixed.length],
                          ),
                  ),
                ),
        );
        // The TV: the hero stays put at the top and the rows scroll under it (the focused one to the top), as on
        // Home. Elsewhere the blurred picture lies behind the list (no trailer: a hover would start videos while
        // the pointer crosses the rows).
        if (tv) {
          return Column(
            children: [
              TvHero(session: session, spot: _spot),
              Expanded(child: list),
            ],
          );
        }
        // On phones the hero sits in the list itself (no SpotBackdrop) under SectionSearch's HeroScaffold.
        if (phone) return list;
        return Stack(
          children: [
            Positioned.fill(child: SpotBackdrop(spot: _spot)),
            list,
          ],
        );
      },
    );
  }
}

/// One group (or a facet of one, library_screen.dart): its name, its first [TitleRows.perRow] posters in [sort],
/// and "Show all" when it has more. The name and Show all open [onAll] (default: the group's list, ItemsScreen).
/// [label] replaces the group's own name (the library page's "Newest", "Top rated").
class GroupRow extends StatefulWidget {
  const GroupRow({
    super.key,
    required this.session,
    required this.kind,
    required this.group,
    required this.sort,
    required this.spot,
    this.label,
    this.onAll,
  });
  final Session session;
  final ItemKind kind;
  final CategoryInfo group;
  final String sort;
  final ValueNotifier<ItemInfo?> spot;
  final String? label;
  final void Function(BuildContext)? onAll;

  @override
  State<GroupRow> createState() => _GroupRowState();
}

class _GroupRowState extends State<GroupRow> {
  late final Future<List<ItemInfo>> _items = widget.session.library!.items(
    kind: widget.kind,
    category: widget.group.id,
    sort: widget.sort,
    limit: TitleRows.perRow,
    offset: 0,
  );

  void _all() => widget.onAll != null
      ? widget.onAll!(context)
      : Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ItemsScreen(
              session: widget.session,
              kind: widget.kind,
              group: widget.group,
              // A labelled row (Newest, Top rated, a genre) shows its order; a plain group keeps the section's.
              sort: widget.label != null ? widget.sort : null,
            ),
          ),
        );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return FutureBuilder<List<ItemInfo>>(
      future: _items,
      builder: (context, snap) {
        final items = snap.data;
        // Loading: the row's height already (label and tiles, spotRow), so the list doesn't jump when it fills.
        if (items == null) {
          return SizedBox(
            height: TvScope.of(context)
                ? TvScope.posterWidth * 1.5 + 32 + 44
                : 296,
          );
        }
        if (items.isEmpty) return const SizedBox.shrink();
        return spotRow(
          // The name opens the whole group too (a pointer or a tap; the remote reaches Show all at the row's end).
          label: InkWell(
            key: Key('rows.name.${widget.group.id}'),
            canRequestFocus: false,
            onTap: _all,
            child: RowLabel(widget.label ?? widget.group.label),
          ),
          poster: true,
          [
            for (final t in items)
              spotCard(context, widget.session, widget.spot, t, poster: true),
            if (widget.group.count > items.length)
              Card(
                key: Key('rows.all.${widget.group.id}'),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: _all,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(Tokens.space),
                      child: Text(
                        l10n.searchShowAll(widget.group.count),
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Libraries: one big landscape tile per provider group, the way a media centre lists its libraries: the logo of
/// the streaming service it is named after (TMDB's, with a key; one call for all, cached 30 days) or its name, over
/// its three newest posters, and how many titles it holds. A tile opens the group's library page.
class _Libraries extends StatefulWidget {
  const _Libraries({
    super.key,
    required this.session,
    required this.kind,
    required this.groups,
  });
  final Session session;
  final ItemKind kind;
  final List<CategoryInfo> groups;

  @override
  State<_Libraries> createState() => _LibrariesState();
}

class _LibrariesState extends State<_Libraries> {
  late final Future<List<String>> _logos =
      () async {
        final key = await widget.session.tmdbKeyRead();
        final region = deviceRegion();
        if (key == null || region == null) return <String>[];
        return widget.session.library!.serviceLogos(
          tmdbKey: key,
          region: region,
          groups: [for (final g in widget.groups) g.name],
        );
      }().catchError(
        (Object _) => <String>[],
      ); // no network or a refused key: names instead

  @override
  Widget build(BuildContext context) => FutureBuilder<List<String>>(
    future: _logos,
    builder: (context, snap) {
      final logos = snap.data ?? const [];
      return SizedBox(
        height: 160,
        // Built as they scroll in: each tile asks the core for its posters, and a provider has hundreds of groups.
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.space * 2,
            vertical: Tokens.space,
          ),
          itemCount: widget.groups.length,
          itemBuilder: (context, i) {
            final g = widget.groups[i];
            return Padding(
              padding: const EdgeInsets.only(right: Tokens.space * 1.5),
              child: LibraryTile(
                key: ValueKey(g.id),
                session: widget.session,
                kind: widget.kind,
                group: g,
                logo: i < logos.length ? logos[i] : '',
              ),
            );
          },
        ),
      );
    },
  );
}

/// One library tile (16:9): a collage of the group's three newest posters under a dark veil, the service's logo or
/// the group's name on it, and the count. Focus or hover lifts it like a poster.
class LibraryTile extends StatefulWidget {
  const LibraryTile({
    super.key,
    required this.session,
    required this.kind,
    required this.group,
    required this.logo,
  });
  final Session session;
  final ItemKind kind;
  final CategoryInfo group;
  final String logo;

  @override
  State<LibraryTile> createState() => _LibraryTileState();
}

class _LibraryTileState extends State<LibraryTile> {
  late final Future<List<ItemInfo>> _posters = widget.session.library!.items(
    kind: widget.kind,
    category: widget.group.id,
    sort: ListSort.added.value,
    limit: 3,
    offset: 0,
  );

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return SizedBox(
      width: 240,
      // Lifts like a poster when focused or hovered (the D-pad's mark on a TV).
      child: LiftCard(
        cardKey: Key('library.${widget.group.id}'),
        onTap: () =>
            openLibrary(context, widget.session, widget.kind, widget.group),
        child: Stack(
          fit: StackFit.expand,
          children: [
            FutureBuilder<List<ItemInfo>>(
              future: _posters,
              builder: (context, snap) => Row(
                children: [
                  for (final p in snap.data ?? const <ItemInfo>[])
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, c) =>
                            Logo.item(p, size: c.maxWidth, fill: true),
                      ),
                    ),
                ],
              ),
            ),
            const ColoredBox(color: Color(0xB3000000)),
            Padding(
              padding: const EdgeInsets.all(Tokens.space * 1.5),
              child: Column(
                children: [
                  Expanded(
                    child: Center(
                      child: widget.logo.isNotEmpty
                          ? ClipRRect(
                              borderRadius: BorderRadius.circular(
                                Tokens.radius,
                              ),
                              child: Logo(
                                url: widget.logo,
                                size: 64,
                                icon: Icons.video_library,
                              ),
                            )
                          : Text(
                              widget.group.label,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: text.titleLarge?.copyWith(
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                    ),
                  ),
                  Text(
                    widget.logo.isNotEmpty
                        ? '${widget.group.label} · ${widget.group.count}'
                        : '${widget.group.count}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(color: Colors.white70),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
