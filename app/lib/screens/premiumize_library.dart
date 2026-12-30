// The Premiumize section as a library (owner request: "do the same for Premiumize": a media centre, not a file list).
// The core reads the whole cloud at once (item/listall) and sorts its playable files into films and series by their
// release names (gerdtv_core::premiumize::library); here they show like Movies' rows: the hero, Continue watching,
// Recently added, Movies, Series (each with Show all), the search over their titles, and the folders and transfers
// behind the button beside it.
// Posters come from TMDB per title as a tile shows (cloudArt; without a TMDB key the monogram stays). A file's link
// is asked when it plays (item/details); where it got to is kept under `premiumize:<file id>` like any movie, so it
// resumes, dims once watched, and stands in Home's Continue watching too (cloudResume).
// Debugging: a title under the wrong name or split in two comes from its file name: check the core's `release`
// against it (premiumize.rs tests hold the cases); an empty page with files in the cloud means none counted as
// playable (MIME type or extension).

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/premiumize.dart';
import '../theme.dart';
import 'home_screen.dart'
    show RowLabel, SpotBackdrop, SpotHeader, spotCard, spotRow;
import 'list_modes.dart' show ResumeLine, SkeletonRow;
import 'names.dart' show sizeLabel;
import 'phone_hero.dart' show PhoneHero;
import 'premiumize_screen.dart';
import 'remote_sheet.dart' show RemoteButton;
import 'search_field.dart';
import 'tv_hero.dart' show TvHero;
import 'update_hint.dart' show SettingsButton;

/// Tiles per row before its Show all.
const _rowMax = 30;

/// One tile of the cloud: a film, a series (opens its episodes) or, in Continue watching, one episode.
class CloudEntry {
  const CloudEntry({
    required this.title,
    required this.year,
    required this.file,
    this.show,
    this.episode,
    this.foreign = false,
  });
  final String title;
  final int? year;

  /// In a language the user doesn't speak (the core's language ranking): after the others in Recently added.
  final bool foreign;

  /// What plays (a series: its newest episode, for the date only).
  final PmFile file;
  final PmShow? show;
  final PmEpisode? episode;

  factory CloudEntry.movie(PmMovie m) => CloudEntry(
    title: m.title,
    year: m.year,
    file: m.file,
    foreign: m.foreign,
  );

  factory CloudEntry.series(PmShow s) => CloudEntry(
    title: s.title,
    year: null,
    file: s.episodes
        .reduce((a, b) => a.file.createdAt >= b.file.createdAt ? a : b)
        .file,
    show: s,
    foreign: s.foreign,
  );

  /// When it came: a series by its newest episode (the core's date, so the rows agree).
  int get added => show?.added ?? file.createdAt;

  /// A series' page, unless this is one of its episodes.
  bool get opensShow => show != null && episode == null;

  /// The card's item: the file's resume key, so the watched marks and progress apply.
  ItemInfo item(String poster) => ItemInfo(
    key: opensShow ? 'pmshow:${show!.title}' : 'premiumize:${file.id}',
    kind: opensShow ? ItemKind.series : ItemKind.movie,
    name: switch (episode) {
      final e? => '$title S${e.season} E${e.episode}',
      null => title,
    },
    category: '',
    logo: poster,
    archiveDays: 0,
    group: '',
    year: year ?? 0,
  );
}

/// TMDB's poster for a cloud title, once per title, TMDB key and run (the core caches the answers for 30 days; a key
/// entered later asks again); null without a TMDB key, a library or a match, or when TMDB failed.
final _art = <String, Future<PmArt?>>{};
Future<PmArt?> cloudArt(Session session, CloudEntry e) {
  final key = session.tmdbKey;
  final lib = session.library;
  if (key == null || lib == null) return Future.value();
  final series = e.show != null;
  return _art.putIfAbsent(
    '$key|$series|${e.title}|${e.year}',
    () => lib
        .pmArt(tmdbKey: key, title: e.title, year: e.year, series: series)
        .then<PmArt?>((a) => a, onError: (_) => null),
  );
}

