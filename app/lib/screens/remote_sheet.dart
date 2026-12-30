// The phone as remote, the remote's side (services/remote.dart has the protocol and the target's side):
// - [RemoteButton] in the top bar (not in the TV layout), only while a paired app answers: it asks every
//   [RemoteButton.probeEvery] while shown (Devices.probeRemotes).
// - [showRemoteSheet]: pick the device, see what plays there (the bar moves on by itself between answers), and its
//   buttons: channel −/+, play/pause, ±10 s, stop, volume (the target's system volume), and a D-pad with OK and Back
//   that drives the target's screens like its own remote.
// - [playOn]: Play on… from the player's tune sheet, an item's menu and the movie page: stops playback here (the
//   provider account allows one stream), plays the item there (with the position here) and opens the remote.
// Debugging: the button never shows: is the other app running, and was it paired with this one directly or through
// the host (both count)? A sheet that says "doesn't answer" while the TV runs: other network without a relay.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/casting.dart' show castable;
import '../services/remote.dart';
import '../services/session.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/pairing.dart';
import '../theme.dart';

class RemoteButton extends StatefulWidget {
  const RemoteButton({super.key, required this.session});
  final Session session;

  /// How often the paired apps are asked whether they run (a TV switched on shows the button within this).
  static const probeEvery = Duration(seconds: 60);

  @override
  State<RemoteButton> createState() => _RemoteButtonState();
}

class _RemoteButtonState extends State<RemoteButton> {
  Timer? _probe;

  @override
  void initState() {
    super.initState();
    final d = widget.session.devices;
    unawaited(d.probeRemotes());
    _probe = Timer.periodic(
      RemoteButton.probeEvery,
      (_) => unawaited(d.probeRemotes()),
    );
  }

  @override
  void dispose() {
    _probe?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ValueListenableBuilder<Map<String, RemoteStatus>>(
      valueListenable: widget.session.devices.reachable,
      builder: (context, reachable, _) => reachable.isEmpty
          ? const SizedBox.shrink()
          : IconButton(
              key: const Key('remote.open'),
              tooltip: l10n.remote,
              icon: Icon(Icons.settings_remote, semanticLabel: l10n.remote),
              onPressed: () => showRemoteSheet(context, widget.session),
            ),
    );
  }
}

/// The remote for another paired app; [device] (an id) is picked first, else the first one that answers.
Future<void> showRemoteSheet(
  BuildContext context,
  Session session, {
  String? device,
}) => showSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (_) => RemoteSheet(session: session, device: device),
);

/// Which paired app: the only one that answers, else the user's pick under [title]; null: none, or dismissed.
Future<PeerInfo?> pickPeer(
  BuildContext context,
  Session session,
  String title,
) async {
  final d = session.devices;
  final targets = [
    for (final p in d.remotePeers)
      if (d.reachable.value.containsKey(p.device.id)) p,
  ];
  if (targets.length < 2) return targets.firstOrNull;
  return showSheet<PeerInfo>(
    context: context,
    builder: (context) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            title: Text(title, style: Theme.of(context).textTheme.titleMedium),
          ),
          for (final p in targets)
            ListTile(
              key: Key('playOn.${p.device.id}'),
              leading: const Icon(Icons.tv),
              title: Text(p.device.name),
              onTap: () => Navigator.of(context).pop(p),
            ),
        ],
      ),
    ),
  );
}

/// Play on…: [item] on another paired app, from [pos] seconds (a movie or episode playing here; 0: where the target
/// itself starts it). Several apps answer: the user picks one first.
Future<void> playOn(
  BuildContext context,
  Session session,
  ItemInfo item, {
  double pos = 0,
}) async {
  final d = session.devices;
  final l10n = AppLocalizations.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final peer = await pickPeer(context, session, l10n.playOn);
  if (peer == null) return;
  // One stream for the account: this device lets go before the other one starts (the player closes itself).
  if (session.nowPlaying.value != null) await session.stopPlayback();
  try {
    await d.remote(peer, {
      'c': 'play',
      'item': item.key,
      if (pos > 0) 'pos': pos,
    });
  } catch (_) {
    messenger?.showSnackBar(
      SnackBar(content: Text(l10n.remoteNoAnswer(peer.device.name))),
    );
    return;
  }
  messenger?.showSnackBar(
    SnackBar(content: Text(l10n.playOnDone(peer.device.name))),
  );
  // The player may have closed meanwhile: the remote opens on the app's own navigator.
  final at = session.navigatorKey.currentContext;
  if (at != null && at.mounted) {
    await showRemoteSheet(at, session, device: peer.device.id);
  }
}

