// The player's page on touch devices (owner decision; docs/DESIGN.md, Mini player): opening it grows the mini player
// into the page, leaving it shrinks the page back, and a finger can hold it anywhere in between.
//
// How it fits together: the route's animation is how open the player is (1: the page, 0: the mini player), so a swipe,
// the back button and a tap all drive the same value. [PlayerMorph] draws the page at that value by moving and scaling
// what is already laid out: no frame of the movement lays the page out again. The picture is one widget
// ([pictureKey]) that Flutter moves between the page and the mini player, so its texture or native view is never made
// anew: that is what keeps the video running through the change ([Session.pictureRoute] says who has it).
//
// Debugging: "Multiple widgets used the same GlobalKey" means two places drew the picture in one frame; the picture
// blinking at the end of a swipe means the hand-over ([PlayerRoute._handOver]) came a frame late.

import 'dart:async';
import 'dart:math' show min;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart';
import 'package:flutter/physics.dart';
import 'package:material_ui/material_ui.dart';

import '../services/session.dart';
import '../theme.dart';
import 'mini_player.dart';

class PlayerRoute extends MaterialPageRoute<void> {
  PlayerRoute({required this.session, required super.builder})
    // A fullscreen dialog: the page below stays where it is instead of sliding aside.
    : super(
        settings: const RouteSettings(name: fullScreenRoute),
        fullscreenDialog: true,
      );
  final Session session;

  /// How fast the finger let go, in openings per second: the spring goes on with it.
  double _speed = 0;

  // The spring below times the movement.
  @override
  Duration get transitionDuration => Duration.zero;
  @override
  Duration get reverseTransitionDuration => Duration.zero;

  @override
  Simulation createSimulation({required bool forward}) {
    final to = forward ? 1.0 : 0.0;
    final still = MediaQuery.disableAnimationsOf(navigator!.context);
    final speed = _speed;
    _speed = 0;
    return SpringSimulation(
      // Settles in about 0.35 s without swinging back visibly.
      SpringDescription.withDampingRatio(mass: 1, stiffness: 400, ratio: 0.9),
      still ? to : controller!.value,
      to,
      still ? 0 : speed,
      snapToEnd: true,
    );
  }

  @override
  void install() {
    super.install();
    session.pictureRoute.value = this;
    session.playerOpen.value = true;
  }

  /// Listens before the route itself does: at 0 the mini player takes the picture in the very frame the page goes.
  @override
  Animation<double> createAnimation() =>
      super.createAnimation()..addStatusListener(_handOver);

  /// The page was fully open once: from then on it can leave.
  bool _opened = false;

  void _handOver(AnimationStatus status) {
    if (status == AnimationStatus.completed) _opened = true;
    if (status == AnimationStatus.dismissed && !isActive) _giveBack();
  }

  void _giveBack() {
    if (session.pictureRoute.value != this) return; // a newer player has it
    session.pictureRoute.value = null;
    session.playerOpen.value = false;
  }

  /// Removed without the movement (signing out closes every page). Deferred: the tree is being taken apart.
  @override
  void dispose() {
    scheduleMicrotask(_giveBack);
    super.dispose();
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child; // PlayerMorph, inside the page, which knows where its picture is

  /// Held or moving somewhere below the open page. Not once it is closed: its controller may be gone.
  bool get isMoving => isActive && controller!.value < 1;

  /// A swipe may close the player now: nothing lies over it, and no menu or list in it takes Back first.
  bool get mayLeave => isCurrent && popDisposition == RoutePopDisposition.pop;

  /// The finger holds it at the mini player instead of the opening that just started (which is over at once with
  /// reduced motion).
  void hold() => controller!.value = _least;
  static const _least = 0.001;

  /// The finger moved the player by [part] of its way (up is more open). Never quite 0 or 1: those end the movement.
  /// Nothing once the page is closed under the finger (the stream ended): its controller may be gone.
  void drag(double part) {
    if (!isActive) return;
    controller!.value = (controller!.value + part).clamp(_least, 1 - _least);
  }

  /// The finger let go at [speed] (openings per second): on to the page or the mini player. Where it was going counts
  /// more than where it is; from the page a quarter of the way is enough, from the mini player a fifth. With
  /// something over the player by now (a dialog) it opens: closing would take that instead.
  void letGo(double speed, {required bool wasOpen}) {
    if (!isActive) return;
    const fling = 1.2;
    final at = controller!.value;
    final opens =
        !mayLeave ||
        (wasOpen
            ? at > 0.75 && speed > -fling
            : speed > fling || (at > 0.2 && speed > -fling));
    _speed = speed;
    if (opens) {
      controller!.animateWith(createSimulation(forward: true));
    } else {
      navigator!.pop();
    }
  }
}

/// The part of the screen's height a finger pulls the player over its whole way.
double playerTravel(BuildContext context) =>
    MediaQuery.sizeOf(context).height * 0.75;

/// The player's page at every point between the page and the mini player.
class PlayerMorph extends StatelessWidget {
  const PlayerMorph({
    super.key,
    required this.route,
    required this.stage,
    required this.ratio,
    required this.picture,
    this.below,
    this.over,
  });
  final PlayerRoute route;

  /// Where the picture's box is on the open page.
  final Rect stage;

  /// The shape of what is seen in it, null while it fills the box (zoomed) or isn't known: then its middle, in the
  /// mini player's shape, is what shrinks.
  final double? ratio;
  final Widget picture;

  /// The page under the picture (an upright phone).
  final Widget? below;

