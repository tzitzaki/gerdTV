// New, because nothing owned it: with a remote (Shield), Up/Down must leave a text field for the next control, and the
// control must scroll into view. Flutter's text-editing shortcuts take the arrows inside a field, so before the fix the
// focus stayed in the server field and the rest of the setup form was unreachable. Extended: Left/Right leave a field
// at the caret's edge (Settings' search had no way back to the menu), and move the caret everywhere else; on a TV
// the soft keyboard waits for OK instead of covering the screen whenever the D-pad lands on a field. Extended: a slider
// takes only Left/Right (Appearance's translucency slider took Up/Down too, and the remote couldn't leave it).
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('Up/Down move between fields and scroll the target into view', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 300);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final nodes = List.generate(4, (_) => FocusNode());
    addTearDown(() {
      for (final n in nodes) {
        n.dispose();
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => FieldDpadKeys(child: child!),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                for (final n in nodes.take(3))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 100),
                    child: TextField(focusNode: n),
                  ),
                FilledButton(
                  key: const Key('button'),
                  focusNode: nodes[3],
                  onPressed: () {},
                  child: const Text('Connect'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    nodes[0].requestFocus();
    await tester.pump();
    for (var i = 1; i < nodes.length; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(nodes[i].hasPrimaryFocus, isTrue, reason: 'step $i');
    }
    expect(find.byKey(const Key('button')).hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(nodes[2].hasPrimaryFocus, isTrue);
  });

  testWidgets('Left/Right leave a field only at the caret\'s edge', (
    tester,
  ) async {
    final left = FocusNode(), field = FocusNode(), right = FocusNode();
    addTearDown(() {
      for (final n in [left, field, right]) {
        n.dispose();
      }
    });
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => FieldDpadKeys(child: child!),
        home: Scaffold(
          body: Row(
            children: [
              TextButton(
                focusNode: left,
                onPressed: () {},
                child: const Text('L'),
              ),
              Expanded(
                child: TextField(focusNode: field, controller: text),
              ),
              TextButton(
                focusNode: right,
                onPressed: () {},
                child: const Text('R'),
              ),
            ],
          ),
        ),
      ),
    );
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pump();
    }

    // Empty field: Left and Right both leave.
    field.requestFocus();
    await tester.pump();
    await press(LogicalKeyboardKey.arrowLeft);
    expect(left.hasPrimaryFocus, isTrue, reason: 'Left leaves an empty field');
    field.requestFocus();
    await tester.pump();
    await press(LogicalKeyboardKey.arrowRight);
    expect(
      right.hasPrimaryFocus,
      isTrue,
      reason: 'Right leaves an empty field',
    );

    // With text: Left first walks the caret to the start, then leaves.
    field.requestFocus();
    await tester.pump();
    text.value = const TextEditingValue(
      text: 'ab',
      selection: TextSelection.collapsed(offset: 2),
    );
    await tester.pump();
    await press(LogicalKeyboardKey.arrowRight);
    expect(right.hasPrimaryFocus, isTrue, reason: 'Right at the end leaves');
    field.requestFocus();
    await tester.pump();
    text.selection = const TextSelection.collapsed(offset: 1);
    await tester.pump();
    await press(LogicalKeyboardKey.arrowLeft);
    expect(
      field.hasPrimaryFocus,
      isTrue,
      reason: 'mid-text Left moves the caret',
    );
    expect(text.selection.baseOffset, 0);
    await press(LogicalKeyboardKey.arrowLeft);
    expect(left.hasPrimaryFocus, isTrue, reason: 'Left at the start leaves');
  });

  testWidgets('TV: the keyboard opens on OK, not when the D-pad lands', (
    tester,
  ) async {
    final button = FocusNode(), field = FocusNode();
    addTearDown(button.dispose);
    addTearDown(field.dispose);
    Future<void> show({required bool tv}) => tester.pumpWidget(
      MaterialApp(
        key: ValueKey(tv),
        builder: (context, child) => FieldDpadKeys(tv: tv, child: child!),
        home: Scaffold(
          body: Column(
            children: [
              TextButton(
                focusNode: button,
                onPressed: () {},
                child: const Text('B'),
              ),
              TextField(focusNode: field),
            ],
          ),
        ),
      ),
    );
    Future<void> walkIn() async {
      button.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(field.hasPrimaryFocus, isTrue);
    }

    await show(tv: false);
    await walkIn();
    expect(
      tester.testTextInput.isVisible,
      isTrue,
      reason: 'not a TV: as before',
    );

    await show(tv: true);
    await walkIn();
    expect(
      tester.testTextInput.isVisible,
      isFalse,
      reason: 'the D-pad only passed by',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue, reason: 'OK opens it');
  });

  testWidgets('a slider takes Left/Right; Up/Down move on', (tester) async {
    var value = 50.0;
    final below = FocusNode();
    addTearDown(below.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => Column(
              children: [
                TextButton(
                  key: const Key('above'),
                  onPressed: () {},
                  child: const Text('above'),
                ),
                DpadSlider(
                  slider: Slider(
                    key: const Key('slider'),
                    max: 100,
                    divisions: 10,
                    value: value,
                    autofocus: true,
                    onChanged: (v) => setState(() => value = v),
                  ),
                ),
                TextButton(
                  focusNode: below,
                  onPressed: () {},
                  child: const Text('below'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(value, 60);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(value, 60, reason: 'Down does not change it');
    expect(below.hasFocus, isTrue, reason: 'Down moves to the control below');
  });
}
