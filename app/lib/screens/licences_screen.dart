// Settings → About → Licences: what gerdTV is built on, with every licence's full text (lib/licences.dart reads them).
// Three levels, each a plain list a remote walks with Up/Down and OK: the groups (gerdTV, native libraries, font, Rust
// core, Dart and Flutter), a group's licences, one licence's text. A text is a column of paragraphs that each take the
// focus, so the D-pad scrolls through it (a plain Text has nothing to focus, and the remote couldn't move).

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../licences.dart';
import '../theme.dart';

class LicencesScreen extends StatefulWidget {
  const LicencesScreen({super.key});

  @override
  State<LicencesScreen> createState() => _LicencesScreenState();
}

class _LicencesScreenState extends State<LicencesScreen> {
  // Loaded once per visit: the Dart packages' texts come from Flutter's registry, which takes a moment.
  late final Future<List<LicenceGroup>> _groups = loadLicences(
    AppLocalizations.of(context),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsLicences)),
      body: FutureBuilder<List<LicenceGroup>>(
        future: _groups,
        builder: (context, snap) {
          final groups = snap.data;
          if (groups == null) {
            return const Center(child: CircularProgressIndicator());
          }
          return ListView(
            children: [
              Padding(
                padding: const EdgeInsets.all(Tokens.space * 2),
                child: Text(l10n.licencesIntro),
              ),
              for (final g in groups)
                if (g.items.isNotEmpty)
                  ListTile(
                    key: Key('licences.${g.title}'),
                    title: Text(g.title),
                    subtitle: Text(
                      g.items.length == 1
                          ? g.items.single.detail
                          : l10n.licencesCount(g.items.length),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => g.items.length == 1
                            ? LicenceText(licence: g.items.single)
                            : _LicenceList(group: g),
                      ),
                    ),
                  ),
            ],
          );
        },
      ),
    );
  }
}

class _LicenceList extends StatelessWidget {
  const _LicenceList({required this.group});
  final LicenceGroup group;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(group.title)),
    body: ListView.builder(
      itemCount: group.items.length,
      itemBuilder: (context, i) {
        final l = group.items[i];
        return ListTile(
          // Two versions of one crate share a name, so the row is keyed by the licence itself.
          key: ValueKey(l),
          title: Text(l.name),
          subtitle: l.detail.isEmpty ? null : Text(l.detail),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => LicenceText(licence: l)),
          ),
        );
      },
    ),
  );
}

/// One licence's full text, paragraph by paragraph (blank lines split them).
class LicenceText extends StatefulWidget {
  const LicenceText({super.key, required this.licence});
  final Licence licence;

  @override
  State<LicenceText> createState() => _LicenceTextState();
}

class _LicenceTextState extends State<LicenceText> {
  late final Future<String> _text = widget.licence.text();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(widget.licence.name)),
      body: FutureBuilder<String>(
        future: _text,
        builder: (context, snap) {
          final text = snap.data;
          if (text == null) {
            return const Center(child: CircularProgressIndicator());
          }
          final paragraphs = text
              .split(RegExp(r'\n\s*\n'))
              .map((p) => p.trim())
              .where((p) => p.isNotEmpty)
              .toList();
          return ListView.builder(
            padding: const EdgeInsets.symmetric(vertical: Tokens.space),
            itemCount: paragraphs.length,
            itemBuilder: (context, i) => FocusRing(
              colour: theme.colorScheme.onSurface,
              radius: Tokens.radius / 2,
              child: Focus(
                autofocus: i == 0,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.space * 2,
                    vertical: Tokens.space,
                  ),
                  child: Text(paragraphs[i], style: theme.textTheme.bodySmall),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
