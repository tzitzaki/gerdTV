// How a section's items are shown (owner decision): compact list, list (logo, number, name, what's on now with its
// progress, what's next), tiles, large tiles. Chosen per section in Settings → Lists, switched with the list bar's
// toggle; stored as the profile setting `list_mode_<kind>`. These widgets take plain data, so tests need no core.
// Favourites: a star marks one on its row or tile; the item's menu (a right click, the row's ⋮ on desktop), a long
// press, or a long OK on the remote (LongOk) toggles it.
// On a channel the long press or long OK opens its menu instead (showChannelMenu).

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../glass.dart';
import '../l10n/gen/app_localizations.dart';
import '../player/live_edge.dart' show clockLabel;
import '../services/session.dart' show isDesktop;
import '../src/rust/api/library.dart';
import '../src/rust/api/pairing.dart' show playLinkText;
import '../src/rust/api/premiumize.dart' show PmResume;
import '../theme.dart';
import 'details_screen.dart' show hoursMinutes;
import 'downloads_screen.dart';
import 'group_menus.dart' show MenuEntry;
import 'logo.dart';
import 'search_text.dart';
import 'names.dart';

enum ListMode { compact, list, tiles, largeTiles }

/// The compact list's rows: dense and 4 density steps tighter than Material's, 32 px for one line.
const listCompactDensity = VisualDensity(horizontal: -2, vertical: -4);

/// The profile setting that holds a section's mode.
String listModeSetting(ItemKind kind) => 'list_mode_${kind.name}';

/// Live TV starts as a list (now/next matters there); movies and series as tiles (posters).
ListMode defaultListMode(ItemKind kind) =>
    kind == ItemKind.live ? ListMode.list : ListMode.tiles;

ListMode parseListMode(String? v, ItemKind kind) => ListMode.values.firstWhere(
  (m) => m.name == v,
  orElse: () => defaultListMode(kind),
);

String listModeLabel(AppLocalizations l10n, ListMode m) => switch (m) {
  ListMode.compact => l10n.listModeCompact,
  ListMode.list => l10n.listModeList,
  ListMode.tiles => l10n.listModeTiles,
  ListMode.largeTiles => l10n.listModeLargeTiles,
};

IconData listModeIcon(ListMode m) => switch (m) {
  ListMode.compact => Icons.view_headline,
  ListMode.list => Icons.view_list,
  ListMode.tiles => Icons.grid_view,
  ListMode.largeTiles => Icons.view_module,
};

/// The order of a list (owner decision): provider order (the default), by name both ways, channel number (live),
/// year, recently added and rating (movies and series; added and rating only Xtream Codes sends). Chosen with the
/// list's sort button, remembered per section for its groups and its items (profile settings
/// `sort_<kind>_groups` / `sort_<kind>_items`; the core maps the value to a fixed ORDER BY, `db::Sort`).
/// Favourites, zapping and the guide's channels follow the items' order.
enum ListSort {
  provider('provider'),
  nameAsc('name_asc'),
  nameDesc('name_desc'),
  number('number'),
  yearDesc('year_desc'),
  yearAsc('year_asc'),
  added('added'),
  rating('rating');

  const ListSort(this.value);

  /// The setting's value, as the core parses it.
  final String value;
}

String sortSetting(ItemKind kind, {required bool groups}) =>
    'sort_${kind.name}_${groups ? 'groups' : 'items'}';

ListSort parseSort(String? v) => ListSort.values.firstWhere(
  (s) => s.value == v,
  orElse: () => ListSort.provider,
);

/// The orders that make sense for a list: groups only by name; numbers only for channels; years, dates and ratings
/// only for movies and series, dates and ratings only where the source sends them (Xtream Codes).
List<ListSort> sortOptions(
  ItemKind kind, {
  required bool groups,
  required bool xtream,
}) => [
  ListSort.provider,
  ListSort.nameAsc,
  ListSort.nameDesc,
  if (!groups && kind == ItemKind.live) ListSort.number,
  if (!groups && kind != ItemKind.live) ...[
    ListSort.yearDesc,
    ListSort.yearAsc,
    if (xtream) ...[ListSort.added, ListSort.rating],
  ],
];

String sortLabel(AppLocalizations l10n, ListSort s) => switch (s) {
  ListSort.provider => l10n.sortProvider,
  ListSort.nameAsc => l10n.sortNameAsc,
  ListSort.nameDesc => l10n.sortNameDesc,
  ListSort.number => l10n.sortNumber,
  ListSort.yearDesc => l10n.sortYearDesc,
  ListSort.yearAsc => l10n.sortYearAsc,
  ListSort.added => l10n.sortAdded,
  ListSort.rating => l10n.sortRating,
};

