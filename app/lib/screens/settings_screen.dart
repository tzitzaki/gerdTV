// Settings, in seven categories (owner decision): Streaming (the provider, Premiumize, Your data), TV guide, Services
// (TMDB, OpenSubtitles, Trakt, Simkl), Devices (Devices & sync's parts, web player), Playback (with Stream health),
// Appearance, About (with Updates) (docs/SPEC.md, "Settings"). Inside a category each subcategory is a card, one
// open at a time (_SettingsCard).
// Wide windows (desktop, TV) show the categories on the left and the chosen one on the right; phones show the
// categories as a list that opens a page. A search field on top filters every entry of every category as you type
// (settings_model.dart) and shows the matches grouped by category.
// Debugging: entries are rebuilt from scratch on every session notification (_categories), so a setting that shows a
// stale value usually means its widget read the value once in initState instead of in build.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey;
import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../glass.dart';
import '../platform/engine.dart';
import '../player/frame_rate.dart';
import '../player/picture.dart';
import '../player/track_prefs.dart'
    show
        settingAudioLanguage,
        settingSubtitleLanguage,
        subtitlesOff,
        trackLanguages;
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/playback.dart';
import '../src/rust/api/simple.dart';
import '../theme.dart';
import 'app_logo.dart';
import 'buffer_picker.dart';
import 'details_screen.dart' show hoursMinutes;
import 'downloads_screen.dart';
import 'guide_settings.dart';
import 'keyboard_help.dart';
import 'list_modes.dart';
import 'logo.dart';
import 'names.dart' show Pill;
import 'player_settings.dart';
import 'player_screen.dart' show bufferReadoutSetting, playerGesturesSetting;
import 'premiumize_screen.dart';
import 'recordings_screen.dart';
import 'subtitles_settings.dart';
import '../services/recordings.dart' show canRecord;
import 'track_prefs_settings.dart';
import 'track_settings.dart';
import '../services/tracking.dart';
import 'settings_model.dart';
import 'devices_screen.dart';
import 'web_player_screen.dart';
import 'setup_screen.dart';
import 'licences_screen.dart';
import 'update_hint.dart';
import 'update_settings.dart';
import 'save_text_field.dart';
import 'search_field.dart';
import 'user_data_settings.dart';
import 'your_year.dart';

/// What the provider says about the account, as the last sync stored it (gerdtv-core, SETTING_ACCOUNT_*): when it ends
/// and how many streams it plays at once. Empty before the first sync and for M3U, which tells neither.
String accountLine(
  AppLocalizations l10n, {
  required String? expires,
  required String? limit,
}) {
  final ends = int.tryParse(expires ?? '');
  final streams = int.tryParse(limit ?? '');
  return [
    if (ends != null)
      l10n.accountExpires(
        DateFormat.yMMMd(l10n.localeName)
            .format(DateTime.fromMillisecondsSinceEpoch(ends * 1000)),
      )
    else if (streams != null)
      l10n.accountNoExpiry,
    if (streams != null) l10n.accountStreams(streams),
  ].join(' · ');
}

