// Browse one kind (Live TV, Movies, Series): the provider's groups (in the section's group order), then a group's
// items (paged, 100 at a time, more on scroll, in the section's item order) in the section's list mode, live channels
// with what's on now and next. Series open their episodes under their page's header, movies their page
// (details_screen.dart); everything else plays. Loading shows skeleton rows. A group's own search field searches the whole group in the
// core (section_search.dart), not just the rows loaded so far. On TV, movies and series show as rows (title_rows.dart),
// Live TV as three panes: groups | channels | details (_BrowseScreenState._panes).

import 'dart:async';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart' show NoVideoControls;

import '../l10n/gen/app_localizations.dart';
import '../services/downloads.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'details_screen.dart';
import 'downloads_screen.dart';
import 'group_menus.dart';
import 'home_screen.dart' show RowLabel, spotCard, spotRow;
import 'guide_screen.dart' show GuideDetails;
import 'recordings_screen.dart';
import 'remote_sheet.dart';
import '../refresh.dart';
import '../services/recordings.dart' show canRecord;
import 'item_tile.dart';
import 'list_modes.dart';
import 'logo.dart';
import 'now_playing_bar.dart' show NowPlayingBar;
import 'player_screen.dart';
import 'programme_text.dart';
import 'section_search.dart';
import 'title_rows.dart';
import 'update_settings.dart' show openOrShow;
import 'names.dart';

/// Plays an item, or opens a series' episodes or a movie's page ([page] false: a movie plays at once, as from
/// Continue watching). [channels]: the live channels around it (Up/Down in the player).
void openItem(
  BuildContext context,
  Session session,
  ItemInfo item, {
  List<ItemInfo>? channels,
  bool page = true,
}) {
  Future<void> play(ItemInfo item) =>
      Navigator.of(context).push(PlayerScreen.route(session, item));
  // Opened without a list (a programme, an episode): no zapping through an older list.
  if (item.kind == ItemKind.live) session.zapList = channels ?? const [];
  if (item.kind == ItemKind.series) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => EpisodesScreen(session: session, series: item),
      ),
    );
  } else if (item.kind == ItemKind.movie && page) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MovieScreen(
          session: session,
          movie: item,
          onPlay: play,
          playOn: (version) => PlayOnButton(session: session, item: version),
          // Where else it streams, then the film's collection (the closest relatives), then More like this.
          below: (details) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              WatchRow(session: session, item: item, after: details),
              CollectionRow(session: session, item: item, after: details),
              SimilarRow(session: session, item: item, after: details),
            ],
          ),
        ),
      ),
    );
  } else {
    play(item);
  }
}

class BrowseScreen extends StatefulWidget {
  const BrowseScreen({
    super.key,
    required this.session,
    required this.kind,
    this.entry,
    this.rows = false,
  });
  final Session session;
  final ItemKind kind;

  /// Movies and series as rows (title_rows.dart) instead of the group list: always on TV, elsewhere the section's
  /// view toggle (shell.dart, [groupsViewSetting]).
  final bool rows;

  /// The first group's focus (Favourites when there are any): where a remote enters the section (shell.dart).
  final FocusNode? entry;

  @override
  State<BrowseScreen> createState() => _BrowseScreenState();
}

/// Profile setting per section (movies, series): "groups" shows the group list instead of the rows (the default on
/// every form factor, owner decision A3).
String groupsViewSetting(ItemKind kind) => 'groups_view_${kind.name}';

/// The groups' order of [kind]'s section (provider order or by name), remembered per section.
ListSort groupSort(Session session, ItemKind kind) =>
    parseSort(session.library?.setting(key: sortSetting(kind, groups: true)));

/// A genre (the core's `genres`): one group across the provider's groups of the same clean name.
bool isGenre(String category) => category.startsWith('genre:');

/// A provider group narrowed to one genre or decade (core library.rs FACET): `facet:genre:Drama:<group id>`.
bool isFacet(String category) => category.startsWith('facet:');

/// Provider order under country headers: groups without a country first, then each country's groups together, the
/// countries in the order they first appear (a provider that mixes "DE | Sport" between AT groups still reads as two
/// blocks); within a block the provider's order stays. Free TV's groups ("free:", no country in their names) stay
/// last, where the catalogue has them, not with the provider's countryless groups. Unchanged when the groups name
/// fewer than two countries.
List<CategoryInfo> byCountry(List<CategoryInfo> groups) {
  final countries = <String>[];
  for (final g in groups) {
    if (!countries.contains(g.country)) countries.add(g.country);
  }
  if (countries.where((c) => c.isNotEmpty).length < 2) return groups;
  countries
    ..remove('')
    ..insert(0, '');
  bool free(CategoryInfo g) => g.id.startsWith('free:');
  return [
    for (final c in countries)
      ...groups.where((g) => g.country == c && !free(g)),
    ...groups.where(free),
  ];
}

/// Opens a random pick of [kind] (a movie or series not watched or started, leaning to the better rated; a channel, a
/// favourite when there are any: db::surprise in the core), or shows a short note when nothing is left to pick.
Future<void> surpriseMe(
  BuildContext context,
  Session session,
  ItemKind kind,
) async {
  final l10n = AppLocalizations.of(context);
  final pick = await session.library!.surprise(kind: kind);
  if (!context.mounted) return;
  if (pick == null) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(l10n.surpriseNone)));
  } else {
    openItem(context, session, pick);
  }
}

/// Stores the groups' order for [kind] and notifies every list to reload.
void setGroupSort(Session session, ItemKind kind, ListSort sort) {
  session.library!.setSetting(
    key: sortSetting(kind, groups: true),
    value: sort.value,
  );
  session.groupsChanged();
}

/// The groups' sort, beside the section's search field (owner decision: no row of its own above the groups). A pick
/// is stored and every list reloads (Session.groupsChanged), so the BrowseScreen below shows the new order.
/// Surprise me, beside the groups' sort: uses [surpriseMe].
class SurpriseButton extends StatelessWidget {
  const SurpriseButton({super.key, required this.session, required this.kind});
  final Session session;
  final ItemKind kind;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return IconButton(
      key: Key('surprise.${kind.name}'),
      tooltip: l10n.surpriseMe,
      icon: Icon(Icons.casino_outlined, semanticLabel: l10n.surpriseMe),
      onPressed: () => surpriseMe(context, session, kind),
    );
  }
}

class GroupSortButton extends StatelessWidget {
  const GroupSortButton({super.key, required this.session, required this.kind});
  final Session session;
  final ItemKind kind;

  @override
  Widget build(BuildContext context) => Watch(
    listenable: session,
    value: () => groupSort(session, kind),
    builder: (context, sort) => SortButton(
      value: sort,
      options: sortOptions(kind, groups: true, xtream: false),
      onSelected: (s) => setGroupSort(session, kind, s),
    ),
  );
}

class _BrowseScreenState extends State<BrowseScreen> {
  Session get session => widget.session;
  ItemKind get kind => widget.kind;

  /// The groups, asked again only when the catalogue, the groups' order or the profile changed: the session notifies
  /// for much else (a sync's start and end, a guide refresh, the look).
  (Library, int, ListSort)? _groupsOf;
  late Future<List<CategoryInfo>> _groups;
  Future<List<CategoryInfo>> _loadGroups(ListSort sort) {
    final of = (session.library!, session.generation, sort);
    if (of != _groupsOf) {
      _groupsOf = of;
      final groups = of.$1.categories(kind: kind, sort: sort.value);
      // Under their country headers once here, not at every build (thousands of groups with some providers).
      _groups = sort == ListSort.provider ? groups.then(byCountry) : groups;
    }
    return _groups;
  }

