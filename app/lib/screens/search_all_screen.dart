// Search everything (Home's Jump in, first): one field across the whole profile, grouped by kind: channels, what's
// on now and next in the guide, movies, series, episodes, people (TMDB, with a key), the Premiumize cloud (while
// linked) and the Mediathek's films. The catalogue and the guide answer per keystroke from the core (db.rs `search`, epg.rs programme search);
// TMDB, Premiumize and the Mediathek are network calls, so they wait for a pause in typing (400 ms) and at least 3 letters.
// Each result opens as it would in its section: an item its page or the player, a programme its sheet, a person
// their page, a cloud file the player.
//
// Debugging: a group that stays away while the section's own search finds it means its call failed (the error is
// swallowed per group so one slow source can't blank the page: print it in _load); older answers are dropped by the
// sequence number (_seq).

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/mediathek.dart';
import '../src/rust/api/premiumize.dart';
import '../theme.dart';
import 'browse_screen.dart' show PersonScreen, openItem;
import 'home_screen.dart' show RowLabel;
import 'item_tile.dart';
import 'mediathek_search.dart' show FilmTile, filmShow;
import 'mediathek_show.dart' show ShowTile, openShow;
import 'names.dart';
import 'programme_sheet.dart';
import 'premiumize_screen.dart' show playPremiumize;
import 'section_search.dart' show SearchFieldSuffix;

class SearchAllScreen extends StatefulWidget {
  const SearchAllScreen({super.key, required this.session, this.query = ''});
  final Session session;

  /// The text to start with (a phone's remote typed it).
  final String query;

  /// Results per kind (the page shows the best few of each; a section's own search lists all).
  static const perKind = 8;

  @override
  State<SearchAllScreen> createState() => _SearchAllScreenState();
}

class _SearchAllScreenState extends State<SearchAllScreen> {
  Session get session => widget.session;
  final _field = TextEditingController();
  int _seq = 0;
  Timer? _pause;
  bool _loadingLocal = false;
  bool _loadingRemote = false;
  bool get _loading => _loadingLocal || _loadingRemote;

  List<ItemInfo> _items = const [];
  List<ProgrammeHit> _programmes = const [];
  List<PersonInfo> _people = const [];
  List<PmEntry> _cloud = const [];
  List<MediathekFilm> _films = const [];
  List<MtShow> _shows = const [];

  @override
  void initState() {
    super.initState();
    // A paired phone's remote types here while the page is open (services/remote.dart "search").
    session.typeSearch = _typed;
    if (widget.query.isNotEmpty) {
      _field.value = TextEditingValue(
        text: widget.query,
        selection: TextSelection.collapsed(offset: widget.query.length),
      );
      _changed(widget.query, notify: false);
    }
  }

  void _typed(String q) {
    _field.value = TextEditingValue(
      text: q,
      selection: TextSelection.collapsed(offset: q.length),
    );
    _changed(q);
  }

  @override
  void dispose() {
    if (session.typeSearch == _typed) session.typeSearch = null;
    _pause?.cancel();
    _field.dispose();
    super.dispose();
  }

  void _changed(String q, {bool notify = true}) {
    final seq = ++_seq;
    _pause?.cancel();
    final trimmed = q.trim();
    void update(VoidCallback fn) => notify ? setState(fn) : fn();
    if (trimmed.isEmpty) {
      update(() {
        _loadingLocal = false;
        _loadingRemote = false;
        _items = const [];
        _programmes = const [];
        _people = const [];
        _cloud = const [];
        _films = const [];
        _shows = const [];
      });
      return;
    }
    final hasLib = session.library != null;
    final wantRemote = trimmed.length >= 3;
    update(() {
      _loadingLocal = hasLib;
      _loadingRemote = wantRemote;
      if (!wantRemote) {
        _people = const [];
        _cloud = const [];
        _films = const [];
        _shows = const [];
      }
    });
    if (hasLib) unawaited(_load(seq, q));
    // The network sources after a pause in typing.
    if (wantRemote) {
      _pause = Timer(
        const Duration(milliseconds: 400),
        () => unawaited(_remote(seq, q)),
      );
    }
  }

  /// The catalogue and the guide, at once.
  Future<void> _load(int seq, String q) async {
    final lib = session.library;
    if (lib == null) return;
    try {
      final results = await Future.wait([
        Future.sync(
              () => lib.search(
                seq: BigInt.from(seq),
                query: q,
                kinds: const [],
                limit: 200,
                offset: 0,
              ),
            )
            .then<List<ItemInfo>>((p) => p.hits)
            .catchError((Object _) => <ItemInfo>[]),
        for (final when in [ProgrammeWhen.live, ProgrammeWhen.upcoming])
          Future.sync(
            () => lib.searchProgrammes(query: q, limit: 5, when: when),
          ).catchError((Object _) => <ProgrammeHit>[]),
      ]);
      if (!mounted || seq != _seq) return; // a newer keystroke is on its way
      setState(() {
        _items = results[0] as List<ItemInfo>;
        _programmes = [
          ...results[1] as List<ProgrammeHit>,
          ...results[2] as List<ProgrammeHit>,
        ];
        _loadingLocal = false;
      });
    } catch (_) {
      if (mounted && seq == _seq) setState(() => _loadingLocal = false);
    }
  }

