import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/design/spacing.dart';
import 'package:upgrade/features/screen/framebuffer_view.dart';

import '../../support/themed_app.dart';

/// oak's desktop in a 400 by 800 window: 400 by 225 letterboxed, so the vertical offset
/// is part of every expectation below.
const _framebuffer = Size(1920, 1080);
const _viewport = Size(400, 800);
const _top = (800 - 225) / 2;

class Recorder {
  final List<Offset> clicks = [];
  final List<Offset> rightClicks = [];
  final List<(Offset, bool)> drags = [];
  final List<(Offset, bool)> wheels = [];
}

Future<Recorder> pumpView(
  WidgetTester tester, {
  bool scrolling = false,
  Size viewport = _viewport,
}) async {
  final recorder = Recorder();
  await tester.pumpWidget(
    Theme(
      data: testTheme,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: viewport.width,
            height: viewport.height,
            child: FramebufferView(
              // A real [ui.Image] in a widget test needs the engine's decoder.
              image: null,
              framebufferSize: _framebuffer,
              scrolling: scrolling,
              onClick: recorder.clicks.add,
              onRightClick: recorder.rightClicks.add,
              onDrag: (at, {required down}) => recorder.drags.add((at, down)),
              onWheel: (at, {required up}) => recorder.wheels.add((at, up)),
            ),
          ),
        ),
      ),
    ),
  );
  return recorder;
}

/// The view is centred in an 800 by 600 test window, so a point in it is offset by the
/// slack around it.
Offset inView(Offset local) => Offset(
  (800 - _viewport.width) / 2 + local.dx,
  (600 - _viewport.height) / 2 + local.dy,
);

