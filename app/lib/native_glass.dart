// Apple's own Liquid Glass on iOS and macOS (owner decision; docs/ARCHITECTURE.md, "Native glass"; the native side is
// packages/gerdtv_glass). Three ways:
//
// - [NativeTabBar]: the sections' bar on iOS, Apple's own control above Flutter's view. It takes its touches itself.
// - [NativePane]: small panes over a picture (the round player and trailer buttons). The
//   native glass floats above Flutter's whole view, so what stands on it can't be Flutter's own drawing: the content
//   is captured as a picture whenever it changes and shown on the glass. Flutter's widget stays below, unseen, and
//   keeps taps, hover, focus and semantics.
// - [NativeSheetGlass]: the glass behind a sheet or a dialog on iOS, a platform view under Flutter's content. Only
//   there while the sheet is open: a platform view makes lists scroll worse (flutter#190815).
//
// Flutter's own glass (glass.dart) is the fallback and the bridge: a pane is Flutter's until the native one is there,
// and again whenever something lies over it (a sheet, a menu, another page), since nothing of Flutter's can be drawn
// above the native one. What covers it is found by a hit test at its middle, so no caller has to say so.
// Debugging: a pane that stays plain blur: "native glass:" in the log, or something invisible lies over its middle.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:gerdtv_glass/gerdtv_glass.dart';

/// Whether this device can have native panes. Off as well once the plugin didn't answer.
bool get nativePanes =>
    !kIsWeb &&
    !_Panes.failed &&
    (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS);

/// Whether sheets and dialogs lie on native glass: iOS only (macOS has open bugs with platform views while a window
/// is resized, flutter#191865).
bool get nativeSheets => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// Whether the sections' bar is Apple's own.
bool get nativeTabBar =>
    !kIsWeb && !_Panes.failed && defaultTargetPlatform == TargetPlatform.iOS;

/// How long the native glass takes to come and go (GerdtvGlassPlugin.swift): Flutter's stays that long below it.
const glassFade = Duration(milliseconds: 150);

/// The channel to the panes: what changed in a frame goes over in one message.
abstract final class _Panes {
  static const _channel = MethodChannel(glassChannel);
  static bool failed = false;
  static int _last = 0;
  static int newId() => ++_last;

  static final _changed = <int, Map<String, Object?>>{};
  static Future<bool>? _sending;

  /// Sends [pane] with this frame's others; false when there is no native glass.
  static Future<bool> send(int id, Map<String, Object?> pane) {
    _changed[id] = {...?_changed[id], ...pane, 'id': id};
    return _sending ??= Future.microtask(() async {
      final panes = _changed.values.toList();
      _changed.clear();
      _sending = null;
      try {
        return await _channel.invokeMethod<bool>('panes', panes) ?? false;
      } on Exception catch (e) {
        failed = true;
        debugPrint('native glass: $e');
        return false;
      }
    });
  }

  static void remove(int id) {
    _changed.remove(id);
    if (!failed) {
      unawaited(
        _channel.invokeMethod<void>('remove', id).catchError((Object _) {}),
      );
    }
  }
}

/// Nothing lies over the middle of [pane] ([box] on the screen), and it takes touches itself (controls that faded out
/// don't).
bool _free(BuildContext context, RenderBox pane, Rect box) {
  final hits = HitTestResult();
  WidgetsBinding.instance.hitTestInView(
    hits,
    box.center,
    View.of(context).viewId,
  );
  return hits.path.any((e) => e.target == pane);
}

Rect _boxOf(RenderBox pane) => MatrixUtils.transformRect(
  pane.getTransformTo(null),
  Offset.zero & pane.size,
);

/// Apple's tab bar in the place of [fallback], Flutter's own, which keeps the room, shows while something covers the
/// bar (nothing of Flutter's can be drawn above the native one), and gets Apple's symbols for that.
class NativeTabBar extends StatefulWidget {
  const NativeTabBar({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelect,
    required this.top,
    required this.dark,
    required this.tint,
    required this.fallback,
  });
  final List<({String label, String symbol})> items;
  final int selected;
  final ValueChanged<int> onSelect;

  /// The iPad's floating bar at the top instead of the iPhone's at the bottom.
  final bool top;
  final bool dark;
  final Color tint;
  final Widget Function(Map<String, ImageProvider> symbols) fallback;

  @override
  State<NativeTabBar> createState() => _NativeTabBarState();
}

class _NativeTabBarState extends State<NativeTabBar> {
  Map<String, ImageProvider> _symbols = const {};

  /// The one that hears the taps: when the bar moves between top and bottom, the new one starts before the old ends.
  static _NativeTabBarState? _listening;

  /// The native bar is there: Flutter's isn't drawn.
  bool _there = false;

  /// What the native side was told last: null while it is hidden.
  (String, int, bool, bool, Color)? _told;

