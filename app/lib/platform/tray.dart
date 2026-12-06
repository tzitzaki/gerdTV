// The Linux tray, the counterpart of the Mac's menu bar mode (same setting, platform/menu_bar.dart): an icon with a
// menu (Open, Play/Pause, Stop, Quit) through tray_manager (a StatusNotifierItem over D-Bus), and closing the window
// hides gerdTV there while playback goes on. The hiding itself is native (linux/runner/my_application.cc) and happens
// only while a tray host listens, so without one (plain GNOME) closing quits as before.
// Debugging: no icon although the mode is on means no tray host (see the gdbus call in my_application.cc), or
// TrayIcon.create failed (nativeapi's log on stderr).

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart';

import 'platform_bridge.dart';

TrayIcon? _icon;

/// Turns the tray on or off (at start and when the setting changes; Linux only). [labels]: menuBarLabels;
/// [png]: the app's logo; [onAction]: "toggle" or "stop" (the Mac menu's actions; open and quit are handled here).
Future<void> applyTray(
  bool on, {
  required Map<String, String> labels,
  required Uint8List png,
  required void Function(String action) onAction,
}) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.linux) return;
  try {
    await PlatformBridge.channel.invokeMethod('setTray', {'enabled': on});
  } on MissingPluginException {
    return; // tests
  }
  if (!on) {
    _icon?.setVisible(false);
    return;
  }
  final icon = _icon ??= TrayIcon.create();
  if (icon == null) return;
  icon.icon = Image.fromBase64(base64Encode(png));
  icon.setTooltip('gerdTV');
  final menu = Menu.create();
  if (menu == null) return;
  void entry(String key, VoidCallback action) {
    final item = MenuItem.createWithLabelAndType(
      labels[key] ?? key,
      MenuItemType.normal,
    );
    if (item == null) return;
    item.addListener((e) {
      if (e is MenuItemClickedEvent) action();
    });
    menu.addItem(item);
  }

  entry('open', () => PlatformBridge.channel.invokeMethod('showWindow'));
  entry('toggle', () => onAction('toggle'));
  entry('stop', () => onAction('stop'));
  menu.addSeparator();
  entry('quit', () => PlatformBridge.channel.invokeMethod('quit'));
  icon.setContextMenu(menu);
  // Linux panels open the exported menu themselves; a trigger other than none lets them.
  icon.setContextMenuTrigger(ContextMenuTrigger.clicked);
  icon.setVisible(true);
}
