// The player's audio and subtitle choice (owner request: Xtream movies often carry several languages). mpv lists
// the stream's tracks (media_kit's player.stream.tracks; "auto" and "no" are mpv's own entries, not real tracks);
// the lists show the real ones with language, title and codec, subtitles also Off. The player's panel
// (player_panel.dart) puts them in its tabs, with the rows below for delays and the subtitles' look.
// Debugging: a stream whose languages are missing here has no language tags; mpv's track-list shows the same.

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import '../l10n/gen/app_localizations.dart';
import '../src/rust/api/subtitles.dart';
import '../theme.dart';

/// The stream's own tracks (mpv's "auto" and "no" left out).
List<T> realTracks<T>(List<T> tracks, String Function(T) id) => [
  for (final t in tracks)
    if (id(t) != 'auto' && id(t) != 'no') t,
];

/// Whether the player has something to choose.
bool hasTrackChoice(Tracks t) =>
    realTracks(t.audio, (a) => a.id).length > 1 ||
    realTracks(t.subtitle, (s) => s.id).isNotEmpty;

/// "German · Stereo · aac", "English (Director's comment) · ac3", or "Track 2" when the stream names nothing.
String trackLabel(
  AppLocalizations l10n, {
  required int index,
  String? title,
  String? language,
  String? codec,
}) {
  final lang = language == null || language.isEmpty ? null : language;
  final name = [?lang, if (title != null && title.isNotEmpty) title];
  final head = name.isEmpty
      ? l10n.playerTrack(index + 1)
      : name.length == 1
      ? name.first
      : '${name[0]} (${name[1]})';
  return [head, if (codec != null && codec.isNotEmpty) codec].join(' · ');
}

/// One choice of a list in the player's panel: a check at the one that is on; a tap applies it and the list stays.
class CheckRow extends StatelessWidget {
  const CheckRow({
    super.key,
    required this.label,
    required this.on,
    required this.onTap,
  });
  final String label;
  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListTile(
    leading: Icon(on ? Icons.check : null),
    title: Text(label),
    selected: on,
    onTap: onTap,
  );
}

/// The stream's audio tracks; nothing with fewer than two. [current]: the playing one's id.
class AudioTrackList extends StatelessWidget {
  const AudioTrackList({
    super.key,
    required this.tracks,
    required this.current,
    required this.onPick,
  });
  final List<AudioTrack> tracks;
  final String current;
  final ValueChanged<AudioTrack> onPick;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final audio = realTracks(tracks, (a) => a.id);
    return Column(
      children: [
        if (audio.length > 1)
          for (final (i, a) in audio.indexed)
            CheckRow(
              key: Key('track.audio.${a.id}'),
              label: trackLabel(
                l10n,
                index: i,
                title: a.title,
                language: a.language,
                codec: a.codec,
              ),
              on: current == a.id,
              onTap: () => onPick(a),
            ),
      ],
    );
  }
}

/// Off and the stream's subtitles; nothing when it has none. [without] (an id) is left out and [prefix] names the keys:
/// the second subtitle's list is the same one without the first.
class SubtitleTrackList extends StatelessWidget {
  const SubtitleTrackList({
    super.key,
    required this.tracks,
    required this.current,
    required this.onPick,
    this.without,
    this.prefix = 'track.subtitle',
  });
  final List<SubtitleTrack> tracks;
  final String current;
  final ValueChanged<SubtitleTrack> onPick;
  final String? without;
  final String prefix;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final subs = realTracks(tracks, (s) => s.id);
    return Column(
      children: [
        if (subs.isNotEmpty)
          CheckRow(
            key: Key('$prefix.no'),
            label: l10n.playerSubtitlesOff,
            on: current == 'no',
            onTap: () => onPick(SubtitleTrack.no()),
          ),
        for (final (i, s) in subs.indexed)
          if (s.id != without)
            CheckRow(
              key: Key('$prefix.${s.id}'),
              label: trackLabel(
                l10n,
                index: i,
                title: s.title,
                language: s.language,
                codec: s.codec,
              ),
              on: current == s.id,
              onTap: () => onPick(s),
            ),
      ],
    );
  }
}

