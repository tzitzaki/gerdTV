// gerdTV app entry point: loads the Rust core and libmpv, opens the saved account (cache first, then a background
// sync) or shows the first-run setup.
//
// Debug hints: a crash before the first frame in RustLib.init() means the native library wasn't bundled or found
// (Cargokit, app/rust_builder; see docs/ARCHITECTURE.md, "The seam"). Missing German strings: app/lib/l10n/*.arb.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show GestureBinding;
import 'package:flutter/services.dart' show HardwareKeyboard, KeyEvent;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'l10n/gen/app_localizations.dart';
import 'platform/engine.dart';
import 'platform/platform_bridge.dart';
import 'platform/sandbox_migration.dart';
import 'player/still_watching.dart';
import 'refresh.dart';
import 'screens/cast_ui.dart';
import 'screens/browse_screen.dart' show openItem;
import 'screens/keyboard_help.dart';
import 'screens/mini_player.dart';
import 'screens/mediathek_show.dart' show openShow;
import 'screens/now_playing_bar.dart';
import 'screens/player_screen.dart';
import 'screens/devices_screen.dart';
import 'screens/profile_picker.dart';
import 'screens/shell.dart';
import 'screens/update_bar.dart';
import 'screens/welcome_screen.dart';
import 'services/diagnostics.dart';
import 'services/reminders.dart';
import 'services/tv_home.dart';
import 'services/session.dart';
import 'src/rust/api/library.dart' show ItemKind;
import 'src/rust/api/logos.dart';
import 'src/rust/api/mediathek.dart' show MtList;
import 'src/rust/frb_generated.dart';
import 'theme.dart';

Future<void> main() async {
  final clock = Stopwatch()..start();
  WidgetsFlutterBinding.ensureInitialized();
  ErrorWidget.builder = readableErrorBox;
  // What the rest needs, all asked at once: each of these waits on the system, none on another.
  final (_, cacheDir, supportDir, isTv) = await (
    RustLib.init(),
    getApplicationCacheDirectory(),
    getApplicationSupportDirectory(),
    PlatformBridge.isTv(),
  ).wait;
  final tv = TvScope.forced || isTv;
  // Logos and posters are kept on disk (the OS may clear this folder; they are fetched again then), up to this many
  // MB: a TV box has little storage.
  initLogoCache(dir: '${cacheDir.path}/logos', limitMb: tv ? 200 : 500);
  if (Platform.isMacOS) {
    // First start without the sandbox: copy the old container's data over (see sandbox_migration.dart).
    final copied = migrateSandboxData(
      sandboxSupportDir(
        Platform.environment['HOME'] ?? '',
        'world.zakis.gerdtv',
      ),
      supportDir,
    );
    if (copied > 0) debugPrint('sandbox-migration: copied $copied files');
  }
  // The player engine (Settings → Playback): on Linux applied before this process loaded anything
  // (linux/runner/main.cc); Android and Apple use media_kit's bundled libmpv only.
  startEngine();
  // The diagnostics log (Settings → About) and its UI heartbeat, before anything that could hang.
  await Diagnostics.start(supportDir.path);
  final session = Session();
  // A tapped reminder, a Mac menu bar channel or a quick action plays its item (it may have left the catalogue
  // since: then nothing happens). With the player already open it switches there, as zapping does: a second player
  // route would close the first one's video window when it goes.
  Future<void> openKey(String key) async {
    // A followed series with a new episode: its page.
    if (key.startsWith('mediathek:')) {
      final kept = await session.library?.mtKept(list: MtList.followed);
      final show = kept?.where((k) => k.tile.key == key).firstOrNull?.tile;
      final at = session.navigatorKey.currentContext;
      if (show != null && at != null && at.mounted) {
        await openShow(at, session, show);
      }
      return;
    }
    final item = await session.library?.item(key: key);
    if (item == null) return;
    final at = session.navigatorKey.currentContext;
    if (item.kind == ItemKind.series) {
      if (at != null && at.mounted) openItem(at, session, item);
      return;
    }
    if (session.playerOpen.value) return session.play(item);
    await session.navigatorKey.currentState?.push(
      PlayerScreen.route(session, item),
    );
  }

  session.openKey = openKey;
  session.reminders = Reminders(onOpen: openKey);
  unawaited(TvHome(session, onOpen: openKey).init());
  session.onPipRestore = () => reopenPlayer(session);
  unawaited(session.reminders!.init());
  unawaited(session.start());
  session.platform.attach();
  // The camera's pairing link (gerdtv://pair…): connect and ask before anything is sent.
  session.devices.link.addListener(() {
    final link = session.devices.link.value;
    if (link == null) return;
    session.devices.link.value = null;
    unawaited(openPairLink(session, link));
  });
  // A TV plays only in front (owner decision): Home or another app stops the stream, no background playback and no
  // picture-in-picture (the native side ignores setFloating there). Recordings run on, they aren't playback.
  // Elsewhere playback keeps going in the background, so only save the position in case the OS kills the app there
  // (on TV stopPlayback already saves).
  AppLifecycleListener(
    onHide: () =>
        tv ? unawaited(session.stopPlayback()) : session.saveProgress(),
  );
  session.online.start();
  // Android TV: the soft keyboard waits for OK on a field (FieldDpadKeys in theme.dart).
  runApp(GerdTvApp(session: session, tv: tv));
  Diagnostics.log('start: app up after ${clock.elapsedMilliseconds} ms');
}

