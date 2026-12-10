// Discover (Home's Jump in, with a TMDB key): what TMDB says is trending this week or popular in a genre, films or
// series, beyond the catalogue. A poster the catalogue has carries a check and opens its page as anywhere else; any
// other opens a sheet with its plot and where it streams in the device's country (JustWatch via TMDB, credited).
// The lists come from the core (Library::discover), cached a day; the genre chips are TMDB's own genres.
//
// Debugging: an empty grid with a TMDB key means TMDB's answer failed (the FutureBuilder's error shows as the empty
// state's text); a title that should be in the catalogue but has no check means the title match failed
// (db::find_title: cleaned title and year).

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'browse_screen.dart'
    show WatchServices, deviceRegion, openItem, tmdbLanguage;
import 'list_modes.dart' show SkeletonRow;
import 'logo.dart';

class DiscoverScreen extends StatefulWidget {
  const DiscoverScreen({super.key, required this.session});
  final Session session;

  @override
  State<DiscoverScreen> createState() => _DiscoverScreenState();
}

class _DiscoverScreenState extends State<DiscoverScreen> {
  Session get session => widget.session;
  var _series = false;

  /// TMDB's genre id, or null for this week's trending.
  int? _genre;

  late final String _language = tmdbLanguage(context);
  final _genres = <bool, Future<List<TmdbGenre>>>{};

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final lib = session.library!;
    final key = session.tmdbKey ?? '';
    final genres = _genres.putIfAbsent(
      _series,
      () => lib
          .tmdbGenres(tmdbKey: key, series: _series, language: _language)
          .catchError((Object _) => <TmdbGenre>[]),
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.discover),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: Tokens.space * 2),
            child: SegmentedButton<bool>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(
                  value: false,
                  label: Text(
                    l10n.navMovies,
                    key: const Key('discover.movies'),
                  ),
                ),
                ButtonSegment(
                  value: true,
                  label: Text(
                    l10n.navSeries,
                    key: const Key('discover.series'),
                  ),
                ),
              ],
              selected: {_series},
              onSelectionChanged: (s) => setState(() {
                _series = s.first;
                _genre = null; // the kinds' genre ids differ
              }),
            ),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Trending first, then TMDB's genres of the kind.
          SizedBox(
            height: 56,
            child: FutureBuilder<List<TmdbGenre>>(
              future: genres,
              builder: (context, snap) => ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.space * 2,
                  vertical: Tokens.space,
                ),
                children: [
                  for (final (id, name) in [
                    (null, l10n.discoverTrending),
                    for (final g in snap.data ?? const <TmdbGenre>[])
                      (g.id, g.name),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: Tokens.space),
                      child: ChoiceChip(
                        key: Key('discover.genre.${id ?? 'trending'}'),
                        label: Text(name),
                        selected: _genre == id,
                        onSelected: (_) => setState(() => _genre = id),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Expanded(
            child: FutureBuilder<List<DiscoverTitle>>(
              key: ValueKey((_series, _genre)),
              future: lib.discover(
                tmdbKey: key,
                series: _series,
                genre: _genre,
                language: _language,
              ),
              builder: (context, snap) {
                if (snap.hasError) {
                  return EmptyState(
                    l10n.syncFailed('${snap.error}'),
                    icon: Icons.cloud_off,
                  );
                }
                final titles = snap.data;
                if (titles == null) {
                  return ListView(
                    children: [for (var i = 0; i < 6; i++) const SkeletonRow()],
                  );
                }
                if (titles.isEmpty) {
                  return EmptyState(l10n.discoverEmpty, icon: Icons.explore);
                }
                return GridView.extent(
                  key: const Key('discover.grid'),
                  maxCrossAxisExtent: 160,
                  childAspectRatio: 2 / 3.6,
                  padding: const EdgeInsets.all(Tokens.space * 2),
                  mainAxisSpacing: Tokens.space * 2,
                  crossAxisSpacing: Tokens.space * 2,
                  children: [for (final t in titles) _Poster(session, t)],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// A title of the list: its poster (a check in the corner when the catalogue has it) and its name and year.
class _Poster extends StatelessWidget {
  const _Poster(this.session, this.title);
  final Session session;
  final DiscoverTitle title;

  @override
  Widget build(BuildContext context) {
    final t = title;
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    return InkWell(
      key: Key('discover.${t.id}'),
      borderRadius: BorderRadius.circular(Tokens.radius),
      onTap: () => switch (t.item) {
        final item? => openItem(context, session, item),
        null => _sheet(context),
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 2 / 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(Tokens.radius),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Logo(url: t.poster, size: 160, icon: Icons.movie, fill: true),
                  if (t.item != null)
                    Positioned(
                      top: Tokens.space / 2,
                      right: Tokens.space / 2,
                      child: Tooltip(
                        message: l10n.discoverInCatalogue,
                        child: Icon(
                          Icons.check_circle,
                          key: const Key('discover.have'),
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: Tokens.space / 2),
          Text(
            t.year > 0 ? '${t.title} (${t.year})' : t.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: text.bodySmall,
          ),
        ],
      ),
    );
  }

  /// A title the catalogue doesn't have: its facts and where it streams (nothing without a device country).
  void _sheet(BuildContext context) {
    final t = title;
    final region = deviceRegion();
    final watch = region == null
        ? Future<WatchInfo?>.value()
        : session.library!
              .watchById(
                tmdbKey: session.tmdbKey ?? '',
                series: t.series,
                id: t.id,
                region: region,
              )
              .catchError((Object _) => null);
    showSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) {
        final l10n = AppLocalizations.of(sheet);
        final text = Theme.of(sheet).textTheme;
        return SafeArea(
          child: SingleChildScrollView(
            key: const Key('discover.sheet'),
            padding: const EdgeInsets.only(bottom: Tokens.space * 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  title: Text(t.title, style: text.titleMedium),
                  subtitle: Text(
                    [
                      if (t.year > 0) '${t.year}',
                      if (t.rating case final r?) '★ ${r.toStringAsFixed(1)}',
                      l10n.discoverNotHere,
                    ].join(' · '),
                  ),
                ),
                if (t.plot.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.space * 2,
                    ),
                    child: Text(t.plot),
                  ),
                FutureBuilder<WatchInfo?>(
                  future: watch,
                  builder: (context, snap) => switch (snap.data) {
                    final w? => WatchServices(watch: w),
                    null => const SizedBox.shrink(),
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
