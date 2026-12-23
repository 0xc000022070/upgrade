import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class FeedHolds extends Notifier<int> {
  @override
  int build() => 0;

  VoidCallback hold() {
    state++;
    var held = true;
    return () {
      if (!held) return;
      held = false;
      if (ref.mounted) state--;
    };
  }
}

typedef FeedHoldsProvider = NotifierProvider<FeedHolds, int>;

/// Holds a feed while [child] is on stage: its tab is shown and no route covers it.
class OnStage extends ConsumerStatefulWidget {
  const OnStage({super.key, required this.holds, required this.child});

  final FeedHoldsProvider holds;
  final Widget child;

  @override
  ConsumerState<OnStage> createState() => _OnStageState();
}

class _OnStageState extends ConsumerState<OnStage> {
  late final FeedHolds _holds = ref.read(widget.holds.notifier);
  VoidCallback? _release;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync(TickerMode.valuesOf(context).enabled);
  }

  // A provider cannot change while the tree is building, and a card moved elsewhere on
  // Home is mounted there before it is let go here, so the count never touches zero.
  void _sync(bool onStage) {
    final holds = _holds;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (onStage && mounted) {
        _release ??= holds.hold();
      } else {
        _release?.call();
        _release = null;
      }
    });
  }

  @override
  void dispose() {
    _sync(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