/// Play on… as an entry of an item's menu (group_menus.dart itemMenu) or the tune sheet: while another app answers,
/// for what its catalogue has too (Cast's rule: not catch-up, Premiumize or recordings, which exist only here).
bool canPlayOn(Session session, ItemInfo item) =>
    session.devices.reachable.value.isNotEmpty && castable(item);

/// Play on… on the movie page, beside Play: only while another app answers.
class PlayOnButton extends StatelessWidget {
  const PlayOnButton({super.key, required this.session, required this.item});
  final Session session;
  final ItemInfo item;

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<Map<String, RemoteStatus>>(
        valueListenable: session.devices.reachable,
        builder: (context, reachable, _) => reachable.isEmpty
            ? const SizedBox.shrink()
            : phoneLayout(context) // in the title page's one row
            ? IconButton(
                key: const Key('details.playOn'),
                tooltip: AppLocalizations.of(context).playOn,
                icon: const Icon(Icons.cast_connected),
                onPressed: () => playOn(context, session, item),
              )
            : OutlinedButton.icon(
                key: const Key('details.playOn'),
                icon: const Icon(Icons.cast_connected),
                label: Text(AppLocalizations.of(context).playOn),
                onPressed: () => playOn(context, session, item),
              ),
      );
}

class RemoteSheet extends StatefulWidget {
  const RemoteSheet({super.key, required this.session, this.device});
  final Session session;
  final String? device;

  /// How often the sheet asks for the status while open, and how long after a press (the answer to a press is the
  /// state before it). The same through the relay: the host drops a session's mailboxes once they're read (relay.rs).
  static const pollEvery = Duration(seconds: 3);
  static const afterPress = Duration(milliseconds: 700);

  /// Typed text goes to the target after this pause, not per letter (each would start a search there).
  static const typingPause = Duration(milliseconds: 400);

  @override
  State<RemoteSheet> createState() => _RemoteSheetState();
}

class _RemoteSheetState extends State<RemoteSheet> {
  late String? _id =
      widget.device ?? widget.session.devices.reachable.value.keys.firstOrNull;
  RemoteStatus? _status;
  bool _failed = false;
  Timer? _tick, _after, _typing;
  int _ticks = 0;

  PeerInfo? get _peer => widget.session.devices.remotePeers
      .where((p) => p.device.id == _id)
      .firstOrNull;

  @override
  void initState() {
    super.initState();
    _status = widget.session.devices.reachable.value[_id];
    unawaited(_send(const {'c': 'status'}));
    // Once a second the bar moves on; every third one the target is asked again.
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (++_ticks % RemoteSheet.pollEvery.inSeconds == 0) {
        unawaited(_send(const {'c': 'status'}));
      } else if (_status?.playing ?? false) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _after?.cancel();
    _typing?.cancel();
    super.dispose();
  }

  /// The devices a status question is out to: the next one to the same device waits (over a slow relay they would
  /// pile up); another device picked meanwhile is asked at once.
  final _asking = <String>{};

