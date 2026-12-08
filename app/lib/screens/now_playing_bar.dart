// The now-playing bar: while a stream runs and the player screen is closed, it sits below every screen
// (MaterialApp.builder, so pushed lists don't cover it) with a live picture, the title, the watchdog's state and Stop. Tapping it opens the full player again without restarting the
// stream. Only Stop or another stream end playback (owner decision; docs/SPEC.md).

import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../theme.dart';
import 'list_modes.dart';
import 'logo.dart';
import 'player_screen.dart';

/// Opens the player on the running stream (nothing plays or it is open: nothing happens).
void reopenPlayer(Session session) {
  final item = session.nowPlaying.value;
  if (item == null || session.playerOpen.value) return;
  session.navigatorKey.currentState?.push(PlayerScreen.route(session, item));
}

class NowPlayingBar extends StatelessWidget {
  const NowPlayingBar({super.key, required this.session});
  final Session session;

  /// Changes whenever [shows] may change; the frame (AppFrame) watches it to place the screen's insets.
  static Listenable watch(Session session) =>
      Listenable.merge([session.nowPlaying, session.playerOpen]);

  /// Whether the bar shows: something plays and the player is closed. One rule for the bar and the frame.
  static bool shows(Session session) =>
      session.nowPlaying.value != null && !session.playerOpen.value;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        watch(session),
        session.floating,
        session.onAvPlayer, // the engine's picture is another controller
      ]),
      builder: (context, _) {
        if (!shows(session)) return const SizedBox.shrink();
        final item = session.nowPlaying.value!;
        final adapter = session.adapter;
        return Material(
          key: const Key('nowPlaying.bar'),
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          // At the bottom the bar takes the home indicator's inset (AppFrame removes it from the pages); at the top
          // the frame takes the status bar's and hands the bar no insets.
          child: SafeArea(
            top: false,
            child: InkWell(
              onTap: () => reopenPlayer(session),
              child: SizedBox(
                height: 72,
                child: Row(
                  children: [
                    // The same video controller renders here and in the player: one stream, two views. Not while the
                    // floating window shows it. Apple's player: the bar's native view gets the one AVPlayerLayer
                    // (the plugin moves it into the newest view on screen), not a second layer on the same AVPlayer,
                    // so PiP always lifts the layer that is shown and iOS's background rule covers a single layer.
                    SizedBox(
                      width: 128,
                      child: session.floating.value
                          ? Center(
                              key: const Key('nowPlaying.floating'),
                              child: Logo(
                                url: item.logo,
                                size: 48,
                                icon: kindIcon(item.kind),
                              ),
                            )
                          : playerVideo(
                              session.video,
                              controls: NoVideoControls,
                            ),
                    ),
                    const SizedBox(width: Tokens.space * 2),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          ValueListenableBuilder<String?>(
                            valueListenable: adapter.failure,
                            builder: (context, failure, _) =>
                                ValueListenableBuilder<int>(
                                  valueListenable: adapter.reconnecting,
                                  builder: (context, attempt, _) {
                                    final text =
                                        failure ??
                                        (attempt > 0
                                            ? l10n.playerReconnecting(attempt)
                                            : null);
                                    return text == null
                                        ? const SizedBox.shrink()
                                        : Text(
                                            text,
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodySmall,
                                          );
                                  },
                                ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      key: const Key('nowPlaying.stop'),
                      tooltip: l10n.stop,
                      icon: const Icon(Icons.stop),
                      onPressed: session.stopPlayback,
                    ),
                    const SizedBox(width: Tokens.space),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
