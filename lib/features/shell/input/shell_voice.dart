import 'dart:async';

import 'package:flutter/material.dart';

import 'package:upgrade/design/components/close_target.dart';
import 'package:upgrade/design/components/dot_spinner.dart';
import 'package:upgrade/design/effects/glitch.dart';
import 'package:upgrade/design/icons/upgrade_icon.dart';
import 'package:upgrade/design/icons/upgrade_icons.dart';
import 'package:upgrade/design/motion.dart';
import 'package:upgrade/design/spacing.dart';
import 'package:upgrade/design/tokens.dart';
import 'package:upgrade/features/shell/input/dictation.dart';

const voiceDragSlop = 24.0;

const voiceTargetRise = 96.0;

class VoiceCell extends StatefulWidget {
  const VoiceCell({
    super.key,
    required this.dictation,
    required this.onPress,
    required this.onLift,
    required this.onDrop,
    this.landing,
  });

  final ShellDictation? dictation;
  final VoidCallback onPress;
  final VoidCallback onLift;
  final VoidCallback onDrop;
  final GlitchController? landing;

  @override
  State<VoiceCell> createState() => _VoiceCellState();
}

class _VoiceCellState extends State<VoiceCell> {
  final _target = OverlayPortalController();
  final _hot = ValueNotifier(false);
  Offset? _down;
  var _centre = Offset.zero;

  @override
  void dispose() {
    _hot.dispose();
    super.dispose();
  }

  void _onDown(PointerDownEvent event) {
    _down = event.position;
    widget.onPress();
  }

  void _onMove(PointerMoveEvent event) {
    final down = _down;
    if (down == null) return;
    if (!_target.isShowing) {
      final dictation = widget.dictation;
      if (dictation == null || !dictation.hearing || dictation.finishing) {
        return;
      }
      if ((event.position - down).distance < voiceDragSlop) return;
      final box = context.findRenderObject()! as RenderBox;
      _centre =
          box.localToGlobal(box.size.topCenter(Offset.zero)) -
          const Offset(0, voiceTargetRise);
      _target.show();
    }
    _hot.value = (event.position - _centre).distance < closeTargetSize;
  }

  void _onUp(PointerUpEvent event) {
    final drop = _target.isShowing && _hot.value;
    _end();
    drop ? widget.onDrop() : widget.onLift();
  }

  void _onCancel(PointerCancelEvent event) {
    _end();
    widget.onLift();
  }

  void _end() {
    _down = null;
    _hot.value = false;
    if (_target.isShowing) _target.hide();
  }

  @override
  Widget build(BuildContext context) {
    final dictation = widget.dictation;
    final hearing = dictation?.hearing ?? false;
    return OverlayPortal(
      controller: _target,
      overlayChildBuilder: (context) => Positioned(
        left: _centre.dx - closeTargetSize / 2,
        top: _centre.dy - closeTargetSize / 2,
        width: closeTargetSize,
        height: closeTargetSize,
        child: IgnorePointer(
          child: ValueListenableBuilder(
            valueListenable: _hot,
            builder: (context, hot, _) => CloseTarget(
              key: const ValueKey('shell-voice-target'),
              hot: hot,
            ),
          ),
        ),
      ),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onDown,
        onPointerMove: _onMove,
        onPointerUp: _onUp,
        onPointerCancel: _onCancel,
        child: Semantics(
          button: true,
          label: 'VOICE',
          child: Container(
            constraints: const BoxConstraints(minWidth: RowMetrics.minHeight),
            padding: const EdgeInsets.symmetric(horizontal: RowMetrics.padding),
            alignment: Alignment.center,
            child: switch (dictation) {
              final dictation? when dictation.finishing => _Finishing(
                key: const ValueKey('shell-voice-finishing'),
              ),
              final dictation?
                  when hearing && !MediaQuery.disableAnimationsOf(context) =>
                ValueListenableBuilder(
                  key: const ValueKey('shell-voice-meter'),
                  valueListenable: dictation.levels,
                  builder: (context, levels, _) => CustomPaint(
                    size: const Size.square(IconSizes.toolbar),
                    painter: _Meter(levels, context.tokens.accent),
                  ),
                ),
              _ => UpgradeIcon(
                UpgradeIcons.voice,
                size: IconSizes.toolbar,
                color: hearing
                    ? context.tokens.accent
                    : context.tokens.textSecondary,
                glitch: widget.landing,
              ),
            },
          ),
        ),
      ),
    );
  }
}

class _Meter extends CustomPainter {
  _Meter(this.levels, this.color);

  final VoiceLevels levels;
  final Color color;

  static const _xs = [4.0, 8.0, 12.0, 16.0, 20.0];
  static const _tallest = [8.0, 12.0, 16.0, 12.0, 8.0];
  static const _shortest = 2.0;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 24;
    final (latest, before, oldest) = levels;
    final heard = [oldest, before, latest, before, oldest];
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.75 * scale
      ..strokeCap = StrokeCap.butt;
    for (var i = 0; i < _xs.length; i++) {
      final half =
          (_shortest + (_tallest[i] - _shortest) * heard[i]) / 2 * scale;
      final x = _xs[i] * scale;
      final y = 12 * scale;
      canvas.drawLine(Offset(x, y - half), Offset(x, y + half), paint);
    }
  }

  @override
  bool shouldRepaint(_Meter old) => old.levels != levels || old.color != color;
}

class _Finishing extends StatefulWidget {
  const _Finishing({super.key});

  @override
  State<_Finishing> createState() => _FinishingState();
}

class _FinishingState extends State<_Finishing> {
  late final Timer _wait;
  var _long = false;

  @override
  void initState() {
    super.initState();
    _wait = Timer(Effects.spinnerThreshold, () {
      if (mounted) setState(() => _long = true);
    });
  }

  @override
  void dispose() {
    _wait.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _long
      ? const SizedBox.square(
          dimension: IconSizes.toolbar,
          child: Center(child: DotSpinner()),
        )
      : UpgradeIcon(
          UpgradeIcons.voice,
          size: IconSizes.toolbar,
          color: context.tokens.accent,
        );
}

const voiceNoticeWidth = 280.0;

class VoiceNotice extends StatelessWidget {
  const VoiceNotice({super.key, required this.dictation});

  final ShellDictation dictation;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final advice = dictation.advice;
    return IgnorePointer(
      child: Align(
        alignment: Alignment.bottomRight,
        child: Padding(
          padding: const EdgeInsets.all(Spacing.md),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: voiceNoticeWidth),
            child: DecoratedBox(
              key: const ValueKey('shell-voice-notice'),
              decoration: BoxDecoration(
                color: tokens.surfacePrimary,
                border: Border.all(
                  color: tokens.borderNormal,
                  width: Borders.hairline,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    height: TapTargets.minHeight,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Positioned(
                          left: RowMetrics.padding,
                          child: UpgradeIcon(
                            UpgradeIcons.voice,
                            size: IconSizes.toolbar,
                            color: tokens.warning,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal:
                                RowMetrics.padding * 2 + IconSizes.toolbar,
                          ),
                          child: Text(
                            dictation.failure ?? '',
                            key: const ValueKey('shell-voice-failure'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: tokens.label.copyWith(color: tokens.warning),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (advice != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        RowMetrics.padding,
                        0,
                        RowMetrics.padding,
                        Spacing.md,
                      ),
                      child: Text(
                        advice,
                        key: const ValueKey('shell-voice-advice'),
                        textAlign: TextAlign.center,
                        style: tokens.label,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
