sealed class RexTarget {
  const RexTarget();

  static final _name = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  static bool isName(String label) => _name.hasMatch(label);

  String get tag;

  static RexTarget? parse(String tag) {
    if (isName(tag)) return RexNamed(tag);
    return switch (tag.split('/')) {
      [final session, final block]
          when RexBlock.isSession(session) && RexBlock.isBlock(block) =>
        RexBlock(session, block),
      _ => null,
    };
  }
}

/// One terminal that already runs. Once it is closed there is nothing to open.
final class RexBlock extends RexTarget {
  RexBlock(this.session, this.block) {
    if (!isSession(session)) throw ArgumentError.value(session);
    if (!isBlock(block)) throw ArgumentError.value(block);
  }

  static final _session = RegExp(r'^session:[0-9a-f-]{36}$');
  static final _block = RegExp(r'^block:[0-9a-f-]{36}$');

  static bool isSession(String id) => _session.hasMatch(id);

  static bool isBlock(String id) => _block.hasMatch(id);

  final String session;
  final String block;

  @override
  String get tag => '$session/$block';

  @override
  bool operator ==(Object other) =>
      other is RexBlock && other.session == session && other.block == block;

  @override
  int get hashCode => Object.hash(session, block);
}

/// The session with this label, created when the server has none.
final class RexNamed extends RexTarget {
  RexNamed(this.label) {
    if (!RexTarget.isName(label)) throw ArgumentError.value(label);
  }

  final String label;

  @override
  String get tag => label;

  @override
  bool operator ==(Object other) => other is RexNamed && other.label == label;

  @override
  int get hashCode => label.hashCode;
}
