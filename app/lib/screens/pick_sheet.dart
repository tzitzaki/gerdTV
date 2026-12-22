// "What should I watch?" (opened from Home's Jump-in tile `home.surprise`): lets the user pick Movies or Series, a
// mood and (for movies) a maximum runtime, then shows up to 3 unseen posters with their runtime. Uses [showSheet] so
// it slides in from the right on TVs and rises from the bottom elsewhere. Choices are not persisted.

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'browse_screen.dart' show openItem;
import 'details_screen.dart' show hoursMinutes;
import 'list_modes.dart' show ItemCard;

/// Opens the "What should I watch?" sheet over [context].
Future<void> showPickSheet(BuildContext context, Session session) =>
    showSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _PickSheet(parentContext: context, session: session),
    );

class _PickSheet extends StatefulWidget {
  const _PickSheet({required this.parentContext, required this.session});

  /// The route context beneath the sheet: tapping a poster closes the sheet and opens the title's page on it.
  final BuildContext parentContext;
  final Session session;

  @override
  State<_PickSheet> createState() => _PickSheetState();
}

class _PickSheetState extends State<_PickSheet> {
  static const _count = 3;

  ItemKind _kind = ItemKind.movie;
  Mood _mood = Mood.any;
  int? _maxMinutes;
  bool _loading = false;
  List<Pick>? _picks;
  // Drops late answers if the user taps "Pick again" before a previous details lookup returns.
  int _req = 0;

  Future<void> _pick() async {
    final lib = widget.session.library;
    if (lib == null) return;
    final req = ++_req;
    setState(() => _loading = true);
    List<Pick> res;
    try {
      res = await lib.pick(
        kind: _kind,
        mood: _mood,
        maxMinutes: _kind == ItemKind.movie ? _maxMinutes : null,
        tmdbKey: await widget.session.tmdbKeyRead(),
        count: _count,
      );
    } catch (_) {
      res = const [];
    }
    if (!mounted || req != _req) return;
    setState(() {
      _loading = false;
      _picks = res;
    });
  }

  /// Another choice: a search still running was for the last one.
  void _choose(VoidCallback change) {
    _req++;
    setState(() {
      change();
      _loading = false;
    });
  }

  String _moodLabel(AppLocalizations l10n, Mood m) => switch (m) {
    Mood.any => l10n.pickMoodAny,
    Mood.funny => l10n.pickMoodFunny,
    Mood.exciting => l10n.pickMoodExciting,
    Mood.scary => l10n.pickMoodScary,
    Mood.heart => l10n.pickMoodHeart,
    Mood.family => l10n.pickMoodFamily,
    Mood.real => l10n.pickMoodReal,
  };

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final session = widget.session;
    final times = <(int?, String)>[
      (null, l10n.pickTimeAny),
      (90, l10n.pickTime90),
      (120, l10n.pickTime120),
    ];
    return SafeArea(
      child: SingleChildScrollView(
        key: const Key('pick.sheet'),
        padding: const EdgeInsets.fromLTRB(
          Tokens.space * 2,
          0,
          Tokens.space * 2,
          Tokens.space * 2,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l10n.pickTitle, style: text.titleLarge),
            const SizedBox(height: Tokens.space * 1.5),
            Wrap(
              spacing: Tokens.space,
              runSpacing: Tokens.space,
              children: [
                for (final k in const [ItemKind.movie, ItemKind.series])
                  ChoiceChip(
                    key: Key('pick.kind.${k.name}'),
                    label: Text(
                      k == ItemKind.movie ? l10n.navMovies : l10n.navSeries,
                    ),
                    selected: _kind == k,
                    onSelected: (_) => _choose(() => _kind = k),
                  ),
              ],
            ),
            const SizedBox(height: Tokens.space),
            Wrap(
              spacing: Tokens.space,
              runSpacing: Tokens.space,
              children: [
                for (final m in Mood.values)
                  ChoiceChip(
                    key: Key('pick.mood.${m.name}'),
                    label: Text(_moodLabel(l10n, m)),
                    selected: _mood == m,
                    onSelected: (_) => _choose(() => _mood = m),
                  ),
              ],
            ),
            // Series ignore max_minutes, so hide the time chips when Series is selected.
            if (_kind == ItemKind.movie) ...[
              const SizedBox(height: Tokens.space),
              Wrap(
                spacing: Tokens.space,
                runSpacing: Tokens.space,
                children: [
                  for (final (mins, label) in times)
                    ChoiceChip(
                      key: Key('pick.time.${mins ?? 0}'),
                      label: Text(label),
                      selected: _maxMinutes == mins,
                      onSelected: (_) => _choose(() => _maxMinutes = mins),
                    ),
                ],
              ),
            ],
            const SizedBox(height: Tokens.space * 2),
            FilledButton.icon(
              key: const Key('pick.go'),
              // Stays on while it looks: disabled it would drop a remote's focus; a new press replaces the search.
              onPressed: _pick,
              icon: Icon(
                _picks == null ? Icons.casino_outlined : Icons.refresh,
              ),
              label: Text(_picks == null ? l10n.pickGo : l10n.pickAgain),
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: Tokens.space * 2),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_picks case final picks?) ...[
              const SizedBox(height: Tokens.space * 2),
              if (picks.isEmpty)
                Text(l10n.surpriseNone)
              else
                LayoutBuilder(
                  builder: (context, c) {
                    // Up to 3 portrait (2:3) posters side by side without overflowing narrow sheets or TV panels.
                    final w = ((c.maxWidth - Tokens.space * 2) / _count).clamp(
                      0.0,
                      160.0,
                    );
                    return Row(
                      children: [
                        for (final (i, p) in picks.take(_count).indexed) ...[
                          if (i > 0) const SizedBox(width: Tokens.space),
                          SizedBox(
                            width: w,
                            height: w * 1.5,
                            child: ItemCard(
                              item: p.item,
                              nowNext: null,
                              large: false,
                              favourite: session.favourites.contains(
                                p.item.key,
                              ),
                              watched: session.watched.contains(p.item.key),
                              resume: session.resumes[p.item.key],
                              caption:
                                  p.durationSecs != null &&
                                      p.durationSecs! >= 60
                                  ? hoursMinutes(p.durationSecs!)
                                  : null,
                              onTap: () {
                                Navigator.of(context).pop();
                                if (widget.parentContext.mounted) {
                                  openItem(
                                    widget.parentContext,
                                    session,
                                    p.item,
                                  );
                                }
                              },
                            ),
                          ),
                        ],
                      ],
                    );
                  },
                ),
            ],
          ],
        ),
      ),
    );
  }
}
