// Desktop keyboard shortcuts dialog (`?` anywhere outside a text field, and Settings → About).
// Lists only the shortcuts that actually work on desktop, matching section_search.dart, BackKeys and player_screen.dart.
// Uses the typed character (`?`) rather than a key code so every keyboard layout works.

import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart'
    show HardwareKeyboard, KeyDownEvent, KeyEvent;
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../glass.dart';
import '../services/session.dart' show isDesktop;
import '../theme.dart';
import 'section_search.dart' show TypeToSearch;

bool _keyboardHelpOpen = false;

/// Opens the desktop keyboard shortcuts dialog; a second call while it is already open is a no-op.
Future<void> showKeyboardHelp(BuildContext context) async {
  if (_keyboardHelpOpen) return;
  _keyboardHelpOpen = true;
  try {
    await showGlassDialog<void>(
      context: context,
      builder: (_) => const KeyboardHelpDialog(),
    );
  } finally {
    _keyboardHelpOpen = false;
  }
}

/// Desktop-only global `?` binding wrapped around the app's navigator next to [BackKeys].
/// Ignored while a text field is focused ([TypeToSearch.editing]) so `?` types normally there.
class KeyboardHelpKeys extends StatelessWidget {
  const KeyboardHelpKeys({
    super.key,
    required this.navigator,
    required this.child,
  });

  final GlobalKey<NavigatorState> navigator;
  final Widget child;

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!isDesktop || e is! KeyDownEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    if (e.character != '?' || TypeToSearch.editing()) {
      return KeyEventResult.ignored;
    }
    final ctx = navigator.currentContext;
    if (ctx == null || !ctx.mounted) return KeyEventResult.ignored;
    unawaited(showKeyboardHelp(ctx));
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: _onKey,
    child: child,
  );
}

/// Plain scrollable dialog with two groups ("Everywhere" and "Player"), each row showing keycaps and its action.
class KeyboardHelpDialog extends StatelessWidget {
  const KeyboardHelpDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    // defaultTargetPlatform so widget tests can check both macOS (Cmd) and Linux (Ctrl).
    final mod = defaultTargetPlatform == TargetPlatform.macOS ? 'Cmd' : 'Ctrl';
    final everywhere = <(List<String>, String)>[
      (['/', '$mod+F'], l10n.keyboardHelpSearch),
      (['Esc'], l10n.keyboardHelpBack),
      (['?'], l10n.keyboardHelp),
    ];
    final player = <(List<String>, String)>[
      (['Space'], l10n.playerPlayPause),
      (['S'], l10n.keyboardHelpStop),
      (['F'], l10n.keyboardHelpFullscreen),
      (['P'], l10n.miniPlayer),
      (['M'], l10n.mute),
      (['I'], l10n.streamFacts),
      (['←', '→'], l10n.keyboardHelpSeek),
      (['J', 'L'], l10n.keyboardHelpSkip),
      (['↑', '↓'], l10n.keyboardHelpChannels),
      (['Enter'], l10n.keyboardHelpChannelList),
      (['Backspace'], l10n.lastChannel),
      (['0–9'], l10n.keyboardHelpChannelNumber),
      (['Esc'], l10n.keyboardHelpLeavePlayer),
    ];

    Widget group(String title, List<(List<String>, String)> rows) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionLabel(title),
        for (final (keys, label) in rows)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.space * 2,
              vertical: Tokens.space / 2,
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 136,
                  child: Wrap(
                    spacing: Tokens.space / 2,
                    runSpacing: Tokens.space / 2,
                    children: [for (final k in keys) _Keycap(k)],
                  ),
                ),
                const SizedBox(width: Tokens.space),
                Expanded(child: Text(label)),
              ],
            ),
          ),
      ],
    );

    return AlertDialog(
      key: const Key('keyboardHelp.dialog'),
      title: Text(l10n.keyboardHelp),
      contentPadding: const EdgeInsets.only(top: Tokens.space),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              group(l10n.keyboardHelpEverywhere, everywhere),
              group(l10n.keyboardHelpPlayer, player),
              const SizedBox(height: Tokens.space),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.close),
        ),
      ],
    );
  }
}

class _Keycap extends StatelessWidget {
  const _Keycap(this.label);
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        border: Border.all(color: scheme.outlineVariant),
        borderRadius: BorderRadius.circular(Tokens.radius / 2),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.space,
          vertical: Tokens.space / 4,
        ),
        child: Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