/// Started, unfinished cloud files (core pm_resume) as tiles, last watched first; files no longer in the cloud left
/// out. (Their tiles show how far they got themselves: spotCard reads Session.resumes.)
List<CloudEntry> cloudResume(Session session, PmLibrary cloud) {
  final byId = <String, CloudEntry>{
    for (final m in cloud.movies) m.file.id: CloudEntry.movie(m),
    for (final s in cloud.shows)
      for (final e in s.episodes)
        e.file.id: CloudEntry(
          title: s.title,
          year: null,
          file: e.file,
          show: s,
          episode: e,
        ),
  };
  return [
    for (final r in session.library?.pmResume() ?? const <PmResume>[])
      ?byId[r.key.substring('premiumize:'.length)],
  ];
}

/// Plays a cloud file: its link first (listall names none), then like any file of the cloud. A link Premiumize
/// refuses (the file gone, the key no longer valid) shows its reason.
Future<void> playCloudFile(
  BuildContext context,
  Session session,
  PmFile file,
  String name,
) async {
  final String link;
  try {
    link = await pmLink(token: session.premiumizeToken ?? '', id: file.id);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).syncFailed('$e'))),
      );
    }
    return;
  }
  if (!context.mounted) return;
  await playPremiumize(context, session, id: file.id, name: name, link: link);
}

/// Plays a film or episode, or opens a series' episodes.
Future<void> openCloud(
  BuildContext context,
  Session session,
  CloudEntry entry,
) => entry.opensShow
    ? Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => CloudShowScreen(session: session, show: entry.show!),
        ),
      )
    : playCloudFile(context, session, entry.file, entry.item('').name);

/// A cloud tile: the poster once TMDB answered; OK plays a film or episode, or opens a series' episodes. A series
/// counts its watched episodes under its name ("3 of 10 watched", once one is).
class CloudCard extends StatelessWidget {
  const CloudCard({
    super.key,
    required this.session,
    required this.spot,
    required this.entry,
    this.onPlayed,
    this.brief = false,
  });

  /// In Continue watching ([ItemCard.brief]).
  final bool brief;
  final Session session;
  final ValueNotifier<ItemInfo?> spot;
  final CloudEntry entry;

  /// After the player or the series page closes (the rows' progress moved).
  final VoidCallback? onPlayed;

  @override
  Widget build(BuildContext context) => FutureBuilder<PmArt?>(
    future: cloudArt(session, entry),
    builder: (context, art) {
      final item = entry.item(art.data?.poster ?? '');
      // The hero shows this tile without its poster while TMDB was still answering: it gets the poster now.
      if (spot.value?.key == item.key && spot.value?.logo != item.logo) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (spot.value?.key == item.key) spot.value = item;
        });
      }
      final episodes = entry.opensShow ? entry.show!.episodes : null;
      final seen = episodes
          ?.where((e) => session.watched.contains('premiumize:${e.file.id}'))
          .length;
      return spotCard(
        context,
        session,
        spot,
        item,
        poster: true,
        caption: seen != null && seen > 0
            ? AppLocalizations.of(context)
                  .episodesWatched(seen, episodes!.length)
            : null,
        brief: brief,
        hold: false,
        onTap: () async {
          await openCloud(context, session, entry);
          // A tile still shown means its page is too (Home or the library page may have gone meanwhile).
          if (context.mounted) onPlayed?.call();
        },
      );
    },
  );
}

/// The Premiumize section: the cloud as a library.
class PremiumizeLibraryScreen extends StatefulWidget {
  const PremiumizeLibraryScreen({
    super.key,
    required this.session,
    required this.query,
    this.focus,
    this.bodyFocus,
  });
  final Session session;

