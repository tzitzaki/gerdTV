// "Your year": calendar-year watch-time recap reached from the bottom of Your week (`week.year`). Shares [WatchBars]
// with Your week (settings_screen.dart) so the bar chart lives once. Watch time is device-local (`watch_time`, kept
// 400 days since this version) and never synced.

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart' show localDay;
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'details_screen.dart' show hoursMinutes;
import 'logo.dart';

/// The 13 local-day boundaries for [year]'s 12 calendar months (Jan 1 .. Jan 1 next year), matching `db::watch_year`.
Int64List yearMonthDays(int year) => Int64List.fromList([
  for (var m = 1; m <= 13; m++) localDay(DateTime(year, m, 1)),
]);

/// Turns a `watch_time.day` number back into its local calendar date without DST shift.
DateTime dateFromLocalDay(int day) {
  final u = DateTime.fromMillisecondsSinceEpoch(day * 86400000, isUtc: true);
  return DateTime(u.year, u.month, u.day);
}

/// Vertical watch-time bars shared by Your week (7 days) and Your year (12 months): the tallest bar fills
/// [barHeight], empty slots keep a 2 px sliver so every slot reads on the baseline, and [highlight] marks the active
/// slot (today / current month) in the primary colour.
class WatchBars extends StatelessWidget {
  const WatchBars({
    super.key,
    required this.values,
    required this.labels,
    required this.keyPrefix,
    this.tooltips,
    this.highlight,
    this.barHeight = defaultBarHeight,
  });

  static const defaultBarHeight = 64.0;

  final List<int> values;
  final List<String> labels;

  /// Key prefix per bar (`'$keyPrefix$i'`), preserving existing keys (`settings.week.bar0`…).
  final String keyPrefix;
  final List<String>? tooltips;
  final int? highlight;
  final double barHeight;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final longest = values.fold<int>(0, (a, v) => v > a ? v : a);
    final denom = longest > 0 ? longest : 1;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (final (i, secs) in values.indexed)
          Expanded(
            child: Tooltip(
              message: tooltips != null ? tooltips![i] : hoursMinutes(secs),
              child: Column(
                children: [
                  // At least a sliver, so an empty day or month still reads on the baseline.
                  Container(
                    key: Key('$keyPrefix$i'),
                    height: (barHeight * secs / denom).clamp(2.0, barHeight),
                    margin: const EdgeInsets.symmetric(
                      horizontal: Tokens.space / 2,
                    ),
                    decoration: BoxDecoration(
                      color: i == highlight
                          ? scheme.primary
                          : scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(Tokens.space / 2),
                    ),
                  ),
                  const SizedBox(height: Tokens.space / 2),
                  Text(
                    labels[i],
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.clip,
                    style: text.labelSmall,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Calendar-year watch-time recap (this year only).
class YourYear extends StatefulWidget {
  const YourYear({super.key, required this.library, this.year});
  final Library library;

  /// Defaults to the current calendar year; tests may pass a fixed year.
  final int? year;

  @override
  State<YourYear> createState() => _YourYearState();
}

class _YourYearState extends State<YourYear> {
  int get _year => widget.year ?? DateTime.now().year;
  late Future<WatchYear> _future = _load();

  Future<WatchYear> _load() =>
      widget.library.watchYear(months: yearMonthDays(_year), top: 5);

  @override
  void didUpdateWidget(YourYear old) {
    super.didUpdateWidget(old);
    if (old.library != widget.library || old.year != widget.year) {
      _future = _load();
    }
  }

  Widget _watchedRow(WatchedChannel c) => _stop(
    ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: Logo.item(c.item, size: 32),
      title: Text(c.item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Text(hoursMinutes(c.secs.toInt())),
    ),
  );

  /// Nothing here can be pressed, but a remote scrolls only by moving the focus (as in the licence texts).
  Widget _stop(Widget child, {bool autofocus = false}) => Builder(
    builder: (context) => FocusRing(
      colour: Theme.of(context).colorScheme.onSurface,
      radius: Tokens.radius / 2,
      child: Focus(autofocus: autofocus, child: child),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final text = Theme.of(context).textTheme;
    final today = DateTime.now();
    return Scaffold(
      appBar: AppBar(title: Text(l10n.yourYearTitle(_year))),
      body: FutureBuilder<WatchYear>(
        future: _future,
        builder: (context, snap) {
          final data = snap.data;
          final total = data?.totalSecs.toInt() ?? 0;
          if (data == null || total < 60) {
            return ListTile(title: Text(l10n.weekEmpty));
          }
          // The bridge's 64-bit list holds BigInts on web: convert to plain ints.
          final months = [for (final m in data.months) m.toInt()];
          final labels = [
            for (var m = 1; m <= months.length; m++)
              DateFormat('MMMMM', locale).format(DateTime(_year, m, 1)),
          ];
          final tooltips = [
            for (var m = 0; m < months.length; m++)
              '${DateFormat.MMMM(locale).format(DateTime(_year, m + 1, 1))}: ${hoursMinutes(months[m])}',
          ];
          return SingleChildScrollView(
            key: const Key('your.year'),
            padding: const EdgeInsets.all(Tokens.space * 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _stop(
                  autofocus: true,
                  Text(
                    l10n.yearTotal(hoursMinutes(total), _year),
                    style: text.titleLarge,
                  ),
                ),
                const SizedBox(height: Tokens.space * 2),
                WatchBars(
                  values: months,
                  labels: labels,
                  tooltips: tooltips,
                  keyPrefix: 'year.bar',
                  highlight: _year == today.year ? today.month - 1 : null,
                ),
                const SizedBox(height: Tokens.space * 2),
                Wrap(
                  spacing: Tokens.space,
                  runSpacing: Tokens.space,
                  children: [
                    _FactCard(value: l10n.yearMovies(data.movies)),
                    _FactCard(value: l10n.yearSeries(data.series)),
                    if (data.busiestDay case final day?
                        when data.busiestSecs.toInt() > 0)
                      _FactCard(
                        label: l10n.yearBusiest,
                        value:
                            '${DateFormat.MMMd(locale).format(dateFromLocalDay(day.toInt()))} · ${hoursMinutes(data.busiestSecs.toInt())}',
                      ),
                    if (data.streak > 0)
                      _FactCard(
                        label: l10n.yearLongestRun,
                        value: l10n.yearStreak(data.streak),
                      ),
                  ],
                ),
                if (data.channels.isNotEmpty) ...[
                  const SizedBox(height: Tokens.space * 2),
                  Text(l10n.yearChannels, style: text.titleSmall),
                  for (final c in data.channels) _watchedRow(c),
                ],
                if (data.titles.isNotEmpty) ...[
                  const SizedBox(height: Tokens.space),
                  Text(l10n.weekTitles, style: text.titleSmall),
                  for (final c in data.titles) _watchedRow(c),
                ],
                const SizedBox(height: Tokens.space * 2),
                _stop(Text(l10n.yearLocal, style: text.bodySmall)),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _FactCard extends StatelessWidget {
  const _FactCard({this.label, required this.value});
  final String? label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.space * 1.5,
          vertical: Tokens.space,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (label case final l?) Text(l, style: text.bodySmall),
            Text(value, style: text.titleSmall),
          ],
        ),
      ),
    );
  }
}
