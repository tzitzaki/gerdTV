// The player's panel: everything that can be changed while something plays, in tabs beside the picture (below it on an
// upright phone). Not a sheet over the picture: a choice shows and sounds at once, and the panel stays open until it is
// closed (its X, the button that opened it, Esc or Back). One panel on every platform; on TV the D-pad walks it.
// Where the choices go: tracks to mpv (Session.player), the look of text subtitles and the sound to the profile's
// settings (player/track_prefs.dart, player_prefs.dart), the picture to the channel's, movie's or series' own.
// Debugging a tab that is missing: [PlayerPanel.tabs] decides (Apple's player has no picture or sound adjustments).

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../glass.dart';
import '../l10n/gen/app_localizations.dart';
import '../player/picture.dart';
import '../player/player_prefs.dart';
import '../player/sleep_timer.dart';
import '../player/track_prefs.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'buffer_picker.dart';
import 'item_tile.dart' show EpisodeTile;
import 'list_modes.dart' show SkeletonRow;
import 'track_prefs_settings.dart' show NightModeSwitch;
import 'track_sheet.dart';

enum PlayerTab { episodes, subtitles, audio, picture, more }

/// A one-tap entry at the top of the More tab (last channel, record, play on, …).
typedef PanelAction = ({
  Key key,
  IconData icon,
  String label,
  VoidCallback onTap,
});

/// Around buttons over the picture: the player's own Space and Enter (pause, channel list) would win over the focused
/// button.
const pressKeys = <ShortcutActivator, Intent>{
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
};

class PlayerPanel extends StatefulWidget {
  const PlayerPanel({
    super.key,
    required this.session,
    required this.item,
    required this.tab,
    required this.onTab,
    required this.onClose,
    required this.onLook,
    required this.onFind,
    required this.actions,
    required this.facts,
    required this.onFacts,
  });
  final Session session;

  /// What plays.
  final ItemInfo item;
  final PlayerTab tab;
  final ValueChanged<PlayerTab> onTab;
  final VoidCallback onClose;

  /// The subtitles' look changed (the player draws them).
  final VoidCallback onLook;

  /// Opens the online subtitle search; null without a key or where it doesn't apply.
  final VoidCallback? onFind;
  final List<PanelAction> actions;
  final bool facts;
  final ValueChanged<bool> onFacts;

  static List<PlayerTab> tabs(Session session, ItemInfo item) => [
    if (item.kind == ItemKind.episode) PlayerTab.episodes,
    PlayerTab.subtitles,
    PlayerTab.audio,
    PlayerTab.picture,
    PlayerTab.more,
  ];

  static String label(AppLocalizations l10n, PlayerTab t) => switch (t) {
    PlayerTab.episodes => l10n.playerEpisodes,
    PlayerTab.subtitles => l10n.playerSubtitles,
    PlayerTab.audio => l10n.playerAudio,
    PlayerTab.picture => l10n.playerPicture,
    PlayerTab.more => l10n.playerMore,
  };

  @override
  State<PlayerPanel> createState() => _PlayerPanelState();
}

class _PlayerPanelState extends State<PlayerPanel> {
  Session get session => widget.session;
  Library get lib => session.library!;

  /// Apple's player: no delays, filters or picture adjustments.
  bool get _mpv => !session.onAvPlayer.value;

  /// The tracks really playing (mpv says which one "auto" became).
  String _audio = '', _subtitle = '';
  StreamSubscription<Object?>? _tracks;

  @override
  void initState() {
    super.initState();
    _readTracks();
    // A stream that names its tracks late, or another item while the panel is open.
    _tracks = session.player.stream.tracks.listen((_) => _readTracks());
  }

  @override
  void dispose() {
    unawaited(_tracks?.cancel());
    super.dispose();
  }

  Future<void> _readTracks() async {
    final now = await session.playingTracks();
    if (mounted) {
      setState(() {
        _audio = now.audio;
        _subtitle = now.subtitle;
      });
    }
  }

  String _setting(String key) => lib.setting(key: key) ?? '';

  /// A subtitle look setting: stored for every title, drawn at once.
  void _look(String key, String value) {
    lib.setSetting(key: key, value: value);
    setState(() {});
    widget.onLook();
  }

