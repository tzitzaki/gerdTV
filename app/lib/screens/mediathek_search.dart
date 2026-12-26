// The Mediathek's search: the catalogues of ARD, ZDF and arte (gerdtv_core::catalogue) and, below, every public
// broadcaster's films (also 3sat, ORF, SRF …) from MediathekView's list, searched through MediathekViewWeb
// (gerdtv_core::mediathek); without a text that list's newest. A search can stay as a row on the Mediathek's page.
// Search everything lists both kinds too. A film plays straight from the broadcaster, like a cloud file.
// Debugging: an error line "Mediathek: …" is the service's own answer; nothing shows when the service is down.

import 'dart:async';

import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/mediathek.dart';
import '../theme.dart';
import 'home_screen.dart' show RowLabel;
import 'list_modes.dart' show SkeletonRow;
import 'mediathek_show.dart';

/// A film of MediathekView's list as a title of the Mediathek: its page, resume, My list and downloads (mediathek_show).
MtShow filmShow(MediathekFilm f) => MtShow(
  key: 'mediathek:mvw:video:${f.id}',
  series: false,
  title: f.title,
  subtitle: f.topic == f.title ? '' : f.topic,
  description: f.description,
  channel: f.channel,
  image: '',
  poster: '',
  duration: f.duration,
  url: f.url,
  partOf: '',
);

/// A film's row: title, then broadcaster, programme, date and length, then the start of its description.
class FilmTile extends StatelessWidget {
  const FilmTile({super.key, required this.film, required this.onTap});
  final MediathekFilm film;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final locale = Localizations.localeOf(context).toString();
    final at = DateTime.fromMillisecondsSinceEpoch(film.timestamp * 1000);
    final facts = [
      film.channel,
      if (film.topic.isNotEmpty && film.topic != film.title) film.topic,
      DateFormat.yMMMd(locale).format(at),
      if (film.duration > 0) '${(film.duration / 60).round()} min',
    ].join(' · ');
    return ListTile(
      key: Key('mediathek.film.${film.id}'),
      leading: const Icon(Icons.live_tv_outlined),
      title: Text(film.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        film.description.isEmpty ? facts : '$facts\n${film.description}',
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
      ),
      isThreeLine: film.description.isNotEmpty,
      onTap: onTap,
    );
  }
}

class MediathekSearchScreen extends StatefulWidget {
  const MediathekSearchScreen({
    super.key,
    required this.session,
    this.query = '',
  });
  final Session session;

  /// Typed already (a saved search's row).
  final String query;

  /// The broadcasters offered as chips, as MediathekView names them (label, channel).
  static const channels = [
    ('ARD', 'ARD'),
    ('ZDF', 'ZDF'),
    ('arte', 'ARTE.DE'),
    ('3sat', '3Sat'),
    ('phoenix', 'PHOENIX'),
    ('KiKA', 'KiKA'),
    ('ORF', 'ORF'),
    ('SRF', 'SRF'),
  ];

  /// Films per page; More loads the next.
  static const page = 50;

  @override
  State<MediathekSearchScreen> createState() => _MediathekSearchScreenState();
}

class _MediathekSearchScreenState extends State<MediathekSearchScreen> {
  late final _field = TextEditingController(text: widget.query);
  Timer? _pause;
  String? _channel;

  /// The films so far; null while the first page loads.
  List<MediathekFilm>? _films;
  String? _error;

  /// The catalogues' matches; empty while they load and when none answers (the films below still show).
  List<MtShow> _shows = const [];

  /// More pages may follow (the last one came full).
  bool _more = false;

