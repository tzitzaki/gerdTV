// Settings → Devices, and the first run's welcome screen (services/devices.dart has the mechanism). Four parts, each
// a card of Settings → Devices ([DevicesPanel] with its [DevicesPart]; one card is open at a time, so one part lives):
// - Your gerdTV host (on top: the host is the hub every device syncs through): without one, what it gives and the
//   steps to pair it in order, with the server's command to copy; with one, its row (last sync or why it failed).
//   The host address field (RelayField) lives here too.
// - Show a code: this device listens; its QR (for a phone's camera) and the code to type elsewhere.
// - Pair with a device on this network: on the Mac also by scanning its QR with the webcam; the devices mDNS finds
//   (minus those already paired); pick one, type the code it shows, then the found device's name and platform are
//   shown and nothing is sent before Sync is pressed ("pair as you scan").
// - Paired devices (apps; the host is in its card): rows that inform (name, platform, last sync or its error), with
//   Sync now (two-way) and Forget in each row's ⋮ (owner decision: no tap-to-sync on the row).
// No dialog except Forget's confirmation (the design's one modal); the camera's link opens [PairLinkScreen], the same
// confirmation as a page. The code part ([PairCodeView]) and the nearby part ([NearbyDevices]) are shared with the
// first run's welcome screen (welcome_screen.dart), so both pair the same way.

import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../glass.dart';
import '../platform/platform_bridge.dart';
import '../services/nearby_search.dart';
import '../services/session.dart';
import '../src/rust/api/pairing.dart';
import '../theme.dart';
import 'save_text_field.dart';
import 'setup_screen.dart' show checkUrl;

/// The parts of Devices & sync, one Settings card each (settings_screen.dart, the Devices category).
enum DevicesPart { host, code, nearby, paired }

/// One part of Devices & sync. Each keeps its own status line on top (a sync's result, a pairing error); a sync
/// another device started is announced in the Paired card (the host's own result shows on its row). The code part
/// stops listening for a pairing when its card closes (dispose).
class DevicesPanel extends StatefulWidget {
  const DevicesPanel({super.key, required this.session, required this.part});
  final Session session;
  final DevicesPart part;

  @override
  State<DevicesPanel> createState() => _DevicesPanelState();
}

class _DevicesPanelState extends State<DevicesPanel> {
  String? _qr;
  String? _status;

  @override
  void initState() {
    super.initState();
    final d = widget.session.devices;
    if (widget.part == DevicesPart.paired) {
      d.applied.addListener(_onApplied);
      d.failed.addListener(_onFailed);
    }
  }

  @override
  void dispose() {
    final d = widget.session.devices;
    d.applied.removeListener(_onApplied);
    d.failed.removeListener(_onFailed);
    if (_qr != null) d.stopPairing();
    super.dispose();
  }

  void _onApplied() {
    final a = widget.session.devices.applied.value;
    if (a == null || !mounted) return;
    setState(
      () => _status = AppLocalizations.of(context).devicesSynced(a.peer.name),
    );
  }

  void _onFailed() {
    final f = widget.session.devices.failed.value;
    if (f == null || !mounted) return;
    setState(() => _status = AppLocalizations.of(context).devicesFailed(f));
  }

  Future<void> _showCode() async {
    final qr = await widget.session.devices.startPairing();
    if (mounted) setState(() => _qr = qr);
  }

  Future<void> _syncNow(PeerInfo p) async {
    final l10n = AppLocalizations.of(context);
    setState(() => _status = l10n.devicesSyncing);
    try {
      final a = await widget.session.devices.syncNow(p);
      if (mounted) setState(() => _status = l10n.devicesSynced(a.peer.name));
    } catch (e) {
      if (mounted) setState(() => _status = l10n.devicesFailed('$e'));
    }
  }

