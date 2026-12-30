/// gerdTV patch (third_party/README.md): the place of a picture that a native view behind the whole Flutter view shows
/// (Android TV's direct output, VideoOutput.java). Flutter clears its own pixels there, so the view shows through, and
/// everything painted later (subtitles, controls, menus) lies over the picture. No frame of the video passes Flutter:
/// with nothing moving in the interface it draws nothing at all.
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// The holes one output has on the screen (a page and the one it opens from may both show it for a moment) and where
/// the native view belongs: under the newest. Told to [onBounds] in the window's pixels, null when none is left.
class VideoHoles {
  VideoHoles(this.onBounds);
  final void Function(Rect? bounds) onBounds;

  final _holes = <RenderVideoHole>[];
  Rect? _sent;
  bool _following = false;

  void _add(RenderVideoHole hole) {
    _holes.add(hole);
    if (_following) return;
    _following = true;
    SchedulerBinding.instance.addPostFrameCallback(_afterFrame);
  }

  /// After every frame Flutter draws anyway (it asks for none itself): a page transition moves the picture without
  /// painting it anew, so [RenderVideoHole.paint] wouldn't notice.
  void _afterFrame(Duration _) {
    final bounds = _holes.lastOrNull?._bounds;
    if (bounds != _sent) {
      _sent = bounds;
      onBounds(bounds);
    }
    _following = _holes.isNotEmpty;
    if (_following) {
      SchedulerBinding.instance.addPostFrameCallback(_afterFrame);
    }
  }
}

class VideoHole extends LeafRenderObjectWidget {
  const VideoHole({super.key, required this.holes});
  final VideoHoles holes;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderVideoHole(holes, MediaQuery.devicePixelRatioOf(context));

  @override
  void updateRenderObject(BuildContext context, RenderVideoHole renderObject) =>
      renderObject._pixelRatio = MediaQuery.devicePixelRatioOf(context);
}

class RenderVideoHole extends RenderBox {
  RenderVideoHole(this._holes, this._pixelRatio);

  /// One output's for good: a Video's state goes with its controller.
  final VideoHoles _holes;
  double _pixelRatio;

  Rect get _bounds {
    final r = MatrixUtils.transformRect(
      getTransformTo(null),
      Offset.zero & size,
    );
    // Whole pixels, outwards: the hole's edge never shows what is behind the view.
    return Rect.fromLTRB(
      (r.left * _pixelRatio).floorToDouble(),
      (r.top * _pixelRatio).floorToDouble(),
      (r.right * _pixelRatio).ceilToDouble(),
      (r.bottom * _pixelRatio).ceilToDouble(),
    );
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _holes._add(this);
  }

  @override
  void detach() {
    _holes._holes.remove(this);
    super.detach();
  }

  @override
  bool get isRepaintBoundary => true;

  @override
  bool get sizedByParent => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  void paint(PaintingContext context, Offset offset) {
    context.canvas.drawRect(
      offset & size,
      Paint()..blendMode = ui.BlendMode.clear,
    );
    // Flutter keeps a layer that stays the same as an image and draws that over what is below, which would close the
    // hole again. Neither this picture nor any layer above it is kept: the first by the hint, the others because one
    // that holds a texture never is (an unknown one draws nothing).
    context.setWillChangeHint();
    context.addLayer(TextureLayer(rect: offset & size, textureId: -1));
  }
}