  /// Bumped per new search, so a slow answer to an older one is dropped.
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _pause?.cancel();
    _field.dispose();
    super.dispose();
  }

  /// The first page of a new search ([append]: the next page of this one).
  Future<void> _load({bool append = false}) async {
    final seq = append ? _seq : ++_seq;
    final before = append ? _films ?? const <MediathekFilm>[] : null;
    if (!append) {
      setState(() {
        _films = null;
        _error = null;
        _shows = const [];
      });
      unawaited(_loadShows(seq));
    }
    try {
      final page = await mediathekSearch(
        query: _field.text,
        channel: _channel,
        offset: before?.length ?? 0,
        size: MediathekSearchScreen.page,
      );
      if (!mounted || seq != _seq) return;
      setState(() {
        _films = [...?before, ...page];
        _more = page.length == MediathekSearchScreen.page;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() => _error = '$e');
    }
  }

  /// The catalogues know no single broadcaster's films: a chosen one searches only the list.
  Future<void> _loadShows(int seq) async {
    final query = _field.text.trim();
    if (query.length < 3 || _channel != null) return;
    try {
      final shows = await mtSearch(query: query);
      if (mounted && seq == _seq) setState(() => _shows = shows);
    } catch (e) {
      debugPrint('Mediathek search: $e');
    }
  }

  /// The search as a row on the Mediathek's page, or no longer.
  Future<void> _saveSearch(String query, bool on) async {
    await widget.session.library?.setFollowed(
      kind: FollowKind.search,
      name: query,
      on_: on,
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final films = _films;
    final query = _field.text.trim();
    final saved =
        query.isNotEmpty &&
        (widget.session.library?.follows(
              kind: FollowKind.search,
              name: query,
            ) ??
            false);
    final Widget body;
    if (_error != null && _shows.isEmpty && (films == null || films.isEmpty)) {
      body = EmptyState(
        l10n.syncFailed(_error!),
        icon: Icons.cloud_off,
        action: (l10n.retry, _load),
      );
    } else if (films == null && _shows.isEmpty && _error == null) {
      body = ListView(
        children: [for (var i = 0; i < 6; i++) const SkeletonRow()],
      );
    } else if ((films ?? const []).isEmpty && _shows.isEmpty) {
      body = EmptyState(l10n.mediathekEmpty, icon: Icons.search_off);
    } else {
      body = ListView(
        key: const Key('mediathek.films'),
        children: [
          for (final s in _shows) ShowTile(session: widget.session, show: s),
          if (_shows.isNotEmpty && (films ?? const []).isNotEmpty)
            RowLabel(l10n.mediathekFilms),
          for (final f in films ?? const <MediathekFilm>[])
            FilmTile(
              film: f,
              onTap: () => openShow(context, widget.session, filmShow(f)),
            ),
          if (_more)
            Padding(
              padding: const EdgeInsets.all(Tokens.space * 2),
              child: Center(
                child: FilledButton.tonal(
                  key: const Key('mediathek.more'),
                  onPressed: () => _load(append: true),
                  child: Text(l10n.mediathekMore),
                ),
              ),
            ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          key: const Key('mediathek.field'),
          controller: _field,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: l10n.mediathekSearch,
            border: InputBorder.none,
          ),
          // A pause in typing searches (each key would ask the service).
          onChanged: (_) {
            _pause?.cancel();
            _pause = Timer(const Duration(milliseconds: 400), _load);
          },
          onSubmitted: (_) {
            _pause?.cancel();
            _load();
          },
        ),
        actions: [
          if (query.isNotEmpty && widget.session.library != null)
            IconButton(
              key: const Key('mediathek.saveSearch'),
              tooltip: saved ? l10n.searchRowRemove : l10n.searchRowAdd,
              isSelected: saved,
              icon: const Icon(Icons.playlist_add),
              selectedIcon: const Icon(Icons.playlist_add_check),
              onPressed: () => _saveSearch(query, !saved),
            ),
        ],
      ),
      body: Column(
        children: [
          SizedBox(
            height: 56,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: Tokens.space),
              children: [
                for (final (label, channel) in [
                  (l10n.mediathekAll, null),
                  ...MediathekSearchScreen.channels,
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: Tokens.space),
                    child: ChoiceChip(
                      key: Key('mediathek.channel.${channel ?? 'all'}'),
                      label: Text(label),
                      selected: _channel == channel,
                      onSelected: (_) {
                        _channel = channel;
                        _load();
                      },
                    ),
                  ),
              ],
            ),
          ),
          Expanded(child: body),
        ],
      ),
    );
  }
}
