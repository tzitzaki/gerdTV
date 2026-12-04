// The TV guide grid (docs/SPEC.md "TV guide"): channels of one group down the left (fixed), a local-time ruler on top
// (fixed), programmes as cells in between; the body scrolls both ways and drags the column and the ruler along. A
// line marks now. A cell opens the programme sheet (Watch plays the channel); a channel's name opens its menu (Watch,
// favourite). The groups start with Favourites (while TV has any;
// the guide opens on it), then the Live section's groups. Jumps: Now, 20:15, and a day from 2 back to the kept days ahead. Keyboard and remote move between cells.
// Rows load in pages of 50 channels as they come into view; a page holds the whole day for its channels.
// Debugging: an empty grid means no guide match for the group (Settings → Guide lists the unmatched channels).

import 'dart:async';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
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

class GuideScreen extends StatefulWidget {
  const GuideScreen({super.key, required this.session, this.group, this.entry});
  final Session session;

  /// The group picker's focus: where a remote enters the section (shell.dart), on Favourites by default, not opened.
  final FocusNode? entry;

  /// Told the shown group, for the search's "only this group" chip.
  final ValueNotifier<CategoryInfo?>? group;

  @override
  State<GuideScreen> createState() => _GuideScreenState();
}

class _GuideScreenState extends State<GuideScreen> {
  static const _page = 50;

  /// Channels of a group shown at most (a guide of more rows than this is not browsable anyway).
  static const _maxChannels = 1000;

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
  Timer? _tick;
  int _guideSeen = 0;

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

