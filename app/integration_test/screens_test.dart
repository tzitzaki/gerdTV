// The shared screen check (CLAUDE.md "Tests"): every screen, once per form factor (phone, desktop, TV), against
// the mock panel. Per screen: no exception (overflows are exceptions), no text below the readable size, no two
// texts drawn over each other (only what clipping leaves visible counts), and Tab moves focus only to controls
// inside the window; on TV the arrows alone reach every control Tab reaches, and none traps them (dpadReach). A screenshot of each screen goes to GERDTV_SCREENS_DIR (`just test-integration` sets
// ~/gerdTV-screens/<branch>/) for a look by eye.
// Debugging: a failure names the form factor and the screen; the screenshot shows the state it saw.
import 'dart:async' show unawaited;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/screens/browse_screen.dart' show ItemsScreen;
import 'package:gerdtv/screens/downloads_screen.dart';
import 'package:gerdtv/screens/guide_screen.dart' show GroupColumn;
import 'package:gerdtv/screens/guide_settings.dart';
import 'package:gerdtv/screens/library_screen.dart' show LibraryScreen;
import 'package:gerdtv/screens/list_modes.dart';
import 'package:gerdtv/screens/player_panel.dart' show PlayerTab;
import 'package:gerdtv/screens/mediathek_show.dart';
import 'package:gerdtv/screens/player_screen.dart';
import 'package:gerdtv/screens/title_rows.dart' show LibraryTile;
import 'package:gerdtv/screens/section_bar.dart';
import 'package:gerdtv/theme.dart';
import 'package:gerdtv/services/downloads.dart';
import 'package:gerdtv/services/mediathek.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/mediathek.dart' show mtSeries;
import 'package:gerdtv/src/rust/api/update.dart' show UpdateInfo;
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'support.dart';

const screensDir = String.fromEnvironment('GERDTV_SCREENS_DIR');

/// Logical sizes: a phone, a desktop window, and a 1080p TV at density 2 (the Shield).
const formFactors = {
  'phone': Size(390, 844),
  'desktop': Size(1280, 800),
  'tv': Size(960, 540),
};

/// Smallest readable text in logical pixels (Material's smallest style is 11; captions below that are a bug).
const minFontSize = 11.0;

final _boundary = GlobalKey();

/// Lets animations and async loads settle for a moment in real time (pumpAndSettle can't: progress indicators spin).
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// The visible texts: their window rects and smallest font size.
/// A render box's rect in window coordinates, cut to what its scrolling and clipping ancestors actually show (a
/// guide title that starts under the channel column is clipped there, not drawn over it).
Rect drawnRect(RenderBox box) {
  Rect global(RenderBox b) =>
      MatrixUtils.transformRect(b.getTransformTo(null), Offset.zero & b.size);
  var rect = global(box);
  for (RenderObject? p = box.parent; p != null; p = p.parent) {
    if (p is RenderBox &&
        p.hasSize &&
        (p is RenderAbstractViewport ||
            p is RenderClipRect ||
            p is RenderClipRRect)) {
      rect = rect.intersect(global(p));
    }
  }
  return rect;
}

List<(Rect, double, String)> visibleTexts(WidgetTester tester, Size window) {
  final out = <(Rect, double, String)>[];
  for (final e in find.byType(RichText).hitTestable().evaluate()) {
    final rp = e.renderObject! as RenderParagraph;
    if (!rp.attached || !rp.hasSize || rp.size.isEmpty) continue;
    final text = rp.text.toPlainText().trim();
    if (text.isEmpty) continue; // icons are glyphs in RichText too, but carry no plain text worth checking
    final rect = drawnRect(rp);
    if (rect.isEmpty || !(Offset.zero & window).overlaps(rect)) continue;
    var size = double.infinity;
    rp.text.visitChildren((span) {
      final f = span.style?.fontSize;
      if (f != null && f < size) size = f;
      return true;
    });
    // Icons (MaterialIcons font) are single private-use glyphs: not text.
    if (text.runes.length == 1 && text.runes.first >= 0xE000) continue;
    out.add((rect, rp.textScaler.scale(size), text));
  }
  return out;
}