  void _sound(String key, String value) {
    unawaited(session.setSound(key, value));
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tabs = PlayerPanel.tabs(session, widget.item);
    final tab = tabs.contains(widget.tab) ? widget.tab : PlayerTab.more;
    return Glass(
      key: const Key('player.sheet'),
      child: Shortcuts(
        shortcuts: pressKeys,
        child: FocusTraversalGroup(
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.all(Tokens.space),
                      child: Row(
                        children: [
                          for (final t in tabs)
                            Padding(
                              padding: const EdgeInsets.only(
                                right: Tokens.space,
                              ),
                              child: ChoiceChip(
                                key: Key('player.tab.${t.name}'),
                                showCheckmark: false,
                                // Opened with keys: the open tab has the focus, Down goes into it.
                                autofocus: t == tab,
                                label: Text(PlayerPanel.label(l10n, t)),
                                selected: t == tab,
                                onSelected: (_) => widget.onTab(t),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('player.sheet.close'),
                    tooltip: MaterialLocalizations.of(context)
                        .closeButtonTooltip,
                    icon: const Icon(Icons.close),
                    onPressed: widget.onClose,
                  ),
                ],
              ),
              const Divider(height: 1),
              Expanded(
                child: tab == PlayerTab.episodes
                    ? PlayerEpisodes(session: session, item: widget.item)
                    : SingleChildScrollView(
                        // A tab starts at its top, also after a long one was scrolled.
                        key: ValueKey(tab),
                        padding: const EdgeInsets.only(bottom: Tokens.space),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: switch (tab) {
                            PlayerTab.subtitles => _subtitles(l10n),
                            PlayerTab.audio => _audioTab(l10n),
                            PlayerTab.picture => _picture(l10n),
                            _ => _more(l10n),
                          },
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _heading(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(
      Tokens.space * 2,
      Tokens.space * 1.5,
      Tokens.space * 2,
      0,
    ),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );

  /// A name and its few choices as chips: the same for a finger, a mouse and a D-pad.
  Widget _chips<T>(
    String title,
    String id,
    Map<T, String> options,
    T value,
    ValueChanged<T> onChanged,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _heading(title),
      Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.space * 2,
          Tokens.space / 2,
          Tokens.space * 2,
          Tokens.space / 2,
        ),
        child: Wrap(
          spacing: Tokens.space,
          runSpacing: Tokens.space / 2,
          children: [
            for (final MapEntry(:key, value: label) in options.entries)
              ChoiceChip(
                key: Key('$id.${key is Enum ? key.name : key}'),
                showCheckmark: false,
                label: Text(label),
                selected: key == value,
                onSelected: (_) => onChanged(key),
              ),
          ],
        ),
      ),
    ],
  );

  Widget _delay(String id, String label, int ms, void Function(int) set) {
    final l10n = AppLocalizations.of(context);
    void by(int step) {
      set(ms + step);
      setState(() {});
    }

    return StepRow(
      id: 'delay.$id',
      label: label,
      value: '$ms ms',
      less: l10n.delayEarlier,
      more: l10n.delayLater,
      onLess: () => by(-50),
      onMore: () => by(50),
    );
  }

  List<Widget> _subtitles(AppLocalizations l10n) {
    final p = session.player;
    final tracks = p.state.tracks.subtitle;
    final real = realTracks(tracks, (s) => s.id);
    return [
      if (real.isEmpty) ListTile(title: Text(l10n.playerNoSubtitles)),
      SubtitleTrackList(
        tracks: tracks,
        current: _subtitle,
        onPick: (t) {
          p.setSubtitleTrack(t);
          // The second one moves up to be the first: not shown twice.
          if (t.id != 'no' && t.id == session.secondSubtitleId) {
            unawaited(session.setSecondSubtitle(null));
          }
          final l = t.id == 'no' ? subtitlesOff : t.language;
          // Remembered for the series of an episode (Session.rememberTrack).
          if (l != null && l.isNotEmpty) session.rememberTrack(subtitle: l);
          setState(() => _subtitle = t.id);
        },
      ),
      if (widget.onFind case final find?)
        ListTile(
          key: const Key('track.find'),
          leading: const Icon(Icons.search),
          title: Text(l10n.subtitlesFind),
          onTap: find,
        ),
      if (_mpv && real.length > 1) ...[
        _heading(l10n.playerSecondSubtitle),
        SubtitleTrackList(
          prefix: 'track.second',
          tracks: tracks,
          without: _subtitle,
          current: session.secondSubtitleId,
          onPick: (t) async {
            await session.setSecondSubtitle(t.id == 'no' ? null : t);
            if (mounted) setState(() {});
          },
        ),
      ],
      _heading(l10n.playerSubtitleLook),
      ChoiceStepRow(
        id: 'look.size',
        label: l10n.subtitleSize,
        choices: subtitleSizes,
        value: int.tryParse(_setting(settingSubtitleSize)) ?? 100,
        show: (v) => '$v %',
        onChanged: (v) => _look(settingSubtitleSize, '$v'),
      ),
      ChoiceStepRow(
        id: 'look.position',
        label: l10n.subtitlePosition,
        choices: subtitlePositions,
        value:
            int.tryParse(_setting(settingSubtitlePosition)) ??
            subtitlePositions.first,
        show: (v) => '$v %',
        onChanged: (v) => _look(settingSubtitlePosition, '$v'),
      ),
      _chips(
        l10n.subtitleFont,
        'look.font',
        subtitleFontNames(l10n),
        _setting(settingSubtitleFont),
        (v) => _look(settingSubtitleFont, v),
      ),
      _chips(
        l10n.subtitleOutline,
        'look.outline',
        subtitleOutlineNames(l10n),
        _setting(settingSubtitleOutline),
        (v) => _look(settingSubtitleOutline, v),
      ),
      _chips(
        l10n.subtitleColour,
        'look.colour',
        {'white': l10n.colourWhite, 'yellow': l10n.colourYellow},
        _setting(settingSubtitleColour) == 'yellow' ? 'yellow' : 'white',
        (v) => _look(settingSubtitleColour, v),
      ),
      SwitchListTile(
        key: const Key('look.background'),
        title: Text(l10n.subtitleBackground),
        value: _setting(settingSubtitleBackground) != '0',
        onChanged: (on) => _look(settingSubtitleBackground, on ? '1' : '0'),
      ),
      if (_mpv)
        _delay('subtitle', l10n.subtitleDelay, session.delays.subtitle, (ms) {
          session.delays.subtitle = ms;
          session.setDelay(subtitleMs: ms);
        }),
    ];
  }

  List<Widget> _audioTab(AppLocalizations l10n) {
    final p = session.player;
    return [
      AudioTrackList(
        tracks: p.state.tracks.audio,
        current: _audio,
        onPick: (t) {
          p.setAudioTrack(t);
          if (t.language case final l? when l.isNotEmpty) {
            session.rememberTrack(audio: l);
          }
          setState(() => _audio = t.id);
        },
      ),
      if (_mpv) ...[
        ChoiceStepRow(
          id: 'sound.boost',
          label: l10n.volumeBoost,
          choices: boostChoices,
          value: int.tryParse(_setting(settingVolumeBoost)) ?? 0,
          show: (v) => v == 0 ? l10n.playerSubtitlesOff : '+$v dB',
          onChanged: (v) => _sound(settingVolumeBoost, '$v'),
        ),
        SwitchListTile(
          key: const Key('sound.speech'),
          title: Text(l10n.clearSpeech),
          subtitle: Text(l10n.clearSpeechHint),
          value: _setting(settingClearSpeech) == '1',
          onChanged: (on) => _sound(settingClearSpeech, on ? '1' : ''),
        ),
        NightModeSwitch(
          key: const Key('sound.night'),
          value: _setting(settingNightMode) == '1',
          onChanged: (on) => _sound(settingNightMode, on ? '1' : '0'),
        ),
        _delay('audio', l10n.audioDelay, session.delays.audio, (ms) {
          session.delays.audio = ms;
          session.setDelay(audioMs: ms);
        }),
      ],
    ];
  }

  List<Widget> _picture(AppLocalizations l10n) {
    final a = session.pictureAdjust.value;
    Widget adjust(
      String id,
      String label,
      int value,
      PictureAdjust Function(int) to,
    ) {
      VoidCallback? step(int by) => (value + by).abs() > PictureAdjust.limit
          ? null
          : () {
              unawaited(session.setPictureAdjust(to(value + by)));
              setState(() {});
            };
      return StepRow(
        id: 'picture.$id',
        label: label,
        value: value > 0 ? '+$value' : '$value',
        onLess: step(-PictureAdjust.step),
        onMore: step(PictureAdjust.step),
      );
    }

    return [
      _chips(
        l10n.pictureFormat,
        'player.format',
        {
          PictureFormat.fit: l10n.pictureFit,
          PictureFormat.zoom: l10n.pictureZoom,
          PictureFormat.stretch: l10n.pictureStretch,
          PictureFormat.wide: '16:9',
          PictureFormat.classic: '4:3',
        },
        session.pictureFormat.value,
        (f) {
          session.setPictureFormat(f);
          setState(() {});
        },
      ),
      if (_mpv) ...[
        adjust(
          'brightness',
          l10n.pictureBrightness,
          a.brightness,
          (v) => PictureAdjust(v, a.contrast, a.saturation),
        ),
        adjust(
          'contrast',
          l10n.pictureContrast,
          a.contrast,
          (v) => PictureAdjust(a.brightness, v, a.saturation),
        ),
        adjust(
          'saturation',
          l10n.pictureSaturation,
          a.saturation,
          (v) => PictureAdjust(a.brightness, a.contrast, v),
        ),
        if (!a.isNone)
          ListTile(
            key: const Key('picture.reset'),
            leading: const Icon(Icons.restart_alt),
            title: Text(l10n.pictureReset),
            onTap: () {
              unawaited(session.setPictureAdjust(PictureAdjust.none));
              setState(() {});
            },
          ),
      ],
      Padding(
        padding: const EdgeInsets.all(Tokens.space * 2),
        child: Text(switch (widget.item.kind) {
          ItemKind.live => l10n.pictureForChannel,
          ItemKind.episode => l10n.pictureForSeries,
          _ => l10n.pictureForMovie,
        }, style: Theme.of(context).textTheme.bodySmall),
      ),
    ];
  }

  List<Widget> _more(AppLocalizations l10n) {
    final player = session.player;
    final sleep = session.sleepTimer;
    final key = widget.item.key;
    return [
      for (final a in widget.actions)
        ListTile(
          key: a.key,
          leading: Icon(a.icon),
          title: Text(a.label),
          onTap: a.onTap,
        ),
      // What the other tabs leave out for a movie in Apple's player.
      if (!_mpv && widget.item.kind != ItemKind.live)
        ListTile(
          key: const Key('player.inGerdtv'),
          leading: const Icon(Icons.tune),
          title: Text(l10n.playerInGerdtv),
          subtitle: Text(l10n.playerInGerdtvHint),
          onTap: () {
            unawaited(session.continueInMpv());
            widget.onClose();
          },
        ),
      // Movies and episodes only: a live channel can't run ahead of live.
      if (widget.item.kind != ItemKind.live)
        _chips(
          widget.item.kind == ItemKind.episode
              ? l10n.playbackSpeedSeries
              : l10n.playbackSpeed,
          'player.speed',
          {for (final r in speeds) r: speedLabel(r)},
          player.state.rate,
          (r) async {
            await session.setSpeed(r);
            if (mounted) setState(() {});
          },
        ),
      _heading(l10n.bufferThisChannel),
      BufferPicker(
        value: lib.bufferFor(key: key),
        onChanged: (c) async {
          await lib.setChannelBuffer(
            key: key,
            preset: c.preset,
            customSeconds: c.seconds,
          );
          session.applyBuffer(c.preset, c.seconds);
          if (mounted) setState(() {});
        },
      ),
      if (lib.hasChannelBuffer(key: key))
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.space * 2),
          // On the thumb's side (one-hand use).
          child: ButtonRow(
            children: [
              TextButton(
                key: const Key('buffer.default'),
                onPressed: () async {
                  await lib.setChannelBuffer(
                    key: key,
                    preset: null,
                    customSeconds: 0,
                  );
                  final d = lib.bufferFor(key: key);
                  session.applyBuffer(d.preset, d.seconds);
                  if (mounted) setState(() {});
                },
                child: Text(l10n.bufferUseDefault),
              ),
            ],
          ),
        ),
      _chips(
        sleep.at.value == null
            ? l10n.sleepTimer
            : '${l10n.sleepTimer} · ${l10n.sleepTimerLeft(sleep.at.value!.difference(DateTime.now()).inMinutes + 1)}',
        'player.sleep',
        {
          for (final m in SleepTimer.choices)
            m: m == 0 ? l10n.sleepTimerOff : l10n.sleepTimerMinutes(m),
        },
        sleep.minutes,
        (m) {
          sleep.set(m);
          setState(() {});
        },
      ),
      SwitchListTile(
        key: const Key('player.factsSwitch'),
        title: Text(l10n.streamFacts),
        value: widget.facts,
        onChanged: widget.onFacts,
      ),
    ];
  }
}

/// The subtitle fonts' and outlines' names, for the panel and Settings.
Map<String, String> subtitleFontNames(AppLocalizations l10n) => {
  '': l10n.subtitleFontStandard,
  'bold': l10n.subtitleFontBold,
  'serif': l10n.subtitleFontSerif,
  'mono': l10n.subtitleFontMono,
};
Map<String, String> subtitleOutlineNames(AppLocalizations l10n) => {
  '': l10n.subtitleOutlineNone,
  'thin': l10n.subtitleOutlineThin,
  'thick': l10n.subtitleOutlineThick,
};

/// The playing episode's series, the playing season first in view: a tap plays another one.
class PlayerEpisodes extends StatefulWidget {
  const PlayerEpisodes({super.key, required this.session, required this.item});
  final Session session;
  final ItemInfo item;

  @override
  State<PlayerEpisodes> createState() => _PlayerEpisodesState();
}

class _PlayerEpisodesState extends State<PlayerEpisodes> {
  List<EpisodeInfo>? _episodes;
  Object? _error;
  int? _season;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(PlayerEpisodes old) {
    super.didUpdateWidget(old);
    if (old.item.category != widget.item.category) {
      _episodes = _error = null;
      _season = null;
      _load();
    } else if (old.item.key != widget.item.key) {
      _season = null; // the next episode may open the next season
    }
  }

  Future<void> _load() async {
    final series = widget.item.category;
    try {
      final eps = await widget.session.library!.episodeGuide(
        seriesKey: series,
        tmdbKey: await widget.session.tmdbKeyRead(),
      );
      if (mounted && series == widget.item.category) {
        setState(() => _episodes = eps);
      }
    } catch (e) {
      if (mounted && series == widget.item.category) {
        setState(() => _error = e);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final eps = _episodes;
    if (_error != null) {
      return EmptyState(l10n.syncFailed('$_error'), icon: Icons.cloud_off);
    }
    if (eps == null) {
      return ListView(children: const [SkeletonRow(), SkeletonRow()]);
    }
    final seasons = {for (final e in eps) e.season}.toList();
    final season =
        _season ??
        eps.where((e) => e.item.key == widget.item.key).firstOrNull?.season ??
        seasons.firstOrNull;
    final shown = [
      for (final e in eps)
        if (e.season == season) e,
    ];
    return Column(
      children: [
        if (seasons.length > 1)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(Tokens.space),
            child: Row(
              children: [
                for (final n in seasons)
                  Padding(
                    padding: const EdgeInsets.only(right: Tokens.space),
                    child: ChoiceChip(
                      key: Key('player.season.$n'),
                      label: Text(l10n.seasonN(n)),
                      selected: n == season,
                      onSelected: (_) => setState(() => _season = n),
                    ),
                  ),
              ],
            ),
          ),
        Expanded(
          child: ListenableBuilder(
            listenable: widget.session.watchedChanged,
            builder: (context, _) => ListView(
              key: ValueKey(season),
              children: [
                for (final e in shown)
                  ListTileTheme.merge(
                    selectedColor: Theme.of(context).colorScheme.primary,
                    child: EpisodeTile(
                      episode: e,
                      selected: e.item.key == widget.item.key,
                      watched: widget.session.watched.contains(e.item.key),
                      onWatched: () => widget.session.toggleWatched(e.item),
                      onTap: () => widget.session.play(e.item),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
