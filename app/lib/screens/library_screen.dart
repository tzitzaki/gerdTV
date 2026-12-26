// A provider group's library page (owner decision: a media centre, not a list): what opens when a group of Movies
// or Series is picked on the rows page (its Libraries tile, its row's name or Show all). A provider that sorts by
// service ("Series: Netflix", 1,377 titles) gets a page like that service's: the focused or hovered title big over
// its picture (on the TV the hero is TvHero (tv_hero.dart), fixed above the rows as on Movies and Series; elsewhere
// Home's SpotHeader and SpotBackdrop, on phones the full-bleed hero of phone_hero.dart), then rows inside the group: Newest and Top rated (where
// the provider dates and rates its titles: Xtream Codes), then one row per genre (series: the provider's list names
// them) or per decade (movies: their names carry the year), each with Show all; at the end All titles as chips: the
// whole group A–Z (ItemsScreen with its A–Z rail) and each genre or decade on its own.
//
// A genre or decade travels as a group id (core library.rs FACET: `facet:genre:Drama:<group id>`), so ItemsScreen,
// paging, sorting and the rail take it like any group.
//
// Debugging: no genre rows on an Xtream Codes series group: has a sync run since version 16 of the database (genres
// arrive with the next sync)? Too few rows: a genre needs [LibraryScreen.minTitles] titles.

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'browse_screen.dart';
import 'home_screen.dart';
import 'list_modes.dart';
import 'names.dart';
import 'phone_hero.dart' show HeroScaffold, PhoneTitleHero;
import 'title_rows.dart';
import 'tv_hero.dart' show TvHero, TvRowAnchor;