  @override
  void initState() {
    super.initState();
    _listening = this;
    _Panes._channel.setMethodCallHandler((call) async {
      if (call.method == 'tab' && mounted) {
        widget.onSelect(call.arguments as int);
      }
    });
    _watch();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_symbols.isEmpty) unawaited(_loadSymbols());
  }

  @override
  void dispose() {
    if (_listening == this) {
      _listening = null;
      _Panes._channel.setMethodCallHandler(null);
    }
    if (_told != null) unawaited(_send(const {'shown': false}));
    super.dispose();
  }

  Future<void> _loadSymbols() async {
    final names = [
      for (final i in widget.items) ...[i.symbol, '${i.symbol}.fill'],
    ];
    final scale = View.of(context).devicePixelRatio;
    try {
      final pictures = await _Panes._channel.invokeListMethod<Uint8List?>(
        'symbols',
        {'names': names, 'size': 18.0, 'scale': scale},
      );
      if (!mounted || pictures == null) return;
      setState(
        () => _symbols = {
          for (final (i, p) in pictures.indexed)
            if (p != null) names[i]: MemoryImage(p, scale: scale),
        },
      );
    } on Exception catch (e) {
      debugPrint('native glass: symbols: $e'); // Material's icons stay
    }
  }

  Future<bool> _send(Map<String, Object?> bar) async {
    try {
      return await _Panes._channel.invokeMethod<bool>('bar', bar) ?? false;
    } on Exception catch (e) {
      _Panes.failed = true;
      debugPrint('native glass: $e');
      return false;
    }
  }

  /// After every frame that is drawn anyway, as [NativePane].
  void _watch() => SchedulerBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    _follow();
    if (nativeTabBar) _watch();
  });

  void _follow() {
    final pane = context.findRenderObject();
    if (pane is! RenderBox || !pane.hasSize || pane.size.isEmpty) return;
    if (!_free(context, pane, _boxOf(pane))) {
      if (_told == null) return;
      _told = null;
      unawaited(_send(const {'shown': false}));
      if (_there) setState(() => _there = false);
      return;
    }
    final w = widget;
    final now = ('${w.items}', w.selected, w.top, w.dark, w.tint);
    if (now == _told) return;
    _told = now;
    unawaited(
      _send({
        'items': [
          for (final i in w.items) {'label': i.label, 'symbol': i.symbol},
        ],
        'selected': w.selected,
        'top': w.top,
        'dark': w.dark,
        'tint': w.tint.toARGB32(),
        'shown': true,
      }).then((ok) {
        if (!mounted) return;
        if (!ok) _told = null; // no window yet: the next frame asks again
        final there = ok && _told != null;
        if (there != _there) setState(() => _there = there);
      }),
    );
  }

  /// While the native bar is there it speaks for itself, and no key may land on the unseen one below.
  @override
  Widget build(BuildContext context) => _TakesTouches(
    child: ExcludeSemantics(
      excluding: _there,
      child: ExcludeFocus(
        excluding: _there,
        child: Visibility.maintain(
          visible: !_there,
          child: widget.fallback(_symbols),
        ),
      ),
    ),
  );
}

/// Native glass around [content]. [backdrop] is Flutter's own pane, drawn around the content while the native one
/// isn't there.
class NativePane extends StatefulWidget {
  const NativePane({
    super.key,
    required this.radius,
    required this.dark,
    required this.tint,
    required this.backdrop,
    required this.content,
  });

  /// The corners; more than half the height is a pill.
  final double radius;
  final bool dark;
  final Color tint;
  final Widget Function(bool drawn, Widget content) backdrop;
  final Widget content;

  @override
  State<NativePane> createState() => _NativePaneState();
}

class _NativePaneState extends State<NativePane> {
  final _id = _Panes.newId();
  final _content = GlobalKey();

  /// The native glass is there (its fade in is over): Flutter's own isn't drawn.
  bool _there = false;

  /// What the native side was told last.
  bool _shown = false;
  Rect? _box;

  /// Runs while the native glass fades in; going away meanwhile stops it.
  Timer? _fadeIn;
  (double, bool, Color)? _look;

  /// The content was painted since its last capture; one capture at a time.
  bool _stale = true, _capturing = false, _captured = false;

  @override
  void initState() {
    super.initState();
    _watch();
  }

  @override
  void dispose() {
    _fadeIn?.cancel();
    _Panes.remove(_id);
    super.dispose();
  }