/// The sort button of a list's top bar: a menu of [options] with the current one checked.
class SortButton extends StatelessWidget {
  const SortButton({
    super.key,
    required this.value,
    required this.options,
    required this.onSelected,
  });
  final ListSort value;
  final List<ListSort> options;
  final ValueChanged<ListSort> onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return PopupMenuButton<ListSort>(
      key: const Key('list.sort'),
      tooltip: l10n.sortTooltip,
      icon: const Icon(Icons.sort),
      initialValue: value,
      onSelected: onSelected,
      itemBuilder: (_) => [
        for (final s in options)
          CheckedPopupMenuItem(
            key: Key('sort.${s.value}'),
            value: s,
            checked: s == value,
            child: Text(sortLabel(l10n, s)),
          ),
      ],
    );
  }
}

IconData kindIcon(ItemKind k) => switch (k) {
  ItemKind.live => Icons.live_tv,
  ItemKind.movie => Icons.movie_outlined,
  ItemKind.series => Icons.video_library_outlined,
  ItemKind.episode => Icons.play_circle_outline,
};

/// How far the programme has run, 0…1.
double progressOf(ProgrammeInfo p, DateTime now) {
  final t = now.millisecondsSinceEpoch / 1000;
  return ((t - p.start) / (p.stop - p.start)).clamp(0.0, 1.0);
}

/// The items of one group, or search results, in [mode]: a list for the list modes, a grid for the tile modes.
/// [nowNext] holds what is on for live items (missing: no guide); [onNearEnd] loads the next page.
/// Search results add [leading] and [trailing] slivers (matching groups, programmes, the "Also in" line), bold the
/// [highlight] query in names and show each item's group.
class ItemsView extends StatelessWidget {
  const ItemsView({
    super.key,
    required this.mode,
    required this.items,
    required this.nowNext,
    required this.onTap,
    required this.now,
    this.loading = false,
    this.onNearEnd,
    this.leading = const [],
    this.trailing = const [],
    this.highlight,
    this.favourites = const {},
    this.onFavourite,
    this.watched = const {},
    this.resumes = const {},
    this.menu,
    this.autofocusFirst = false,
    this.onFocusItem,
  });
  final ListMode mode;
  final List<ItemInfo> items;
  final Map<String, NowNext> nowNext;
  final void Function(ItemInfo) onTap;
  final DateTime now;
  final bool loading;
  final VoidCallback? onNearEnd;
  final List<Widget> leading;
  final List<Widget> trailing;
  final String? highlight;

  /// The favourites' keys (a star mark); [onFavourite] toggles one (null: no menu, no hold).
  final Set<String> favourites;
  final void Function(ItemInfo)? onFavourite;

  /// The watched movies' and episodes' keys (a check mark).
  final Set<String> watched;

  /// How far started movies and episodes got, by key (Session.resumes): a bar and "Stopped at".
  final Map<String, PmResume> resumes;

  /// An item's further menu entries (own groups, own names); with them every kind's long hold opens the menu.
  final List<MenuEntry> Function(ItemInfo)? menu;

  /// The first item takes the focus when nothing else has it (a group opened on a TV: the remote starts on the
  /// list, not on the page's back arrow above it).
  final bool autofocusFirst;

  /// Told the item that got the focus (TV's channel details beside the list).
  final void Function(ItemInfo)? onFocusItem;

  @override
  Widget build(BuildContext context) {
    final count = items.length + (loading ? 1 : 0);
    Widget cell(BuildContext context, int i) {
      if (i == items.length) {
        return mode == ListMode.compact || mode == ListMode.list
            ? const SkeletonRow()
            : const Skeleton();
      }
      final it = items[i];
      final nn = nowNext[it.key];
      final fav = onFavourite == null ? null : () => onFavourite!(it);
      // The item's menu (the row's ⋮ on desktop, a right click): favourite, watch for a channel, the extras.
      final itemMenu = fav == null
          ? null
          : () => showChannelMenu(
              context,
              it,
              favourite: favourites.contains(it.key),
              onWatch: it.kind == ItemKind.live ? () => onTap(it) : null,
              onFavourite: fav,
              extra: menu?.call(it) ?? const [],
            );
      // A long press or held OK: the menu on a channel (or with extras), else it toggles the favourite (owner
      // decision: holding OK on a movie or series favourites it).
      final hold = it.kind != ItemKind.live && menu == null ? fav : itemMenu;
      final cellWidget = switch (mode) {
        ListMode.compact || ListMode.list => ItemRow(
          item: it,
          nowNext: nn,
          compact: mode == ListMode.compact,
          now: now,
          onTap: () => onTap(it),
          highlight: highlight,
          favourite: favourites.contains(it.key),
          watched: watched.contains(it.key),
          resume: resumes[it.key],
          onHold: hold,
          onMenu: itemMenu,
          autofocus: autofocusFirst && i == 0,
        ),
        _ => ItemCard(
          item: it,
          nowNext: nn,
          large: mode == ListMode.largeTiles,
          onTap: () => onTap(it),
          highlight: highlight,
          favourite: favourites.contains(it.key),
          watched: watched.contains(it.key),
          resume: resumes[it.key],
          onHold: hold,
          onMenu: itemMenu,
          autofocus: autofocusFirst && i == 0,
        ),
      };
      final cellOk = hold == null
          ? cellWidget
          : LongOk(onTap: () => onTap(it), onLong: hold, child: cellWidget);
      // The first screenful comes in one after the other (Lively motion).
      return Entrance(
        index: i,
        child: onFocusItem == null
            ? cellOk
            : Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (on) {
                  if (on) onFocusItem!(it);
                },
                child: cellOk,
              ),
      );
    }

