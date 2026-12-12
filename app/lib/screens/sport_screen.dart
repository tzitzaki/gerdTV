// The Sport page (owner request: "like livesoccertv, but with my channels"): what sport runs now and in the next days
// on the profile's own channels, from its guide (gerdtv_core::sport) plus free fixture lists (gerdtv_core::fixtures:
// OpenLigaDB's German leagues, and football-data.org's with the user's own token, Settings → Services). A match
// appears once with every channel that shows it; a fixture no programme names says so, or lists the sport channels
// that may carry it (a "Bundesliga live" or conference programme at kick-off). Home's Jump in opens it.
// A channel chip plays the channel when the programme runs, else opens the programme (reminder, recording); held, it
// opens the channel's menu (Copy link: a gerdtv://play link to the channel).
// Debugging an empty page: the guide has no programmes for the next days, or none counts as sport (sport.rs: the
// category, a sport channel's name, or a pairing that matches a fixture).

import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'browse_screen.dart' show openItem;
import 'guide_screen.dart' show dayLabel;
import 'list_modes.dart' show SkeletonRow, showChannelMenu;
import 'logo.dart';
import 'names.dart';
import 'programme_sheet.dart';

/// How far ahead the page looks: the guide keeps 3 days on phones and TVs (7 on desktop), so 3 fills everywhere.
const sportDays = 3;

String sportLabel(AppLocalizations l10n, SportKind k) => switch (k) {
  SportKind.football => l10n.sportFootball,
  SportKind.tennis => l10n.sportTennis,
  SportKind.motorsport => l10n.sportMotorsport,
  SportKind.iceHockey => l10n.sportIceHockey,
  SportKind.basketball => l10n.sportBasketball,
  SportKind.handball => l10n.sportHandball,
  SportKind.winterSports => l10n.sportWinter,
  SportKind.darts => l10n.sportDarts,
  SportKind.americanFootball => l10n.sportAmericanFootball,
  SportKind.combat => l10n.sportCombat,
  SportKind.cycling => l10n.sportCycling,
  SportKind.golf => l10n.sportGolf,
  SportKind.other => l10n.sportOther,
};

IconData sportIcon(SportKind k) => switch (k) {
  SportKind.football => Icons.sports_soccer,
  SportKind.tennis => Icons.sports_tennis,
  SportKind.motorsport => Icons.sports_motorsports,
  SportKind.iceHockey => Icons.sports_hockey,
  SportKind.basketball => Icons.sports_basketball,
  SportKind.handball => Icons.sports_handball,
  SportKind.winterSports => Icons.downhill_skiing,
  SportKind.darts => Icons.adjust,
  SportKind.americanFootball => Icons.sports_football,
  SportKind.combat => Icons.sports_mma,
  SportKind.cycling => Icons.directions_bike,
  SportKind.golf => Icons.golf_course,
  SportKind.other => Icons.sports,
};

class SportScreen extends StatefulWidget {
  const SportScreen({super.key, required this.session});
  final Session session;

  @override
  State<SportScreen> createState() => _SportScreenState();
}

class _SportScreenState extends State<SportScreen> {
  late Future<List<SportEvent>> _events = _load();

  /// The sport chip picked; null shows all.
  SportKind? _kind;