  /// The pinned lists on top likewise: what plays, a saved place or a recording rebuilds the rows, but asks nothing.
  (Library, int, String, int, int)? _pinnedOf;
  late Future<List<List<ItemInfo>>> _pinned;
  Future<List<List<ItemInfo>>> _loadPinned(
    List<PinnedList> lists,
    String sort,
  ) {
    final of = (
      session.library!,
      session.generation,
      sort,
      session.favouritesChanged.value,
      session.watchlistChanged.value,
    );
    if (of != _pinnedOf) {
      _pinnedOf = of;
      _pinned = Future.wait([for (final p in lists) p.load(of.$1, kind, sort)]);
    }
    return _pinned;
  }

  /// TV, Live TV: three panes (owner decision), groups | the shown group's channels | the focused channel's details
  /// with the running stream above them. Focus on a group shows it after a short pause (scrolling past groups
  /// loads none); OK or Right goes into its channels, onto the playing one when it is there; Left comes back.
  bool get _panes => kind == ItemKind.live && TvScope.of(context);
  CategoryInfo? _shown;

  /// The group row with the focus (Right enters it at once, before its preview shows).
  CategoryInfo? _focusedGroup;
  Timer? _preview;
  final _channels = FocusNode(skipTraversal: true, canRequestFocus: false);

  /// Each group row's focus (the first is [BrowseScreen.entry] when given): where Left from the channels returns.
  final Map<String, FocusNode> _groupFocus = {};
  FocusNode _groupNode(int i, String id) => i == 0 && widget.entry != null
      ? widget.entry!
      : _groupFocus.putIfAbsent(id, FocusNode.new);

  @override
  void dispose() {
    _preview?.cancel();
    _channels.dispose();
    for (final n in _groupFocus.values) {
      n.dispose();
    }
    super.dispose();
  }

  /// Shows [group]'s channels and moves the focus into them, onto the playing channel when it is among them.
  void _enterChannels(CategoryInfo group) {
    _preview?.cancel();
    if (_shown?.id != group.id) setState(() => _shown = group);
    final playing = 'item.${session.nowPlaying.value?.key}';
    enterPane(
      _channels,
      prefer: (n) => _rowOf(n) == playing,
      only: (n) => _rowOf(n) != null,
    );
  }

  /// The channel row [n] sits in (`item.<key>`), null for the header's buttons and a row's ⋮ (`item.menu.<key>`).
  static String? _rowOf(FocusNode n) {
    final row = keyedAncestor(n, 'item.');
    return row == null || row.startsWith('item.menu.') ? null : row;
  }

