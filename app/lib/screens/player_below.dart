// What an upright phone shows below the picture (owner decision: the space was black): what plays, the actions a
// thumb reaches, and the list to go on with: the channels, the series' episodes, or a film's plot. Opening a menu (the
// player's panel) takes this place, so the picture stays free.

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../player/live_edge.dart' show EverySecond;
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'names.dart';
import 'phone_hero.dart' show chipRowHeight;
import 'player_panel.dart' show PanelAction, PlayerEpisodes;
import 'programme_text.dart' show programmeWhen;

class PlayerBelow extends StatelessWidget {
  const PlayerBelow({
    super.key,
    required this.session,
    required this.item,
    required this.nowNext,
    required this.facts,
    required this.actions,
    required this.channels,
    this.onProgramme,
  });
  final Session session;
  final ItemInfo item;
  final NowNext? nowNext;

  /// "2024 · 1 h 52 min · ends 22:14" (a movie or episode), asked every second: the end moves while paused.
  final String Function() facts;
  final List<PanelAction> actions;

  /// Opens the running programme's sheet (the title's tap); null: the guide has nothing here.
  final VoidCallback? onProgramme;

  /// The channel list (live, with something to zap to).
  final Widget? channels;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final now = nowNext?.now;
    final live = item.kind == ItemKind.live;
    Widget line(String l) => Text(
      l,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: text.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
    return Material(
      key: const Key('player.below'),
      color: Theme.of(context).colorScheme.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            key: const Key('player.programme'),
            onTap: onProgramme,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.space * 2,
                Tokens.space * 1.5,
                Tokens.space * 2,
                Tokens.space,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    now?.title ?? item.label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: text.titleLarge,
                  ),
                  if (!live)
                    EverySecond(builder: (_) => line(facts()))
                  else if (now != null)
                    line(programmeWhen(l10n, l10n.localeName, now)),
                  if (nowNext?.next case final next?)
                    line(l10n.playerNext(next.title)),
                ],
              ),
            ),
          ),
          SizedBox(
            height: chipRowHeight(context),
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.space * 1.5,
              ),
              children: [
                for (final a in actions)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.space / 2,
                    ),
                    child: ActionChip(
                      key: a.key,
                      avatar: Icon(a.icon),
                      label: Text(a.label),
                      onPressed: a.onTap,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: Tokens.space / 2),
          Expanded(
            child: item.kind == ItemKind.episode
                ? PlayerEpisodes(session: session, item: item)
                : channels ?? (live ? const SizedBox() : _Plot(session, item)),
          ),
        ],
      ),
    );
  }
}

/// A film's plot; nothing while it loads or where nobody knows one.
class _Plot extends StatefulWidget {
  const _Plot(this.session, this.item);
  final Session session;
  final ItemInfo item;

  @override
  State<_Plot> createState() => _PlotState();
}

class _PlotState extends State<_Plot> {
  late final Future<String> _plot = widget.session
      .tmdbKeyRead()
      .then(
        (tmdb) => widget.session.library!.details(
          key: widget.item.key,
          tmdbKey: tmdb,
        ),
      )
      .then((d) => d.plot)
      .catchError((Object _) => '');

  @override
  Widget build(BuildContext context) => FutureBuilder<String>(
    future: _plot,
    builder: (context, plot) => SingleChildScrollView(
      padding: const EdgeInsets.all(Tokens.space * 2),
      child: Text(plot.data ?? ''),
    ),
  );
}