/// TMDB's required notice (its API terms, "Attribution"), word for word: not translated.
const tmdbNotice =
    'This application uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB.';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.session, this.focus});
  final Session session;

  /// The settings search field's focus (the shell's Ctrl/Cmd+F and `/`).
  final FocusNode? focus;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _query = TextEditingController();
  String?
  _selected; // wide layout: the category shown on the right (null: the first)

  Session get session => widget.session;

  /// What the entries and the closed cards' states read.
  late final _changes = Listenable.merge([session, session.tracking]);

  /// TV: each category tile's node (Left from the content returns to the shown one), the search field's node (Left
  /// from search results returns there), and the content's root (OK or Right enters it at its first control).
  final _tiles = <String, FocusNode>{};
  final _content = FocusNode(skipTraversal: true, canRequestFocus: false);
  late final FocusNode _searchFocus = widget.focus ?? FocusNode();

  @override
  void dispose() {
    _query.dispose();
    for (final n in _tiles.values) {
      n.dispose();
    }
    _content.dispose();
    if (widget.focus == null) _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _confirmRemove(BuildContext context) async {
    final l10n = AppLocalizations.of(context);
    // The one modal the design allows: confirming a destructive action.
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(l10n.settingsRemoveConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.remove),
          ),
        ],
      ),
    );
    if (ok == true) await session.removeProfile();
  }

  /// The setup form: a new provider profile, or [edit]'s provider pre-filled (a new login replaces the old one only
  /// once it works).
  void _openSetup(BuildContext context, {ProfileInfo? edit}) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => SetupScreen(session: session, edit: edit),
        ),
      );

  /// The provider card's ⋮: what's needed now and then, not every day (owner decision). Keys stay the old tiles'
  /// (`settings.profileEdit`, `settings.profileAdd`, `settings.sync`, `settings.remove`).
  Widget _providerMenu(BuildContext context, AppLocalizations l10n) {
    PopupMenuItem<VoidCallback> item(
      String key,
      IconData icon,
      String text,
      VoidCallback action, {
      bool enabled = true,
    }) => PopupMenuItem(
      key: Key(key),
      value: action,
      enabled: enabled,
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(icon),
        title: Text(text),
      ),
    );
    return PopupMenuButton<VoidCallback>(
      key: const Key('settings.providerMenu'),
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        if (session.profile != null && session.hasProvider)
          item(
            'settings.profileEdit',
            Icons.edit_outlined,
            l10n.profileEdit,
            () => _openSetup(context, edit: session.profile),
          ),
        item(
          'settings.profileAdd',
          Icons.add,
          l10n.profileAdd,
          () => _openSetup(context),
        ),
        if (session.hasProvider)
          item(
            'settings.sync',
            Icons.sync,
            l10n.settingsSyncNow,
            session.sync,
            enabled: !session.syncing,
          ),
        item(
          'settings.remove',
          Icons.logout,
          l10n.settingsRemove,
          () => _confirmRemove(context),
        ),
      ],
    );
  }

  /// Every category with its entries. Profile settings (playback, guide, lists) need an open library; a category
  /// left without entries is dropped.
  List<SettingsCategory> _categories(AppLocalizations l10n) {
    final lib = session.library;
    final last = session.lastSync;
    // Account's subcategories: the provider (its name, else "Provider"), then each linked service.
    final provider = session.profile?.name.isNotEmpty == true
        ? session.profile!.name
        : l10n.settingsProvider;
    final all = [
      // Streaming: the services that play (the IPTV provider of the open profile, Premiumize), and the profile's
      // data. Rare provider actions (edit, add, update now, remove) sit in the provider card's ⋮ menu (owner
      // decision: only what's used often shows); the User-Agent is part of the edit form.
      SettingsCategory(
        id: 'streaming',
        icon: Icons.live_tv_outlined,
        title: l10n.settingsStreaming,
        entries: [
          SettingsEntry(
            id: 'profile',
            section: provider,
            title: session.profile?.name ?? '',
            // The menu's actions are found by their words too (they have no entry of their own).
            keywords: [
              l10n.settingsKeywordsAccount,
              l10n.settingsKeywordsUserAgent,
              l10n.settingsKeywordsRemove,
              l10n.profileEdit,
              l10n.profileAdd,
              l10n.settingsSyncNow,
              l10n.settingsRemove,
            ].join(' '),
            actions: (context) => _providerMenu(context, l10n),
            state: () {
              if (session.syncing) return l10n.syncing;
              if (session.syncError != null) return null;
              final s = session.lastSync;
              return s == null
                  ? null
                  : l10n.settingsLastSync(s.entries, s.categories);
            },
            build: (_) {
              // The card's title is the provider's name: the tile only says how it's doing.
              final lines = [
                session.syncing
                    ? l10n.syncing
                    : session.syncError != null
                    ? l10n.syncFailed(session.syncError!)
                    : last == null
                    ? ''
                    : l10n.settingsLastSync(last.entries, last.categories),
                if (lib != null)
                  accountLine(
                    l10n,
                    expires: lib.setting(key: 'account_expires'),
                    limit: lib.setting(key: 'account_limit'),
                  ),
              ].where((s) => s.isNotEmpty).toList();
              if (lines.isEmpty) return const SizedBox.shrink();
              return ListTile(
                leading: const Icon(Icons.account_circle_outlined),
                title: Text(lines.first),
                subtitle: lines.length > 1
                    ? Text(lines.skip(1).join('\n'))
                    : null,
              );
            },
          ),
          // Profiles: switch to another provider account and whether this one opens without asking. Without a
          // provider, adding one is the point, so it shows here instead of only in the menu.
          SettingsEntry(
            id: 'profiles',
            section: provider,
            title: l10n.profiles,
            keywords: l10n.settingsKeywordsProfiles,
            build: (context) => StatefulBuilder(
              builder: (context, setState) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!session.hasProvider)
                    ListTile(
                      key: const Key('settings.profileEdit'),
                      leading: const Icon(Icons.add),
                      title: Text(l10n.profileAddProvider),
                      onTap: () => _openSetup(context, edit: session.profile),
                    ),
                  for (final p in session.profiles)
                    if (p.id != session.profile?.id)
                      ListTile(
                        key: Key('settings.profile.${p.id}'),
                        leading: const Icon(Icons.swap_horiz),
                        title: Text(l10n.profileSwitch(p.name)),
                        onTap: () => session.openProfile(p),
                      ),
                  if (session.profiles.length > 1 && session.profile != null)
                    SwitchListTile(
                      key: const Key('settings.profileAlways'),
                      title: Text(l10n.profileAlways),
                      value: session.opensAlways(session.profile!),
                      onChanged: (on) => setState(() {
                        setAppSetting(
                          dir: session.appDir!,
                          key: Session.settingAlwaysProfile,
                          value: on ? session.profile!.id : '',
                        );
                      }),
                    ),
                ],
              ),
            ),
          ),
          if (lib != null)
            SettingsEntry(
              id: 'premiumize',
              section: l10n.premiumize,
              title: l10n.premiumize,
              keywords: l10n.settingsKeywordsPremiumize,
              state: () => session.premiumizeToken?.isNotEmpty == true
                  ? l10n.settingsStateReady
                  : null,
              build: (_) => PremiumizeSettings(session: session),
            ),
          // Your data: export and import the profile's user data (one JSON file).
          if (lib != null)
            SettingsEntry(
              id: 'userData',
              section: l10n.settingsYourData,
              title: l10n.userDataExport,
              keywords: l10n.settingsKeywordsData,
              build: (_) => UserDataSettings(session: session),
            ),
        ],
      ),
      SettingsCategory(
        id: 'guide',
        icon: Icons.calendar_view_week,
        title: l10n.settingsGuide,
        entries: [
          if (lib != null) ...[
            SettingsEntry(
              id: 'guideSources',
              section: l10n.settingsGuideSources,
              title: l10n.settingsGuideSources,
              keywords: l10n.settingsKeywordsGuideSources,
              build: (_) => GuideSources(session: session),
            ),
            SettingsEntry(
              id: 'guideOffset',
              section: l10n.guideOffset,
              title: l10n.guideOffset,
              keywords: l10n.settingsKeywordsOffset,
              state: () {
                final h =
                    int.tryParse(lib.setting(key: settingGuideOffset) ?? '') ??
                    0;
                return h == 0
                    ? null
                    : l10n.guideOffsetHours(h > 0 ? '+$h' : '$h');
              },
              build: (_) => GuideOffset(session: session),
            ),
            SettingsEntry(
              id: 'guideQualityTags',
              section: l10n.settingsGuide,
              title: l10n.guideQualityTags,
              keywords: 'HD FHD 4K UHD HEVC',
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.guideQualityTags'),
                  title: Text(l10n.guideQualityTags),
                  subtitle: Text(l10n.guideQualityTagsHint),
                  value: session.qualityTags,
                  onChanged: (on) {
                    lib.setSetting(
                      key: Session.settingQualityTags,
                      value: on ? '1' : '0',
                    );
                    setState(() {});
                  },
                ),
              ),
            ),
            SettingsEntry(
              id: 'guideRefresh',
              section: l10n.settingsGuideSources,
              title: l10n.guideRefresh,
              build: (_) => GuideRefresh(session: session),
            ),
            SettingsEntry(
              id: 'guideUnmatched',
              section: l10n.guideUnmatched,
              title: l10n.guideUnmatched,
              keywords: l10n.settingsKeywordsUnmatched,
              build: (_) => GuideUnmatched(session: session),
            ),
          ],
        ],
      ),
      // Services that support playback: metadata, subtitles, watch tracking (each its own card).
      SettingsCategory(
        id: 'services',
        icon: Icons.extension_outlined,
        title: l10n.settingsServices,
        entries: [
          SettingsEntry(
            id: 'tmdb',
            section: 'TMDB',
            title: l10n.tmdbKey,
            keywords: l10n.settingsKeywordsTmdb,
            state: () => session.tmdbKey?.isNotEmpty == true
                ? l10n.settingsStateReady
                : null,
            build: (_) => Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.space * 2,
                vertical: Tokens.space,
              ),
              child: SaveTextField(
                id: 'settings.tmdbKey',
                saved: session.tmdbKey ?? '',
                obscureText: true,
                decoration: InputDecoration(
                  labelText: l10n.tmdbKey,
                  helperText: l10n.tmdbKeyHint,
                  helperMaxLines: 4,
                ),
                onSave: (v) async {
                  await session.setTmdbKey(v);
                  return null;
                },
              ),
            ),
          ),
          // The Sport page's big European leagues (OpenLigaDB's German ones need no token).
          SettingsEntry(
            id: 'footballData',
            section: 'football-data.org',
            title: l10n.footballDataToken,
            keywords: l10n.settingsKeywordsFootballData,
            state: () => session.footballDataToken?.isNotEmpty == true
                ? l10n.settingsStateReady
                : null,
            build: (_) => Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.space * 2,
                vertical: Tokens.space,
              ),
              child: SaveTextField(
                id: 'settings.footballData',
                saved: session.footballDataToken ?? '',
                obscureText: true,
                decoration: InputDecoration(
                  labelText: l10n.footballDataToken,
                  helperText: l10n.footballDataTokenHint,
                  helperMaxLines: 4,
                ),
                onSave: (v) async {
                  await session.setFootballDataToken(v);
                  return null;
                },
              ),
            ),
          ),
          // Teams, leagues and free words followed on the Sport page (Home's "Your matches" row uses the same list).
          if (lib != null)
            SettingsEntry(
              id: 'sportFollowing',
              section: l10n.sport,
              title: l10n.sportFollowing,
              keywords: l10n.settingsKeywordsFollowing,
              build: (_) => SportFollowing(
                library: lib,
                onChanged: () => session.followedChanged.value++,
              ),
            ),
          SettingsEntry(
            id: 'opensubtitles',
            section: 'OpenSubtitles',
            title: l10n.subtitlesKey,
            keywords: l10n.settingsKeywordsSubtitles,
            state: () => session.subtitlesKey?.isNotEmpty == true
                ? l10n.settingsStateReady
                : null,
            build: (_) => SubtitlesSettings(session: session),
          ),
          // Skip recap, Skip intro and the next episode at the credits (player/intro.dart). IntroDB's licence (ODbL)
          // asks for the credit in the hint.
          if (lib != null)
            SettingsEntry(
              id: 'skipTimes',
              section: 'TheIntroDB, IntroDB',
              title: l10n.skipTimes,
              keywords: l10n.settingsKeywordsSkipTimes,
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.skipTimes'),
                  title: Text(l10n.skipTimes),
                  subtitle: Text(l10n.skipTimesHint),
                  value: lib.setting(key: Session.settingSkipTimes) != '0',
                  onChanged: (on) {
                    lib.setSetting(
                      key: Session.settingSkipTimes,
                      value: on ? '1' : '0',
                    );
                    setState(() {});
                  },
                ),
              ),
            ),
          if (lib != null)
            for (final t in trackServices)
              SettingsEntry(
                id: t.id,
                section: t.label,
                title: t.label,
                keywords: l10n.settingsKeywordsTracking,
                state: () =>
                    session.tracking.linked(t) ? l10n.settingsStateReady : null,
                build: (_) => TrackSettings(session: session, service: t),
              ),
        ],
      ),
      // Everything between gerdTV installs: pairing and sync, the web player, and on macOS the menu bar mode.
      SettingsCategory(
        id: 'devices',
        icon: Icons.devices_outlined,
        title: l10n.settingsDevices,
        entries: [
          // Devices & sync, one card per part (devices_screen.dart): the host, this device's code, devices nearby,
          // the paired ones (also without a provider: getting one is the point then).
          for (final (part, title) in [
            (DevicesPart.host, l10n.devicesHost),
            (DevicesPart.code, l10n.devicesShowCode),
            (DevicesPart.nearby, l10n.devicesNearby),
            (DevicesPart.paired, l10n.devicesPaired),
          ])
            SettingsEntry(
              id: 'devices.${part.name}',
              title: title,
              keywords: l10n.settingsKeywordsDevices,
              section: title,
              build: (_) => DevicesPanel(session: session, part: part),
            ),
          // Web player: with a paired gerdTV host, login links for browsers and the open web sessions. Without one
          // the card still shows, saying what's needed (it used to be hidden: hard to find); the Host card has the steps.
          if (!session.devices.peers.value.any((p) => p.web.isNotEmpty))
            SettingsEntry(
              id: 'web',
              title: l10n.webTitle,
              keywords: l10n.settingsKeywordsWeb,
              section: l10n.webTitle,
              build: (context) => ListTile(
                key: const Key('settings.web.none'),
                leading: const Icon(Icons.public),
                title: Text(l10n.webNoHost),
              ),
            ),
          for (final host in session.devices.peers.value.where(
            (p) => p.web.isNotEmpty,
          ))
            SettingsEntry(
              id: 'web.${host.device.id}',
              title: l10n.webTitle,
              keywords: l10n.settingsKeywordsWeb,
              section: l10n.webTitle,
              build: (_) => WebPlayerPanel(
                key: Key('settings.web.${host.device.id}'),
                session: session,
                host: host,
              ),
            ),
          // The Mac's menu bar mode; on Linux the same setting is the tray.
          if (defaultTargetPlatform
              case TargetPlatform.macOS || TargetPlatform.linux)
            SettingsEntry(
              id: 'menuBar',
              title: _menuBarTitle(l10n),
              keywords: _menuBarHint(l10n),
              section: _menuBarTitle(l10n),
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.menuBar'),
                  title: Text(_menuBarTitle(l10n)),
                  subtitle: Text(_menuBarHint(l10n)),
                  value: widget.session.menuBar,
                  onChanged: (on) async {
                    await widget.session.setMenuBar(on);
                    setState(() {});
                  },
                ),
              ),
            ),
        ],
      ),
      SettingsCategory(
        id: 'playback',
        icon: Icons.play_circle_outline,
        title: l10n.settingsPlayback,
        entries: [
          if (lib != null) ..._playbackEntries(l10n, lib),
          if (PlayerSettings.offered(context))
            SettingsEntry(
              id: 'player',
              section: l10n.settingsPlayer,
              title: PlayerSettings.hasLivePlayer
                  ? l10n.livePlayer
                  : ownLibmpv() != null
                  ? l10n.playerEngine
                  : l10n.tvPicture,
              keywords:
                  '${l10n.settingsKeywordsEngine} ${l10n.settingsKeywordsLivePlayer}',
              build: (_) => PlayerSettings(session: session),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'playerControls',
              section: l10n.settingsPlayer,
              title: l10n.playerControlsTime,
              keywords: l10n.settingsKeywordsControls,
              build: (_) => PlayerControlsSettings(library: lib),
            ),
          // Touch screens only: desktop and TV have no swipes (defaultTargetPlatform so widget tests can stand in for
          // touch and desktop platforms alike).
          if (lib != null &&
              (defaultTargetPlatform == TargetPlatform.iOS ||
                  defaultTargetPlatform == TargetPlatform.android) &&
              !TvScope.of(context))
            SettingsEntry(
              id: 'gestures',
              section: l10n.settingsPlayer,
              title: l10n.playerGestures,
              keywords: l10n.settingsKeywordsGestures,
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.gestures'),
                  title: Text(l10n.playerGestures),
                  subtitle: Text(l10n.playerGesturesHint),
                  value: lib.setting(key: playerGesturesSetting) != 'off',
                  onChanged: (on) {
                    lib.setSetting(
                      key: playerGesturesSetting,
                      value: on ? 'on' : 'off',
                    );
                    setState(() {});
                  },
                ),
              ),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'startLastChannel',
              section: l10n.settingsPlayer,
              title: l10n.startLastChannel,
              keywords: l10n.lastChannel,
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.startLastChannel'),
                  title: Text(l10n.startLastChannel),
                  subtitle: Text(l10n.startLastChannelHint),
                  value:
                      lib.setting(key: Session.settingStartLastChannel) == '1',
                  onChanged: (on) {
                    lib.setSetting(
                      key: Session.settingStartLastChannel,
                      value: on ? '1' : '0',
                    );
                    setState(() {});
                  },
                ),
              ),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'autoplayNext',
              section: l10n.settingsPlayer,
              title: l10n.autoplayNext,
              keywords: l10n.settingsKeywordsAutoplayNext,
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.autoplayNext'),
                  title: Text(l10n.autoplayNext),
                  subtitle: Text(l10n.autoplayNextHint),
                  value: lib.setting(key: Session.settingAutoplayNext) != '0',
                  onChanged: (on) {
                    lib.setSetting(
                      key: Session.settingAutoplayNext,
                      value: on ? '1' : '0',
                    );
                    setState(() {});
                  },
                ),
              ),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'stillWatching',
              section: l10n.settingsPlayer,
              title: l10n.stillWatching,
              keywords: l10n.settingsKeywordsStillWatching,
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.stillWatching'),
                  title: Text(l10n.stillWatching),
                  subtitle: Text(l10n.stillWatchingHint),
                  value: lib.setting(key: Session.settingStillWatching) != '0',
                  onChanged: (on) {
                    lib.setSetting(
                      key: Session.settingStillWatching,
                      value: on ? '1' : '0',
                    );
                    if (!on) {
                      session.stillWatching.cancel();
                    } else if (session.nowPlaying.value != null) {
                      session.stillWatching.start();
                    }
                    setState(() {});
                  },
                ),
              ),
            ),
          // Android TV only (phones report no display modes).
          if (lib != null &&
              defaultTargetPlatform == TargetPlatform.android &&
              TvScope.of(context))
            SettingsEntry(
              id: 'matchFrameRate',
              section: l10n.settingsPlayer,
              title: l10n.matchFrameRate,
              keywords: l10n.settingsKeywordsFrameRate,
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.matchFrameRate'),
                  title: Text(l10n.matchFrameRate),
                  subtitle: Text(l10n.matchFrameRateHint),
                  value: lib.setting(key: settingMatchFrameRate) == '1',
                  onChanged: (on) {
                    lib.setSetting(
                      key: settingMatchFrameRate,
                      value: on ? '1' : '0',
                    );
                    setState(() {});
                  },
                ),
              ),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'deinterlace',
              section: l10n.settingsPlayer,
              title: l10n.deinterlace,
              keywords: l10n.settingsKeywordsDeinterlace,
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.deinterlace'),
                  title: Text(l10n.deinterlace),
                  subtitle: Text(l10n.deinterlaceHint),
                  value: lib.setting(key: settingDeinterlace) == '1',
                  onChanged: (on) {
                    lib.setSetting(
                      key: settingDeinterlace,
                      value: on ? '1' : '0',
                    );
                    setState(() {});
                  },
                ),
              ),
            ),
          if (lib != null && canRecord)
            SettingsEntry(
              id: 'recordingsFolder',
              section: l10n.recordings,
              title: l10n.recordingsFolder,
              keywords: l10n.settingsKeywordsRecordings,
              build: (_) => RecordingsFolderSetting(session: session),
            ),
          // Downloads: the folder where there is a choice (desktop), mobile data where there is some.
          if (lib != null && isDesktop)
            SettingsEntry(
              id: 'downloadsFolder',
              section: l10n.downloads,
              title: l10n.downloadsFolder,
              keywords: l10n.settingsKeywordsDownloads,
              build: (_) => DownloadsFolderSetting(session: session),
            ),
          if (lib != null && !isDesktop && !TvScope.of(context))
            SettingsEntry(
              id: 'downloadsWifi',
              section: l10n.downloads,
              title: l10n.downloadsWifiOnly,
              keywords: l10n.settingsKeywordsDownloads,
              build: (_) => DownloadsMobileSetting(session: session),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'tracks',
              section: l10n.playerTracks,
              title: l10n.playerTracks,
              keywords: l10n.settingsKeywordsTracks,
              state: () {
                final audio =
                    trackLanguages[lib.setting(key: settingAudioLanguage)] ??
                    l10n.trackAutomatic;
                final subKey = lib.setting(key: settingSubtitleLanguage);
                final sub = subKey == subtitlesOff
                    ? l10n.playerSubtitlesOff
                    : trackLanguages[subKey] ?? l10n.trackAutomatic;
                return audio == sub ? audio : '$audio · $sub';
              },
              build: (_) => TrackPrefsSettings(library: lib),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'bufferReadout',
              section: l10n.settingsBuffer,
              title: l10n.bufferReadoutShow,
              keywords: l10n.settingsKeywordsBuffer,
              build: (_) => StatefulBuilder(
                builder: (context, setState) => SwitchListTile(
                  key: const Key('settings.bufferReadout'),
                  title: Text(l10n.bufferReadoutShow),
                  subtitle: Text(l10n.bufferReadoutShowHint),
                  value: lib.setting(key: bufferReadoutSetting) == 'on',
                  onChanged: (on) {
                    lib.setSetting(
                      key: bufferReadoutSetting,
                      value: on ? 'on' : 'off',
                    );
                    setState(() {});
                  },
                ),
              ),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'week',
              section: l10n.yourWeek,
              title: l10n.yourWeek,
              keywords: l10n.settingsKeywordsWeek,
              build: (_) =>
                  YourWeek(library: lib, onForgot: session.forgotWatched),
            ),
          SettingsEntry(
            id: 'health',
            section: l10n.settingsHealth,
            title: l10n.settingsHealth,
            keywords: l10n.settingsKeywordsHealth,
            build: (_) => _HealthList(library: lib),
          ),
        ],
      ),
      SettingsCategory(
        id: 'appearance',
        icon: Icons.palette_outlined,
        title: l10n.settingsAppearance,
        entries: [
          SettingsEntry(
            id: 'theme',
            section: l10n.settingsTheme,
            title: l10n.settingsTheme,
            keywords: l10n.settingsKeywordsTheme,
            state: () => switch (session.theme.value.mode) {
              ThemeMode.system => l10n.themeSystem,
              ThemeMode.dark => l10n.themeDark,
              ThemeMode.light => l10n.themeLight,
            },
            build: (_) => _ThemeSettings(session: session),
          ),
          // Shown wherever the hand matters ([Reach.handheld]), a phone held sideways too.
          if (Reach.handheld(context))
            SettingsEntry(
              id: 'oneHand',
              section: l10n.oneHand,
              title: l10n.oneHand,
              keywords: l10n.settingsKeywordsOneHand,
              build: (_) => _OneHandSettings(session: session),
            ),
          SettingsEntry(
            id: 'overlay',
            section:
                l10n.settingsTheme, // the banner's look belongs with the theme
            title: l10n.settingsOverlay,
            keywords: l10n.settingsKeywordsOverlay,
            build: (_) => _OverlaySettings(session: session),
          ),
          SettingsEntry(
            id: 'logo',
            section: l10n.settingsLogo,
            title: l10n.settingsLogo,
            keywords: l10n.settingsKeywordsLogo,
            state: () => _logoName(l10n, session.logo),
            build: (_) => _LogoPicker(session: session),
          ),
          if (lib != null)
            SettingsEntry(
              id: 'lists',
              section: l10n.settingsLists,
              title: l10n.settingsLists,
              keywords: l10n.settingsKeywordsLists,
              build: (_) => _ListSettings(session: session),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'hidden',
              section: l10n.settingsLists,
              title: l10n.hiddenGroups,
              keywords: l10n.settingsKeywordsHidden,
              build: (context) => ListTile(
                key: const Key('settings.hidden'),
                title: Text(l10n.hiddenGroups),
                subtitle: Text(l10n.hiddenGroupsHint),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => HiddenGroupsScreen(session: session),
                  ),
                ),
              ),
            ),
          if (lib != null)
            SettingsEntry(
              id: 'countries',
              section: l10n.settingsLists,
              title: l10n.contentCountries,
              keywords: l10n.settingsKeywordsCountries,
              build: (context) => ListTile(
                key: const Key('settings.countries'),
                title: Text(l10n.contentCountries),
                subtitle: Text(l10n.contentCountriesHint),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ContentCountriesScreen(session: session),
                  ),
                ),
              ),
            ),
        ],
      ),
      SettingsCategory(
        id: 'about',
        icon: Icons.info_outline,
        title: l10n.settingsAbout,
        entries: [
          SettingsEntry(
            id: 'version',
            section: l10n.appTitle,
            title: l10n.aboutVersion(coreVersion()),
            build: (_) => ListTile(
              leading: AppLogoMark(logo: session.logo, size: 32),
              title: Text(l10n.aboutVersion(coreVersion())),
            ),
          ),
          SettingsEntry(
            id: 'updates',
            section: l10n.settingsUpdates,
            title: l10n.updateCheck,
            keywords: l10n.settingsKeywordsUpdates,
            state: coreVersion, // a newer one is on top of Settings already
            build: (_) => UpdateSettings(session: session),
          ),
          // TMDB's terms: its logo, less prominent than gerdTV's, and its notice word for word.
          SettingsEntry(
            id: 'tmdbAttribution',
            section: l10n.appTitle,
            title: 'TMDB',
            keywords: l10n.settingsKeywordsTmdb,
            build: (_) => ListTile(
              key: const Key('settings.tmdbAttribution'),
              title: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Image.asset('assets/tmdb/tmdb.png', height: 14),
              ),
              subtitle: const Text(tmdbNotice),
            ),
          ),
          if (isDesktop)
            SettingsEntry(
              id: 'keyboardHelp',
              section: l10n.appTitle,
              title: l10n.keyboardHelp,
              keywords: l10n.settingsKeywordsKeyboard,
              build: (context) => ListTile(
                key: const Key('settings.keyboardHelp'),
                leading: const Icon(Icons.keyboard_outlined),
                title: Text(l10n.keyboardHelp),
                onTap: () => showKeyboardHelp(context),
              ),
            ),
          SettingsEntry(
            id: 'diagnostics',
            section: l10n.appTitle,
            title: l10n.aboutDiagnostics,
            keywords: l10n.settingsKeywordsDiagnostics,
            build: (context) => ListTile(
              key: const Key('settings.diagnostics'),
              leading: const Icon(Icons.bug_report_outlined),
              title: Text(l10n.aboutDiagnostics),
              subtitle: Text(l10n.aboutDiagnosticsHint),
              onTap: () => saveDiagnostics(context),
            ),
          ),
          SettingsEntry(
            id: 'licences',
            section: l10n.appTitle,
            title: l10n.settingsLicences,
            keywords: l10n.settingsKeywordsLicences,
            build: (context) => ListTile(
              leading: const Icon(Icons.description_outlined),
              title: Text(l10n.settingsLicences),
              // gerdTV's own page (licences_screen.dart): every licence's full text, grouped, walkable by remote.
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const LicencesScreen()),
              ),
            ),
          ),
        ],
      ),
    ];
    return [
      for (final c in all)
        if (c.entries.isNotEmpty) c,
    ];
  }

  /// Settings → Playback: the profile's buffer preset, adaptive mode, and the timeshift window (pause/rewind live).
  /// Stored as profile settings (user data); a channel's own buffer (set in the player) wins over the preset.
  /// Each entry rebuilds itself after a change (StatefulBuilder): the session doesn't notify for settings.
  List<SettingsEntry> _playbackEntries(AppLocalizations l10n, Library lib) => [
    SettingsEntry(
      id: 'buffer',
      section: l10n.settingsBuffer,
      title: l10n.settingsBuffer,
      keywords: l10n.settingsKeywordsBuffer,
      state: () => presetLabel(
        l10n,
        parseBuffer(key: lib.setting(key: settingBuffer) ?? 'balanced'),
      ),
      build: (_) => StatefulBuilder(
        builder: (context, setState) {
          final preset = parseBuffer(
            key: lib.setting(key: settingBuffer) ?? 'balanced',
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // The card's title says "Buffer": only the hint here, as plain text in a ListTile subtitle's look. A
              // ListTile with only a subtitle kept an empty title line above it (the gap under the card's title).
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.space * 2,
                  vertical: Tokens.space,
                ),
                child: Text(
                  l10n.bufferHint,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              BufferPicker(
                title: l10n.settingsBuffer,
                value: preset,
                onChanged: (c) => setState(() {
                  lib.setSetting(
                    key: settingBuffer,
                    value: bufferKey(
                      preset: c.preset,
                      customSeconds: c.seconds,
                    ),
                  );
                }),
              ),
            ],
          );
        },
      ),
    ),
    SettingsEntry(
      id: 'adaptive',
      section: l10n.settingsBuffer,
      title: l10n.adaptiveBuffer,
      keywords: l10n.settingsKeywordsAdaptive,
      build: (_) => StatefulBuilder(
        builder: (context, setState) => SwitchListTile(
          key: const Key('settings.adaptive'),
          title: Text(l10n.adaptiveBuffer),
          subtitle: Text(l10n.adaptiveHint),
          value: lib.setting(key: settingAdaptive) == '1',
          onChanged: (on) => setState(
            () => lib.setSetting(key: settingAdaptive, value: on ? '1' : '0'),
          ),
        ),
      ),
    ),
    SettingsEntry(
      id: 'timeshift',
      section: l10n.settingsBuffer,
      title: l10n.timeshift,
      keywords: l10n.settingsKeywordsTimeshift,
      build: (_) => StatefulBuilder(
        builder: (context, setState) {
          final shift =
              int.tryParse(lib.setting(key: settingTimeshift) ?? '') ??
              defaultTimeshiftSeconds(desktop: isDesktop);
          final value = [0, 1800, 3600, 7200].contains(shift) ? shift : 3600;
          final options = [
            (0, l10n.timeshiftOff, ''),
            for (final m in [30, 60, 120])
              (m * 60, l10n.timeshiftMinutes(m), ''),
          ];
          void pick(int? v) => setState(
            () => lib.setSetting(key: settingTimeshift, value: '${v ?? 0}'),
          );
          return TvChoice<int>(
            title: l10n.timeshift,
            value: value,
            options: options,
            onChanged: pick,
            child: ListTile(
              title: Text(l10n.timeshift),
              trailing: DropdownButton<int>(
                key: const Key('settings.timeshift'),
                value: value,
                items: [
                  for (final (v, label, _) in options)
                    DropdownMenuItem(value: v, child: Text(label)),
                ],
                onChanged: pick,
              ),
            ),
          );
        },
      ),
    ),
    SettingsEntry(
      id: 'filmCache',
      section: l10n.settingsBuffer,
      title: l10n.filmCache,
      keywords: l10n.settingsKeywordsBuffer,
      build: (_) => FilmCacheSetting(session: session),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final search = SearchRow(
      field: SearchField(
        fieldKey: const Key('settings.search'),
        session: session,
        controller: _query,
        focus: _searchFocus,
        hint: l10n.settingsSearchHint,
        onChanged: (_) => setState(() {}),
      ),
    );
    // The focused row (remote or keyboard) gets a ring in the rows' text colour, as the guide and the player's list.
    return FocusFrame(
      colour: Theme.of(context).colorScheme.onSurface,
      child: ListenableBuilder(
        listenable: _changes,
        builder: (context, _) {
          final categories = _categories(l10n);
          final searching = _query.text.trim().isNotEmpty;
          final matches = filterSettings(categories, _query.text);
          return Builder(
            builder: (context) {
              // The window's width, like the shell's rail/bar switch: beside the rail Settings gets less than 720 px.
              if (MediaQuery.sizeOf(context).width >= Tokens.wideLayout) {
                // Master-detail: categories left, the selected one (or the search results) right.
                final shown = searching ? matches : categories;
                final selected = categories.firstWhere(
                  (x) => x.id == _selected,
                  orElse: () => categories.first,
                );
                // TV (owner decision): moving over the tiles shows each category, OK or Right enters it at its
                // first control, Left from its content comes back to its tile. Sliders and text fields take their
                // own Left first, so only a Left nothing used gets here.
                final tv = TvScope.of(context);
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 260,
                      child: Column(
                        children: [
                          search,
                          Expanded(
                            child: TvPaneList(
                              onRight: () => enterPane(_content),
                              child: ListView(
                                children: [
                                  if (!searching) UpdateTile(session: session),
                                  for (final cat in shown)
                                    _categoryTile(
                                      cat,
                                      selected:
                                          !searching && cat.id == selected.id,
                                      focusNode: tv
                                          ? _tiles.putIfAbsent(
                                              cat.id,
                                              FocusNode.new,
                                            )
                                          : null,
                                      onFocus: tv && !searching
                                          ? () => setState(
                                              () => _selected = cat.id,
                                            )
                                          : null,
                                      onTap: () {
                                        if (tv && searching) {
                                          // On TV keep the search query and jump straight to this category's results.
                                          enterPane(
                                            _content,
                                            prefer: (n) =>
                                                keyedAncestor(
                                                  n,
                                                  'settings.result.',
                                                ) ==
                                                'settings.result.${cat.id}',
                                          );
                                          return;
                                        }
                                        setState(() {
                                          _query.clear();
                                          _selected = cat.id;
                                        });
                                        if (tv) enterPane(_content);
                                      },
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(
                      child: TvPane(
                        focusNode: _content,
                        back: () =>
                            searching ? _searchFocus : _tiles[selected.id],
                        child: searching
                            ? _results(context, l10n, matches)
                            : _CategoryContent(
                                key: ValueKey(selected.id),
                                category: selected,
                              ),
                      ),
                    ),
                  ],
                );
              }
              // Phone: the categories (or the search results) in one list; a category opens its own page.
              return Column(
                children: searchAndBody(
                  context,
                  search: search,
                  body: searching
                      ? _results(context, l10n, matches)
                      : ListView(
                          children: [
                            UpdateTile(session: session),
                            for (final cat in categories)
                              _categoryTile(
                                cat,
                                selected: false,
                                trailing: const Icon(Icons.chevron_right),
                                onTap: () => _openCategory(context, cat.id),
                              ),
                          ],
                        ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _categoryTile(
    SettingsCategory cat, {
    required bool selected,
    Widget? trailing,
    FocusNode? focusNode,
    VoidCallback? onFocus,
    required VoidCallback onTap,
  }) => ListTile(
    key: Key('settings.cat.${cat.id}'),
    leading: Icon(cat.icon),
    title: Text(cat.title),
    trailing: trailing,
    selected: selected,
    focusNode: focusNode,
    onFocusChange: onFocus == null
        ? null
        : (on) {
            if (on) onFocus();
          },
    onTap: onTap,
  );

  /// Phone: a category's page. It rebuilds its entries from the session, so it stays live like the wide layout.
  void _openCategory(BuildContext context, String id) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => ListenableBuilder(
          listenable: _changes,
          builder: (context, _) {
            final l10n = AppLocalizations.of(context);
            final cats = _categories(l10n).where((c) => c.id == id);
            return Scaffold(
              appBar: AppBar(title: Text(cats.firstOrNull?.title ?? '')),
              body: cats.isEmpty
                  ? const SizedBox.shrink() // the account was removed meanwhile
                  : _CategoryContent(category: cats.first, header: false),
            );
          },
        ),
      ),
    );
  }

  /// The search results: matching entries under their category's label, every card open (nothing to fold while
  /// searching), or a line saying nothing matched.
  Widget _results(
    BuildContext context,
    AppLocalizations l10n,
    List<SettingsCategory> matches,
  ) {
    if (matches.isEmpty) {
      return ListView(
        key: const Key('settings.content'),
        children: [ListTile(title: Text(l10n.settingsNoMatch))],
      );
    }
    // SingleChildScrollView builds every matching category so OK on a category tile on TV can focus its results
    // even when they sit below the fold (revealFocus then scrolls them into view).
    return SingleChildScrollView(
      key: const Key('settings.content'),
      padding: const EdgeInsets.only(bottom: Tokens.space * 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final cat in matches)
            KeyedSubtree(
              key: Key('settings.result.${cat.id}'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SectionLabel(cat.title),
                  ..._cards(context, cat.entries, allOpen: true),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// A category's entries: those without a section as they are, the others as one card per section, placed where the
/// section first appears. [open]: the open card's section; [allOpen]: the search's view, nothing folds.
List<Widget> _cards(
  BuildContext context,
  List<SettingsEntry> entries, {
  String? open,
  bool allOpen = false,
  ValueChanged<String>? onToggle,
}) {
  final bySection = <String, List<SettingsEntry>>{};
  for (final e in entries) {
    if (e.section != null) bySection.putIfAbsent(e.section!, () => []).add(e);
  }
  Widget entry(SettingsEntry e) =>
      KeyedSubtree(key: Key('settings.entry.${e.id}'), child: e.build(context));
  String? sectionState(List<SettingsEntry> items) {
    for (final x in items) {
      final v = x.state?.call();
      if (v != null && v.isNotEmpty) return v;
    }
    return null;
  }

  return [
    for (final e in entries)
      if (e.section == null)
        entry(e)
      else if (identical(bySection[e.section]!.first, e))
        _SettingsCard(
          title: e.section!,
          open: allOpen || e.section == open,
          onToggle: allOpen ? null : () => onToggle?.call(e.section!),
          state: allOpen || e.section == open
              ? null
              : sectionState(bySection[e.section]!),
          actions: bySection[e.section]!
              .map((x) => x.actions)
              .nonNulls
              .firstOrNull
              ?.call(context),
          children: [for (final x in bySection[e.section]!) entry(x)],
        ),
  ];
}

/// One subcategory as a card: a header (its title, the section's actions, the fold arrow) and its entries. One card
/// is open at a time (owner decision), so the open one stands out: a raised surface and the title in the accent.
/// The header is one focusable tap target (Enter/OK folds it), so a remote walks card by card.
/// Debugging a card that doesn't open in a test: its header's key is `settings.section.<title>`.
class _SettingsCard extends StatelessWidget {
  const _SettingsCard({
    required this.title,
    required this.open,
    required this.onToggle,
    required this.actions,
    this.state,
    required this.children,
  });
  final String title;
  final bool open;
  final VoidCallback? onToggle; // null: always open (search results)
  final Widget? actions;
  final String? state; // shown only while closed; null when open or allOpen
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final motion = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : Tokens.motion;
    // Compact (owner decision): 4 px between cards, a 40 px header.
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.space,
        Tokens.space / 4,
        Tokens.space,
        Tokens.space / 4,
      ),
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        color: open ? GlassLook.from(context).raisedCard : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Right on the header goes to its actions (the provider's menu). They lie inside the header's width, so
            // directional focus, which looks only beyond its right edge, never found them on a remote. Only while
            // the header itself has the focus (its node is this Focus's child; the actions' nodes sit deeper).
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: (node, e) {
                if (actions == null ||
                    e is! KeyDownEvent ||
                    e.logicalKey != LogicalKeyboardKey.arrowRight) {
                  return KeyEventResult.ignored;
                }
                final header = node.children
                    .where((c) => c.hasPrimaryFocus)
                    .firstOrNull;
                final first = header?.traversalDescendants.firstOrNull;
                if (first == null) return KeyEventResult.ignored;
                first.requestFocus();
                return KeyEventResult.handled;
              },
              child: InkWell(
                key: Key('settings.section.$title'),
                onTap: onToggle,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.space * 2,
                    Tokens.space / 2,
                    Tokens.space,
                    Tokens.space / 2,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: open ? scheme.primary : null,
                          ),
                        ),
                      ),
                      if (state case final text? when text.isNotEmpty)
                        Flexible(
                          // Align fills the Flexible's width so actions and the fold arrow stay flush right,
                          // with the state right-aligned beside them instead of pulling the arrow mid-row.
                          child: Align(
                            alignment: AlignmentDirectional.centerEnd,
                            heightFactor: 1,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: Tokens.space,
                              ),
                              child: Text(
                                text,
                                key: Key('settings.state.$title'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ?actions,
                      // Keeps the header's height when there's no arrow (search results).
                      SizedBox(
                        height: 32,
                        width: onToggle == null ? 0 : 32,
                        child: onToggle == null
                            ? null
                            : AnimatedRotation(
                                turns: open ? 0.5 : 0,
                                duration: motion,
                                child: const Icon(Icons.expand_more),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            AnimatedSize(
              duration: motion,
              alignment: Alignment.topCenter,
              child: open
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: children,
                    )
                  : const SizedBox(width: double.infinity),
            ),
          ],
        ),
      ),
    );
  }
}

/// One category's entries, scrollable (key `settings.content`, which the integration tests scroll). The first card
/// starts open; opening another closes it, tapping the open one closes it too.
class _CategoryContent extends StatefulWidget {
  const _CategoryContent({
    super.key,
    required this.category,
    this.header = true,
  });
  final SettingsCategory category;
  final bool header; // the phone page has the title in its app bar

  @override
  State<_CategoryContent> createState() => _CategoryContentState();
}

class _CategoryContentState extends State<_CategoryContent> {
  String? _open; // the open card's section; null: the first one; '': none

  @override
  Widget build(BuildContext context) {
    final entries = widget.category.entries;
    final open = _open ?? entries.map((e) => e.section).nonNulls.firstOrNull;
    return ListView(
      key: const Key('settings.content'),
      padding: const EdgeInsets.only(bottom: Tokens.space * 2),
      children: [
        if (widget.header)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.space * 2,
              Tokens.space * 2,
              Tokens.space * 2,
              Tokens.space,
            ),
            child: Text(
              widget.category.title,
              style: Theme.of(context).textTheme.titleLarge,
            ),
          )
        else
          const SizedBox(height: Tokens.space / 2),
        ..._cards(
          context,
          entries,
          open: open,
          // TV: every card open, its header no stop on the way (one row per setting, TvChoice); folding is for
          // pointers and touch.
          allOpen: TvScope.of(context),
          onToggle: (s) => setState(() => _open = s == open ? '' : s),
        ),
      ],
    );
  }
}

/// Settings → Playback → Your week (also Home's Your week page): how long something played on each of the last 7
/// days (bars, today last), and the channels and titles watched most, counted on this device while the picture moves
/// (Session._tickWatch), not synced. Each one's ⋮ removes it from history (watch time, Continue watching, recents).
class YourWeek extends StatefulWidget {
  const YourWeek({super.key, required this.library, this.onForgot});
  final Library library;

  /// After a removal from history: Continue watching elsewhere reloads (Session.favouritesChanged, as an import does).
  final VoidCallback? onForgot;

  /// The tallest bar (the week's longest day).
  static const barHeight = WatchBars.defaultBarHeight;

  @override
  State<YourWeek> createState() => _YourWeekState();
}

class _YourWeekState extends State<YourWeek> {
  static const barHeight = YourWeek.barHeight;
  late Future<WatchWeek> _week = _load();

  Future<WatchWeek> _load() =>
      widget.library.watchWeek(today: localDay(DateTime.now()));

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final text = Theme.of(context).textTheme;
    final today = DateTime.now();
    Widget yearButton() => Padding(
      padding: const EdgeInsets.only(top: Tokens.space),
      child: OutlinedButton.icon(
        key: const Key('week.year'),
        icon: const Icon(Icons.calendar_month_outlined),
        label: Text(l10n.yourYear),
        onPressed: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => YourYear(library: widget.library),
          ),
        ),
      ),
    );
    Widget watched(WatchedChannel c) => ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: Logo.item(c.item, size: 32),
      title: Text(c.item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(hoursMinutes(c.secs)),
          PopupMenuButton<void>(
            key: Key('week.menu.${c.item.key}'),
            itemBuilder: (_) => [
              PopupMenuItem(
                key: Key('week.forget.${c.item.key}'),
                onTap: () async {
                  final forgot = widget
                      .onForgot; // told even when Settings is left meanwhile
                  await widget.library.forgetWatched(key: c.item.key);
                  forgot?.call();
                  if (!mounted) return;
                  setState(() {
                    _week = _load();
                  });
                },
                child: Text(l10n.weekForget),
              ),
            ],
          ),
        ],
      ),
    );
    return FutureBuilder<WatchWeek>(
      future: _week,
      builder: (context, snap) {
        final week = snap.data;
        // The bridge's 64-bit list holds BigInts on the web build: plain ints here.
        final days = week == null
            ? const <int>[]
            : [for (final d in week.days) d.toInt()];
        final total = days.fold<int>(0, (a, d) => a + d);
        if (week == null || total < 60) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(title: Text(l10n.weekEmpty)),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.space * 2,
                ),
                child: yearButton(),
              ),
            ],
          );
        }
        return Padding(
          key: const Key('settings.week'),
          padding: const EdgeInsets.all(Tokens.space * 2),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.weekTotal(hoursMinutes(total)),
                style: text.titleMedium,
              ),
              const SizedBox(height: Tokens.space * 2),
              WatchBars(
                values: days,
                labels: [
                  for (var i = 0; i < days.length; i++)
                    DateFormat.E(locale).format(
                      // Calendar days, not 24 h steps (a summer time change would skip one).
                      DateTime(today.year, today.month, today.day - 6 + i),
                    ),
                ],
                keyPrefix: 'settings.week.bar',
                highlight: 6,
                barHeight: barHeight,
              ),
              for (final c in week.channels) watched(c),
              if (week.titles.isNotEmpty) ...[
                const SizedBox(height: Tokens.space),
                Text(l10n.weekTitles, style: text.titleSmall),
                for (final c in week.titles) watched(c),
              ],
              Text(l10n.weekLocal, style: text.bodySmall),
              yearButton(),
            ],
          ),
        );
      },
    );
  }
}