    final body = switch (mode) {
      // Compact rows are all one line high, so one row measured is enough: a jump or a drag of the scrollbar through
      // thousands of channels goes straight there instead of laying out every row on the way. The other lists can't:
      // a row's height follows its texts (what's on, a started film's bar, a search result's group).
      ListMode.compact when highlight == null =>
        SliverPrototypeExtentList.builder(
          itemCount: items.length,
          itemBuilder: cell,
          // Laid out but never seen: out of reach of the keys and the screen reader too.
          prototypeItem: ExcludeFocus(
            child: ExcludeSemantics(
              child: ItemRow(
                item: const ItemInfo(
                  key: 'row.height',
                  kind: ItemKind.live,
                  name: 'X',
                  category: '',
                  logo: '',
                  archiveDays: 0,
                  group: '',
                ),
                nowNext: null,
                compact: true,
                now: now,
                onTap: () {},
              ),
            ),
          ),
        ),
      ListMode.compact ||
      ListMode.list => SliverList.builder(itemCount: count, itemBuilder: cell),
      _ => SliverPadding(
        padding: const EdgeInsets.all(Tokens.space),
        sliver: SliverGrid.builder(
          gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: mode == ListMode.largeTiles ? 240 : 160,
            // Posters are portrait (2:3) with their texts on the picture; channel logos sit in a squarer tile
            // with the name below. Search results add a line for the group.
            childAspectRatio:
                (items.isNotEmpty && items.first.kind != ItemKind.live
                    ? 2 / 3
                    : 1 / 1.15) *
                (highlight == null ? 1 : 0.9),
            crossAxisSpacing: Tokens.space,
            mainAxisSpacing: Tokens.space,
          ),
          itemCount: count,
          itemBuilder: cell,
        ),
      ),
    };
    final view = CustomScrollView(
      slivers: [
        ...leading,
        body,
        // Taller than a compact row, so not one of the list's.
        if (loading && body is SliverPrototypeExtentList)
          const SliverToBoxAdapter(child: SkeletonRow()),
        ...trailing,
      ],
    );
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.metrics.extentAfter < 600) onNearEnd?.call();
        return false;
      },
      child: view,
    );
  }
}

/// A row: compact (small logo, number, name) or list (logo, number, name, now + progress, next).
class ItemRow extends StatefulWidget {
  const ItemRow({
    super.key,
    required this.item,
    required this.nowNext,
    required this.compact,
    required this.now,
    required this.onTap,
    this.highlight,
    this.favourite = false,
    this.watched = false,
    this.resume,
    this.onHold,
    this.onMenu,
    this.autofocus = false,
  });
  final ItemInfo item;
  final NowNext? nowNext;
  final bool compact;
  final bool favourite;
  final bool watched;

  /// How far it got, if started ([ResumeLine] under the name; not in compact rows).
  final PmResume? resume;

  /// A long press.
  final VoidCallback? onHold;

  /// The item's menu: a right click, and on desktop the ⋮ that shows while the pointer is over the row (owner
  /// decision: actions used now and then aren't a button on every row).
  final VoidCallback? onMenu;

  /// Takes the focus when nothing else has it (ItemsView.autofocusFirst).
  final bool autofocus;
  final DateTime now;
  final VoidCallback onTap;

  /// A search result: the query to bold; the group's name shows too.
  final String? highlight;

  @override
  State<ItemRow> createState() => _ItemRowState();
}

class _ItemRowState extends State<ItemRow> with StarPop {
  bool _hover = false;

  @override
  void didUpdateWidget(ItemRow old) {
    super.didUpdateWidget(old);
    notePop(old.item.key, old.favourite, widget.item.key, widget.favourite);
  }