  /// The search field's text, kept by the shell while another section shows.
  final TextEditingController query;
  final FocusNode? focus;

  /// Around what shows under the field (SearchLayout).
  final FocusNode? bodyFocus;

  @override
  State<PremiumizeLibraryScreen> createState() =>
      _PremiumizeLibraryScreenState();
}

class _PremiumizeLibraryScreenState extends State<PremiumizeLibraryScreen> {
  Session get session => widget.session;
  late Future<PmLibrary> _cloud = session.cloudLibrary();
  final _spot = ValueNotifier<ItemInfo?>(null);

  @override
  void initState() {
    super.initState();
    // A file played here, from Folders or the mini player moves Continue watching and the watched marks.
    session.watchedChanged.addListener(_reread);
    session.progressChanged.addListener(_reread);
    widget.query.addListener(_reread);
  }

  @override
  void dispose() {
    session.watchedChanged.removeListener(_reread);
    session.progressChanged.removeListener(_reread);
    widget.query.removeListener(_reread);
    _spot.dispose();
    super.dispose();
  }

  void _reread() {
    if (mounted) setState(() {});
  }

  Future<void> _refresh() async {
    setState(() => _cloud = session.cloudLibrary(fresh: true));
    await _cloud.catchError((_) => const PmLibrary(movies: [], shows: []));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final words = widget.query.text.toLowerCase().split(' ')
      ..removeWhere((w) => w.isEmpty);
    return SearchLayout(
      over: true,
      bodyFocus: widget.bodyFocus,
      field: SearchField(
        fieldKey: const Key('premiumize.search'),
        session: session,
        controller: widget.query,
        focus: widget.focus,
        hint: l10n.searchHintPremiumize,
      ),
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            key: const Key('premiumize.folders'),
            icon: const Icon(Icons.folder_outlined),
            tooltip: l10n.premiumizeFolders,
            onPressed: () => Navigator.of(context)
                .push(
                  MaterialPageRoute<void>(
                    builder: (_) => PremiumizeScreen(
                      session: session,
                      title: l10n.premiumizeFolders,
                    ),
                  ),
                )
                .then((_) => _reread()),
          ),
          if (!TvScope.of(context)) RemoteButton(session: session),
          if (phoneLayout(context)) SettingsButton(session: session),
        ],
      ),
      results: words.isEmpty
          ? null
          : FutureBuilder<PmLibrary>(
              future: _cloud,
              builder: (context, snap) {
                final found = [
                  for (final m in snap.data?.movies ?? const <PmMovie>[])
                    CloudEntry.movie(m),
                  for (final s in snap.data?.shows ?? const <PmShow>[])
                    CloudEntry.series(s),
                ].where((e) => words.every(e.title.toLowerCase().contains));
                return found.isEmpty && snap.hasData
                    ? EmptyState(
                        l10n.searchNoResults(widget.query.text.trim()),
                        icon: Icons.search_off,
                      )
                    : _CloudTiles(
                        key: const Key('premiumize.results'),
                        session: session,
                        entries: found.toList(),
                      );
              },
            ),
      // Its own context: below SearchLayout, which adds its floating row to the insets.
      child: Builder(
        builder: (context) => RefreshIndicator(
          onRefresh: _refresh,
          edgeOffset: phoneLayout(context)
              ? MediaQuery.paddingOf(context).top
              : 0,
          child: FutureBuilder<PmLibrary>(
            future: _cloud,
            builder: (context, snap) {
              if (snap.hasError) {
                return _pullable(
                  EmptyState(
                    l10n.syncFailed('${snap.error}'),
                    icon: Icons.cloud_off,
                  ),
                );
              }
              final cloud = snap.data;
              if (cloud == null) {
                return ListView(
                  children: [for (var i = 0; i < 6; i++) const SkeletonRow()],
                );
              }
              if (cloud.movies.isEmpty && cloud.shows.isEmpty) {
                return _pullable(
                  EmptyState(l10n.premiumizeEmpty, icon: Icons.cloud_outlined),
                );
              }
              return _rows(context, cloud);
            },
          ),
        ),
      ),
    );
  }

  /// A message the pull still reaches (a failed or empty cloud: pulling asks again).
  Widget _pullable(Widget child) => LayoutBuilder(
    builder: (context, c) => ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      children: [SizedBox(height: c.maxHeight, child: child)],
    ),
  );

  Widget _rows(BuildContext context, PmLibrary cloud) {
    final l10n = AppLocalizations.of(context);
    final movies = [for (final m in cloud.movies) CloudEntry.movie(m)];
    final shows = [for (final s in cloud.shows) CloudEntry.series(s)];
    // Newest first, titles in a language the user doesn't speak after the others (as the core sorts each kind).
    final newest = [...movies, ...shows]
      ..sort(
        (a, b) => a.foreign != b.foreign
            ? (a.foreign ? 1 : -1)
            : b.added.compareTo(a.added),
      );
    _spot.value ??= newest.first.item('');
    void open() =>
        openCloud(context, session, newest.first).then((_) => _reread());
    Widget card(CloudEntry e) => CloudCard(
      key: ValueKey(e.item('').key),
      session: session,
      spot: _spot,
      entry: e,
      onPlayed: _reread,
    );
    // A labelled row of at most _rowMax tiles (none when empty); more open the whole list as a grid.
    Widget? row(String label, List<CloudEntry> list, String id) => list.isEmpty
        ? null
        : spotRow(
            label: RowLabel(label, key: Key('premiumize.row.$id')),
            poster: true,
            [
              for (final e in list.take(_rowMax)) card(e),
              if (list.length > _rowMax)
                Center(
                  child: TextButton(
                    key: Key('premiumize.all.$id'),
                    onPressed: () => Navigator.of(context)
                        .push(
                          MaterialPageRoute<void>(
                            builder: (_) => _CloudGrid(
                              session: session,
                              title: label,
                              entries: list,
                            ),
                          ),
                        )
                        .then((_) => _reread()),
                    child: Text(l10n.searchShowAll(list.length)),
                  ),
                ),
            ],
          );
    final resume = cloudResume(session, cloud);
    final tv = TvScope.of(context);
    final phone = phoneLayout(context);
    // A title stands in several rows (Recently added and Movies), and two poster Heroes with one tag in a route
    // are an error; cloud tiles open no details page to fly to anyway.
    final list = HeroMode(
      enabled: false,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        // On phones the list runs behind the search row and the bottom bar.
        padding: EdgeInsets.only(
          bottom:
              Tokens.space * 4 +
              (phone ? MediaQuery.paddingOf(context).bottom : 0),
        ),
        children: [
          // The TV's hero sits above the list (TvHero below); phones have the newest title large, as Movies.
          if (phone)
            FutureBuilder<PmArt?>(
              future: cloudArt(session, newest.first),
              builder: (context, art) => PhoneHero(
                session: session,
                item: newest.first.item(art.data?.poster ?? ''),
                buttons: ButtonRow(
                  children: [
                    // As on Home: Play is the filled button, More info the outlined one.
                    if (newest.first.opensShow)
                      OutlinedButton.icon(
                        icon: const Icon(Icons.info_outline),
                        label: Text(l10n.spotlightMore),
                        onPressed: open,
                      )
                    else
                      FilledButton.icon(
                        icon: const Icon(Icons.play_arrow),
                        label: Text(l10n.detailsPlay),
                        onPressed: open,
                      ),
                  ],
                ),
              ),
            )
          else if (!tv)
            SpotHeader(spot: _spot, greet: false),
          if (resume.isNotEmpty)
            spotRow(label: RowLabel(l10n.continueWatching), poster: true, [
              for (final e in resume) card(e),
            ]),
          ?row(l10n.sortAdded, newest, 'new'),
          ?row(l10n.navMovies, movies, 'movies'),
          ?row(l10n.navSeries, shows, 'series'),
        ],
      ),
    );
    // The TV: the hero stays put at the top and the rows scroll under it (the focused one to the top), as on
    // Movies and Series; elsewhere the blurred picture lies behind the list.
    if (tv) {
      return Column(
        children: [
          TvHero(session: session, spot: _spot),
          Expanded(child: list),
        ],
      );
    }
    if (phone) return list;
    return Stack(
      children: [
        Positioned.fill(child: SpotBackdrop(spot: _spot)),
        list,
      ],
    );
  }
}