  Future<void> _send(Map<String, Object?> command) async {
    final peer = _peer;
    if (peer == null) return;
    final id = peer.device.id;
    final asks = command['c'] == 'status';
    if (asks && !_asking.add(id)) return;
    if (!asks) {
      // A light tick per press on phones; a no-op elsewhere.
      unawaited(HapticFeedback.selectionClick());
      _after?.cancel();
    }
    try {
      final st = await widget.session.devices.remote(peer, command);
      if (mounted && peer.device.id == _id) {
        setState(() {
          _status = st;
          _failed = false;
        });
      }
      // A press answers with the state before it: ask again shortly after it arrived (not after it was sent: through
      // the relay a press takes longer than afterPress, and the question would overtake it).
      if (!asks && mounted) {
        _after
            ?.cancel(); // presses in a row: one question after the last answer
        _after = Timer(
          RemoteSheet.afterPress,
          () => unawaited(_send(const {'c': 'status'})),
        );
      }
    } catch (_) {
      if (mounted && peer.device.id == _id) setState(() => _failed = true);
    } finally {
      if (asks) _asking.remove(id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final text = Theme.of(context).textTheme;
    final devices = widget.session.devices;
    final peer = _peer;
    final st = _status;
    Widget button(String key, IconData icon, String label, [String? c]) =>
        IconButton.filledTonal(
          key: Key('remote.$key'),
          tooltip: label,
          iconSize: 28,
          icon: Icon(icon, semanticLabel: label),
          onPressed: peer == null
              ? null
              : () => _send(c == null ? {'c': key} : {'c': 'key', 'key': c}),
        );
    Widget row(List<Widget> children) => Padding(
      padding: const EdgeInsets.symmetric(vertical: Tokens.space / 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: children,
      ),
    );
    const gap = SizedBox(width: 48);
    final pos = st == null ? 0.0 : remotePosition(st, DateTime.now());
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.space * 2,
          0,
          Tokens.space * 2,
          Tokens.space * 2,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l10n.remote, style: text.titleMedium),
            const SizedBox(height: Tokens.space),
            // Every app that answered, and the picked one even while it doesn't.
            Wrap(
              spacing: Tokens.space,
              children: [
                for (final p in devices.remotePeers)
                  if (p.device.id == _id ||
                      devices.reachable.value.containsKey(p.device.id))
                    ChoiceChip(
                      key: Key('remote.device.${p.device.id}'),
                      label: Text(p.device.name),
                      selected: p.device.id == _id,
                      onSelected: (_) {
                        setState(() {
                          _id = p.device.id;
                          _status = devices.reachable.value[_id];
                          _failed = false;
                        });
                        unawaited(_send(const {'c': 'status'}));
                      },
                    ),
              ],
            ),
            const SizedBox(height: Tokens.space),
            // What plays there.
            Text(
              _failed && peer != null
                  ? l10n.remoteNoAnswer(peer.device.name)
                  : st == null || st.title.isEmpty
                  ? l10n.remoteNothing
                  : st.title,
              key: const Key('remote.title'),
              style: text.titleLarge,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            if (!_failed && st != null && st.sub.isNotEmpty)
              Text(st.sub, style: text.bodyMedium, maxLines: 1),
            if (!_failed && st != null && !st.live && st.dur > 0) ...[
              const SizedBox(height: Tokens.space / 2),
              LinearProgressIndicator(
                key: const Key('remote.progress'),
                value: (pos / st.dur).clamp(0, 1),
              ),
            ],
            const SizedBox(height: Tokens.space),
            row([
              button('prev', Icons.skip_previous, l10n.remoteChannelDown),
              button(
                'toggle',
                st?.playing ?? false ? Icons.pause : Icons.play_arrow,
                l10n.playerPlayPause,
              ),
              button('next', Icons.skip_next, l10n.remoteChannelUp),
            ]),
            row([
              button('back10', Icons.replay_10, l10n.remoteBack10),
              button('stop', Icons.stop, l10n.stop),
              button('fwd10', Icons.forward_10, l10n.remoteForward10),
            ]),
            row([
              button('volDown', Icons.volume_down, l10n.remoteVolumeDown),
              button('mute', Icons.volume_off, l10n.mute),
              button('volUp', Icons.volume_up, l10n.remoteVolumeUp),
            ]),
            const Divider(height: Tokens.space * 3),
            // The D-pad: the target's screens as its own remote drives them.
            row([
              gap,
              button('up', Icons.keyboard_arrow_up, l10n.remoteUp, 'up'),
              gap,
            ]),
            row([
              button(
                'left',
                Icons.keyboard_arrow_left,
                l10n.remoteLeft,
                'left',
              ),
              button('ok', Icons.circle_outlined, l10n.remoteOk, 'ok'),
              button(
                'right',
                Icons.keyboard_arrow_right,
                l10n.remoteRight,
                'right',
              ),
            ]),
            row([
              button('back', Icons.arrow_back, l10n.back, 'back'),
              button(
                'down',
                Icons.keyboard_arrow_down,
                l10n.remoteDown,
                'down',
              ),
              gap,
            ]),
            const SizedBox(height: Tokens.space),
            // Typing on the phone instead of the TV's on-screen keyboard: the target's search page opens with the
            // text and follows each pause in typing (services/remote.dart "search").
            TextField(
              key: const Key('remote.type'),
              enabled: peer != null,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.keyboard),
                labelText: l10n.remoteType,
              ),
              onChanged: (q) {
                _typing?.cancel();
                _typing = Timer(
                  RemoteSheet.typingPause,
                  () => unawaited(_send({'c': 'search', 'q': q})),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
