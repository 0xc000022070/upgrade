import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'package:upgrade/design/tokens.dart';
import 'package:upgrade/design/spacing.dart';
import 'package:upgrade/design/components/cell_divider.dart';

const _fadeWidth = 32.0;
const _fadeSolid = 0.28;

class KeyBar extends StatelessWidget {
  const KeyBar({
    super.key,
    required this.keys,
    this.pinned = const [],
    this.controller,
  });

  static const height = RowMetrics.minHeight;

  static const cellPadding = RowMetrics.padding;

  final List<Widget> keys;
  final List<Widget> pinned;

  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      decoration: BoxDecoration(
        color: context.tokens.surfacePrimary,
        border: Border(top: BorderSide(color: context.tokens.borderSubtle)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: _Keys(controller: controller, children: keys),
          ),
          if (pinned.isNotEmpty) ...[const CellDivider(), ...pinned],
        ],
      ),
    );
  }
}

class _Keys extends StatefulWidget {
  const _Keys({required this.controller, required this.children});

  final ScrollController? controller;
  final List<Widget> children;

  @override
  State<_Keys> createState() => _KeysState();
}

class _KeysState extends State<_Keys> {
  var _before = 0.0;
  var _after = 0.0;

  bool _onMetrics(ScrollMetrics metrics) {
    if (metrics.extentBefore == _before && metrics.extentAfter == _after) {
      return false;
    }
    setState(() {
      _before = metrics.extentBefore;
      _after = metrics.extentAfter;
    });
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) => _onMetrics(notification.metrics),
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) => _onMetrics(notification.metrics),
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                controller: widget.controller,
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: constraints.maxWidth),
                  child: KeyRow(children: widget.children),
                ),
              ),
            ),
            if (_before > 0) const _Fade(key: ValueKey('bar-fade-start')),
            if (_after > 0)
              const _Fade(key: ValueKey('bar-fade-end'), end: true),
          ],
        ),
      ),
    );
  }
}

class KeyRow extends MultiChildRenderObjectWidget {
  const KeyRow({super.key, super.children});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderKeyRow();
}

class _KeyRowData extends ContainerBoxParentData<RenderBox> {}

class _RenderKeyRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _KeyRowData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _KeyRowData> {
  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _KeyRowData) child.parentData = _KeyRowData();
  }

  @override
  void performLayout() {
    final height = constraints.maxHeight;
    final natural = BoxConstraints.tightFor(height: height);
    var used = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      child.layout(natural, parentUsesSize: true);
      used += child.size.width;
    }
    final share = childCount == 0
        ? 0.0
        : math.max(0.0, constraints.minWidth - used) / childCount;
    var x = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      if (share > 0) {
        child.layout(
          BoxConstraints.tightFor(
            width: child.size.width + share,
            height: height,
          ),
          parentUsesSize: true,
        );
      }
      (child.parentData! as _KeyRowData).offset = Offset(x, 0);
      x += child.size.width;
    }
    size = constraints.constrain(Size(x, height));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}

class _Fade extends StatelessWidget {
  const _Fade({super.key, this.end = false});

  final bool end;

  @override
  Widget build(BuildContext context) => Positioned(
    top: 0,
    bottom: 0,
    left: end ? null : 0,
    right: end ? 0 : null,
    width: _fadeWidth,
    child: IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: end ? Alignment.centerRight : Alignment.centerLeft,
            end: end ? Alignment.centerLeft : Alignment.centerRight,
            colors: [
              context.tokens.surfacePrimary,
              context.tokens.surfacePrimary.withValues(alpha: 0),
            ],
            stops: const [_fadeSolid, 1],
          ),
        ),
      ),
    ),
  );
}