/// A whole row as a page (its Show all).
class _CloudGrid extends StatelessWidget {
  const _CloudGrid({
    required this.session,
    required this.title,
    required this.entries,
  });
  final Session session;
  final String title;
  final List<CloudEntry> entries;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(title)),
    body: _CloudTiles(session: session, entries: entries),
  );
}

/// A poster grid.
class _CloudTiles extends StatefulWidget {
  const _CloudTiles({super.key, required this.session, required this.entries});
  final Session session;
  final List<CloudEntry> entries;

  @override
  State<_CloudTiles> createState() => _CloudTilesState();
}

class _CloudTilesState extends State<_CloudTiles> {
  final _spot = ValueNotifier<ItemInfo?>(null);

  @override
  void dispose() {
    _spot.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GridView.extent(
    maxCrossAxisExtent: 160,
    childAspectRatio: 140 / 240,
    padding: const EdgeInsets.all(Tokens.space * 2),
    mainAxisSpacing: Tokens.space * 1.5,
    crossAxisSpacing: Tokens.space * 1.5,
    children: [
      for (final e in widget.entries)
        CloudCard(
          key: ValueKey(e.item('').key),
          session: widget.session,
          spot: _spot,
          entry: e,
          onPlayed: () => setState(() {}),
        ),
    ],
  );
}

/// A cloud series: its episodes by season, each with how far it got; a tap plays it.
class CloudShowScreen extends StatefulWidget {
  const CloudShowScreen({super.key, required this.session, required this.show});
  final Session session;
  final PmShow show;

