// How gerdTV tells about a new version by itself (owner decision: a dot, no bar and no dialog): a dot on every way to
// Settings ([UpdateDot]), and the update as the first row there ([UpdateTile]) with the one step this platform can take
// (services/updater.dart has the flow): macOS Install and restart (without it, the update goes in when gerdTV quits),
// Android Install (the system's installer), Linux Show in folder, iPhone and iPad the IPA itself. Until the file is
// fetched the step fetches it first. The dot stays until the new version runs.
// It was a bar under the app: Apple's tab bar is a native view fixed to the screen's bottom edge, so it covered the bar
// on iPhones, and a TV's remote couldn't reach it.

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../glass.dart';
import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../services/updater.dart';
import '../theme.dart';
import 'update_settings.dart' show openOrShow;

/// [child] (the icon of a way to Settings) with a dot while an update is out.
class UpdateDot extends StatelessWidget {
  const UpdateDot({super.key, required this.session, required this.child});
  final Session session;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: session.updater.available,
    builder: (context, update, _) => Badge(
      key: update == null ? null : const Key('update.dot'),
      isLabelVisible: update != null,
      smallSize: 10,
      // The dot is only a colour: a screen reader hears what it means.
      child: Semantics(
        label: update == null
            ? null
            : AppLocalizations.of(context).updateAvailable(update.version),
        child: child,
      ),
    ),
  );
}

/// The round way to Settings where they are no section of their own (phones, the iPad), with the [UpdateDot].
/// [glass]: on a pane of its own, over a picture. Flutter's glass, not Apple's: on Home it scrolls away with the page,
/// and a native pane would follow a frame late.
class SettingsButton extends StatelessWidget {
  const SettingsButton({super.key, required this.session, this.glass = false});
  final Session session;
  final bool glass;

  @override
  Widget build(BuildContext context) {
    final button = IconButton(
      tooltip: AppLocalizations.of(context).navSettings,
      icon: UpdateDot(
        session: session,
        child: const Icon(Icons.settings_outlined),
      ),
      onPressed: () => session.showSettings?.call(),
    );
    return glass ? Glass(borderRadius: Glass.pill, child: button) : button;
  }
}

/// The first row of Settings while an update is out: a tap (OK) takes the platform's step.
class UpdateTile extends StatelessWidget {
  const UpdateTile({super.key, required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) {
    final u = session.updater;
    return ListenableBuilder(
      listenable: Listenable.merge([u.available, u.file, u.busy]),
      builder: (context, _) {
        final update = u.available.value;
        if (update == null) return const SizedBox.shrink();
        final l10n = AppLocalizations.of(context);
        final scheme = Theme.of(context).colorScheme;
        final file = u.file.value;
        final busy = u.busy.value;
        final (String step, VoidCallback action) = switch (updatePlatform) {
          'ios' => (l10n.updateIpa, () => openOrShow(context, update.url)),
          _ when file == null => (
            busy ? l10n.updateDownloading : l10n.updateDownload,
            u.auto,
          ),
          'macos' => (l10n.updateInstallRestart, u.install),
          'android' => (l10n.updateInstall, u.install),
          _ => (l10n.updateShowFolder, u.showFolder),
        };
        return Padding(
          padding: const EdgeInsets.all(Tokens.space),
          // A Material of its own: the tile's colour and its focus are painted on it.
          child: Material(
            color: scheme.primaryContainer,
            borderRadius: BorderRadius.circular(Tokens.radius),
            clipBehavior: Clip.antiAlias,
            child: ListTile(
              key: const Key('update.tile'),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: Tokens.space,
              ),
              iconColor: scheme.onPrimaryContainer,
              textColor: scheme.onPrimaryContainer,
              leading: const Icon(Icons.system_update),
              title: Text(
                // macOS with the file armed: it goes in at the next quit even without a tap.
                Platform.isMacOS && file != null
                    ? l10n.updateOnQuit(update.version)
                    : l10n.updateAvailable(update.version),
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                step,
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
              // Not null while busy: a tile without a tap loses the remote's focus.
              onTap: busy ? () {} : action,
            ),
          ),
        );
      },
    );
  }
}
