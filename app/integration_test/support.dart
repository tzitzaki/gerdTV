// Shared by the integration tests: the mock panel's address, in-memory secrets, and waiting in real time.
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/src/rust/api/library.dart' show setPlutoBootUrl;
import 'package:gerdtv/src/rust/api/mediathek.dart' show setMediathekBase;
import 'package:gerdtv/src/rust/frb_generated.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart' show Video;

// The one in-memory Secrets, shared with the widget tests.
export '../test/support/memory_secrets.dart';

const mockXc = String.fromEnvironment('GERDTV_MOCK_XC');

/// Loads the core for a test file. Pluto TV (free TV, gerdtv_core::free) is pointed at the mock panel, which refuses
/// it: the tests' catalogue and guide sources stay the mock's, and no test reaches Pluto over the network. The Mediathek's
/// broadcasters are the panel's too (testkit mock_catalogue.rs).
Future<void> initCore() async {
  await RustLib.init();
  setPlutoBootUrl(url: '$mockXc/no-pluto');
  setMediathekBase(url: mockXc);
}

/// The testkit's fault server (the mock panel's streams come from it): [control] sets its faults
/// (`/_fault/set?kind=…`, `/_fault/cut`; crates/gerdtv-testkit/src/fault.rs).
const faultServer = String.fromEnvironment('GERDTV_FAULT_SERVER');

Future<void> control(String path) async {
  final client = HttpClient();
  final res = await (await client.getUrl(Uri.parse('$faultServer$path')))
      .close();
  expect(res.statusCode, 200, reason: path);
  client.close();
}

/// One of the fault server's counters (`live_ts`, `faulted`, …: its /_stats lines). `faulted` > 0 shows a fault
/// set with [control] reached a stream (0: the stream came from another server, and the fault did nothing).
Future<int> faultStat(String key) async {
  final client = HttpClient();
  final res = await (await client.getUrl(Uri.parse('$faultServer/_stats')))
      .close();
  final body = await res.transform(const SystemEncoding().decoder).join();
  client.close();
  return int.parse(
    RegExp('^$key=(\\d+)\$', multiLine: true).firstMatch(body)!.group(1)!,
  );
}

/// Pumps frames in real time until [found] appears.
Future<void> waitFor(
  WidgetTester tester,
  Finder found, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final end = DateTime.now().add(timeout);
  while (found.evaluate().isEmpty) {
    if (DateTime.now().isAfter(end)) {
      // What was on screen instead (every tappable keyed widget, e.g. player.back or player.mini): a CI log of a
      // macOS-only hang otherwise only says what was missing.
      final shown = find
          .byWidgetPredicate((w) => w.key is ValueKey<String>)
          .hitTestable()
          .evaluate()
          .map((e) => (e.widget.key! as ValueKey<String>).value)
          .toSet();
      fail('timed out waiting for $found; on screen: ${shown.join(', ')}');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
  }
}

/// Waits until [found] can take a tap at its centre, then taps the first such match. Routes and sheets slide in (macOS from the right,
/// sheets from below): a widget that merely exists may still be outside the window, and the tap would miss.
Future<void> tapReady(WidgetTester tester, Finder found) async {
  await waitFor(tester, found.hitTestable());
  await tester.tap(found.hitTestable().first);
}

/// A player control: media_kit's bar and gerdTV's top bar show while the mouse moves over the picture (the top bar
/// fades 3 s after the last activity, ActivityScope), so the mouse moves first.
Future<void> tapControl(WidgetTester tester, Finder found) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  // On an upright phone the picture is only the top of the page.
  final picture = find.byType(Video);
  final centre = tester.getCenter(
    picture.evaluate().isEmpty ? find.byType(Scaffold).last : picture.last,
  );
  await mouse.addPointer(location: centre);
  await mouse.moveTo(centre + const Offset(5, 5));
  await tapReady(tester, found);
  await mouse.removePointer();
}

/// The CI's Mac can't bring the app to the front, so once a window changes its size to fullscreen macOS reports the app
/// inactive, and Flutter parks the keyboard focus until it is active again: keys then reach nothing. This makes it
/// active, as it is for a user, and the focus returns.
void toFront(WidgetTester tester) {
  debugPrint(
    'JOURNEY: ${tester.binding.lifecycleState}, '
    'focus ${FocusManager.instance.primaryFocus}',
  );
  const steps = [AppLifecycleState.inactive, AppLifecycleState.resumed];
  if (tester.binding.lifecycleState case final now?
      when now != AppLifecycleState.resumed) {
    for (final s in steps) {
      if (s != now) tester.binding.handleAppLifecycleStateChanged(s);
    }
  }
}

/// Desktop: Stop sits in media_kit's bar.
Future<void> tapStop(WidgetTester tester) =>
    tapControl(tester, find.byKey(const Key('player.stop')));
