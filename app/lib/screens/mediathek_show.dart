// A Mediathek title from the broadcasters' own catalogues (gerdtv_core::catalogue): its tile, its page and how it
// plays. A title is an item like any other to the rest of the app ([showItem]): its key `mediathek:…` carries resume,
// the watched mark, My list and downloads; what its tile shows is kept by Library.mtKeep before it goes on a list.
//
// A video's address is asked just before it plays (mtVideo). Debugging: a title that opens but doesn't play: the
// snackbar has the broadcaster's answer; many videos play only in Germany, or only after 22:00.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/mediathek.dart';
import '../theme.dart';
import 'browse_screen.dart' show nextEpisode;
import 'details_screen.dart';
import 'downloads_screen.dart' show DownloadButton;
import 'home_screen.dart' show spotCard;
import 'item_tile.dart';
import 'list_modes.dart';
import 'logo.dart';
import 'player_screen.dart';

/// The title as an item. [wide]: with its 16:9 picture, else its poster where it has one.
ItemInfo showItem(MtShow s, {bool wide = false}) => ItemInfo(
  key: s.key,
  kind: s.series ? ItemKind.series : ItemKind.movie,
  name: s.title,
  category: '',
  logo: wide || s.poster.isEmpty ? s.image : s.poster,
  archiveDays: 0,
  group: '',
);

/// The title's texts and picture as a page or the TV's hero shows them.
ItemDetails showDetails(MtShow s) => ItemDetails(
  plot: s.description,
  genre: s.channel,
  cast: '',
  director: '',
  release: '',
  durationSecs: s.duration == 0 ? null : s.duration,
  backdrop: s.image,
  trailer: '',
  people: const [],
);

/// "Last day", "3 days left": once a title is gone within two weeks; null before that and when nobody knows.
String? daysLeft(AppLocalizations l10n, MtShow s, DateTime now) {
  final until = s.availableUntil?.toInt();
  if (until == null) return null;
  final left = DateTime.fromMillisecondsSinceEpoch(until * 1000)
      .difference(now);
  if (left.isNegative || left.inDays > 14) return null;
  return left.inDays == 0 ? l10n.lastDay : l10n.daysLeft(left.inDays);
}

/// Opens the title: a series' or a video's page.
Future<void> openShow(BuildContext context, Session session, MtShow show) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MediathekShowScreen(session: session, show: show),
      ),
    );

/// Plays a video: its download when there is one, else from the broadcaster; it goes on where it was left. [name]
/// instead of its title (an episode with its series).
Future<void> playShow(
  BuildContext context,
  Session session,
  MtShow show, {
  String? name,
}) async {
  var (url, subtitles) = (show.url, '');
  if (url.isEmpty && !session.downloads.isDone(show.key)) {
    try {
      final v = await mtVideo(key: show.key);
      (url, subtitles) = (v.url, v.subtitles);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(AppLocalizations.of(context).syncFailed('$e')),
          ),
        );
      }
      return;
    }
  }
  final kept = name == null ? show : _named(show, name);
  await session.library?.mtKeep(tile: kept);
  if (!context.mounted) return;
  final item = showItem(kept);
  unawaited(session.playUrl(item, url, subtitles: subtitles));
  await Navigator.of(context).push(PlayerScreen.route(session, item));
}

MtShow _named(MtShow s, String title) => MtShow(
  key: s.key,
  series: s.series,
  title: title,
  subtitle: s.subtitle,
  description: s.description,
  channel: s.channel,
  image: s.image,
  poster: s.poster,
  duration: s.duration,
  availableUntil: s.availableUntil,
  season: s.season,
  episode: s.episode,
  url: s.url,
);

