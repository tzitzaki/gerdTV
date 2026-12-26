// What the session needs of a Mediathek title: how it looks as an item, where its video is and what follows it. The
// pages are in screens/mediathek_show.dart.

import '../src/rust/api/library.dart';
import '../src/rust/api/mediathek.dart';
import 'session.dart';

/// The title as an item. [wide]: with its 16:9 picture, else its poster where it has one. An episode's category is its
/// series' key, as with the provider's episodes ([hasNext]).
ItemInfo showItem(MtShow s, {bool wide = false}) => ItemInfo(
  key: s.key,
  kind: s.series ? ItemKind.series : ItemKind.movie,
  name: s.title,
  category: s.partOf,
  logo: wide || s.poster.isEmpty ? s.image : s.poster,
  archiveDays: 0,
  group: '',
);

/// Whether [item] is an episode, so another one may follow it: the provider's, or the Mediathek's.
bool hasNext(ItemInfo item) =>
    item.kind == ItemKind.episode ||
    (item.key.startsWith('mediathek:') && item.category.isNotEmpty);

typedef MtAddress = ({String url, String subtitles});

extension MediathekPlay on Session {
  /// A video's address, asked just before it plays; empty when its download plays instead.
  Future<MtAddress> mediathekAddress(MtShow show) async {
    if (show.url.isNotEmpty || downloads.isDone(show.key)) {
      return (url: show.url, subtitles: '');
    }
    final v = await mtVideo(key: show.key);
    return (url: v.url, subtitles: v.subtitles);
  }

  /// Plays what [episodeAfter] found; [finished] and [auto] as in [play].
  Future<void> playNext(
    UpNext next, {
    bool finished = false,
    bool auto = false,
  }) => switch (next.address) {
    null => play(next.item, finished: finished, auto: auto),
    final a => playUrl(
      next.item,
      a.url,
      subtitles: a.subtitles,
      finished: finished,
      auto: auto,
    ),
  };

  /// The episode after [item], ready to play, or null after the last one. A Mediathek episode's address is asked here,
  /// not after the countdown, so none is offered that does not play (only in Germany, only after 22:00).
  Future<UpNext?> episodeAfter(ItemInfo item) async {
    final lib = library;
    if (lib == null) return null;
    if (item.kind == ItemKind.episode) {
      final next = await lib.nextEpisode(key: item.key);
      return next == null ? null : (item: next, address: null);
    }
    final show = await lib.mtNext(key: item.key);
    return show == null
        ? null
        : (item: showItem(show), address: await mediathekAddress(show));
  }
}

/// A next episode; [address] only for the Mediathek's (the provider's come from the core).
typedef UpNext = ({ItemInfo item, MtAddress? address});