void main() {
  testWidgets('a tap left-clicks the framebuffer pixel under it', (
    tester,
  ) async {
    final recorder = await pumpView(tester);

    await tester.tapAt(inView(const Offset(200, _top + 112.5)));
    await tester.pumpAndSettle();

    expect(recorder.clicks, hasLength(1));
    expect(recorder.clicks.single.dx, closeTo(960, 1));
    expect(recorder.clicks.single.dy, closeTo(540, 1));
    expect(recorder.rightClicks, isEmpty);
  });

  testWidgets(
    'a long press right-clicks, and dragging out of it holds button 1',
    (tester) async {
      final recorder = await pumpView(tester);

      final gesture = await tester.startGesture(
        inView(const Offset(100, _top + 50)),
      );
      await tester.pump(const Duration(milliseconds: 700));
      expect(recorder.rightClicks, hasLength(1));
      expect(recorder.rightClicks.single.dx, closeTo(480, 1));

      await gesture.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(recorder.drags, hasLength(1));
      expect(recorder.drags.single.$2, isTrue);
      expect(recorder.drags.single.$1.dx, closeTo(672, 2));

      await gesture.up();
      await tester.pumpAndSettle();
      expect(recorder.drags.last.$2, isFalse, reason: 'button 1 goes back up');
      expect(recorder.clicks, isEmpty, reason: 'a long press is not a tap');
    },
  );

  testWidgets('a two-finger drag at fit is one wheel event per 40 px', (
    tester,
  ) async {
    final recorder = await pumpView(tester);

    final first = await tester.startGesture(
      inView(const Offset(180, _top + 100)),
    );
    final second = await tester.startGesture(
      inView(const Offset(220, _top + 100)),
    );
    await tester.pump();

    for (var step = 0; step < 5; step++) {
      await first.moveBy(const Offset(0, 25));
      await second.moveBy(const Offset(0, 25));
      await tester.pump();
    }
    await first.up();
    await second.up();
    await tester.pumpAndSettle();

    // The fingers cover 125 px between them, and the first pointer move goes to the gesture
    // arena before the scale recognizer owns the gesture: 112 px reach the view.
    expect(recorder.wheels, hasLength(2));
    expect(recorder.wheels.every((event) => event.$2), isTrue);
    expect(recorder.wheels.first.$1.dx, closeTo(960, 2));
    expect(recorder.wheels.first.$1.dy, greaterThan(480));
    expect(recorder.clicks, isEmpty);
    expect(recorder.rightClicks, isEmpty);
  });

  testWidgets(
    'a pinch zooms and the same drag then pans instead of scrolling',
    (tester) async {
      final recorder = await pumpView(tester);

      final first = await tester.startGesture(
        inView(const Offset(150, _top + 100)),
      );
      final second = await tester.startGesture(
        inView(const Offset(250, _top + 100)),
      );
      await tester.pump();
      for (var step = 0; step < 4; step++) {
        await first.moveBy(const Offset(-25, 0));
        await second.moveBy(const Offset(25, 0));
        await tester.pump();
      }
      expect(recorder.wheels, isEmpty, reason: 'a pinch is not a scroll');

      for (var step = 0; step < 5; step++) {
        await first.moveBy(const Offset(0, 25));
        await second.moveBy(const Offset(0, 25));
        await tester.pump();
      }
      await first.up();
      await second.up();
      await tester.pumpAndSettle();

      expect(recorder.wheels, isEmpty, reason: 'zoomed in, the drag pans');
    },
  );

  testWidgets('a pinch that closes zooms back out however wide it started', (
    tester,
  ) async {
    final recorder = await pumpView(tester);

    var first = await tester.startGesture(
      inView(const Offset(150, _top + 100)),
    );
    var second = await tester.startGesture(
      inView(const Offset(250, _top + 100)),
    );
    await tester.pump();
    for (var step = 0; step < 4; step++) {
      await first.moveBy(const Offset(-25, 0));
      await second.moveBy(const Offset(25, 0));
      await tester.pump();
    }
    await first.up();
    await second.up();
    await tester.pumpAndSettle();

    first = await tester.startGesture(inView(const Offset(50, _top + 100)));
    second = await tester.startGesture(inView(const Offset(350, _top + 100)));
    await tester.pump();
    for (var step = 0; step < 5; step++) {
      await first.moveBy(const Offset(20, 0));
      await second.moveBy(const Offset(-20, 0));
      await tester.pump();
    }
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(recorder.wheels, isEmpty, reason: 'a pinch is not a scroll');

    first = await tester.startGesture(inView(const Offset(150, _top + 60)));
    second = await tester.startGesture(inView(const Offset(250, _top + 60)));
    await tester.pump();
    for (var step = 0; step < 5; step++) {
      await first.moveBy(const Offset(0, 25));
      await second.moveBy(const Offset(0, 25));
      await tester.pump();
    }
    await first.up();
    await second.up();
    await tester.pumpAndSettle();

    expect(recorder.wheels, isNotEmpty, reason: 'the pinch never zoomed out');
  });

  testWidgets('a wide two-finger drag is still a drag, not a pinch', (
    tester,
  ) async {
    final recorder = await pumpView(tester);

    final first = await tester.startGesture(
      inView(const Offset(50, _top + 60)),
    );
    final second = await tester.startGesture(
      inView(const Offset(350, _top + 60)),
    );
    await tester.pump();
    for (var step = 0; step < 5; step++) {
      await first.moveBy(const Offset(0, 25));
      await second.moveBy(const Offset(0, 25));
      await tester.pump();
    }
    await first.up();
    await second.up();
    await tester.pumpAndSettle();

    expect(recorder.wheels, isNotEmpty, reason: 'at fit the drag is the wheel');
    expect(recorder.wheels.every((wheel) => wheel.$2), isTrue);
  });

  testWidgets(
    'with scroll armed one finger is the wheel and a tap still clicks',
    (tester) async {
      final recorder = await pumpView(tester, scrolling: true);

      final finger = await tester.startGesture(
        inView(const Offset(200, _top + 20)),
      );
      for (var step = 0; step < 5; step++) {
        await finger.moveBy(const Offset(0, 25));
        await tester.pump();
      }
      await finger.up();
      await tester.pumpAndSettle();

      expect(recorder.wheels, isNotEmpty);
      expect(recorder.wheels.every((wheel) => wheel.$2), isTrue);
      expect(recorder.clicks, isEmpty);

      await tester.tapAt(inView(const Offset(200, _top + 112.5)));
      await tester.pumpAndSettle();
      expect(recorder.clicks, hasLength(1));
    },
  );

  testWidgets('one finger pans a picture taller than its window', (
    tester,
  ) async {
    const window = Size(400, 125);
    final recorder = await pumpView(tester, viewport: window);
    final centre = tester.getCenter(find.byType(FramebufferView));

    await tester.tapAt(centre);
    await tester.pumpAndSettle();
    await tester.dragFrom(centre, const Offset(0, -400));
    await tester.pumpAndSettle();
    await tester.tapAt(centre);
    await tester.pumpAndSettle();

    expect(recorder.wheels, isEmpty);
    expect(recorder.clicks, hasLength(2));
    expect(
      recorder.clicks.last.dy - recorder.clicks.first.dy,
      closeTo(100 * 1920 / 400, 1),
    );
  });

  testWidgets('a window that loses its foot keeps the last click in it', (
    tester,
  ) async {
    final before = await pumpView(tester, viewport: const Size(400, 225));
    await tester.tapAt(
      tester.getTopLeft(find.byType(FramebufferView)) + const Offset(200, 150),
    );
    await tester.pumpAndSettle();

    final after = await pumpView(tester, viewport: const Size(400, 125));
    await tester.tapAt(
      tester.getBottomLeft(find.byType(FramebufferView)) +
          const Offset(200, -TapTargets.minHeight),
    );
    await tester.pumpAndSettle();

    expect(after.clicks.single.dy, closeTo(before.clicks.single.dy, 1));
  });

  testWidgets('without scroll armed a one-finger drag sends nothing', (
    tester,
  ) async {
    final recorder = await pumpView(tester);

    final finger = await tester.startGesture(
      inView(const Offset(200, _top + 20)),
    );
    for (var step = 0; step < 5; step++) {
      await finger.moveBy(const Offset(0, 25));
      await tester.pump();
    }
    await finger.up();
    await tester.pumpAndSettle();

    expect(recorder.wheels, isEmpty);
  });
}
