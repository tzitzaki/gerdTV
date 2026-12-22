// A guide programme's sheet, from the guide grid and from search: title, episode, channel and time, genre, what can
// be watched (above the description, which can be long), and the description. Running: Watch (live) and, on catch-up
// channels, From the start. Past: Watch from the archive when the channel has one that reaches back far enough, else
// the channel live. Future: the channel live, and Remind me (a notification 5 minutes before the start; Reminders).
// Whether the archive reaches is the core's decision (Library.catchupUrl). From the player's guide overlay ([played])
// the stream starts in the open player instead of opening another one. From the player's title the sheet also leads to
// the channel's [next] programme (its reminder or recording).

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/downloads.dart';
import '../services/recordings.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'browse_screen.dart';
import 'downloads_screen.dart';
import 'recordings_screen.dart' show spaceWarning;
import 'player_screen.dart';
import 'programme_text.dart';
import 'names.dart';

/// A channel started in the open player (its guide overlay): its list becomes the one Up/Down zap through.
Future<void> playHere(
  Session session,
  ItemInfo channel,
  List<ItemInfo> channels,
) async {
  session.zapList = List.of(channels);
  await session.play(channel);
}

Future<void> showProgrammeSheet(
  BuildContext context,
  Session session,
  ProgrammeInfo p,
  ItemInfo channel, {
  List<ItemInfo>? channels,
  VoidCallback? played,
  ProgrammeInfo? next,
}) async {
  final l10n = AppLocalizations.of(context);
  final locale = Localizations.localeOf(context).toLanguageTag();
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final running = p.start <= now && now < p.stop;
  final past = p.stop <= now;
  // Only asks whether there is a URL; it holds credentials and never leaves the session.
  final archive =
      session.library?.catchupUrl(
        key: channel.key,
        start: p.start,
        stop: p.stop,
      ) !=
      null;

  // Future programmes: whether a reminder is set (the core keeps them by channel and start).
  final future = p.start > now;
  // A recording of it already planned (by channel and the start with the lead).
  bool isPlanned() => session.recordings.list().any(
    (r) =>
        r.itemKey == channel.key &&
        r.start == p.start - recordingLead.inSeconds &&
        r.state != 'skipped',
  );
  Future<bool> isReminded() async =>
      future &&
      ((await session.library?.reminders()) ?? const <ReminderInfo>[]).any(
        (r) => r.itemKey == channel.key && r.start == p.start,
      );
  var planned = isPlanned();
  var reminded = await isReminded();
  // Series rules of this title on this channel (remind, record): every programme of it, set as they come.
  final rules = {
    for (final SeriesRuleRow(rule: r)
        in session.library?.seriesRules() ?? const <SeriesRuleRow>[])
      if (r.itemKey == channel.key &&
          r.title.toLowerCase() == p.title.toLowerCase())
        r.record,
  };
  if (!context.mounted) return;

  Future<void> live(BuildContext sheet) async {
    Navigator.of(sheet).pop();
    if (played != null) {
      await playHere(session, channel, channels ?? [channel]);
      played();
      return;
    }
    openItem(context, session, channel, channels: channels);
  }

  Future<void> fromArchive(BuildContext sheet) async {
    Navigator.of(sheet).pop();
    if (!await session.playCatchup(channel, p) || !context.mounted) return;
    if (played != null) return played();
    await Navigator.of(context)
        .push(PlayerScreen.route(session, session.nowPlaying.value!));
  }

  await showSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (sheet) => StatefulBuilder(
      builder: (sheet, setSheet) {
        final text = Theme.of(sheet).textTheme;
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(Tokens.space * 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (hasProgrammePicture(p)) ...[
                  ProgrammePicture(programme: p, width: 320),
                  const SizedBox(height: Tokens.space),
                ],
                Text(p.title, style: text.titleLarge),
                if (p.subTitle.isNotEmpty || p.episode.isNotEmpty)
                  Text(
                    [
                      p.subTitle,
                      p.episode,
                    ].where((s) => s.isNotEmpty).join(' · '),
                    style: text.titleSmall,
                  ),
                const SizedBox(height: Tokens.space),
                Text(
                  '${channel.label} · ${programmeWhen(l10n, locale, p)}',
                  style: text.bodyMedium,
                ),
                if (p.category.isNotEmpty)
                  Text(p.category, style: text.bodySmall),
                const SizedBox(height: Tokens.space * 2),
                // On the thumb's side, Watch nearest it (ButtonRow, one-hand use).
                ButtonRow(
                  children: [
                    if (past && archive)
                      FilledButton.icon(
                        key: const Key('programme.catchup'),
                        autofocus: true,
                        icon: const Icon(Icons.history),
                        label: Text(l10n.guideWatch),
                        onPressed: () => fromArchive(sheet),
                      )
                    else
                      FilledButton.icon(
                        key: const Key('guide.sheet.watch'),
                        autofocus: true,
                        icon: const Icon(Icons.play_arrow),
                        label: Text(
                          running ? l10n.guideWatch : l10n.guideWatchChannel,
                        ),
                        onPressed: () => live(sheet),
                      ),
                    if (past && archive)
                      DownloadButton(
                        session: session,
                        itemKey: Session.catchupItem(channel, p).key,
                        info: () => Downloads.catchup(channel, p),
                      ),
                    if (running && archive)
                      OutlinedButton.icon(
                        key: const Key('programme.fromStart'),
                        icon: const Icon(Icons.replay),
                        label: Text(l10n.programmeFromStart),
                        onPressed: () => fromArchive(sheet),
                      ),
                    // Recording: a programme still to come or running (not on iOS).
                    if ((future || running) &&
                        canRecord &&
                        session.library != null)
                      OutlinedButton.icon(
                        key: const Key('programme.record'),
                        icon: Icon(
                          planned
                              ? Icons.fiber_manual_record
                              : Icons.fiber_manual_record_outlined,
                        ),
                        label: Text(
                          planned ? l10n.recordingPlanned : l10n.record,
                        ),
                        onPressed: planned
                            ? null
                            : () async {
                                final messenger = ScaffoldMessenger.maybeOf(
                                  context,
                                );
                                await session.recordings.plan(channel, p);
                                setSheet(() => planned = true);
                                if (session.recordings.tooLittleSpace
                                    case final short?) {
                                  messenger?.showSnackBar(
                                    SnackBar(
                                      content: Text(spaceWarning(l10n, short)),
                                    ),
                                  );
                                }
                              },
                      ),
                    if (future && session.library != null)
                      OutlinedButton.icon(
                        key: const Key('programme.remind'),
                        icon: Icon(
                          reminded
                              ? Icons.notifications_active
                              : Icons.notifications_none,
                        ),
                        label: Text(
                          reminded
                              ? l10n.programmeReminded
                              : l10n.programmeRemind,
                        ),
                        onPressed: () async {
                          final on = !reminded;
                          final r = ReminderInfo(
                            itemKey: channel.key,
                            start: p.start,
                            stop: p.stop,
                            title: p.title,
                          );
                          await session.setReminder(r, channel.label, on);
                          // The sheet may have been swiped away meanwhile.
                          if (sheet.mounted) setSheet(() => reminded = on);
                        },
                      ),
                  ],
                ),
                // Every episode: a series rule for the title on this channel (listed with the recordings, in TV).
                if (!past && session.library != null) ...[
                  const SizedBox(height: Tokens.space),
                  Wrap(
                    spacing: Tokens.space,
                    children: [
                      for (final (record, label) in [
                        (false, l10n.ruleRemind),
                        if (canRecord) (true, l10n.ruleRecord),
                      ])
                        FilterChip(
                          key: Key(
                            'programme.rule.${record ? 'record' : 'remind'}',
                          ),
                          label: Text(label),
                          selected: rules.contains(record),
                          onSelected: (on) async {
                            await session.library!.setSeriesRule(
                              rule: SeriesRuleInfo(
                                itemKey: channel.key,
                                title: p.title,
                                record: record,
                              ),
                              on_: on,
                            );
                            setSheet(
                              () =>
                                  on ? rules.add(record) : rules.remove(record),
                            );
                            if (!on) return;
                            // The rule may have just set this programme's reminder or recording too.
                            await session.applySeriesRules();
                            final now = await isReminded();
                            // Planning every rule takes a moment: the sheet may be gone.
                            if (!sheet.mounted) return;
                            setSheet(() {
                              planned = isPlanned();
                              reminded = now;
                            });
                          },
                        ),
                    ],
                  ),
                ],
                if (p.desc.isNotEmpty) ...[
                  const SizedBox(height: Tokens.space),
                  Text(p.desc, style: text.bodyMedium),
                ],
                if (next != null) ...[
                  const SizedBox(height: Tokens.space),
                  ListTile(
                    key: const Key('programme.next'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.playerNext(next.title)),
                    subtitle: Text(programmeWhen(l10n, locale, next)),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(sheet).pop();
                      showProgrammeSheet(
                        context,
                        session,
                        next,
                        channel,
                        channels: channels,
                        played: played,
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
        );
      },
    ),
  );
}