  @override
  Widget build(BuildContext context) {
    final ItemRow(:item, :nowNext, :compact, :highlight, :onMenu) = widget;
    final text = Theme.of(context).textTheme;
    final current = nowNext?.now;
    final next = nowNext?.next;
    // No channel number in front (owner decision: not important); sorting and search by number stay.
    final name = item.label;
    final group = highlight != null && item.group.isNotEmpty
        ? Text(
            item.group,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.bodySmall,
          )
        : null;
    final tile = ListTile(
      key: Key('item.${item.key}'),
      dense: compact,
      // Compact: one line per channel, 32 px a row (owner decision: as little scrolling as possible).
      visualDensity: compact ? listCompactDensity : null,
      // Decorative monogram initials shouldn't be spoken before the item's title.
      leading: ExcludeSemantics(
        child: Logo.item(item, size: compact ? 24 : 40),
      ),
      title: highlight == null
          ? Text(name, maxLines: 1, overflow: TextOverflow.ellipsis)
          : Text.rich(
              highlightSpan(name, highlight, null),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
      // Movies and series: the year, quality and country under the clean name (compact keeps one line), and a
      // started one's bar and "Stopped at".
      subtitle: compact || (current == null && next == null)
          ? switch ((
              group ??
                  (compact ||
                          item.kind == ItemKind.live ||
                          (item.badges.isEmpty && item.rating == 0)
                      ? null
                      : BadgeLine(item)),
              compact ? null : widget.resume,
            )) {
              (final line, null) => line,
              (final line, final r?) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  ?line,
                  ResumeLine(position: r.position, duration: r.duration),
                ],
              ),
            }
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                ?group,
                // Now and, after a dot, next on one line (a line less per channel), then the progress bar.
                Text.rich(
                  TextSpan(
                    children: [
                      if (current != null) TextSpan(text: current.title),
                      if (current != null && next != null)
                        const TextSpan(text: ' · '),
                      if (next != null)
                        TextSpan(text: next.title, style: text.bodySmall),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (current != null) ...[
                  const SizedBox(height: 2),
                  LinearProgressIndicator(
                    value: progressOf(current, widget.now),
                    minHeight: 3,
                    semanticsLabel: _progressLabel(context),
                    semanticsValue:
                        '${(progressOf(current, widget.now) * 100).round()}%',
                  ),
                ],
              ],
            ),
      // State marks only (favourite, watched); the ⋮ keeps its room on desktop so the texts don't move on hover.
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DownloadedMark(itemKey: item.key),
          if (widget.watched) const WatchedMark(),
          if (widget.favourite) FavouriteMark(pop: pop),
          if (onMenu != null && isDesktop)
            Visibility.maintain(
              visible: _hover,
              child: IconButton(
                key: Key('item.menu.${item.key}'),
                tooltip: MaterialLocalizations.of(context).showMenuTooltip,
                icon: const Icon(Icons.more_vert),
                // The row is the tab stop; the menu is reached by held OK or the context menu key from it.
                focusNode: _menuFocus,
                onPressed: onMenu,
              ),
            ),
        ],
      ),
      onTap: widget.onTap,
      onLongPress: widget.onHold,
      autofocus: widget.autofocus,
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(onSecondaryTap: onMenu, child: tile),
    );
  }

  final _menuFocus = FocusNode(skipTraversal: true);

  @override
  void dispose() {
    _menuFocus.dispose();
    super.dispose();
  }
}

/// An item's menu (a channel's long press or long OK, a right click, the row's ⋮; in the guide also a tap on the
/// channel): watch it (channels), or add it to or remove it from the favourites, then the caller's extras. On a TV the
/// first action has the focus at once, and the OK still held from opening it presses nothing (OpeningFocus).
Future<void> showChannelMenu(
  BuildContext context,
  ItemInfo channel, {
  required bool favourite,
  required VoidCallback?
  onWatch, // null: no Watch entry (movies and series open on a tap)
  required VoidCallback onFavourite,
  List<MenuEntry> extra = const [],
}) => showSheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (context) {
    final l10n = AppLocalizations.of(context);
    Widget entry(String key, IconData icon, String label, VoidCallback run) =>
        ListTile(
          key: Key('channel.$key'),
          leading: Icon(icon),
          title: Text(label),
          onTap: () {
            Navigator.of(context).pop();
            run();
          },
        );
    return SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                channel.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            if (onWatch != null)
              entry('watch', Icons.play_arrow, l10n.guideWatch, onWatch),
            entry(
              'favourite',
              favourite ? Icons.star : Icons.star_border,
              favourite ? l10n.favouriteRemove : l10n.favouriteAdd,
              onFavourite,
            ),
            for (final e in extra) entry(e.key, e.icon, e.label, e.run),
            // A gerdtv://play link to this channel, for a bookmark or a page of one's own (not on a TV: no clipboard
            // to paste it anywhere). The link opens the channel in the profile open on the device that follows it.
            if (channel.kind == ItemKind.live && !TvScope.of(context))
              entry(
                'copyLink',
                Icons.link,
                l10n.channelCopyLink,
                () => Clipboard.setData(
                  ClipboardData(text: playLinkText(key: channel.key)),
                ),
              ),
          ],
        ),
      ),
    );
  },
);