Future<void> checkScreen(
  WidgetTester tester,
  String form,
  String screen,
  Size window,
) async {
  // From a clean start: focus left by the previous screen may sit in a text field the test scrolled away (on macOS a
  // Tab inside a text field goes to the system's text input instead of moving focus), or, on TV, in the menu, which
  // then lies open over the section by design.
  FocusManager.instance.primaryFocus?.unfocus();
  await settle(tester);
  final where = '$form / $screen';
  // First, so a failing check leaves the picture it failed on.
  await screenshot(tester, '$form-$screen');
  expect(
    tester.takeException(),
    isNull,
    reason: '$where: an exception (overflow?)',
  );
  final texts = visibleTexts(tester, window);
  expect(texts, isNotEmpty, reason: '$where: nothing readable on screen');
  for (final (_, size, text) in texts) {
    expect(
      size,
      greaterThanOrEqualTo(minFontSize),
      reason: '$where: "$text" is ${size}px',
    );
  }
  // TV: no text in the overscan margin, where a TV may crop it (TvScope.overscan).
  if (form == 'tv') {
    final safe = TvScope.overscan.deflateRect(Offset.zero & window);
    for (final (rect, _, text) in texts) {
      expect(
        safe.inflate(1).contains(rect.topLeft) &&
            safe.inflate(1).contains(rect.bottomRight),
        isTrue,
        reason: '$where: "$text" sits in the overscan margin ($rect)',
      );
    }
  }
  // Two texts drawn over each other: a layout that doesn't fit (rects shrunk by 1 px against touching neighbours).
  // The phone's page scrolls under the floating menu, whose glass blurs it: what lies under it is no second text.
  final capsule = find.byKey(const Key('nav.glass')).evaluate().firstOrNull;
  final glass = switch (capsule?.renderObject) {
    final RenderBox b => b.localToGlobal(Offset.zero) & b.size,
    _ => Rect.zero,
  };
  bool onMenu(Rect r) =>
      glass.contains(r.topLeft) && glass.contains(r.bottomRight);
  for (var i = 0; i < texts.length; i++) {
    for (var j = i + 1; j < texts.length; j++) {
      if (onMenu(texts[i].$1) != onMenu(texts[j].$1)) continue;
      final a = texts[i].$1.deflate(1), b = texts[j].$1.deflate(1);
      expect(
        a.overlaps(b),
        isFalse,
        reason: '$where: "${texts[i].$3}" overlaps "${texts[j].$3}"',
      );
    }
  }
  // Keyboard / D-pad: every Tab lands on a control inside the window (scrolled into view if needed).
  final seen = <FocusNode>{};
  for (var i = 0; i < 25; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump(const Duration(milliseconds: 50));
    final node = FocusManager.instance.primaryFocus;
    if (node == null || node.context == null || !seen.add(node)) continue;
    final box = node.context!.findRenderObject();
    if (box is! RenderBox || !box.hasSize) continue;
    final rect = MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
    if (!(Offset.zero & window).inflate(1).contains(rect.center)) {
      await screenshot(tester, '$form-$screen-focus');
      final owner =
          node.context!.findAncestorWidgetOfExactType<ListTile>() ??
          node.context!.findAncestorWidgetOfExactType<Card>() ??
          node.context!.widget;
      fail('$where: Tab ${i + 1} focused $owner at $rect, outside $window');
    }
  }
  expect(seen, isNotEmpty, reason: '$where: Tab reaches no control');
  // TV: the arrows alone reach the same controls (the player's arrows zap and seek: its keys have their own tests).
  if (form == 'tv' && !screen.startsWith('player')) {
    await dpadReach(
      tester,
      where,
      seen,
      // TV's group screens are Live TV's three panes: a group that keeps the focus shows its own channels (by
      // design), so a walk over the groups replaced the channels Tab saw. The walk stays in the channels; the
      // groups are walked on the live screen, and leaving the channels counts as a move that stayed.
      only: screen.startsWith('group-')
          ? (n) =>
                n.context?.findAncestorWidgetOfExactType<ItemsScreen>() != null
          : null,
    );
  }
  // Where the sweep ended on TV's menu, the menu stayed open over the section's left part (the next taps missed).
  final menu = find.byKey(const Key('tv.menu'));
  final last = FocusManager.instance.primaryFocus?.context;
  if (last != null &&
      menu.evaluate().isNotEmpty &&
      find
          .descendant(of: menu, matching: find.byWidget(last.widget))
          .evaluate()
          .isNotEmpty) {
    FocusManager.instance.primaryFocus?.unfocus();
    await settle(tester);
  }
}