  /// TMDB's people, the Premiumize cloud and the Mediathek: 3 letters at least, each on its own (one failing keeps
  /// the others).
  Future<void> _remote(int seq, String q) async {
    final tmdb = await session.tmdbKeyRead();
    final pm = session.premiumizeToken;
    try {
      final results = await Future.wait([
        tmdb == null
            ? Future.value(const <PersonInfo>[])
            : Future.sync(() => tmdbPeople(tmdbKey: tmdb, query: q))
                  .catchError((Object _) => <PersonInfo>[]),
        pm == null
            ? Future.value(const <PmEntry>[])
            : Future.sync(() => pmSearch(token: pm, q: q))
                  .catchError((Object _) => <PmEntry>[]),
        Future.sync(
          () => mediathekSearch(
            query: q,
            offset: 0,
            size: SearchAllScreen.perKind,
          ),
        ).catchError((Object _) => <MediathekFilm>[]),
        Future.sync(() => mtSearch(query: q))
            .catchError((Object _) => <MtShow>[]),
      ]);
      if (!mounted || seq != _seq) return;
      setState(() {
        _people = results[0] as List<PersonInfo>;
        _cloud = [
          for (final e in results[1] as List<PmEntry>)
            if (e.playable) e,
        ];
        _films = results[2] as List<MediathekFilm>;
        _shows = (results[3] as List<MtShow>)
            .take(SearchAllScreen.perKind)
            .toList();
        _loadingRemote = false;
      });
    } catch (_) {
      if (mounted && seq == _seq) setState(() => _loadingRemote = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    List<ItemInfo> of(ItemKind k) =>
        _items.where((i) => i.kind == k).take(SearchAllScreen.perKind).toList();
    final groups = [
      (l10n.navLive, of(ItemKind.live)),
      (l10n.navMovies, of(ItemKind.movie)),
      (l10n.navSeries, of(ItemKind.series)),
      (l10n.searchEpisodes, of(ItemKind.episode)),
    ];
    final hasResults =
        _items.isNotEmpty ||
        _programmes.isNotEmpty ||
        _people.isNotEmpty ||
        _cloud.isNotEmpty ||
        _films.isNotEmpty ||
        _shows.isNotEmpty;
    // Wait until both local and debounced remote searches have settled before saying nothing was found.
    final empty = _field.text.trim().isNotEmpty && !hasResults && !_loading;
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          key: const Key('searchAll.field'),
          controller: _field,
          autofocus: true,
          textAlignVertical: TextAlignVertical.center,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: l10n.searchEverything,
            border: InputBorder.none,
            suffixIcon: SearchFieldSuffix(
              session: session,
              controller: _field,
              prompt: l10n.searchEverything,
              onChanged: _changed,
            ),
            suffixIconConstraints: const BoxConstraints(),
          ),
          onChanged: _changed,
        ),
      ),
      body: Column(
        children: [
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: empty
                ? EmptyState(
                    l10n.searchNoResults(_field.text.trim()),
                    icon: Icons.search_off,
                  )
                : ListView(
                    key: const Key('searchAll.results'),
                    children: [
                      for (final (label, items) in groups)
                        if (items.isNotEmpty) ...[
                          RowLabel(label),
                          for (final it in items)
                            ItemTile(
                              item: it,
                              subtitle: it.group.isEmpty ? null : it.group,
                              onTap: () => openItem(context, session, it),
                            ),
                        ],
                      if (_programmes.isNotEmpty) ...[
                        RowLabel(l10n.searchProgrammes),
                        for (final h in _programmes)
                          ListTile(
                            leading: const Icon(Icons.tv),
                            title: Text(
                              h.programme.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              '${h.item.label} · ${_time(h.programme.start)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onTap: () => showProgrammeSheet(
                              context,
                              session,
                              h.programme,
                              h.item,
                            ),
                          ),
                      ],
                      if (_people.isNotEmpty) ...[
                        RowLabel(l10n.searchPeople),
                        for (final p in _people)
                          ListTile(
                            key: Key('searchAll.person.${p.id}'),
                            leading: const Icon(Icons.person_outline),
                            title: Text(p.name),
                            subtitle: p.role.isEmpty ? null : Text(p.role),
                            onTap: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) =>
                                    PersonScreen(session: session, person: p),
                              ),
                            ),
                          ),
                      ],
                      if (_cloud.isNotEmpty) ...[
                        RowLabel(l10n.premiumize),
                        for (final e in _cloud)
                          ListTile(
                            leading: const Icon(Icons.cloud_outlined),
                            title: Text(e.name, maxLines: 2),
                            onTap: () => playPremiumize(
                              context,
                              session,
                              id: e.id,
                              name: e.name,
                              link: e.link,
                            ),
                          ),
                      ],
                      if (_films.isNotEmpty || _shows.isNotEmpty) ...[
                        RowLabel(l10n.mediathek),
                        for (final s in _shows)
                          ShowTile(session: session, show: s),
                        for (final f in _films)
                          FilmTile(
                            film: f,
                            onTap: () =>
                                openShow(context, session, filmShow(f)),
                          ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  // A programme's start as 24 h time ("20:15").
  String _time(int start) {
    final t = DateTime.fromMillisecondsSinceEpoch(start * 1000);
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }
}