  Future<void> _forget(PeerInfo p) async {
    final l10n = AppLocalizations.of(context);
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(l10n.devicesForgetConfirm(p.device.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.devicesForget),
          ),
        ],
      ),
    );
    if (ok == true) await widget.session.devices.forget(p);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final d = widget.session.devices;
    final theme = Theme.of(context);
    final peers = Listenable.merge([d.peers, d.lastSync, d.lastError]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_status != null)
          Padding(
            padding: const EdgeInsets.all(Tokens.space * 2),
            child: Text(
              _status!,
              key: const Key('devices.status'),
              style: theme.textTheme.bodyLarge,
            ),
          ),
        ...switch (widget.part) {
          // The host first: with it every device keeps in step by itself (Devices.checkAutoSync).
          DevicesPart.host => [
            ListenableBuilder(
              listenable: peers,
              builder: (context, _) => _hostCard(l10n, theme),
            ),
          ],
          // This device receives: QR and code. The card's title says what it is; the row starts it.
          DevicesPart.code => [
            if (_qr == null)
              ListTile(
                key: const Key('devices.showCode'),
                leading: const Icon(Icons.qr_code_2),
                title: Text(l10n.devicesShowCodeHint),
                onTap: _showCode,
              )
            else
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.space * 2,
                  0,
                  Tokens.space * 2,
                  Tokens.space * 2,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    PairCodeView(session: widget.session, qr: _qr!),
                    const SizedBox(height: Tokens.space),
                    Text(l10n.devicesShowCodeHint),
                  ],
                ),
              ),
          ],
          // This device connects to one it finds (searching only while the card is open).
          DevicesPart.nearby => [
            NearbyDevices(
              session: widget.session,
              hidePaired: true,
              onStatus: (m) => setState(() => _status = m),
            ),
          ],
          // Remembered apps (the host has its card), each with its last sync's result.
          DevicesPart.paired => [
            ListenableBuilder(
              listenable: peers,
              builder: (context, _) {
                final apps = d.peers.value.where((p) => p.web.isEmpty).toList();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (apps.isEmpty)
                      ListTile(title: Text(l10n.devicesPairedNone)),
                    for (final p in apps) _peerRow(p, l10n, theme),
                  ],
                );
              },
            ),
          ],
        },
      ],
    );
  }

  /// The host's card content (its title is the Settings card's): what a host gives, then without one the steps in order (pairing needs the host's own `pair`
  /// command, run with its service stopped: `serve` accepts only paired devices, gerdtv-host/src/main.rs), with one
  /// its row and how syncing goes from here. The host address field at its end, found by itself or typed.
  Widget _hostCard(AppLocalizations l10n, ThemeData theme) {
    final hosts = widget.session.devices.peers.value.where(
      (p) => p.web.isNotEmpty,
    );
    return Padding(
      key: const Key('devices.host'),
      padding: const EdgeInsets.fromLTRB(
        Tokens.space * 2,
        0,
        Tokens.space * 2,
        Tokens.space * 2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l10n.devicesHostBenefits),
          if (hosts.isEmpty)
            _HostSteps(l10n: l10n)
          else ...[
            for (final h in hosts)
              _peerRow(h, l10n, theme, padding: EdgeInsets.zero),
            // A failing host may have been set up again and forgotten this device: then only Forget here brings
            // back the steps and the host's nearby entry, so say so. The row above shows the error itself.
            if (hosts.any(
              (h) =>
                  widget.session.devices.lastError.value[h.device.id] != null,
            ))
              Text(
                l10n.devicesHostRepair,
                key: const Key('devices.host.repair'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            Text(
              l10n.devicesHostAuto,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: Tokens.space * 2),
          RelayField(session: widget.session),
        ],
      ),
    );
  }

  /// A remembered device: name, platform, and its last sync's time or why it failed (auto-sync's too,
  /// Devices.lastSync/lastError). It only informs: Sync now and Forget are in its ⋮ (owner decision), so a stray tap
  /// or a TV remote's OK on the row starts nothing. The host's row (in its card) is the same widget.
  Widget _peerRow(
    PeerInfo p,
    AppLocalizations l10n,
    ThemeData theme, {
    EdgeInsets? padding,
  }) {
    final d = widget.session.devices;
    final error = d.lastError.value[p.device.id];
    final last = d.lastSync.value[p.device.id];
    return ListTile(
      key: Key('devices.peer.${p.device.id}'),
      contentPadding: padding,
      leading: Icon(p.web.isEmpty ? Icons.devices_other : Icons.dns),
      title: Text(p.device.name),
      subtitle: Text(
        [
          p.device.platform,
          if (error != null)
            l10n.devicesFailed(error)
          else if (last != null)
            l10n.devicesLastSync(DateFormat.Hm(l10n.localeName).format(last)),
        ].join(' · '),
        style: error == null ? null : TextStyle(color: theme.colorScheme.error),
      ),
      trailing: PopupMenuButton<VoidCallback>(
        key: Key('devices.peerMenu.${p.device.id}'),
        onSelected: (action) => action(),
        itemBuilder: (_) => [
          PopupMenuItem(
            key: Key('devices.syncNow.${p.device.id}'),
            value: () => _syncNow(p),
            child: Text(l10n.devicesSyncNow),
          ),
          PopupMenuItem(
            key: Key('devices.forget.${p.device.id}'),
            value: () => _forget(p),
            child: Text(l10n.devicesForget),
          ),
        ],
      ),
    );
  }
}

