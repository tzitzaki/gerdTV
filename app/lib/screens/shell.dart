// The app shell (docs/DESIGN.md): a sidebar on wide windows (desktop, tablet), a bar of the sections at the bottom on
// phones and at the top on the iPad (section_bar.dart). Sections: Home, TV (the channel lists or the guide grid,
// switched beside its search field and remembered), Movies, Series, Mediathek (all only with a provider: setup can be
// skipped), Premiumize while an account is linked, Settings, which stands apart at the sidebar's end; with a bar it is
// a page of its own, opened from Home and the sections' ⋮, or the iPad's gear. Settings alone shows without
// navigation. TV, Movies and Series have their own search on top (section_search.dart), whose
// query the shell keeps while another section is shown. While a sync runs, a thin bar shows at the top; a failed sync
// says so with a retry, over the cached catalogue. On phones a horizontal fling switches to the neighbouring section
// (not on the guide, whose grid scrolls sideways). The TV layout (TvScope) has its own: a menu along the left edge
// that widens over the section while focused (tv_menu.dart) with Search, Home (home_screen.dart), TV, Guide (a section of its own
// there, no switch), Movies, Series, Mediathek, Premiumize and, at its bottom, Settings, and the remote's keys in a line along the bottom.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../glass.dart';
import '../l10n/gen/app_localizations.dart';
import '../main.dart' show revealFocus;
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'app_logo.dart';
import 'browse_screen.dart';
import 'guide_screen.dart';
import 'home_screen.dart';
import 'list_modes.dart' show ListSort, sortLabel, sortOptions, sortSetting;
import 'now_playing_bar.dart';
import 'mediathek_screen.dart';
import 'mini_player.dart';
import 'offline_bar.dart';
import 'premiumize_library.dart';
import 'search_all_screen.dart';
import 'section_bar.dart';
import 'section_search.dart';
import 'recordings_screen.dart';
import 'remote_sheet.dart';
import 'settings_screen.dart';
import 'tv_menu.dart';
import 'update_hint.dart';
import 'names.dart';

/// A section of the navigation (the guide is TV's switch beside its search field).
enum ShellPage { home, tv, movies, series, mediathek, premiumize, settings }

/// A page's colours (theme.dart Section); the TV page in guide view is the guide's. Also Home's Jump in tiles.
Section sectionOf(ShellPage p, {required bool guide}) => switch (p) {
  ShellPage.home => Section.home,
  ShellPage.tv => guide ? Section.guide : Section.tv,
  ShellPage.movies => Section.movies,
  ShellPage.series => Section.series,
  ShellPage.mediathek => Section.mediathek,
  ShellPage.premiumize => Section.premiumize,
  ShellPage.settings => Section.settings,
};

/// How long "Press Back again to exit" waits for the second Back (Android).
const exitBackWindow = Duration(seconds: 2);

/// Profile setting: TV shows the guide grid ("guide") or the channel lists (default).
const tvViewSetting = 'tv_view';

/// The sections shown: Home, TV, Movies, Series and the Mediathek only with a provider, Premiumize only while an account
/// is linked. [bar] (phones, the iPad): Settings only without a provider, else Home has the way to it.
List<ShellPage> shellPages({
  required bool provider,
  required bool premiumize,
  bool bar = false,
}) => [
  for (final p in ShellPage.values)
    if (switch (p) {
      ShellPage.home ||
      ShellPage.tv ||
      ShellPage.movies ||
      ShellPage.series ||
      ShellPage.mediathek => provider,
      ShellPage.premiumize => premiumize,
      ShellPage.settings => !bar || !provider,
    })
      p,
];

class Shell extends StatefulWidget {
  const Shell({super.key, required this.session});
  final Session session;

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  /// By name, not by index: linking or unlinking Premiumize (in Settings) moves the indexes. Home to start with
  /// (without a provider Settings takes its place, build).
  ShellPage _page = ShellPage.home;

  /// The TV layout (TvScope), as of the last build.
  bool _tv = false;
  late bool _guide =
      widget.session.library?.setting(key: tvViewSetting) == 'guide';

  /// The guide is shown: TV switched to it (on every platform: owner decision).
  bool get _showsGuide => _page == ShellPage.tv && _guide;

  /// The section shown, for its colours (theme.dart Section): the TV page in guide view is the guide's.
  Section get _colours => sectionOf(_page, guide: _showsGuide);

  /// The catalogue search of the section shown (Settings, Mediathek and Premiumize have their own, Home none).
  SearchSection? get _section => switch (_page) {
    ShellPage.tv => _showsGuide ? SearchSection.guide : SearchSection.live,
    ShellPage.movies => SearchSection.movies,
    ShellPage.series => SearchSection.series,
    ShellPage.home ||
    ShellPage.mediathek ||
    ShellPage.premiumize ||
    ShellPage.settings => null,
  };
  final _queries = {
    for (final s in SearchSection.values) s: TextEditingController(),
  };
  final _focus = {for (final s in SearchSection.values) s: FocusNode()};

  /// The fields of the sections that search by themselves, not in the catalogue.
  final _ownSearch = {
    for (final p in [ShellPage.mediathek, ShellPage.premiumize])
      p: (text: TextEditingController(), focus: FocusNode()),
  };
  final _settingsFocus = FocusNode();

  /// Settings opened as a page: the section may show below it once the provider is removed there.
  final _settingsPageFocus = FocusNode();

