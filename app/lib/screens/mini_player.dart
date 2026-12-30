// The mini player of touch devices (owner decision; docs/DESIGN.md, Mini player): while a stream runs and the player is
// closed, a small pane floats above the tabs (or the lower edge) with the running picture, the title and Stop. A tap or
// a pull upwards opens the player, which grows out of it (player_route.dart). Desktop has the now-playing bar
// (now_playing_bar.dart), a TV its menu's Now playing.
//
// It lies over the app's navigator (AppFrame in main.dart). The pages below leave room for it ([MiniRoom]), also while
// the player is open, so nothing below moves when the player comes or goes.

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../theme.dart';
import 'logo.dart';
import 'now_playing_bar.dart';
import 'player_route.dart';
import 'player_screen.dart' show playerVideo;
import 'section_bar.dart';

/// Phones and tablets have the mini player and its swipes.
bool hasMiniPlayer({required bool tv}) =>
    !tv &&
    (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android);

/// How far the phone's tab bar stays above the lower edge. The iPhone's inset is larger than its home indicator, so
/// there the bar sits a little lower, as Apple's; Android's inset is its own bar's.
double tabBarGap(BuildContext context) => math.max(
  Tokens.space,
  MediaQuery.paddingOf(context).bottom -
      (Theme.of(context).platform == TargetPlatform.iOS ? 12 : 0),
);

class MiniPlayer extends StatefulWidget {
  const MiniPlayer({super.key, required this.session});
  final Session session;

  static const height = 64.0;
  static const pictureRadius = 14.0;
  static const _inset = 4.0;
  static const _pictureWidth = (height - 2 * _inset) * 16 / 9;

  /// What a page keeps free for it at its lower end, besides the screen's own inset.
  static const room = height + Tokens.space;

  static Color colour(BuildContext context) =>
      Theme.of(context).colorScheme.surfaceContainerHigh;

  /// Where it is in the app's [area] (the navigator's, which it covers).
  static Rect box(BuildContext context, Session session, Size area) {
    final pad = MediaQuery.paddingOf(context);
    final tabs = phoneLayout(context) && session.pages.onFirst.value;
    final below = tabs ? tabBarGap(context) + GlassTabBar.height : pad.bottom;
    final free = area.width - pad.horizontal - Tokens.space * 3;
    final width = math.min(free, 560.0); // a tablet's stays in the middle
    return Rect.fromLTWH(
      pad.left + (area.width - pad.horizontal - width) / 2,
      area.height - below - Tokens.space - height,
      width,
      height,
    );
  }

  /// The picture's place in [box].
  static Rect picture(Rect box) =>
      box.topLeft + const Offset(_inset, _inset) &
      const Size(_pictureWidth, height - 2 * _inset);

  @override
  State<MiniPlayer> createState() => _MiniPlayerState();
}

class _MiniPlayerState extends State<MiniPlayer> {
  /// The player a pull is opening. This widget stays mounted for it: the finger belongs to it until it lets go.
  PlayerRoute? _pulled;

  void _pull(DragUpdateDetails d) {
    // Down does nothing: Stop is the button.
    if (_pulled == null && d.delta.dy < 0) {
      final route = reopenPlayer(widget.session);
      if (route is PlayerRoute) _pulled = route..hold();
    }
    _pulled?.drag(-d.delta.dy / playerTravel(context));
  }

  void _letGo(double speed) {
    final route = _pulled;
    _pulled = null;
    route?.letGo(-speed / playerTravel(context), wasOpen: false);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    return LayoutBuilder(
      builder: (context, c) => ListenableBuilder(
        listenable: Listenable.merge([
          s.nowPlaying,
          s.pictureRoute,
          s.playerOpen,
          s.floating,
          s.onAvPlayer, // the engine's picture is another controller
          s.pages.onFirst,
          s.pictureMode,
        ]),
        builder: (context, _) {
          final item = s.nowPlaying.value;
          final here = item != null && !s.playerOpen.value;
          final picture = here
              ? playerVideo(s.video, controls: NoVideoControls, travels: true)
              : null;
          return Stack(
            children: [
              // To its new height when a page covers the tabs or uncovers them.
              AnimatedPositioned.fromRect(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : Tokens.motion,
                curve: Curves.easeOutCubic,
                rect: MiniPlayer.box(context, s, c.biggest),
                child: GestureDetector(
                  // Without the pane it takes no touch (a childless detector would, over every page).
                  behavior: HitTestBehavior.deferToChild,
                  onTap: () => reopenPlayer(s),
                  onVerticalDragUpdate: _pull,
                  onVerticalDragEnd: (d) => _letGo(d.primaryVelocity!),
                  onVerticalDragCancel: () => _letGo(0),
                  child: !here || s.pictureMode.value
                      ? null
                      : _pane(context, picture!),
                ),
              ),
              // Android's floating window shows the whole app: without the player open, nothing but the picture.
              if (here && s.pictureMode.value)
                Positioned.fill(
                  child: ColoredBox(color: Colors.black, child: picture),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _pane(BuildContext context, Widget picture) {
    final s = widget.session;
    return MiniPane(
      key: const Key('nowPlaying.bar'),
      colour: MiniPlayer.colour(context),
      child: Stack(
        children: [
          Positioned.fill(
            child: MiniInfo(session: s, onStop: s.stopPlayback),
          ),
          Positioned.fromRect(
            rect: MiniPlayer.picture(Rect.zero),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(MiniPlayer.pictureRadius),
              // The picture stays below the logo while Apple's window floats it: the window lifts that very layer
              // and comes back to it.
              child: Stack(
                fit: StackFit.expand,
                children: [
                  picture,
                  if (s.floating.value)
                    ColoredBox(
                      key: const Key('nowPlaying.floating'),
                      color: MiniPlayer.colour(context),
                      child: Center(
                        child: Logo.item(s.nowPlaying.value!, size: 40),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The pane, also while it grows into the page ([open], 0 to 1): its corners and shadow go.
class MiniPane extends StatelessWidget {
  const MiniPane({
    super.key,
    required this.colour,
    required this.child,
    this.open = 0,
  });
  final Color colour;
  final double open;
  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: colour,
    elevation: 6 * (1 - open),
    borderRadius: BorderRadius.circular(20 * (1 - open)),
    clipBehavior: open == 1 ? Clip.none : Clip.antiAlias,
    child: child,
  );
}

/// The mini player's text and Stop, right of the picture's place.
class MiniInfo extends StatelessWidget {
  const MiniInfo({super.key, required this.session, this.onStop});
  final Session session;

  /// Null in the page growing out of it, where the button is only drawn.
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      const SizedBox(
        width:
            MiniPlayer._pictureWidth + MiniPlayer._inset + Tokens.space * 1.5,
      ),
      Expanded(child: NowPlayingText(session: session)),
      IconButton(
        key: onStop == null ? null : const Key('nowPlaying.stop'),
        tooltip: AppLocalizations.of(context).stop,
        icon: const Icon(Icons.stop),
        onPressed: onStop ?? () {},
      ),
      const SizedBox(width: Tokens.space / 2),
    ],
  );
}

/// Whether the pages leave room for the mini player at their lower end; absent where there is none (desktop, TV).
class MiniRoom extends InheritedWidget {
  const MiniRoom({super.key, required this.on, required super.child});
  final bool on;

  static bool? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MiniRoom>()?.on;

  /// Asked outside a build: whether this app has a mini player at all.
  static bool isIn(BuildContext context) =>
      context.getInheritedWidgetOfExactType<MiniRoom>() != null;

  @override
  bool updateShouldNotify(MiniRoom old) => on != old.on;
}
