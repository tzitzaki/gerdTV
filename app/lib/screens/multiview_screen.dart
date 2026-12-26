// Multiview (owner request): four free channels (Public TV, Pluto TV: their own servers, never the provider's
// connection) side by side. gerdTV runs one media_kit player per process (a second one misbehaved, HANDOVER), so one
// cell plays the live picture with sound and the other three show what runs there (logo, programme, its picture and
// progress), refreshed every minute; a tap moves the picture to that cell, a tap on the playing cell opens the player,
// holding a cell (or its ⋮) picks another channel for it. Favourite free channels come first.
// Debugging: an empty page means the profile has no free channels (they come with the first Pluto TV sync).

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart' show NoVideoControls;

import '../l10n/gen/app_localizations.dart';
import '../refresh.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'list_modes.dart' show ListSort, LongOk;
import 'logo.dart';
import 'names.dart';
import 'player_screen.dart';
import 'programme_sheet.dart' show playHere;
import 'programme_text.dart' show ProgrammePicture, hasProgrammePicture;

/// The free channels' groups (gerdtv_core::free).
const freeGroups = ['free:de', 'free:pluto'];

class MultiviewScreen extends StatefulWidget {
  const MultiviewScreen({super.key, required this.session});
  final Session session;

  /// Cells on the page.
  static const cells = 4;

  @override
  State<MultiviewScreen> createState() => _MultiviewScreenState();
}

class _MultiviewScreenState extends State<MultiviewScreen> {
  Session get session => widget.session;

  /// Every free channel (favourites first), and the four shown.
  List<ItemInfo>? _all;
  Object? _error;
  List<ItemInfo> _cells = const [];
  Map<String, NowNext> _now = const {};
  VisibleTicker? _tick;

  @override
  void initState() {
    super.initState();
    _load();
    _tick = VisibleTicker(const Duration(minutes: 1), _refresh);
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    if (_error != null) setState(() => _error = null);
    final lib = session.library!;
    try {
      final groups = await Future.wait([
        for (final g in freeGroups)
          lib.items(
            kind: ItemKind.live,
            category: g,
            sort: ListSort.provider.value,
            limit: 500,
            offset: 0,
          ),
      ]);
      final all = [...groups.expand((g) => g)];
      // Favourites first, otherwise in the groups' order (stable sort).
      final fav = session.favourites;
      all.sort(
        (a, b) => (fav.contains(b.key) ? 1 : 0) - (fav.contains(a.key) ? 1 : 0),
      );
      if (!mounted) return;
      setState(() {
        _all = all;
        _cells = all.take(MultiviewScreen.cells).toList();
      });
    } catch (e) {
      // End the spinner and offer Retry instead of leaving a dead progress indicator.
      if (!mounted) return;
      setState(() => _error = e);
      return;
    }
    // Nothing starts by itself: a stream playing elsewhere keeps going until a cell is tapped.
    await _refresh();
  }

  /// What runs on the cells' channels now.
  Future<void> _refresh() async {
    final keys = [for (final c in _cells) c.key];
    if (keys.isEmpty) return;
    final rows = await session.library!.nowNext(keys: keys);
    if (!mounted) return;
    setState(
      () => _now = {for (var i = 0; i < keys.length; i++) keys[i]: rows[i]},
    );
  }

  bool _playing(ItemInfo c) => session.nowPlaying.value?.key == c.key;

  /// The picture moves to [c] (the one player switches streams; zapping goes through the cells).
  Future<void> _watch(ItemInfo c) async {
    await playHere(session, c, _cells);
    if (mounted) setState(() {});
  }

