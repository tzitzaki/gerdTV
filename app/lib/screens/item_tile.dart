// One row in every list (browse, episodes, search): logo or poster, name, group, channel number.
// Logos come from the core's disk cache (logo.dart).

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'list_modes.dart' show ResumeLine;
import 'logo.dart';
import 'names.dart';

class ItemTile extends StatelessWidget {
  const ItemTile({
    super.key,
    required this.item,
    required this.onTap,
    this.subtitle,
    this.title,
    this.watched = false,
    this.onWatched,
  });
  final ItemInfo item;
  final VoidCallback onTap;
  final String? subtitle;

  /// Shown instead of the item's name (search shows a programme's title on its channel's tile).
  final String? title;

  /// Episodes: the check mark, which marks or unmarks it (null: none).
  final bool watched;
  final VoidCallback? onWatched;

  @override
  Widget build(BuildContext context) {
    final logo = Logo.item(item, size: 48);
    return ListTile(
      leading: logo,
      title: Text(
        title ?? item.label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: subtitle == null
          ? null
          : Text(subtitle!, maxLines: 1, overflow: TextOverflow.ellipsis),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: Tokens.space * 2,
        vertical: Tokens.space / 2,
      ),
      trailing: onWatched == null
          ? null
          : WatchedButton(item: item, watched: watched, onPressed: onWatched!),
      onTap: onTap,
    );
  }
}

/// The watched check mark: filled once watched; a tap marks or unmarks.
class WatchedButton extends StatelessWidget {
  const WatchedButton({
    super.key,
    required this.item,
    required this.watched,
    required this.onPressed,
  });
  final ItemInfo item;
  final bool watched;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return IconButton(
      key: Key('watched.${item.key}'),
      tooltip: watched ? l10n.watchedUnmark : l10n.watchedMark,
      isSelected: watched,
      icon: const Icon(Icons.check_circle_outline),
      selectedIcon: const Icon(Icons.check_circle),
      onPressed: onPressed,
    );
  }
}

/// One episode on a series' page: TMDB's still (else the provider's picture) at 16:9, "E5 · name" (TMDB's name,
/// else the provider's), two lines of plot, how far it got as a bar, and the watched check.
class EpisodeTile extends StatelessWidget {
  const EpisodeTile({
    super.key,
    required this.episode,
    required this.onTap,
    required this.watched,
    required this.onWatched,
    this.selected = false,
    this.download,
  });
  final EpisodeInfo episode;

  /// Its download button (none in the player's list).
  final Widget? download;

  /// The one playing (the player's episode list).
  final bool selected;
  final VoidCallback onTap;
  final bool watched;
  final VoidCallback onWatched;

  @override
  Widget build(BuildContext context) {
    final e = episode;
    final name = e.title.isNotEmpty ? e.title : e.item.label;
    final text = Theme.of(context).textTheme;
    // The remote's Right goes from the row to its buttons: they lie inside the row, where the arrows' search, which
    // looks beyond the focused control's edge, doesn't find them. From a button Left finds the row by itself.
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) {
        if (event is KeyUpEvent ||
            event.logicalKey != LogicalKeyboardKey.arrowRight) {
          return KeyEventResult.ignored;
        }
        final focused = FocusManager.instance.primaryFocus;
        final button = focused?.traversalDescendants.firstOrNull;
        // On a button already: on to the next one, as anywhere.
        if (button == null) return KeyEventResult.ignored;
        button.requestFocus();
        return KeyEventResult.handled;
      },
      child: ListTile(
        key: Key('episode.${e.item.key}'),
        selected: selected,
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(Tokens.radius / 2),
          child: SizedBox(
            width: 112,
            height: 63,
            child: Logo(
              url: e.still.isNotEmpty ? e.still : e.item.logo,
              size: 112,
              icon: Icons.movie_outlined,
              fill: true,
            ),
          ),
        ),
        title: Text(
          e.number > 0 ? 'E${e.number} · $name' : name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: e.plot.isEmpty && e.position == 0
            ? null
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (e.plot.isNotEmpty)
                    Text(
                      e.plot,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodySmall,
                    ),
                  if (e.position > 0)
                    ResumeLine(position: e.position, duration: e.duration),
                ],
              ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: Tokens.space * 2,
          vertical: Tokens.space / 2,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ?download,
            WatchedButton(item: e.item, watched: watched, onPressed: onWatched),
          ],
        ),
        onTap: onTap,
      ),
    );
  }
}
