import 'dart:convert';

import 'package:upgrade/platform/rex/rex_target.dart';

/// Null for what is not JSON: the host wrote it.
Object? rexJson(String source) {
  try {
    return jsonDecode(source);
  } on FormatException {
    // ignored: text that is not JSON; callers pass over null, any other error still throws
    return null;
  }
}

/// A session as both `rex window ls --json` and `session.attach` describe it.
class RexSession {
  const RexSession({
    required this.id,
    required this.label,
    required this.terminals,
  });

  final String id;
  final String label;
  final List<RexTerminalEntry> terminals;

  RexTerminalEntry? get focused =>
      terminals.where((terminal) => terminal.focused).firstOrNull ??
      terminals.firstOrNull;

  static RexSession? parse(Object? json) {
    if (json
        case {
          'session_id': final String id,
          'label': final String label,
          'windows': final List<Object?> windows,
        }
        when RexBlock.isSession(id)) {
      return RexSession(
        id: id,
        label: label,
        terminals: [
          for (final (at, window) in windows.indexed)
            ..._terminals(
              id,
              window,
              name: _windowName(window, at, of: windows.length),
              active:
                  window is Map<String, Object?> &&
                  window['window_id'] == json['active_window_id'],
            ),
        ],
      );
    }
    return null;
  }

  static final _generatedLabel = RegExp(r'^Window [0-9a-f]{8}$');

  static String? _windowName(Object? window, int at, {required int of}) {
    if (window case {'label': final String label}
        when label.isNotEmpty && !_generatedLabel.hasMatch(label)) {
      return label;
    }
    return of > 1 ? 'window ${at + 1}' : null;
  }

  static List<RexTerminalEntry> _terminals(
    String session,
    Object? window, {
    required String? name,
    required bool active,
  }) {
    if (window is! Map<String, Object?>) return const [];
    final layers = window['layers'];
    if (layers is! List<Object?>) return const [];
    final found = [
      for (final layer in layers)
        if (layer case {'blocks': final List<Object?> blocks})
          for (final block in blocks)
            if (block
                case {
                  'block_id': final String id,
                  'creator_name': 'com.superlogical.terminal',
                }
                when RexBlock.isBlock(id))
              (id: id, label: block['label']),
    ];
    return [
      for (final (at, block) in found.indexed)
        RexTerminalEntry(
          target: RexBlock(session, block.id),
          place: [
            ?name,
            if (block.label case final String label when label.isNotEmpty)
              label,
            if (found.length > 1) 'pane ${at + 1}',
          ].join(' · '),
          focused: active && window['focused_block_id'] == block.id,
        ),
    ];
  }
}

class RexTerminalEntry {
  const RexTerminalEntry({
    required this.target,
    required this.place,
    required this.focused,
  });

  final RexBlock target;

  /// Which of its session's terminals this is, in words.
  final String place;
  final bool focused;
}
