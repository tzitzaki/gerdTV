// The TV guide grid (docs/SPEC.md "TV guide"): channels of one group down the left (fixed), a local-time ruler on top
// (fixed), programmes as cells in between; the body scrolls both ways and drags the column and the ruler along. A
// line marks now. A cell opens the programme sheet (Watch plays the channel); a channel's name opens its menu (Watch,
// favourite). The groups start with Favourites (while TV has any;
// the guide opens on it), then the Live section's groups. Jumps: Now, 20:15, and a day from 2 back to the kept days ahead. Keyboard and remote move between cells.
// Rows load in pages of 50 channels as they come into view; a page holds the whole day for its channels.
// On TV the focused programme's details sit above the grid (title, time, how far it got, what it's about), as in
// TiviMate. The player's guide overlay (Guide in a live channel's controls, TV) is this screen with [GuideScreen.played]: the groups
// as a list one step Left, opened on the playing channel's running programme, and a running programme plays here.
// Films and sport carry a stripe in their genre's colour (the core's epg::programme_genre: the guide's category, or
// sport on a sport channel's programme without one); the ⋮
// filters to one of them (the others dim) and has Tonight: the favourites at 20:15.
// Debugging: an empty grid means no guide match for the group (Settings → Guide lists the unmatched channels); no
// stripes mean the guide gives no categories.

import 'dart:async';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../refresh.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'browse_screen.dart';
import 'group_menus.dart';
import 'guide_math.dart';
import 'section_search.dart';
import 'list_modes.dart';
import 'logo.dart';
import 'programme_sheet.dart';
import 'programme_text.dart';
import 'names.dart';

/// The channels' order of Live TV, shared by its lists, the guide and the player's channel list (owner decision).
String liveSort(Session session) =>
    session.library!.setting(key: sortSetting(ItemKind.live, groups: false)) ??
    ListSort.provider.value;

/// Channels of a group shown at most (a guide or list of more rows than this is not browsable anyway).
const maxGroupChannels = 1000;

/// Live TV's groups as the guide and the player's channel list show them: Favourites first while TV has any (told
/// apart by identity, a provider group could carry the same id), then the section's groups in its group order.
/// Null when [context] left meanwhile.
Future<({List<CategoryInfo> all, CategoryInfo? favourites})?> liveGroups(
  BuildContext context,
  Session session,
) async {
  final lib = session.library!;
  final groups = await lib.categories(
    kind: ItemKind.live,
    sort: groupSort(session, ItemKind.live).value,
  );
  final favs = await lib.favourites(
    kinds: sectionKinds(SearchSection.live),
    sort: liveSort(session),
  );
  if (!context.mounted) return null;
  final fav = favs.isEmpty
      ? null
      : CategoryInfo(
          id: '',
          name: AppLocalizations.of(context).favourites,
          count: favs.length,
        );
  return (all: [?fav, ...groups], favourites: fav);
}

/// [group]'s channels in Live TV's order; [favourites]: it is the Favourites entry.
Future<List<ItemInfo>> liveChannels(
  Session session,
  CategoryInfo group, {
  required bool favourites,
}) => favourites
    ? session.library!.favourites(
        kinds: sectionKinds(SearchSection.live),
        sort: liveSort(session),
      )
    : session.library!.items(
        kind: ItemKind.live,
        category: group.id,
        sort: liveSort(session),
        limit: maxGroupChannels,
        offset: 0,
      );

/// A day's name as the guide's day picker and the Sport page show it: Yesterday, Today, Tomorrow, else "Sa 12.12."
/// ([day] is local midnight; [now] for tests). Days are counted on UTC dates: local midnights are 23 or 25 hours apart
/// around a clock change, which made the Monday after spring's change "Today".
String dayLabel(
  AppLocalizations l10n,
  String locale,
  DateTime day, {
  DateTime? now,
}) {
  final n = now ?? DateTime.now();
  final days = DateTime.utc(
    day.year,
    day.month,
    day.day,
  ).difference(DateTime.utc(n.year, n.month, n.day)).inDays;
  return switch (days) {
    -1 => l10n.dayYesterday,
    0 => l10n.dayToday,
    1 => l10n.dayTomorrow,
    _ => DateFormat('E d.M.', locale).format(day),
  };
}

/// The groups as a narrow list left of the channels (TiviMate): the guide overlay and the player's channel list.
/// [selected] is highlighted; [onFocus] (when given) is told each row that gets the focus, [focusNode] gives a row
/// its node (where Left from the channels comes back).
class GroupColumn extends StatelessWidget {
  const GroupColumn({
    super.key,
    required this.keyPrefix,
    required this.groups,
    required this.favourites,
    required this.selected,
    required this.onTap,
    this.onFocus,
    this.focusNode,
  });
  final String keyPrefix;
  final List<CategoryInfo> groups;
  final CategoryInfo? favourites;
  final CategoryInfo? selected;
  final void Function(CategoryInfo) onTap;
  final void Function(CategoryInfo)? onFocus;
  final FocusNode Function(CategoryInfo)? focusNode;