/// The server's pairing command, exactly as docs/INSTALL.md writes it (its generic state folder, the front name as a
/// placeholder the user fills in); nothing of a real setup is in the app.
const hostPairCommand =
    'gerdtv-host pair --dir /var/lib/gerdtv --front https://<front name>';

/// The host's setup in order, as the host's card shows it without a paired host: what runs on the server and what
/// here. Step 2 names the nearby list's heading, where the host shows while its `pair` runs.
class _HostSteps extends StatelessWidget {
  const _HostSteps({required this.l10n});
  final AppLocalizations l10n;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    Widget step(int n, String text) => Padding(
      padding: const EdgeInsets.only(top: Tokens.space),
      child: Text('$n. $text'),
    );
    return Column(
      key: const Key('devices.host.steps'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        step(1, l10n.devicesHostStep1),
        // The command to copy, in a monospace box (long: it wraps rather than scrolls).
        Container(
          margin: const EdgeInsets.only(top: Tokens.space / 2),
          padding: const EdgeInsets.only(left: Tokens.space * 1.5),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(Tokens.radius / 2),
          ),
          child: Row(
            children: [
              Expanded(
                child: SelectableText(
                  hostPairCommand,
                  key: const Key('devices.host.command'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    fontFamilyFallback: const ['Menlo', 'Consolas'],
                  ),
                ),
              ),
              IconButton(
                key: const Key('devices.host.copy'),
                tooltip: l10n.webCopy,
                icon: const Icon(Icons.copy),
                onPressed: () => Clipboard.setData(
                  const ClipboardData(text: hostPairCommand),
                ),
              ),
            ],
          ),
        ),
        step(2, l10n.devicesHostStep2(l10n.devicesNearby)),
        step(3, l10n.devicesHostStep3),
        const SizedBox(height: Tokens.space),
        Text(l10n.devicesHostThen),
      ],
    );
  }
}

/// The other device answered: who it is, and nothing sent before Sync. Also the page the camera's link opens.
class PairConfirmScreen extends StatefulWidget {
  const PairConfirmScreen({
    super.key,
    required this.session,
    required this.connection,
    required this.addr,
  });
  final Session session;
  final PairConnection connection;
  final String addr;

  @override
  State<PairConfirmScreen> createState() => _PairConfirmScreenState();
}

class _PairConfirmScreenState extends State<PairConfirmScreen> {
  bool _busy = false;
  String? _error;

