// The lens of the glass on iPhone and iPad (owner decision; docs/DESIGN.md, Glass): the phones' bottom capsule and the
// player's round buttons bend the picture at their rim, as Apple's glass does (shaders/lens.frag). It needs Flutter's
// Impeller renderer, which macOS and Android have off (docs/DECISIONS.md); everywhere else, and until the shader is
// loaded, the pane blurs as every other one.
//
// The shader works in the whole screen's pixels, so it must know where the pane lies. A pane that a parent moves (a
// page sliding in) isn't painted again by itself: [_RenderLens] looks after each frame whether it moved.

import 'dart:async';
import 'dart:math' show min;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// The loaded shader; null until then and where it can't run.
final _program = ValueNotifier<ui.FragmentProgram?>(null);
bool _asked = false;

void _load() {
  if (_asked) return;
  _asked = true;
  unawaited(
    ui.FragmentProgram.fromAsset('shaders/lens.frag').then(
      (p) => _program.value = p,
      // Blur stays; the reason is in the log.
      onError: (Object e) => debugPrint('glass lens: $e'),
    ),
  );
}

/// Whether panes can have the lens on [platform].
bool lensOn(TargetPlatform platform) =>
    platform == TargetPlatform.iOS && ui.ImageFilter.isShaderFilterSupported;

/// What lies behind [child] through a lens of the pane's shape; [blur] until the shader is there. As
/// BackdropFilter it fills the clip around it.
class GlassLens extends SingleChildRenderObjectWidget {
  const GlassLens({
    super.key,
    required this.enabled,
    required this.radius,
    required this.blur,
    super.child,
  });

  final bool enabled;

  /// The pane's corners, in logical pixels; more than half its height is a pill.
  final double radius;
  final ui.ImageFilter blur;

  @override
  RenderObject createRenderObject(BuildContext context) {
    _load();
    return _RenderLens(
      enabled,
      radius,
      blur,
      MediaQuery.devicePixelRatioOf(context),
    );
  }

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderLens).update(
        enabled,
        radius,
        blur,
        MediaQuery.devicePixelRatioOf(context),
      );
}

class _RenderLens extends RenderProxyBox {
  _RenderLens(this._enabled, this._radius, this._blur, this._ratio);
  bool _enabled;
  double _radius;
  ui.ImageFilter _blur;
  double _ratio;

  ui.FragmentShader? _shader;

  /// Where the last paint put the pane, in physical pixels of the screen.
  Rect? _painted;

  void update(bool enabled, double radius, ui.ImageFilter blur, double ratio) {
    if ((enabled, radius, blur, ratio) == (_enabled, _radius, _blur, _ratio)) {
      return;
    }
    if (enabled != _enabled) markNeedsCompositingBitsUpdate();
    _enabled = enabled;
    _radius = radius;
    _blur = blur;
    _ratio = ratio;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => child != null && _enabled;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _program.addListener(markNeedsPaint);
    _watch();
  }

  @override
  void detach() {
    _program.removeListener(markNeedsPaint);
    super.detach();
  }

  @override
  void dispose() {
    _shader?.dispose();
    super.dispose();
  }

  Rect _onScreen() {
    final r = MatrixUtils.transformRect(
      getTransformTo(null),
      Offset.zero & size,
    );
    return Rect.fromLTRB(
      r.left * _ratio,
      r.top * _ratio,
      r.right * _ratio,
      r.bottom * _ratio,
    );
  }

  /// After every frame that is drawn anyway (it asks for none itself): moved since the last paint, paint again.
  void _watch() {
    // One at a time, also when the pane is moved in the tree (detached and attached within a frame).
    if (_watching) return;
    _watching = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _watching = false;
      if (!attached) return;
      if (_enabled && _painted != null && hasSize && _onScreen() != _painted) {
        markNeedsPaint();
      }
      _watch();
    });
  }

  bool _watching = false;

  ui.ImageFilter _filter() {
    final program = _program.value;
    if (program == null) return _blur;
    final pane = _painted = _onScreen();
    final shader = _shader ??= program.fragmentShader();
    final half = pane.shortestSide / 2;
    final values = [
      pane.left,
      pane.top,
      pane.width,
      pane.height,
      min(_radius * _ratio, half),
      min(18 * _ratio, half),
      10 * _ratio,
    ];
    // 0 and 1 are the texture's size, which the engine sets.
    for (final (i, v) in values.indexed) {
      shader.setFloat(i + 2, v);
    }
    return ui.ImageFilter.shader(shader, filterQuality: ui.FilterQuality.low);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!_enabled || child == null) {
      layer = null;
      return super.paint(context, offset);
    }
    final filter = (layer as BackdropFilterLayer?) ?? BackdropFilterLayer();
    filter.filter = _filter();
    context.pushLayer(filter, super.paint, offset);
    layer = filter;
  }
}
