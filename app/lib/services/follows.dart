// Followed series (owner decision): while gerdTV runs it looks for new episodes of the series the user follows, the
// provider's and the Mediathek's, shortly after the start and every few hours, and tells each find once as a
// notification (on the TV, which shows none, as a line at the bottom). The core remembers what this device saw at its
// last look (kept_shows.rs); nothing looks while gerdTV is closed.
//
// Debugging: no notification: the first look after following only takes note; "follows:" in the core's log names a
// series whose source didn't answer.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/mediathek.dart';
import '../theme.dart' show TvScope;
import 'session.dart';

class Follows {
  Follows(this._session);
  final Session _session;
  Timer? _timer;
  bool _checking = false;

  /// A series was followed while a look ran: another follows, so that its episodes are noted now.
  bool _again = false;

  /// After the start's own sync, so the two don't ask the provider at once.
  static const _first = Duration(minutes: 1);
  static const _every = Duration(hours: 4);

  /// Starts with the open profile.
  void start() {
    _timer?.cancel();
    _timer = Timer(_first, () {
      unawaited(check());
      _timer = Timer.periodic(_every, (_) => unawaited(check()));
    });
  }

  void stop() => _timer?.cancel();

  /// Follows [show] or no longer; the first look right away takes note of the episodes there are.
  Future<void> toggle(ItemInfo series, {MtShow? show}) async {
    final lib = _session.library;
    if (lib == null) return;
    if (show != null) await lib.mtKeep(tile: show);
    await _session.toggleFollow(series);
    if (!_session.following.contains(series.key)) return;
    unawaited(_session.reminders?.askPermission());
    await check();
  }

  Future<void> check() async {
    final lib = _session.library;
    if (lib == null || _session.following.isEmpty) return;
    if (_checking) {
      _again = true;
      return;
    }
    _checking = true;
    try {
      final found = await lib.checkFollows();
      // Another profile opened meanwhile: its user didn't follow these.
      if (identical(lib, _session.library)) found.forEach(_tell);
    } catch (e) {
      debugPrint('follows: $e');
    } finally {
      _checking = false;
    }
    if (_again) {
      _again = false;
      await check();
    }
  }

  void _tell(NewEpisodes n) {
    final context = _session.navigatorKey.currentContext;
    if (context == null) return;
    final text = n.count == 1
        ? n.episode
        : AppLocalizations.of(context).newEpisodesCount(n.count);
    if (TvScope.of(context)) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('${n.series}: $text')));
    } else {
      unawaited(_session.reminders?.newEpisode(n.seriesKey, n.series, text));
    }
  }
}
