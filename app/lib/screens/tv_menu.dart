// The TV layout's menu (docs/DESIGN.md, form factors): a slim column of icons along the left edge that widens to
// show the names while the remote is in it, over the section (owner decision: nothing else moves; the shell dims the
// section behind it). The
// section shown is marked; the focused entry grows and turns to the accent, readable
// from the couch. Right goes into the section, Left from the section comes back, Back from a section lands here
// (Shell._back).
//
// Debugging: a menu that never widens means the shell's menu focus node isn't the [focusNode] here (it listens to
// that node's focus); an entry that can't be reached means it isn't a traversal descendant of that node.

import 'package:material_ui/material_ui.dart';

import '../glass.dart';
import '../main.dart' show revealFocus;
import '../theme.dart';

/// Up and Down walk the entries, and at the ends stay. The open menu lies over the section, and the usual policy goes
/// by the distance on the screen: Down on the last section found a row of the guide nearer than Settings at the bottom.
class _MenuTraversalPolicy extends ReadingOrderTraversalPolicy {
  _MenuTraversalPolicy(this.menu) : super(requestFocusCallback: revealFocus);
  final FocusNode menu;

  @override
  bool inDirection(FocusNode currentNode, TraversalDirection direction) {
    final step = switch (direction) {
      TraversalDirection.up => -1,
      TraversalDirection.down => 1,
      _ => 0,
    };
    if (step == 0) return super.inDirection(currentNode, direction);
    // Top to bottom, Settings last wherever it is: entries scrolled out below the others lie behind it.
    int pinned(FocusNode n) => Scrollable.maybeOf(n.context!) == null ? 1 : 0;
    final entries = menu.traversalDescendants.toList()
      ..sort(
        (a, b) => pinned(a) != pinned(b)
            ? pinned(a) - pinned(b)
            : a.rect.top.compareTo(b.rect.top),
      );
    final to = entries.indexOf(currentNode) + step;
    if (to < 0 || to >= entries.length) return false;
    requestFocusCallback(entries[to]);
    return true;
  }
}

/// One entry: its icon, name and key (the tests and the screen check find entries by it).
typedef TvMenuEntry = ({IconData icon, String label, Key key});

class TvMenu extends StatelessWidget {
  const TvMenu({
    super.key,
    required this.focusNode,
    required this.entries,
    required this.selected,
    required this.onSelect,
    this.header,
    this.settings,
  });

  /// The shell's menu node (never focused itself): while one of its entries has the focus, the menu is wide.
  final FocusNode focusNode;

  /// The last one (Settings) stands apart, at the bottom.
  final List<TvMenuEntry> entries;

  /// The entry of the section shown (-1: none, e.g. a menu action like Search).
  final int selected;
  final ValueChanged<int> onSelect;

  /// Around the icon of the last entry, Settings (the update's dot).
  final Widget Function(Widget icon)? settings;

  /// Above the entries (the logo).
  final Widget? header;

  /// Closed, only the icons show; the section starts right of this.
  static const narrow = 72.0;
  static const wide = 240.0;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    return ListenableBuilder(
      listenable: focusNode,
      builder: (context, _) {
        final open = focusNode.hasFocus;
        Widget entry(int i) => _Entry(
          // Keyed: an entry coming or going above (Now playing) leaves the focus where it was.
          key: ValueKey(entries[i].key),
          entry: entries[i],
          open: open,
          selected: i == selected,
          mark: i == entries.length - 1 ? settings : null,
          onTap: () => onSelect(i),
        );
        return AnimatedContainer(
          key: const Key('tv.menu'),
          duration: still ? Duration.zero : Tokens.motion,
          curve: Curves.easeOutCubic,
          width: open ? wide : narrow,
          decoration: BoxDecoration(
            // Open, it lies over the section: still glass with a soft edge; closed, it is see-through, so a
            // section's picture (Home's hero) runs under the icons to the screen's edge.
            color: open
                ? GlassLook.from(context).stillPane
                : Colors.transparent,
            borderRadius: const BorderRadius.horizontal(
              right: Radius.circular(Tokens.radius * 2),
            ),
            boxShadow: open
                ? const [BoxShadow(blurRadius: 24, color: Colors.black54)]
                : null,
          ),
          // Laid out at the full width and clipped: while the width animates, the names don't squeeze (an overflow).
          clipBehavior: Clip.hardEdge,
          child: OverflowBox(
            alignment: Alignment.topLeft,
            minWidth: 0,
            maxWidth: wide,
            child: FocusTraversalGroup(
              policy: _MenuTraversalPolicy(focusNode),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (header case final h?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Tokens.space * 2,
                        Tokens.space,
                        0,
                        Tokens.space * 2,
                      ),
                      child: h,
                    ),
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (var i = 0; i < entries.length - 1; i++) entry(i),
                        ],
                      ),
                    ),
                  ),
                  entry(entries.length - 1),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _Entry extends StatefulWidget {
  const _Entry({
    super.key,
    required this.entry,
    required this.open,
    required this.selected,
    required this.onTap,
    this.mark,
  });
  final Widget Function(Widget icon)? mark;
  final TvMenuEntry entry;
  final bool open;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_Entry> createState() => _EntryState();
}

class _EntryState extends State<_Entry> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final still = MediaQuery.disableAnimationsOf(context);
    // Focused: the accent, filled. The section shown (not focused): a wash of the section's own colour (SectionScope)
    // with plain text, so it is found again but never mistaken for the focus.
    final bg = _focused
        ? scheme.primary
        : widget.selected
        ? sectionColour(context).withValues(alpha: sectionWashAlpha)
        : Colors.transparent;
    final mark = widget.mark ?? (Widget icon) => icon;
    final fg = _focused
        ? scheme.onPrimary
        : widget.selected
        ? scheme.onSurface
        : scheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.space,
        vertical: Tokens.space / 2,
      ),
      child: AnimatedScale(
        scale: _focused && !still ? 1.06 : 1,
        duration: still ? Duration.zero : Tokens.motion,
        alignment: Alignment.centerLeft,
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(Tokens.radius * 2),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: widget.entry.key,
            onTap: widget.onTap,
            onFocusChange: (f) => setState(() => _focused = f),
            // The focus is shown by the fill; no extra overlay on top of it.
            focusColor: Colors.transparent,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.space * 1.5,
                vertical: Tokens.space * 1.25,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  mark(
                    Icon(
                      widget.entry.icon,
                      color: fg,
                      size: 28,
                      semanticLabel: widget.open ? null : widget.entry.label,
                    ),
                  ),
                  // Only while open: closed, the menu is as narrow as its icons.
                  if (widget.open) ...[
                    const SizedBox(width: Tokens.space * 2),
                    SizedBox(
                      width: TvMenu.wide - 120,
                      child: Text(
                        widget.entry.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleMedium?.copyWith(color: fg),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
