// gerdTV app entry point: loads the Rust core and libmpv, opens the saved account (cache first, then a background
// sync) or shows the first-run setup.
//
// Debug hints: a crash before the first frame in RustLib.init() means the native library wasn't bundled or found
// (Cargokit, app/rust_builder; see docs/ARCHITECTURE.md, "The seam"). Missing German strings: app/lib/l10n/*.arb.

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'l10n/gen/app_localizations.dart';
import 'licences.dart';
import 'platform/engine.dart';
import 'platform/platform_bridge.dart';
import 'platform/sandbox_migration.dart';
import 'screens/cast_ui.dart';
import 'screens/now_playing_bar.dart';
import 'screens/player_screen.dart';
import 'screens/devices_screen.dart';
import 'screens/profile_picker.dart';
import 'screens/shell.dart';
import 'screens/update_bar.dart';
import 'screens/welcome_screen.dart';
import 'services/reminders.dart';
import 'services/tv_home.dart';
import 'services/session.dart';
import 'src/rust/api/logos.dart';
import 'src/rust/frb_generated.dart';
import 'theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  ErrorWidget.builder = readableErrorBox;
  await RustLib.init();
  registerBundledLicences();
  // Logos and posters are kept on disk (the OS may clear this folder; they are fetched again then).
  initLogoCache(dir: '${(await getApplicationCacheDirectory()).path}/logos');
  if (Platform.isMacOS) {
    // First start without the sandbox: copy the old container's data over (see sandbox_migration.dart).
    final copied = migrateSandboxData(
      sandboxSupportDir(
        Platform.environment['HOME'] ?? '',
        'world.zakis.gerdtv',
      ),
      await getApplicationSupportDirectory(),
    );
    if (copied > 0) debugPrint('sandbox-migration: copied $copied files');
  }
  // The player engine (Settings → Playback): on Linux applied before this process loaded anything
  // (linux/runner/main.cc), on Android here (engine.dart).
  startEngine((await getApplicationSupportDirectory()).path);
  final session = Session();
  // A tapped reminder, a Mac menu bar channel or a quick action plays its item (it may have left the catalogue
  // since: then nothing happens). With the player already open it switches there, as zapping does: a second player
  // route would close the first one's video window when it goes.
  Future<void> openKey(String key) async {
    final item = await session.library?.item(key: key);
    if (item == null) return;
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
  final tv = TvScope.forced || await PlatformBridge.isTv();
  // A TV plays only in front (owner decision): Home or another app stops the stream, no background playback and no
  // picture-in-picture (the native side ignores setFloating there). Recordings run on, they aren't playback.
  if (tv) {
    AppLifecycleListener(onHide: () => unawaited(session.stopPlayback()));
  }
  // Android TV: the soft keyboard waits for OK on a field (FieldDpadKeys in theme.dart).
  runApp(GerdTvApp(session: session, tv: tv));
}

/// What wraps the app's navigator (MaterialApp.builder; the widget tests build the same): the TV layout's switch
/// (TvScope; on a TV the screen's padding is the overscan margin, so SafeAreas keep clear of the edge, and the TV's
/// theme additions), one focus policy for every route, sheet and menu (see revealFocus), the arrows leaving text
/// fields (FieldDpadKeys), Esc or the mouse's back button closing the top page (BackKeys), and [bars] below.
class AppFrame extends StatelessWidget {
  const AppFrame({
    super.key,
    required this.tv,
    required this.navigator,
    required this.child,
    this.bars = const [],
  });
  final bool tv;
  final GlobalKey<NavigatorState> navigator;
  final Widget child;
  final List<Widget> bars;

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
            child: Column(
              children: [
                Expanded(
                  child: FieldDpadKeys(
                    tv: tv,
                    child: BackKeys(navigator: navigator, child: child),
                  ),
                ),
                ...bars,
              ],
            ),
          ),
        ),
      ),
    ),
  );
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

class GerdTvApp extends StatelessWidget {
  const GerdTvApp({super.key, required this.session, this.tv = false});
  final Session session;

  /// Android TV's layout (TvScope: PlatformBridge.isTv, or GERDTV_TV=true).
  final bool tv;

  @override
  Widget build(BuildContext context) {
    // The look the user picked (Settings → Appearance → Theme) applies at once.
    return ValueListenableBuilder<ThemePrefs>(
      valueListenable: session.theme,
      builder: (context, prefs, _) => _app(prefs),
    );
  }

  Widget _app(ThemePrefs prefs) {
    return MaterialApp(
      navigatorKey: session.navigatorKey,
      // The now-playing bar below every screen (playback continues until Stop or another stream): AppFrame.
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
              UpdateBar(session: session),
              // On a TV the menu's Now playing instead: the remote can't reach a bar under the app.
              if (!tv) NowPlayingBar(session: session),
              CastBar(session: session),
            ],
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
      theme: gerdTheme(Brightness.light, prefs),
      darkTheme: gerdTheme(Brightness.dark, prefs),
      themeMode: prefs.mode,
      home: ListenableBuilder(
        listenable: session,
        builder: (context, _) => switch (session.state) {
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
  for (final policy in const [
    ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
  ]) {
    Scrollable.ensureVisible(
      context,
      alignmentPolicy: policy,
      duration: duration ?? Duration.zero,
      curve: curve ?? Curves.ease,
    );
  }
}