/// A favourite's star on a row or tile: a mark, not a button (owner decision); toggled from the item's menu, a
/// long press, or held OK. On a dark disc like [WatchedMark], so it reads on any poster.
class FavouriteMark extends StatelessWidget {
  const FavouriteMark({super.key, this.pop = false});

  /// Scales in once with a little bounce: the item just became a favourite where it is shown ([StarPop]); none with
  /// reduced motion.
  final bool pop;

  /// The accent's light tone, whatever the theme: the disc is always dark, and the light theme's own accent is a dark
  /// tone (1.1:1 on the disc). At least 3:1 in every theme (theme_test.dart).
  static Color starColour(ColorScheme s) =>
      s.brightness == Brightness.light ? s.inversePrimary : s.primary;

  @override
  Widget build(BuildContext context) {
    final star = DecoratedBox(
      decoration: const BoxDecoration(
        color: Color(0x99000000),
        shape: BoxShape.circle,
      ),
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Icon(
          Icons.star,
          size: 16,
          color: starColour(Theme.of(context).colorScheme),
          semanticLabel: AppLocalizations.of(context).favourites,
        ),
      ),
    );
    if (!pop || MediaQuery.disableAnimationsOf(context)) return star;
    return TweenAnimationBuilder<double>(
      key: const Key('favourite.pop'),
      tween: Tween(begin: 0.3, end: 1),
      duration: Tokens.motion * 2,
      curve: Curves.elasticOut,
      builder: (context, scale, child) =>
          Transform.scale(scale: scale, child: child),
      child: star,
    );
  }
}

/// A row's or tile's star pops in only when its item becomes a favourite while shown: a row scrolled into view is a
/// new State with [pop] false, so a list never replays it. Debugging a star that pops on scroll: the list reuses rows
/// for other items (check the item key comparison).
mixin StarPop<W extends StatefulWidget> on State<W> {
  bool pop = false;

  /// From didUpdateWidget: the same item, not a favourite before, one now (a removal ends the pop).
  void notePop(String oldKey, bool wasFavourite, String key, bool favourite) =>
      pop = favourite && (pop || (!wasFavourite && oldKey == key));
}

/// OK on a remote (Enter, Select): a short press opens, holding it half a second toggles the favourite. Ahead of the
/// list's own activation, which would open the item on the key going down. The menu key (≡ on many remotes and
/// keyboards) does what holding does, at once: the item's options are one press away, not a hidden hold.
class LongOk extends StatefulWidget {
  const LongOk({
    super.key,
    required this.onTap,
    required this.onLong,
    required this.child,
    this.enabled = true,
  });
  final VoidCallback onTap;
  final VoidCallback onLong;
  final Widget child;

  /// Off: the keys pass (the player, while its own controls or lists hold the focus and OK must press them).
  final bool enabled;

  @override
  State<LongOk> createState() => _LongOkState();
}

class _LongOkState extends State<LongOk> {
  static const _holdFor = Duration(milliseconds: 500);
  Timer? _hold;
  bool _down = false;
  bool _long = false;

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (!widget.enabled) return KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.contextMenu) {
      if (e is KeyDownEvent) widget.onLong();
      return KeyEventResult.handled;
    }
    if (!okKeys.contains(e.logicalKey)) return KeyEventResult.ignored;
    if (e is KeyDownEvent) {
      _down = true;
      _long = false;
      _hold?.cancel();
      _hold = Timer(_holdFor, () {
        _long = true;
        widget.onLong();
      });
    } else if (e is KeyUpEvent) {
      _hold?.cancel();
      if (_down && !_long) widget.onTap();
      _down = false;
    }
    return KeyEventResult
        .handled; // repeats too: held OK must not open the item over and over
  }

  @override
  void dispose() {
    _hold?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: _key,
    child: widget.child,
  );
}

/// A tile: the logo or poster, the name, and for live channels what is on now.
class ItemCard extends StatefulWidget {
  const ItemCard({
    super.key,
    required this.item,
    required this.nowNext,
    required this.large,
    required this.onTap,
    this.highlight,
    this.favourite = false,
    this.watched = false,
    this.resume,
    this.continued,
    this.onHold,
    this.onMenu,
    this.autofocus = false,
    this.caption,
    this.brief = false,
  });
  final ItemInfo item;
  final NowNext? nowNext;
  final bool large;

  /// A started tile of Continue watching: only the name, the bar and the time left (as a [continued] one), without
  /// what the title is.
  final bool brief;