  @override
  Widget build(BuildContext context) {
    // Movies and series as rows of posters (title_rows.dart): on TV always, elsewhere unless the toggle picked groups.
    if (kind != ItemKind.live && (TvScope.of(context) || widget.rows)) {
      return TitleRows(session: session, kind: kind);
    }
    final l10n = AppLocalizations.of(context);
    return Watch(
      listenable: session,
      value: () =>
          (session.library, session.generation, groupSort(session, kind)),
      builder: (context, of) {
        final (lib, _, sort) = of;
        if (lib == null) return const SizedBox.shrink(); // the account is going
        final groups = _loadGroups(sort);
        return FutureBuilder<List<CategoryInfo>>(
          key: ValueKey((session.generation, sort)),
          future: groups,
          builder: (context, snap) {
            if (snap.hasError) {
              return EmptyState(
                l10n.syncFailed('${snap.error}'),
                icon: Icons.cloud_off,
                action: (l10n.retry, session.sync),
              );
            }
            // In provider order the groups stand under country headers (byCountry); sorted by name, each keeps its
            // country as a pill instead.
            final headers = sort == ListSort.provider;
            final list = snap.data;
            if (list == null) {
              return ListView(
                children: [for (var i = 0; i < 8; i++) const SkeletonRow()],
              );
            }
            if (list.isEmpty) {
              return Watch(
                listenable: session,
                value: () => session.syncing,
                builder: (context, syncing) => EmptyState(
                  syncing ? l10n.syncing : l10n.browseEmpty,
                  action: syncing ? null : (l10n.settingsSyncNow, session.sync),
                ),
              );
            }
            // The favourites of this section come first, as a group of their own (when there are any; owner
            // decision: above everything), then My list on movies and series; below them movies and series show
            // what was left part-way (refreshed whenever playback starts or stops), TV its recordings.
            final lists = [
              PinnedList.favourites,
              if (kind != ItemKind.live) PinnedList.watchlist,
            ];
            return ListenableBuilder(
              listenable: Listenable.merge([
                session.favouritesChanged,
                session.watchlistChanged,
                session.nowPlaying,
                session.progressChanged,
                session.watchedChanged,
                session.recordings,
              ]),
              builder: (context, _) {
                final itemSort =
                    lib.setting(key: sortSetting(kind, groups: false)) ??
                    ListSort.provider.value;
                return FutureBuilder<List<List<ItemInfo>>>(
                  future: _loadPinned(lists, itemSort),
                  builder: (context, loaded) {
                    final phone = phoneLayout(context);
                    final theme = Theme.of(context);
                    final scheme = theme.colorScheme;
                    final text = theme.textTheme;
                    Widget groupCard(Widget child) => Card(
                      margin: const EdgeInsets.symmetric(
                        horizontal: Tokens.space * 2,
                        vertical: Tokens.space / 2,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: child,
                    );
                    final pinned = [
                      for (final (i, p) in lists.indexed)
                        if (loaded.data?[i] case final items?
                            when items.isNotEmpty)
                          (p, items),
                    ];
                    // The pinned list a row shows (the first rows), or null for a provider's or own group.
                    PinnedList? pinnedAt(int i) =>
                        i < pinned.length ? pinned[i].$1 : null;
                    List<ItemInfo>? pinnedItemsAt(int i) =>
                        i < pinned.length ? pinned[i].$2 : null;
                    final all = [
                      for (final (p, items) in pinned)
                        CategoryInfo(
                          id: p.groupId,
                          name: p.label(l10n),
                          count: items.length,
                        ),
                      ...list,
                    ];
                    final resume = kind == ItemKind.live
                        ? null
                        : ContinueRow(session: session, kind: kind);
                    // TV: the recordings, once there are any, above the groups; movies and series: continue watching.
                    // (The groups' sort sits beside the search field: GroupSortButton.)
                    // (Series rules too: their list lives there, the only one on iOS, which doesn't record.)
                    final recordings =
                        kind == ItemKind.live &&
                        ((canRecord && session.recordings.list().isNotEmpty) ||
                            (session.library?.seriesRules().isNotEmpty ??
                                false));
                    final recordingsTile = recordings
                        ? ListTile(
                            key: const Key('browse.recordings'),
                            leading: const Icon(Icons.video_library_outlined),
                            title: Text(
                              canRecord ? l10n.recordings : l10n.seriesRules,
                            ),
                            onTap: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) =>
                                    RecordingsScreen(session: session),
                              ),
                            ),
                          )
                        : null;
                    final header = recordingsTile != null
                        ? (phone ? groupCard(recordingsTile) : recordingsTile)
                        : resume;
                    // On phones in Live TV, the On now row sits above everything else without shifting the
                    // pinned/header/group index math (offset via [lead]).
                    final onNow = phone && kind == ItemKind.live;
                    final lead = onNow ? 1 : 0;
                    // Rows (after [lead]): the pinned lists (Favourites, My list), the header, then the rest of all.
                    final at = pinned.length;
                    // The group whose channels show: a group that left (hidden, emptied) falls back to the first.
                    final shownGroup =
                        all.where((g) => g.id == _shown?.id).firstOrNull ??
                        all.first;
                    final groups = LayoutBuilder(
                      builder: (context, constraints) {
                        // Cap channel-logo previews at 40 % of the card row so narrow (320 px) screens keep the title readable.
                        final logosWidth = phone
                            ? (constraints.maxWidth - Tokens.space * 4).clamp(
                                    0.0,
                                    double.infinity,
                                  ) *
                                  0.4
                            : 0.0;
                        return ListView.builder(
                          itemCount:
                              lead + all.length + (header == null ? 0 : 1),
                          itemBuilder: (context, raw) {
                            if (onNow && raw == 0) {
                              return OnNowRow(
                                key: const Key('browse.onNow'),
                                session: session,
                              );
                            }
                            final row = raw - lead;
                            if (header != null && row == at) return header;
                            final i = header != null && row > at
                                ? row - 1
                                : row;
                            Future<void> open() async {
                              await Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => ItemsScreen(
                                    session: session,
                                    kind: kind,
                                    group: all[i],
                                    pinned: pinnedAt(i),
                                  ),
                                ),
                              );
                              // The group's sort button may have changed the order On now and the logos follow.
                              if (mounted) setState(() {});
                            }

                            final menu = pinnedAt(i) != null
                                ? null
                                : () => showGroupMenu(
                                    context,
                                    session,
                                    kind,
                                    all[i],
                                    list,
                                  );
                            final panes = _panes;
                            final shown = shownGroup;
                            final tile = ListTile(
                              focusNode: panes
                                  ? _groupNode(i, all[i].id)
                                  : i == 0
                                  ? widget.entry
                                  : null,
                              selected: panes && shown.id == all[i].id,
                              onFocusChange: panes
                                  ? (on) {
                                      _preview?.cancel();
                                      if (on) _focusedGroup = all[i];
                                      if (on && shown.id != all[i].id) {
                                        _preview = Timer(
                                          const Duration(milliseconds: 300),
                                          () {
                                            if (mounted) {
                                              setState(() => _shown = all[i]);
                                            }
                                          },
                                        );
                                      }
                                    }
                                  : null,
                              key: switch (pinnedAt(i)) {
                                final p? => Key('browse.${p.name}'),
                                null => null,
                              },
                              leading: pinnedAt(i) != null
                                  ? Icon(pinnedAt(i)!.icon)
                                  : isOwnGroup(all[i].id)
                                  ? const Icon(Icons.folder_outlined)
                                  // The country the clean name dropped ("VOD AT | Drama": AT), where no header names it.
                                  : !headers && all[i].country.isNotEmpty
                                  ? Pill(all[i].country)
                                  : null,
                              title: phone
                                  ? Text(
                                      all[i].label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: text.titleMedium?.copyWith(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    )
                                  : Text(all[i].label),
                              subtitle: phone
                                  ? Text(
                                      kind == ItemKind.live
                                          ? l10n.channelCount(all[i].count)
                                          : l10n.titleCount(all[i].count),
                                      style: text.bodySmall?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    )
                                  : null,
                              trailing: phone
                                  ? (kind == ItemKind.live
                                        ? _GroupLogos(
                                            key: ValueKey((
                                              session.generation,
                                              all[i].id,
                                              itemSort,
                                            )),
                                            library: lib,
                                            kind: kind,
                                            groupId: all[i].id,
                                            sort: itemSort,
                                            items: pinnedItemsAt(i),
                                            maxWidth: logosWidth,
                                          )
                                        : null)
                                  : Text('${all[i].count}'),
                              onTap: panes
                                  ? () => _enterChannels(all[i])
                                  : open,
                              onLongPress: menu,
                            );
                            // A country's first group carries its header (in provider order only; see byCountry).
                            final country = all[i].country;
                            final heading =
                                headers &&
                                country.isNotEmpty &&
                                (i == 0 || all[i - 1].country != country);
                            final wrapped = menu == null
                                ? tile
                                : LongOk(
                                    onTap: panes
                                        ? () => _enterChannels(all[i])
                                        : open,
                                    onLong: menu,
                                    child: tile,
                                  );
                            final entry = phone ? groupCard(wrapped) : wrapped;
                            if (!heading) return entry;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                SectionLabel(
                                  country,
                                  key: Key('browse.country.$country'),
                                ),
                                entry,
                              ],
                            );
                          },
                        );
                      },
                    );
                    if (!_panes) return groups;
                    final shown = shownGroup;
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 200,
                          child: TvPaneList(
                            onRight: () => _enterChannels(
                              all
                                      .where((g) => g.id == _focusedGroup?.id)
                                      .firstOrNull ??
                                  shown,
                            ),
                            child: groups,
                          ),
                        ),
                        Expanded(
                          child: TvPane(
                            focusNode: _channels,
                            // A group that moved to the top has the entry's node now; its own is detached.
                            back: () =>
                                _groupFocus[shown.id]?.context?.mounted == true
                                ? _groupFocus[shown.id]
                                : widget.entry,
                            child: ItemsScreen(
                              key: ValueKey(shown.id),
                              session: session,
                              kind: kind,
                              group: shown,
                              pinned: pinnedAt(all.indexOf(shown)),
                              embedded: true,
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                );
              },
            );
          },
        );
      },
    );
  }
}

/// Up to four preview logos for a live group card on phones, right-aligned inside a fixed-width box so rows never
/// jump while loading or on error. Pinned lists pass their already-loaded [items]; other groups load once in
/// initState and refresh only when the caller's key changes (session generation, group id or sort).
class _GroupLogos extends StatefulWidget {
  const _GroupLogos({
    super.key,
    required this.library,
    required this.kind,
    required this.groupId,
    required this.sort,
    required this.maxWidth,
    this.items,
  });

  final Library library;
  final ItemKind kind;
  final String groupId;
  final String sort;
  final double maxWidth;
  final List<ItemInfo>? items;

  static const _max = 4;
  static const _size = Tokens.space * 4;
  static const _gap = Tokens.space / 2;

  @override
  State<_GroupLogos> createState() => _GroupLogosState();
}

class _GroupLogosState extends State<_GroupLogos> {
  Future<List<ItemInfo>>? _future;

  @override
  void initState() {
    super.initState();
    if (widget.items == null) {
      _future = widget.library.items(
        kind: widget.kind,
        category: widget.groupId,
        sort: widget.sort,
        limit: _GroupLogos._max,
        offset: 0,
      );
    }
  }

