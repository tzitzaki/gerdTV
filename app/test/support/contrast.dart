// WCAG contrast ratio of two colours (1..21): AA wants 4.5 for text, 3 for large marks. Shared by the theme test and
// the widget tests that check a foreground against the background it is actually drawn on.
import 'dart:math';

import 'package:material_ui/material_ui.dart';

double contrast(Color a, Color b) {
  final (x, y) = (a.computeLuminance(), b.computeLuminance());
  return (max(x, y) + 0.05) / (min(x, y) + 0.05);
}
