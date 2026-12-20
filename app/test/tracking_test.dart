// New, because nothing owned watch tracking on the app side: only linked services hear of a movie or episode,
// Trakt needs the user's own app (no secret ships with gerdTV), a refreshed token is stored, a removed profile
// deletes only the links it has, and items that aren't movies or episodes send nothing.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/services/tracking.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/tracking.dart';

import 'support/memory_secrets.dart';
import 'support/fake_core.dart';

class _Library implements Library {
  @override
  Future<TrackItem?> trackItem({required String key}) async =>
      key.startsWith('movie:')
      ? const TrackItem(
          movie: true,
          name: 'Inception',
          year: 2010,
          show_: '',
          season: 0,
          number: 0,
          tmdb: null,
        )
      : null;

  /// The core's rule stands in (tested there): what it answers is what the services get.
  @override
  Future<(String, double)> trackStep({
    required String key,
    required String action,
    required int position,
    required int duration,
  }) async {
    final progress = duration == 0 ? 0.0 : position * 100 / duration;
    return (action == 'stop' && progress < 90 ? 'pause' : action, progress);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Answers service reads only once [count] of them are waiting: a load that reads one after another never finishes.
/// Opening a profile reads every link before the first screen shows, and each keychain read waits on its own.
class _AllAtOnce extends MemorySecrets {
  _AllAtOnce(this.from, this.count);
  final MemorySecrets from;
  final int count;
  final _waiting = <Completer<void>>[];

  @override
  Future<String?> readService(String profileId, String service) async {
    final c = Completer<void>();
    _waiting.add(c);
    if (_waiting.length == count) {
      for (final w in _waiting) {
        w.complete();
      }
    }
    await c.future;
    return from.readService(profileId, service);
  }
}

void main() {
  late FakeCore core;
  setUpAll(() => core = useFakeCore());

  test(
    'scrobbles reach linked services only, refreshed tokens are kept',
    () async {
      const trakt = TrackService('trakt', 'Trakt', needsSecret: true);
      const simkl = TrackService('simkl', 'Simkl');
      final secrets = MemorySecrets();
      final t = Tracking(secrets, services: const [trakt, simkl]);
      t.load('p1', await t.read('p1'));
      // No client id ships with gerdTV (owner decision): every service needs the user's own app first.
      expect(t.client(trakt), isNull);
      expect(t.client(simkl), isNull);
      await t.setApp(simkl, (
        ' simkl-id ',
        '',
      )); // Simkl's device login needs no secret
      expect(t.client(simkl), ('simkl-id', ''));
      final lib = _Library();

      await t.scrobble(lib, 'movie:1', 'start', 0, 0);
      expect(core.scrobbles, isEmpty, reason: 'nothing linked');

      await t.link(simkl, '{"access":"a"}');
      await t.link(trakt, '{"access":"b"}');
      await t.scrobble(lib, 'movie:1', 'start', 0, 0);
      expect(core.scrobbles, ['simkl start 0'], reason: 'Trakt has no app yet');

      await t.setApp(trakt, (' my-id ', 'my-secret'));
      core.scrobbleRefresh = '{"access":"fresh"}';
      await t.scrobble(lib, 'movie:1', 'stop', 912, 1000);
      expect(core.scrobbles.skip(1), ['trakt stop 91', 'simkl stop 91']);
      expect(secrets.services['simkl.p1'], '{"access":"fresh"}');
      expect(secrets.services['trakt-app.p1'], '["my-id","my-secret"]');

      // A mark by hand goes to Simkl's history; live TV sends nothing.
      await t.history(lib, 'movie:1', true);
      await t.history(lib, 'live:1', true);
      expect(core.history, ['true Inception']);

      await t.scrobble(lib, 'live:1', 'start', 0, 0);
      expect(core.scrobbles, hasLength(3), reason: 'live TV is not tracked');
      // Left before gerdTV counts it as finished: no stop, which the services would count as watched from 80 %.
      await t.scrobble(lib, 'movie:1', 'stop', 850, 1000);
      expect(core.scrobbles.skip(3), ['trakt pause 85', 'simkl pause 85']);

      // Reopened: links and the own app come back from the secure storage, all read at once.
      final reopened = Tracking(
        _AllAtOnce(secrets, 4),
        services: const [trakt, simkl],
      );
      reopened.load(
        'p1',
        await reopened.read('p1').timeout(const Duration(seconds: 1)),
      );
      expect(reopened.client(trakt), ('my-id', 'my-secret'));
      expect(reopened.linked(simkl), isTrue);
      final again = Tracking(secrets, services: const [trakt, simkl]);
      again.load('p1', await again.read('p1'));

      // The profile's removal deletes only what exists (deleting a never-written key crashed on Linux).
      secrets.writes.clear();
      await again.forget();
      expect(
        secrets.writes,
        unorderedEquals([
          '-trakt.p1',
          '-trakt-app.p1',
          '-simkl.p1',
          '-simkl-app.p1',
        ]),
      );
      expect(secrets.services, isEmpty);
      final empty = MemorySecrets();
      final none = Tracking(empty, services: const [trakt, simkl]);
      none.load('p2', await none.read('p2'));
      await none.forget();
      expect(empty.writes, isEmpty, reason: 'nothing linked: nothing deleted');
    },
  );
}
