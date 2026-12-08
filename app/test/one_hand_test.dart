// New, because nothing owned one-hand use (owner decision, docs/DESIGN.md): on a phone (iOS, Android below the wide
// layout) held in the right hand a row of buttons sits at the right edge with its main button rightmost; left-handed
// (Settings → Appearance → One-hand use), on wide windows and on desktop it stays left-aligned, main first. thumbRow
// serves media_kit's player bars, ButtonRow the pages and forms. The search field moves to the bottom only on a phone
// set to it (searchAndBody). Extended: a phone turned sideways is still held in one hand (Reach.handheld), a TV whose
// short side is phone-sized is not; the Settings switch moves the buttons at once, on the page already open.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';
import 'support/memory_secrets.dart';

/// [platform] at [width] px, with the one-hand settings, showing [child].
Future<void> pumpAt(
  WidgetTester tester,
  TargetPlatform platform,
  double width,
  Widget child, {
  double height = 800,
  bool leftHand = false,
  bool searchBottom = false,
  bool tv = false,
}) async {
  debugDefaultTargetPlatformOverride = platform;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    TvScope(
      tv: tv,
      child: MaterialApp(
        home: Reach(
          leftHand: leftHand,
          searchBottom: searchBottom,
          child: Scaffold(body: child),
        ),
      ),
    ),
  );
}

void main() {
  for (final (platform, width, height, leftHand, tv, right) in [
    (TargetPlatform.iOS, 390.0, 800.0, false, false, true),
    (TargetPlatform.android, 390.0, 800.0, false, false, true),
    (TargetPlatform.android, 390.0, 800.0, true, false, false), // left-handed
    (TargetPlatform.iOS, 852.0, 393.0, false, false, true), // a phone sideways
    (TargetPlatform.iOS, 852.0, 393.0, true, false, false), // ... left-handed
    (TargetPlatform.android, 1024.0, 800.0, false, false, false), // tablet
    (TargetPlatform.android, 960.0, 540.0, false, true, false), // TV at 1080p
    (TargetPlatform.macOS, 390.0, 800.0, false, false, false), // narrow window
  ]) {
    testWidgets('buttons on ${platform.name} at $width×$height'
        '${leftHand ? ', left hand' : ''}${tv ? ', TV' : ''}: '
        '${right ? 'right, main rightmost' : 'left, main first'}', (
      tester,
    ) async {
      await pumpAt(
        tester,
        platform,
        width,
        height: height,
        leftHand: leftHand,
        tv: tv,
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ButtonRow(
              children: [
                FilledButton(onPressed: () {}, child: const Text('Main')),
                OutlinedButton(onPressed: () {}, child: const Text('Other')),
              ],
            ),
            Builder(
              builder: (context) => Row(
                children: thumbRow(context, const [Text('A'), Text('B')]),
              ),
            ),
          ],
        ),
      );
      final main = tester.getRect(find.widgetWithText(FilledButton, 'Main'));
      final other = tester.getRect(
        find.widgetWithText(OutlinedButton, 'Other'),
      );
      final a = tester.getRect(find.text('A'));
      final b = tester.getRect(find.text('B'));
      if (right) {
        expect(main.right, width, reason: 'main button at the right edge');
        expect(other.right, lessThan(main.left));
        expect(a.left, greaterThan(b.left), reason: 'player bar mirrored');
      } else {
        expect(main.left, 0, reason: 'main button at the left edge');
        expect(other.left, greaterThan(main.right));
        expect(a.left, lessThan(b.left));
      }
    });
  }

  for (final (platform, width, searchBottom, bottom) in [
    (TargetPlatform.iOS, 390.0, false, false),
    (TargetPlatform.iOS, 390.0, true, true),
    (TargetPlatform.android, 390.0, true, true),
    (
      TargetPlatform.android,
      1024.0,
      true,
      false,
    ), // tablet or TV: always on top
  ]) {
    testWidgets('search on ${platform.name} at $width px'
        '${searchBottom ? ', set to the bottom' : ''}: '
        '${bottom ? 'bottom' : 'top'}', (tester) async {
      await pumpAt(
        tester,
        platform,
        width,
        searchBottom: searchBottom,
        Builder(
          builder: (context) => Column(
            children: searchAndBody(
              context,
              search: const TextField(key: Key('search')),
              body: const Text('body'),
            ),
          ),
        ),
      );
      final search = tester.getRect(find.byKey(const Key('search')));
      final body = tester.getRect(find.text('body'));
      expect(search.top > body.top, bottom);
    });
  }

  // The Settings switch (session.setReach, what its tile calls) reaches the page already open, without a restart:
  // Reach sits in the app's builder, above every route.
  testWidgets('the left-handed switch moves the buttons at once', (
    tester,
  ) async {
    useFakeCore();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final session = Session(secrets: MemorySecrets(), appDir: '/nonexistent');
    await tester.pumpWidget(GerdTvApp(session: session));
    unawaited(
      session.navigatorKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            body: ButtonRow(
              children: [
                FilledButton(onPressed: () {}, child: const Text('Main')),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Rect main() => tester.getRect(find.widgetWithText(FilledButton, 'Main'));
    expect(main().right, 390, reason: 'right hand: at the right edge');
    await session.setReach(leftHand: true, searchBottom: false);
    await tester.pump();
    expect(main().left, 0, reason: 'left hand: at the left edge');
  });
}
