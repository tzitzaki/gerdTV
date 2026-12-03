// The app shell (docs/DESIGN.md): a sidebar on wide windows (desktop, tablet), a bottom bar on phones. Sections:
// TV (the channel lists or the guide grid, switched beside its search field and remembered), Movies, Series (all three
// only with a provider: setup can be skipped), Premiumize while an account is linked, Settings; Settings alone shows
// without a navigation bar. TV, Movies and Series have their own search on top (section_search.dart), whose
// query the shell keeps while another section is shown. While a sync runs, a thin bar shows at the top; a failed sync
// says so with a retry, over the cached catalogue. On phones a horizontal fling switches to the neighbouring section
// (not on the guide, whose grid scrolls sideways).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'app_logo.dart';
import 'browse_screen.dart';
import 'guide_screen.dart';
import 'premiumize_screen.dart';
import 'section_search.dart';
import 'recordings_screen.dart';
import 'settings_screen.dart';

/// A section of the navigation.
enum ShellPage { tv, movies, series, premiumize, settings }

/// How long "Press Back again to exit" waits for the second Back (Android).
const exitBackWindow = Duration(seconds: 2);

/// Profile setting: TV shows the guide grid ("guide") or the channel lists (default).
const tvViewSetting = 'tv_view';

/// The sections shown: TV, Movies and Series only with a provider, Premiumize only while an account is linked.
List<ShellPage> shellPages({
  required bool provider,
  required bool premiumize,
}) => [
  for (final p in ShellPage.values)
    if (switch (p) {
      ShellPage.tv || ShellPage.movies || ShellPage.series => provider,
      ShellPage.premiumize => premiumize,
      ShellPage.settings => true,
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
  /// By name, not by index: linking or unlinking Premiumize (in Settings) moves the indexes.
  ShellPage _page = ShellPage.tv;
  late bool _guide =
      widget.session.library?.setting(key: tvViewSetting) == 'guide';

  /// The search of the section shown (Settings has its own, Premiumize none).
  SearchSection? get _section => switch (_page) {
    ShellPage.tv => _guide ? SearchSection.guide : SearchSection.live,
    ShellPage.movies => SearchSection.movies,
    ShellPage.series => SearchSection.series,
    ShellPage.premiumize || ShellPage.settings => null,
  };
  final _queries = {
    for (final s in SearchSection.values) s: TextEditingController(),
  };
  final _focus = {for (final s in SearchSection.values) s: FocusNode()};
  final _settingsFocus = FocusNode();

  /// Around the menu (the rail, or the phone's bottom bar); never focused itself, only its destinations are.
  /// The menu is where a remote starts, where a section switch leaves the focus, and where Back leads (_focusMenu).
  /// Debugging a remote that seems stuck: print FocusManager.instance.primaryFocus; a node covering the whole window
  /// (as the shell's own focus once was) has no neighbour in any direction, so no arrow moves it.
  final _menuFocus = FocusNode(skipTraversal: true, canRequestFocus: false);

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

  @override
  void initState() {
    super.initState();
    // At start the menu takes the focus, so the first arrow on a remote already moves (and typing still searches:
    // TypeToSearch sits above the menu).
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusMenu());
  }

  /// Focuses the shown section's destination in the menu. Its destinations are the menu's focusable descendants in
  /// order (one InkResponse each). Without a menu (Settings alone) nothing is focused, and the first arrow picks the
  /// page's first control by itself (the route's scope has no focused child then).
  void _focusMenu() {
    if (!mounted) return;
    final targets = _menuFocus.traversalDescendants.toList();
    if (targets.isEmpty) return;
    final pages = shellPages(
      provider: widget.session.hasProvider,
      premiumize: widget.session.premiumizeToken != null,
    );
    final i = pages.indexOf(_page).clamp(0, targets.length - 1);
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
    _settingsFocus.dispose();
    _guideGroup.dispose();
    _menuFocus.dispose();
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
    // The brand where there is no rail (narrower than Tokens.wideLayout: phones, narrow windows), whose top carries
    // the logo otherwise. Rebuilt when the logo is changed in Settings → Appearance.
    leading: MediaQuery.sizeOf(context).width < Tokens.wideLayout
        ? ListenableBuilder(
            listenable: widget.session,
            builder: (context, _) => AppLogoMark(
              key: const Key('search.logo'),
              logo: widget.session.logo,
              size: 32,
            ),
          )
        : null,
    child: child,
  );

  /// Beside the search field: on TV the list/guide switch, and with the lists the groups' sort.
  Widget? _actions(ItemKind? sortKind) {
    final sort = sortKind == null
        ? null
        : GroupSortButton(session: widget.session, kind: sortKind);
    if (_page != ShellPage.tv) return sort;
    return Row(mainAxisSize: MainAxisSize.min, children: [_tvView(), ?sort]);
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

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final s = widget.session;
    final pages = shellPages(
      provider: s.hasProvider,
      premiumize: s.premiumizeToken != null,
    );
    // Unlinked while shown (another profile), or no provider: the first section there is.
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

    final destinations = [
      for (final p in pages)
        switch (p) {
          ShellPage.tv => (Icons.live_tv, l10n.navLive),
          ShellPage.movies => (Icons.movie_outlined, l10n.navMovies),
          ShellPage.series => (Icons.video_library_outlined, l10n.navSeries),
          ShellPage.premiumize => (Icons.cloud_outlined, l10n.premiumize),
          ShellPage.settings => (Icons.settings_outlined, l10n.navSettings),
        },
    ];
    Widget browse(SearchSection section, ItemKind kind) => _search(
      section,
      BrowseScreen(key: ValueKey(section), session: s, kind: kind),
      sortKind: kind,
    );
    final page = switch (_page) {
      ShellPage.tv =>
        _guide
            ? ValueListenableBuilder(
                valueListenable: _guideGroup,
                builder: (context, group, guide) =>
                    _search(SearchSection.guide, guide!, group: group),
                child: GuideScreen(session: s, group: _guideGroup),
              )
            : browse(SearchSection.live, ItemKind.live),
      ShellPage.movies => browse(SearchSection.movies, ItemKind.movie),
      ShellPage.series => browse(SearchSection.series, ItemKind.series),
      ShellPage.premiumize => PremiumizeScreen(session: s),
      ShellPage.settings => SettingsScreen(session: s, focus: _settingsFocus),
    };
    final section = _section;
    final body = Column(
      children: [
        RecordingConflict(session: s),
        ListenableBuilder(
          listenable: s,
          builder: (context, _) {
            if (s.syncing) return const LinearProgressIndicator(minHeight: 2);
            if (s.syncError != null) {
              return MaterialBanner(
                content: Text(l10n.syncFailed(s.syncError!)),
                actions: [
                  TextButton(onPressed: s.sync, child: Text(l10n.retry)),
                ],
              );
            }
            return const SizedBox(height: 2);
          },
        ),
        // A new section fades in (only the new one is built: the old one is gone at once, so finders and focus never
        // see two sections).
        Expanded(
          child: TweenAnimationBuilder<double>(
            key: ValueKey((_page, _guide)),
            tween: Tween(begin: 0, end: 1),
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : Tokens.motion,
            curve: Curves.easeOut,
            builder: (context, t, child) => Opacity(opacity: t, child: child),
            child: page,
          ),
        ),
      ],
    );
    // Typing in a section searches it; `/` and Ctrl/Cmd+F focus its field (in Settings: the settings search).
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: TypeToSearch(
        focus: section == null ? _settingsFocus : _focus[section]!,
        field: section == null ? null : _queries[section],
        child: LayoutBuilder(
          builder: (context, c) {
            if (c.maxWidth >= Tokens.wideLayout) {
              return Scaffold(
                body: SafeArea(
                  child: Row(
                    children: [
                      if (nav) ...[
                        Focus(
                          focusNode: _menuFocus,
                          child: NavigationRail(
                            selectedIndex: index,
                            labelType: NavigationRailLabelType.all,
                            leading: ListenableBuilder(
                              listenable: s,
                              builder: (context, _) => Padding(
                                padding: const EdgeInsets.only(
                                  bottom: Tokens.space,
                                ),
                                child: AppLogoMark(logo: s.logo, size: 40),
                              ),
                            ),
                            onDestinationSelected: go,
                            destinations: [
                              for (final d in destinations)
                                NavigationRailDestination(
                                  icon: Icon(d.$1),
                                  label: Text(d.$2),
                                ),
                            ],
                          ),
                        ),
                        const VerticalDivider(width: 1),
                      ],
                      Expanded(child: body),
                    ],
                  ),
                ),
              );
            }
            // Phones: a horizontal fling moves to the neighbouring section (owner decision), except on the guide,
            // where a horizontal drag scrolls time.
            return Scaffold(
              body: SafeArea(
                child: SectionSwipe(
                  enabled: section != SearchSection.guide,
                  onPrevious: index > 0 ? () => go(index - 1) : null,
                  onNext: index < destinations.length - 1
                      ? () => go(index + 1)
                      : null,
                  child: body,
                ),
              ),
              bottomNavigationBar: nav
                  ? Focus(
                      focusNode: _menuFocus,
                      child: NavigationBar(
                        selectedIndex: index,
                        onDestinationSelected: go,
                        destinations: [
                          for (final d in destinations)
                            NavigationDestination(
                              icon: Icon(d.$1),
                              label: d.$2,
                            ),
                        ],
                      ),
                    )
                  : null,
            );
          },
        ),
      ),
    );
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