  /// After every frame that is drawn anyway; it asks for none itself.
  void _watch() => SchedulerBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    _follow();
    if (nativePanes) _watch();
  });

  void _follow() {
    final pane = context.findRenderObject();
    if (pane is! RenderBox || !pane.hasSize || pane.size.isEmpty) return;
    final box = _boxOf(pane);
    final show = _free(context, pane, box) && _opacity(pane) > 0.5;
    if (!show) {
      if (_shown) _hide();
      return;
    }
    if (_stale) unawaited(_capture());
    if (!_captured) return; // comes with its first picture
    final look = (widget.radius, widget.dark, widget.tint);
    if (_shown && box == _box && look == _look) return;
    unawaited(_send(box));
  }

  Future<void> _send(
    Rect box, [
    Map<String, Object?> picture = const {},
  ]) async {
    final first = !_shown;
    _shown = true;
    _box = box;
    _look = (widget.radius, widget.dark, widget.tint);
    final ok = await _Panes.send(_id, {
      'x': box.left,
      'y': box.top,
      'w': box.width,
      'h': box.height,
      'radius': widget.radius,
      'dark': widget.dark,
      'tint': widget.tint.toARGB32(),
      'shown': true,
      ...picture,
    });
    if (!mounted) return;
    if (!ok) {
      _shown = false;
      if (_there) setState(() => _there = false); // Flutter's own again
    } else if (first && _shown) {
      _fadeIn = Timer(glassFade, () => setState(() => _there = true));
    }
  }

  void _hide() {
    _shown = false;
    _fadeIn?.cancel();
    unawaited(_Panes.send(_id, {'shown': false}));
    if (_there) setState(() => _there = false);
  }

  static double _opacity(RenderObject of) {
    var all = 1.0;
    for (RenderObject? o = of; o != null; o = o.parent) {
      all *= switch (o) {
        RenderOpacity(:final opacity) => opacity,
        RenderAnimatedOpacity(:final opacity) => opacity.value,
        _ => 1,
      };
    }
    return all;
  }

  Future<void> _capture() async {
    if (_capturing) return; // the next frame, or this one's end, looks again
    final boundary = _content.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary || !boundary.hasSize) return;
    _capturing = true;
    _stale = false;
    var sent = false;
    try {
      final ratio = View.of(context).devicePixelRatio;
      final image = await boundary.toImage(pixelRatio: ratio);
      final data = await image.toByteData();
      final (w, h) = (image.width, image.height);
      image.dispose();
      if (!mounted || data == null) return;
      final pane = context.findRenderObject()! as RenderBox;
      final box = _boxOf(pane);
      final picture = {'image': data.buffer.asUint8List(), 'iw': w, 'ih': h};
      if (_free(context, pane, box) && _opacity(pane) > 0.5) {
        _captured = sent = true;
        await _send(box, picture);
      } else {
        _stale =
            true; // covered meanwhile: [_follow] asks again once it is free
      }
    } finally {
      _capturing = false;
      // Painted again meanwhile (a ripple): the last state must arrive too.
      if (sent && mounted && _stale && _shown) unawaited(_capture());
    }
  }

  @override
  Widget build(BuildContext context) => _TakesTouches(
    child: widget.backdrop(
      !_there,
      _Unseen(
        unseen: _there,
        child: _Captured(
          key: _content,
          onPaint: () => _stale = true,
          child: widget.content,
        ),
      ),
    ),
  );
}

/// Stands in the hit test for the whole pane ([_free]), also where its content has gaps.
class _TakesTouches extends SingleChildRenderObjectWidget {
  const _TakesTouches({super.child});
  @override
  RenderObject createRenderObject(BuildContext context) => _RenderTakes();
}

class _RenderTakes extends RenderProxyBox {
  @override
  bool hitTestSelf(Offset position) => true;
}

/// Painted but not visible: an Opacity of 0 would skip the painting, and with it the captures.
class _Unseen extends SingleChildRenderObjectWidget {
  const _Unseen({required this.unseen, super.child});
  final bool unseen;
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderUnseen(unseen);
  @override
  void updateRenderObject(BuildContext context, _RenderUnseen renderObject) =>
      renderObject.unseen = unseen;
}

class _RenderUnseen extends RenderProxyBox {
  _RenderUnseen(this._unseen);
  bool _unseen;
  set unseen(bool to) {
    if (to == _unseen) return;
    _unseen = to;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  void paint(PaintingContext context, Offset offset) {
    layer = context.pushOpacity(
      offset,
      _unseen ? 0 : 255,
      super.paint,
      oldLayer: layer as OpacityLayer?,
    );
  }
}

/// A RepaintBoundary that tells when it was painted.
class _Captured extends SingleChildRenderObjectWidget {
  const _Captured({super.key, required this.onPaint, super.child});
  final VoidCallback onPaint;
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCaptured(onPaint);
  @override
  void updateRenderObject(BuildContext context, _RenderCaptured renderObject) =>
      renderObject.onPaint = onPaint;
}

class _RenderCaptured extends RenderRepaintBoundary {
  _RenderCaptured(this.onPaint);
  VoidCallback onPaint;
  @override
  void paint(PaintingContext context, Offset offset) {
    onPaint();
    super.paint(context, offset);
  }
}

/// The native glass under a sheet or a dialog, as large as its parent. [bottom] false: only the top corners are
/// round (a sheet stands on the screen's edge).
class NativeSheetGlass extends StatelessWidget {
  const NativeSheetGlass({
    super.key,
    required this.radius,
    required this.dark,
    required this.tint,
    this.bottom = true,
  });
  final double radius;
  final bool dark, bottom;
  final Color tint;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: UiKitView(
      // Its look is set once: another theme makes another view.
      key: ValueKey((radius, dark, tint, bottom)),
      viewType: glassViewType,
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      creationParams: {
        'radius': radius,
        'dark': dark,
        'tint': tint.toARGB32(),
        'bottom': bottom,
      },
      creationParamsCodec: const StandardMessageCodec(),
    ),
  );
}