  /// A tile of Continue watching: an episode goes by its series' name, and [continueLine] says what plays on.
  final ResumeItem? continued;

  /// One more line under the name (Home's Coming up: "S3 E1 · Thu, 15 Jan").
  final String? caption;
  final bool favourite;
  final bool watched;

  /// How far a started movie or episode got: [ResumeLine] under the name on its poster.
  final PmResume? resume;

  /// A long press.
  final VoidCallback? onHold;

  /// The item's menu, on a right click.
  final VoidCallback? onMenu;

  /// Takes the focus when nothing else has it (ItemsView.autofocusFirst).
  final bool autofocus;
  final VoidCallback onTap;

  /// A search result: the query to bold; the group's name shows too.
  final String? highlight;

  @override
  State<ItemCard> createState() => _ItemCardState();
}

/// A tile (owner decision: the cinematic look): movies and series as edge-to-edge posters with the name on a dark
/// gradient at the bottom; channels as their logo on a plate with the name below. A focused (D-pad, Tab) or hovered
/// tile lifts ([LiftCard]).
class _ItemCardState extends State<ItemCard> with StarPop {
  @override
  void didUpdateWidget(ItemCard old) {
    super.didUpdateWidget(old);
    notePop(old.item.key, old.favourite, widget.item.key, widget.favourite);
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final theme = Theme.of(context);
    final text = theme.textTheme;
    final current = widget.nowNext?.now;
    final poster = item.kind != ItemKind.live;
    final brief =
        widget.continued != null || (widget.brief && widget.resume != null);
    final star = widget.favourite
        ? Positioned(
            top: Tokens.space,
            right: Tokens.space,
            child: FavouriteMark(pop: pop),
          )
        : null;
    // On a poster the texts are white on the gradient (any picture, either theme); elsewhere the theme's.
    List<Widget> lines({Color? fg, Color? soft}) => [
      Text.rich(
        highlightSpan(
          widget.continued?.label ?? item.label,
          widget.highlight ?? '',
          null,
        ),
        maxLines: widget.large || poster ? 2 : 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: (widget.large ? text.titleSmall : text.bodyMedium)?.copyWith(
          color: fg,
        ),
      ),
      // What the clean name left out (year, quality, country) on movies and series.
      if (poster && !brief)
        BadgeLine(item, color: soft, align: TextAlign.center),
      if (widget.caption case final c? when !brief)
        Text(
          c,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: text.bodySmall?.copyWith(color: soft),
        ),
      if (widget.continued case final r?)
        ResumeLine(
          position: r.position,
          duration: r.duration,
          label: continueLine(AppLocalizations.of(context), r),
          color: soft,
          center: true,
        )
      else if (widget.resume case final r? when poster)
        ResumeLine(
          position: r.position,
          duration: r.duration,
          label: brief && r.duration > r.position
              ? AppLocalizations.of(context)
                    .timeLeft(hoursMinutes(r.duration - r.position))
              : null,
          color: soft,
          center: true,
        ),
      if (widget.highlight != null && item.group.isNotEmpty)
        Text(
          item.group,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: text.bodySmall?.copyWith(color: soft),
        ),
      if (current != null) ...[
        Text(
          current.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: text.bodySmall?.copyWith(color: soft),
        ),
        if (!poster && phoneLayout(context)) ...[
          const SizedBox(height: Tokens.space / 2),
          LinearProgressIndicator(
            value: progressOf(current, DateTime.now()),
            minHeight: 3,
            semanticsLabel: _progressLabel(context),
            semanticsValue:
                '${(progressOf(current, DateTime.now()) * 100).round()}%',
          ),
        ],
      ],
    ];
    final Widget content;
    if (poster) {
      // The poster fills the tile; the texts sit on a gradient so they read on any picture (white on black).
      content = Stack(
        children: [
          Positioned.fill(
            child: LayoutBuilder(
              builder: (context, c) => Hero(
                tag: 'poster:${item.key}',
                // Watched to the end (a movie, or a series' last known episode, core db.rs refresh_finished): the
                // poster dims, so what is left to watch stands out (owner request: finished stays listed).
                child: Opacity(
                  opacity: widget.watched ? 0.55 : 1,
                  child: ExcludeSemantics(
                    child: Logo.item(item, size: c.maxWidth, fill: true),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: DecoratedBox(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x00000000), Color(0xE6000000)],
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.space,
                  Tokens.space * 3,
                  Tokens.space,
                  Tokens.space,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: lines(fg: Colors.white, soft: Colors.white70),
                ),
              ),
            ),
          ),
          ?star,
          if (widget.watched)
            Positioned(
              top: Tokens.space,
              left: Tokens.space,
              // Room for the favourite's star at the right: a long "Finished" shortens instead of meeting it.
              right: Tokens.space * 4,
              child: Align(
                alignment: Alignment.centerLeft,
                child: item.kind == ItemKind.series
                    ? const FinishedMark()
                    : const WatchedMark(),
              ),
            )
          // New only to someone who hasn't watched it.
          else if (item.fresh)
            const Positioned(
              top: Tokens.space,
              left: Tokens.space,
              child: NewMark(),
            ),
          // Under the favourite's star, clear of the texts at the bottom and the marks at the left.
          Positioned(
            top: Tokens.space * 5,
            right: Tokens.space,
            child: DownloadedMark(itemKey: item.key),
          ),
        ],
      );
    } else {
      content = Padding(
        padding: const EdgeInsets.all(Tokens.space),
        child: Column(
          children: [
            Expanded(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: GlassLook.from(context).raisedCard,
                  borderRadius: BorderRadius.circular(Tokens.radius / 2),
                ),
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: Padding(
                        padding: const EdgeInsets.all(Tokens.space),
                        child: LayoutBuilder(
                          builder: (context, c) => Center(
                            child: ExcludeSemantics(
                              child: Logo.item(
                                item,
                                size: c.biggest.shortestSide,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    ?star,
                  ],
                ),
              ),
            ),
            const SizedBox(height: Tokens.space),
            ...lines(),
          ],
        ),
      );
    }
    return LiftCard(
      cardKey: Key('item.${item.key}'),
      onTap: widget.onTap,
      onLongPress: widget.onHold,
      onSecondaryTap: widget.onMenu,
      autofocus: widget.autofocus,
      child: content,
    );
  }
}

/// A focusable card that lifts when focused (D-pad, Tab) or hovered: 5 % larger (TvScope.focusScale on a TV, seen
/// from the couch, with the accent's edge as well) with a glow in its section's colour; with reduced motion instead a ring
/// in the accent around it. Posters (ItemCard) and Libraries tiles (title_rows.dart) share it.
class LiftCard extends StatefulWidget {
  const LiftCard({
    super.key,
    this.cardKey,
    required this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
    this.autofocus = false,
    required this.child,
  });