  /// Over everything while the page is open (the touch lock).
  final Widget? over;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      route.session.nowPlaying,
      route.session.userPaused,
    ]),
    builder: (context, _) => LayoutBuilder(builder: _build),
  );

  Widget _build(BuildContext context, BoxConstraints c) {
    final session = route.session;
    final full = Offset.zero & c.biggest;
    // Ended, or paused and so about to end: there is no mini player to go to, it leaves over the edge.
    final stays =
        !route._opened ||
        (session.nowPlaying.value != null && !session.userPaused.value);
    final spot = MiniPlayer.box(context, session, c.biggest);
    final box = stays ? spot : spot.shift(Offset(0, full.bottom - spot.top));
    final seen = _within(ratio, stage);
    final small = _within(ratio, MiniPlayer.picture(box));
    final open = route.animation!;
    Widget at(Widget Function(double t, Widget? child) build, Widget? child) =>
        AnimatedBuilder(
          animation: open,
          child: child,
          builder: (_, child) => build(open.value, child),
        );
    final colour = MiniPlayer.colour(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        // The pane itself, growing from the mini player to the page, with the mini player's text going first.
        at(
          (t, child) => Positioned.fromRect(
            rect: Rect.lerp(box, full, t)!,
            child: MiniPane(
              colour: Color.lerp(colour, Colors.black, t)!,
              open: t,
              child: child!,
            ),
          ),
          OverflowBox(
            alignment: Alignment.topLeft,
            minWidth: box.width,
            maxWidth: box.width,
            minHeight: box.height,
            maxHeight: box.height,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: FadeTransition(
                  opacity: open.drive(_textFades),
                  child: MiniInfo(session: session),
                ),
              ),
            ),
          ),
        ),
        if (below case final below?)
          Positioned.fill(
            child: at(
              (t, child) => ClipRect(
                clipper: _Window(Rect.lerp(box, full, t)!),
                clipBehavior: t == 1 ? Clip.none : Clip.hardEdge,
                child: Transform.translate(
                  // Hangs on the picture's lower edge.
                  offset: Offset(
                    0,
                    lerpDouble(small.bottom - seen.bottom, 0, t)!,
                  ),
                  child: child,
                ),
              ),
              FadeTransition(
                opacity: open.drive(_pageFades),
                child: Padding(
                  padding: EdgeInsets.only(top: stage.bottom),
                  child: below,
                ),
              ),
            ),
          ),
        Positioned.fromRect(
          rect: stage,
          child: at((t, child) {
            // Moved and scaled as a whole, clipped from the box to what is seen in it.
            final now = Rect.lerp(small, seen, t)!;
            final scale = now.width / seen.width;
            final window = Rect.lerp(seen, stage, t)!.shift(-stage.topLeft);
            final from = seen.topLeft - stage.topLeft;
            final to = now.topLeft - stage.topLeft;
            return Transform(
              transform: Matrix4.identity()
                ..translateByDouble(
                  to.dx - from.dx * scale,
                  to.dy - from.dy * scale,
                  0,
                  1,
                )
                ..scaleByDouble(scale, scale, 1, 1),
              child: ClipRRect(
                clipper: _Window.round(
                  window,
                  MiniPlayer.pictureRadius * (1 - t) / scale,
                ),
                clipBehavior: t == 1 ? Clip.none : Clip.antiAlias,
                child: child,
              ),
            );
          }, picture),
        ),
        ?over,
        // iPhones and iPads: from the left edge back, as on every other page.
        if (defaultTargetPlatform == TargetPlatform.iOS)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 20,
            child: GestureDetector(
              key: const Key('player.edge'),
              behavior: HitTestBehavior.translucent,
              onHorizontalDragUpdate: (d) {
                // To the left on the open page there is nowhere to go.
                if (route.mayLeave && (route.isMoving || d.delta.dx > 0)) {
                  route.drag(-d.delta.dx / full.width);
                }
              },
              onHorizontalDragEnd: (d) =>
                  _letGo(d.primaryVelocity! / full.width),
              onHorizontalDragCancel: () => _letGo(0),
            ),
          ),
      ],
    );
  }

  void _letGo(double speed) {
    if (route.isMoving) route.letGo(-speed, wasOpen: true);
  }

  /// The mini player's text is gone after a third of the way; the page comes in late, as it is small at first.
  static final _textFades = Tween<double>(
    begin: 1,
    end: 0,
  ).chain(CurveTween(curve: const Interval(0, 1 / 3)));
  static final _pageFades = CurveTween(curve: Curves.easeInQuad);

  static Rect _within(double? ratio, Rect box) {
    final shape = ratio ?? 16 / 9;
    final w = min(box.width, box.height * shape);
    return Rect.fromCenter(center: box.center, width: w, height: w / shape);
  }
}

class _Window extends CustomClipper<Rect> {
  const _Window(this.rect);
  final Rect rect;

  static CustomClipper<RRect> round(Rect rect, double radius) =>
      _RoundWindow(rect, radius);

  @override
  Rect getClip(Size size) => rect;
  @override
  bool shouldReclip(_Window old) => old.rect != rect;
}

class _RoundWindow extends CustomClipper<RRect> {
  const _RoundWindow(this.rect, this.radius);
  final Rect rect;
  final double radius;

  @override
  RRect getClip(Size size) =>
      RRect.fromRectAndRadius(rect, Radius.circular(radius));
  @override
  bool shouldReclip(_RoundWindow old) =>
      old.rect != rect || old.radius != radius;
}