  /// Room for a group name like "AT | Nachrichten" on a TV (160 cut them to about eight letters).
  static const width = 220.0;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: ListView(
      children: [
        for (final g in groups)
          ListTile(
            key: Key('$keyPrefix${g.id}'),
            focusNode: focusNode?.call(g),
            dense: true,
            selected: identical(g, selected),
            leading: identical(g, favourites)
                ? const Icon(Icons.star, size: 18)
                : null,
            title: Text(g.label, maxLines: 1, overflow: TextOverflow.ellipsis),
            onFocusChange: onFocus == null
                ? null
                : (on) {
                    if (on) onFocus!(g);
                  },
            onTap: () => onTap(g),
          ),
      ],
    ),
  );
}

/// The guide's one text style, for channel names and titles: bodySmall without letter spacing, so more of a title
/// fits on its single line.
TextStyle guideText(BuildContext context) =>
    Theme.of(context).textTheme.bodySmall!.copyWith(letterSpacing: 0);

/// The space around a guide row's text and logo.
const _cellPadding = 4.0;

class GuideScreen extends StatefulWidget {
  const GuideScreen({
    super.key,
    required this.session,
    this.group,
    this.entry,
    this.start,
    this.played,
    this.picture,
  });
  final Session session;

  /// The player's guide overlay: opens on this channel (its group, its running programme focused).
  final ItemInfo? start;

  /// The player's guide overlay: a stream started from here plays in the open player; then this runs (it closes the
  /// overlay). Null: the Guide section, which opens the player.
  final VoidCallback? played;

  /// The player's guide overlay: the room the picture takes at the top right, beside the details.
  final Size? picture;

  /// The group picker's focus: where a remote enters the section (shell.dart), on Favourites by default, not opened.
  final FocusNode? entry;

  /// Told the shown group, for the search's "only this group" chip.
  final ValueNotifier<CategoryInfo?>? group;

  @override
  State<GuideScreen> createState() => _GuideScreenState();
}

/// A genre's stripe on its guide cells (the filter's chips too): films amber, sport green.
Color? genreColour(ProgrammeGenre? g) => switch (g) {
  ProgrammeGenre.film => Colors.amber,
  ProgrammeGenre.sport => Colors.green,
  null => null,
};

class _GuideScreenState extends State<GuideScreen> {
  static const _page = 50;

  /// Only this genre stands out (the rest dims); null: all.
  ProgrammeGenre? _genre;

  Library get _lib => widget.session.library!;

  List<CategoryInfo> _groups = const [];
  CategoryInfo? _group;

  /// The Favourites entry, first in [_groups] while TV has favourites; its channels are the favourites. Told apart
  /// by identity (a provider group could carry the same id).
  CategoryInfo? _favourites;
  List<ItemInfo> _channels = const [];
  late DateTime _day = _today();
  final Map<int, List<GuideRow>> _pages = {};
  final Set<int> _loading = {};

  // Body ↔ ruler (horizontal) and body ↔ channel column (vertical) are kept in step by hand.
  final _h = ScrollController(), _ruler = ScrollController();
  final _v = ScrollController(), _column = ScrollController();
  bool _syncing = false;

  /// The horizontal offsets the rows' cells are built around ([_GuideRowView.shown]): each follows [_h] in steps, so
  /// scrolling builds a row now and then, not on every frame. Several, a part of a step apart (row i follows number
  /// i modulo their count): the rows take turns, else all of them were built in one frame, which stuttered.
  final _shown = [for (var i = 0; i < 8; i++) ValueNotifier<double>(0)];

  /// The programme cell that last had the focus: its row keeps it when it is scrolled far away.
  int? _held;
  VisibleTicker? _tick;
  int _guideSeen = 0;

  /// TV: the programme (and its channel) whose details show above the grid: the focused one.
  /// Kept in a ValueNotifier so D-pad moves rebuild only the details pane, not the whole grid.
  final _focused = ValueNotifier<(ProgrammeInfo?, ItemInfo)?>(null);

  /// True while groups or the selected group's channels load, so placeholders show instead of the empty state.
  bool _loadingChannels = true;
  int _channelLoadId = 0;

  /// Bumped whenever [_pages] is cleared so in-flight page loads from an earlier day or group are ignored.
  int _pageEpoch = 0;

  /// [GuideScreen.start]'s row, and the node its running programme (else its name) gets until it had the focus once.
  int? _startRow;
  final _startNode = FocusNode();
  bool _started = false;

  bool get _overlay => widget.played != null;

