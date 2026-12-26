// The sections' bar as Apple's apps have it (owner decision; docs/DESIGN.md): on phones a floating capsule at the
// bottom, on the iPad at the top. On iOS it is Apple's own tab bar (native_glass.dart, [NativeTabBar]); [GlassTabBar]
// is the same look drawn by Flutter: Android's bar, and on iOS what shows while something (a sheet, a page sliding
// in) covers the native one, with Apple's symbols then.
//
// The mark is a drop of lighter glass: a tap lets it glide to the entry, a finger drags it along and lets go of it on
// the nearest one. Debugging: a drag that only taps lost the gesture arena; nothing else on the bar may take
// horizontal drags.

import 'package:flutter/physics.dart';
import 'package:flutter/semantics.dart';
import 'package:material_ui/material_ui.dart';

import '../glass.dart';
import '../native_glass.dart';
import '../theme.dart';

/// One section: its icon, the filled one while it is shown, Apple's symbol for both, and its name.
typedef SectionTab = ({
  IconData icon,
  IconData filled,
  String symbol,
  String label,
});

/// Apple's floating bar at the top instead of the rail: the iPad (an iPhone held sideways keeps the rail).
bool tabsOnTop(BuildContext context) =>
    Theme.of(context).platform == TargetPlatform.iOS &&
    !TvScope.of(context) &&
    !phoneLayout(context) &&
    MediaQuery.sizeOf(context).shortestSide >= 600;

/// The bar for this device.
class SectionBar extends StatelessWidget {
  const SectionBar({
    super.key,
    required this.tabs,
    required this.selected,
    required this.onSelect,
    this.top = false,
  });
  final List<SectionTab> tabs;
  final int selected;
  final ValueChanged<int> onSelect;
  final bool top;

  @override
  Widget build(BuildContext context) {
    Widget bar([Map<String, ImageProvider> symbols = const {}]) => GlassTabBar(
      tabs: tabs,
      selected: selected,
      onSelect: onSelect,
      wide: top,
      symbols: symbols,
    );
    if (!nativeTabBar) return bar();
    final scheme = Theme.of(context).colorScheme;
    return NativeTabBar(
      items: [for (final t in tabs) (label: t.label, symbol: t.symbol)],
      selected: selected,
      onSelect: onSelect,
      top: top,
      dark: scheme.brightness == Brightness.dark,
      tint: scheme.primary,
      fallback: bar,
    );
  }
}

class GlassTabBar extends StatefulWidget {
  const GlassTabBar({
    super.key,
    required this.tabs,
    required this.selected,
    required this.onSelect,
    this.wide = false,
    this.symbols = const {},
  });
  final List<SectionTab> tabs;
  final int selected;
  final ValueChanged<int> onSelect;

  /// The iPad's: names beside each other without icons, as wide as they need.
  final bool wide;

  /// Apple's symbols as pictures, by name; an icon where there is none.
  final Map<String, ImageProvider> symbols;

  static const height = 60.0, wideHeight = 44.0;

  @override
  State<GlassTabBar> createState() => _GlassTabBarState();
}

