import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:upgrade/platform/rex/rex_stream.dart';
import 'package:upgrade/platform/rex/rex_target.dart';
import 'package:upgrade/platform/rex/rex_terminal.dart';
import 'package:upgrade/platform/shell/linked_shell_connection.dart';
import 'package:upgrade/platform/shell/shell_connection.dart';

typedef RexAttach = Future<RexTerminal> Function(
  RexTarget target,
  RexSize size,
);

/// A terminal a Rex server on the host keeps, reached over the tab's SSH link.
class RexShellConnection extends LinkedShellConnection {
  RexShellConnection(
    super.supervisor,
    this._terminal, {
    required this._size,
    required this._attach,
  }) {
    _follow(_terminal);
  }

  /// Reset, then the last row cleared: the screen under it is another client's by now.
  static final _displacedNotice = utf8.encode(
    '\x1b[0m\x1b[999;1H\x1b[2KIN USE ELSEWHERE, TYPE TO TAKE IT BACK',
  );

  final RexAttach _attach;
  RexTerminal _terminal;
  RexSize _size;
  var _away = false;
  Future<void> _settling = Future.value();

  @override
  ShellTransport get transport => ShellTransport.rex;

  /// The server kept the terminal, so its programs never stopped.
  @override
  ShellContinuity get continuity => ShellContinuity.resumed;

  @override
  void write(Uint8List bytes) {
    _terminal.write(bytes);
    expectAnswer();
  }

  @override
  void resize(int columns, int rows, {int widthPx = 0, int heightPx = 0}) {
    _size = (
      columns: columns,
      rows: rows,
      cellWidthPx: widthPx ~/ columns,
      cellHeightPx: heightPx ~/ rows,
    );
    _terminal.resize(_size);
  }

  /// A phone in a pocket would keep the terminal at phone size on the desktop, so it is
  /// handed back, the link with it, and taken again on return.
  @override
  Future<void> suspend(AppSuspended reason) {
    _away = true;
    return _settle(() async {
      if (!_away) return;
      await _terminal.close();
      await supervisor.drop(reason);
    });
  }

  @override
  Future<void> resume(AppResumed reason) {
    _away = false;
    return _settle(() async {
      if (_away || !_terminal.closed) return;
      try {
        await supervisor.open(reason);
        if (over || _away) return;
        final terminal = await _attach(_terminal.target, _size);
        if (over) return await terminal.close();
        _follow(_terminal = terminal);
      } catch (error) {
        fail(error);
        finish(null);
      }
    });
  }

  @override
  Future<void> hangUp() => _terminal.close();

  /// One change at a time: a return can overtake the leave before it.
  Future<void> _settle(Future<void> Function() change) =>
      _settling = _settling.then((_) async {
        if (!over) await change();
      });

  void _follow(RexTerminal terminal) => terminal.events.listen(
    _receive,
    onError: (Object error) {
      fail(error);
      finish(null);
    },
  );

  void _receive(RexEvent event) {
    switch (event) {
      case RexSnapshot(:final bytes):
        emit(bytes, snapshot: true);
      case RexOutput(:final bytes):
        emit(bytes);
      case RexDisplaced():
        emit(_displacedNotice);
      case RexExited(:final code):
        finish(code);
      case RexResized():
    }
  }
}
