// Playback journeys against the testkit's fault server, through real libmpv (media_kit) and the Rust watchdog:
// the Balanced preset is applied and a cut live stream comes back by itself (and the recovery is logged).
// The refused-stream case is hard_error_test.dart (own process).
// Needs the fault server: `just test-integration` starts it and passes its URL as GERDTV_FAULT_SERVER.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/player/picture.dart';
import 'package:gerdtv/player/track_prefs.dart';
import 'package:gerdtv/player/watchdog_adapter.dart';
import 'package:gerdtv/src/rust/api/playback.dart' show MpvOption;

import 'support.dart' show initCore;

import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';

import 'support.dart' show control, faultServer;

/// Polls [check] every 100 ms until it holds or [timeout] passes.
Future<void> waitFor(
  bool Function() check,
  Duration timeout,
  String what,
) async {
  final end = DateTime.now().add(timeout);
  while (!check()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// A player as the app makes it, plus the headless-runner setting: no audio device and no video controller here,
/// and with neither output mpv ends the file at once, so a null audio output keeps a decodable stream "playing".
Future<Player> headlessPlayer() async {
  final player = Player(configuration: WatchdogAdapter.playerConfiguration);
  await (player.platform as NativePlayer).setProperty('ao', 'null');
  return player;
}

void main() {
  // A hang fails the test after 5 minutes, with its name and output, instead of running into CI's job limit
  // (the integration binding's default is no timeout at all; the CLI's --timeout doesn't reach it).
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().defaultTestTimeout =
      const Timeout(Duration(minutes: 5));
  setUpAll(() async {
    await initCore();
    MediaKit.ensureInitialized();
  });

  // Each test creates and disposes its player inside runAsync: real time, real platform callbacks.
  testWidgets(
    'live TS plays with the Balanced preset and recovers after a drop',
    (tester) async {
      expect(
        faultServer,
        isNotEmpty,
        reason: 'run through `just test-integration`',
      );
      await tester.runAsync(() async {
        final player = await headlessPlayer();
        final health = <(String, bool)>[];
        var paused = false;
        final adapter = WatchdogAdapter(
          player,
          onHealth: (trigger, attempts, recovered, secs) {
            health.add((trigger, recovered));
          },
          userPaused: () => paused,
        );
        var maxAttempt = 0;
        adapter.reconnecting.addListener(() {
          if (adapter.reconnecting.value > maxAttempt) {
            maxAttempt = adapter.reconnecting.value;
          }
        });

        // A profile's own User-Agent lasts until the next start, which puts mpv's default back.
        final native = player.platform as NativePlayer;
        final mpvDefault = await native.getProperty('user-agent');
        await adapter.play(
          ({required hls}) => '$faultServer/live/ch1.${hls ? 'm3u8' : 'ts'}',
          live: true,
          userAgent: 'Player/1.0',
          extraOptions: [
            ...trackOptions(audio: 'de', subtitle: subtitlesOff),
            ...deinterlaceOptions(on: true, defaultHwdec: 'no'),
          ],
        );
        // mpv keeps the choice past media_kit's own open.
        expect(await native.getProperty('alang'), 'de,deu,ger');
        expect(await native.getProperty('options/sid'), 'no');
        // mpv 0.36 (media_kit's on Apple and Android) has no "auto" and keeps the "yes" set before it (picture.dart).
        expect(await native.getProperty('deinterlace'), anyOf('auto', 'yes'));
        expect(await native.getProperty('user-agent'), 'Player/1.0');
        await adapter.play(
          ({required hls}) => '$faultServer/live/ch1.${hls ? 'm3u8' : 'ts'}',
          live: true,
        );
        expect(await native.getProperty('user-agent'), mpvDefault);
        // Zapped faster than a start takes: the last one plays, the overtaken ones neither fail nor get in its way
        // ("Already observed" ended the last start, and an earlier channel played under its name).
        await Future.wait([
          for (final n in [3, 4, 5, 1])
            adapter.play(
              ({required hls}) =>
                  '$faultServer/live/ch$n.${hls ? 'm3u8' : 'ts'}',
              live: true,
              userAgent: 'Zap/$n',
            ),
        ]);
        await waitFor(
          () =>
              player.state.playlist.medias.lastOrNull?.uri ==
              '$faultServer/live/ch1.ts',
          const Duration(seconds: 10),
          'the last channel to open',
        );
        expect(await native.getProperty('user-agent'), 'Zap/1');
        // Balanced: it starts with 1 s; mpv waits for the whole 8 s only after a stutter (FullBuffer).
        Future<double> wait() async =>
            double.parse(await native.getProperty('cache-pause-wait'));
        expect(await wait(), 1);
        await waitFor(
          () => player.state.position > const Duration(seconds: 1),
          const Duration(seconds: 30),
          'first playback',
        );
        // Zapped while it plays: a last position of the old channel, here right before the new one opens, is none of
        // the new one's. It counted as playing, so the new one's first loading was a stutter: 8 s to a picture.
        await adapter.play(({required hls}) {
          // ignore: invalid_use_of_protected_member
          native.positionController.add(
            player.state.position + const Duration(seconds: 1),
          );
          return '$faultServer/live/ch2.${hls ? 'm3u8' : 'ts'}';
        }, live: true);
        await waitFor(
          () => player.state.position > const Duration(milliseconds: 100),
          const Duration(seconds: 30),
          'the next channel',
        );
        expect(await wait(), 1);

        // The stream is cut and the server answers 503 for a while: FFmpeg's own reconnect fails, the watchdog
        // takes over (Reconnecting 1, 2 …) and plays again once the server is healthy.
        await control('/_fault/set?kind=status&n=503');
        await control('/_fault/cut');
        await waitFor(
          () => adapter.reconnecting.value > 0,
          const Duration(seconds: 40),
          'the watchdog to step in',
        );
        await Future<void>.delayed(const Duration(seconds: 3));
        await control('/_fault/set?kind=none');
        final before = player.state.position;
        await waitFor(
          () =>
              adapter.reconnecting.value == 0 &&
              player.state.position != before,
          const Duration(seconds: 60),
          'recovery',
        );
        expect(maxAttempt, greaterThanOrEqualTo(1));
        expect(
          health,
          isNotEmpty,
          reason: 'the recovery is logged for stream_health',
        );
        expect(health.last.$2, isTrue);

        // An engine without a filter: it plays on without it (it reconnected for good, without a picture).
        await adapter.play(
          ({required hls}) => '$faultServer/live/ch3.${hls ? 'm3u8' : 'ts'}',
          live: true,
          extraOptions: const [
            MpvOption(name: 'af', value: 'lavfi=[nosuchfilter]'),
          ],
        );
        await waitFor(
          () =>
              adapter.reconnecting.value == 0 &&
              player.state.position > const Duration(seconds: 1),
          const Duration(seconds: 30),
          'playback without the missing filter',
        );

        // Paused while a channel opens, or before a reload: it opens paused (it played on under a paused player).
        paused = true;
        await adapter.play(
          ({required hls}) => '$faultServer/live/ch2.${hls ? 'm3u8' : 'ts'}',
          live: true,
        );
        for (final what in ['the new channel', 'the reload']) {
          await waitFor(
            () => player.state.buffer > Duration.zero,
            const Duration(seconds: 30),
            what,
          );
          expect(player.state.playing, isFalse, reason: what);
          expect(await native.getProperty('pause'), 'yes', reason: what);
          if (what == 'the new channel') {
            // The reload's own start: the old stream's buffer would pass for the new one's.
            final reopened = player.stream.buffer.firstWhere(
              (b) => b == Duration.zero,
            );
            adapter.networkChanged();
            await reopened.timeout(const Duration(seconds: 10));
          }
        }
        await adapter.stop();
        await player.dispose();
      });
    },
  );
}