/// What wraps the app's navigator (MaterialApp.builder; the widget tests build the same): the TV layout's switch
/// (TvScope; on a TV the screen's padding is the overscan margin, so SafeAreas keep clear of the edge, and the TV's
/// theme additions), one focus policy for every route, sheet and menu (see revealFocus), the arrows leaving text
/// fields (FieldDpadKeys), Esc or the mouse's back button closing the top page (BackKeys), and the [bars] around it.
class AppFrame extends StatelessWidget {
  const AppFrame({
    super.key,
    required this.tv,
    required this.navigator,
    required this.child,
    this.bars = const [],
    this.watch,
    this.mini,
  });
  final bool tv;
  final GlobalKey<NavigatorState> navigator;
  final Widget child;

  /// The bars around the app, in order. A handheld phone ([Reach.handheld]) shows those with `phoneTop` under the
  /// status bar (owner decision: the bottom with the menu, search and view switch got crowded), the rest at the bottom.
  final List<FrameBar> bars;

  /// Touch devices: the mini player over the pages, and whether they leave room for it (MiniRoom).
  final ({Widget player, ValueListenable<Object?> playing})? mini;

  /// Changes whenever a bar's `shows` may have changed (the bars' own `watch`).
  final Listenable? watch;

  @override
  Widget build(BuildContext context) => TvScope(
    tv: tv,
    child: MediaQuery(
      data: tv
          ? MediaQuery.of(context).copyWith(padding: TvScope.overscan)
          : MediaQuery.of(context),
      child: Theme(
        data: tv ? tvTheme(Theme.of(context)) : Theme.of(context),
        child: FocusTraversalGroup(
          policy: ReadingOrderTraversalPolicy(
            requestFocusCallback: revealFocus,
          ),
          // The bars sit outside the navigator, so they get an overlay of their own: their buttons' tooltips need
          // one, and without it a bar's build threw and its error box filled the whole window (grey on macOS).
          child: Overlay.wrap(
            child: ListenableBuilder(
              listenable: watch ?? const _Never(),
              builder: _layout,
            ),
          ),
        ),
      ),
    ),
  );
}

/// A bar around the app ([AppFrame.bars]): the widget, whether a handheld phone shows it at the top, and whether it
/// shows now (the bar's own rule, `NowPlayingBar.shows` and co., so frame and bar never disagree).
typedef FrameBar = ({Widget bar, bool phoneTop, bool Function() shows});

/// A [Listenable] that never fires: an [AppFrame] without bars.
class _Never implements Listenable {
  const _Never();
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}

extension on AppFrame {
  /// The bars where they belong and the screen's insets where the bars are: a shown top region takes the status bar's
  /// inset itself (one strip in the bars' colour) and the pages below lose theirs; with a shown bottom bar the pages
  /// lose the home indicator's inset, which that bar takes (SafeArea(top: false) in each bar). Before, the pages kept
  /// it, so the bottom menu had an empty gap above the now-playing bar on iPhones.
  Widget _layout(BuildContext context, Widget? _) {
    final handheld = Reach.handheld(context);
    final top = [
      for (final b in bars)
        if (handheld && b.phoneTop) b,
    ];
    final bottom = [
      for (final b in bars)
        if (!(handheld && b.phoneTop)) b,
    ];
    final topShown = top.any((b) => b.shows());
    final bottomShown = bottom.any((b) => b.shows());
    final inset = MediaQuery.paddingOf(context).top;
    return Column(
      children: [
        if (top.isNotEmpty)
          Material(
            color: Theme.of(context).colorScheme.surface,
            child: Padding(
              padding: EdgeInsets.only(top: topShown ? inset : 0),
              child: MediaQuery.removePadding(
                context: context,
                removeTop: true,
                removeBottom: true,
                child: Column(children: [for (final b in top) b.bar]),
              ),
            ),
          ),
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: topShown,
            removeBottom: bottomShown,
            child: FieldDpadKeys(
              tv: tv,
              child: KeyboardHelpKeys(
                navigator: navigator,
                child: BackKeys(
                  navigator: navigator,
                  child: switch (mini) {
                    null => child,
                    final mini => Stack(
                      fit: StackFit.expand,
                      children: [
                        ValueListenableBuilder(
                          valueListenable: mini.playing,
                          builder: (context, playing, pages) =>
                              MiniRoom(on: playing != null, child: pages!),
                          child: child,
                        ),
                        mini.player,
                      ],
                    ),
                  },
                ),
              ),
            ),
          ),
        ),
        for (final b in bottom) b.bar,
      ],
    );
  }
}