  /// The inner Card's key (tests find tiles by it).
  final Key? cardKey;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onSecondaryTap;
  final bool autofocus;
  final Widget child;

  @override
  State<LiftCard> createState() => _LiftCardState();
}

class _LiftCardState extends State<LiftCard> {
  bool _lifted = false;

  void _lift(bool on) {
    if (on != _lifted) setState(() => _lifted = on);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final still = MediaQuery.disableAnimationsOf(context);
    // On a TV (seen from the couch) the lift is bigger and the tile gets the accent's edge as well.
    final tv = TvScope.of(context);
    final card = AnimatedScale(
      scale: _lifted && !still ? (tv ? TvScope.focusScale : 1.05) : 1,
      duration: still ? Duration.zero : Tokens.motion,
      curve: Curves.easeOutCubic,
      // MergeSemantics on the keyed card reads the whole tile (name, now, marks, progress) as one accessibility node.
      child: MergeSemantics(
        key: widget.cardKey,
        child: Card(
          clipBehavior: Clip.antiAlias,
          elevation: _lifted ? 8 : 1,
          // Lifted, the tile glows in its section's colour (Lively motion); at rest the theme's shadow.
          shadowColor: _lifted ? sectionColour(context) : null,
          shape: tv
              ? RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(Tokens.radius),
                  side: _lifted
                      ? BorderSide(color: theme.colorScheme.primary, width: 3)
                      : BorderSide.none,
                )
              : null,
          child: InkWell(
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            onSecondaryTap: widget.onSecondaryTap,
            autofocus: widget.autofocus,
            onFocusChange: _lift,
            onHover: _lift,
            child: widget.child,
          ),
        ),
      ),
    );
    // Reduced motion: no lift, and the focus tint is painted under the poster (ink sits below a Material's
    // children), so a focused poster showed nothing. Instead a ring in the accent in the card's 4 px margin, on the
    // page's surface (at least 3:1, theme_test.dart).
    return still
        ? FocusRing(
            colour: theme.colorScheme.primary,
            radius: Tokens.radius + 4,
            child: card,
          )
        : card;
  }
}

/// A placeholder while something loads (docs/DESIGN.md: loading uses skeletons, not spinners): a rounded block in
/// the surface colour that slowly pulses; it stands still with reduced motion.
class Skeleton extends StatefulWidget {
  const Skeleton({super.key, this.width, this.height});
  final double? width;
  final double? height;

  @override
  State<Skeleton> createState() => _SkeletonState();
}

class _SkeletonState extends State<Skeleton>
    with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
    lowerBound: 0.45,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse.value = 1;
      _pulse.stop();
    } else if (!_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _pulse,
    child: Container(
      width: widget.width,
      height: widget.height,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(Tokens.radius / 2),
      ),
    ),
  );
}