/// "Audio delay  −  100 ms  +": buttons rather than a slider, so a D-pad reaches them. [onLess] or [onMore] null:
/// the end of the range. Keys: `<id>.less`, `<id>.more`.
class StepRow extends StatelessWidget {
  const StepRow({
    super.key,
    required this.id,
    required this.label,
    required this.value,
    required this.onLess,
    required this.onMore,
    this.less,
    this.more,
  });
  final String id, label, value;
  final VoidCallback? onLess, onMore;

  /// What the buttons are called ("Earlier", "Later"); else less and more.
  final String? less, more;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    // At the range's end it looks disabled but keeps the focus: a disabled button drops it, and a remote's next
    // arrow then starts from nowhere.
    Widget button(String k, String name, IconData icon, VoidCallback? onTap) =>
        Semantics(
          enabled: onTap != null,
          child: IconButton(
            key: Key('$id.$k'),
            tooltip: '$label: $name',
            icon: Icon(icon),
            color: onTap == null ? Theme.of(context).disabledColor : null,
            onPressed: onTap ?? () {},
          ),
        );
    return ListTile(
      title: Text(label),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          button('less', less ?? l10n.stepLess, Icons.remove, onLess),
          // As wide as the longest value, so the buttons stay put under a finger.
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56),
            child: Text(value, textAlign: TextAlign.center),
          ),
          button('more', more ?? l10n.stepMore, Icons.add, onMore),
        ],
      ),
    );
  }
}

/// A [StepRow] through a list of [choices] (the next smaller or larger one per press).
class ChoiceStepRow extends StatelessWidget {
  const ChoiceStepRow({
    super.key,
    required this.id,
    required this.label,
    required this.choices,
    required this.value,
    required this.show,
    required this.onChanged,
  });
  final String id, label;
  final List<int> choices;
  final int value;
  final String Function(int) show;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final i = choices.indexOf(value);
    return StepRow(
      id: id,
      label: label,
      value: show(value),
      onLess: i > 0 ? () => onChanged(choices[i - 1]) : null,
      onMore: i < choices.length - 1 ? () => onChanged(choices[i + 1]) : null,
    );
  }
}

/// OpenSubtitles' results for what plays; a tap downloads one and shows it. Errors (the day's quota, a refused key)
/// show in the sheet as OpenSubtitles words them.
Future<void> showFoundSubtitles(
  BuildContext context, {
  required Future<List<SubtitleInfo>> found,
  required Future<void> Function(SubtitleInfo) onPick,
}) => showSheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (context) {
    final l10n = AppLocalizations.of(context);
    return SafeArea(
      child: FutureBuilder<List<SubtitleInfo>>(
        future: found,
        builder: (context, snap) {
          final list = snap.data;
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  title: Text(
                    l10n.subtitlesFind,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (snap.hasError)
                  ListTile(title: Text('${snap.error}'))
                else if (list == null)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: LinearProgressIndicator(),
                  )
                else if (list.isEmpty)
                  ListTile(title: Text(l10n.subtitlesNone))
                else
                  for (final s in list) _FoundRow(subtitle: s, onPick: onPick),
              ],
            ),
          );
        },
      ),
    );
  },
);

class _FoundRow extends StatefulWidget {
  const _FoundRow({required this.subtitle, required this.onPick});
  final SubtitleInfo subtitle;
  final Future<void> Function(SubtitleInfo) onPick;

  @override
  State<_FoundRow> createState() => _FoundRowState();
}

class _FoundRowState extends State<_FoundRow> {
  bool _busy = false;
  String? _error;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final s = widget.subtitle;
    return ListTile(
      key: Key('found.${s.fileId}'),
      enabled: !_busy,
      title: Text(s.release, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        _error ??
            [
              s.language,
              if (s.hearingImpaired) l10n.subtitlesHearingImpaired,
              if (s.translated) l10n.subtitlesTranslated,
            ].join(' · '),
      ),
      onTap: () async {
        setState(() => _busy = true);
        try {
          await widget.onPick(s);
          if (context.mounted) Navigator.of(context).pop();
        } catch (e) {
          if (mounted) setState(() => _error = '$e');
        }
        if (mounted) setState(() => _busy = false);
      },
    );
  }
}