/// The remote has no Tab: from the first control Tab reached, the four arrows reach every control Tab reached, and
/// none keeps the focus against all four (Appearance's slider took Up/Down, the remote was stuck in it). Depth first:
/// each control reached is tried at once, while it is still built (a long list recycles the rows it scrolled away),
/// and it stops once all are reached (every screen's sweep shares the test's 5 minutes).
/// [only]: the controls the walk keeps to (Tab's and the arrows'; an arrow out of them counts as staying).
/// Debugging: a miss names the control; a trap names the one that swallowed every arrow (a widget handling the keys
/// itself: give it DpadSlider or FieldDpadKeys' treatment).
Future<void> dpadReach(
  WidgetTester tester,
  String where,
  Set<FocusNode> tabbed, {
  bool Function(FocusNode)? only,
}) async {
  // Down and Right first: Tab went that way, so the depth-first walk meets its controls soonest.
  const arrows = [
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowLeft,
  ];
  // A row scrolled away is recycled: its node keeps a context that is deactivated, out of the tree (the test runs in
  // debug mode, where Element.debugIsActive tells). Or it is kept alive off screen: an InkWell keeps its row while a
  // highlight shows (the focus highlight fading out after the arrow left it), and the list paints it nowhere, through a
  // zero transform. Its place is NaN then, and focusing it again left the walk on a control the arrows can't leave
  // (CI, where the fade outlasts the next press).
  bool detached(FocusNode n) =>
      n.context == null || !(n.context! as Element).debugIsActive;
  bool gone(FocusNode n) {
    if (detached(n)) return true;
    RenderObject? child = n.context!.findRenderObject();
    for (var p = child?.parent; p != null; child = p, p = p.parent) {
      if (p is RenderSliverMultiBoxAdaptor &&
          child is RenderBox &&
          !p.paintsChild(child)) {
        return true;
      }
    }
    return false;
  }

  // A control by its widget's key (a row built again gets a new node): the nearest key up to 24 levels up (an
  // ItemCard's is 18), else the node; noted while it is built.
  Object keyOf(FocusNode n) {
    Object found = n;
    var depth = 0;
    (n.context! as Element).visitAncestorElements((e) {
      if (e.widget.key is ValueKey<String>) found = e.widget.key!;
      return found == n && ++depth < 24;
    });
    return found;
  }

  final ids = <FocusNode, Object>{};
  Object id(FocusNode n) => ids[n] ??= detached(n) ? n : keyOf(n);

  // A row scrolled away and back is built again with a new node: the one with its key (null: not built now). Only in
  // the route on top: the page below can hold a tile with the same key (a library's Newest and Movies' Recently
  // added), and finding that one walked the page below (macOS CI, once the TV's library showed one row at a time).
  FocusNode? again(FocusNode n) => !gone(n)
      ? n
      : FocusManager.instance.rootScope.descendants
            .where(
              (d) =>
                  !gone(d) &&
                  id(d) == id(n) &&
                  (ModalRoute.of(d.context!)?.isCurrent ?? true),
            )
            .firstOrNull;

  // Every list back at its top, built for one frame: the controls Tab saw at the start are there again.
  Future<void> toTop() async {
    for (final s in tester.stateList<ScrollableState>(
      find.byType(Scrollable),
    )) {
      if (s.position.axis == Axis.vertical) {
        s.position.jumpTo(s.position.minScrollExtent);
      }
    }
    await tester.pump();
  }

  // One arrow from a control: where the focus went (null: it stayed).
  Future<FocusNode?> press(FocusNode node, LogicalKeyboardKey key) async {
    // As the arrows focus (revealFocus): a bare requestFocus left a row half scrolled under the search field, and
    // Right from it went to the field, which then lay beside it, instead of the next tile.
    revealFocus(node);
    await tester.pump();
    // A text field selects all its text on focus on Linux (EditableText.selectAllOnFocus; off on Android), and with
    // a selection Right moves the caret instead of leaving. Put the caret at the end, as a remote arrives on a TV.
    final field = node.context?.findAncestorStateOfType<EditableTextState>();
    if (field != null) {
      final c = field.widget.controller;
      c.selection = TextSelection.collapsed(offset: c.text.length);
      // A remote comes back up to the field only by scrolling the results back to their top. Jumped here instead,
      // rows scrolled out above the list still lie beside the field, and Right went into one of them.
      await toTop();
    }
    await tester.sendKeyEvent(key);
    // One frame: the arrow's revealFocus jumps the list at once (no animation), and this frame builds the rows it
    // scrolled to. A pump with a duration waits that long in real time here (live binding): 50 ms per press made
    // the TV test pass its 5 minutes on Linux once the walk got through every screen.
    await tester.pump();
    final to = FocusManager.instance.primaryFocus;
    return to == node || (to != null && only != null && !only(to)) ? null : to;
  }

  // Every control Tab saw that is still built (one kept alive off screen too: the walk finds it again by its key).
  final live = [
    for (final n in tabbed)
      if (!detached(n) && (only?.call(n) ?? true)) n,
  ];
  // On macOS Tab stays in the search field (it goes to the system's text input), so on Live TV's panes it saw none
  // of the channels: the walk then starts where the remote's Right enters them.
  if (live.isEmpty && only != null) {
    // From their scope (the route's): the root scope has no place on the screen to sort by.
    final scope = FocusManager.instance.rootScope.traversalDescendants
        .where(only)
        .firstOrNull
        ?.nearestScope;
    final entry = scope == null ? null : firstControlIn(scope, only: only);
    if (entry != null) live.add(entry);
  }
  // Known by key before the presses below scroll rows away.
  final want = {for (final n in live) id(n)};
  // Traps: some arrow leaves each control (mostly the first one tried). A control alone in its scope (a sheet with
  // one button) has nowhere to go; Back closes it.
  for (final node in live) {
    if (live.where((n) => n.nearestScope == node.nearestScope).length == 1) {
      continue;
    }
    var leaves = false;
    for (final key in arrows) {
      if (gone(node) || !node.canRequestFocus) break; // rebuilt away
      if (await press(node, key) != null) {
        leaves = true;
        break;
      }
    }
    // Taken out of the focus while still built: the TV hero's buttons while the title before fades out (spotLayout).
    expect(
      leaves || gone(node) || !node.canRequestFocus,
      isTrue,
      reason: '$where: no arrow leaves ${id(node)}',
    );
  }
  // Reach, until every control Tab saw was reached.
  // From the first control Tab reached (scrolled away above: built again).
  final start = live.map(again).nonNulls.first;
  final reached = {id(start)};
  // Each entry: a control and the next arrow to try on it. Controls Tab saw go first, depth first; the others wait
  // in line, all four arrows each, so a long list's Down on and on can't eat the presses (where Tab scrolled a
  // list, the controls it saw above the view are found by Up from the first row shown).
  final seen = [(start, 0)];
  final rest = <(FocusNode, int)>[];
  // The walk, printed with a miss: which arrow went where, each control with its place on the screen (and an unkeyed
  // one with the widgets above it), so a jump the wrong way can be read from the CI log alone.
  final walk = <String>[];
  String show(FocusNode n) {
    // Rebuilt away by the arrow it took (a scrolled-off tile): no place to show.
    if (gone(n)) return '${id(n)} (gone)';
    final r = n.rect;
    // toStringAsFixed, not round(): a control not laid out yet has an infinite rect, and round() threw on it.
    String px(double v) => v.toStringAsFixed(0);
    final at = '@${px(r.left)},${px(r.top)}-${px(r.right)},${px(r.bottom)}';
    if (id(n) is! FocusNode) return '${id(n)} $at';
    final above = <String>[];
    n.context?.visitAncestorElements((e) {
      above.add('${e.widget.runtimeType}');
      return above.length < 8;
    });
    return '${id(n)} $at ${above.join('<')}';
  }

  var presses = 0;
  // Once out of controls to try with some still missing, the walk starts over from the first one, the lists back at
  // their top, as a remote user who lost their place does. The trap presses above scroll a long grid on, the walk
  // then entered it far down, and the tiles it met there were recycled before their turn: nothing led back up to the
  // first rows and the field above them (the nightly's miss, about 1 run in 4).
  var startedOver = false;
  // Capped: a long list walks on beyond what Tab saw. A search's poster grid holds about 70 built tiles at 4 arrows
  // each, so 300 ran out before the field above it; a press costs one frame, so 600 stays well inside the time.
  while (presses < 600 && !reached.containsAll(want)) {
    if (seen.isEmpty && rest.isEmpty) {
      if (startedOver) break;
      startedOver = true;
      await toTop();
      seen.add((start, 0));
    }
    final inSeen = seen.isNotEmpty;
    final (was, next) = inSeen ? seen.removeLast() : rest.removeAt(0);
    // A control scrolled away and recycled since: the lists back at their top build it again if it sat there (else
    // the controls only it leads to were never tried: the search field above a long result grid).
    var node = again(was);
    if (node == null && next < arrows.length) {
      await toTop();
      node = again(was);
    }
    if (next == arrows.length || node == null || !node.canRequestFocus) {
      if (node == null) walk.add('${id(was)} not built');
      continue;
    }
    inSeen ? seen.add((node, next + 1)) : rest.insert(0, (node, next + 1));
    final to = await press(node, arrows[next]);
    presses++;
    walk.add(
      '${show(node)} ${arrows[next].keyLabel} -> ${to == null ? '-' : show(to)}',
    );
    if (to != null && reached.add(id(to))) {
      (want.contains(id(to)) ? seen : rest).add((to, 0));
    }
  }
  // An unkeyed row of a lazy list (a guide channel to pick) is known only by its node; once the walk scrolled it
  // away, its node is gone and the row built again has a new one, so it can't be told apart from its neighbours.
  // The rows around it, keyed or reached again, stand for it.
  final missed = {
    for (final x in want.difference(reached))
      if (x is! FocusNode || !gone(x)) x,
  };
  if (missed.isNotEmpty) {
    final missing = [
      for (final n in FocusManager.instance.rootScope.descendants)
        if (!gone(n) && missed.contains(id(n))) show(n),
    ];
    // Synchronously: debugPrint throttles, and the end of a long walk was lost when the test failed.
    debugPrintSynchronously(
      '$where: $presses presses\n${walk.join('\n')}\nmissed: ${missing.join('; ')}',
    );
  }
  expect(missed, isEmpty, reason: '$where: the arrows never reach $missed');
  FocusManager.instance.primaryFocus?.unfocus();
  await settle(tester);
}

