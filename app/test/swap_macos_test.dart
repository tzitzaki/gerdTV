// New, because nothing owned the macOS update swap: it waits until gerdTV has quit, installs the new bundle, and
// puts the old one back when copying fails; extended: the download is deleted once installed, kept after a failure;
// extended: gerdTV starts again only when Install and restart asked for it (the "reopen" file), not after a quit;
// extended: an ended gerdTV that nobody reaped yet (a zombie) counts as quit (the wait has no time limit any more);
// extended: a swap that doesn't end within [swapLimit] fails with the script's log and the waited-for process's state
// (a 30 s timeout was seen twice in the pre-push hook under load and never reproduced: the next one names its cause).
// Run on any platform with cp standing in for ditto.
// The file's timeout sits above [swapLimit]: under the default 30 s the test was cut off before its own limit could
// report the script's log and the process states (seen twice in the pre-push hook under load, as a bare timeout).
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Future<(Directory, String)> setUp(String version) async {
  // In memory where the system has that (Linux): on a stalled disk the script's `mv` alone hung for 17 s.
  final memory = Directory('/dev/shm');
  final root = (memory.existsSync() ? memory : Directory.systemTemp)
      .createTempSync('gerdtv-swap');
  for (final (name, v) in [
    ('Applications/gerdTV.app', 'v1'),
    ('new/gerdTV.app', version),
  ]) {
    File('${root.path}/$name/Contents/version').createSync(recursive: true);
    File('${root.path}/$name/Contents/version').writeAsStringSync(v);
  }
  File('${root.path}/Downloads/gerdTV-macos.zip').createSync(recursive: true);
  File(
    '${root.path}/swap-macos.sh',
  ).writeAsStringSync(File('assets/update/swap-macos.sh').readAsStringSync());
  return (root, '${root.path}/Applications/gerdTV.app');
}

/// A swap takes about 2 s (the stand-in's life); far more means the script's wait didn't end.
const swapLimit = Duration(seconds: 20);

Future<int> swap(
  Directory root,
  String old, {
  required String copy,
  bool reopen = false,
  int? pid,
}) async {
  if (reopen) File('${root.path}/reopen').writeAsStringSync('');
  // A stand-in for gerdTV that quits after 2 s: the swap must wait for it.
  final app = pid == null ? await Process.start('sleep', ['2']) : null;
  final waitedFor = pid ?? app!.pid;
  final script = await Process.start(
    'bash',
    [
      '${root.path}/swap-macos.sh',
      '$waitedFor',
      old,
      '${root.path}/new/gerdTV.app',
      '${root.path}/Downloads/gerdTV-macos.zip',
    ],
    // "Opening" gerdTV leaves a mark, so the test sees whether it was started again.
    environment: {
      'GERDTV_COPY': copy,
      'GERDTV_OPEN': 'touch ${root.path}/opened',
    },
  );
  try {
    return await script.exitCode.timeout(swapLimit);
  } on TimeoutException {
    // Debugging aid: what the script was waiting for (`ps` state Z = a zombie, which counts as quit) and what it
    // logged. The script and the stand-in are ended so the next test starts clean.
    final ps = await Process.run('ps', [
      '-o',
      'pid,stat,etime,args',
      '-p',
      '$waitedFor',
    ]);
    // The script itself and what it runs at the moment (its log's last step says where it is); `ps -A` and a
    // filter here, as macOS's ps has no --ppid.
    final all = await Process.run('ps', [
      '-A',
      '-o',
      'pid,ppid,stat,etime,args',
    ]);
    final scriptPs = (all.stdout as String)
        .split('\n')
        .where((l) {
          final f = l.trim().split(RegExp(r'\s+'));
          return f.length > 1 &&
              (f[0] == '${script.pid}' || f[1] == '${script.pid}');
        })
        .join('\n');
    // Already gone: the script ended, only its exit code hadn't arrived when the timer fired (seen once, while the
    // disk stalled every test for 28 s; the log showed a finished swap). A hung script is still listed.
    if (all.exitCode == 0 && scriptPs.isEmpty) return await script.exitCode;
    script.kill();
    app?.kill();
    final log = File('${root.path}/swap.log');
    fail(
      'swap still running after ${swapLimit.inSeconds} s; waited-for pid $waitedFor:\n${ps.stdout}'
      'the script and its children:\n$scriptPs'
      'swap.log:\n${log.existsSync() ? log.readAsStringSync() : '(none)'}',
    );
  }
}

void main() {
  test(
    'the new bundle replaces the installed one once gerdTV has quit',
    () async {
      final (root, old) = await setUp('v2');
      addTearDown(() => root.deleteSync(recursive: true));
      final started = DateTime.now();
      expect(await swap(root, old, copy: 'cp -R'), 0);
      expect(
        DateTime.now().difference(started).inMilliseconds,
        greaterThan(1500),
        reason: 'waited for the app',
      );
      expect(File('$old/Contents/version').readAsStringSync(), 'v2');
      expect(
        Directory('${root.path}/Applications/gerdTV.previous.app').existsSync(),
        isFalse,
      );
      expect(
        File('${root.path}/swap.log').readAsStringSync(),
        contains('installed'),
      );
      expect(
        File('${root.path}/Downloads/gerdTV-macos.zip').existsSync(),
        isFalse,
        reason: 'the download is deleted',
      );
      expect(Directory('${root.path}/new/gerdTV.app').existsSync(), isFalse);
      expect(
        File('${root.path}/opened').existsSync(),
        isFalse,
        reason: 'a quit stays a quit',
      );
    },
  );

  test('an ended gerdTV nobody reaped yet counts as quit', () async {
    final (root, old) = await setUp('v2');
    addTearDown(() => root.deleteSync(recursive: true));
    // The background sleep ends at once, but its parent (the exec'd long sleep) never waits for it: a zombie.
    final parent = await Process.start('sh', [
      '-c',
      r'sleep 0.1 & echo $!; exec sleep 30',
    ]);
    addTearDown(parent.kill);
    final zombie = int.parse(
      (await parent.stdout.transform(const SystemEncoding().decoder).first)
          .trim(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(await swap(root, old, copy: 'cp -R', pid: zombie), 0);
    expect(File('$old/Contents/version').readAsStringSync(), 'v2');
  });

  test('Install and restart starts gerdTV again', () async {
    final (root, old) = await setUp('v2');
    addTearDown(() => root.deleteSync(recursive: true));
    expect(await swap(root, old, copy: 'cp -R', reopen: true), 0);
    expect(File('$old/Contents/version').readAsStringSync(), 'v2');
    expect(File('${root.path}/opened').existsSync(), isTrue);
  });

  test('a failed copy puts the previous version back', () async {
    final (root, old) = await setUp('v2');
    addTearDown(() => root.deleteSync(recursive: true));
    await swap(root, old, copy: 'false');
    expect(File('$old/Contents/version').readAsStringSync(), 'v1');
    expect(
      File('${root.path}/swap.log').readAsStringSync(),
      contains('previous version is back'),
    );
    expect(
      File('${root.path}/Downloads/gerdTV-macos.zip').existsSync(),
      isTrue,
      reason: 'kept for another try',
    );
  });
}