  Future<void> _sync() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.session.devices.exchange(
        widget.connection,
        addr: widget.addr,
      );
      if (mounted) Navigator.of(context).pop();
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
    final peer = widget.connection.peer();
    return Scaffold(
      appBar: AppBar(title: Text(l10n.devicesTitle)),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Padding(
            padding: const EdgeInsets.all(Tokens.space * 3),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.devicesConfirm(peer.name, peer.platform),
                  key: const Key('devices.confirm'),
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: Tokens.space * 2),
                Text(l10n.devicesConfirmBody),
                const SizedBox(height: Tokens.space * 3),
                ButtonRow(
                  children: [
                    FilledButton(
                      key: const Key('devices.sync'),
                      onPressed: _busy ? null : _sync,
                      child: Text(l10n.devicesSync),
                    ),
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => Navigator.of(context).pop(),
                      child: Text(l10n.cancel),
                    ),
                  ],
                ),
                if (_busy) const LinearProgressIndicator(),
                if (_error != null)
                  Text(
                    l10n.devicesFailed(_error!),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// This device's pairing code while it listens ([Devices.startPairing] gave [qr]): the QR for a phone's camera, the
/// code to type on the other device, and this device's name, on a [CodeCard]. A new code (the old one was used) or a
/// relay found later (a host announced itself) changes the QR too.
class PairCodeView extends StatelessWidget {
  const PairCodeView({super.key, required this.session, required this.qr});
  final Session session;
  final String qr;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final d = session.devices;
    return ListenableBuilder(
      listenable: Listenable.merge([d.code, d.relay]),
      builder: (context, _) => CodeCard(
        qr: d.qrText() ?? qr,
        code: d.code.value ?? '',
        codeKey: const Key('devices.code'),
        caption: '${d.me.name} · ${l10n.devicesWaiting}',
      ),
    );
  }
}

/// A code to type on another device as the page's main thing (owner decision: what gets typed is the biggest text):
/// an accent-tinted card (the user's accent; the scheme is seeded from it) with the QR for a phone's camera, the code
/// large with Copy, and a caption. One widget for the pairing code (welcome, Devices & sync) and the web player's
/// login code. Fixed to the QR's width: the caption wraps instead of widening the card (a long host name overflowed
/// CI's 800 px window). [placeholder] stands in for QR and code until there is one (the welcome screen's spinner).
class CodeCard extends StatelessWidget {
  const CodeCard({
    super.key,
    this.qr,
    this.code,
    this.codeKey,
    this.copyText,
    this.caption,
    this.placeholder,
  });
  final String? qr;
  final String? code;
  final Key? codeKey; // the code's text, for tests
  final String?
  copyText; // what Copy puts on the clipboard; the code by default
  final String? caption;
  final Widget? placeholder;