  @override
  void initState() {
    super.initState();
    _link(_h, _ruler);
    _link(_ruler, _h);
    _link(_v, _column);
    _link(_column, _v);
    _guideSeen = widget.session.guideGeneration;
    widget.session.addListener(_onSession);
    widget.session.favouritesChanged.addListener(_onFavourites);
    // The now line moves and running programmes change: redraw every minute.
    _tick = Timer.periodic(const Duration(minutes: 1), (_) => setState(() {}));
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

  void _onSession() {
    if (widget.session.guideGeneration != _guideSeen) {
      _guideSeen = widget.session.guideGeneration;
      setState(_pages.clear);
    }
  }

  /// The channels' order, shared with Live TV (the Favourites group follows it too).
  String get _sort =>
      _lib.setting(key: sortSetting(ItemKind.live, groups: false)) ??
      ListSort.provider.value;

  Future<List<ItemInfo>> _favouriteChannels() =>
      _lib.favourites(kinds: sectionKinds(SearchSection.live), sort: _sort);

  /// Opens on the first group (Favourites when any). [keep]: a provider group to stay on while it is there;
  /// [favourites]: stay on Favourites while any are left. Both keep the shown time.
  Future<void> _loadGroups({
    CategoryInfo? keep,
    bool favourites = false,
  }) async {
    // The guide follows the Live section's orders (groups and channels).
    final groups = await _lib.categories(
      kind: ItemKind.live,
      sort:
          _lib.setting(key: sortSetting(ItemKind.live, groups: true)) ??
          ListSort.provider.value,
    );
    final favs = await _favouriteChannels();
    if (!mounted) return;
    final fav = favs.isEmpty
        ? null
        : CategoryInfo(
            id: '',
            name: AppLocalizations.of(context).favourites,
            count: favs.length,
          );
    final all = [?fav, ...groups];
    if (all.isEmpty) return;
    setState(() {
      _favourites = fav;
      _groups = all;
    });
    final stay = keep != null && all.contains(keep);
    // A provider group that stays keeps its loaded rows; only the dropdown's list changed.
    if (stay) return;
    await _selectGroup(
      favourites && fav != null ? fav : all.first,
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
    final items = identical(g, _favourites)
        ? await _favouriteChannels()
        : await _lib.items(
            kind: ItemKind.live,
            category: g.id,
            sort: _sort,
            limit: _maxChannels,
            offset: 0,
          );
    if (!mounted) return;
    setState(() {
      _group = g;
      _channels = items;
      _pages.clear();
    });
    // Favourites spans groups: the search's group chip has nothing to limit to (as in the lists).
    widget.group?.value = identical(g, _favourites) ? null : g;
    if (_v.hasClients) _v.jumpTo(0);
    if (keepTime) return;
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
  }

  void _setDay(DateTime d, {DateTime? at}) {
    setState(() {
      _day = d;
      _pages.clear();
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
      final day = _day;
      final channels = _channels;
      _lib.guideWindow(keys: keys, from: _from, to: _to).then((r) {
        _loading.remove(page);
        if (!mounted) return;
        // Rows of another day, group or order are dropped; the redraw asks again.
        setState(() {
          if (day == _day && identical(channels, _channels)) _pages[page] = r;
        });
      });
    }
    return null;
  }

  Future<void> _openProgramme(ProgrammeInfo p, ItemInfo channel) =>
      showProgrammeSheet(
        context,
        widget.session,
        p,
        channel,
        channels: _channels,
      );

  String _dayLabel(AppLocalizations l10n, String locale, DateTime d) {
    final diff = d.difference(_today()).inDays;
    return switch (diff) {
      -1 => l10n.dayYesterday,
      0 => l10n.dayToday,
      1 => l10n.dayTomorrow,
      _ => DateFormat('E d.M.', locale).format(d),
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final px = _pxPerMin(context);
    final narrow = MediaQuery.sizeOf(context).width < Tokens.wideLayout;
    final columnWidth = narrow ? 112.0 : 200.0;
    final rowHeight = narrow ? 56.0 : 64.0;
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
                          child: Text(g.name, overflow: TextOverflow.ellipsis),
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
                    _dayLabel(l10n, locale, d),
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
          return FocusRing(
            colour: Theme.of(context).colorScheme.onSurface,
            child: InkWell(
              key: Key('guide.channel.${c.key}'),
              focusColor: Colors.transparent,
              hoverColor: Colors.transparent,
              onTap: menu,
              onLongPress: menu,
              child: Row(
                children: [
                  Logo(
                    url: c.logo,
                    size: narrow ? 28 : 36,
                    icon: kindIcon(c.kind),
                  ),
                  const SizedBox(width: Tokens.space),
                  Expanded(
                    child: Text(
                      c.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );

    final body = SingleChildScrollView(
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
              itemBuilder: (context, i) => _GuideRowView(
                scroll: _h,
                programmes: _row(i)?.programmes ?? const [],
                from: _from,
                to: _to,
                pxPerMin: px,
                now: now,
                onOpen: (p) => _openProgramme(p, _channels[i]),
              ),
            ),
            // The now line: the accent with a 1 px surface-coloured edge on each side. It always crosses the running
            // programmes, whose fill (the accent's container) can be as light or dark as the accent itself (1.3:1 on
            // dark gold); against its own edge (accent on surface) it keeps at least 3:1 in every theme (theme_test.dart).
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

    return Padding(
      padding: const EdgeInsets.all(Tokens.space),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Wide windows: the pickers stop at a readable width instead of stretching across.
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: controls,
            ),
          ),
          const SizedBox(height: Tokens.space),
          ruler,
          Expanded(
            child: _channels.isEmpty
                ? Center(child: Text(l10n.guideEmpty))
                : Row(
                    children: [
                      column,
                      Expanded(child: body),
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
class _GuideRowView extends StatelessWidget {
  const _GuideRowView({
    required this.scroll,
    required this.programmes,
    required this.from,
    required this.to,
    required this.pxPerMin,
    required this.now,
    required this.onOpen,
  });
  final ScrollController scroll;
  final List<ProgrammeInfo> programmes;
  final int from, to, now;
  final double pxPerMin;
  final void Function(ProgrammeInfo) onOpen;

  /// On air now: drawn on the accent's container colour.
  bool _running(ProgrammeInfo p) => p.start <= now && now < p.stop;

  /// The title's colour, also its focus ring's: the "on" colour of the cell's fill.
  Color _ink(ColorScheme scheme, ProgrammeInfo p) =>
      _running(p) ? scheme.onPrimaryContainer : scheme.onSurface;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return AnimatedBuilder(
      animation: scroll,
      builder: (context, _) => Stack(
        children: [
          for (final p in programmes)
            if (cellGeometry(p.start, p.stop, from, to, pxPerMin) case final g?)
              Positioned(
                left: g.left,
                width: g.width,
                top: 2,
                bottom: 2,
                child: Padding(
                  padding: const EdgeInsets.only(right: 2),
                  // Focus and hover: a ring in the title's colour, no tint over the fill (FocusRing).
                  child: FocusRing(
                    colour: _ink(scheme, p),
                    radius: Tokens.radius / 2,
                    child: Material(
                      color: _running(p)
                          ? scheme.primaryContainer
                          : scheme.surfaceContainerHigh,
                      // The title's colour pairs with the fill: the running programme's accent container needs its "on"
                      // colour (the default text colour was unreadable there: 2:1 on dark orange, dark on light violet).
                      textStyle: text.bodySmall?.copyWith(
                        color: _ink(scheme, p),
                      ),
                      borderRadius: BorderRadius.circular(Tokens.radius / 2),
                      child: InkWell(
                        key: Key('guide.cell.${p.id}'),
                        borderRadius: BorderRadius.circular(Tokens.radius / 2),
                        focusColor: Colors.transparent,
                        hoverColor: Colors.transparent,
                        onTap: () => onOpen(p),
                        child: Padding(
                          padding: EdgeInsets.only(
                            // The part left of the view; 32 px stay for the text.
                            left:
                                Tokens.space +
                                ((scroll.hasClients ? scroll.offset : 0) -
                                        g.left)
                                    .clamp(
                                      0.0,
                                      (g.width - 32).clamp(
                                        0.0,
                                        double.infinity,
                                      ),
                                    ),
                            right: Tokens.space,
                            top: Tokens.space / 2,
                            bottom: Tokens.space / 2,
                          ),
                          child: Text(
                            p.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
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
