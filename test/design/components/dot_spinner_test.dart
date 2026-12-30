import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/design/components/dot_spinner.dart';
import 'package:upgrade/design/motion.dart';

import '../../support/themed_app.dart';

Future<void> _pump(WidgetTester tester, {bool? landed, bool still = false}) =>
    tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(disableAnimations: still),
        child: Theme(
          data: testTheme,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Center(child: DotSpinner(landed: landed)),
          ),
        ),
      ),
    );

final _mark = find.descendant(
  of: find.byType(DotSpinner),
  matching: find.byType(CustomPaint),
);

final _tipWhileDrawing = paints
  ..path()
  ..rect();

void main() {
  testWidgets('the lit dot draws the mark the wait ended on, then rests', (
    tester,
  ) async {
    await _pump(tester);
    expect(_mark, findsNothing);
    final size = tester.getSize(find.byType(DotSpinner));

    await _pump(tester, landed: true);
    await tester.pump(Effects.glitchStep);
    expect(_mark, _tipWhileDrawing);
    expect(tester.getSize(find.byType(DotSpinner)), size);

    await tester.pump(Effects.glitchDuration);
    expect(_mark, isNot(_tipWhileDrawing));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a retry over a failure spins again', (tester) async {
    await _pump(tester, landed: false);
    expect(_mark, isNot(_tipWhileDrawing));
    await _pump(tester);
    expect(_mark, findsNothing);
    await tester.pump(Effects.spinnerStep);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reduce-motion draws the mark whole at once', (tester) async {
    await _pump(tester, still: true);
    await _pump(tester, landed: true, still: true);
    expect(_mark, isNot(_tipWhileDrawing));
  });
}
