// New, because nothing owned it: a widget whose build throws shows what broke. Flutter's release default is a blank
// grey box, so a broken Settings page on macOS looked like an empty grey panel with no hint of the cause.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/main.dart' show readableErrorBox;
import 'package:material_ui/material_ui.dart';

class _Broken extends StatelessWidget {
  const _Broken();
  @override
  Widget build(BuildContext context) => throw StateError('broken on purpose');
}

void main() {
  testWidgets('a failed build shows the exception and the widget', (
    tester,
  ) async {
    final before = ErrorWidget.builder;
    ErrorWidget.builder = readableErrorBox;
    addTearDown(() => ErrorWidget.builder = before);
    await tester.pumpWidget(const _Broken());
    expect(tester.takeException(), isStateError);
    final box = tester.widget<ErrorWidget>(find.byType(ErrorWidget));
    expect(box.message, contains('broken on purpose'));
    expect(box.message, contains('_Broken'));
  });
}