  Future<void> _pick(int i) async {
    final all = _all ?? const <ItemInfo>[];
    final picked = await showSheet<ItemInfo>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        // Up to 1000 channels: built lazily as they scroll in, in a bounded sheet (a scroll-controlled sheet may take
        // the whole screen). The prototype has the rows' shape, so the list knows their height without laying out each.
        child: SizedBox(
          height: MediaQuery.sizeOf(sheet).height * 0.7,
          child: ListView.builder(
            itemCount: all.length,
            prototypeItem: const ListTile(
              leading: SizedBox.square(dimension: 32),
              title: Text(''),
            ),
            itemBuilder: (_, n) {
              final c = all[n];
              return ListTile(
                key: Key('multiview.pick.${c.key}'),
                leading: Logo.item(c, size: 32),
                title: Text(c.label),
                onTap: () => Navigator.of(sheet).pop(c),
              );
            },
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    final wasPlaying = _playing(_cells[i]);
    setState(() => _cells = [..._cells]..[i] = picked);
    await _refresh();
    if (wasPlaying) await _watch(picked);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final all = _all;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.multiview)),
      body: _error != null
          ? EmptyState(
              l10n.syncFailed('$_error'),
              icon: Icons.cloud_off,
              action: (l10n.retry, _load),
            )
          : all == null
          ? const Center(child: CircularProgressIndicator())
          : all.isEmpty
          ? EmptyState(l10n.multiviewEmpty, icon: Icons.grid_view)
          : ListenableBuilder(
              listenable: session.nowPlaying,
              builder: (context, _) => GridView.count(
                key: const Key('multiview.grid'),
                crossAxisCount: 2,
                childAspectRatio: 16 / 9,
                padding: const EdgeInsets.all(Tokens.space),
                mainAxisSpacing: Tokens.space,
                crossAxisSpacing: Tokens.space,
                children: [
                  for (final (i, c) in _cells.indexed)
                    _Cell(
                      key: Key('multiview.cell.$i'),
                      index: i,
                      channel: c,
                      now: _now[c.key]?.now,
                      playing: _playing(c),
                      session: session,
                      onTap: () => _playing(c)
                          ? Navigator.of(context)
                                .push(PlayerScreen.route(session, c))
                          : _watch(c),
                      onPick: () => _pick(i),
                    ),
                ],
              ),
            ),
    );
  }
}

/// One cell: the live picture where it plays, else the channel's logo, what runs and how far it got.
class _Cell extends StatelessWidget {
  const _Cell({
    super.key,
    required this.index,
    required this.channel,
    required this.now,
    required this.playing,
    required this.session,
    required this.onTap,
    required this.onPick,
  });
  final int index;
  final ItemInfo channel;
  final ProgrammeInfo? now;
  final bool playing;
  final Session session;
  final VoidCallback onTap, onPick;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final p = now;
    final t = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return FocusRing(
      colour: scheme.primary,
      radius: Tokens.radius,
      child: Material(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(Tokens.radius),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // LongOk wraps only the cell's InkWell so pressing OK on the ⋮ button (off TV) still picks a channel.
            LongOk(
              onTap: onTap,
              onLong: onPick,
              child: InkWell(
                onTap: onTap,
                onLongPress: onPick,
                onSecondaryTap: onPick,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (playing)
                      playerVideo(session.video, controls: NoVideoControls)
                    else if (p != null && hasProgrammePicture(p))
                      Opacity(
                        opacity: 0.6,
                        child: FittedBox(
                          fit: BoxFit.cover,
                          clipBehavior: Clip.hardEdge,
                          child: ProgrammePicture(programme: p, width: 320),
                        ),
                      )
                    else
                      Center(child: Logo.item(channel, size: 64)),
                    // The channel and what runs, over a shade at the bottom; the playing cell names itself only.
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Color(0x00000000), Color(0xCC000000)],
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(Tokens.space),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                channel.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: text.labelLarge?.copyWith(
                                  color: Colors.white,
                                ),
                              ),
                              if (p != null && !playing) ...[
                                Text(
                                  p.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.bodySmall?.copyWith(
                                    color: Colors.white,
                                  ),
                                ),
                                LinearProgressIndicator(
                                  value: p.stop > p.start
                                      ? ((t - p.start) / (p.stop - p.start))
                                            .clamp(0.0, 1.0)
                                      : 0,
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // Hidden on TV: a remote picks another channel by holding OK or pressing the menu key (LongOk).
            if (!TvScope.of(context))
              Positioned(
                top: 0,
                right: 0,
                child: KeyedSubtree(
                  key: Key('multiview.menu.${channel.key}'),
                  child: IconButton(
                    key: Key('multiview.pick.$index'),
                    tooltip: MaterialLocalizations.of(context).showMenuTooltip,
                    visualDensity: VisualDensity.compact,
                    iconSize: 20,
                    icon: const Icon(Icons.more_vert, color: Colors.white),
                    onPressed: onPick,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
