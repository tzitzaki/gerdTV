// Movies and Series on TV (owner decision, as on Netflix): rows instead of a list of groups. On top the focused title
// big over a blurred picture of it (Home's SpotHeader and SpotBackdrop), then Continue watching, Favourites, My list, Recently
// added (the provider's dates, across groups), and each
// group as a row of its first posters ending in a "Show all" tile that opens the whole group (ItemsScreen). Group rows
// load as they scroll into view. Up/Down move from row to row, Left/Right along one; OK opens, held OK or the menu key
// toggles the favourite (spotCard).
//
// Debugging: a row that stays empty means its library call failed (print snap.error in _GroupRow); a row that never
// comes into view on Down means the focused tile isn't revealed (revealFocus in main.dart).

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'browse_screen.dart';
import 'home_screen.dart';
import 'list_modes.dart';
import 'section_search.dart';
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

class _TitleRowsState extends State<TitleRows> {
  Session get session => widget.session;
  final _spot = ValueNotifier<ItemInfo?>(null);

  @override
  void dispose() {
    _spot.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final lib = session.library!;
    final kind = widget.kind;
    final sort =
        lib.setting(key: sortSetting(kind, groups: false)) ??
        ListSort.provider.value;
    // A sync, a favourite, My list or a stream started or stopped changes the rows (Continue watching, the lists).
    return ListenableBuilder(
      listenable: Listenable.merge([
        session,
        session.favouritesChanged,
        session.watchlistChanged,
        session.nowPlaying,
      ]),
      builder: (context, _) => FutureBuilder(
        future: Future.wait([
          lib.categories(kind: kind, sort: groupSort(session, kind).value),
          lib.continueWatching(
            kinds: sectionKinds(sectionOf(kind)),
            limit: TitleRows.perRow,
          ),
          lib.recentlyAdded(kind: kind, limit: TitleRows.perRow),
          for (final p in PinnedList.values) p.load(lib, kind, sort),
          lib.genres(kind: kind),
        ]),
        builder: (context, snap) {
          final data = snap.data;
          if (data == null) {
            return ListView(
              children: [for (var i = 0; i < 6; i++) const SkeletonRow()],
            );
          }
          final groups = data[0] as List<CategoryInfo>;
          final resume = data[1] as List<ResumeItem>;
          final added = data[2] as List<ItemInfo>;
          final lists = [
            for (final (i, p) in PinnedList.values.indexed)
              (p, data[3 + i] as List<ItemInfo>),
          ];
          final genres = data.last as List<CategoryInfo>;
          if (groups.isEmpty && lists.every((l) => l.$2.isEmpty)) {
            return EmptyState(
              session.syncing ? l10n.syncing : l10n.browseEmpty,
              action: session.syncing
                  ? null
                  : (l10n.settingsSyncNow, session.sync),
            );
          }
          // The fixed rows first, then one per group (built as they come into view).
          // The focused title big over its picture is the remote's guide on a TV; a touch screen or mouse has no
          // focus to show, so the rows start at once there.
          final tv = TvScope.of(context);
          final fixed = <Widget>[
            if (tv) SpotHeader(spot: _spot, greet: false),
            if (resume.isNotEmpty) ...[
              RowLabel(l10n.continueWatching),
              spotRow(poster: true, [
                for (final r in resume)
                  spotCard(
                    context,
                    session,
                    _spot,
                    r.item,
                    poster: true,
                    page: false,
                    progress: r.duration > 0 ? r.position / r.duration : null,
                  ),
              ]),
            ],
            // Favourites, then My list.
            for (final (p, items) in lists)
              if (items.isNotEmpty) ...[
                RowLabel(p.label(l10n)),
                spotRow(poster: true, [
                  for (final t in items)
                    spotCard(context, session, _spot, t, poster: true),
                ]),
              ],
            // Xtream Codes dates its titles; an M3U list has no such row.
            if (added.isNotEmpty) ...[
              RowLabel(l10n.sortAdded),
              spotRow(poster: true, [
                for (final t in added)
                  spotCard(context, session, _spot, t, poster: true),
              ]),
            ],
            // Genres: the groups' names that several countries share, each one list across them (core genres).
            if (genres.isNotEmpty) ...[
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
          ];
          return Stack(
            children: [
              if (tv)
                Positioned.fill(
                  child: SpotBackdrop(spot: _spot, session: session),
                ),
              ListView.builder(
                key: Key('rows.${kind.name}'),
                padding: const EdgeInsets.only(bottom: Tokens.space * 4),
                itemCount: fixed.length + groups.length,
                itemBuilder: (context, i) => i < fixed.length
                    ? fixed[i]
                    : _GroupRow(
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
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// One group: its name, its first [TitleRows.perRow] posters, and "Show all" when it has more.
class _GroupRow extends StatefulWidget {
  const _GroupRow({
    super.key,
    required this.session,
    required this.kind,
    required this.group,
    required this.sort,
    required this.spot,
  });
  final Session session;
  final ItemKind kind;
  final CategoryInfo group;
  final String sort;
  final ValueNotifier<ItemInfo?> spot;

  @override
  State<_GroupRow> createState() => _GroupRowState();
}

class _GroupRowState extends State<_GroupRow> {
  late final Future<List<ItemInfo>> _items = widget.session.library!.items(
    kind: widget.kind,
    category: widget.group.id,
    sort: widget.sort,
    limit: TitleRows.perRow,
    offset: 0,
  );

  void _all() => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ItemsScreen(
        session: widget.session,
        kind: widget.kind,
        group: widget.group,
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
        // Loading: the row's height already, so the list doesn't jump when it fills.
        if (items == null) return const SizedBox(height: 296);
        if (items.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            RowLabel(widget.group.label),
            spotRow(poster: true, [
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
            ]),
          ],
        );
      },
    );
  }
}