  /// Around the menu (the rail, or the phone's bottom bar); never focused itself, only its destinations are.
  /// The menu is where a remote starts, where a section switch leaves the focus, and where Back leads (_focusMenu).
  /// Debugging a remote that seems stuck: print FocusManager.instance.primaryFocus; a node covering the whole window
  /// (as the shell's own focus once was) has no neighbour in any direction, so no arrow moves it.
  final _menuFocus = FocusNode(skipTraversal: true, canRequestFocus: false);

  /// TV layout: around the section shown (never focused itself), and TV's group picker (the guide's, or the list's
  /// first group), where the remote enters TV (owner decision: on Favourites, not opened).
  final _sectionFocus = FocusNode(skipTraversal: true, canRequestFocus: false);
  final _entry = FocusNode();

  /// Under a section's search bar: its content, where the remote enters (not the search's own buttons).
  final _contentFocus = FocusNode(skipTraversal: true, canRequestFocus: false);

  /// TV layout: from the menu into the section (Right, or OK on its entry): TV's group picker, else the section's
  /// first control that isn't a text field (the search field is one Up away). A section still loading is waited for
  /// (up to 3 s), unless the focus moved meanwhile. Debugging a Right that does nothing: nothing focusable came.
  void _enterSection([FocusNode? from, int tries = 30]) {
    from ??= FocusManager.instance.primaryFocus;
    if (!mounted || FocusManager.instance.primaryFocus != from) return;
    // Search results stand where the group picker was: they are entered like any section.
    if (_page == ShellPage.tv && _queries[_section]!.text.trim().isEmpty) {
      // Only focused: its node can keep the context of a picker built away, and revealing it looks up that context's
      // ancestors, which threw (a detached node keeps its context, so only a mounted one counts).
      if (_entry.context?.mounted == true) return _entry.requestFocus();
    } else if (_firstControl() case final target?) {
      // Scrolled fully into view too (a tile in view can still lie half under the search field).
      return revealFocus(target);
    }
    if (tries == 0) {
      // Nothing to focus (a search without results): its field, so the remote isn't stuck in the menu.
      (_focus[_section] ?? _ownSearch[_page]?.focus)?.requestFocus();
      return;
    }
    Future<void>.delayed(
      const Duration(milliseconds: 100),
      () => _enterSection(from, tries - 1),
    );
  }

  /// The section's first control (firstControlIn): below the search bar where there is one ([_contentFocus]).
  FocusNode? _firstControl() {
    // A detached node keeps its context: after TV, Movies or Series, Settings and Home were searched under the search
    // sections' gone content node and Right/OK did nothing. Only a mounted context means the node is in the tree.
    return firstControlIn(
      _contentFocus.context?.mounted == true ? _contentFocus : _sectionFocus,
    );
  }

  /// When Back on the menu last asked "press again" (Android); a second Back within [exitBackWindow] closes the app.
  DateTime? _exitAsked;