  @override
  State<CloudShowScreen> createState() => _CloudShowScreenState();
}

class _CloudShowScreenState extends State<CloudShowScreen> {
  @override
  void initState() {
    super.initState();
    // An episode getting finished (watched) or the player stopping moves the marks and progress here.
    widget.session.watchedChanged.addListener(_reread);
    widget.session.progressChanged.addListener(_reread);
  }

  @override
  void dispose() {
    widget.session.watchedChanged.removeListener(_reread);
    widget.session.progressChanged.removeListener(_reread);
    super.dispose();
  }

  void _reread() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final session = widget.session;
    final show = widget.show;
    final resumes = session.resumes;
    int? season;
    return Scaffold(
      appBar: AppBar(title: Text(show.title)),
      body: ListView(
        children: [
          for (final e in show.episodes) ...[
            if (e.season != season) RowLabel(l10n.seasonN(season = e.season)),
            ListTile(
              key: Key('premiumize.episode.${e.file.id}'),
              leading: Text('E${e.episode}'),
              title: Text(e.file.name, maxLines: 2),
              subtitle: switch (resumes['premiumize:${e.file.id}']) {
                final r? => ResumeLine(
                  position: r.position,
                  duration: r.duration,
                ),
                null => Text(sizeLabel(e.file.size.toInt())),
              },
              trailing: session.watched.contains('premiumize:${e.file.id}')
                  ? const Icon(Icons.check_circle_outline)
                  : null,
              onTap: () async {
                await playCloudFile(
                  context,
                  session,
                  e.file,
                  '${show.title} S${e.season} E${e.episode}',
                );
                if (mounted) setState(() {});
              },
            ),
          ],
        ],
      ),
    );
  }
}