/// What replaces a widget whose build threw. Flutter's release default is a blank grey box with no text, so a broken
/// page looked like an empty grey panel and the cause went only to standard output (owner decision: release builds
/// say what broke). Shows the exception, what was being built and gerdTV's own stack frames, small enough to read
/// from a screenshot. Kept to a bare ErrorWidget (one render box, no theme or text widgets), because the tree
/// around a failed build may itself be broken.
/// Debugging: the full report goes to standard output only (a release build on macOS: start
/// gerdTV.app/Contents/MacOS/gerdTV from a terminal; the system log doesn't have it).
Widget readableErrorBox(FlutterErrorDetails details) {
  final ownFrames = '${details.stack ?? ''}'
      .split('\n')
      .where((line) => line.contains('package:gerdtv/'))
      .take(3);
  return ErrorWidget.withDetails(
    message: [
      '${details.exception}',
      if (details.context != null) '${details.context}',
      ...ownFrames,
    ].join('\n'),
    error: details.exception is FlutterError
        ? details.exception as FlutterError
        : null,
  );
}

class GerdTvApp extends StatefulWidget {
  const GerdTvApp({super.key, required this.session, this.tv = false});
  final Session session;

  /// Android TV's layout (TvScope: PlatformBridge.isTv, or GERDTV_TV=true).
  final bool tv;

  @override
  State<GerdTvApp> createState() => _GerdTvAppState();
}

class _GerdTvAppState extends State<GerdTvApp> {
  @override
  void initState() {
    super.initState();
    // One global input watch for the app (StillWatching): pointer events and keys restart the 4 h idle timer.
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
    HardwareKeyboard.instance.addHandler(_onKey);
    widget.session.stillWatching.asking.addListener(_onStillWatching);
  }

  @override
  void didUpdateWidget(GerdTvApp old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session) {
      old.session.stillWatching.asking.removeListener(_onStillWatching);
      widget.session.stillWatching.asking.addListener(_onStillWatching);
    }
  }

  @override
  void dispose() {
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
    HardwareKeyboard.instance.removeHandler(_onKey);
    widget.session.stillWatching.asking.removeListener(_onStillWatching);
    super.dispose();
  }

  void _onPointer(PointerEvent _) {
    // While the "Still watching?" dialog is open it handles taps itself so clicking Stop isn't pre-empted.
    if (!widget.session.stillWatching.asking.value) {
      widget.session.stillWatching.active();
    }
  }

  bool _onKey(KeyEvent _) {
    // While asking, the dialog handles keys so Tab/arrows can reach Stop; always return false so keys still work.
    if (!widget.session.stillWatching.asking.value) {
      widget.session.stillWatching.active();
    }
    return false;
  }

  void _onStillWatching() {
    if (!widget.session.stillWatching.asking.value) return;
    unawaited(
      showStillWatchingDialog(
        widget.session.navigatorKey,
        widget.session.stillWatching,
        onStop: () => unawaited(widget.session.stopPlayback()),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // The look the user picked (Settings → Appearance → Theme) applies at once.
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.session.theme,
        PlatformBridge.reduceTransparency,
      ]),
      builder: (context, _) => _app(widget.session.theme.value),
    );
  }

  Widget _app(ThemePrefs prefs) {
    final session = widget.session;
    final tv = widget.tv;
    final touch = hasMiniPlayer(tv: tv);
    // Apple's Reduce Transparency turns the glass solid (Flutter doesn't pass it on itself).
    final glass = !PlatformBridge.reduceTransparency.value;
    return MaterialApp(
      navigatorKey: session.navigatorKey,
      // TV: sheets and dialogs open on their obvious choice (it checks TvScope itself).
      navigatorObservers: [OpeningFocus(), session.pages],
      // The now-playing bar around every screen (playback continues until Stop or another stream): AppFrame.
      // One-hand use (Settings → Appearance) applies at once on every page: Reach.
      builder: (context, child) => ValueListenableBuilder(
        valueListenable: session.reach,
        builder: (context, reach, _) => Reach(
          leftHand: reach.leftHand,
          searchBottom: reach.searchBottom,
          child: AppFrame(
            tv: tv,
            navigator: session.navigatorKey,
            bars: [
              (
                bar: UpdateBar(session: session),
                phoneTop: false,
                shows: () => UpdateBar.shows(session),
              ),
              // Touch devices have the mini player instead, a TV the menu's Now playing: the remote can't reach a
              // bar under the app.
              if (!tv && !touch)
                (
                  bar: NowPlayingBar(session: session),
                  phoneTop: false,
                  shows: () => NowPlayingBar.shows(session),
                ),
              (
                bar: CastBar(session: session),
                phoneTop: true,
                shows: () => CastBar.shows(session),
              ),
            ],
            watch: Listenable.merge([
              UpdateBar.watch(session),
              NowPlayingBar.watch(session),
              CastBar.watch(session),
            ]),
            mini: touch
                ? (
                    player: MiniPlayer(session: session),
                    playing: session.nowPlaying,
                  )
                : null,
            child: child!,
          ),
        ),
      ),
      // The window/task title; the visible name is "gerdTV" in every language.
      onGenerateTitle: (context) => AppLocalizations.of(context).appTitle,
      // Not AppLocalizations.localizationsDelegates: gen-l10n still lists flutter_localizations' Material delegate,
      // whose type material_ui widgets don't find ("No MaterialLocalizations found"). material_ui's own list instead.
      localizationsDelegates: const [
        AppLocalizations.delegate,
        ...GlobalMaterialLocalizations.delegates,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      theme: gerdTheme(Brightness.light, prefs, glass),
      darkTheme: gerdTheme(Brightness.dark, prefs, glass),
      // The system's high contrast: solid surfaces instead of glass.
      highContrastTheme: gerdTheme(Brightness.light, prefs, false),
      highContrastDarkTheme: gerdTheme(Brightness.dark, prefs, false),
      themeMode: prefs.mode,
      // More than the session's state: the shell's sections follow the library (none before the first login) and
      // Premiumize, and its pages read these keys and the logo while they build. Not a sync's or a guide refresh's
      // start and end, which redid the whole page each time: the pages that show those listen themselves.
      home: Watch(
        listenable: session,
        value: () => (
          session.state,
          session.library,
          session.profile,
          session.generation,
          session.premiumizeToken,
          session.tmdbKey,
          session.footballDataToken,
          session.logo,
        ),
        builder: (context, of) => switch (of.$1) {
          SessionState.loading => const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          ),
          SessionState.needsSetup => WelcomeScreen(session: session),
          SessionState.choosing => ProfilePicker(session: session),
          SessionState.ready => Shell(session: session),
        },
      ),
    );
  }
}

