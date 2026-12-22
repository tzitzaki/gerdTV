// New, because nothing owns the recordings' rules on the app side: file names every file system takes, and when a
// start needs the connection something else holds.
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/names.dart' show sizeLabel;
import 'package:gerdtv/screens/recordings_screen.dart';
import 'package:gerdtv/services/recordings.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/theme.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

class _RecLibrary extends Fake implements Library {
  final rules = <SeriesRuleRow>[];
  final recs = <RecordingInfo>[];

  @override
  List<SeriesRuleRow> seriesRules() => List.of(rules);

  @override
  Future<void> setSeriesRule({
    required SeriesRuleInfo rule,
    required bool on_,
  }) async {
    rules.removeWhere((r) => r.rule == rule);
  }

  @override
  List<RecordingInfo> recordings() => List.of(recs);

  @override
  Future<void> deleteRecording({required int id}) async {
    recs.removeWhere((r) => r.id == id);
  }
}

void main() {
  test('file names lose what file systems refuse', () {
    final at = DateTime(2026, 11, 26, 20, 5);
    for (final (title, want) in [
      ('Tagesschau', 'Tagesschau 2026-11-26 20.05.ts'),
      ('AC/DC: Live?', 'AC DC  Live 2026-11-26 20.05.ts'),
      ('  ', 'gerdTV 2026-11-26 20.05.ts'),
    ]) {
      expect(recordingFileName(title, at), want, reason: title);
    }
  });

  test(
    'what planned recordings still write, an unmeasured channel guessed',
    () {
      expect(recordingBytes([(10, 800), (10, 0)]), 1000 + 10 * 1000000);
    },
  );

  test('a start needs the connection only when the account is full', () {
    const free = 'free:de:zdf', pluto = 'free:pluto:p1';
    for (final (limit, key, recording, playing, want) in [
      (
        1,
        'live:1',
        <String>[],
        'live:2',
        true,
      ), // watching takes the one connection
      (1, 'live:1', <String>[], null, false),
      (2, 'live:1', <String>[], 'live:2', false),
      (2, 'live:1', ['live:3'], 'live:2', true),
      (
        null,
        'live:1',
        ['live:3', 'live:4', 'live:5'],
        'live:2',
        false,
      ), // M3U without a known limit: no check
      (
        1,
        free,
        <String>[],
        'live:2',
        false,
      ), // free TV needs no provider connection …
      (1, 'live:1', [pluto], free, false), // … and holds none
    ]) {
      expect(
        needsConnection(
          limit: limit,
          key: key,
          recording: recording,
          playing: playing,
        ),
        want,
        reason: '$limit $key $recording $playing',
      );
    }
    expect((sizeLabel(350000000), sizeLabel(1400000000)), ('350 MB', '1.4 GB'));
  });

  testWidgets(
    'TV: removing a series rule or recording moves focus to next, prev, then nearest control',
    (tester) async {
      useFakeCore();
      await initializeDateFormatting();
      RecordingInfo rec(int id, String title) => RecordingInfo(
        id: id,
        itemKey: 'live:$id',
        title: title,
        start: 1700000000,
        stop: 1700003600,
        state: 'done',
        file: '',
        message: '',
        bytes: BigInt.zero,
      );
      SeriesRuleRow rule(String title) => SeriesRuleRow(
        rule: SeriesRuleInfo(itemKey: 'live:1', title: title, record: true),
      );
      final lib = _RecLibrary()
        ..rules.addAll([rule('Rule A'), rule('Rule B'), rule('Rule C')])
        ..recs.addAll([rec(1, 'Rec 1'), rec(2, 'Rec 2')]);
      final session = Session(appDir: '/nonexistent')..library = lib;
      addTearDown(session.dispose);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          navigatorObservers: [OpeningFocus()],
          builder: (context, child) => TvScope(tv: true, child: child!),
          home: RecordingsScreen(session: session),
        ),
      );
      await tester.pumpAndSettle();

      bool focusedIn(Key key) => find
          .descendant(
            of: find.byKey(key),
            matching: find.byWidgetPredicate(
              (w) => w == FocusManager.instance.primaryFocus?.context?.widget,
            ),
          )
          .evaluate()
          .isNotEmpty;

      // Focus Rule B's delete button -> removing moves focus to Rule C (next).
      Focus.of(
        tester.element(
          find.descendant(
            of: find.byKey(const Key('rule.delete.live:1.Rule B.true')),
            matching: find.byType(Icon),
          ),
        ),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('rule.delete.live:1.Rule C.true')), isTrue);

      // Removing Rule C (last rule) -> moves to Rule A (previous).
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('rule.delete.live:1.Rule A.true')), isTrue);

      // Removing Rule A (only rule) -> moves to the first recording below.
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('recording.delete.1')), isTrue);

      // Delete Rec 1 via confirmation dialog -> moves to Rec 2 (next).
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('recording.deleteConfirm')));
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('recording.delete.2')), isTrue);
    },
  );
}
