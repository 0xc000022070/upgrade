import 'dart:async';

import 'package:flutter/widgets.dart';

import 'package:upgrade/design/tokens.dart';
import 'package:upgrade/design/motion.dart';

class DotSpinner extends StatefulWidget {
  const DotSpinner({super.key, this.landed});

  /// Null while the wait runs. Once it ends, the lit dot draws the mark it ended on: a check
  /// when it landed, a cross when it did not.
  final bool? landed;

  static const _ring = [0, 1, 2, 5, 8, 7, 6, 3];
  static const _cell = 4.0;
  static const _dot = 2.0;
  static const _size = _cell * 3;

  @override
  State<DotSpinner> createState() => _DotSpinnerState();
}

class _DotSpinnerState extends State<DotSpinner> with WidgetsBindingObserver {
  Timer? _timer;
  int _step = 0;
  int _drawn = Effects.glitchFrames;
  bool _foreground = true;
  bool _visible = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.valuesOf(context).enabled;
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _sync();
  }

  @override
  void didUpdateWidget(DotSpinner old) {
    super.didUpdateWidget(old);
    if (widget.landed == old.landed) return;
    _timer?.cancel();
    _timer = null;
    final still =
        widget.landed == null ||
        !_foreground ||
        !_visible ||
        MediaQuery.disableAnimationsOf(context);
    _drawn = still ? Effects.glitchFrames : 0;
    if (!still) _timer = Timer.periodic(Effects.glitchStep, _draw);
    _sync();
  }

  void _draw(Timer timer) {
    setState(() => _drawn++);
    if (_drawn < Effects.glitchFrames) return;
    timer.cancel();
    _timer = null;
  }

  void _sync() {
    if (widget.landed != null) return;
    final run = _foreground && _visible;
    if (run == (_timer != null)) return;
    if (!run) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer = Timer.periodic(Effects.spinnerStep, (_) {
      if (mounted) setState(() => _step++);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.landed case final landed?) {
      return CustomPaint(
        size: const Size.square(DotSpinner._size),
        painter: _MarkPainter(
          strokes: landed ? _check : _cross,
          drawn: _drawn / Effects.glitchFrames,
          color: landed ? context.tokens.accent : context.tokens.danger,
        ),
      );
    }
    final lit = DotSpinner._ring[_step % DotSpinner._ring.length];
    return SizedBox(
      width: DotSpinner._size,
      height: DotSpinner._size,
      child: Stack(
        children: [
          for (var i = 0; i < 9; i++)
            Positioned(
              left: (i % 3) * DotSpinner._cell,
              top: (i ~/ 3) * DotSpinner._cell,
              width: DotSpinner._dot,
              height: DotSpinner._dot,
              child: ColoredBox(
                color: i == lit
                    ? context.tokens.accent
                    : context.tokens.textDisabled,
              ),
            ),
        ],
      ),
    );
  }
}

const _check = [
  [Offset(0.5, 6), Offset(4.5, 10), Offset(11.5, 2)],
];
const _cross = [
  [Offset(1, 1), Offset(11, 11)],
  [Offset(11, 1), Offset(1, 11)],
];

class _MarkPainter extends CustomPainter {
  const _MarkPainter({
    required this.strokes,
    required this.drawn,
    required this.color,
  });

  final List<List<Offset>> strokes;
  final double drawn;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    for (final stroke in strokes) {
      path.addPolygon(stroke, false);
    }
    final metrics = path.computeMetrics().toList();
    final ink = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.75;
    var left = drawn * metrics.fold(0.0, (sum, metric) => sum + metric.length);
    for (final metric in metrics) {
      final reach = left.clamp(0.0, metric.length);
      canvas.drawPath(metric.extractPath(0, reach), ink);
      left -= reach;
      if (left > 0) continue;
      if (drawn < 1) {
        canvas.drawRect(
          Rect.fromCenter(
            center: metric.getTangentForOffset(reach)!.position,
            width: 3,
            height: 3,
          ),
          Paint()..color = color,
        );
      }
      return;
    }
  }

  @override
  bool shouldRepaint(_MarkPainter old) =>
      old.drawn != drawn || old.strokes != strokes || old.color != color;
}

class DelayedSpinner extends StatefulWidget {
  const DelayedSpinner({super.key, this.alignment = Alignment.centerLeft});

  final Alignment alignment;

  @override
  State<DelayedSpinner> createState() => _DelayedSpinnerState();
}

class _DelayedSpinnerState extends State<DelayedSpinner> {
  Timer? _timer;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(Effects.spinnerThreshold, () {
      if (mounted) setState(() => _visible = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox(height: 12);
    return SizedBox(
      height: 12,
      child: Align(alignment: widget.alignment, child: const DotSpinner()),
    );
  }
}