/// Settings → Playback → Stream health: the last 50 recoveries the watchdog made or gave up on.
class _HealthList extends StatelessWidget {
  const _HealthList({required this.library});
  final Library? library;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return FutureBuilder<List<HealthInfo>>(
      future: library?.health(limit: 50),
      builder: (context, snap) {
        final rows = snap.data ?? const [];
        if (rows.isEmpty) {
          return ListTile(title: Text(l10n.healthEmpty));
        }
        return Column(
          children: [
            for (final h in rows)
              ListTile(
                dense: true,
                leading: Icon(
                  h.recovered
                      ? Icons.check_circle_outline
                      : Icons.error_outline,
                ),
                title: Text(
                  h.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '${DateTime.fromMillisecondsSinceEpoch(h.at * 1000).toLocal().toString().substring(0, 16)} · ${h.trigger} · '
                  '${h.recovered ? l10n.healthRecovered(h.attempts, h.secs) : l10n.healthFailed(h.attempts)}',
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Settings → Appearance → Theme (owner decision): light, dark or the system's; the accent from [Tokens.accents];
/// the sections' colour preset (SectionPreset); neutral or accent-tinted surfaces; pure black for OLED screens (dark
/// only). App-wide, applied at once.
class _ThemeSettings extends StatelessWidget {
  const _ThemeSettings({required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final names = [
      l10n.accentOrange,
      l10n.accentRed,
      l10n.accentPink,
      l10n.accentViolet,
      l10n.accentBlue,
      l10n.accentTeal,
      l10n.accentGreen,
      l10n.accentGold,
    ];
    final presets = [
      (SectionPreset.playful, l10n.themeSectionsPlayful),
      (SectionPreset.ocean, l10n.themeSectionsOcean),
      (SectionPreset.calm, l10n.themeSectionsCalm),
    ];
    return ValueListenableBuilder<ThemePrefs>(
      valueListenable: session.theme,
      builder: (context, t, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TvChoice<ThemeMode>(
            title: l10n.settingsTheme,
            value: t.mode,
            options: [
              (ThemeMode.system, l10n.themeSystem, ''),
              (ThemeMode.dark, l10n.themeDark, ''),
              (ThemeMode.light, l10n.themeLight, ''),
            ],
            onChanged: (m) => session.setTheme(t.copyWith(mode: m)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ListTile(
                  title: Text(
                    l10n.settingsTheme,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.space * 2,
                  ),
                  child: SegmentedButton<ThemeMode>(
                    key: const Key('settings.themeMode'),
                    segments: [
                      ButtonSegment(
                        value: ThemeMode.system,
                        label: Text(l10n.themeSystem),
                      ),
                      ButtonSegment(
                        value: ThemeMode.dark,
                        label: Text(l10n.themeDark),
                      ),
                      ButtonSegment(
                        value: ThemeMode.light,
                        label: Text(l10n.themeLight),
                      ),
                    ],
                    selected: {t.mode},
                    onSelectionChanged: (m) =>
                        session.setTheme(t.copyWith(mode: m.first)),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(Tokens.space * 2),
            child: Wrap(
              spacing: Tokens.space,
              runSpacing: Tokens.space,
              children: [
                for (var i = 0; i < Tokens.accents.length; i++)
                  _Swatch(
                    key: Key('settings.accent.$i'),
                    colour: Tokens.accents[i],
                    name: names[i],
                    selected: t.accent == i,
                    onTap: () => session.setTheme(t.copyWith(accent: i)),
                  ),
              ],
            ),
          ),
          // The sections' colours: the same TvChoice as the mode above (a list on the TV, segments elsewhere).
          TvChoice<SectionPreset>(
            title: l10n.themeSections,
            value: t.sections,
            options: [for (final (p, name) in presets) (p, name, '')],
            onChanged: (p) => session.setTheme(t.copyWith(sections: p)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ListTile(
                  title: Text(
                    l10n.themeSections,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.space * 2,
                  ),
                  child: SegmentedButton<SectionPreset>(
                    key: const Key('settings.sections'),
                    segments: [
                      for (final (p, name) in presets)
                        ButtonSegment(value: p, label: Text(name)),
                    ],
                    selected: {t.sections},
                    onSelectionChanged: (p) =>
                        session.setTheme(t.copyWith(sections: p.first)),
                  ),
                ),
              ],
            ),
          ),
          SwitchListTile(
            key: const Key('settings.tinted'),
            title: Text(l10n.themeTinted),
            subtitle: Text(l10n.themeTintedHint),
            value: t.tinted,
            onChanged: (v) => session.setTheme(t.copyWith(tinted: v)),
          ),
          SwitchListTile(
            key: const Key('settings.black'),
            title: Text(l10n.themeBlack),
            subtitle: Text(l10n.themeBlackHint),
            value: t.black,
            onChanged: t.mode == ThemeMode.light
                ? null
                : (v) => session.setTheme(t.copyWith(black: v)),
          ),
        ],
      ),
    );
  }
}

/// Settings → Appearance → Player banner: how much of the picture shows through it, in steps of 10 %.
class _OverlaySettings extends StatelessWidget {
  const _OverlaySettings({required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ValueListenableBuilder<int>(
      valueListenable: session.overlayTranslucency,
      builder: (context, percent, _) => ListTile(
        title: Text(l10n.settingsOverlay),
        subtitle: DpadSlider(
          slider: Slider(
            key: const Key('settings.overlay'),
            max: Session.maxOverlayTranslucency.toDouble(),
            divisions: Session.maxOverlayTranslucency ~/ 10,
            label: '$percent %',
            value: percent.toDouble(),
            onChanged: (v) => session.setOverlayTranslucency(v.round()),
          ),
        ),
        trailing: Text('$percent %'),
      ),
    );
  }
}

/// Phones' one-hand use (Reach in theme.dart): the hand that holds the phone, and the search field's place.
class _OneHandSettings extends StatelessWidget {
  const _OneHandSettings({required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ValueListenableBuilder(
      valueListenable: session.reach,
      builder: (context, r, _) => Column(
        children: [
          SwitchListTile(
            key: const Key('settings.leftHand'),
            title: Text(l10n.oneHandLeft),
            subtitle: Text(l10n.oneHandLeftHint),
            value: r.leftHand,
            onChanged: (on) =>
                session.setReach(leftHand: on, searchBottom: r.searchBottom),
          ),
          SwitchListTile(
            key: const Key('settings.searchBottom'),
            title: Text(l10n.oneHandSearchBottom),
            subtitle: Text(l10n.oneHandSearchBottomHint),
            value: r.searchBottom,
            onChanged: (on) =>
                session.setReach(leftHand: r.leftHand, searchBottom: on),
          ),
        ],
      ),
    );
  }
}

/// One accent colour to pick: a 40 px circle, ticked when chosen, reachable by keyboard and D-pad.
class _Swatch extends StatelessWidget {
  const _Swatch({
    super.key,
    required this.colour,
    required this.name,
    required this.selected,
    required this.onTap,
  });
  final Color colour;
  final String name;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ring = Theme.of(context).colorScheme.onSurface;
    return Tooltip(
      message: name,
      child: Semantics(
        selected: selected,
        button: true,
        label: name,
        child: InkResponse(
          onTap: onTap,
          radius: 26,
          child: AnimatedContainer(
            duration: Tokens.motion,
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: colour,
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? ring : Colors.transparent,
                width: 3,
              ),
            ),
            child: selected
                ? Icon(
                    Icons.check,
                    size: 20,
                    color:
                        ThemeData.estimateBrightnessForColor(colour) ==
                            Brightness.dark
                        ? Colors.white
                        : Colors.black,
                  )
                : null,
          ),
        ),
      ),
    );
  }
}

String _logoName(AppLocalizations l10n, AppLogo logo) => switch (logo) {
  AppLogo.gtv => l10n.logoGtv,
  AppLogo.screen => l10n.logoScreen,
  AppLogo.monogram => l10n.logoMonogram,
  AppLogo.signal => l10n.logoSignal,
};

/// Settings → Appearance → Logo: the four mockups (app_logo.dart); picking one also switches the app icon.
class _LogoPicker extends StatelessWidget {
  const _LogoPicker({required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return TvChoice<AppLogo>(
      title: l10n.settingsLogo,
      value: session.logo,
      options: [for (final l in AppLogo.values) (l, _logoName(l10n, l), '')],
      onChanged: session.setLogo,
      child: RadioGroup<AppLogo>(
        groupValue: session.logo,
        onChanged: (l) {
          if (l != null) session.setLogo(l);
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              title: Text(
                l10n.settingsLogo,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              subtitle: Text(l10n.settingsLogoHint),
            ),
            for (final logo in AppLogo.values)
              RadioListTile<AppLogo>(
                key: Key('settings.logo.${logo.name}'),
                value: logo,
                title: Text(_logoName(l10n, logo)),
                secondary: AppLogoMark(logo: logo, size: 40),
              ),
          ],
        ),
      ),
    );
  }
}

/// Settings → Appearance → Lists: each section's list mode (the list bar's toggle changes the same setting).
class _ListSettings extends StatefulWidget {
  const _ListSettings({required this.session});
  final Session session;

  @override
  State<_ListSettings> createState() => _ListSettingsState();
}

class _ListSettingsState extends State<_ListSettings> {
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final lib = widget.session.library!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          title: Text(
            l10n.settingsLists,
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ),
        for (final (kind, name) in [
          (ItemKind.live, l10n.navLive),
          (ItemKind.movie, l10n.navMovies),
          (ItemKind.series, l10n.navSeries),
        ])
          TvChoice<ListMode>(
            title: name,
            value: parseListMode(lib.setting(key: listModeSetting(kind)), kind),
            options: [
              for (final m in ListMode.values) (m, listModeLabel(l10n, m), ''),
            ],
            onChanged: (m) => setState(
              () => lib.setSetting(key: listModeSetting(kind), value: m.name),
            ),
            child: ListTile(
              title: Text(name),
              trailing: DropdownButton<ListMode>(
                key: Key('settings.listMode.${kind.name}'),
                value: parseListMode(
                  lib.setting(key: listModeSetting(kind)),
                  kind,
                ),
                items: [
                  for (final m in ListMode.values)
                    DropdownMenuItem(
                      value: m,
                      child: Text(listModeLabel(l10n, m)),
                    ),
                ],
                onChanged: (m) => setState(
                  () => lib.setSetting(
                    key: listModeSetting(kind),
                    value: (m ?? defaultListMode(kind)).name,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Settings → Appearance → Hidden groups: every group of Live TV, Movies and Series; a ticked one disappears from the
/// lists, search, the guide, favourites and continue watching (user data, kept across syncs by group id).
class HiddenGroupsScreen extends StatefulWidget {
  const HiddenGroupsScreen({super.key, required this.session});
  final Session session;

  @override
  State<HiddenGroupsScreen> createState() => _HiddenGroupsScreenState();
}

class _HiddenGroupsScreenState extends State<HiddenGroupsScreen> {
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final lib = widget.session.library!;
    final sections = [
      (ItemKind.live, l10n.navLive),
      (ItemKind.movie, l10n.navMovies),
      (ItemKind.series, l10n.navSeries),
    ];
    return DefaultTabController(
      length: sections.length,
      child: Scaffold(
        appBar: AppBar(
          title: Text(l10n.hiddenGroups),
          bottom: TabBar(tabs: [for (final (_, n) in sections) Tab(text: n)]),
        ),
        body: TabBarView(
          children: [
            for (final (kind, _) in sections)
              FutureBuilder<List<GroupVisibility>>(
                // Re-read after each change (setState): the list is small.
                future: lib.allGroups(kind: kind),
                builder: (context, snap) {
                  final groups = snap.data;
                  if (groups == null) {
                    return ListView(
                      children: [
                        for (var i = 0; i < 8; i++) const SkeletonRow(),
                      ],
                    );
                  }
                  return ListView(
                    children: [
                      for (final g in groups)
                        CheckboxListTile(
                          key: Key('hidden.${kind.name}.${g.group.id}'),
                          title: Text(g.group.name),
                          subtitle: Text('${g.group.count}'),
                          value: g.hidden,
                          onChanged: (on) async {
                            await lib.setGroupHidden(
                              kind: kind,
                              category: g.group.id,
                              hidden: on ?? false,
                            );
                            widget.session.groupsChanged();
                            if (mounted) setState(() {});
                          },
                        ),
                    ],
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}

/// Settings → Lists → Content countries: the countries the provider's groups name ("VOD AT | Drama": AT), each with a
/// switch; one switched off hides all its groups like Hidden groups does, also the ones later syncs bring (the core's
/// `set_country_hidden`). Groups without a country always show.
class ContentCountriesScreen extends StatefulWidget {
  const ContentCountriesScreen({super.key, required this.session});
  final Session session;

  @override
  State<ContentCountriesScreen> createState() => _ContentCountriesScreenState();
}

class _ContentCountriesScreenState extends State<ContentCountriesScreen> {
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final lib = widget.session.library!;
    // Re-read on every build (setState after a switch): a provider names a few dozen countries at most.
    final countries = lib.countries();
    return Scaffold(
      appBar: AppBar(title: Text(l10n.contentCountries)),
      body: countries.isEmpty
          ? Center(child: Text(l10n.contentCountriesNone))
          : ListView(
              children: [
                for (final c in countries)
                  SwitchListTile(
                    key: Key('countries.${c.code}'),
                    secondary: Pill(c.code),
                    title: Text('${c.groups}'),
                    value: !c.hidden,
                    onChanged: (on) async {
                      await lib.setCountryHidden(country: c.code, hidden: !on);
                      widget.session.groupsChanged();
                      if (mounted) setState(() {});
                    },
                  ),
              ],
            ),
    );
  }
}

/// Settings → Services → Sport: the teams, leagues and words followed on the Sport page, with unfollow and a field to
/// add a free word. Reads from [library] on every build so changes from elsewhere show at once.
class SportFollowing extends StatefulWidget {
  const SportFollowing({super.key, required this.library, this.onChanged});
  final Library library;

  /// After adding or removing an entry: Home's "Your matches" row reloads (Session.followedChanged).
  final VoidCallback? onChanged;

  @override
  State<SportFollowing> createState() => _SportFollowingState();
}

class _SportFollowingState extends State<SportFollowing> {
  /// Bumped after each saved word so [SaveTextField] remounts empty without adding a one-off mode to it.
  int _fieldKey = 0;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final items = widget.library.followed();
    String removeKey(Followed f) =>
        'settings.follow.remove.${f.kind.name}.${f.name}';
    String kindLabel(FollowKind k) => switch (k) {
      FollowKind.team => l10n.followTeam,
      FollowKind.competition => l10n.followCompetition,
      FollowKind.word => l10n.followWord,
      // Not among sport's follows (Library.followed).
      FollowKind.series || FollowKind.search => '',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (items.isEmpty)
          ListTile(title: Text(l10n.followNone))
        else
          for (final (i, f) in items.indexed)
            ListTile(
              title: Text(f.name),
              subtitle: Text(kindLabel(f.kind)),
              trailing: IconButton(
                key: Key(removeKey(f)),
                tooltip: l10n.followRemove,
                icon: const Icon(Icons.delete_outline),
                onPressed: () async {
                  await widget.library.setFollowed(
                    kind: f.kind,
                    name: f.name,
                    on_: false,
                  );
                  widget.onChanged?.call();
                  if (!context.mounted) return;
                  setState(() {});
                  focusAfterRemove(
                    context,
                    targets: [
                      if (i + 1 < items.length) removeKey(items[i + 1]),
                      if (i > 0) removeKey(items[i - 1]),
                    ],
                    removed: removeKey(f),
                  );
                },
              ),
            ),
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.space * 2,
            vertical: Tokens.space,
          ),
          child: SaveTextField(
            key: ValueKey(_fieldKey),
            id: 'settings.followWord',
            saved: '',
            decoration: InputDecoration(
              labelText: l10n.followWordAdd,
              helperText: l10n.followWordHint,
              helperMaxLines: 4,
            ),
            onSave: (v) async {
              if (v.isEmpty) return null;
              await widget.library.setFollowed(
                kind: FollowKind.word,
                name: v,
                on_: true,
              );
              widget.onChanged?.call();
              if (mounted) setState(() => _fieldKey++);
              return null;
            },
          ),
        ),
      ],
    );
  }
}

String _menuBarTitle(AppLocalizations l10n) =>
    defaultTargetPlatform == TargetPlatform.linux
    ? l10n.trayKeep
    : l10n.menuBar;

String _menuBarHint(AppLocalizations l10n) =>
    defaultTargetPlatform == TargetPlatform.linux
    ? l10n.trayKeepHint
    : l10n.menuBarHint;

/// How much disk the film cache may take (core filmcache.rs), of this device: it reads that far ahead of a movie.
class FilmCacheSetting extends StatefulWidget {
  const FilmCacheSetting({super.key, required this.session});
  final Session session;

  @override
  State<FilmCacheSetting> createState() => _FilmCacheSettingState();
}

class _FilmCacheSettingState extends State<FilmCacheSetting> {
  static const _sizes = [1, 2, 4, 8, 16];
  int? _gb;

  @override
  void initState() {
    super.initState();
    widget.session.filmCacheGb().then((gb) {
      if (mounted) setState(() => _gb = gb);
    });
  }

  void _pick(int? gb) {
    final dir = widget.session.appDir;
    if (dir == null || gb == null) return;
    setAppSetting(dir: dir, key: settingFilmCache, value: '$gb');
    setState(() => _gb = gb);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final options = [
      for (final gb in _sizes) (gb, l10n.filmCacheSize('$gb GB'), ''),
    ];
    final value = _sizes.contains(_gb) ? _gb! : 4;
    return TvChoice<int>(
      title: l10n.filmCache,
      value: value,
      options: options,
      onChanged: _pick,
      child: ListTile(
        title: Text(l10n.filmCache),
        subtitle: Text(l10n.filmCacheHint),
        trailing: DropdownButton<int>(
          key: const Key('settings.filmCache'),
          value: value,
          items: [
            for (final (v, label, _) in options)
              DropdownMenuItem(value: v, child: Text(label)),
          ],
          onChanged: _pick,
        ),
      ),
    );
  }
}
