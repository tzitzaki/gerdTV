// Google Cast in the app (services/casting.dart): the device picker from the player, and the bar that remote-controls
// what casts (below every screen, like the now-playing bar).

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/casting.dart';
import '../services/nearby_search.dart';
import '../services/session.dart';
import '../src/rust/api/cast.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/library.dart' as lib show appSetting, setAppSetting;
import '../theme.dart';
import 'names.dart';

/// Devices on the network; a tap casts [item] there (the player then closes: it plays over there).
Future<void> showCastSheet(
  BuildContext context,
  Session session,
  ItemInfo item,
) => showSheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (context) => _CastSheet(session: session, item: item),
);

class _CastSheet extends StatefulWidget {
  const _CastSheet({required this.session, required this.item});
  final Session session;
  final ItemInfo item;

  @override
  State<_CastSheet> createState() => _CastSheetState();
}

class _CastSheetState extends State<_CastSheet> {
  /// Rounds of mDNS while the sheet is open (nearby_search.dart says why one round misses devices).
  late final _search = NearbySearch<CastDeviceInfo>(
    widget.session.casting.find,
    (d) => d.host,
  );
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_search.start());
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool get _noted {
    final dir = widget.session.appDir;
    return dir == null ||
        lib.appSetting(dir: dir, key: settingCastNoted) == '1';
  }

  Future<void> _cast(CastDeviceInfo d) async {
    final dir = widget.session.appDir;
    if (dir != null) {
      lib.setAppSetting(dir: dir, key: settingCastNoted, value: '1');
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.session.casting.start(d, widget.item);
      if (!mounted) return;
      final nav = Navigator.of(context);
      nav.pop(); // the sheet
      nav.maybePop(); // the player: it plays over there now
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return SafeArea(
      child: ListenableBuilder(
        listenable: Listenable.merge([_search.found, _search.searching]),
        builder: (context, _) {
          final list = _search.found.value;
          final searching = _search.searching.value;
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  title: Text(
                    l10n.castTo,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  subtitle: _noted ? null : Text(l10n.castNotice),
                  trailing: IconButton(
                    key: const Key('cast.search'),
                    tooltip: l10n.castSearch,
                    icon: const Icon(Icons.refresh),
                    onPressed: _busy || searching ? null : _search.start,
                  ),
                ),
                // Found devices show as they answer, while the search goes on below them.
                for (final d in list ?? const <CastDeviceInfo>[])
                  ListTile(
                    key: Key('cast.device.${d.host}'),
                    leading: const Icon(Icons.cast),
                    title: Text(d.name),
                    onTap: _busy ? null : () => _cast(d),
                  ),
                if (_busy || searching)
                  const Padding(
                    padding: EdgeInsets.all(Tokens.space * 2),
                    child: LinearProgressIndicator(),
                  )
                else if (list != null && list.isEmpty)
                  ListTile(title: Text(l10n.castNone)),
                if (_error != null)
                  ListTile(
                    title: Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// What casts, with play/pause and Stop.
class CastBar extends StatelessWidget {
  const CastBar({super.key, required this.session});
  final Session session;

  /// Changes whenever [shows] may change; the frame (AppFrame) watches it to place the screen's insets.
  static Listenable watch(Session session) => session.casting.active;

  /// Whether the bar shows: something casts. One rule for the bar and the frame.
  static bool shows(Session session) => session.casting.active.value != null;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final casting = session.casting;
    return ValueListenableBuilder(
      valueListenable: casting.active,
      builder: (context, a, _) => a == null
          ? const SizedBox.shrink()
          : Material(
              key: const Key('cast.bar'),
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              child: SafeArea(
                top: false,
                child: ListTile(
                  leading: const Icon(Icons.cast_connected),
                  title: Text(
                    a.item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(l10n.castOn(a.device)),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        key: const Key('cast.pause'),
                        tooltip: l10n.menuBarPlayPause,
                        icon: Icon(a.paused ? Icons.play_arrow : Icons.pause),
                        onPressed: casting.togglePause,
                      ),
                      IconButton(
                        key: const Key('cast.stop'),
                        tooltip: l10n.stop,
                        icon: const Icon(Icons.stop),
                        onPressed: casting.stop,
                      ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}