/// Opens [group]'s library page.
void openLibrary(
  BuildContext context,
  Session session,
  ItemKind kind,
  CategoryInfo group,
) => Navigator.of(context).push(
  MaterialPageRoute<void>(
    builder: (_) => LibraryScreen(session: session, kind: kind, group: group),
  ),
);

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({
    super.key,
    required this.session,
    required this.kind,
    required this.group,
  });
  final Session session;
  final ItemKind kind;
  final CategoryInfo group;

  /// Titles a genre or decade needs for a row of its own (fewer: it is only a chip under All titles).
  static const minTitles = 8;

  /// Genre or decade rows at most; the rest are chips.
  static const maxRows = 12;

  /// A group smaller than this shows no genre or decade rows: Newest and All titles say it all.
  static const minForFacets = 40;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  Session get session => widget.session;
  final _spot = ValueNotifier<ItemInfo?>(null);

  /// The group's genres (series) or decades (movies), each as a faceted group, most titles (newest decade) first;
  /// asked again after a sync (a new [Session.generation]).
  late Future<List<CategoryInfo>> _facets = _loadFacets();
  late int _generation = session.generation;

  Future<List<CategoryInfo>> _facetsOf(int generation) {
    if (generation != _generation) {
      _generation = generation;
      _facets = _loadFacets();
    }
    return _facets;
  }

  Future<List<CategoryInfo>> _loadFacets() async {
    final lib = session.library!;
    final facets = widget.kind == ItemKind.series
        ? await lib.groupGenres(
            kind: widget.kind,
            category: widget.group.id,
            min: LibraryScreen.minTitles,
          )
        : await lib.groupDecades(
            kind: widget.kind,
            category: widget.group.id,
            min: LibraryScreen.minTitles,
          );
    // The hero starts on the group's newest title, so a touch screen (which focuses nothing) shows one too.
    final first = await lib.items(
      kind: widget.kind,
      category: widget.group.id,
      sort: _dated ? ListSort.added.value : ListSort.provider.value,
      limit: 1,
      offset: 0,
    );
    if (mounted && first.isNotEmpty) _spot.value ??= first.first;
    return facets;
  }

  /// Xtream Codes dates and rates its titles; an M3U list has neither, so no Newest or Top rated there.
  bool get _dated => session.profile?.source == SourceKind.xtream;

  @override
  void dispose() {
    _spot.dispose();
    super.dispose();
  }

  /// A facet as the group its rows and lists show: "Netflix · Drama", "Netflix · 1990s".
  CategoryInfo _named(AppLocalizations l10n, CategoryInfo f) => CategoryInfo(
    id: f.id,
    name: f.name,
    count: f.count,
    title: '${widget.group.label} · ${_facetLabel(l10n, f)}',
    country: '',
  );

  String _facetLabel(AppLocalizations l10n, CategoryInfo f) =>
      widget.kind == ItemKind.series ? f.label : l10n.libraryDecade(f.name);

  void _list(CategoryInfo group, ListSort sort) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ItemsScreen(
        session: session,
        kind: widget.kind,
        group: group,
        sort: sort.value,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tv = TvScope.of(context);
    final phone = phoneLayout(context);
    final group = widget.group;
    // Genre and decade rows: newest first where dated, else the provider's order.
    final rowSort = _dated ? ListSort.added.value : ListSort.provider.value;
    // Marks, favourites and My list change the tiles; a sync replaces the rows (keyed by generation) and the
    // genres or decades.
    final content = ListenableBuilder(
      listenable: Listenable.merge([
        session,
        session.favouritesChanged,
        session.watchlistChanged,
        session.watchedChanged,
      ]),
      builder: (context, _) => FutureBuilder<List<CategoryInfo>>(
        future: _facetsOf(session.generation),
        builder: (context, snap) {
          final facets = snap.data;
          // Under HeroScaffold: the top inset is the bar's height.
          final padding = MediaQuery.paddingOf(context);
          // Not while a retry runs: FutureBuilder keeps the last error until then.
          if (snap.hasError && snap.connectionState == ConnectionState.done) {
            final error = EmptyState(
              l10n.syncFailed('${snap.error}'),
              icon: Icons.cloud_off,
              action: (
                l10n.retry,
                () => setState(() {
                  _facets = _loadFacets();
                }),
              ),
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
          if (facets == null) {
            return ListView(
              padding: phone
                  ? EdgeInsets.only(top: padding.top, bottom: padding.bottom)
                  : null,
              children: [for (var i = 0; i < 4; i++) const SkeletonRow()],
            );
          }
          final rows = group.count >= LibraryScreen.minForFacets
              ? facets.take(LibraryScreen.maxRows)
              : const <CategoryInfo>[];
          Widget row(CategoryInfo g, String sort, {String? label}) => GroupRow(
            key: ValueKey((session.generation, g.id, sort)),
            session: session,
            kind: widget.kind,
            group: g,
            sort: sort,
            spot: _spot,
            label: label,
          );
          final children = <Widget>[
            if (phone)
              ValueListenableBuilder<ItemInfo?>(
                valueListenable: _spot,
                builder: (context, item, _) => item == null
                    ? SizedBox(height: padding.top)
                    : PhoneTitleHero(session: session, item: item),
              )
            else if (!tv)
              SpotHeader(spot: _spot, greet: false),
            if (_dated) ...[
              row(group, ListSort.added.value, label: l10n.libraryNewest),
              row(group, ListSort.rating.value, label: l10n.libraryTopRated),
            ] else
              row(group, ListSort.provider.value),
            for (final f in rows)
              row(_named(l10n, f), rowSort, label: _facetLabel(l10n, f)),
            // All titles: the whole group A–Z (with the A–Z rail), and every genre or decade on its own. Anchored
            // like a row, so the TV scrolls the chips to the top under the hero too.
            TvRowAnchor(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  RowLabel(l10n.libraryAll(group.count)),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      Tokens.space * 2,
                      Tokens.space,
                      Tokens.space * 2,
                      Tokens.space * 4,
                    ),
                    child: Wrap(
                      spacing: Tokens.space,
                      runSpacing: Tokens.space,
                      children: [
                        ActionChip(
                          key: const Key('library.all'),
                          avatar: const Icon(Icons.sort_by_alpha),
                          label: Text(l10n.sortNameAsc),
                          onPressed: () => _list(group, ListSort.nameAsc),
                        ),
                        for (final f in facets)
                          ActionChip(
                            key: Key('library.facet.${f.name}'),
                            label: Text('${_facetLabel(l10n, f)} · ${f.count}'),
                            onPressed: () =>
                                _list(_named(l10n, f), ListSort.nameAsc),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ];
          // No poster Heroes here: one title stands in several rows (Newest, Top rated, its genre), and two
          // Heroes with one tag in a route are an error.
          final list = HeroMode(
            enabled: false,
            child: ListView(
              key: Key('library.rows.${group.id}'),
              padding: phone ? EdgeInsets.only(bottom: padding.bottom) : null,
              children: children,
            ),
          );
          // The TV: the hero stays put at the top and the rows scroll under it (the focused one to the top), as on
          // Movies and Series. Elsewhere the blurred picture lies behind the list (no trailer: a pointer crossing
          // the rows would start videos).
          if (tv) {
            return Column(
              children: [
                TvHero(session: session, spot: _spot),
                Expanded(child: list),
              ],
            );
          }
          if (phone) return list;
          return Stack(
            children: [
              Positioned.fill(child: SpotBackdrop(spot: _spot)),
              list,
            ],
          );
        },
      ),
    );
    return Scaffold(
      // Under a hero, which fades into it; elsewhere the page's backdrop.
      backgroundColor: phone ? Theme.of(context).colorScheme.surface : null,
      appBar: phone ? null : AppBar(title: Text(group.label)),
      body: phone
          ? HeroScaffold(
              barHeight: MediaQuery.paddingOf(context).top + kToolbarHeight,
              bar: AppBar(
                backgroundColor: Colors.transparent,
                surfaceTintColor: Colors.transparent,
                scrolledUnderElevation: 0,
                title: Text(group.label),
              ),
              child: content,
            )
          : content,
    );
  }
}
