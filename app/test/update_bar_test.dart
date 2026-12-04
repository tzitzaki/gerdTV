// New, because nothing owned it: gerdTV tells about a new version by itself. A version found by the update check
// shows the bar under the app with this platform's step; closing it hides it for that version, and a newer one
// shows it again. The checks themselves (signature, version, platform) are the core's tests (update.rs).
// Extended: the bar is pumped where the app puts it (GerdTvApp's builder, outside the navigator). Its close button's
// tooltip needs an overlay there; without one the whole window turned into a grey error box on macOS.
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/update.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';
import 'support/memory_secrets.dart';

class _UpdateCore extends FakeCore {
  String version = '0.991231.1';

  @override
  Future<UpdateInfo?> crateApiUpdateCheckUpdate({
    required String platform,
  }) async => UpdateInfo(
    version: version,
    notes: 'Notes',
    asset: 'gerdTV-linux-x64-$version.tar.gz',
    size: BigInt.one,
    sha256: '00',
    minOs: '',
    url: 'https://example.invalid/$version',
  );
}

void main() {
  late _UpdateCore core;
  setUpAll(() => core = useFakeCore(_UpdateCore()) as _UpdateCore);

  testWidgets(
    'a new version shows the bar; closed it stays away until a newer one',
    (tester) async {
      final session = Session(secrets: MemorySecrets(), appDir: '/nonexistent');
      await tester.pumpWidget(GerdTvApp(session: session));
      expect(find.byKey(const Key('update.bar')), findsNothing);
      await session.updater.check();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('Version 0.991231.1 is available'), findsOneWidget);
      // Not fetched yet (the test runs as Linux): the step fetches first.
      expect(find.text('Download'), findsOneWidget);
      // Readable on the bar's colour: the step and the close button use its foreground (the button's default
      // primary-coloured text was nearly invisible on the iPhone).
      final bar = Theme.of(tester.element(find.byKey(const Key('update.bar'))))
          .colorScheme
          .onPrimaryContainer;
      final step = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byKey(const Key('update.bar.action')),
          matching: find.byType(RichText),
        ),
      );
      expect(step.text.style?.color, bar);
      expect(
        IconTheme.of(
          tester.element(
            find.descendant(
              of: find.byKey(const Key('update.bar.close')),
              matching: find.byType(Icon),
            ),
          ),
        ).color,
        bar,
      );
      await tester.tap(find.byKey(const Key('update.bar.close')));
      await tester.pump();
      expect(find.byKey(const Key('update.bar')), findsNothing);
      await session.updater.check(); // the same version again: stays closed
      await tester.pump();
      expect(find.byKey(const Key('update.bar')), findsNothing);
      core.version = '0.991231.2';
      await session.updater.check();
      await tester.pump();
      expect(find.text('Version 0.991231.2 is available'), findsOneWidget);
    },
  );
}