/// A list row's skeleton: the logo's square and two text lines.
class SkeletonRow extends StatelessWidget {
  const SkeletonRow({super.key});

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.symmetric(
      horizontal: Tokens.space * 2,
      vertical: Tokens.space,
    ),
    child: Row(
      children: [
        Skeleton(width: 48, height: 48),
        SizedBox(width: Tokens.space * 2),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Skeleton(height: 14),
              SizedBox(height: Tokens.space),
              FractionallySizedBox(
                widthFactor: 0.6,
                child: Skeleton(height: 12),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Shown on watched movies and episodes; a dark plate keeps it readable on any poster.
class WatchedMark extends StatelessWidget {
  const WatchedMark({super.key});

  @override
  Widget build(BuildContext context) => StateMark(
    icon: Icons.check_circle,
    label: AppLocalizations.of(context).watchedLabel,
  );
}

/// An item's state on its row or poster (watched, downloaded): on a dark disc, so it reads on any picture.
class StateMark extends StatelessWidget {
  const StateMark({super.key, required this.icon, required this.label});
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const BoxDecoration(
      color: Color(0x99000000),
      shape: BoxShape.circle,
    ),
    child: Icon(icon, size: 20, color: Colors.white, semanticLabel: label),
  );
}

extension ContinuedLabel on ResumeItem {
  /// The tile's name: an episode's series, so the season and number stay readable below ([continueLine]).
  String get label => show_.isEmpty ? item.label : show_;
}

/// What a tile of Continue watching plays on: "S1 E4 · 21 min left", "S1 E5 · Next episode", "S2 E1 · New season", a
/// movie's "34 min left". Narrow tiles break it after the number.
String continueLine(AppLocalizations l10n, ResumeItem r) {
  final state = r.position == 0
      ? (r.newSeason ? l10n.newSeason : l10n.nextEpisode)
      : r.duration > r.position
      ? l10n.timeLeft(hoursMinutes(r.duration - r.position))
      : l10n.stoppedAt(clockLabel(r.position)); // a stream without a length
  String whole(String s) => s.replaceAll(' ', '\u00a0');
  return [
    if (r.season > 0 && r.episode > 0)
      whole('${l10n.episodeNumber(r.season, r.episode)} ·'),
    whole(state),
  ].join(' ');
}

/// How far a started movie, episode or cloud file got (owner request: where it was left): a thin bar and
/// "Stopped at 42:10", on tiles, list rows and episode lists alike. [color]: the text's (white on a poster's gradient);
/// [center]: under a centred tile name. Without a duration (a stream that has none) only the time shows.
class ResumeLine extends StatelessWidget {
  const ResumeLine({
    super.key,
    required this.position,
    required this.duration,
    this.label,
    this.color,
    this.center = false,
  });

  /// Instead of "Stopped at": [continueLine].
  final String? label;

  /// Seconds.
  final int position, duration;
  final Color? color;
  final bool center;

  @override
  Widget build(BuildContext context) {
    final fraction = duration > 0 ? (position / duration).clamp(0.0, 1.0) : 0.0;
    return Column(
      key: const Key('resume'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: center
          ? CrossAxisAlignment.stretch
          : CrossAxisAlignment.start,
      children: [
        if (duration > 0)
          Padding(
            padding: const EdgeInsets.only(top: Tokens.space / 2, bottom: 2),
            child: LinearProgressIndicator(
              value: fraction,
              minHeight: 3,
              borderRadius: BorderRadius.circular(2),
              semanticsLabel: _progressLabel(context),
              semanticsValue: '${(fraction * 100).round()}%',
            ),
          ),
        Text(
          label ?? AppLocalizations.of(context).stoppedAt(clockLabel(position)),
          maxLines: label == null ? 1 : 2,
          overflow: TextOverflow.ellipsis,
          textAlign: center ? TextAlign.center : null,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color),
        ),
      ],
    );
  }
}

/// A finished series' mark on its poster: the check with "Finished" spelled out, since a series has no single
/// watched moment (its last known episode was watched; a new one removes the mark).
class FinishedMark extends StatelessWidget {
  const FinishedMark({super.key});

  @override
  Widget build(BuildContext context) {
    final label = AppLocalizations.of(context).finishedLabel;
    return Semantics(
      label: label,
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: const Color(0x99000000),
          borderRadius: BorderRadius.circular(Tokens.radius),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(2, 2, Tokens.space, 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.check_circle, size: 20, color: Colors.white),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelMedium
                      ?.copyWith(color: Colors.white),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _progressLabel(BuildContext context) =>
    Localizations.of<AppLocalizations>(
      context,
      AppLocalizations,
    )?.progressLabel ??
    'Progress';