class _GlassTabBarState extends State<GlassTabBar>
    with SingleTickerProviderStateMixin {
  /// Where the mark is, in entries: 1.5 is between the second and the third.
  late final _at = AnimationController.unbounded(
    vsync: this,
    value: widget.selected.toDouble(),
  );
  bool _dragging = false;

  @override
  void didUpdateWidget(GlassTabBar old) {
    super.didUpdateWidget(old);
    if (widget.tabs.length != old.tabs.length) {
      _at.value = widget.selected.toDouble(); // Premiumize came or went
    } else if (widget.selected != old.selected) {
      _glide();
    }
  }

  @override
  void dispose() {
    _at.dispose();
    super.dispose();
  }

  /// The mark swings to the section shown.
  void _glide() {
    final to = widget.selected.toDouble();
    if (MediaQuery.disableAnimationsOf(context)) {
      _at.value = to;
    } else {
      _at.animateWith(
        SpringSimulation(
          SpringDescription.withDurationAndBounce(
            duration: const Duration(milliseconds: 350),
            bounce: 0.2,
          ),
          _at.value,
          to,
          0,
          snapToEnd: true,
        ),
      );
    }
  }

  void _follow(double x, double slot) {
    _at.value = (x / slot - 0.5).clamp(0, widget.tabs.length - 1);
  }

  void _letGo() {
    if (!_dragging) return; // a tap: it cancels the drag that never started
    setState(() => _dragging = false);
    final i = _at.value.round();
    if (i == widget.selected) {
      _glide(); // back to the middle of its entry
    } else {
      widget.onSelect(i); // glides there once it is shown
    }
  }

  @override
  Widget build(BuildContext context) {
    final height = widget.wide ? GlassTabBar.wideHeight : GlassTabBar.height;
    final count = widget.tabs.length;
    final row = LayoutBuilder(
      builder: (context, box) {
        final slot = box.maxWidth / count;
        return GestureDetector(
          onHorizontalDragStart: (d) {
            setState(() => _dragging = true);
            _follow(d.localPosition.dx, slot);
          },
          onHorizontalDragUpdate: (d) => _follow(d.localPosition.dx, slot),
          onHorizontalDragEnd: (_) => _letGo(),
          onHorizontalDragCancel: _letGo,
          child: AnimatedBuilder(
            animation: _at,
            builder: (context, _) => Stack(
              children: [
                Positioned(
                  left: _at.value * slot,
                  width: slot,
                  top: 0,
                  bottom: 0,
                  // Held, the drop swells a little, as Apple's.
                  child: AnimatedScale(
                    scale: _dragging ? 1.08 : 1,
                    duration: Tokens.motion,
                    child: DecoratedBox(
                      key: const Key('nav.mark'),
                      decoration: ShapeDecoration(
                        shape: const StadiumBorder(),
                        color: Theme.of(context).colorScheme.onSurface
                            .withValues(alpha: 0.12),
                      ),
                    ),
                  ),
                ),
                Row(
                  children: [
                    for (final (i, t) in widget.tabs.indexed)
                      Expanded(
                        child: _entry(context, i, t, i == _at.value.round()),
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
    return Glass(
      key: const Key('nav.glass'),
      borderRadius: Glass.pill,
      child: Padding(
        padding: const EdgeInsets.all(Tokens.space / 2),
        child: SizedBox(
          height: height - Tokens.space,
          width: widget.wide ? count * 112.0 : null,
          child: row,
        ),
      ),
    );
  }

  Widget _entry(BuildContext context, int i, SectionTab t, bool on) {
    final theme = Theme.of(context);
    final colour = on ? theme.colorScheme.primary : theme.colorScheme.onSurface;
    final symbol = widget.symbols[on ? '${t.symbol}.fill' : t.symbol];
    final label = Text(
      t.label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      // The bar keeps its height with large system text, as Apple's and Material's do.
      textScaler: MediaQuery.textScalerOf(context)
          .clamp(maxScaleFactor: widget.wide ? 1.2 : 1.1),
      style:
          (widget.wide
                  ? theme.textTheme.labelLarge
                  : theme.textTheme.labelSmall)
              ?.copyWith(
                color: colour,
                fontWeight: on ? FontWeight.w800 : FontWeight.w600,
                letterSpacing: 0,
              ),
    );
    return MergeSemantics(
      child: Semantics(
        role: SemanticsRole.tab,
        selected: i == widget.selected,
        child: InkResponse(
          onTap: () => widget.onSelect(i),
          containedInkWell: true,
          customBorder: const StadiumBorder(),
          child: Center(
            child: widget.wide
                ? label
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        height: 26,
                        child: symbol == null
                            ? Icon(on ? t.filled : t.icon, color: colour)
                            : Image(
                                image: symbol,
                                color: colour,
                                gaplessPlayback: true,
                              ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: label,
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}
