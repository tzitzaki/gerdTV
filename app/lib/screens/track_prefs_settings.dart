// Settings → Playback → Audio and subtitles: the preferred languages and the subtitles' look, per profile. They apply
// from the next start (player/track_prefs.dart), the sound's too; the subtitles' look the next time the player opens. The
// player's panel (player_panel.dart) changes the same settings while something plays.

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../platform/engine.dart' show allFilters, ownLibmpv;
import '../player/player_prefs.dart';
import '../player/track_prefs.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'player_panel.dart' show subtitleFontNames, subtitleOutlineNames;

class TrackPrefsSettings extends StatefulWidget {
  const TrackPrefsSettings({super.key, required this.library});
  final Library library;

  @override
  State<TrackPrefsSettings> createState() => _TrackPrefsSettingsState();
}

class _TrackPrefsSettingsState extends State<TrackPrefsSettings> {
  void _set(String key, String value) {
    widget.library.setSetting(key: key, value: value);
    setState(() {});
  }

  Widget _choice(String key, String title, Map<String, String> options) =>
      SettingChoice(
        library: widget.library,
        setting: key,
        title: title,
        options: options,
      );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.space * 2),
          child: Text(
            l10n.playerTracks,
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        _choice(settingAudioLanguage, l10n.audioLanguage, {
          '': l10n.trackAutomatic,
          ...trackLanguages,
        }),
        _choice(settingSubtitleLanguage, l10n.subtitleLanguage, {
          '': l10n.trackAutomatic,
          subtitlesOff: l10n.playerSubtitlesOff,
          ...trackLanguages,
        }),
        _choice(settingSubtitleSize, l10n.subtitleSize, {
          '100': '100 %',
          for (final p in subtitleSizes)
            if (p != 100) '$p': '$p %',
        }),
        _choice(settingSubtitleColour, l10n.subtitleColour, {
          'white': l10n.colourWhite,
          'yellow': l10n.colourYellow,
        }),
        _choice(settingSubtitlePosition, l10n.subtitlePosition, {
          for (final p in subtitlePositions) '$p': '$p %',
        }),
        _choice(
          settingSubtitleFont,
          l10n.subtitleFont,
          subtitleFontNames(l10n),
        ),
        _choice(
          settingSubtitleOutline,
          l10n.subtitleOutline,
          subtitleOutlineNames(l10n),
        ),
        SwitchListTile(
          key: const Key('settings.$settingSubtitleBackground'),
          title: Text(l10n.subtitleBackground),
          value: widget.library.setting(key: settingSubtitleBackground) != '0',
          onChanged: (on) => _set(settingSubtitleBackground, on ? '1' : '0'),
        ),
        _choice(settingVolumeBoost, l10n.volumeBoost, {
          for (final db in boostChoices)
            '$db': db == 0 ? l10n.playerSubtitlesOff : '+$db dB',
        }),
        SwitchListTile(
          key: const Key('settings.$settingClearSpeech'),
          title: Text(l10n.clearSpeech),
          subtitle: Text(l10n.clearSpeechHint),
          value: widget.library.setting(key: settingClearSpeech) == '1',
          onChanged: (on) => _set(settingClearSpeech, on ? '1' : ''),
        ),
        // Quiet speech louder, loud scenes softer (from the next start).
        NightModeSwitch(
          key: const Key('settings.$settingNightMode'),
          value: widget.library.setting(key: settingNightMode) == '1',
          onChanged: (on) => _set(settingNightMode, on ? '1' : '0'),
        ),
      ],
    );
  }
}

/// The night mode switch, in Settings and in the player: off, with the reason, where the chosen engine can't do it;
/// absent where no other engine could (Android, Apple).
class NightModeSwitch extends StatelessWidget {
  const NightModeSwitch({
    super.key,
    required this.value,
    required this.onChanged,
  });
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    if (!allFilters && ownLibmpv() == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context);
    return SwitchListTile(
      title: Text(l10n.nightMode),
      subtitle: Text(
        allFilters ? l10n.nightModeHint : l10n.nightModeNeedsEngine,
      ),
      value: value && allFilters,
      onChanged: allFilters ? onChanged : null,
    );
  }
}

/// How far a skip goes and how long the controls stay (from the next time the player opens).
class PlayerControlsSettings extends StatelessWidget {
  const PlayerControlsSettings({super.key, required this.library});
  final Library library;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Column(
      children: [
        SettingChoice(
          library: library,
          setting: settingSkip,
          title: l10n.playerSkip,
          options: {for (final s in skipChoices) '$s': l10n.secondsShort(s)},
          fallback: '${skipSeconds(null)}',
        ),
        SettingChoice(
          library: library,
          setting: settingControlsTime,
          title: l10n.playerControlsTime,
          options: {
            for (final s in controlsTimeChoices) '$s': l10n.secondsShort(s),
          },
          fallback: '${controlsTime(null, tv: TvScope.of(context)).inSeconds}',
        ),
      ],
    );
  }
}

/// A setting with a few values: a list to open, on a TV a page of its own ([TvChoice]).
class SettingChoice extends StatefulWidget {
  const SettingChoice({
    super.key,
    required this.library,
    required this.setting,
    required this.title,
    required this.options,
    this.fallback,
  });
  final Library library;
  final String setting, title;

  /// Stored value to label.
  final Map<String, String> options;

  /// What counts while nothing is stored (null: the first option).
  final String? fallback;

  @override
  State<SettingChoice> createState() => _SettingChoiceState();
}

class _SettingChoiceState extends State<SettingChoice> {
  @override
  Widget build(BuildContext context) {
    final SettingChoice(:library, :setting, :title, :options) = widget;
    final stored = library.setting(key: setting) ?? '';
    final value = options.containsKey(stored)
        ? stored
        : widget.fallback ?? options.keys.first;
    void set(String v) =>
        setState(() => library.setSetting(key: setting, value: v));
    return TvChoice<String>(
      title: title,
      value: value,
      options: [for (final o in options.entries) (o.key, o.value, '')],
      onChanged: set,
      child: ListTile(
        title: Text(title),
        trailing: DropdownButton<String>(
          key: Key('settings.$setting'),
          value: value,
          onChanged: (v) => set(v!),
          items: [
            for (final o in options.entries)
              DropdownMenuItem(value: o.key, child: Text(o.value)),
          ],
        ),
      ),
    );
  }
}
