// The Android TV home screen (Play Next and gerdTV's row of recent channels; native side: TvHome.kt): sends what they
// should hold whenever playback stops or changes, a profile opens or groups are hidden, and opens what is picked there.
// An entry of another profile than the open one opens nothing: its keys mean something else here.
// On phones and tablets (Android, iOS) the same updates set the app icon's quick actions instead (a long press on the
// icon): the last channel, the first title of Continue watching and a favourite channel; they open the same way. On
// Android the home-screen widget (HomeWidget.kt) gets Continue watching and the favourite channels with now and next.

import 'dart:async';

import '../platform/menu_bar.dart' show systemL10n;
import '../platform/platform_bridge.dart';
import '../src/rust/api/library.dart';
import 'session.dart';
import '../screens/names.dart';

class TvHome {
  TvHome(this._session, {required this.onOpen}) {
    _session.nowPlaying.addListener(_update);
    // The quick actions offer a favourite channel.
    _session.favouritesChanged.addListener(_update);
    // A place saved after the stop, an episode finished or marked: the series' next one takes its place.
    _session.progressChanged.addListener(_update);
    _session.watchedChanged.addListener(_update);
    _session.addListener(_onSession);
    PlatformBridge.onOpenItem = _open;
  }

  final Session _session;
  final void Function(String itemKey) onOpen;
  ({String profile, String key})? _wanted;
  Library? _updatedFor;
  int _generation = -1;

  /// What started the app, if a home screen entry did.
  Future<void> init() async {
    final first = await PlatformBridge.takeOpenItem();
    if (first != null) _open(first.profile, first.key);
  }

  void _open(String profile, String key) {
    _wanted = (profile: profile, key: key);
    _openWanted();
  }

  /// Started from the home screen, the profile is still opening: then when it has.
  void _openWanted() {
    final w = _wanted;
    final open = _session.profile?.id;
    if (w == null || open == null || _session.library == null) return;
    _wanted = null;
    if (w.profile == open) onOpen(w.key);
  }

  void _onSession() {
    _openWanted();
    if (identical(_session.library, _updatedFor) &&
        _session.generation == _generation) {
      return;
    }
    _updatedFor = _session.library;
    _generation = _session.generation;
    _update();
  }

  Future<void> _update() async {
    final lib = _session.library;
    final profile = _session.profile?.id;
    if (lib == null || profile == null) return;
    if (!await PlatformBridge.isTv()) return _quickActions(lib, profile);
    final resume = await lib.continueWatching(
      kinds: [ItemKind.movie, ItemKind.episode],
      limit: 10,
    );
    final channels = await lib.recentChannels(limit: 10);
    if (!identical(lib, _session.library)) return;
    await PlatformBridge.updateTvHome(
      profile: profile,
      resume: [
        for (final r in resume)
          {
            ..._entry(r.item),
            'episode': r.item.kind == ItemKind.episode,
            'position': r.position,
            'duration': r.duration,
          },
      ],
      channels: [for (final c in channels) _entry(c)],
    );
  }

  /// The app icon's quick actions: up to three different items, each with what it is as the subtitle.
  Future<void> _quickActions(Library lib, String profile) async {
    final l10n = systemL10n();
    final recent = await lib.recentChannels(limit: 1);
    final resume = await lib.continueWatching(
      kinds: [ItemKind.movie, ItemKind.episode],
      limit: _widgetResume,
    );
    final favourites = await lib.favourites(
      kinds: [ItemKind.live],
      sort: 'provider',
    );
    final channels = favourites.take(_widgetChannels).toList();
    final guide = channels.isEmpty
        ? const <NowNext>[]
        : await lib.nowNext(keys: [for (final c in channels) c.key]);
    if (!identical(lib, _session.library)) return;
    final items = <String, Map<String, String>>{};
    void add(ItemInfo? i, String what) {
      if (i != null && !items.containsKey(i.key)) {
        items[i.key] = {'key': i.key, 'title': i.label, 'subtitle': what};
      }
    }

    add(recent.firstOrNull, l10n.quickLastChannel);
    add(resume.firstOrNull?.item, l10n.continueWatching);
    add(
      favourites.where((f) => !items.containsKey(f.key)).firstOrNull,
      l10n.homeFavouriteChannels,
    );
    await PlatformBridge.setQuickActions(
      profile: profile,
      items: items.values.toList(),
    );
    // The widget redraws every 30 min by itself: with now and next a channel's line stays right for a while.
    await PlatformBridge.setHomeWidget(
      profile: profile,
      rows: [
        for (final r in resume)
          {
            ..._entry(r.item),
            'subtitle': l10n.continueWatching,
            'programmes': const <Object>[],
          },
        for (final (i, c) in channels.indexed)
          {
            ..._entry(c),
            'subtitle': '',
            'programmes': [
              for (final p in [guide[i].now, guide[i].next])
                if (p != null)
                  {'title': p.title, 'start': p.start, 'stop': p.stop},
            ],
          },
      ],
    );
  }

  /// The widget's rows: two of Continue watching, then four favourite channels (HomeWidget.kt has six lines).
  static const _widgetResume = 2, _widgetChannels = 4;

  static Map<String, Object?> _entry(ItemInfo i) => {
    'key': i.key,
    'title': i.label,
    'art': i.logo,
  };
}
