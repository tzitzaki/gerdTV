// New, because nothing owns the phone as remote (services/remote.dart): on the target, the D-pad and Back reach the
// screens as its own remote's keys would, and each command goes where it belongs (the player's zapping, Play on…,
// the system volume); on the remote, a command goes over the LAN, a device reached through the relay skips its LAN
// address for a while, and the status' position moves on while it plays; the remote button shows only while an app
// answers, its sheet sends the presses, and Play on… sends the item and opens the remote (remote_sheet.dart). The transport (keys, LAN, relay, strangers
// refused) is the core's test (pairing.rs).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/platform/platform_bridge.dart';
import 'package:gerdtv/screens/remote_sheet.dart';
import 'package:gerdtv/services/devices.dart';
import 'package:gerdtv/services/remote.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/services/together.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/pairing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' show Player, PlayerState;

import 'support/fake_core.dart';

class _RemoteCore extends FakeCore {
  /// The address and command of everything sent, and the next answers' route.
  final sentTo = <String>[];
  final commands = <String>[];
  bool lan = true;
  String? fails;

  /// How long a press (anything but a status question) takes to answer, e.g. through the relay.
  Duration slow = Duration.zero;

  @override
  Future<RemoteAnswer> crateApiPairingPairRemote({
    required String addr,
    required DeviceInfo me,
    int? port,
    required PeerInfo peer,
    String? relayWeb,
    required String command,
  }) async {
    sentTo.add(addr);
    commands.add(command);
    final f = fails;
    if (f != null) throw f;
    if (command != '{"c":"status"}') await Future<void>.delayed(slow);
    return RemoteAnswer(
      status: jsonEncode({
        'title': 'News',
        'playing': true,
        'pos': 10,
        'dur': 60,
      }),
      lan: lan && addr.isNotEmpty,
    );
  }
}

const _movie = ItemInfo(
  key: 'movie:7',
  kind: ItemKind.movie,
  name: 'A film',
  category: '',
  logo: '',
  archiveDays: 0,
  group: '',
);

const _tv = PeerInfo(
  device: DeviceInfo(id: 'tv1', name: 'Living room TV', platform: 'android'),
  key: 'k',
  addr: '192.0.2.5:4100',
  web: '',
);

/// Watch together's two sides, joined without a network: each session's player is only a place and a pause.
class _Player extends Fake implements Player {
  @override
  PlayerState state = const PlayerState(duration: Duration(hours: 1));
  final seeks = <int>[];
  void at(int secs) =>
      state = state.copyWith(position: Duration(seconds: secs));
  @override
  Future<void> seek(Duration to) async {
    seeks.add(to.inSeconds);
    at(to.inSeconds);
  }
}

class _Side extends Fake implements Session {
  _Side? other;
  bool gone = false;
  final opened = <String>[];
  @override
  final nowPlaying = ValueNotifier<ItemInfo?>(null);
  @override
  final userPaused = ValueNotifier<bool>(false);
  @override
  final _Player player = _Player();
  @override
  late final Devices devices = _Line(this);
  @override
  late final Together together = Together(this);
  @override
  Future<void> userPause(bool pause) async => userPaused.value = pause;

  Future<void> open(String item, Object? pos) async {
    opened.add(item);
    nowPlaying.value = _movie;
    player.at((pos! as num).round());
  }
}

/// Answers with the other side's status as it was before the command, as the core's listener does.
class _Line extends Fake implements Devices {
  _Line(this.from);
  final _Side from;
  @override
  Future<RemoteStatus> remote(
    PeerInfo peer,
    Map<String, Object?> command,
  ) async {
    final to = from.other!;
    if (to.gone) throw 'no answer';
    final answer = parseRemoteStatus(
      jsonEncode({
        'item': to.nowPlaying.value?.key ?? '',
        'playing': !to.userPaused.value,
      }),
      DateTime(2026),
    );
    await to.together.follow(
      jsonDecode(jsonEncode(command)) as Map<String, Object?>,
      to.open,
    );
    return answer;
  }
}

