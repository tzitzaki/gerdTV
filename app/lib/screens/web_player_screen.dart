// Settings → Devices, the Web player card (with a paired gerdTV host; gerdtv-host serves the page): a one-time login link
// for any browser (QR and copy; it works once, for 10 minutes), and the open web sessions with End. The requests are
// sealed with the pairing key and go to the host's front door (core: pairing.rs app_request), so this works away
// from home too.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../src/rust/api/pairing.dart';
import '../theme.dart';
import 'devices_screen.dart';

/// The web player's card content for one paired host; its sessions load when the card opens.
class WebPlayerPanel extends StatefulWidget {
  const WebPlayerPanel({super.key, required this.session, required this.host});
  final Session session;

  /// The paired host (its `web` is the front door).
  final PeerInfo host;

  @override
  State<WebPlayerPanel> createState() => _WebPlayerPanelState();
}

class _WebPlayerPanelState extends State<WebPlayerPanel> {
  String? _link;
  List<WebSessionInfo>? _sessions;
  String? _error;
  bool _busy = false;

  String get _me => widget.session.devices.me.id;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSessions());
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await f();
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _makeLink() => _run(() async {
    _link = await hostLink(meId: _me, peer: widget.host);
  });

  Future<void> _loadSessions() => _run(() async {
    _sessions = await hostSessions(meId: _me, peer: widget.host);
  });

  Future<void> _end(WebSessionInfo s) => _run(() async {
    await hostEndSession(meId: _me, peer: widget.host, id: s.id);
    _sessions = await hostSessions(meId: _me, peer: widget.host);
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    String time(int unix) {
      final t = DateTime.fromMillisecondsSinceEpoch(unix * 1000);
      return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.space * 2,
        0,
        Tokens.space * 2,
        Tokens.space * 2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.host.web, style: theme.textTheme.bodySmall),
          const SizedBox(height: Tokens.space * 2),
          FilledButton(
            key: const Key('web.makeLink'),
            onPressed: _busy ? null : _makeLink,
            child: Text(l10n.webMakeLink),
          ),
          const SizedBox(height: Tokens.space),
          Text(l10n.webLinkHint),
          // The code is what gets typed on the front door's page, so it's the big text; Copy takes the whole link
          // (to paste in a browser), shown small under it. The host's link ends in 6 digits (gerdtv-host
          // `Auth::new_link`), shown as "123 456" to read and type; the page takes it with or without the space.
          if (_link case final link?) ...[
            const SizedBox(height: Tokens.space * 2),
            CodeCard(
              qr: link,
              code: Uri.tryParse(link)?.pathSegments.lastOrNull
                  ?.replaceFirstMapped(
                    RegExp(r'^(\d{3})(\d{3})$'),
                    (m) => '${m[1]} ${m[2]}',
                  ),
              codeKey: const Key('web.code'),
              copyText: link,
              caption: link,
            ),
          ],
          if (_busy) const LinearProgressIndicator(),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.space),
              child: Text(
                l10n.devicesFailed(_error!),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          const SizedBox(height: Tokens.space * 3),
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.webSessions,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              IconButton(
                tooltip: l10n.devicesSearch,
                icon: const Icon(Icons.refresh),
                onPressed: _busy ? null : _loadSessions,
              ),
            ],
          ),
          if (_sessions != null && _sessions!.isEmpty) Text(l10n.webNoSessions),
          for (final s in _sessions ?? const <WebSessionInfo>[])
            ListTile(
              key: Key('web.session.${s.id}'),
              leading: const Icon(Icons.public),
              title: Text(s.agent.isEmpty ? '?' : s.agent, maxLines: 2),
              subtitle: Text(l10n.webUntil(time(s.expires))),
              trailing: TextButton(
                onPressed: _busy ? null : () => _end(s),
                child: Text(l10n.webEnd),
              ),
            ),
        ],
      ),
    );
  }
}
