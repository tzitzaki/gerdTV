// macOS menu bar mode (owner request): with it on, closing the window or quitting from the Dock hides gerdTV into
// the menu bar and playback goes on; the menu bar item opens it again, pauses or plays, stops, or quits for real.
// The native side is MenuBar in macos/Runner/MainFlutterWindow.swift; this file holds the setting (app-wide, on by
// default) and the labels, which Dart translates. Above Open the menu lists channels (favourites, then recently
// watched, with what's on, as of the last change to either or to playback); a click opens the window and plays it
// ("play:<key>" back to Dart).
// Debugging: no menu bar item on macOS means setMenuBar never arrived; MissingPluginException is swallowed only in
// tests and on other platforms.

import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../l10n/gen/app_localizations.dart';
import '../src/rust/api/library.dart';
import 'platform_bridge.dart';

/// The app-wide setting: "off" turns the mode off; anything else (or nothing) is on.
const settingMenuBar = 'menu_bar';

/// Whether the mode is on for this stored value.
bool menuBarOn(String? stored) => stored != 'off';

/// The labels of the menu bar's menu and of gerdTV's entries in the app's main menu (MainMenu in
/// MainFlutterWindow.swift), in the system's language (English when gerdTV doesn't have it).
Map<String, String> menuBarLabels(AppLocalizations l10n) => {
  'open': l10n.menuBarOpen,
  'toggle': l10n.menuBarPlayPause,
  'stop': l10n.stop,
  'quit': l10n.menuBarQuit,
  'settings': '${l10n.navSettings}…',
  'find': '${l10n.navSearch}…',
  'playback': l10n.settingsPlayback,
  'back10': l10n.remoteBack10,
  'fwd10': l10n.remoteForward10,
  'prev': l10n.remoteChannelDown,
  'next': l10n.remoteChannelUp,
};

/// How many channels the menu lists.
const menuBarMax = 10;

/// A channel in the menu: its key (sent back on a click), name and what's on (empty without a guide).
typedef MenuBarChannel = ({String key, String title, String subtitle});

/// The menu's channels: [favourites] first, then [recent], each once, at most [menuBarMax].
List<ItemInfo> menuBarPicks(List<ItemInfo> favourites, List<ItemInfo> recent) {
  final seen = <String>{};
  return [
    for (final c in [...favourites, ...recent])
      if (seen.add(c.key)) c,
  ].take(menuBarMax).toList();
}

/// When the menu's what's-on goes stale: the earliest end of the programmes it lists, or start of the next one on a
/// channel in a gap, a second later (the guide has the next one by then); null when nothing is ahead.
Duration? menuBarRefreshIn(List<NowNext> nowNext, DateTime now) {
  final t = now.millisecondsSinceEpoch ~/ 1000;
  final ends = [
    for (final n in nowNext)
      if (n.now case final p? when p.stop > t)
        p.stop
      else if (n.next case final p? when p.start > t)
        p.start,
  ];
  if (ends.isEmpty) return null;
  return Duration(seconds: ends.reduce((a, b) => a < b ? a : b) - t + 1);
}

/// The app's strings in the system's language (English when gerdTV doesn't have it): for native menus and the app
/// icon's quick actions, which show outside the app's own locale.
AppLocalizations systemL10n() {
  for (final locale in PlatformDispatcher.instance.locales) {
    if (AppLocalizations.supportedLocales.any(
      (s) => s.languageCode == locale.languageCode,
    )) {
      return lookupAppLocalizations(Locale(locale.languageCode));
    }
  }
  return lookupAppLocalizations(const Locale('en'));
}

/// Tells macOS whether the mode is on (call at start and when the setting changes); elsewhere nothing happens.
Future<void> applyMenuBar(
  bool on, {
  List<MenuBarChannel> channels = const [],
}) async {
  if (defaultTargetPlatform != TargetPlatform.macOS) return;
  try {
    await PlatformBridge.channel.invokeMethod('setMenuBar', {
      'enabled': on,
      'labels': menuBarLabels(systemL10n()),
      'channels': [
        for (final c in channels)
          {'key': c.key, 'title': c.title, 'subtitle': c.subtitle},
      ],
    });
  } on MissingPluginException {
    // Tests.
  }
}