  /// The QR's side; the card is this plus its padding wide.
  static const qrSize = 220.0;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final code = this.code;
    return SizedBox(
      width: qrSize + Tokens.space * 4,
      child: Card(
        elevation: 0,
        margin: EdgeInsets.zero,
        color: scheme.primaryContainer.withValues(alpha: 0.35),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Tokens.radius * 1.5),
          side: BorderSide(color: scheme.primary.withValues(alpha: 0.6)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(Tokens.space * 2),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (qr case final qr?)
                QrView(text: qr, size: qrSize)
              else if (placeholder case final p?)
                SizedBox.square(
                  dimension: qrSize,
                  child: Center(child: p),
                ),
              if (code != null && code.isNotEmpty) ...[
                const SizedBox(height: Tokens.space * 2),
                Row(
                  children: [
                    Expanded(
                      child: SelectableText(
                        code,
                        key: codeKey,
                        style: theme.textTheme.headlineMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          letterSpacing: 2,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const Key('code.copy'),
                      tooltip: l10n.webCopy,
                      icon: const Icon(Icons.copy),
                      onPressed: () => Clipboard.setData(
                        ClipboardData(text: copyText ?? code),
                      ),
                    ),
                  ],
                ),
              ],
              if (caption case final c?)
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.space / 2),
                  child: Text(
                    c,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The gerdTV devices this one finds on the network (searched on open; with [hidePaired] those already paired are
/// left out, they sync from their row), the Mac's webcam scan, and for a picked device its code field; Next connects and opens
/// [PairConfirmScreen], which shows who answered before anything is sent. Errors go to [onStatus] (the page shows
/// them on top).
class NearbyDevices extends StatefulWidget {
  const NearbyDevices({
    super.key,
    required this.session,
    required this.onStatus,
    this.hidePaired = false,
  });
  final Session session;
  final ValueChanged<String?> onStatus;

  /// Devices & sync hides paired devices here (they have their rows there). The welcome screen has no such rows, so
  /// it keeps them: a device paired by a sync that brought no provider (or a profile that couldn't open) must stay
  /// reachable from it for another try.
  final bool hidePaired;

  @override
  State<NearbyDevices> createState() => _NearbyDevicesState();
}

class _NearbyDevicesState extends State<NearbyDevices> {
  /// Rounds of mDNS while this list is open (nearby_search.dart says why one round misses devices).
  late final _search = NearbySearch<FoundDevice>(
    widget.session.devices.discover,
    (f) => f.device.id,
  );

  /// The device picked from the list, waiting for its code.
  FoundDevice? _picked;
  final _code = TextEditingController();

  @override
  void initState() {
    super.initState();
    unawaited(_search.start());
  }

  @override
  void dispose() {
    _code.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final picked = _picked!;
    final l10n = AppLocalizations.of(context);
    widget.onStatus(null);
    try {
      final c = await widget.session.devices.connectCode(
        picked.addr,
        _code.text,
      );
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PairConfirmScreen(
            session: widget.session,
            connection: c,
            addr: picked.addr,
          ),
        ),
      );
      if (mounted) {
        setState(() {
          _picked = null;
          _code.clear();
        });
      }
    } catch (e) {
      if (mounted) widget.onStatus(l10n.devicesFailed('$e'));
    }
  }

  /// The webcam's QR: a pairing link opens its confirmation (as the system camera's link does); anything else says so.
  Future<void> _scan(AppLocalizations l10n) async {
    final text = await PlatformBridge.scanQr(l10n.devicesScanCamera);
    if (text == null || !mounted) return; // closed, or no camera
    if (!widget.session.devices.openLink(text)) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l10n.devicesScanNotCode)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        _search.found,
        _search.searching,
        widget.session.devices.peers,
      ]),
      builder: (context, _) => _list(l10n),
    );
  }

  Widget _list(AppLocalizations l10n) {
    // With [hidePaired] a paired device drops out (owner decision); forgotten, it shows again (the search keeps what
    // answered).
    final paired = {
      if (widget.hidePaired)
        for (final p in widget.session.devices.peers.value) p.device.id,
    };
    final found = _search.found.value
        ?.where((f) => !paired.contains(f.device.id))
        .toList();
    final searching = _search.searching.value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The Mac has no system camera that opens links: its webcam scans the other device's QR here.
        if (PlatformBridge.canScanQr)
          ListTile(
            key: const Key('devices.scan'),
            leading: const Icon(Icons.qr_code_scanner),
            title: Text(l10n.devicesScanCamera),
            onTap: () => _scan(l10n),
          ),
        if (searching) const LinearProgressIndicator(),
        for (final f in found ?? const <FoundDevice>[])
          ListTile(
            key: Key('devices.found.${f.device.id}'),
            leading: const Icon(Icons.devices_other),
            title: Text(f.device.name),
            subtitle: Text(f.device.platform),
            selected: _picked?.device.id == f.device.id,
            onTap: () => setState(() => _picked = f),
          ),
        if (found != null && found.isEmpty && !searching)
          ListTile(title: Text(l10n.devicesNoneFound)),
        if (_picked != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.space * 2),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('devices.codeField'),
                    controller: _code,
                    autofocus: true,
                    autocorrect: false,
                    // Six digits: the number pad (a TV remote's too).
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: l10n.devicesEnterCode(_picked!.device.name),
                    ),
                    onSubmitted: (_) => _connect(),
                  ),
                ),
                const SizedBox(width: Tokens.space),
                FilledButton(
                  key: const Key('devices.connect'),
                  onPressed: _connect,
                  child: Text(l10n.devicesNext),
                ),
              ],
            ),
          ),
        ListTile(
          key: const Key('devices.search'),
          leading: const Icon(Icons.refresh),
          title: Text(l10n.devicesSearch),
          subtitle: Text(l10n.devicesScanHint),
          enabled: !searching,
          onTap: _search.start,
        ),
      ],
    );
  }
}

