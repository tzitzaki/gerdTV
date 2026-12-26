// Downloads (services/downloads.dart): the page (Home's Jump in, first while offline), its rows, the buttons that put
// titles there (movie and series pages, an episode's row, an item's menu, a past programme's sheet), the mark on
// tiles and the settings (Wi-Fi only, the folder).

import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../glass.dart';
import '../services/downloads.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'home_screen.dart' show RowLabel;
import 'list_modes.dart' show StateMark;
import 'logo.dart';
import 'names.dart';
import 'player_screen.dart';
import 'remote_sheet.dart' show pickPeer;

/// Opens the Downloads page.
void openDownloads(BuildContext context, Session session) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DownloadsScreen(session: session),
      ),
    );

class DownloadsScreen extends StatelessWidget {
  const DownloadsScreen({super.key, required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final d = session.downloads;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.downloads)),
      body: ListenableBuilder(
        listenable: Listenable.merge([d, session.devices.reachable]),
        builder: (context, _) {
          final all = d.all.toList();
          final rules = d.rules;
          if (all.isEmpty && rules.isEmpty) {
            return EmptyState(
              l10n.downloadsEmpty,
              icon: Icons.download_outlined,
            );
          }
          final done = [
            for (final x in all)
              if (x.state == 'done') x,
          ];
          final open = [
            for (final x in all)
              if (x.state != 'done') x,
          ];
          final order = [for (final x in open.followedBy(done)) x.key];
          final used = done.fold(0, (sum, x) => sum + x.bytes);
          final wait = switch (d.waitingFor) {
            _ when open.every((x) => x.state != 'queued') => null,
            DownloadWait.playing => l10n.downloadsWaitPlaying,
            DownloadWait.wifi => l10n.downloadsWaitWifi,
            DownloadWait.space => l10n.downloadsWaitSpace,
            DownloadWait.nothing => null,
          };
          return ListView(
            children: [
              if (open.isNotEmpty) ...[
                RowLabel(l10n.downloadsOpen),
                if (wait != null)
                  ListTile(
                    key: const Key('downloads.wait'),
                    leading: const Icon(Icons.pause_circle_outline),
                    title: Text(wait),
                  ),
                for (final x in open)
                  DownloadRow(session: session, d: x, order: order),
              ],
              if (done.isNotEmpty) ...[
                RowLabel(l10n.downloadsDone),
                for (final x in done)
                  DownloadRow(session: session, d: x, order: order),
              ],
              if (rules.isNotEmpty) ...[
                RowLabel(l10n.downloadsKept),
                for (final r in rules)
                  ListTile(
                    key: Key('downloads.rule.${r.seriesKey}'),
                    leading: const Icon(Icons.autorenew),
                    title: Text(r.series),
                    subtitle: Text(l10n.downloadsKeepHint),
                    trailing: IconButton(
                      tooltip: l10n.remove,
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () {
                        final origin = FocusManager.instance.primaryFocus?.rect;
                        unawaited(d.keep(r.seriesKey, r.series, false));
                        focusAfterRemove(
                          context,
                          origin: origin,
                          targets: const [],
                          removed: 'downloads.rule.${r.seriesKey}',
                        );
                      },
                    ),
                  ),
              ],
              Padding(
                padding: const EdgeInsets.all(Tokens.space * 2),
                child: Text(
                  [
                    if (used > 0) l10n.downloadsUsed(sizeLabel(used)),
                    if (d.freeBytes case final free?)
                      l10n.downloadsFree(sizeLabel(free)),
                    l10n.downloadsWatchedGo,
                  ].join(' · '),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// One download: its picture and name, how far it is, a tap plays it.
class DownloadRow extends StatelessWidget {
  const DownloadRow({
    super.key,
    required this.session,
    required this.d,
    required this.order,
  });
  final Session session;
  final DownloadInfo d;

  /// The page's keys from top to bottom: a remote's focus goes on to the neighbour once this one is deleted.
  final List<String> order;

  Future<void> _delete(BuildContext context) async {
    final l10n = AppLocalizations.of(context);
    final origin = FocusManager.instance.primaryFocus?.rect;
    final page = Scaffold.of(context).context;
    final i = order.indexOf(d.key);
    // Only what took time to fetch is asked for (the design's one modal: a destructive action).
    if (d.state == 'done') {
      final ok = await showGlassDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          content: Text(l10n.downloadDeleteConfirm(downloadTitle(d))),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              key: const Key('download.deleteConfirm'),
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.remove),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    await session.downloads.delete(d.key);
    if (!page.mounted) return;
    focusAfterRemove(
      page,
      origin: origin,
      targets: [
        if (i + 1 < order.length) 'download.delete.${order[i + 1]}',
        if (i > 0) 'download.delete.${order[i - 1]}',
      ],
      removed: 'download.${d.key}',
    );
  }

  Future<void> _copy(BuildContext context) async {
    final l10n = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final peer = await pickPeer(context, session, l10n.downloadCopy);
    if (peer == null) return;
    String said;
    try {
      await session.downloads.copyTo(peer, d);
      said = l10n.downloadCopying(peer.device.name);
    } catch (_) {
      said = l10n.remoteNoAnswer(peer.device.name);
    }
    messenger.showSnackBar(SnackBar(content: Text(said)));
  }

  void _play(BuildContext context) {
    final item = Downloads.item(d);
    unawaited(session.play(item));
    Navigator.of(context).push(PlayerScreen.route(session, item));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final done = d.state == 'done';
    final share = d.size > 0 ? (d.bytes / d.size).clamp(0.0, 1.0) : null;
    final state = switch (d.state) {
      'done' => sizeLabel(d.bytes),
      'running' when d.waiting => l10n.downloadWaiting,
      'running' || 'queued' || 'paused' => [
        if (d.state == 'paused') l10n.downloadPaused,
        if (d.state == 'queued') l10n.downloadQueued,
        if (d.size > 0)
          '${sizeLabel(d.bytes)} / ${sizeLabel(d.size)}'
        else if (d.bytes > 0)
          sizeLabel(d.bytes),
      ].join(' · '),
      _ => d.message.isEmpty ? l10n.downloadFailed : d.message,
    };
    final canCopy =
        done && session.devices.reachable.value.isNotEmpty; // answers now
    final downloads = session.downloads;
    return ListTile(
      key: Key('download.${d.key}'),
      leading: SizedBox(
        width: 96,
        height: 54,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(Tokens.radius / 2),
          child: _Picture(downloads: downloads, d: d),
        ),
      ),
      title: Text(
        downloadTitle(d),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(state, maxLines: 2, overflow: TextOverflow.ellipsis),
          if (done && d.plot.isNotEmpty)
            Text(
              d.plot,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (!done && share != null)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.space / 2),
              child: LinearProgressIndicator(value: share, minHeight: 3),
            ),
        ],
      ),
      onTap: done || d.state == 'running' ? () => _play(context) : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (canCopy)
            IconButton(
              key: Key('download.copy.${d.key}'),
              tooltip: l10n.downloadCopy,
              icon: const Icon(Icons.send_to_mobile),
              onPressed: () => _copy(context),
            ),
          if (d.state == 'running' || d.state == 'queued')
            IconButton(
              // One key for both, so a remote's focus stays on it.
              key: Key('download.toggle.${d.key}'),
              tooltip: l10n.downloadPause,
              icon: const Icon(Icons.pause),
              onPressed: () => downloads.pause(d.key),
            )
          else if (!done)
            IconButton(
              key: Key('download.toggle.${d.key}'),
              tooltip: d.state == 'paused' ? l10n.downloadResume : l10n.retry,
              icon: Icon(d.state == 'paused' ? Icons.download : Icons.refresh),
              onPressed: () => downloads.resume(d.key),
            ),
          IconButton(
            key: Key('download.delete.${d.key}'),
            tooltip: l10n.remove,
            icon: const Icon(Icons.delete_outline),
            onPressed: () => _delete(context),
          ),
        ],
      ),
    );
  }
}

/// "Show · S1 E2 · The name", or the title cleaned as everywhere.
String downloadTitle(DownloadInfo d) => d.episode && d.number > 0
    ? '${d.series} · S${d.season} E${d.number} · ${d.title}'
    : d.title;

/// The picture kept beside the file, else the one from the net.
class _Picture extends StatefulWidget {
  const _Picture({required this.downloads, required this.d});
  final Downloads downloads;
  final DownloadInfo d;

  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> {
  File? _kept;

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void didUpdateWidget(_Picture old) {
    super.didUpdateWidget(old);
    if (_kept == null && old.d != widget.d) _find();
  }

  Future<void> _find() async {
    if (widget.d.file.isEmpty) return;
    final f = File('${await widget.downloads.pathOf(widget.d)}.img');
    if (f.existsSync() && mounted) setState(() => _kept = f);
  }

  @override
  Widget build(BuildContext context) {
    final net = Logo(
      url: widget.d.logo,
      size: 96,
      icon: Icons.movie_outlined,
      fill: true,
    );
    return switch (_kept) {
      null => net,
      final f => Image.file(
        f,
        fit: BoxFit.cover,
        cacheWidth: (96 * MediaQuery.devicePixelRatioOf(context)).round(),
        errorBuilder: (_, _, _) => net,
      ),
    };
  }
}

/// What a download's button or menu entry says and does for [key]: adds it, or opens the Downloads page.
({IconData icon, String label}) downloadLook(
  AppLocalizations l10n,
  DownloadInfo? d,
) => switch (d?.state) {
  null => (icon: Icons.download_outlined, label: l10n.download),
  'done' => (icon: Icons.download_done, label: l10n.downloaded),
  'refused' ||
  'failed' => (icon: Icons.error_outline, label: l10n.downloadFailed),
  _ => (icon: Icons.downloading, label: l10n.downloading),
};

/// A movie's or episode's button: puts it on the list; once there it shows the state and opens the page.
class DownloadButton extends StatelessWidget {
  const DownloadButton({
    super.key,
    required this.session,
    required this.itemKey,
    required this.info,
  });
  final Session session;
  final String itemKey;

  /// Built when pressed: the plot may have arrived meanwhile, and a Mediathek episode's address is asked then. Null: it
  /// can't be downloaded.
  final FutureOr<DownloadInfo?> Function() info;

  Future<void> _start(BuildContext context) async {
    DownloadInfo? wanted;
    String? problem;
    try {
      wanted = await info();
    } catch (e) {
      problem = '$e';
    }
    if (!context.mounted) return;
    if (wanted != null) return startDownload(context, session, [wanted]);
    final l10n = AppLocalizations.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          problem == null ? l10n.downloadNot : l10n.syncFailed(problem),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session.downloads,
    builder: (context, _) {
      final d = session.downloads.of(itemKey);
      final look = downloadLook(AppLocalizations.of(context), d);
      return IconButton(
        key: Key('download.button.$itemKey'),
        tooltip: look.label,
        icon: Icon(look.icon),
        onPressed: () =>
            d == null ? _start(context) : openDownloads(context, session),
      );
    },
  );
}

/// Puts [wanted] on the list and says so (with the way to the page).
Future<void> startDownload(
  BuildContext context,
  Session session,
  List<DownloadInfo> wanted,
) async {
  final l10n = AppLocalizations.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  await session.downloads.add(wanted);
  messenger?.showSnackBar(
    SnackBar(
      content: Text(l10n.downloadAdded(wanted.length)),
      action: SnackBarAction(
        label: l10n.downloads,
        onPressed: () {
          final at = session.navigatorKey.currentContext;
          if (at != null) openDownloads(at, session);
        },
      ),
    ),
  );
}

/// A series page's two: the season shown, and keeping the next unwatched episodes.
class SeriesDownloads extends StatelessWidget {
  const SeriesDownloads({
    super.key,
    required this.session,
    required this.series,
    required this.season,
    required this.episodes,
  });
  final Session session;
  final ItemInfo series;
  final int season;

  /// Of that season.
  final List<EpisodeInfo> episodes;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final d = session.downloads;
    return ListenableBuilder(
      listenable: d,
      builder: (context, _) {
        final missing = [
          for (final e in episodes)
            if (d.of(e.item.key) == null) e,
        ];
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.space * 2),
          child: Wrap(
            spacing: Tokens.space,
            children: [
              if (missing.isNotEmpty)
                ActionChip(
                  key: const Key('series.download'),
                  avatar: const Icon(Icons.download_outlined),
                  label: Text(
                    season > 0 ? l10n.downloadSeason(season) : l10n.downloadAll,
                  ),
                  onPressed: () {
                    unawaited(
                      startDownload(context, session, [
                        for (final e in missing)
                          Downloads.episode(e, series: series.label),
                      ]),
                    );
                    // It goes: a remote's focus moves on to its neighbour.
                    focusAfterRemove(
                      context,
                      targets: const ['series.keep'],
                      removed: 'series.download',
                    );
                  },
                ),
              FilterChip(
                key: const Key('series.keep'),
                label: Text(l10n.downloadsKeep),
                tooltip: l10n.downloadsKeepHint,
                selected: d.keeps(series.key),
                onSelected: (on) => d.keep(series.key, series.label, on),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// On a downloaded movie's or episode's tile.
class DownloadedMark extends StatelessWidget {
  const DownloadedMark({super.key, required this.itemKey});
  final String itemKey;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Set<String>>(
    valueListenable: downloadedKeys,
    builder: (context, keys, _) => keys.contains(itemKey)
        ? StateMark(
            icon: Icons.download_done,
            label: AppLocalizations.of(context).downloaded,
          )
        : const SizedBox.shrink(),
  );
}

/// Settings → Playback, on phones and tablets: mobile data too.
class DownloadsMobileSetting extends StatefulWidget {
  const DownloadsMobileSetting({super.key, required this.session});
  final Session session;

  @override
  State<DownloadsMobileSetting> createState() => _DownloadsMobileSettingState();
}

class _DownloadsMobileSettingState extends State<DownloadsMobileSetting> {
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final d = widget.session.downloads;
    return SwitchListTile(
      key: const Key('settings.downloadsWifi'),
      title: Text(l10n.downloadsWifiOnly),
      subtitle: Text(l10n.downloadsWifiOnlyHint),
      value: !d.mobileAllowed,
      onChanged: (on) => setState(() => d.setMobileAllowed(!on)),
    );
  }
}

/// Settings → Playback, on desktop: where downloads go.
class DownloadsFolderSetting extends StatefulWidget {
  const DownloadsFolderSetting({super.key, required this.session});
  final Session session;

  @override
  State<DownloadsFolderSetting> createState() => _DownloadsFolderSettingState();
}

class _DownloadsFolderSettingState extends State<DownloadsFolderSetting> {
  String _folder = '';

  @override
  void initState() {
    super.initState();
    widget.session.downloads.folder().then((f) {
      if (mounted) setState(() => _folder = f);
    });
  }

  Future<void> _choose() async {
    final picked = await getDirectoryPath();
    if (picked == null || picked.isEmpty) return;
    widget.session.downloads.setFolder(picked);
    if (mounted) setState(() => _folder = picked);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ListTile(
      key: const Key('settings.downloadsFolder'),
      leading: const Icon(Icons.folder_outlined),
      title: Text(l10n.downloadsFolder),
      subtitle: Text(_folder),
      trailing: TextButton(onPressed: _choose, child: Text(l10n.choose)),
    );
  }
}