/// Waits for a guide cell that can take a tap and returns a point of it. hitTestable checks only a widget's centre, and
/// a long programme's centre lies past the window or under the channel column; which cells have theirs on screen
/// depends on the clock, so a check by centre failed at some times of day. Points along the cell's middle line are
/// tried instead.
Future<Offset> tappableCell(WidgetTester tester, Finder cells) async {
  final end = DateTime.now().add(const Duration(seconds: 30));
  while (DateTime.now().isBefore(end)) {
    for (final e in cells.evaluate()) {
      final box = e.renderObject! as RenderBox;
      for (var f = 0.025; f < 1; f += 0.05) {
        final p = box.localToGlobal(
          Offset(box.size.width * f, box.size.height / 2),
        );
        if (tester.hitTestOnBinding(p).path.any((h) => h.target == box)) {
          return p;
        }
      }
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
  }
  fail('no guide cell can take a tap');
}

Future<void> screenshot(WidgetTester tester, String name) async {
  if (screensDir.isEmpty) return;
  final boundary =
      _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    final f = File('$screensDir/$name.png');
    await f.parent.create(recursive: true);
    await f.writeAsBytes(png!.buffer.asUint8List());
  });
}

void main() {
  // A hang fails the test after 5 minutes instead of running into CI's job limit (the binding has no timeout).
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().defaultTestTimeout =
      const Timeout(Duration(minutes: 5));
  // One session (and so one media_kit Player) for all three sizes, like the app: a second Player in one process
  // misbehaves (docs/HANDOVER.md), and with one per size the desktop run hung in CI. The account is removed
  // between sizes, so each starts at the welcome screen.
  late Directory dir;
  late Session session;
  setUpAll(() async {
    await initCore();
    MediaKit.ensureInitialized();
    dir = await Directory.systemTemp.createTemp('gerdtv-screens');
    session = Session(secrets: MemorySecrets(), appDir: dir.path);
  });
  tearDownAll(() => dir.delete(recursive: true));

  // The window at this form factor's size, English texts whatever the machine's language (the finders use them),
  // and the app on the shared session.
  Future<void> openApp(WidgetTester tester, String form, Size size) async {
    // An update is out on every screen: the dot on the ways to Settings and its row on top there are checked too.
    session.updater.available.value = UpdateInfo(
      version: '9.991231.999',
      notes: '',
      asset: '',
      size: BigInt.one,
      sha256: '',
      minOs: '',
      url: '',
    );
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.localesTestValue = [const Locale('en')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    await tester.pumpWidget(
      RepaintBoundary(
        key: _boundary,
        child: GerdTvApp(session: session, tv: form == 'tv'),
      ),
    );
  }

  // A section from the menu: on TV by the menu entry's key (closed, the menu shows only icons).
  /// Phones open Settings from Home.
  Future<void> section(WidgetTester tester, String form, String label) async {
    final fromHome = form == 'phone' && label == 'Settings';
    if (fromHome) await section(tester, form, 'Home');
    await tapReady(
      tester,
      form == 'tv'
          ? find.byKey(Key('tv.menu.${label.toLowerCase()}'))
          : fromHome
          ? find.byKey(const Key('home.settings'))
          : find.text(label),
    );
    await settle(tester);
  }

  // Downloads: a movie comes over the one connection, the page shows it, and it plays from this device's file.
  Future<void> downloads(WidgetTester tester, String form, Size size) async {
    final d = session.downloads;
    final folder = Directory.systemTemp.createTempSync('gerdtv-downloads');
    addTearDown(() => folder.deleteSync(recursive: true));
    d.setFolder(
      folder.path,
    ); // the real default is the user's own Movies folder
    final key = (await tester.runAsync(() async {
      final lib = session.library!;
      final group = (await lib.categories(
        kind: ItemKind.movie,
        sort: 'provider',
      )).first;
      final movies = await lib.items(
        kind: ItemKind.movie,
        category: group.id,
        sort: 'provider',
        limit: 2,
        offset: 0,
      );
      await d.add([
        for (final m in movies) Downloads.movie(m, plot: 'A plot.'),
      ]);
      await d.keep('series:1', 'A series kept up to date', true);
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (!d.isDone(movies.first.key) && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await d.check();
      }
      return movies.first.key;
    }))!;
    expect(d.of(key)?.state, 'done', reason: '${d.of(key)?.message}');
    await tester.runAsync(() async {
      final kept = File('${folder.path}/kept.srt')
        ..writeAsStringSync('1\n00:00:00,000 --> 00:00:20,000\nKept\n');
      await d.keepSubtitles(key, kept.path);
      kept.deleteSync();
    });
    openDownloads(session.navigatorKey.currentContext!, session);
    await tester.pump();
    await waitFor(tester, find.byType(DownloadsScreen));
    await checkScreen(tester, form, 'downloads', size);
    await tapReady(tester, find.byKey(Key('download.$key')));
    await waitFor(tester, find.byType(PlayerScreen));
    final end = DateTime.now().add(const Duration(seconds: 15));
    while (session.player.state.position == Duration.zero &&
        DateTime.now().isBefore(end)) {
      await settle(tester);
    }
    expect(session.player.state.position, greaterThan(Duration.zero));
    expect(session.playsLocally, isTrue);
    // The subtitles kept beside the file; the live channels played later start without them.
    expect(
      session.player.state.tracks.subtitle.any((t) => t.codec == 'subrip'),
      isTrue,
      reason: '${session.player.state.tracks.subtitle}',
    );
    await tester.runAsync(session.stopPlayback);
    await waitFor(tester, find.byType(DownloadsScreen).hitTestable());
    await tester.runAsync(() async {
      await d.keep('series:1', '', false);
      for (final x in d.all.toList()) {
        await d.delete(x.key);
      }
    });
    expect(folder.listSync(), isEmpty);
    // The empty page, then Home again.
    await settle(tester);
    await checkScreen(tester, form, 'downloads-empty', size);
    session.navigatorKey.currentState!.pop();
    await settle(tester);
  }

  /// The Mediathek with the mock's catalogue: its page with a title on My list, a series' page and a video's.
  Future<void> mediathek(WidgetTester tester, String form, Size size) async {
    final nav = session.navigatorKey;
    await section(tester, form, 'Mediathek');
    await waitFor(tester, find.byType(ShowCard));
    await checkScreen(tester, form, 'mediathek', size);
    // The mock's series by its key: which cards are built depends on the window and where the check left the page.
    final page = await tester.runAsync(
      () => mtSeries(key: 'ard:series:ard-ser-1'),
    );
    final series = page!.tile;
    unawaited(openShow(nav.currentContext!, session, series));
    await waitFor(tester, find.byKey(const Key('series.continue')));
    await tapReady(tester, find.byKey(const Key('details.watchlist')));
    await settle(tester);
    await checkScreen(tester, form, 'mediathek-series', size);
    nav.currentState!.pop();
    await settle(tester);
    // The own row came with it, on top (the TV's walk left the list further down).
    tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(const Key('mediathek')),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position
        .jumpTo(0);
    await waitFor(tester, find.byKey(const Key('mediathek.row.listed')));
    await tester.runAsync(() => session.toggleWatchlist(showItem(series)));
    await settle(tester);
  }

  // Two tests per form factor, each well inside the 5 minutes: TV's D-pad walk over every screen in one test came to
  // about 4.5 minutes locally and passed 5 on CI's slower runner. The second goes on with the account the first
  // signed in (and its guide), so it runs only after it.
  for (final MapEntry(key: form, value: size) in formFactors.entries) {
    testWidgets('every screen on $form', (tester) async {
      await tester.runAsync(() async {
        if (session.state == SessionState.ready) await session.removeProfile();
        await session.start();
      });
      final guideBefore =
          session.guideGeneration; // this size's account imports its own guide
      await openApp(tester, form, size);
      await waitFor(tester, find.text('Welcome to gerdTV'));
      await waitFor(tester, find.byKey(const Key('devices.code')));
      await checkScreen(tester, form, 'welcome', size);

      // Sign in to the mock panel as a sync from another device would bring it (the provider form is checked as
      // settings-edit-provider below, app_test fills it); the guide loads in the background.
      final added = await tester.runAsync(
        () => session.addProfile(
          const ProfileInfo(
            id: '',
            name: 'Mock',
            source: SourceKind.xtream,
            server: mockXc,
            userAgent: '',
          ),
          const ['testuser', 'testpass'],
        ),
      );
      expect(added, isNull);
      final rail = size.width >= 720;

      // Every form factor starts on Home: on TV with its menu along the left edge and Jump in, elsewhere beside the
      // rail or above the bottom bar.
      if (form == 'tv') {
        await waitFor(tester, find.byKey(const Key('tv.menu')));
        await waitFor(tester, find.byKey(const Key('home.jump.tv')));
      } else {
        await waitFor(tester, find.byType(rail ? NavigationRail : GlassTabBar));
        await waitFor(tester, find.byKey(const Key('home.greeting')));
      }
      // The logo: at the rail's top, or where there is no rail, beside Home's greeting.
      if (form != 'tv') {
        expect(
          find.byKey(const Key('home.logo')),
          rail ? findsNothing : findsOneWidget,
        );
      }
      // The spotlight: one of the mock panel's unwatched titles, with its buttons (its trailer is a device check).
      await waitFor(tester, find.byKey(const Key('home.spotlight')));
      // With the guide in: its import loads Home's rows again, in the middle of the Tab check otherwise.
      final end = DateTime.now().add(const Duration(seconds: 30));
      while (session.guideGeneration == guideBefore) {
        if (DateTime.now().isAfter(end)) {
          fail('$form: the guide never imported');
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
      }
      // Continue watching's tiles: a movie and an episode left part-way, and the next episode of a series.
      await tester.runAsync(() async {
        final lib = session.library!;
        Future<List<ItemInfo>> all(ItemKind kind) async => [
          for (final g in await lib.categories(kind: kind, sort: 'provider'))
            ...await lib.items(
              kind: kind,
              category: g.id,
              sort: 'provider',
              limit: 50,
              offset: 0,
            ),
        ];
        final movie = (await all(ItemKind.movie)).first;
        await lib.saveProgress(key: movie.key, position: 1500, duration: 7200);
        // The mock has few series of several episodes: one gets its first finished, one of a single episode is started.
        var started = false, finished = false;
        for (final series in await all(ItemKind.series)) {
          final episodes = await lib.episodes(seriesKey: series.key);
          final several = episodes.length > 1;
          if (episodes.isEmpty || (several ? finished : started)) continue;
          await lib.saveProgress(
            key: episodes.first.key,
            position: several ? 2790 : 1500,
            duration: 2800,
          );
          several ? finished = true : started = true;
          if (started && finished) break;
        }
        expect(started && finished, isTrue, reason: 'no such series');
      });
      session.progressChanged.value++;
      final nextUp = find.textContaining('Next\u00a0episode');
      await waitFor(tester, nextUp);
      await tester.ensureVisible(nextUp.first);
      await settle(tester);
      await screenshot(tester, '$form-home-continue');
      // Back to the top, for the check of the whole page.
      for (final axis in Axis.values) {
        Scrollable.of(
          tester.element(nextUp.first),
          axis: axis,
        ).position.jumpTo(0);
      }
      await tester.pumpAndSettle();
      await checkScreen(tester, form, 'home', size);
      // Off the row again, as its menu does: the pages below are checked without started titles.
      await tester.runAsync(() async {
        final lib = session.library!;
        for (final r in await lib.continueWatching(
          kinds: [ItemKind.movie, ItemKind.episode],
          limit: 10,
        )) {
          lib.forgetWatched(key: r.item.key);
        }
      });
      session.forgotWatched();
      await downloads(tester, form, size);
      await mediathek(tester, form, size);
      await section(tester, form, 'TV');
      await waitFor(tester, find.byType(ListTile));
      await checkScreen(tester, form, 'live', size);
      // A group in each list mode, with the guide's now/next.
      await tapReady(tester, find.byType(ListTile));
      await waitFor(tester, find.byType(ItemRow).hitTestable());
      for (final mode in ['list', 'tiles', 'largeTiles', 'compact']) {
        await checkScreen(tester, form, 'group-$mode', size);
        await tapReady(tester, find.byKey(const Key('list.mode')));
      }
      // The player over the picture: the now/next banner while it waits for the buffer on a slow line (the bar at
      // the bottom, "Buffering x / y s" above the controls), then the channel list (OK). Full speed again: the cut
      // makes FFmpeg reconnect without the throttle.
      await tester.runAsync(() => control('/_fault/set?kind=throttle&n=25000'));
      await tapReady(tester, find.byType(ItemRow));
      // An upright phone has what's on below the picture instead of a banner over it.
      await waitFor(
        tester,
        find.byKey(Key(form == 'phone' ? 'player.below' : 'player.banner')),
      );
      await waitFor(tester, find.byKey(const Key('player.bufferingBar')));
      await checkScreen(tester, form, 'player', size);
      await tester.runAsync(() async {
        await control('/_fault/set?kind=none');
        await control('/_fault/cut');
      });
      // The fullest top bar and tune sheet: a last channel to go back to, and behind live with its Live button.
      // TV: Down brings up the controls there, so the remote's CH+ zaps (Linux has no such key to simulate).
      await (form == 'tv'
          ? tester.sendKeyEvent(
              LogicalKeyboardKey.channelUp,
              platform: 'android',
            )
          : tester.sendKeyEvent(LogicalKeyboardKey.arrowDown));
      await waitFor(
        tester,
        find.byWidgetPredicate((_) => session.lastChannel != null),
      );
      // Pausing a channel that hasn't started leaves nothing to be behind.
      final started = DateTime.now().add(const Duration(seconds: 30));
      while (session.player.state.position < const Duration(seconds: 1) ||
          session.player.state.buffering) {
        if (DateTime.now().isAfter(started)) fail('no playback');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await tester.pump();
      }
      // On TV the pause brings up the remote's controls, where "behind" shows.
      // On a phone the focus may be on the page below the picture, where Space is that control's.
      Future<void> togglePause() => form == 'phone'
          ? tapControl(tester, find.byKey(const Key('player.pause')))
          : tester.sendKeyEvent(LogicalKeyboardKey.space);
      await togglePause();
      await waitFor(tester, find.byKey(const Key('player.behind')));
      await checkScreen(tester, form, 'player-behind', size);
      await togglePause();
      // Audio, subtitles and More in the panel, where the picture stays in view; a remote's Back closes it.
      await tapControl(tester, find.byKey(const Key('player.buffer')));
      for (final tab in [
        PlayerTab.subtitles,
        PlayerTab.audio,
        PlayerTab.picture,
        PlayerTab.more,
      ]) {
        await tapReady(tester, find.byKey(Key('player.tab.${tab.name}')));
        await checkScreen(tester, form, 'player-${tab.name}', size);
      }
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byKey(const Key('player.sheet')), findsNothing);
      expect(find.byType(PlayerScreen), findsOneWidget);
      // The title opens what's on (on TV the guide overlay has it), which leads on to the next programme.
      if (form != 'tv') {
        // Some mock channels have no guide, and on some the next programme starts while this looks at it (it could no
        // longer be reminded of): zap on to one with a guide and minutes left.
        final zap = session.zapList;
        final on = await tester.runAsync(
          () => session.library!.nowNext(keys: [for (final c in zap) c.key]),
        );
        var at = zap.indexWhere((c) => c.key == session.nowPlaying.value!.key);
        final soon =
            DateTime.now()
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch ~/
            1000;
        while (on![at].now == null || (on[at].next?.start ?? 0) < soon) {
          at = (at + 1) % zap.length;
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await waitFor(
            tester,
            find.byWidgetPredicate(
              (_) => session.nowPlaying.value?.key == zap[at].key,
            ),
          );
        }
        // The guide's answer makes the title a button; an upright phone shows it before that.
        await tapControl(
          tester,
          find.byWidgetPredicate(
            (w) =>
                w is InkWell &&
                w.key == const Key('player.programme') &&
                w.onTap != null,
          ),
        );
        await waitFor(tester, find.byKey(const Key('programme.next')));
        await settle(tester);
        await checkScreen(tester, form, 'player-programme', size);
        await tapReady(tester, find.byKey(const Key('programme.next')));
        await waitFor(tester, find.byKey(const Key('programme.remind')));
        await tester.binding.handlePopRoute();
        await settle(tester);
        expect(find.byType(PlayerScreen), findsOneWidget);
      }
      // An upright phone has the channels below the picture already.
      if (form != 'phone') {
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await waitFor(tester, find.byKey(const Key('player.panel')));
        if (form == 'tv') await waitFor(tester, find.byType(GroupColumn));
        await checkScreen(tester, form, 'player-channels', size);
        // A remote's Back (the system's pop, not Escape) closes the channel list first and leaves the player open.
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(find.byKey(const Key('player.panel')), findsNothing);
        expect(find.byType(PlayerScreen), findsOneWidget);
      }
      if (form == 'tv') {
        // Down on the picture: the controls, whose Guide opens the guide over the picture (Back closes it); the
        // info key: the controls again, with Stop among them.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await waitFor(tester, find.byKey(const Key('player.remote.guide')));
        await tapReady(tester, find.byKey(const Key('player.remote.guide')));
        await waitFor(tester, find.byKey(const Key('player.guide')));
        await checkScreen(tester, form, 'player-guide', size);
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(find.byKey(const Key('player.guide')), findsNothing);
        // As an Android remote sends it (Linux has no info key to simulate).
        await tester.sendKeyEvent(LogicalKeyboardKey.info, platform: 'android');
        await waitFor(tester, find.byKey(const Key('player.remote')));
        await checkScreen(tester, form, 'player-remote', size);
        await tester.binding.handlePopRoute();
        await tester.pump();
      }
      // A channel that failed offers its copies elsewhere (only an offer): a tap, Enter or a remote's OK takes it.
      final copy = await tester.runAsync(() async {
        for (final c in session.zapList) {
          final same = await session.library!.sameChannel(key: c.key, limit: 3);
          if (same.isEmpty) continue;
          await session.play(c);
          return same.first;
        }
        return null;
      });
      if (copy == null) fail('$form: no mock channel exists twice');
      session.adapter.failure.value = 'The server refused the stream';
      final offer = find.byKey(Key('player.backup.${copy.key}'));
      await waitFor(tester, offer);
      await tester.pump(); // the focus moves after the frame that shows it
      FocusNode focus() => Focus.of(
        tester.element(
          find.descendant(of: offer, matching: find.byType(Text)).first,
        ),
      );
      if (form == 'tv') {
        expect(focus().hasFocus, isTrue, reason: 'OK belongs to the offer');
      }
      await checkScreen(tester, form, 'player-backup', size);
      expect(session.nowPlaying.value?.key, isNot(copy.key));
      if (form == 'phone') {
        await tapReady(tester, offer);
      } else {
        // checkScreen moved the focus. The desktop's Enter would open the channel list elsewhere.
        focus().requestFocus();
        await tester.pump();
        // Enter for a remote's OK too: Flutter gives a button Select everywhere but on Apple's systems.
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      }
      await waitFor(
        tester,
        find.byWidgetPredicate(
          (_) => session.nowPlaying.value?.key == copy.key,
        ),
      );
      if (form == 'tv') {
        // Stop is among the controls.
        await tester.sendKeyEvent(LogicalKeyboardKey.info, platform: 'android');
        await waitFor(tester, find.byKey(const Key('player.remote')));
      }
      await tapStop(tester);
      await waitFor(tester, find.byType(ItemRow).hitTestable());
      await settle(
        tester,
      ); // the player is still closing (two Back buttons until then)
      // TV shows the channels beside the groups, no page of their own to leave.
      if (form != 'tv') await tester.pageBack();
      await settle(tester);

      for (final (label, name) in [
        ('Movies', 'movies'),
        ('Series', 'series'),
      ]) {
        await section(tester, form, label);
        await checkScreen(tester, form, name, size);
      }

      // Search in Live TV: channels from every group, matching groups, programmes below (the guide imported above).
      // Movies: tiles with each one's group.
      await section(tester, form, 'TV');
      await tester.enterText(find.byKey(const Key('search.live')), 'sport');
      await waitFor(tester, find.byType(ItemRow).hitTestable());
      await checkScreen(tester, form, 'search', size);
      await tester.tap(find.byKey(const Key('search.clear')));
      await section(tester, form, 'Movies');
      // Rows of posters, one per group (title_rows.dart), on every form factor (A3).
      await waitFor(tester, find.byKey(const Key('rows.movie')));
      await waitFor(tester, find.byType(ItemCard));
      await checkScreen(tester, form, 'movies-rows', size);
      // A group's library page (library_screen.dart): the hero, Newest, Top rated, decade rows and All titles; then
      // the whole group A–Z with its A–Z rail (on TV the D-pad walk must reach the rail too).
      Finder scrollIn(Finder of) =>
          find.descendant(of: of, matching: find.byType(Scrollable)).first;
      // Drags the list until `f` is built, then shows its first match. Not scrollUntilVisible: it needs a finder of
      // exactly one widget at the end, and a `.first` of nothing throws mid-scroll (TV builds the tiles only once
      // scrolled to).
      Future<void> reveal(Finder f, Finder list) async {
        for (var i = 0; f.evaluate().isEmpty; i++) {
          if (i == 50) fail('never scrolled to $f');
          await tester.drag(scrollIn(list), const Offset(0, -300));
          await tester.pump();
        }
        await tester.ensureVisible(f.first);
        await settle(tester);
      }

      // TV's D-pad walk over the rows ends elsewhere (the menu): back to Movies' rows first.
      if (form == 'tv') {
        await section(tester, form, 'Movies');
        await waitFor(tester, find.byKey(const Key('rows.movie')));
      }
      await reveal(
        find.byType(LibraryTile),
        find.byKey(const Key('rows.movie')),
      );
      await tapReady(tester, find.byType(LibraryTile));
      // Under the TV's fixed hero the list shows one row, so Top rated may only be built once scrolled to.
      await waitFor(
        tester,
        find.descendant(
          of: find.byType(LibraryScreen),
          matching: find.byType(ItemCard),
        ),
      );
      await reveal(find.text('Top rated'), find.byType(LibraryScreen));
      await waitFor(tester, find.byType(ItemCard));
      await checkScreen(tester, form, 'movie-library', size);
      await reveal(
        find.byKey(const Key('library.all')),
        find.byType(LibraryScreen),
      );
      await tapReady(tester, find.byKey(const Key('library.all')));
      await waitFor(tester, find.byKey(const Key('items.rail')));
      await waitFor(tester, find.byType(ItemCard));
      await checkScreen(tester, form, 'movie-library-all', size);
      for (var i = 0; i < 2; i++) {
        await tester.pageBack();
        await settle(tester);
      }
      await tester.enterText(find.byKey(const Key('search.movies')), 'sport');
      // TV: the rows give way to the results only in the next frame, and waitFor looks before it pumps, so the rows'
      // own tiles passed it and the walk started on them (Right from the menu then found nothing: flaky on main too).
      for (
        var i = 0;
        find.byKey(const Key('rows.movie')).evaluate().isNotEmpty;
        i++
      ) {
        if (i == 300) {
          fail('the movie rows never gave way to the search results');
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump();
      }
      await waitFor(tester, find.byType(ItemCard).hitTestable());
      // A hit's group is named as in the lists (the mock's are "VOD AT | Drama").
      expect(find.textContaining('VOD '), findsNothing);
      await checkScreen(tester, form, 'search-movies', size);
      // A movie's page: its details from the panel, Play and Trailer (the trailer itself plays in a web view, which
      // the Linux build doesn't have: a device check).
      await tapReady(tester, find.byType(ItemCard));
      await waitFor(tester, find.byKey(const Key('details.trailer')));
      expect(find.byKey(const Key('details.watchlist')), findsOneWidget);
      await checkScreen(tester, form, 'movie-page', size);
      await tester.pageBack();
      await settle(tester);
      await tester.tap(find.byKey(const Key('search.clear')));

      // The guide grid (the guide imported above) and a programme's sheet: TV's guide switch, on every form factor.
      await section(tester, form, 'TV');
      await tapReady(tester, find.byKey(const Key('tv.guide')));
      await settle(tester);
      final cell = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('guide.cell.'),
      );
      await tappableCell(tester, cell);
      await checkScreen(tester, form, 'guide', size);
      await tester.tapAt(await tappableCell(tester, cell));
      await waitFor(tester, find.byKey(const Key('guide.sheet.watch')));
      await checkScreen(tester, form, 'guide-sheet', size);
      await tester.tapAt(const Offset(10, 10)); // the sheet's barrier closes it
      await settle(tester);
      // The guide's search: channels first (the programmes follow below them), instead of the grid.
      await tester.enterText(find.byKey(const Key('search.guide')), 'sport');
      await waitFor(tester, find.byType(ItemRow).hitTestable());
      await checkScreen(tester, form, 'search-guide', size);
      await tester.tap(find.byKey(const Key('search.clear')));
      await settle(tester);
    });

    testWidgets('every settings screen on $form', (tester) async {
      expect(
        session.state,
        SessionState.ready,
        reason: 'needs the account the screens test signed in',
      );
      await openApp(tester, form, size);
      await waitFor(tester, find.byKey(const Key('home.spotlight')));
      await section(tester, form, 'Settings');
      await checkScreen(tester, form, 'settings', size);
      // Each category (wide: beside the list; phone: its own page), then a search across all of them.
      final wide = size.width >= Tokens.wideLayout;
      for (final cat in [
        'streaming',
        'guide',
        'services',
        'devices',
        'playback',
        'appearance',
        'about',
      ]) {
        await tapReady(tester, find.byKey(Key('settings.cat.$cat')));
        await settle(tester);
        await checkScreen(tester, form, 'settings-$cat', size);
        // TV: the check's walk over the categories showed each one it focused (by design); back to this one.
        if (form == 'tv') {
          await tapReady(tester, find.byKey(Key('settings.cat.$cat')));
          await settle(tester);
        }
        if (cat == 'streaming') {
          // The provider's edit page (in the provider card's ⋮) closes by its back arrow and by Esc (it was a dead
          // end on desktop).
          final menu = find.byKey(const Key('settings.providerMenu'));
          for (final close in ['arrow', 'esc']) {
            // Up: the screen check's Tab sweep left the list at its end.
            await tester.scrollUntilVisible(
              menu,
              -300,
              scrollable: find
                  .descendant(
                    of: find.byKey(const Key('settings.content')),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            );
            await tapReady(tester, menu);
            await tapReady(
              tester,
              find.byKey(const Key('settings.profileEdit')),
            );
            await waitFor(tester, find.byKey(const Key('setup.connect')));
            if (close == 'arrow') {
              await checkScreen(tester, form, 'settings-edit-provider', size);
              await tester.pageBack();
            } else {
              await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            }
            await settle(tester);
            expect(
              find.byKey(const Key('setup.connect')),
              findsNothing,
              reason: 'the edit page closes by its $close',
            );
          }
        }
        if (!wide) {
          await tester.pageBack();
          await settle(tester);
        }
      }
      await tester.enterText(find.byKey(const Key('settings.search')), 'guide');
      await settle(tester);
      await checkScreen(tester, form, 'settings-search', size);
      await tapReady(tester, find.byTooltip('Clear'));
      await settle(tester);
      await tapReady(tester, find.byKey(const Key('settings.cat.guide')));
      await settle(tester);
      // On TV every card is open (owner decision): no header to open it by.
      if (form != 'tv') {
        await tapReady(
          tester,
          find.byKey(const Key('settings.section.Channels without guide')),
        );
        await settle(tester);
      }
      final list = find
          .descendant(
            of: find.byKey(const Key('settings.content')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('guide.unmatched')),
        300,
        scrollable: list,
      );
      await checkScreen(tester, form, 'settings-guide-end', size);
      // TV: the check's walk over the categories showed each one it focused (by design); back to the guide's.
      if (form == 'tv') {
        await tapReady(tester, find.byKey(const Key('settings.cat.guide')));
        await settle(tester);
        await tester.scrollUntilVisible(
          find.byKey(const Key('guide.unmatched')),
          300,
          scrollable: list,
        );
      }
      await tapReady(tester, find.byKey(const Key('guide.unmatched')));
      await waitFor(tester, find.byType(UnmatchedChannelsScreen));
      await checkScreen(tester, form, 'guide-unmatched', size);
      await tapReady(
        tester,
        find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('guide.unmatched.'),
        ),
      );
      await waitFor(tester, find.byType(PickGuideChannelScreen));
      await checkScreen(tester, form, 'guide-pick', size);

      // The light theme (Settings → Appearance → Theme), once at phone size: the same rules on a few screens.
      if (form == 'phone') {
        await tester.runAsync(
          () => session.setTheme(const ThemePrefs(mode: ThemeMode.light)),
        );
        session.navigatorKey.currentState!.popUntil((r) => r.isFirst);
        await settle(tester);
        await section(tester, form, 'TV');
        await tapReady(tester, find.byKey(const Key('tv.list')));
        await settle(tester);
        await checkScreen(tester, form, 'light-live', size);
        await tapReady(tester, find.byType(ListTile));
        await waitFor(tester, find.byType(ItemRow).hitTestable());
        await checkScreen(tester, form, 'light-group', size);
        await tester.pageBack();
        await settle(tester);
        await section(tester, form, 'Settings');
        await tapReady(
          tester,
          find.byKey(const Key('settings.cat.appearance')),
        );
        await settle(tester);
        await checkScreen(tester, form, 'light-settings-appearance', size);
        await tester.runAsync(() => session.setTheme(const ThemePrefs()));
      }
    });
  }
}