  /// The remote's Back once no page, dialog or sheet is left to close (owner decision): from a section's content to
  /// the menu; on the menu, on Android, a hint and a second Back within [exitBackWindow] close the app. Elsewhere Back
  /// (Esc on desktop, through BackKeys) stops at the menu, as an app there is quit by the system's own means.
  /// The Shell is the first route, so Android's Back lands here by Navigator.maybePop and PopScope.
  void _back() {
    if (!_menuFocus.hasFocus && _menuFocus.traversalDescendants.isNotEmpty) {
      _focusMenu();
      return;
    }
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final now = DateTime.now();
    final asked = _exitAsked;
    if (asked != null && now.difference(asked) < exitBackWindow) {
      unawaited(SystemNavigator.pop());
      return;
    }
    _exitAsked = now;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).exitBackAgain),
          duration: exitBackWindow,
        ),
      );
  }

  /// The sections of this layout, as of the last build.
  List<ShellPage> _pages = const [];

  /// Settings, from its buttons and the Mac's menu (Cmd+,): from a page or the player on top too. What plays goes on
  /// in the bar. A section of the sidebar, a page of its own where there is a bar.
  void _showSettings() {
    final nav = Navigator.of(context)..popUntil((route) => route.isFirst);
    if (_pages.contains(ShellPage.settings)) {
      setState(() => _page = ShellPage.settings);
      return;
    }
    nav.push(
      MaterialPageRoute<void>(
        builder: (context) => SectionScope(
          section: Section.settings,
          child: TypeToSearch(
            focus: _settingsPageFocus,
            child: Scaffold(
              appBar: AppBar(
                title: Text(AppLocalizations.of(context).navSettings),
              ),
              body: SafeArea(
                top: false,
                child: SettingsScreen(
                  session: widget.session,
                  focus: _settingsPageFocus,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    widget.session.showSettings = _showSettings;
    // At start the menu takes the focus, so the first arrow on a remote already moves (and typing still searches:
    // TypeToSearch sits above the menu).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusMenu();
      unawaited(_startLastChannel());
    });
  }

  /// Settings → Player → Start with the last channel: the channel played last opens in the player, with its group to
  /// zap through. Once per start (the Shell is the first route and stays).
  Future<void> _startLastChannel() async {
    final s = widget.session;
    final lib = s.library;
    if (lib == null ||
        lib.setting(key: Session.settingStartLastChannel) != '1' ||
        s.nowPlaying.value != null ||
        s.startedByLink) {
      return;
    }
    final last = (await lib.recentChannels(limit: 1)).firstOrNull;
    if (last == null || !mounted) return;
    final group = await lib.items(
      kind: ItemKind.live,
      category: last.category,
      sort:
          lib.setting(key: sortSetting(ItemKind.live, groups: false)) ??
          ListSort.provider.value,
      limit: 1000,
      offset: 0,
    );
    // A gerdtv://play link (or a reminder) that came meanwhile wins: no second player on top.
    if (!mounted || s.playerOpen.value || s.startedByLink) return;
    openItem(context, s, last, channels: group);
  }

  /// Focuses the shown section's destination in the menu. Its destinations are the menu's focusable descendants in
  /// reading order (one InkResponse each). Without a menu (Settings alone) nothing is focused, and the first arrow picks the
  /// page's first control by itself (the route's scope has no focused child then).
  void _focusMenu() {
    if (!mounted) return;
    final nodes = _menuFocus.traversalDescendants;
    if (nodes.isEmpty) return;
    // In reading order: the descendants' own order is when each was built (Now playing comes and goes on top).
    final targets = ReadingOrderTraversalPolicy()
        .sortDescendants(nodes, _menuFocus)
        .toList();
    // The TV menu has Search (and Now playing while a stream runs) above the sections.
    final i = (_pages.indexOf(_page) + targets.length - _pages.length).clamp(
      0,
      targets.length - 1,
    );
    targets[i].requestFocus();
  }

  @override
  void dispose() {
    for (final c in _queries.values) {
      c.dispose();
    }
    for (final f in _focus.values) {
      f.dispose();
    }
    for (final s in _ownSearch.values) {
      s.text.dispose();
      s.focus.dispose();
    }
    if (widget.session.showSettings == _showSettings) {
      widget.session.showSettings = null;
    }
    _settingsFocus.dispose();
    _settingsPageFocus.dispose();
    _guideGroup.dispose();
    _menuFocus.dispose();
    _sectionFocus.dispose();
    _entry.dispose();
    _contentFocus.dispose();
    super.dispose();
  }

  /// The "Also in" line: the other section with the same query.
  void _jump(SearchSection to, String query) {
    _queries[to]!.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    setState(() {
      _guide = to == SearchSection.guide;
      _page = switch (to) {
        SearchSection.live || SearchSection.guide => ShellPage.tv,
        SearchSection.movies => ShellPage.movies,
        SearchSection.series => ShellPage.series,
      };
    });
  }

  /// Movies and Series: the group list instead of the rows (remembered per section; rows by default).
  bool _groupsView(ItemKind kind) =>
      widget.session.library?.setting(key: groupsViewSetting(kind)) == 'groups';

  void _showGroups(ItemKind kind, bool groups) {
    widget.session.library?.setSetting(
      key: groupsViewSetting(kind),
      value: groups ? 'groups' : 'rows',
    );
    setState(() {});
  }

  void _showGuide(bool guide) {
    widget.session.library?.setSetting(
      key: tvViewSetting,
      value: guide ? 'guide' : 'list',
    );
    setState(() => _guide = guide);
  }

  /// The group the guide shows: its search can be limited to it (a chip; it starts wide).
  final _guideGroup = ValueNotifier<CategoryInfo?>(null);

  /// [sortKind]: the section whose groups' sort sits beside the field (the lists; the guide has its own).
  Widget _search(
    SearchSection s,
    Widget child, {
    CategoryInfo? group,
    ItemKind? sortKind,
    bool over = false,
  }) => SectionSearch(
    key: ValueKey(s),
    session: widget.session,
    section: s,
    group: group,
    startInGroup: false,
    controller: _queries[s]!,
    focus: _focus[s],
    onJump: _jump,
    action: _actions(sortKind),
    over: over,
    bodyFocus: _contentFocus,
    child: child,
  );

  /// Beside the search field: on TV the list/guide switch, with the lists Surprise me and the groups' sort, and
  /// outside the TV layout the remote for another paired app (it shows only while one answers). On phones the list
  /// controls collapse into one overflow menu ([_sectionMenu]).
  Widget? _actions(ItemKind? sortKind) {
    if (phoneLayout(context)) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_page == ShellPage.tv) _tvView(),
          if (sortKind != null) _sectionMenu(sortKind),
          RemoteButton(session: widget.session),
          // The guide has no ⋮ of the shell's.
          if (sortKind == null) SettingsButton(session: widget.session),
        ],
      );
    }
    final lists = sortKind == null
        ? const <Widget>[]
        : [
            SurpriseButton(session: widget.session, kind: sortKind),
            GroupSortButton(session: widget.session, kind: sortKind),
          ];
    final all = [
      if (_page == ShellPage.tv) _tvView(),
      // The TV always shows rows: there is nothing to switch.
      if (!_tv && sortKind != null && sortKind != ItemKind.live)
        _rowsView(sortKind),
      ...lists,
      if (!_tv) RemoteButton(session: widget.session),
    ];
    return all.isEmpty
        ? null
        : Row(mainAxisSize: MainAxisSize.min, children: all);
  }

  /// Phone overflow menu for list sections: view mode (Movies/Series), group sort and Surprise me.
  Widget _sectionMenu(ItemKind kind) {
    final l10n = AppLocalizations.of(context);
    final options = sortOptions(kind, groups: true, xtream: false);
    final isTitles = kind != ItemKind.live;
    return PopupMenuButton<Object>(
      key: const Key('section.menu'),
      icon: UpdateDot(
        session: widget.session,
        child: const Icon(Icons.more_vert),
      ),
      tooltip: l10n.playerMore,
      onSelected: (value) {
        if (value is bool) {
          _showGroups(kind, value);
        } else if (value is ListSort) {
          setGroupSort(widget.session, kind, value);
        } else if (value == 'surprise') {
          unawaited(surpriseMe(context, widget.session, kind));
        } else if (value == 'settings') {
          _showSettings();
        }
      },
      itemBuilder: (_) {
        final groups = _groupsView(kind);
        final sort = groupSort(widget.session, kind);
        return [
          if (isTitles) ...[
            CheckedPopupMenuItem<Object>(
              key: const Key('browse.rows'),
              value: false,
              checked: !groups,
              child: Text(l10n.browseRows),
            ),
            CheckedPopupMenuItem<Object>(
              key: const Key('browse.groups'),
              value: true,
              checked: groups,
              child: Text(l10n.browseGroups),
            ),
            const PopupMenuDivider(),
          ],
          for (final s in options)
            CheckedPopupMenuItem<Object>(
              key: Key('sort.${s.value}'),
              value: s,
              checked: s == sort,
              child: Text(sortLabel(l10n, s)),
            ),
          const PopupMenuDivider(),
          PopupMenuItem<Object>(
            key: Key('surprise.${kind.name}'),
            value: 'surprise',
            child: Row(
              children: [
                const Icon(Icons.casino_outlined),
                const SizedBox(width: Tokens.space * 1.5),
                Flexible(child: Text(l10n.surpriseMe)),
              ],
            ),
          ),
          PopupMenuItem<Object>(
            key: const Key('menu.settings'),
            value: 'settings',
            child: Row(
              children: [
                UpdateDot(
                  session: widget.session,
                  child: const Icon(Icons.settings_outlined),
                ),
                const SizedBox(width: Tokens.space * 1.5),
                Flexible(child: Text(l10n.navSettings)),
              ],
            ),
          ),
        ];
      },
    );
  }

  /// Movies and Series: rows of posters or the list of groups.
  Widget _rowsView(ItemKind kind) {
    final l10n = AppLocalizations.of(context);
    return SegmentedButton<bool>(
      showSelectedIcon: false,
      segments: [
        ButtonSegment(
          value: false,
          tooltip: l10n.browseRows,
          icon: Icon(
            Icons.view_carousel_outlined,
            key: const Key('browse.rows'),
            semanticLabel: l10n.browseRows,
          ),
        ),
        ButtonSegment(
          value: true,
          tooltip: l10n.browseGroups,
          icon: Icon(
            Icons.view_list,
            key: const Key('browse.groups'),
            semanticLabel: l10n.browseGroups,
          ),
        ),
      ],
      selected: {_groupsView(kind)},
      onSelectionChanged: (v) => _showGroups(kind, v.single),
    );
  }

  /// TV: the channel lists or the guide.
  Widget _tvView() {
    final l10n = AppLocalizations.of(context);
    return SegmentedButton<bool>(
      showSelectedIcon: false,
      segments: [
        ButtonSegment(
          value: false,
          tooltip: l10n.tvList,
          icon: Icon(
            Icons.view_list,
            key: const Key('tv.list'),
            semanticLabel: l10n.tvList,
          ),
        ),
        ButtonSegment(
          value: true,
          tooltip: l10n.navGuide,
          icon: Icon(
            Icons.calendar_view_week,
            key: const Key('tv.guide'),
            semanticLabel: l10n.navGuide,
          ),
        ),
      ],
      selected: {_guide},
      onSelectionChanged: (v) => _showGuide(v.single),
    );
  }

  /// The TV layout: the menu over the left edge (TvMenu), the section beside its closed width, the remote's keys in
  /// a line at the bottom. Search (above the sections) goes to TV's list with its field focused; OK there types.
  Widget _tvScaffold(
    Widget body, {
    required List<ShellPage> pages,
    required List<SectionTab> destinations,
    required int index,
    required void Function(int) go,
  }) {
    final l10n = AppLocalizations.of(context);
    final s = widget.session;
    final search = pages.indexOf(ShellPage.tv);
    // OK on a section's entry goes into it, like Right (the next frame: the section is built by then).
    void enter(int i) {
      go(i);
      WidgetsBinding.instance.addPostFrameCallback((_) => _enterSection());
    }

    // Search: TV's search field focused — the guide's when TV shows the guide, else the channel list's
    // (the keyboard opens on OK, FieldDpadKeys).
    void searchTv() {
      go(search);
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _focus[_guide ? SearchSection.guide : SearchSection.live]!
            .requestFocus(),
      );
    }

    // A rail of icons over the section's left edge: focused, it widens over the section (dimmed behind it) instead of
    // pushing it, so nothing else moves (owner decision: the streaming apps' calm, full-screen pictures run under
    // it). While a stream runs, Now playing heads it: OK goes back to the player (the bar under the app is out of the
    // remote's reach).
    final menu = Focus(
      focusNode: _menuFocus,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.arrowRight) {
          _enterSection();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: ValueListenableBuilder(
        valueListenable: s.nowPlaying,
        builder: (context, playing, _) {
          final items = <(TvMenuEntry, VoidCallback)>[
            if (playing != null)
              (
                (
                  icon: Icons.play_circle_filled,
                  label: '${l10n.navNowPlaying}: ${playing.label}',
                  key: const Key('tv.menu.playing'),
                ),
                () => reopenPlayer(s),
              ),
            if (search >= 0)
              (
                (
                  icon: Icons.search,
                  label: l10n.navSearch,
                  key: const Key('tv.menu.search'),
                ),
                searchTv,
              ),
            for (final (i, p) in pages.indexed)
              (
                (
                  icon: destinations[i].icon,
                  label: destinations[i].label,
                  key: Key('tv.menu.${p.name}'),
                ),
                () => enter(i),
              ),
          ];
          return TvMenu(
            settings: (icon) => UpdateDot(session: s, child: icon),
            focusNode: _menuFocus,
            header: ListenableBuilder(
              listenable: s,
              builder: (context, _) => AppLogoMark(logo: s.logo, size: 40),
            ),
            selected: items.length - pages.length + index,
            entries: [for (final (e, _) in items) e],
            onSelect: (i) => items[i].$2(),
          );
        },
      ),
    );
    final still = MediaQuery.disableAnimationsOf(context);
    return Scaffold(
      body: SafeArea(
        // Not clipped: a section's backdrop (TvHero) reaches past the safe area to the screen's edges.
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            // The section starts right of the closed rail and stays there while the rail opens over it.
            Positioned.fill(
              left: TvMenu.narrow + Tokens.space,
              child: Column(
                children: [
                  Expanded(
                    child: Focus(
                      focusNode: _sectionFocus,
                      child: FocusTraversalGroup(
                        policy: SectionTraversalPolicy(menu: _menuFocus),
                        child: body,
                      ),
                    ),
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Padding(
                      padding: const EdgeInsets.only(top: Tokens.space / 2),
                      child: Text(
                        l10n.tvKeysHint,
                        key: const Key('tv.keys'),
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // The open rail dims the section behind it, so the names read and the section is clearly behind; to
            // the screen's edges, where a section's picture reaches (TvHero).
            Positioned(
              left: -TvScope.overscan.left,
              top: -TvScope.overscan.top,
              right: -TvScope.overscan.right,
              bottom: -TvScope.overscan.bottom,
              child: IgnorePointer(
                child: ListenableBuilder(
                  listenable: _menuFocus,
                  builder: (context, _) => AnimatedOpacity(
                    opacity: _menuFocus.hasFocus ? 1 : 0,
                    duration: still ? Duration.zero : Tokens.motion,
                    child: const ColoredBox(color: Colors.black54),
                  ),
                ),
              ),
            ),
            Positioned(left: 0, top: 0, bottom: 0, child: menu),
          ],
        ),
      ),
    );
  }

  /// All of it by the width it is laid out in: a page over it (the player shrinking the window to its mini player)
  /// keeps it from being laid out, so the sections stay as they are, with their scroll and focus, until it shows again.
  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, c) => _layout(context, c.maxWidth));

  Widget _layout(BuildContext context, double width) {
    final l10n = AppLocalizations.of(context);
    final s = widget.session;
    _tv = TvScope.of(context);
    final phone = !_tv && width < Tokens.wideLayout;
    final onTop = !phone && tabsOnTop(context);
    final pages = _pages = shellPages(
      provider: s.hasProvider,
      premiumize: s.premiumizeToken != null,
      bar: phone || onTop,
    );
    // Unlinked while shown (another profile), no provider, or Settings in a window made narrow: the first there is.
    if (!pages.contains(_page)) _page = pages.first;
    // Settings alone (no provider, nothing linked): no navigation, which needs two destinations.
    final nav = pages.length > 1;
    final index = pages.indexOf(_page);
    // OK on a destination keeps the focus there, so the next arrow goes into the new section. A tap, a swipe or a
    // field of the old section (Settings' search) hands it to the menu, so nothing left behind keeps the keys.
    void go(int i) {
      setState(() => _page = pages[i]);
      if (!_menuFocus.hasFocus) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _focusMenu());
      }
    }

    // Each with its icon, the filled one while it is shown (the bar) and Apple's symbol.
    final destinations = [
      for (final p in pages)
        switch (p) {
          ShellPage.home => (
            icon: Icons.home_outlined,
            filled: Icons.home,
            symbol: 'house',
            label: l10n.navHome,
          ),
          ShellPage.tv => (
            icon: Icons.live_tv,
            filled: Icons.live_tv,
            symbol: 'tv',
            label: l10n.navLive,
          ),
          ShellPage.movies => (
            icon: Icons.movie_outlined,
            filled: Icons.movie,
            symbol: 'film',
            label: l10n.navMovies,
          ),
          ShellPage.series => (
            icon: Icons.video_library_outlined,
            filled: Icons.video_library,
            symbol: 'rectangle.stack',
            label: l10n.navSeries,
          ),
          ShellPage.mediathek => (
            icon: Icons.account_balance_outlined,
            filled: Icons.account_balance,
            symbol: 'play.rectangle.on.rectangle',
            label: l10n.mediathek,
          ),
          ShellPage.premiumize => (
            icon: Icons.cloud_outlined,
            filled: Icons.cloud,
            symbol: 'cloud',
            label: l10n.premiumize,
          ),
          ShellPage.settings => (
            icon: Icons.settings_outlined,
            filled: Icons.settings,
            symbol: 'gearshape',
            label: l10n.navSettings,
          ),
        },
    ];
    Widget browse(SearchSection section, ItemKind kind) {
      final rows = !_groupsView(kind);
      return _search(
        section,
        BrowseScreen(
          key: ValueKey(section),
          session: s,
          kind: kind,
          entry: kind == ItemKind.live && _tv ? _entry : null,
          rows: rows,
        ),
        sortKind: kind,
        over: phone && kind != ItemKind.live && rows,
      );
    }

    final guide = ValueListenableBuilder(
      valueListenable: _guideGroup,
      builder: (context, group, guide) =>
          _search(SearchSection.guide, guide!, group: group),
      child: GuideScreen(
        session: s,
        group: _guideGroup,
        entry: _tv ? _entry : null,
      ),
    );
    final own = _ownSearch[_page];
    final page = switch (_page) {
      ShellPage.home => HomeScreen(
        session: s,
        // Jump in: the sections Home leads to, each going there as the menu would; TV's list and its guide apart.
        jumps: [
          for (final (i, p) in pages.indexed)
            for (final guide in [false, true])
              if (p == ShellPage.tv ||
                  (!guide &&
                      (p == ShellPage.movies ||
                          p == ShellPage.series ||
                          p == ShellPage.mediathek)))
                (
                  icon: guide ? Icons.calendar_view_week : destinations[i].icon,
                  label: guide ? l10n.navGuide : destinations[i].label,
                  key: Key('home.jump.${guide ? 'guide' : p.name}'),
                  section: sectionOf(p, guide: guide),
                  // On TV straight into the section, as OK on the menu does (after go's menu focus, a frame later).
                  onTap: () {
                    if (p == ShellPage.tv) _showGuide(guide);
                    go(i);
                    if (_tv) {
                      WidgetsBinding.instance.addPostFrameCallback(
                        (_) => _enterSection(),
                      );
                    }
                  },
                ),
        ],
      ),
      ShellPage.tv =>
        _showsGuide ? guide : browse(SearchSection.live, ItemKind.live),
      ShellPage.movies => browse(SearchSection.movies, ItemKind.movie),
      ShellPage.series => browse(SearchSection.series, ItemKind.series),
      ShellPage.mediathek => MediathekScreen(
        session: s,
        query: own!.text,
        focus: own.focus,
        bodyFocus: _contentFocus,
      ),
      ShellPage.premiumize => PremiumizeLibraryScreen(
        session: s,
        query: own!.text,
        focus: own.focus,
        bodyFocus: _contentFocus,
      ),
      ShellPage.settings => SettingsScreen(session: s, focus: _settingsFocus),
    };
    final section = _section;
    final currentKind = switch (_page) {
      ShellPage.movies => ItemKind.movie,
      ShellPage.series => ItemKind.series,
      _ => null,
    };
    final isRows = currentKind != null && !_groupsView(currentKind);
    final isGroupsList =
        (_page == ShellPage.tv && !_showsGuide) ||
        (currentKind != null && _groupsView(currentKind));
    // The page's picture runs behind the status bar and the search row.
    final behindTop =
        phone && (_page == ShellPage.home || isRows || own != null);
    final behindBottom =
        phone &&
        (behindTop || (isGroupsList && !Reach.searchAtBottom(context)));
    // Offline has its own bar, which says why the sync failed.
    bool showsSyncError() =>
        !s.syncing && s.syncError != null && !s.online.offline.value;
    Widget syncErrorBanner() => MaterialBanner(
      content: Text(l10n.syncFailed(s.syncError!)),
      actions: [TextButton(onPressed: s.sync, child: Text(l10n.retry))],
    );
    // A new section fades in (only the new one is built: the old one is gone at once, so finders and focus never
    // see two sections).
    final fadedPage = TweenAnimationBuilder<double>(
      key: ValueKey((_page, _showsGuide)),
      tween: Tween(begin: 0, end: 1),
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Tokens.motion,
      curve: Curves.easeOut,
      builder: (context, t, child) => Opacity(opacity: t, child: child),
      child: page,
    );
    final body = behindTop
        ? ListenableBuilder(
            listenable: Listenable.merge([
              s,
              s.recordings.conflict,
              s.online.offline,
            ]),
            builder: (context, _) {
              final hasBanner =
                  s.recordings.conflict.value != null ||
                  s.online.offline.value ||
                  showsSyncError();
              final topInset = MediaQuery.paddingOf(context).top;
              return Stack(
                fit: StackFit.expand,
                children: [
                  Column(
                    children: [
                      // Banners sit under the status bar and take layout room; fadedPage stays at index 1 so its
                      // state isn't remounted when a banner appears or disappears.
                      if (hasBanner)
                        Padding(
                          padding: EdgeInsets.only(top: topInset),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              RecordingConflict(session: s),
                              OfflineBar(session: s),
                              if (showsSyncError()) syncErrorBanner(),
                            ],
                          ),
                        )
                      else
                        const SizedBox.shrink(),
                      Expanded(
                        child: MediaQuery.removePadding(
                          context: context,
                          removeTop: hasBanner,
                          child: fadedPage,
                        ),
                      ),
                    ],
                  ),
                  // Home has a ring round its Settings button instead: a line would cut across the hero.
                  if (s.syncing && _page != ShellPage.home)
                    Positioned(
                      top: topInset,
                      left: 0,
                      right: 0,
                      child: const IgnorePointer(
                        child: LinearProgressIndicator(minHeight: 2),
                      ),
                    ),
                ],
              );
            },
          )
        : Column(
            children: [
              RecordingConflict(session: s),
              OfflineBar(session: s),
              ListenableBuilder(
                listenable: Listenable.merge([s, s.online.offline]),
                builder: (context, _) {
                  if (s.syncing) {
                    return const LinearProgressIndicator(minHeight: 2);
                  }
                  if (showsSyncError()) return syncErrorBanner();
                  return const SizedBox(height: 2);
                },
              ),
              Expanded(child: fadedPage),
            ],
          );
    // Typing in a section searches it; `/` and Ctrl/Cmd+F focus its field (in Settings: the settings search; on Home,
    // which has no field of its own: Search everything).
    // SectionScope: everything in the shell (the menu too) knows the section's colour.
    final searchAll = _page == ShellPage.home;
    return SectionScope(
      section: _colours,
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _back();
        },
        child: TypeToSearch(
          focus: searchAll
              ? null
              : (own?.focus ?? _focus[section] ?? _settingsFocus),
          field: own?.text ?? _queries[section],
          onSearch: searchAll
              ? (q) {
                  // Two keys within a frame open one page.
                  if (ModalRoute.of(context)?.isCurrent == false) return;
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => SearchAllScreen(session: s, query: q),
                    ),
                  );
                }
              : null,
          child: Builder(
            builder: (context) {
              if (_tv && nav) {
                // No wash on the TV: the sections' own pictures carry the colour (TvHero), and a band of colour
                // under them only muddied them; the section's colour stays on the menu's mark.
                return _tvScaffold(
                  body,
                  pages: pages,
                  destinations: destinations,
                  index: index,
                  go: go,
                );
              }
              if (onTop) {
                return GlassBackdrop(
                  section: _colours,
                  child: Scaffold(
                    body: SafeArea(
                      child: Column(
                        children: [
                          // The bar in the middle of the screen's top row, the logo and Settings at its ends.
                          SizedBox(
                            height: _topBarHeight,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: Tokens.space * 2,
                              ),
                              child: NavigationToolbar(
                                leading: Center(
                                  widthFactor: 1,
                                  child: AppLogoMark(logo: s.logo, size: 32),
                                ),
                                middle: nav
                                    ? Focus(
                                        focusNode: _menuFocus,
                                        child: SectionBar(
                                          top: true,
                                          tabs: destinations,
                                          selected: index,
                                          onSelect: go,
                                        ),
                                      )
                                    : null,
                                trailing: pages.contains(ShellPage.settings)
                                    ? null
                                    : Center(
                                        widthFactor: 1,
                                        child: SettingsButton(
                                          key: const Key('nav.settings'),
                                          session: s,
                                          glass: true,
                                        ),
                                      ),
                              ),
                            ),
                          ),
                          Expanded(child: body),
                        ],
                      ),
                    ),
                  ),
                );
              }
              if (!phone) {
                final settings = pages.indexOf(ShellPage.settings);
                // The section's colours light the whole window (GlassBackdrop), under the rail too, so each section has
                // its own mood; the text on it keeps AA (theme_test.dart).
                return GlassBackdrop(
                  section: _colours,
                  child: Scaffold(
                    body: SafeArea(
                      child: Row(
                        children: [
                          if (nav)
                            Focus(
                              focusNode: _menuFocus,
                              child: Glass(
                                margin: const EdgeInsets.all(Tokens.space),
                                borderRadius: BorderRadius.circular(
                                  Tokens.radius * 2,
                                ),
                                blur: false,
                                child: NavigationRail(
                                  backgroundColor: Colors.transparent,
                                  selectedIndex: index == settings
                                      ? null
                                      : index,
                                  labelType: NavigationRailLabelType.all,
                                  // A low window (a phone held sideways) scrolls the sections.
                                  scrollable: true,
                                  // Settings stands apart, at the bottom (owner decision).
                                  trailingAtBottom: true,
                                  trailing: _RailSettings(
                                    session: s,
                                    label: l10n.navSettings,
                                    selected: index == settings,
                                    onTap: () => go(settings),
                                  ),
                                  leading: ListenableBuilder(
                                    listenable: s,
                                    builder: (context, _) => Padding(
                                      padding: const EdgeInsets.only(
                                        bottom: Tokens.space,
                                      ),
                                      child: AppLogoMark(
                                        logo: s.logo,
                                        size: 40,
                                      ),
                                    ),
                                  ),
                                  onDestinationSelected: go,
                                  // The shown section's colour, with a white icon (AA on every section colour).
                                  indicatorColor: sectionColour(
                                    context,
                                    _colours,
                                  ),
                                  destinations: [
                                    for (final d in destinations.take(settings))
                                      NavigationRailDestination(
                                        icon: Icon(d.icon),
                                        selectedIcon: Icon(
                                          d.icon,
                                          color: Colors.white,
                                        ),
                                        label: Text(d.label),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          Expanded(child: body),
                        ],
                      ),
                    ),
                  ),
                );
              }
              // Phones: a horizontal fling moves to the neighbouring section (owner decision), except on the guide,
              // where a horizontal drag scrolls time. The backdrop covers from the very top behind the status bar;
              // the bottom bar is a floating glass capsule, with extendBody so lists flow behind and around it.
              final light = Theme.of(context).brightness == Brightness.light;
              return AnnotatedRegion<SystemUiOverlayStyle>(
                value: SystemUiOverlayStyle(
                  statusBarColor: Colors.transparent,
                  statusBarIconBrightness: light
                      ? Brightness.dark
                      : Brightness.light,
                  // iOS interprets statusBarBrightness as the background brightness behind the status icons.
                  statusBarBrightness: light
                      ? Brightness.light
                      : Brightness.dark,
                ),
                child: Scaffold(
                  extendBody: true,
                  // Plain under a hero, whose picture carries the colour and fades into the surface.
                  body: _PhoneBackdrop(
                    section: behindTop ? null : _colours,
                    child: SafeArea(
                      top: !behindTop,
                      bottom: !behindBottom,
                      child: SectionSwipe(
                        enabled: section != SearchSection.guide,
                        onPrevious: index > 0 ? () => go(index - 1) : null,
                        onNext: index < destinations.length - 1
                            ? () => go(index + 1)
                            : null,
                        child: body,
                      ),
                    ),
                  ),
                  bottomNavigationBar: nav
                      ? Focus(
                          focusNode: _menuFocus,
                          child: Builder(
                            builder: (context) => Padding(
                              padding: EdgeInsets.fromLTRB(
                                Tokens.space * 2,
                                // The mini player's place, so the lists end above it.
                                MiniRoom.maybeOf(context) ?? false
                                    ? MiniPlayer.room
                                    : 0,
                                Tokens.space * 2,
                                tabBarGap(context),
                              ),
                              child: SectionBar(
                                tabs: destinations,
                                selected: index,
                                onSelect: go,
                              ),
                            ),
                          ),
                        )
                      : null,
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// The iPad's top row: Apple's floating bar with a little air.
const _topBarHeight = 56.0;

/// Settings at the rail's bottom, drawn as its destinations are.
class _RailSettings extends StatelessWidget {
  const _RailSettings({
    required this.session,
    required this.label,
    required this.selected,
    required this.onTap,
  });
  final Session session;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      selected: selected,
      child: InkResponse(
        key: const Key('nav.settings'),
        onTap: onTap,
        containedInkWell: true,
        customBorder: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(Tokens.radius)),
        ),
        child: SizedBox(
          width: 72,
          child: Column(
            children: [
              Container(
                width: 56,
                height: 32,
                decoration: ShapeDecoration(
                  shape: const StadiumBorder(),
                  color: selected ? sectionColour(context) : Colors.transparent,
                ),
                child: Center(
                  child: UpdateDot(
                    session: session,
                    child: Icon(
                      Icons.settings_outlined,
                      color: selected
                          ? Colors.white
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: Tokens.space / 2),
              Text(label, style: theme.textTheme.labelMedium),
              const SizedBox(height: Tokens.space),
            ],
          ),
        ),
      ),
    );
  }
}

/// TV: Up and Down stay in the section. Directional focus looks at the whole screen, so Down on a list's last row
/// (or Up on the first) found a menu entry below or above it, and the remote seemed to jump out of the list. While
/// this policy moves up or down, the menu's entries can't take the focus; Left and Right reach it as before. Every
/// arrow path asks the focused node's group policy (the D-pad, FieldDpadKeys in a field), so all of them follow.
class SectionTraversalPolicy extends ReadingOrderTraversalPolicy {
  SectionTraversalPolicy({required this.menu})
    : super(requestFocusCallback: revealFocus);
  final FocusNode menu;

  @override
  bool inDirection(FocusNode currentNode, TraversalDirection direction) {
    if (direction == TraversalDirection.left ||
        direction == TraversalDirection.right) {
      return super.inDirection(currentNode, direction);
    }
    final was = menu.descendantsAreFocusable;
    menu.descendantsAreFocusable = false;
    try {
      return super.inDirection(currentNode, direction);
    } finally {
      menu.descendantsAreFocusable = was;
    }
  }
}

/// A horizontal fling over [child] calls [onNext] (fling left) or [onPrevious] (fling right). Slow drags do nothing,
/// and horizontal lists inside (continue watching) keep their own drags: the gesture arena gives them to the
/// innermost scrollable first. Debugging: a swipe that does nothing usually lost the arena to such a list.
class SectionSwipe extends StatelessWidget {
  const SectionSwipe({
    super.key,
    required this.child,
    this.enabled = true,
    this.onPrevious,
    this.onNext,
  });
  final Widget child;
  final bool enabled;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  /// How fast a fling must be (logical px per second) to count.
  static const minVelocity = 600.0;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragEnd: (d) {
        final v = d.primaryVelocity ?? 0;
        if (v <= -minVelocity) onNext?.call();
        if (v >= minVelocity) onPrevious?.call();
      },
      child: child,
    );
  }
}

/// A phone section's ground: the section's lights ([GlassBackdrop]), or the plain surface under a hero (null).
class _PhoneBackdrop extends StatelessWidget {
  const _PhoneBackdrop({required this.section, required this.child});
  final Section? section;
  final Widget child;

  @override
  Widget build(BuildContext context) => section == null
      ? Material(color: Theme.of(context).colorScheme.surface, child: child)
      : GlassBackdrop(section: section, child: child);
}