/// The relay address (the user's gerdTV host's front address) for pairing and syncing with devices on other
/// networks. Usually found by itself (a paired host, or a host announcing itself at home), so the field shows the
/// one in use; a typed one wins, empty goes back to the automatic one. Saved with its Save button or Enter.
class RelayField extends StatelessWidget {
  const RelayField({super.key, required this.session});
  final Session session;

  String? _save(String v, AppLocalizations l10n) {
    // The same check as the provider's server address (setup_screen.dart); empty is allowed here.
    final error = v.isEmpty ? null : checkUrl(v, l10n);
    if (error == null) session.devices.setTypedRelay(v);
    return error;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final d = session.devices;
    return ValueListenableBuilder<String?>(
      valueListenable: d.relay,
      builder: (context, relay, _) => SaveTextField(
        id: 'devices.relay',
        saved: d.typedRelay,
        keyboardType: TextInputType.url,
        decoration: InputDecoration(
          labelText: l10n.relayAddress,
          hintText: 'https://tv.example.org',
          helperText: relay != null && d.typedRelay.isEmpty
              ? l10n.relayFound(relay)
              : l10n.relayHint,
          helperMaxLines: 3,
        ),
        onSave: (v) => _save(v, l10n),
      ),
    );
  }
}

/// The camera's pairing link: connects (the code is in the link) and asks before sending.
Future<void> openPairLink(Session session, PairLink link) async {
  final nav = session.navigatorKey.currentState;
  if (nav == null) return;
  try {
    final c = await session.devices.connectCode(
      link.addr,
      link.code,
      relayWeb: link.relayWeb,
      bell: link.bell,
    );
    await nav.push(
      MaterialPageRoute<void>(
        builder: (_) =>
            PairConfirmScreen(session: session, connection: c, addr: link.addr),
      ),
    );
  } catch (e) {
    session.devices.fail('$e');
  }
}

/// A QR code, black modules on white with the standard quiet zone (4 modules), drawn from the core's matrix.
class QrView extends StatelessWidget {
  const QrView({super.key, required this.text, required this.size});
  final String text;
  final double size;

  @override
  Widget build(BuildContext context) {
    final qr = pairQr(text: text);
    return Semantics(
      label: 'QR',
      child: CustomPaint(
        key: const Key('devices.qr'),
        size: Size.square(size),
        painter: _QrPainter(qr),
      ),
    );
  }
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.qr);
  final QrInfo qr;

  @override
  void paint(Canvas canvas, Size size) {
    const quiet = 4;
    final n = qr.width + quiet * 2;
    final cell = size.width / n;
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = const Color(0xFFFFFFFF),
    );
    final dark = Paint()..color = const Color(0xFF000000);
    for (var y = 0; y < qr.width; y++) {
      for (var x = 0; x < qr.width; x++) {
        if (qr.modules[y * qr.width + x]) {
          canvas.drawRect(
            Rect.fromLTWH((x + quiet) * cell, (y + quiet) * cell, cell, cell),
            dark,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.qr.modules != qr.modules;
}