  static DateTime _today() {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day);
  }

  int get _from => _day.millisecondsSinceEpoch ~/ 1000;
  int get _to =>
      DateTime(_day.year, _day.month, _day.day + 1).millisecondsSinceEpoch ~/
      1000;

  double _pxPerMin(BuildContext c) =>
      MediaQuery.sizeOf(c).width < Tokens.wideLayout ? 3 : 4;

  /// One line of [guideText] plus the cell's 2 px margin and 4 px padding above and below (owner decision: one
  /// line per row, the font shrunk so as much of a title as possible stays readable). It follows the system's text
  /// size, so a larger setting still fits; at the default size it is 28 px.
  double _rowHeight(BuildContext c) {
    final style = guideText(c);
    // The text scaler scales the font size, the line height multiplies the result (as TextPainter does; Android's
    // non-linear scaling differs otherwise). At least the 24 px logo, at a small text size too.
    final line =
        MediaQuery.textScalerOf(c).scale(style.fontSize!) *
        (style.height ?? 1.2);
    return ((line < 24 ? 24 : line) + 2 * (2 + _cellPadding)).ceilToDouble();
  }

  @override
  void initState() {
    super.initState();
    _link(_h, _ruler);
    _link(_ruler, _h);
    _link(_v, _column);
    _link(_column, _v);
    _h.addListener(_follow);
    _guideSeen = widget.session.guideGeneration;
    widget.session.addListener(_onSession);
    widget.session.favouritesChanged.addListener(_onFavourites);
    // The now line moves and running programmes change: redraw every minute.
    _tick = VisibleTicker(const Duration(minutes: 1), () => setState(() {}));
    _loadGroups();
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSession);
    widget.session.favouritesChanged.removeListener(_onFavourites);
    _tick?.cancel();
    for (final c in [_h, _ruler, _v, _column]) {
      c.dispose();
    }
    _startNode.dispose();
    _focused.dispose();
    for (final s in _shown) {
      s.dispose();
    }
    super.dispose();
  }

  void _link(ScrollController from, ScrollController to) {
    from.addListener(() {
      if (_syncing || !to.hasClients || !from.hasClients) return;
      _syncing = true;
      to.jumpTo(from.offset.clamp(0, to.position.maxScrollExtent));
      _syncing = false;
    });
  }

  void _follow() {
    if (!_h.hasClients) return;
    for (final (i, s) in _shown.indexed) {
      final part = i / _shown.length;
      s.value =
          ((_h.offset / _GuideRowView.step + part).floor() - part) *
          _GuideRowView.step;
    }
  }

  void _clearPages() {
    _pages.clear();
    _loading.clear();
    _pageEpoch++;
  }

  void _onSession() {
    if (widget.session.guideGeneration != _guideSeen) {
      _guideSeen = widget.session.guideGeneration;
      setState(_clearPages);
    }
  }

  /// The channels' order, shared with Live TV (the Favourites group follows it too).
  String get _sort => liveSort(widget.session);

  /// Opens on the first group (Favourites when any). [keep]: a provider group to stay on while it is there;
  /// [favourites]: stay on Favourites while any are left. Both keep the shown time.
  Future<void> _loadGroups({
    CategoryInfo? keep,
    bool favourites = false,
  }) async {
    final ({List<CategoryInfo> all, CategoryInfo? favourites})? groups;
    try {
      // The guide follows the Live section's orders (groups and channels).
      groups = await liveGroups(context, widget.session);
    } catch (_) {
      if (mounted && _loadingChannels) {
        setState(() => _loadingChannels = false);
      }
      return;
    }
    if (groups == null) return;
    final (:all, favourites: fav) = groups;
    if (all.isEmpty) {
      _channelLoadId++; // a group's channels still on their way are of no group any more
      setState(() {
        _favourites = null;
        _groups = const [];
        _group = null;
        _channels = const [];
        _clearPages();
        _loadingChannels = false;
      });
      return;
    }
    final stay = keep != null && all.contains(keep);
    if (stay) {
      // A provider group that stays keeps its loaded rows; only the dropdown's list changed.
      setState(() {
        _favourites = fav;
        _groups = all;
      });
      return;
    }
    // Updated together with _group in _selectGroup so the dropdown never renders with a stale value.
    _favourites = fav;
    _groups = all;
    // The overlay opens where the playing channel is: Favourites for a favourite, else its own group.
    final start = widget.start;
    final startGroup = start == null || keep != null || favourites
        ? null
        : fav != null && widget.session.favourites.contains(start.key)
        ? fav
        : all
              .where((g) => g.id == start.category && !identical(g, fav))
              .firstOrNull;
    await _selectGroup(
      startGroup ?? (favourites && fav != null ? fav : all.first),
      keepTime: keep != null || favourites,
    );
  }

  /// A star set or cleared (here, in the lists, by a sync): the Favourites entry comes, goes or changes, and its
  /// rows follow at once (an unstarred channel leaves the grid). Shown on Favourites, it stays on it while any are left.
  void _onFavourites() {
    final shown = _group;
    // Still loading: that load sees the new favourites.
    if (shown == null) return;
    identical(shown, _favourites)
        ? _loadGroups(favourites: true)
        : _loadGroups(keep: shown);
  }

  /// Shared with Live TV (owner decision); the group and the shown time stay.
  Future<void> _setSort(ListSort s) async {
    _lib.setSetting(
      key: sortSetting(ItemKind.live, groups: false),
      value: s.value,
    );
    final g = _group;
    if (g != null) await _selectGroup(g, keepTime: true);
  }

  Future<void> _selectGroup(CategoryInfo g, {bool keepTime = false}) async {
    if (!mounted) return;
    final seq = ++_channelLoadId;
    // Show placeholders while the group's channels load instead of the empty state or stale rows.
    setState(() {
      _group = g;
      _loadingChannels = true;
    });
    final List<ItemInfo> items;
    try {
      items = await liveChannels(
        widget.session,
        g,
        favourites: identical(g, _favourites),
      );
    } catch (_) {
      if (!mounted || seq != _channelLoadId) return;
      setState(() {
        _channels = const [];
        _clearPages();
        _loadingChannels = false;
      });
      return;
    }
    if (!mounted || seq != _channelLoadId) return;
    setState(() {
      _group = g;
      _channels = items;
      _clearPages();
      _loadingChannels = false;
    });
    // Favourites spans groups: the search's group chip has nothing to limit to (as in the lists).
    widget.group?.value = identical(g, _favourites) ? null : g;
    if (_v.hasClients) _v.jumpTo(0);
    final start = widget.start;
    if (start != null && !_started) {
      final i = items.indexWhere((c) => c.key == start.key);
      _startRow = i < 0 ? null : i;
      // A row above it stays in view, so it doesn't sit on the edge.
      if (i > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_v.hasClients) {
            _v.jumpTo(
              ((i - 1) * _rowHeight(context)).clamp(
                0,
                _v.position.maxScrollExtent,
              ),
            );
          }
        });
      }
    }
    if (keepTime) {
      // The grid unmounted while placeholders showed: bring _h back in step with the ruler's kept offset.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _h.hasClients && _ruler.hasClients) {
          _h.jumpTo(_ruler.offset.clamp(0, _h.position.maxScrollExtent));
          _follow(); // a new grid already there tells no listener
        }
      });
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToStart());
  }

  /// Today: half an hour before now; other days: the evening.
  void _jumpToStart() {
    final now = DateTime.now();
    final isToday = _day == _today();
    _jumpTo(isToday ? now.subtract(const Duration(minutes: 30)) : _at(18, 0));
  }

  DateTime _at(int h, int m) => DateTime(_day.year, _day.month, _day.day, h, m);

  void _jumpTo(DateTime t) {
    if (!_h.hasClients) return;
    final x = (floorToHalfHour(t) - _from) / 60 * _pxPerMin(context);
    _h.jumpTo(x.clamp(0, _h.position.maxScrollExtent));
    _follow(); // a new grid already there tells no listener
  }

  void _setDay(DateTime d, {DateTime? at}) {
    setState(() {
      _day = d;
      _clearPages();
    });
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => at == null ? _jumpToStart() : _jumpTo(at),
    );
  }

  /// The rows of channel [i]'s page (loaded on first need).
  GuideRow? _row(int i) {
    final page = i ~/ _page;
    final rows = _pages[page];
    if (rows != null) return rows[i - page * _page];
    if (_loading.add(page)) {
      final keys = [
        for (final c in _channels.skip(page * _page).take(_page)) c.key,
      ];
      final epoch = _pageEpoch;
      _lib
          .guideWindow(keys: keys, from: _from, to: _to)
          .then(
            (r) {
              if (epoch == _pageEpoch) _loading.remove(page);
              if (!mounted || epoch != _pageEpoch) return;
              setState(() => _pages[page] = r);
            },
            onError: (Object _) {
              // Leave the page loadable on the next build instead of blank forever (no setState, so a persistent error
              // does not spin in a tight rebuild loop).
              if (epoch == _pageEpoch) _loading.remove(page);
            },
          );
    }
    return null;
  }

  /// A cell's OK: in the overlay a running programme plays at once (TiviMate), anything else opens its sheet.
  Future<void> _openProgramme(ProgrammeInfo p, ItemInfo channel) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final played = widget.played;
    if (played != null && p.start <= now && now < p.stop) {
      await playHere(widget.session, channel, _channels);
      played();
      return;
    }
    await showProgrammeSheet(
      context,
      widget.session,
      p,
      channel,
      channels: _channels,
      played: played,
    );
  }

  /// The start row's node goes to its running programme, else to its name; asked for once its row is there.
  bool _startOnCell(GuideRow? row, int now) =>
      row?.programmes.any((p) => p.start <= now && now < p.stop) ?? false;

  (ProgrammeInfo?, ItemInfo)? _firstRunning(int now) {
    if (_channels.isEmpty) return null;
    final running = _pages[0]?.firstOrNull?.programmes.where(
      (p) => p.start <= now && now < p.stop,
    );
    return (running?.firstOrNull, _channels.first);
  }

  void _focusStart() {
    if (_started) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_started || !mounted || _startNode.context == null) return;
      _started = true;
      _startNode.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final px = _pxPerMin(context);
    final narrow = MediaQuery.sizeOf(context).width < Tokens.wideLayout;
    final columnWidth = narrow ? 112.0 : 200.0;
    final rowHeight = _rowHeight(context);
    final tv = TvScope.of(context);
    // Read once per build, not per row: the channel names' quality tags (Settings → Guide).
    final tags = widget.session.qualityTags;
    final width = (_to - _from) / 60 * px;
    final days = guideDays(DateTime.now(), ahead: Session.guideDaysAhead);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final nowX = now >= _from && now < _to ? (now - _from) / 60 * px : null;

    // One row on every form factor (owner decision: the grid starts higher on a phone): group, day and Now; the
    // channels' order and the 20:15 jump, used now and then, sit in the ⋮.
    final sort = parseSort(_sort);
    final controls = Row(
      children: [
        if (_groups.isNotEmpty)
          Flexible(
            flex: 3,
            child: DropdownButton<CategoryInfo>(
              key: const Key('guide.group'),
              focusNode: widget.entry,
              value: _group,
              isExpanded: true,
              items: [
                for (final g in _groups)
                  DropdownMenuItem(
                    value: g,
                    child: Row(
                      children: [
                        // The same star as the lists' Favourites group.
                        if (identical(g, _favourites)) ...[
                          const Icon(Icons.star, size: 18),
                          const SizedBox(width: Tokens.space),
                        ],
                        Flexible(
                          child: Text(g.label, overflow: TextOverflow.ellipsis),
                        ),
                      ],
                    ),
                  ),
              ],
              onChanged: (g) => g == null ? null : _selectGroup(g),
            ),
          )
        else
          const Spacer(),
        const SizedBox(width: Tokens.space),
        // Both pickers give way on a narrow phone (a dropdown is as wide as its widest entry otherwise).
        Flexible(
          flex: 2,
          child: DropdownButton<DateTime>(
            key: const Key('guide.day'),
            value: _day,
            isExpanded: true,
            items: [
              for (final d in days)
                DropdownMenuItem(
                  value: d,
                  child: Text(
                    dayLabel(l10n, locale, d),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (d) => d == null ? null : _setDay(d),
          ),
        ),
        const SizedBox(width: Tokens.space),
        OutlinedButton(
          key: const Key('guide.now'),
          onPressed: () => _setDay(
            _today(),
            at: DateTime.now().subtract(const Duration(minutes: 30)),
          ),
          child: Text(l10n.programmeNow),
        ),
        PopupMenuButton<VoidCallback>(
          key: const Key('guide.more'),
          onSelected: (action) => action(),
          itemBuilder: (_) => [
            PopupMenuItem(
              key: const Key('guide.prime'),
              value: () => _jumpTo(_at(20, 15)),
              child: const Text('20:15'),
            ),
            // Tonight: the favourites (while TV has any) at today's 20:15.
            PopupMenuItem(
              key: const Key('guide.tonight'),
              value: () async {
                final fav = _favourites;
                if (fav != null && !identical(_group, fav)) {
                  await _selectGroup(fav, keepTime: true);
                }
                _setDay(
                  _today(),
                  at: DateTime.now().copyWith(hour: 20, minute: 15),
                );
              },
              child: Text(l10n.homeTonight),
            ),
            const PopupMenuDivider(),
            for (final (genre, label) in [
              (null, l10n.guideAllGenres),
              (ProgrammeGenre.film, l10n.guideFilms),
              (ProgrammeGenre.sport, l10n.guideSport),
            ])
              CheckedPopupMenuItem(
                key: Key('guide.genre.${genre?.name ?? 'all'}'),
                value: () => setState(() => _genre = genre),
                checked: _genre == genre,
                child: Text(label),
              ),
            const PopupMenuDivider(),
            for (final o in sortOptions(
              ItemKind.live,
              groups: false,
              xtream: true,
            ))
              CheckedPopupMenuItem(
                key: Key('sort.${o.value}'),
                value: () => _setSort(o),
                checked: o == sort,
                child: Text(sortLabel(l10n, o)),
              ),
          ],
        ),
      ],
    );

    final ruler = SizedBox(
      height: 28,
      child: Row(
        children: [
          SizedBox(width: columnWidth),
          Expanded(
            child: SingleChildScrollView(
              controller: _ruler,
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: width,
                child: Row(
                  children: [
                    for (var t = _from; t < _to; t += 1800)
                      SizedBox(
                        width: 30 * px,
                        child: Text(
                          DateFormat.Hm(locale).format(
                            DateTime.fromMillisecondsSinceEpoch(t * 1000),
                          ),
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );

    final column = SizedBox(
      width: columnWidth,
      child: ListView.builder(
        controller: _column,
        itemExtent: rowHeight,
        itemCount: _channels.length,
        itemBuilder: (context, i) {
          final c = _channels[i];
          void menu() => showChannelMenu(
            context,
            c,
            favourite: widget.session.favourites.contains(c.key),
            onWatch: () => openItem(
              this.context,
              widget.session,
              c,
              channels: List.of(_channels),
            ),
            onFavourite: () => widget.session.toggleFavourite(c),
            extra: itemMenu(this.context, widget.session, c),
          );
          // Only once its row is there: the node moving from the name to the cell would drop the focus.
          final row = _row(i);
          final start =
              i == _startRow && row != null && !_startOnCell(row, now);
          if (start) _focusStart();
          return FocusRing(
            colour: Theme.of(context).colorScheme.onSurface,
            child: InkWell(
              key: Key('guide.channel.${c.key}'),
              focusNode: start ? _startNode : null,
              focusColor: Colors.transparent,
              hoverColor: Colors.transparent,
              // The overlay: the channel plays at once; its menu stays on hold.
              onTap: _overlay
                  ? () async {
                      await playHere(widget.session, c, _channels);
                      widget.played?.call();
                    }
                  : menu,
              onLongPress: menu,
              onFocusChange: (f) {
                if (f && tv) _focused.value = (null, c);
              },
              child: Row(
                children: [
                  Logo.item(c, size: 24),
                  const SizedBox(width: _cellPadding),
                  Expanded(
                    child: ChannelName(
                      c,
                      tags: tags,
                      style: guideText(context),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );

    final body = LayoutBuilder(
      builder: (context, constraints) {
        // Cells starting at or past maxScroll never cross the viewport's left edge, so their titles never shift.
        final maxScroll = (width - constraints.maxWidth).clamp(
          0.0,
          double.infinity,
        );
        return SingleChildScrollView(
          controller: _h,
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: width,
            child: Stack(
              children: [
                ListView.builder(
                  controller: _v,
                  itemExtent: rowHeight,
                  itemCount: _channels.length,
                  itemBuilder: (context, i) {
                    final row = _row(i);
                    final start = i == _startRow && _startOnCell(row, now);
                    if (start) _focusStart();
                    return _GuideRowView(
                      scroll: _h,
                      shown: _shown[i % _shown.length],
                      view: constraints.maxWidth,
                      held: () => _held,
                      maxScroll: maxScroll,
                      programmes: row?.programmes ?? const [],
                      from: _from,
                      to: _to,
                      pxPerMin: px,
                      now: now,
                      onOpen: (p) => _openProgramme(p, _channels[i]),
                      genre: _genre,
                      runningNode: start ? _startNode : null,
                      onFocus: (p) {
                        _held = p.id;
                        if (tv) _focused.value = (p, _channels[i]);
                      },
                    );
                  },
                ),
                // The now line: the accent with a 1 px surface-coloured edge on each side. It always crosses the running
                // programmes, whose fill (the section's colour) can be as light or dark as the accent itself; against
                // its own edge (accent on surface) it keeps at least 3:1 in every theme (theme_test.dart).
                if (nowX != null)
                  Positioned(
                    left: nowX - 1,
                    top: 0,
                    bottom: 0,
                    child: IgnorePointer(
                      child: Container(
                        key: const Key('guide.now'),
                        width: 4,
                        padding: const EdgeInsets.symmetric(horizontal: 1),
                        color: Theme.of(context).colorScheme.surface,
                        child: ColoredBox(
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );

    // The overlay: the groups as a list left of the channels (one step Left, TiviMate), instead of the pickers.
    final groups = GroupColumn(
      keyPrefix: 'guide.groups.',
      groups: _groups,
      favourites: _favourites,
      selected: _group,
      onTap: _selectGroup,
    );
    final picture = widget.picture;
    return Padding(
      padding: const EdgeInsets.all(Tokens.space),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (tv)
            SizedBox(
              height: picture?.height ?? 132,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: ValueListenableBuilder<(ProgrammeInfo?, ItemInfo)?>(
                      valueListenable: _focused,
                      builder: (context, focused, _) => GuideDetails(
                        // Before anything has the focus: the first channel's running programme, not an empty band.
                        focused: focused ?? _firstRunning(now),
                        locale: locale,
                        now: now,
                        tags: tags,
                      ),
                    ),
                  ),
                  if (picture != null)
                    SizedBox(width: picture.width + Tokens.space * 2),
                ],
              ),
            ),
          // Wide windows: the pickers stop at a readable width instead of stretching across.
          if (!_overlay)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: controls,
              ),
            ),
          const SizedBox(height: Tokens.space),
          Expanded(
            child: Row(
              children: [
                if (_overlay) groups,
                Expanded(
                  child: Column(
                    children: [
                      ruler,
                      Expanded(
                        child: _loadingChannels
                            ? ListView(
                                children: [
                                  for (var i = 0; i < 6; i++)
                                    const SkeletonRow(),
                                ],
                              )
                            : _channels.isEmpty
                            ? EmptyState(l10n.guideEmpty)
                            : Row(
                                children: [
                                  column,
                                  Expanded(child: body),
                                ],
                              ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One channel's programmes as cells; running programmes are tinted. A title sticks to the visible left edge, so a
/// programme that began before the scrolled-to time still shows its title (the usual case at "Now").
class _GuideRowView extends StatefulWidget {
  const _GuideRowView({
    required this.scroll,
    required this.shown,
    required this.view,
    required this.held,
    required this.maxScroll,
    required this.programmes,
    required this.from,
    required this.to,
    required this.pxPerMin,
    required this.now,
    required this.onOpen,
    required this.onFocus,
    this.genre,
    this.runningNode,
  });

  /// The genre filter: other programmes dim.
  final ProgrammeGenre? genre;
  final ScrollController scroll;

  /// A day is 4 to 11 views wide: only the cells around [shown] (at most a [step] left of the real offset) are built,
  /// half a [view] more than can be seen on each side and one cell beyond, so a remote's next cell is always there.
  /// [held] is the last focused cell's id: it stays, or the focus would be lost.
  final ValueNotifier<double> shown;
  static const step = 320.0;
  final double view;
  final int? Function() held;

  /// Largest horizontal scroll offset for this day/viewport: cells starting at or past it can never shift.
  final double maxScroll;
  final List<ProgrammeInfo> programmes;
  final int from, to, now;
  final double pxPerMin;
  final void Function(ProgrammeInfo) onOpen;

  /// The running programme's node (the overlay's start), and who hears which cell has the focus.
  final FocusNode? runningNode;
  final void Function(ProgrammeInfo) onFocus;

  @override
  State<_GuideRowView> createState() => _GuideRowViewState();
}

class _GuideRowViewState extends State<_GuideRowView> {
  /// The cells built so far by programme: a step sideways builds only the ones that came. All anew when the row or
  /// the theme changes.
  final _cells = <int, Widget>{};

  @override
  void didUpdateWidget(_GuideRowView old) {
    super.didUpdateWidget(old);
    _cells.clear();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cells.clear();
  }

  /// On air now: drawn on the section's colour (the guide's own, or Home's in the player's overlay).
  bool _running(ProgrammeInfo p) =>
      p.start <= widget.now && widget.now < p.stop;

  /// The title's colour, also its focus ring's: the "on" colour of the cell's fill.
  Color _ink(ColorScheme scheme, ProgrammeInfo p) =>
      _running(p) ? Colors.white : scheme.onSurface;

  Widget _cell(
    BuildContext context,
    ColorScheme scheme,
    ProgrammeInfo p,
    ({double left, double width}) g,
  ) {
    final title = Text(p.title, maxLines: 1, overflow: TextOverflow.ellipsis);
    // Another genre than the chosen one steps back. In the colours, not with an Opacity: that draws every such cell
    // into a layer of its own, and with a filter on that's nearly the whole grid at every scroll step.
    final other = widget.genre != null && p.genre != widget.genre;
    Color dimmed(Color c) => other ? c.withValues(alpha: 0.35) : c;
    final ink = dimmed(_ink(scheme, p));
    // Only cells wide enough for a shift (> 32 px) that can start left of the viewport listen to the scroll, and
    // only around the title's padding so scrolling doesn't rebuild the cell's chrome.
    final maxShift = g.width - 32;
    final canMove = maxShift > 0 && g.left < widget.maxScroll;
    return Positioned(
      // The cells before it come and go: its focus and its ink stay its own.
      key: ValueKey(p.id),
      left: g.left,
      width: g.width,
      top: 2, // the 2 px margins in _rowHeight
      bottom: 2,
      child: Padding(
        padding: const EdgeInsets.only(right: 2),
        // Focus and hover: a ring in the title's colour, no tint over the fill (FocusRing).
        child: FocusRing(
          colour: ink,
          radius: Tokens.radius / 2,
          child: Material(
            color: dimmed(
              _running(p)
                  ? sectionColour(context)
                  : scheme.surfaceContainerHigh,
            ),
            // The title's colour pairs with the fill: white on the section colour (theme_test.dart checks AA
            // for every section), the surface's own on its grey (the default once read 2:1 on dark orange).
            textStyle: guideText(context).copyWith(color: ink),
            borderRadius: BorderRadius.circular(Tokens.radius / 2),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: Key('guide.cell.${p.id}'),
              focusNode: _running(p) ? widget.runningNode : null,
              onFocusChange: (f) {
                if (f) widget.onFocus(p);
              },
              borderRadius: BorderRadius.circular(Tokens.radius / 2),
              focusColor: Colors.transparent,
              hoverColor: Colors.transparent,
              onTap: () => widget.onOpen(p),
              // The genre's stripe along the left edge, over the cell: the text keeps its contrast.
              child: Stack(
                fit:
                    StackFit.expand, // the text's box as before: the whole cell
                children: [
                  if (canMove)
                    AnimatedBuilder(
                      animation: widget.scroll,
                      builder: (context, child) => Padding(
                        padding: EdgeInsets.only(
                          // The part left of the view; 32 px stay for the text.
                          left:
                              _cellPadding +
                              ((widget.scroll.hasClients
                                          ? widget.scroll.offset
                                          : 0) -
                                      g.left)
                                  .clamp(0.0, maxShift),
                          right: _cellPadding,
                          top: _cellPadding,
                          bottom: _cellPadding,
                        ),
                        child: child,
                      ),
                      child: title,
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.all(_cellPadding),
                      child: title,
                    ),
                  if (genreColour(p.genre) case final c?)
                    Positioned(
                      key: Key('guide.stripe.${p.id}'),
                      left: 0,
                      top: 0,
                      bottom: 0,
                      width: 3,
                      child: ColoredBox(color: dimmed(c)),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // Once per row, not at every step of the scroll: a day's programmes stay where they are.
    final cells = [
      for (final p in widget.programmes)
        if (cellGeometry(
              p.start,
              p.stop,
              widget.from,
              widget.to,
              widget.pxPerMin,
            )
            case final g?)
          (p, g),
    ];
    return ValueListenableBuilder<double>(
      valueListenable: widget.shown,
      builder: (_, at, _) {
        final first = at - widget.view / 2,
            last = at + _GuideRowView.step + widget.view * 1.5;
        bool near(int i) =>
            i >= 0 &&
            i < cells.length &&
            cells[i].$2.left < last &&
            cells[i].$2.left + cells[i].$2.width > first;
        return Stack(
          children: [
            for (final (i, (p, g)) in cells.indexed)
              if (near(i) ||
                  near(i - 1) ||
                  near(i + 1) ||
                  p.id == widget.held() ||
                  (widget.runningNode != null && _running(p)))
                _cells[p.id] ??= _cell(context, scheme, p, g),
          ],
        );
      },
    );
  }
}

/// TV: the focused programme above the grid (TiviMate): its channel, title, time, how far it got and what it's about;
/// a focused channel name shows just the channel. Nothing focused yet: an empty band of the same height.
class GuideDetails extends StatelessWidget {
  const GuideDetails({
    super.key,
    required this.focused,
    required this.locale,
    required this.now,
    required this.tags,
  });
  final (ProgrammeInfo?, ItemInfo)? focused;
  final String locale;
  final int now;

  /// The channel's quality tags after its name (Session.qualityTags).
  final bool tags;

  @override
  Widget build(BuildContext context) {
    final (p, channel) = focused ?? (null, null);
    if (channel == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final running = p != null && p.start <= now && now < p.stop;
    final details = Column(
      key: const Key('guide.details'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Logo.item(channel, size: 28),
            const SizedBox(width: Tokens.space),
            Flexible(
              child: ChannelName(
                channel,
                tags: tags,
                lead: channel.number == null ? '' : '${channel.number}  ',
                style: text.titleSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
        if (p != null) ...[
          const SizedBox(height: Tokens.space / 2),
          Text(
            p.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.titleLarge,
          ),
          Row(
            children: [
              // Flexible: in a narrow pane (Live TV's details on a TV) the time shortens, the progress bar stays.
              Flexible(
                child: Text(
                  programmeWhen(l10n, locale, p),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(color: scheme.primary),
                ),
              ),
              if (running) ...[
                const SizedBox(width: Tokens.space),
                SizedBox(
                  width: 96,
                  child: LinearProgressIndicator(
                    value: (now - p.start) / (p.stop - p.start),
                  ),
                ),
              ],
            ],
          ),
          if (p.desc.isNotEmpty)
            Flexible(
              child: Text(
                p.desc,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: text.bodyMedium,
              ),
            ),
        ],
      ],
    );
    // The guide's picture of the programme to the right, where it has one.
    if (p == null || !hasProgrammePicture(p)) return details;
    const pictureWidth = 160.0;
    // Only where the text keeps at least the picture's width: Live TV's narrow details pane on a TV shows the
    // running channel's picture above instead.
    return LayoutBuilder(
      builder: (context, box) =>
          box.maxWidth < 2 * pictureWidth + Tokens.space * 2
          ? details
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: details),
                const SizedBox(width: Tokens.space * 2),
                ProgrammePicture(programme: p, width: pictureWidth),
              ],
            ),
    );
  }
}