/// A title of [Library.mtKept] on a row of posters (Home, the Mediathek's own rows). [play]: Continue watching goes
/// on at once; elsewhere OK opens the page.
Widget keptCard(
  BuildContext context,
  Session session,
  ValueNotifier<ItemInfo?> spot,
  MtShow show, {
  bool play = false,
}) => spotCard(
  context,
  session,
  spot,
  showItem(show),
  poster: true,
  caption:
      daysLeft(AppLocalizations.of(context), show, DateTime.now()) ??
      show.channel,
  // The favourites are the catalogue's; My list is on the title's page.
  hold: false,
  onTap: () => unawaited(
    play ? playShow(context, session, show) : openShow(context, session, show),
  ),
);

/// A tile of the catalogue's rows: the 16:9 picture, the title, then the broadcaster and how long it is there.
class ShowCard extends StatelessWidget {
  const ShowCard({
    super.key,
    required this.session,
    required this.spot,
    required this.show,
  });
  final Session session;

  /// Focused or hovered it fills the page's hero.
  final ValueNotifier<ItemInfo?> spot;
  final MtShow show;

  /// The tile's size in a row; on the TV smaller, so a row fits under the hero.
  static Size size(BuildContext context) =>
      TvScope.of(context) ? const Size(196, 172) : const Size(232, 200);

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final resume = session.resumes[show.key];
    final left = daysLeft(l10n, show, DateTime.now());
    final item = showItem(show, wide: true);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (on) {
        if (on) spot.value = item;
      },
      child: MouseRegion(
        onEnter: (_) => spot.value = item,
        child: LiftCard(
          cardKey: Key('item.${show.key}'),
          onTap: () => unawaited(openShow(context, session, show)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ExcludeSemantics(
                      child: Logo.item(
                        item,
                        size: size(context).width,
                        fill: true,
                      ),
                    ),
                    if (session.watched.contains(show.key))
                      const Positioned(
                        top: Tokens.space,
                        left: Tokens.space,
                        child: WatchedMark(),
                      ),
                    if (resume != null && resume.duration > 0)
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: LinearProgressIndicator(
                          value: resume.position / resume.duration,
                          minHeight: 3,
                        ),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(Tokens.space),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      show.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.titleSmall,
                    ),
                    Text(
                      [show.channel, ?left].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A row in a list of results: the picture, the title and its facts.
class ShowTile extends StatelessWidget {
  const ShowTile({super.key, required this.session, required this.show});
  final Session session;
  final MtShow show;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ListTile(
      key: Key('mediathek.show.${show.key}'),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(Tokens.radius / 2),
        child: SizedBox(
          width: 100,
          height: 56,
          child: Logo.item(showItem(show, wide: true), size: 100, fill: true),
        ),
      ),
      title: Text(show.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        _facts(l10n, show),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: () => unawaited(openShow(context, session, show)),
    );
  }
}

/// "ZDF · Series", "WDR · S2 E3 · 45 min · 3 days left".
String _facts(AppLocalizations l10n, MtShow s) => [
  if (s.channel.isNotEmpty) s.channel,
  if (s.series) l10n.navSeries,
  if ((s.season, s.episode) case (final season?, final episode?))
    'S$season E$episode',
  if (s.duration >= 60) hoursMinutes(s.duration),
  ?daysLeft(l10n, s, DateTime.now()),
].join(' · ');

/// A video file to download; the pieces of an HLS stream make none.
bool _isFile(String url) =>
    url.isNotEmpty && !url.split('?').first.endsWith('.m3u8');

/// The page of a series (its seasons and episodes) or of a single video.
class MediathekShowScreen extends StatefulWidget {
  const MediathekShowScreen({
    super.key,
    required this.session,
    required this.show,
  });
  final Session session;

  /// What the tile knew; the page's own answer replaces it.
  final MtShow show;

  @override
  State<MediathekShowScreen> createState() => _MediathekShowScreenState();
}

class _MediathekShowScreenState extends State<MediathekShowScreen> {
  Session get session => widget.session;
  late MtShow _show = widget.show;

  /// A series' seasons; null while they load.
  List<MtSeason>? _seasons;

  /// A video's address; null while it loads.
  MtVideo? _video;
  String? _error;
  int? _season;

  @override
  void initState() {
    super.initState();
    session.watchedChanged.addListener(_reread);
    session.progressChanged.addListener(_reread);
    unawaited(_load());
  }

  @override
  void dispose() {
    session.watchedChanged.removeListener(_reread);
    session.progressChanged.removeListener(_reread);
    super.dispose();
  }

  void _reread() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    // A film of MediathekView's list is complete already.
    if (!_show.series && _show.url.isNotEmpty) return;
    setState(() => _error = null);
    try {
      if (_show.series) {
        final s = await mtSeries(key: _show.key);
        if (!mounted) return;
        setState(() {
          _show = s.tile;
          _seasons = s.seasons;
        });
      } else {
        final v = await mtVideo(key: _show.key);
        if (!mounted) return;
        setState(() {
          _show = v.tile;
          _video = v;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  /// An episode as the series page's rows take it (EpisodeTile), with where it was left.
  EpisodeInfo _episode(MtShow e, int season) {
    final resume = session.resumes[e.key];
    final left = daysLeft(AppLocalizations.of(context), e, DateTime.now());
    return EpisodeInfo(
      item: showItem(e, wide: true),
      season: season,
      number: e.episode ?? 0,
      position: resume?.position ?? 0,
      duration: resume?.duration ?? 0,
      title: e.title,
      plot: [?left, if (e.description.isNotEmpty) e.description].join(' · '),
      still: e.image,
    );
  }

  /// What the download list takes; the title is kept, so one started from there stands in Continue watching.
  Future<DownloadInfo> _download(MtShow s, String url, {String? name}) async {
    await session.library?.mtKeep(tile: name == null ? s : _named(s, name));
    return DownloadInfo(
      key: s.key,
      episode: false,
      title: name ?? s.title,
      logo: s.image,
      plot: s.description,
      source: url,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final show = _show;
    final item = showItem(show);
    final details = showDetails(show);
    final seasons = _seasons ?? const [];
    final shows = {
      for (final s in seasons)
        for (final e in s.episodes) e.key: e,
    };
    final episodes = [
      for (final (i, s) in seasons.indexed)
        for (final e in s.episodes) _episode(e, i),
    ];
    String named(MtShow e) => '${show.title}: ${e.title}';
    // Numbered episodes go on in their order; a magazine or the news start with the newest.
    final next = episodes.any((e) => e.number > 0)
        ? nextEpisode(episodes, session.watched)
        : episodes.isEmpty
        ? null
        : (
            episodes.where((e) => e.position > 0).lastOrNull ?? episodes.last,
            false,
          );
    final season = _season ?? next?.$1.season ?? 0;
    final url = show.url.isNotEmpty ? show.url : _video?.url ?? '';
    final resume = session.resumes[show.key];
    return Scaffold(
      // The picture's colour washes the page instead of the backdrop's (PosterTint).
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: PosterTint(
        url: show.image,
        child: TitlePage(
          expandedHeight: 320,
          title: Text(show.title),
          item: item,
          details: details,
          backdrop: DetailsBackdrop(
            session: session,
            item: item,
            details: details,
            active: ModalRoute.of(context)?.isCurrent ?? true,
            fallback: BlurredPicture(url: show.image),
          ),
          head: [
            Padding(
              padding: const EdgeInsets.all(Tokens.space * 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // On phones the title stands on the picture (TitlePage).
                  if (!phoneLayout(context))
                    Text(show.title, style: text.headlineSmall),
                  if (show.subtitle.isNotEmpty)
                    Text(show.subtitle, style: text.titleMedium),
                  Text(
                    _facts(l10n, show),
                    key: const Key('mediathek.facts'),
                    style: text.bodyMedium,
                  ),
                  const SizedBox(height: Tokens.space * 1.5),
                  ButtonRow(
                    children: [
                      if (!show.series)
                        FilledButton.icon(
                          key: const Key('details.play'),
                          autofocus: true, // TV: OK plays at once
                          icon: const Icon(Icons.play_arrow),
                          label: Text(l10n.detailsPlay),
                          onPressed: () => playShow(context, session, show),
                        )
                      else if (next case (final e, final going))
                        FilledButton.icon(
                          key: const Key('series.continue'),
                          autofocus: true,
                          icon: const Icon(Icons.play_arrow),
                          label: Text(
                            e.number == 0
                                ? l10n.detailsPlay
                                : going
                                ? l10n.episodeContinue(
                                    shows[e.item.key]!.season ?? 1,
                                    e.number,
                                  )
                                : l10n.episodePlay(
                                    shows[e.item.key]!.season ?? 1,
                                    e.number,
                                  ),
                          ),
                          onPressed: () => playShow(
                            context,
                            session,
                            shows[e.item.key]!,
                            name: named(shows[e.item.key]!),
                          ),
                        ),
                      if (show.series)
                        FollowButton(
                          session: session,
                          item: item,
                          onPressed: () =>
                              session.follows.toggle(item, show: show),
                        ),
                      if (!show.series && _isFile(url))
                        DownloadButton(
                          session: session,
                          itemKey: show.key,
                          info: () => _download(show, url),
                        ),
                      WatchlistButton(
                        session: session,
                        item: item,
                        before: () async => session.library?.mtKeep(tile: show),
                      ),
                      if (!show.series)
                        WatchedButton(
                          item: item,
                          watched: session.watched.contains(show.key),
                          onPressed: () => session.toggleWatched(item),
                        ),
                    ],
                  ),
                  if (resume != null)
                    ResumeLine(
                      position: resume.position,
                      duration: resume.duration,
                    ),
                  if (show.description.isNotEmpty) ...[
                    const SizedBox(height: Tokens.space * 1.5),
                    Text(show.description, style: text.bodyLarge),
                  ],
                ],
              ),
            ),
          ],
          slivers: [
            if (_error case final e?)
              SliverToBoxAdapter(
                child: EmptyState(
                  l10n.syncFailed(e),
                  icon: Icons.cloud_off,
                  action: (l10n.retry, _load),
                ),
              )
            else if (show.series && _seasons == null)
              SliverList.builder(
                itemCount: 6,
                itemBuilder: (_, _) => const SkeletonRow(),
              )
            else if (show.series && episodes.isEmpty)
              SliverToBoxAdapter(child: EmptyState(l10n.episodesEmpty)),
            if (seasons.length > 1)
              SliverToBoxAdapter(
                child: SizedBox(
                  height: 56,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.space * 2,
                      vertical: Tokens.space,
                    ),
                    children: [
                      for (final (i, s) in seasons.indexed)
                        Padding(
                          padding: const EdgeInsets.only(right: Tokens.space),
                          child: ChoiceChip(
                            key: Key('season.$i'),
                            label: Text(s.title),
                            selected: i == season,
                            onSelected: (_) => setState(() => _season = i),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            SliverList.list(
              children: [
                for (final e in episodes)
                  if (e.season == season)
                    EpisodeTile(
                      episode: e,
                      onTap: () => playShow(
                        context,
                        session,
                        shows[e.item.key]!,
                        name: named(shows[e.item.key]!),
                      ),
                      watched: session.watched.contains(e.item.key),
                      onWatched: () => session.toggleWatched(e.item),
                      // Its address is asked when pressed: the page would ask for every episode's.
                      download: DownloadButton(
                        session: session,
                        itemKey: e.item.key,
                        info: () async {
                          final v = await mtVideo(key: e.item.key);
                          return _isFile(v.url)
                              ? _download(
                                  shows[e.item.key]!,
                                  v.url,
                                  name: named(shows[e.item.key]!),
                                )
                              : null;
                        },
                      ),
                    ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
