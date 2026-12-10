// Mediathek (owner request, "like MediathekView"): the public broadcasters' films (ARD, ZDF, arte, 3sat, ORF, SRF …)
// from MediathekView's film list, searched through MediathekViewWeb (gerdtv_core::mediathek). Home's Jump in opens
// it; Search everything lists its matches too. A film plays straight from the broadcaster, like a cloud file.
// Debugging: an error line "Mediathek: …" is the service's own answer; nothing shows when the service is down.

import 'dart:async';

import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/mediathek.dart';
import '../theme.dart';
import 'list_modes.dart' show SkeletonRow;
import 'player_screen.dart';

/// Plays a film (here, and from Search everything): started here (the URL isn't the library's), then the player
/// shows the running stream.
Future<void> playFilm(
  BuildContext context,
  Session session,
  MediathekFilm f,
) async {
  final item = ItemInfo(
    key: 'mediathek:${f.id}',
    kind: ItemKind.movie,
    name: f.title,
    category: '',
    logo: '',
    archiveDays: 0,
    group: '',
  );
  unawaited(session.playUrl(item, f.url));
  await Navigator.of(context).push(PlayerScreen.route(session, item));
}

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

class MediathekScreen extends StatefulWidget {
  const MediathekScreen({super.key, required this.session});
  final Session session;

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
  State<MediathekScreen> createState() => _MediathekScreenState();
}

class _MediathekScreenState extends State<MediathekScreen> {
  final _field = TextEditingController();
  Timer? _pause;
  String? _channel;

  /// The films so far; null while the first page loads.
  List<MediathekFilm>? _films;
  String? _error;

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
      });
    }
    try {
      final page = await mediathekSearch(
        query: _field.text,
        channel: _channel,
        offset: before?.length ?? 0,
        size: MediathekScreen.page,
      );
      if (!mounted || seq != _seq) return;
      setState(() {
        _films = [...?before, ...page];
        _more = page.length == MediathekScreen.page;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final films = _films;
    final Widget body;
    if (_error != null && (films == null || films.isEmpty)) {
      body = EmptyState(
        l10n.syncFailed(_error!),
        icon: Icons.cloud_off,
        action: (l10n.retry, _load),
      );
    } else if (films == null) {
      body = ListView(
        children: [for (var i = 0; i < 6; i++) const SkeletonRow()],
      );
    } else if (films.isEmpty) {
      body = EmptyState(l10n.mediathekEmpty, icon: Icons.search_off);
    } else {
      body = ListView(
        key: const Key('mediathek.films'),
        children: [
          for (final f in films)
            FilmTile(
              film: f,
              onTap: () => playFilm(context, widget.session, f),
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
                  ...MediathekScreen.channels,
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