/// Moves focus and scrolls the target into view from either side. Flutter's own Tab step only scrolls when the
/// target lies past the end of the view, but in a scrolled list the next control in reading order can lie above it
/// (built just off-screen): keyboard and remote users then lost sight of the focus (found by the screen check).
/// Both steps do nothing for a target that is already visible, so visible moves never jump.
void revealFocus(
  FocusNode node, {
  ScrollPositionAlignmentPolicy? alignmentPolicy,
  double? alignment,
  Duration? duration,
  Curve? curve,
}) {
  node.requestFocus();
  final context = node.context;
  if (context == null) return;
  // Measured before ensureVisible jumps: afterwards a list's rects are still those of the last layout, while a
  // SingleChildScrollView's have moved already.
  final position = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
  final target = position == null ? null : _clearOfBars(context, position);
  final d = duration ?? Duration.zero;
  final c = curve ?? Curves.ease;
  for (final policy in const [
    ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
  ]) {
    Scrollable.ensureVisible(
      context,
      alignmentPolicy: policy,
      duration: d,
      curve: c,
    );
  }
  if (position == null || target == null || target == position.pixels) return;
  if (d == Duration.zero) {
    position.jumpTo(target);
  } else {
    unawaited(position.animateTo(target, duration: d, curve: c));
  }
}

/// Where [position]'s list has to stand so [context]'s control is clear of the bars lying over the list's ends (the
/// phones' frosted bottom bar, a hero's search field: the list's MediaQuery padding); null when it is already.
double? _clearOfBars(BuildContext context, ScrollPosition position) {
  if (!position.hasPixels ||
      !position.hasContentDimensions ||
      position.axisDirection != AxisDirection.down) {
    return null;
  }
  final list = position.context.storageContext;
  final padding = MediaQuery.paddingOf(list);
  if (padding.top == 0 && padding.bottom == 0) return null;
  final box = context.findRenderObject();
  final view = list.findRenderObject();
  if (box is! RenderBox ||
      view is! RenderBox ||
      !box.hasSize ||
      !view.hasSize) {
    return null;
  }
  final rect = MatrixUtils.transformRect(
    box.getTransformTo(view),
    Offset.zero & box.size,
  );
  final below = rect.bottom - (view.size.height - padding.bottom);
  final above = rect.top - padding.top;
  final delta = below > 0
      ? below
      : above < 0
      ? above
      : 0.0;
  if (delta == 0) return null;
  return (position.pixels + delta).clamp(
    position.minScrollExtent,
    position.maxScrollExtent,
  );
}