void main() {
  late _RemoteCore core;
  setUpAll(() => core = useFakeCore(_RemoteCore()) as _RemoteCore);

  testWidgets('the D-pad and Back reach the screens as a remote\'s keys', (
    tester,
  ) async {
    final session = Session(appDir: '/nonexistent');
    final pressed = <String>[];
    Widget button(String name) => TextButton(
      key: Key(name),
      onPressed: () => pressed.add(name),
      child: Text(name),
    );
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: session.navigatorKey,
        home: Column(children: [button('a'), button('b')]),
      ),
    );
    session.navigatorKey.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => Column(children: [button('c'), button('d')]),
      ),
    );
    await tester.pumpAndSettle();
    Focus.of(tester.element(find.text('c'))).requestFocus();
    await tester.pump();
    await session.remote.handle('{"c":"key","key":"down"}');
    await session.remote.handle('{"c":"key","key":"ok"}');
    await tester.pumpAndSettle();
    expect(pressed, ['d'], reason: 'Down moved the focus, OK pressed it');
    await session.remote.handle('{"c":"key","key":"back"}');
    await tester.pumpAndSettle();
    expect(find.text('a'), findsOneWidget, reason: 'Back left the page');
    expect(find.text('c'), findsNothing);
  });

  testWidgets('each command goes where it belongs', (tester) async {
    final session = Session(appDir: '/nonexistent');
    final player = <String>[], opened = <String>[], volume = <Object?>[];
    session.playerRemote = (c) {
      player.add(c);
      return true;
    };
    session.openKey = (key) async => opened.add(key);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformBridge.channel,
      (call) async {
        if (call.method != 'systemVolume') return null;
        volume.add((call.arguments as Map)['change']);
        return true;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        PlatformBridge.channel,
        null,
      ),
    );
    for (final c in [
      '{"c":"next"}',
      '{"c":"prev"}',
      '{"c":"fwd10"}',
      '{"c":"volUp"}',
      '{"c":"mute"}',
      '{"c":"play","item":"live:7"}',
      'not json',
      '{"c":"from a newer gerdTV"}',
    ]) {
      await session.remote.handle(c);
    }
    expect(player, ['next', 'prev', 'fwd10']);
    expect(volume, ['volUp', 'mute'], reason: "the system's (owner decision)");
    expect(opened, ['live:7']);
  });

  test('a command goes over the LAN, the relay for a while once it was used, and the status moves on', () async {
    final session = Session(appDir: '/nonexistent');
    final d = session.devices;
    d.peers.value = [_tv];
    d.relay.value = 'https://relay.example.invalid';
    var now = DateTime(2026, 12, 6, 20);
    d.clock = () => now;
    core.sentTo.clear();

    final st = await d.remote(_tv, const {'c': 'status'});
    expect(core.sentTo.last, _tv.addr);
    expect(st.title, 'News');
    expect(d.reachable.value.keys, ['tv1']);
    expect(remotePosition(st, now.add(const Duration(seconds: 5))), 15);
    expect(
      remotePosition(st, now.add(const Duration(minutes: 5))),
      60,
      reason: 'never past the end',
    );

    // Away from home: the LAN didn't answer, the relay did. The next presses go straight to the relay.
    core.lan = false;
    await d.remote(_tv, const {'c': 'toggle'});
    expect(core.sentTo.last, _tv.addr);
    await d.remote(_tv, const {'c': 'toggle'});
    expect(core.sentTo.last, '', reason: 'the LAN address is skipped');
    now = now.add(Devices.remoteRelayFor);
    await d.remote(_tv, const {'c': 'toggle'});
    expect(core.sentTo.last, _tv.addr, reason: 'tried again after a while');

    core.fails = 'timed out';
    await expectLater(d.remote(_tv, const {'c': 'status'}), throwsA(anything));
    expect(d.reachable.value, isEmpty, reason: 'the remote button hides');
    core
      ..fails = null
      ..lan = true;
  });

  testWidgets(
    'watch together: the other device follows, pausing works on both, stopping on one ends it',
    (tester) async {
      final lead = _Side(), other = _Side();
      lead.other = other;
      lead.nowPlaying.value = _movie;
      lead.player.at(600);
      Future<void> round() async {
        await tester.pump(Together.every);
        await tester.pump();
      }

      // Started while paused: the other one opens there and pauses too, and isn't taken for a user who pressed play.
      lead.userPaused.value = true;
      lead.together.start(_tv);
      await round();
      await round();
      expect(other.opened, ['movie:7']);
      expect(lead.userPaused.value, isTrue);
      expect(other.userPaused.value, isTrue);

      await lead.userPause(false);
      await round();
      expect(other.userPaused.value, isFalse);

      // A little off is left alone, a jump is followed.
      other.player.at(601);
      await round();
      expect(other.player.seeks, isEmpty);
      lead.player.at(900);
      await round();
      expect(other.player.seeks, [900]);

      // Paused on the other device: this one follows, and goes on when it does.
      await other.userPause(true);
      await round();
      await round();
      expect(lead.userPaused.value, isTrue);
      expect(other.userPaused.value, isTrue);
      await other.userPause(false);
      await round();
      await round();
      expect(lead.userPaused.value, isFalse);

      // Stopped there: it ends here and isn't opened there again; a new start opens it again.
      other.nowPlaying.value = null;
      await round();
      expect(lead.together.peer.value, isNull);
      expect(lead.together.ended.value?.device.name, _tv.device.name);
      expect(other.opened, hasLength(1));
      lead.together.start(_tv);
      await round();
      expect(other.opened, hasLength(2));

      // Gone without a word: a few missed answers, not one, end it.
      other.gone = true;
      await round();
      expect(lead.together.peer.value, isNotNull);
      await round();
      await round();
      expect(lead.together.peer.value, isNull);
    },
  );

  testWidgets(
    'the remote button shows while an app answers; its sheet sends presses; Play on… hands over',
    (tester) async {
      final session = Session(appDir: '/nonexistent');
      final d = session.devices;
      d.peers.value = [_tv];
      var now = DateTime(2026, 12, 6, 20);
      d.clock = () => now;
      core
        ..fails = 'not running'
        ..commands.clear();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: session.navigatorKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: Column(
              children: [
                RemoteButton(session: session),
                PlayOnButton(session: session, item: _movie),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('remote.open')), findsNothing);
      expect(find.byKey(const Key('details.playOn')), findsNothing);

      // A second button (another section) right after asks no second time.
      await d.probeRemotes();
      expect(core.commands, hasLength(1));
      // The TV is switched on: the next probe reaches it.
      core.fails = null;
      now = now.add(RemoteButton.probeEvery);
      await tester.pump(RemoteButton.probeEvery);
      await tester.pump();
      expect(find.byKey(const Key('remote.open')), findsOneWidget);
      expect(canPlayOn(session, _movie), isTrue);
      expect(
        canPlayOn(
          session,
          const ItemInfo(
            key: 'recording:1',
            kind: ItemKind.movie,
            name: 'Recorded here',
            category: '',
            logo: '',
            archiveDays: 0,
            group: '',
          ),
        ),
        isFalse,
        reason: 'only what the other catalogue has',
      );

      await tester.tap(find.byKey(const Key('remote.open')));
      await tester.pumpAndSettle();
      expect(find.text('News'), findsOneWidget);
      expect(find.byKey(const Key('remote.progress')), findsOneWidget);
      core.commands.clear();
      await tester.tap(find.byKey(const Key('remote.toggle')));
      await tester.tap(find.byKey(const Key('remote.down')));
      await tester.pump(RemoteSheet.afterPress);
      expect(core.commands, [
        '{"c":"toggle"}',
        '{"c":"key","key":"down"}',
        '{"c":"status"}',
      ]);

      // Typed text goes over after a pause in typing, once.
      core.commands.clear();
      await tester.ensureVisible(find.byKey(const Key('remote.type')));
      await tester.enterText(find.byKey(const Key('remote.type')), 'Kr');
      await tester.enterText(find.byKey(const Key('remote.type')), 'Krimi');
      await tester.pump(RemoteSheet.typingPause);
      expect(core.commands.first, '{"c":"search","q":"Krimi"}');
      expect(core.commands.where((c) => c.contains('search')), hasLength(1));
      await tester.pump(RemoteSheet.afterPress);

      // A slow press (through the relay): the question comes after its answer, not overtaking it. Starts right
      // after a periodic question, so the next one is pollEvery away.
      core.slow = const Duration(seconds: 1);
      core.commands.clear();
      while (core.commands.isEmpty) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      core.commands.clear();
      await tester.tap(find.byKey(const Key('remote.toggle')));
      await tester.pump(RemoteSheet.afterPress);
      expect(core.commands, [
        '{"c":"toggle"}',
      ], reason: 'not before the press answered');
      await tester.pump(core.slow - RemoteSheet.afterPress);
      await tester.pump(RemoteSheet.afterPress);
      expect(core.commands, ['{"c":"toggle"}', '{"c":"status"}']);
      core.slow = Duration.zero;
      Navigator.of(tester.element(find.text('News'))).pop();
      await tester.pumpAndSettle();

      core.commands.clear();
      await tester.tap(find.byKey(const Key('details.playOn')));
      await tester.pumpAndSettle();
      expect(core.commands.first, '{"c":"play","item":"movie:7"}');
      expect(
        find.byKey(const Key('remote.device.tv1')),
        findsOneWidget,
        reason: 'the remote opens for the device it plays on',
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
}