  Future<List<SportEvent>> _load() => widget.session.library!.sport(
    footballData: widget.session.footballDataToken,
    days: sportDays,
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.sport)),
      body: FutureBuilder<List<SportEvent>>(
        future: _events,
        builder: (context, snap) {
          if (snap.hasError) {
            return EmptyState(
              l10n.syncFailed('${snap.error}'),
              icon: Icons.cloud_off,
              action: (l10n.retry, () => setState(() => _events = _load())),
            );
          }
          // An event that ended since the list loaded goes (its sport chip too): Live now stays one block above the
          // days (the list is by start), and a page whose events all ended shows the empty state.
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final all = snap.data?.where((e) => e.stop > now).toList();
          if (all == null) {
            return ListView(
              children: [for (var i = 0; i < 6; i++) const SkeletonRow()],
            );
          }
          if (all.isEmpty) {
            return EmptyState(l10n.sportEmpty, icon: Icons.sports);
          }
          // Only the sports that have something get a chip, in the order they first come.
          final kinds = {for (final e in all) e.kind}.toList();
          // The picked sport's last event ended: back to all, not a blank list under no chip.
          final kind = kinds.contains(_kind) ? _kind : null;
          final shown = [
            for (final e in all)
              if (kind == null || e.kind == kind) e,
          ];
          return Column(
            children: [
              SizedBox(
                height: 56,
                child: ListView(
                  key: const Key('sport.kinds'),
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.space),
                  children: [
                    for (final k in [null, ...kinds])
                      Padding(
                        padding: const EdgeInsets.only(right: Tokens.space),
                        child: ChoiceChip(
                          key: Key('sport.kind.${k?.name ?? 'all'}'),
                          avatar: k == null ? null : Icon(sportIcon(k)),
                          label: Text(
                            k == null ? l10n.sportAll : sportLabel(l10n, k),
                          ),
                          selected: kind == k,
                          onSelected: (_) => setState(() => _kind = k),
                        ),
                      ),
                  ],
                ),
              ),
              Expanded(child: _list(context, shown)),
            ],
          );
        },
      ),
    );
  }

  /// The events under Live now, then a heading per day (Today, Tomorrow, "Mo 14.12.").
  Widget _list(BuildContext context, List<SportEvent> events) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toString();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final children = <Widget>[];
    String? heading;
    for (final e in events) {
      final at = DateTime.fromMillisecondsSinceEpoch(e.start * 1000);
      final h = e.start <= now && now < e.stop
          ? l10n.searchLiveNow
          : dayLabel(l10n, locale, DateTime(at.year, at.month, at.day));
      if (h != heading) {
        heading = h;
        children.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.space * 2,
              Tokens.space * 2,
              Tokens.space * 2,
              Tokens.space,
            ),
            child: Text(h, style: Theme.of(context).textTheme.titleSmall),
          ),
        );
      }
      children.add(_EventRow(session: widget.session, event: e, now: now));
    }
    return ListView(key: const Key('sport.events'), children: children);
  }
}

/// One event: time (or Live), title and competition, then its channels as chips.
class _EventRow extends StatelessWidget {
  const _EventRow({
    required this.session,
    required this.event,
    required this.now,
  });
  final Session session;
  final SportEvent event;
  final int now;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toString();
    final theme = Theme.of(context);
    final e = event;
    final facts = [
      if (e.competition.isNotEmpty) e.competition,
      sportLabel(l10n, e.kind),
    ].join(' · ');
    // Every channel that shows (or may show) it is a zap target while one of them plays.
    final channels = [
      for (final o in e.channels.isEmpty ? e.maybe : e.channels) o.channel,
    ];
    Widget chip(OnNow o, {required bool maybe}) {
      final running = o.programme.start <= now && now < o.programme.stop;
      final ch = o.channel;
      return GestureDetector(
        onLongPress: () => showChannelMenu(
          context,
          ch,
          favourite: session.favourites.contains(ch.key),
          onWatch: () => openItem(context, session, ch, channels: channels),
          onFavourite: () => session.toggleFavourite(ch),
        ),
        child: ActionChip(
          key: Key('sport.channel.${e.start}.${ch.key}'),
          avatar: Logo.item(ch, size: 20),
          label: Text(maybe ? '${ch.label}?' : ch.label),
          onPressed: running
              ? () => openItem(context, session, ch, channels: channels)
              : () => showProgrammeSheet(
                  context,
                  session,
                  o.programme,
                  ch,
                  channels: channels,
                ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.space * 2,
        vertical: Tokens.space,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 56,
            child: Text(
              DateFormat.Hm(locale)
                  .format(DateTime.fromMillisecondsSinceEpoch(e.start * 1000)),
              style: theme.textTheme.titleMedium,
            ),
          ),
          Icon(sportIcon(e.kind), size: 20),
          const SizedBox(width: Tokens.space),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(e.title, style: theme.textTheme.titleMedium),
                Text(facts, style: theme.textTheme.bodySmall),
                const SizedBox(height: Tokens.space / 2),
                if (e.channels.isNotEmpty)
                  Wrap(
                    spacing: Tokens.space,
                    runSpacing: Tokens.space / 2,
                    children: [
                      for (final o in e.channels) chip(o, maybe: false),
                    ],
                  )
                else if (e.maybe.isNotEmpty)
                  Wrap(
                    spacing: Tokens.space,
                    runSpacing: Tokens.space / 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(l10n.sportMaybe, style: theme.textTheme.bodySmall),
                      for (final o in e.maybe) chip(o, maybe: true),
                    ],
                  )
                else
                  Text(
                    l10n.sportNotInGuide,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
