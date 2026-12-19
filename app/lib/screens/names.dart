// Clean names for showing (owner decision A1): the provider's decorations ("CH | Classic Krimi (2020) HEVC") are
// taken apart by the core (tracking::name_parts, tracking::group_parts) and come with every ItemInfo and
// CategoryInfo; lists, tiles, rows and players show the clean title, and the year, quality tags and country as a
// quiet line or small pills. Only a title's page also shows the provider's full name (small, under the title), so
// two versions (HEVC, 4K) stay apart. Sorting, search and matching keep the provider's name.
// Debugging a name that shows wrong: the core's table test `titles_lose_the_panels_decorations` (tracking.rs).

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../src/rust/api/library.dart';

extension ItemNames on ItemInfo {
  /// The clean title; the provider's name where the core sent none (tests' fakes, an older answer).
  String get label => title.isEmpty ? name : title;

  /// The year, the quality tags and the country, in that order: what the clean title left out.
  List<String> get badges => [
    if (year > 0) '$year',
    ...tags.split(' ').where((t) => t.isNotEmpty),
    if (country.isNotEmpty) country,
  ];
}

extension GroupNames on CategoryInfo {
  /// The clean group name ("VOD AT | Drama" is "Drama"); the provider's where the core sent none.
  String get label => title.isEmpty ? name : title;
}

extension GroupHitNames on GroupHit {
  /// A matching group in search, named as in the lists.
  String get label => title.isEmpty ? name : title;
}

/// The rating (a star and one decimal), then the badges, as one quiet line ("★ 7.4 · 2020 · HEVC · CH") under a
/// tile's or row's name; nothing when there are none. A page shows the rating in its facts instead.
class BadgeLine extends StatelessWidget {
  const BadgeLine(this.item, {super.key, this.color, this.align});
  final ItemInfo item;
  final Color? color;
  final TextAlign? align;

  @override
  Widget build(BuildContext context) {
    final b = [
      if (item.rating > 0) '★ ${item.rating.toStringAsFixed(1)}',
      ...item.badges,
    ];
    if (b.isEmpty) return const SizedBox.shrink();
    return Text(
      b.join(' · '),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: align,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color),
    );
  }
}

/// A channel's name in the guide and the player's overlays: the clean title, then its quality tags ("HD", "FHD 4K")
/// a step smaller and dimmer, so "Das Erste" and "Das Erste HD" stay apart. A long name ellipsizes before the tags;
/// the tags take at most half the width (a phone's narrow guide column with "4K HDR HEVC MULTI" cuts them too). [tags] off (Settings → Guide, Session.qualityTags) shows the clean title only; [lead] goes
/// before the name (the channel number in the guide's details).
class ChannelName extends StatelessWidget {
  const ChannelName(
    this.channel, {
    super.key,
    required this.tags,
    this.style,
    this.lead = '',
  });
  final ItemInfo channel;
  final bool tags;
  final TextStyle? style;
  final String lead;

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(this.style);
    final name = Text(
      '$lead${channel.label}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    if (!tags || channel.tags.isEmpty) return name;
    return LayoutBuilder(
      builder: (context, box) => Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Flexible(child: name),
          const SizedBox(width: 6),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: box.maxWidth / 2),
            child: Text(
              channel.tags,
              key: Key('channel.tags.${channel.key}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style.copyWith(
                // Smaller, but never below Material's smallest style (11, the screen check's readable size).
                fontSize: ((style.fontSize ?? 14) * 0.8).clamp(11.0, 99.0),
                color: style.color?.withValues(alpha: 0.7),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// One small outlined pill (a badge on a page, a group's country).
class Pill extends StatelessWidget {
  const Pill(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: theme.colorScheme.outline),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(text, style: theme.textTheme.labelSmall),
    );
  }
}

/// "New" on a poster: added by the provider in the last 7 days (ItemInfo.fresh), on the accent so it reads as news.
class NewMark extends StatelessWidget {
  const NewMark({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final label = AppLocalizations.of(context).tileNew;
    return Semantics(
      label: label,
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: scheme.primary,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(color: scheme.onPrimary),
        ),
      ),
    );
  }
}

/// A file's size, "1.4 GB" or "350 MB": metric, as everywhere in gerdTV (recordings, Premiumize's files).
String sizeLabel(int bytes) => bytes >= 1000000000
    ? '${(bytes / 1e9).toStringAsFixed(1)} GB'
    : '${(bytes / 1e6).round()} MB';
