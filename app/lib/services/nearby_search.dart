// Searching the local network for devices (gerdTV devices to pair with, Cast devices to cast to) in rounds.
//
// Why rounds: both searches are mDNS (multicast DNS). Over Wi-Fi, multicast is lossy (no retransmission, and a TV or
// phone in power save sleeps through some packets), so one short round of a few seconds often misses a device that
// answers fine in the next. Each round is a fresh query burst; what answered in any round stays in the list, so the
// list only grows while it is open. Debugging a device that never shows: it isn't answering mDNS at all (another
// subnet or VLAN, client isolation on the Wi-Fi, or UDP 5353 blocked), not a timing problem.
import 'package:flutter/foundation.dart';

/// How many rounds one search runs (each round is the caller's own few seconds, so about 10 to 12 s in all).
const nearbySearchRounds = 4;

/// One search of [nearbySearchRounds] rounds of [round], merged by [id]; [found] is null until the first round ends.
/// A failed round counts as empty (the next may work). [start] again (Refresh) starts over with a fresh list.
class NearbySearch<T> {
  NearbySearch(this._round, this._id);
  final Future<List<T>> Function() _round;
  final Object Function(T) _id;

  final found = ValueNotifier<List<T>?>(null);
  final searching = ValueNotifier(false);

  /// Bumped by [start] and [dispose]: a round from an older search (or after closing) is dropped, not merged.
  int _run = 0;

  Future<void> start() async {
    final run = ++_run;
    found.value = null;
    searching.value = true;
    for (var i = 0; i < nearbySearchRounds; i++) {
      final got = await _round().catchError((Object _) => <T>[]);
      if (run != _run) return;
      final list = [...?found.value];
      for (final d in got) {
        if (!list.any((o) => _id(o) == _id(d))) list.add(d);
      }
      found.value = list;
    }
    searching.value = false;
  }

  void dispose() {
    _run++;
    found.dispose();
    searching.dispose();
  }
}