  Widget _row(List<ItemInfo> items, int slots, double width) {
    final shown = items.take(slots).toList();
    return SizedBox(
      width: width,
      height: _GroupLogos._size,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          for (var i = 0; i < shown.length; i++) ...[
            if (i > 0) const SizedBox(width: _GroupLogos._gap),
            Logo.item(shown[i], size: _GroupLogos._size),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final slots =
        ((widget.maxWidth + _GroupLogos._gap) ~/
                (_GroupLogos._size + _GroupLogos._gap))
            .clamp(0, _GroupLogos._max);
    if (slots == 0) return const SizedBox.shrink();
    final width = slots * _GroupLogos._size + (slots - 1) * _GroupLogos._gap;
    if (widget.items case final items?) return _row(items, slots, width);
    return FutureBuilder<List<ItemInfo>>(
      future: _future,
      builder: (context, snap) => snap.hasData
          ? _row(snap.data!, slots, width)
          : SizedBox(width: width, height: _GroupLogos._size),
    );
  }
}

/// Live TV on phones: favourite channels (else recently watched) with what is on now, shown above the groups.
/// Shows nothing when both are empty. Rebuilt by the parent's listeners; FutureBuilder retains prior data while
/// reloading so the row does not flash. Stateful only to own and dispose the notifier [spotCard] requires.
class OnNowRow extends StatefulWidget {
  const OnNowRow({super.key, required this.session});
  final Session session;

  static const _limit = 20;

  @override
  State<OnNowRow> createState() => _OnNowRowState();
}

class _OnNowRowState extends State<OnNowRow> {
  final _spot = ValueNotifier<ItemInfo?>(null);
  late Future<(List<ItemInfo>, Map<String, NowNext>)> _future = _load();

  Future<(List<ItemInfo>, Map<String, NowNext>)> _load() async {
    final lib = widget.session.library!;
    final favs = await lib.favourites(
      kinds: const [ItemKind.live],
      sort:
          lib.setting(key: sortSetting(ItemKind.live, groups: false)) ??
          ListSort.provider.value,
    );
    final channels = favs.isNotEmpty
        ? favs
        : await lib.recentChannels(limit: OnNowRow._limit);
    if (channels.isEmpty) {
      return (const <ItemInfo>[], const <String, NowNext>{});
    }
    final keys = [for (final c in channels) c.key];
    final rows = await lib.nowNext(keys: keys);
    return (channels, {for (var i = 0; i < keys.length; i++) keys[i]: rows[i]});
  }

  @override
  void didUpdateWidget(OnNowRow old) {
    super.didUpdateWidget(old);
    _future = _load();
  }

  @override
  void dispose() {
    _spot.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return FutureBuilder<(List<ItemInfo>, Map<String, NowNext>)>(
      future: _future,
      builder: (context, snap) {
        final data = snap.data;
        if (data == null || data.$1.isEmpty) return const SizedBox.shrink();
        final (channels, nowNext) = data;
        return spotRow(label: RowLabel(l10n.onNow), poster: false, [
          for (final c in channels)
            spotCard(
              context,
              widget.session,
              _spot,
              c,
              channels: channels,
              nowNext: nowNext[c.key],
            ),
        ]);
      },
    );
  }
}

/// Continue watching (movies, series): started, unfinished movies or episodes as a row of tiles with how far they
/// got, last watched first; a tile continues where it was left. Shows nothing until something was started.
class ContinueRow extends StatelessWidget {
  const ContinueRow({super.key, required this.session, required this.kind});
  final Session session;
  final ItemKind kind;

  static const _limit = 20;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    return FutureBuilder<List<ResumeItem>>(
      future: session.library!.continueWatching(
        kinds: sectionKinds(sectionOf(kind)),
        limit: _limit,
      ),
      builder: (context, snap) {
        final rows = snap.data ?? const [];
        if (rows.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SectionLabel(l10n.continueWatching),
            SizedBox(
              height: 200,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.all(Tokens.space),
                children: [
                  for (final r in rows)
                    SizedBox(
                      width: 130,
                      child: Builder(
                        builder: (context) {
                          void open() =>
                              openItem(context, session, r.item, page: false);
                          void menu() => showContinueMenu(context, session, r);
                          return LongOk(
                            onTap: open,
                            onLong: menu,
                            child: Card(
                              key: Key('continue.${r.item.key}'),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: open,
                                onLongPress: menu,
                                onSecondaryTap: menu,
                                child: Column(
                                  children: [
                                    Expanded(
                                      child: LayoutBuilder(
                                        builder: (context, c) => Logo.item(
                                          r.item,
                                          size: c.maxWidth,
                                          fill: true,
                                        ),
                                      ),
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.all(
                                        Tokens.space / 2,
                                      ),
                                      child: Text(
                                        r.label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        textAlign: TextAlign.center,
                                        style: text.bodySmall,
                                      ),
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        Tokens.space / 2,
                                        0,
                                        Tokens.space / 2,
                                        Tokens.space / 2,
                                      ),
                                      child: ResumeLine(
                                        position: r.position,
                                        duration: r.duration,
                                        label: continueLine(l10n, r),
                                        center: true,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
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
}

/// A section's own lists, shown as groups above the provider's: Favourites (every section) and My list (movies and
/// series). Their items come all at once from the list, and an item taken off leaves at once.
enum PinnedList {
  favourites(Icons.star, ''),
  // Not a provider's id (numbers) nor an own group's (isOwnGroup): the groups' focus and panes key by id.
  watchlist(Icons.bookmark, '~watchlist');

  const PinnedList(this.icon, this.groupId);
  final IconData icon;
  final String groupId;

  String label(AppLocalizations l10n) => switch (this) {
    favourites => l10n.favourites,
    watchlist => l10n.watchlist,
  };

  /// The list's items of [kind]'s section in the section's item [sort].
  Future<List<ItemInfo>> load(Library lib, ItemKind kind, String sort) {
    final kinds = sectionKinds(sectionOf(kind));
    return switch (this) {
      favourites => lib.favourites(kinds: kinds, sort: sort),
      watchlist => lib.watchlist(kinds: kinds, sort: sort),
    };
  }

  Set<String> keys(Session session) => switch (this) {
    favourites => session.favourites,
    watchlist => session.watchlist,
  };
}

class ItemsScreen extends StatefulWidget {
  const ItemsScreen({
    super.key,
    required this.session,
    required this.kind,
    required this.group,
    this.pinned,
    this.embedded = false,
    this.sort,
  });
  final Session session;
  final ItemKind kind;
  final CategoryInfo group;

  /// An order to start in instead of the section's remembered one (a library page's "Newest" row: newest first);
  /// the sort button still changes and remembers it.
  final String? sort;

  /// TV Live TV's middle pane (BrowseScreen): no page of its own, a header row instead of the app bar, and no
  /// group search (the section's search sits above the panes).
  final bool embedded;

  /// The section's Favourites or My list group (its items come from that list, all at once), or null.
  final PinnedList? pinned;

  @override
  State<ItemsScreen> createState() => _ItemsScreenState();
}

class _ItemsScreenState extends State<ItemsScreen> {
  static const page = 100;
  final List<ItemInfo> _items = [];
  bool _loading = false;
  bool _done = false;
  Object? _error;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();

  /// What is on for the loaded live items; refreshed every minute (progress, the next programme) and after each
  /// guide import.
  final Map<String, NowNext> _nowNext = {};
  VisibleTicker? _tick;
  int _guideSeen = 0;

  late ListMode _mode = parseListMode(
    widget.session.library!.setting(key: listModeSetting(widget.kind)),
    widget.kind,
  );

  /// The items' order, remembered per section (the Favourites group and zapping follow it).
  late ListSort _sort = parseSort(
    widget.sort ??
        widget.session.library!.setting(
          key: sortSetting(widget.kind, groups: false),
        ),
  );

  /// The A–Z rail (by name only): each first letter and the offset its titles start at (core group_letters), and
  /// where the loaded stretch starts. A letter restarts the list there instead of loading everything before it;
  /// the rail stays to jump back.
  List<LetterInfo> _letters = const [];
  int _base = 0;

  /// Counts the rail's jumps: a page asked before one is stale even when the same letter was picked again.
  int _jumps = 0;

  bool get _rail =>
      widget.pinned == null &&
      !widget.embedded &&
      !_own &&
      widget.kind != ItemKind.live &&
      _sort == ListSort.nameAsc &&
      _letters.length > 1;

  Future<void> _loadLetters() async {
    if (widget.kind == ItemKind.live || widget.pinned != null || _own) return;
    final letters = await widget.session.library!.groupLetters(
      kind: widget.kind,
      category: widget.group.id,
    );
    if (mounted) setState(() => _letters = letters);
  }

  void _jump(LetterInfo l) {
    setState(() {
      _base = l.offset;
      _jumps++;
      _items.clear();
      _done = false;
      _loading = false;
      _error = null;
    });
    _more();
  }

  @override
  void initState() {
    super.initState();
    _guideSeen = widget.session.guideGeneration;
    widget.session.addListener(_onSession);
    widget.session.orderChanged.addListener(_reload);
    _tick = VisibleTicker(const Duration(minutes: 1), _refreshNowNext);
    _more();
    _loadLetters();
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSession);
    widget.session.orderChanged.removeListener(_reload);
    _tick?.cancel();
    _search.dispose();
    _searchFocus.dispose();
    _focused.dispose();
    super.dispose();
  }

  void _onSession() {
    if (widget.session.guideGeneration != _guideSeen) {
      _guideSeen = widget.session.guideGeneration;
      _refreshNowNext();
    }
  }

  bool get _own => isOwnGroup(widget.group.id);

  /// [_reload] was asked for while a page loaded: [_more] does it once the page is in.
  bool _reloadAfter = false;

  /// A name, the order or the own groups changed: the same stretch again, so the list stays where it is.
  Future<void> _reload() async {
    if (widget.pinned != null) return;
    if (_loading) {
      _reloadAfter = true; // the page on its way may still be the old state
      return;
    }
    final sort = _sort;
    final jumps = _jumps;
    final base = _base;
    final again = await widget.session.library!.items(
      kind: widget.kind,
      category: widget.group.id,
      sort: sort.value,
      limit: _items.length < page ? page : _items.length,
      offset: base,
    );
    if (!mounted || sort != _sort || jumps != _jumps) return;
    setState(() {
      _items
        ..clear()
        ..addAll(again);
    });
  }

  Future<void> _nowNextFor(List<ItemInfo> items) async {
    if (widget.kind != ItemKind.live || items.isEmpty) return;
    final keys = [for (final i in items) i.key];
    final rows = await widget.session.library!.nowNext(keys: keys);
    if (!mounted) return;
    setState(() {
      for (var i = 0; i < keys.length; i++) {
        _nowNext[keys[i]] = rows[i];
      }
    });
  }

  Future<void> _refreshNowNext() => _nowNextFor(List.of(_items));

  Future<void> _more() async {
    if (_loading || _done) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    final lib = widget.session.library!;
    final sort = _sort;
    final jumps = _jumps;
    final pinned = widget.pinned;
    final List<ItemInfo> next;
    try {
      next = pinned != null
          ? await pinned.load(lib, widget.kind, sort.value)
          : await lib.items(
              kind: widget.kind,
              category: widget.group.id,
              sort: sort.value,
              limit: page,
              offset: _base + _items.length,
            );
    } catch (e) {
      // Reset _loading so Retry can ask for this page again instead of leaving a stuck skeleton.
      if (!mounted || sort != _sort || jumps != _jumps) return;
      setState(() {
        _loading = false;
        _error = e;
      });
      return;
    }
    // The order or the rail's letter changed while this page loaded: the list started over, this page is stale.
    if (!mounted || sort != _sort || jumps != _jumps) return;
    setState(() {
      _items.addAll(next);
      _done = pinned != null || next.length < page;
      _loading = false;
    });
    if (_reloadAfter) {
      _reloadAfter = false;
      unawaited(_reload());
    }
    await _nowNextFor(next);
  }

  /// The list bar's toggle: the next mode, remembered for this section (the same setting as Settings → Lists).
  void _nextMode() {
    final m = ListMode.values[(_mode.index + 1) % ListMode.values.length];
    widget.session.library!.setSetting(
      key: listModeSetting(widget.kind),
      value: m.name,
    );
    setState(() => _mode = m);
  }

  /// The sort button: remembered for this section, and the list starts over in the new order.
  void _setSort(ListSort s) {
    widget.session.library!.setSetting(
      key: sortSetting(widget.kind, groups: false),
      value: s.value,
    );
    setState(() {
      _sort = s;
      _base = 0;
      _items.clear();
      _done = false;
      _loading = false;
      _error = null;
    });
    _more();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final next = ListMode.values[(_mode.index + 1) % ListMode.values.length];
    final actions = [
      SortButton(
        value: _sort,
        options: sortOptions(
          widget.kind,
          groups: false,
          xtream: widget.session.profile?.source == SourceKind.xtream,
        ),
        onSelected: _setSort,
      ),
      IconButton(
        key: const Key('list.mode'),
        tooltip: listModeLabel(l10n, next),
        icon: Icon(listModeIcon(next)),
        onPressed: _nextMode,
      ),
    ];
    final list = ListenableBuilder(
      listenable: Listenable.merge([
        widget.session.favouritesChanged,
        widget.session.watchlistChanged,
        widget.session.watchedChanged,
      ]),
      builder: (context, _) {
        // In Favourites or My list, an item taken off leaves the list at once.
        final shown = switch (widget.pinned) {
          final p? => [
            for (final i in _items)
              if (p.keys(widget.session).contains(i.key)) i,
          ],
          null => _items,
        };
        if (shown.isEmpty && _error != null) {
          return EmptyState(
            l10n.syncFailed('$_error'),
            icon: Icons.cloud_off,
            action: (l10n.retry, _more),
          );
        }
        if (shown.isEmpty && !_loading) {
          return EmptyState(l10n.groupEmpty);
        }
        return _withRail(
          context,
          _withDetails(
            context,
            ItemsView(
              // A letter starts a fresh list (scrolled to its top).
              key: ValueKey(_base),
              // Embedded, the focus stays on the groups until OK or Right.
              autofocusFirst: TvScope.of(context) && !widget.embedded,
              onFocusItem: _details ? (it) => _focused.value = it : null,
              watched: widget.session.watched,
              resumes: widget.session.resumes,
              mode: _mode,
              items: shown,
              nowNext: _nowNext,
              now: DateTime.now(),
              loading: _loading,
              onNearEnd: _error == null ? _more : null,
              trailing: [
                if (_error != null)
                  SliverToBoxAdapter(
                    child: EmptyState(
                      l10n.syncFailed('$_error'),
                      icon: Icons.cloud_off,
                      action: (l10n.retry, _more),
                    ),
                  ),
              ],
              favourites: widget.session.favourites,
              onFavourite: widget.session.toggleFavourite,
              menu: (it) => itemMenu(
                context,
                widget.session,
                it,
                // Moving shows only in the group's own order.
                group: _own && _sort == ListSort.provider
                    ? (
                        id: widget.group.id,
                        keys: [for (final i in _items) i.key],
                      )
                    : null,
              ),
              onTap: (it) => openItem(
                context,
                widget.session,
                it,
                channels: widget.kind == ItemKind.live ? List.of(_items) : null,
              ),
            ),
          ),
        );
      },
    );
    if (widget.embedded) {
      return Column(
        children: [
          Row(
            children: [
              const SizedBox(width: Tokens.space * 2),
              Expanded(
                child: Text(
                  widget.group.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              ...actions,
            ],
          ),
          Expanded(child: list),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(widget.group.label), actions: actions),
      body: TypeToSearch(
        focus: _searchFocus,
        field: _search,
        child: SectionSearch(
          session: widget.session,
          section: sectionOf(widget.kind),
          controller: _search,
          focus: _searchFocus,
          // The pinned lists, own groups and genres span several groups: their search covers the section.
          group:
              widget.pinned != null ||
                  _own ||
                  isGenre(widget.group.id) ||
                  isFacet(widget.group.id)
              ? null
              : widget.group,
          child: list,
        ),
      ),
    );
  }

  /// The A–Z rail at the right of the titles sorted by name: a tap, click or OK on a letter jumps there (on a TV
  /// Right from the last column reaches it); the letter of the shown stretch is marked.
  Widget _withRail(BuildContext context, Widget list) {
    if (!_rail) return list;
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final current = _letters.lastWhere(
      (l) => l.offset <= _base,
      orElse: () => _letters.first,
    );
    return Row(
      children: [
        Expanded(child: list),
        SizedBox(
          width: 40,
          child: ListView(
            key: const Key('items.rail'),
            padding: const EdgeInsets.symmetric(vertical: Tokens.space),
            children: [
              for (final l in _letters)
                Tooltip(
                  message: l10n.libraryJump(l.letter),
                  child: InkWell(
                    key: Key('items.rail.${l.letter}'),
                    borderRadius: BorderRadius.circular(Tokens.radius),
                    onTap: () => _jump(l),
                    child: SizedBox(
                      height: 32,
                      child: Center(
                        child: Text(
                          l.letter,
                          style: Theme.of(context).textTheme.labelLarge
                              ?.copyWith(
                                color: identical(l, current)
                                    ? scheme.primary
                                    : null,
                                fontWeight: identical(l, current)
                                    ? FontWeight.w800
                                    : null,
                              ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// TV, channels (TiviMate): the focused channel's programme beside the list, now in full and what's next.
  bool get _details => widget.kind == ItemKind.live && TvScope.of(context);

  /// A notifier, so a step in the list rebuilds the pane beside it and not the list.
  final _focused = ValueNotifier<ItemInfo?>(null);

  Widget _withDetails(BuildContext context, Widget list) {
    if (!_details) return list;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: list),
        SizedBox(
          width: 260,
          child: ValueListenableBuilder(
            valueListenable: _focused,
            builder: (context, channel, _) => _channelDetails(context, channel),
          ),
        ),
      ],
    );
  }

  Widget _channelDetails(BuildContext context, ItemInfo? channel) {
    final nn = channel == null ? null : _nowNext[channel.key];
    final next = nn?.next;
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    return Padding(
      padding: const EdgeInsets.all(Tokens.space * 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The three panes: the running stream above the details, the same controller as the player and
          // the now-playing bar (one stream, several views; no second player), shown when the bar is.
          if (widget.embedded)
            ListenableBuilder(
              listenable: NowPlayingBar.watch(widget.session),
              builder: (context, _) => !NowPlayingBar.shows(widget.session)
                  ? const SizedBox.shrink()
                  : Padding(
                      key: const Key('channels.picture'),
                      padding: const EdgeInsets.only(bottom: Tokens.space * 2),
                      child: AspectRatio(
                        aspectRatio: 16 / 9,
                        child: playerVideo(
                          widget.session.video,
                          controls: NoVideoControls,
                        ),
                      ),
                    ),
            ),
          if (channel != null)
            Expanded(
              child: Column(
                key: const Key('channels.details'),
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Flexible(
                    child: GuideDetails(
                      focused: (nn?.now, channel),
                      locale: locale,
                      now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
                      tags: widget.session.qualityTags,
                    ),
                  ),
                  if (next != null) ...[
                    const SizedBox(height: Tokens.space * 2),
                    Text(
                      '${l10n.programmeNext} · ${programmeWhen(l10n, locale, next)}',
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                    Text(
                      next.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class EpisodesScreen extends StatefulWidget {
  const EpisodesScreen({
    super.key,
    required this.session,
    required this.series,
  });
  final Session session;
  final ItemInfo series;

  @override
  State<EpisodesScreen> createState() => _EpisodesScreenState();
}

/// Where a series goes on: the started episode (the last one in order, when several), else the one after the last
/// watched, else the first; null when every episode up to the last is watched. The bool says whether anything was
/// watched or started ("Continue" rather than "Play").
(EpisodeInfo, bool)? nextEpisode(List<EpisodeInfo> eps, Set<String> watched) {
  if (eps.isEmpty) return null;
  final started = eps.where((e) => e.position > 0).lastOrNull;
  if (started != null) return (started, true);
  final last = eps.lastIndexWhere((e) => watched.contains(e.item.key));
  if (last == -1) return (eps.first, false);
  return last + 1 < eps.length ? (eps[last + 1], true) : null;
}

/// The series' page: its backdrop (with the muted trailer) and details (details_screen.dart), the Continue button,
/// season chips, then the season's episodes with TMDB's stills and plots and how far each got.
class _EpisodesScreenState extends State<EpisodesScreen> {
  Session get session => widget.session;
  ItemInfo get series => widget.series;
  late final Future<ItemDetails?> _details = session
      .tmdbKeyRead()
      .then<ItemDetails?>(
        (tmdb) => session.library!.details(key: series.key, tmdbKey: tmdb),
      )
      .catchError((Object _) => null);

  /// The episodes: first without TMDB (at once), then again once the page's details matched the series on TMDB
  /// (its seasons' names, plots and stills), and again when playback starts or stops (where each was left).
  List<EpisodeInfo>? _eps;
  Object? _error;
  int? _season;

  @override
  void initState() {
    super.initState();
    _load(tmdb: false);
    _details.then((_) => _load(tmdb: true));
    session.progressChanged.addListener(_reload);
  }

  @override
  void dispose() {
    session.progressChanged.removeListener(_reload);
    super.dispose();
  }

  void _reload() => _load(tmdb: true);

  Future<void> _load({required bool tmdb}) async {
    try {
      final eps = await session.library!.episodeGuide(
        seriesKey: series.key,
        tmdbKey: tmdb ? session.tmdbKey : null,
      );
      if (!mounted) return;
      setState(() => _eps = eps);
      // Loading the guide settles the series' Finished mark (core refresh_finished: new episodes, imported marks):
      // the rows behind follow when it moved.
      final lib = session.library!;
      if (lib.watchedKeys().contains(series.key) !=
          session.watched.contains(series.key)) {
        session.reloadWatched();
      }
    } catch (e) {
      // A later load that fails keeps the list already shown.
      if (mounted && _eps == null) setState(() => _error = e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    // The preview runs only while this page is on top (the player covers it after an episode's tap); ModalRoute.of
    // rebuilds this when that changes.
    final onTop = ModalRoute.of(context)?.isCurrent ?? true;
    final eps = _eps;
    return Scaffold(
      // The picture's colour washes the page instead of the backdrop's (PosterTint).
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: FutureBuilder<ItemDetails?>(
        future: _details,
        builder: (context, details) => ValueListenableBuilder<int>(
          valueListenable: session.watchedChanged,
          builder: (context, _, _) {
            final next = eps == null ? null : nextEpisode(eps, session.watched);
            final seasons = {for (final e in eps ?? const []) e.season}
                .toList();
            // The season shown: the one picked, else the one Continue points into, else the first.
            final season =
                _season ?? next?.$1.season ?? seasons.firstOrNull ?? 0;
            return PosterTint(
              url: series.logo,
              child: TitlePage(
                expandedHeight: 280,
                title: Text(series.label),
                item: series,
                details: details.data,
                backdrop: DetailsBackdrop(
                  session: session,
                  item: series,
                  details: details.data,
                  active: onTop,
                  controlsTop: phoneLayout(context)
                      ? MediaQuery.paddingOf(context).top +
                            kToolbarHeight +
                            Tokens.space
                      : null,
                  fallback: _Backdrop(item: series),
                ),
                head: [
                  if (next case (final e, final going))
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Tokens.space * 2,
                        Tokens.space * 2,
                        Tokens.space * 2,
                        0,
                      ),
                      child: ButtonRow(
                        children: [
                          FilledButton.icon(
                            key: const Key('series.continue'),
                            icon: const Icon(Icons.play_arrow),
                            label: Text(
                              going
                                  ? l10n.episodeContinue(e.season, e.number)
                                  : l10n.episodePlay(e.season, e.number),
                            ),
                            onPressed: () => openItem(context, session, e.item),
                          ),
                        ],
                      ),
                    ),
                  if (details.data != null)
                    DetailsInfo(
                      session: session,
                      item: series,
                      details: details.data,
                    ),
                ],
                slivers: [
                  // Above the episodes: a long series would push them out of reach below.
                  SliverToBoxAdapter(
                    child: WatchRow(
                      session: session,
                      item: series,
                      after: _details,
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: SimilarRow(
                      session: session,
                      item: series,
                      after: _details,
                    ),
                  ),
                  if (seasons.length > 1)
                    SliverToBoxAdapter(
                      child: SizedBox(
                        height: 56,
                        child: ListView(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(
                            horizontal: Tokens.space * 2,
                            vertical: Tokens.space,
                          ),
                          children: [
                            for (final n in seasons)
                              Padding(
                                padding: const EdgeInsets.only(
                                  right: Tokens.space,
                                ),
                                child: ChoiceChip(
                                  key: Key('season.$n'),
                                  label: Text(l10n.seasonN(n)),
                                  selected: n == season,
                                  onSelected: (_) =>
                                      setState(() => _season = n),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  if (eps != null && eps.isNotEmpty)
                    SliverToBoxAdapter(
                      child: SeriesDownloads(
                        session: session,
                        series: series,
                        season: season,
                        episodes: [
                          for (final e in eps)
                            if (seasons.length < 2 || e.season == season) e,
                        ],
                      ),
                    ),
                  if (_error != null)
                    SliverFillRemaining(
                      child: EmptyState(
                        l10n.syncFailed('$_error'),
                        icon: Icons.cloud_off,
                      ),
                    )
                  else if (eps == null)
                    SliverList.builder(
                      itemCount: 6,
                      itemBuilder: (_, _) => const SkeletonRow(),
                    )
                  else if (eps.isEmpty)
                    SliverFillRemaining(child: EmptyState(l10n.episodesEmpty))
                  else
                    SliverList.list(
                      children: [
                        for (final e in eps)
                          if (seasons.length < 2 || e.season == season)
                            EpisodeTile(
                              episode: e,
                              onTap: () => openItem(context, session, e.item),
                              watched: session.watched.contains(e.item.key),
                              onWatched: () => session.toggleWatched(e.item),
                              download: DownloadButton(
                                session: session,
                                itemKey: e.item.key,
                                info: () =>
                                    Downloads.episode(e, series: series.label),
                              ),
                            ),
                      ],
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// "More like this" on a movie's or series' page: TMDB's recommendations that the catalogue has, as poster tiles
/// (Home's row look), asked once [after] (the page's details load, which caches TMDB's answer) is done. Nothing
/// shows without a TMDB key, before TMDB answered, or when none of them is in the catalogue.
class SimilarRow extends StatelessWidget {
  const SimilarRow({
    super.key,
    required this.session,
    required this.item,
    required this.after,
  });
  final Session session;
  final ItemInfo item;
  final Future<Object?> after;

  @override
  Widget build(BuildContext context) => _TitlesRow(
    key: const Key('details.similar'),
    session: session,
    load: (l10n) => after
        .then((_) => session.library!.similar(key: item.key))
        .then((items) => (l10n.moreLikeThis, items)),
  );
}

/// The device's country ("DE") for where to watch: the first system locale that names one; null when none does
/// (then no row: guessing a country would list services the user can't get).
String? deviceRegion() {
  for (final l in ui.PlatformDispatcher.instance.locales) {
    final c = l.countryCode;
    if (c != null && c.length == 2) return c;
  }
  return null;
}

/// Where to watch a movie or series (JustWatch's data through TMDB): its streaming services in the device's country
/// as logos under Stream, Rent and Buy; a tap opens TMDB's watch page, which links on to the service. Asked once
/// [after] the page's details (they cache TMDB's answer). Nothing without a TMDB key, a country or services.
/// JustWatch must be credited where its data shows (TMDB's terms): the line under the logos.
class WatchRow extends StatefulWidget {
  const WatchRow({
    super.key,
    required this.session,
    required this.item,
    required this.after,
  });
  final Session session;
  final ItemInfo item;
  final Future<Object?> after;

  @override
  State<WatchRow> createState() => _WatchRowState();
}

class _WatchRowState extends State<WatchRow> {
  late final Future<WatchInfo?> _watch = () async {
    await widget.after;
    final region = deviceRegion();
    if (widget.session.tmdbKey == null || region == null) return null;
    return widget.session.library!.watch(key: widget.item.key, region: region);
  }().catchError((Object _) => null);

  @override
  Widget build(BuildContext context) => FutureBuilder<WatchInfo?>(
    future: _watch,
    builder: (context, snap) => switch (snap.data) {
      final w? => WatchServices(watch: w, key: const Key('details.watch')),
      null => const SizedBox.shrink(),
    },
  );
}

/// Where to watch, drawn: the services as logos under Stream, Rent and Buy (a tap opens TMDB's watch page, which
/// links on to the service) and JustWatch's credit line (TMDB's terms). A page's [WatchRow] and Discover's sheet.
class WatchServices extends StatelessWidget {
  const WatchServices({super.key, required this.watch});
  final WatchInfo watch;

  @override
  Widget build(BuildContext context) {
    final w = watch;
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final kinds = {
      'stream': l10n.watchStream,
      'rent': l10n.watchRent,
      'buy': l10n.watchBuy,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        RowLabel(l10n.watchWhere),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.space * 2),
          child: Wrap(
            spacing: Tokens.space * 3,
            runSpacing: Tokens.space,
            children: [
              for (final MapEntry(key: kind, value: label) in kinds.entries)
                if (w.services.any((s) => s.kind == kind))
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: Tokens.space / 2,
                        ),
                        child: Text(label, style: text.labelLarge),
                      ),
                      Wrap(
                        spacing: Tokens.space,
                        children: [
                          for (final s in w.services.where(
                            (s) => s.kind == kind,
                          ))
                            _service(context, s, w.link),
                        ],
                      ),
                    ],
                  ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.space * 2,
            Tokens.space,
            Tokens.space * 2,
            0,
          ),
          child: Text(l10n.watchJustWatch, style: text.bodySmall),
        ),
      ],
    );
  }

  // A service's logo as a button (the remote reaches it), its name as the tooltip and for screen readers.
  Widget _service(BuildContext context, WatchService s, String link) => Tooltip(
    message: s.name,
    child: InkWell(
      borderRadius: BorderRadius.circular(Tokens.radius),
      onTap: () => openOrShow(context, link),
      child: Semantics(
        button: true,
        label: s.name,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(Tokens.radius),
          child: SizedBox.square(
            dimension: 48,
            child: Logo(url: s.logo, size: 48, icon: Icons.live_tv),
          ),
        ),
      ),
    ),
  );
}

/// The language TMDB's lists are asked in: the app's language with the device's country ("de-DE"), or the language
/// alone.
String tmdbLanguage(BuildContext context) {
  final lang = Localizations.localeOf(context).languageCode;
  final region = deviceRegion();
  return region == null ? lang : '$lang-$region';
}

/// A movie's collection on its page (TMDB's franchise, e.g. every film of a series of films): its other films that
/// the catalogue has, oldest first, under the collection's name; asked once [after] the page's details (TMDB's
/// answer names the collection). Nothing without a TMDB key, a collection, or another part in the catalogue.
class CollectionRow extends StatelessWidget {
  const CollectionRow({
    super.key,
    required this.session,
    required this.item,
    required this.after,
  });
  final Session session;
  final ItemInfo item;
  final Future<Object?> after;

  @override
  Widget build(BuildContext context) => _TitlesRow(
    key: const Key('details.collection'),
    session: session,
    here: item.key,
    load: (_) async {
      await after;
      final key = session.tmdbKey;
      if (key == null) return null;
      final c = await session.library!.collection(key: item.key, tmdbKey: key);
      return c == null ? null : (c.name, c.items);
    },
  );
}

/// A labelled row of poster tiles on a page ([SimilarRow], [CollectionRow]), loaded once; nothing while loading, on
/// an error or when empty. The tile of [here] (the page's own title, a collection's current part) is marked "You're
/// here" and takes no tap or focus: it would only open the page again.
class _TitlesRow extends StatefulWidget {
  const _TitlesRow({
    super.key,
    required this.session,
    required this.load,
    this.here,
  });
  final Session session;
  final Future<(String, List<ItemInfo>)?> Function(AppLocalizations l10n) load;
  final String? here;

  @override
  State<_TitlesRow> createState() => _TitlesRowState();
}

class _TitlesRowState extends State<_TitlesRow> {
  // In build (context's localizations), once: `late final` runs it on first use only.
  late final Future<(String, List<ItemInfo>)?> _row = widget
      .load(AppLocalizations.of(context))
      .catchError((Object _) => null);
  // The tiles' focus feeds Home's header there; this page has none.
  final _spot = ValueNotifier<ItemInfo?>(null);

  @override
  void dispose() {
    _spot.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<(String, List<ItemInfo>)?>(
        future: _row,
        builder: (context, snap) {
          final (label, items) = snap.data ?? ('', const <ItemInfo>[]);
          if (items.isEmpty) return const SizedBox.shrink();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              RowLabel(label),
              // Stars follow a favourite toggled on a tile (held OK, the menu).
              ValueListenableBuilder<int>(
                valueListenable: widget.session.favouritesChanged,
                builder: (context, _, _) => spotRow(poster: true, [
                  for (final it in items)
                    if (it.key == widget.here)
                      _here(context, it)
                    else
                      spotCard(
                        context,
                        widget.session,
                        _spot,
                        it,
                        poster: true,
                      ),
                ]),
              ),
            ],
          );
        },
      );

  // The current part: its tile dimmed under a "You're here" chip, out of reach of taps and the remote.
  Widget _here(BuildContext context, ItemInfo it) => Stack(
    key: const Key('details.here'),
    children: [
      Positioned.fill(
        child: ExcludeFocus(
          child: IgnorePointer(
            child: Opacity(
              opacity: 0.5,
              child: spotCard(context, widget.session, _spot, it, poster: true),
            ),
          ),
        ),
      ),
      Positioned(
        left: Tokens.space,
        top: Tokens.space,
        child: Chip(
          label: Text(AppLocalizations.of(context).collectionHere),
          visualDensity: VisualDensity.compact,
        ),
      ),
    ],
  );
}

/// A person's page (a name on a movie's or series' page, DetailsInfo): their films and series that the catalogue
/// has, newest first, as the sections' tiles (TMDB's credits through LibraryApi.person; people with ids only come
/// with a TMDB key). Debugging: an empty page for someone famous means the titles didn't match by cleaned title and
/// year (core library.rs in_catalogue), or TMDB failed (the error shows).
class PersonScreen extends StatefulWidget {
  const PersonScreen({super.key, required this.session, required this.person});
  final Session session;
  final PersonInfo person;

  @override
  State<PersonScreen> createState() => _PersonScreenState();
}

class _PersonScreenState extends State<PersonScreen> {
  Session get session => widget.session;
  late final Future<List<ItemInfo>> _titles = session.library!.person(
    id: widget.person.id,
    tmdbKey: session.tmdbKey ?? '',
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(widget.person.name)),
      body: FutureBuilder<List<ItemInfo>>(
        future: _titles,
        builder: (context, snap) {
          if (snap.hasError) {
            return EmptyState(
              l10n.syncFailed('${snap.error}'),
              icon: Icons.cloud_off,
            );
          }
          final titles = snap.data;
          if (titles != null && titles.isEmpty) {
            return EmptyState(l10n.personNothing(widget.person.name));
          }
          return ListenableBuilder(
            listenable: Listenable.merge([
              session.favouritesChanged,
              session.watchedChanged,
            ]),
            builder: (context, _) => ItemsView(
              key: const Key('person.titles'),
              mode: ListMode.tiles,
              items: titles ?? const [],
              loading: titles == null,
              nowNext: const {},
              now: DateTime.now(),
              autofocusFirst: TvScope.of(context),
              onTap: (it) => openItem(context, session, it),
              favourites: session.favourites,
              onFavourite: session.toggleFavourite,
              watched: session.watched,
              resumes: session.resumes,
              menu: (it) => itemMenu(context, session, it),
            ),
          );
        },
      ),
    );
  }
}

/// A series' header (the cinematic look): its poster blurred and darkened across the whole bar, fading into the
/// page, with the poster itself in front (flown in from its tile: the Hero tag matches ItemCard's).
class _Backdrop extends StatelessWidget {
  const _Backdrop({required this.item});
  final ItemInfo item;

  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    return Stack(
      fit: StackFit.expand,
      children: [
        BlurredPicture(url: item.logo),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [surface.withValues(alpha: 0.35), surface],
            ),
          ),
        ),
        Positioned(
          left: Tokens.space * 2,
          bottom: Tokens.space * 2,
          width: 100,
          height: 150,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(Tokens.radius / 2),
            child: Hero(
              tag: 'poster:${item.key}',
              child: Logo.item(item, size: 100, fill: true),
            ),
          ),
        ),
      ],
    );
  }
}
