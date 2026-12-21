// The bar over the sections while the provider can't be reached (services/online.dart): what still works, and Retry.
// It says "can't be reached", not "you are offline": the provider's server may be the one that is down.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../theme.dart';
import 'downloads_screen.dart' show openDownloads;

class OfflineBar extends StatelessWidget {
  const OfflineBar({super.key, required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([session.online.offline, session.downloads]),
      builder: (context, _) => !session.online.offline.value
          ? const SizedBox.shrink()
          : MaterialBanner(
              key: const Key('offline.bar'),
              padding: const EdgeInsets.all(Tokens.space),
              leading: const Icon(Icons.cloud_off),
              content: Text(l10n.offline),
              actions: [
                TextButton(
                  key: const Key('offline.retry'),
                  onPressed: () => unawaited(session.online.check()),
                  child: Text(l10n.retry),
                ),
                if (session.downloads.all.isNotEmpty)
                  TextButton(
                    key: const Key('offline.downloads'),
                    onPressed: () => openDownloads(context, session),
                    child: Text(l10n.downloads),
                  ),
              ],
            ),
    );
  }
}
