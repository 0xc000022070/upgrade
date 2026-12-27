import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'package:upgrade/platform/shell/linked_shell_connection.dart';
import 'package:upgrade/platform/shell/shell_connection.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

/// A pty on a channel of the tab's own SSH link.
class SshShellConnection extends LinkedShellConnection {
  SshShellConnection(super.supervisor, this._pty) {
    _reading.add(_pty.stdout.listen(emit, onError: fail));
    _reading.add(_pty.stderr.listen(emit, onError: fail));
    _pty.done.then(
      (_) => _end(),
      onError: (Object error) {
        fail(error);
        finish(null);
      },
    );
  }

  final SSHSession _pty;
  final _reading = <StreamSubscription<Uint8List>>[];

  @override
  ShellTransport get transport => ShellTransport.ssh;

  @override
  ShellContinuity get continuity => ShellContinuity.plain;

  @override
  void write(Uint8List bytes) {
    _pty.write(bytes);
    expectAnswer();
  }

  @override
  void resize(int columns, int rows, {int widthPx = 0, int heightPx = 0}) =>
      _pty.resizeTerminal(columns, rows);

  @override
  Future<void> hangUp() async {
    for (final subscription in _reading) {
      await subscription.cancel();
    }
    // close() only sends EOF, which a pty shell ignores; destroy sends CHANNEL_CLOSE.
    _pty.channel.destroy();
  }

  /// dartssh2 ends every channel of a link that died cleanly and with no exit status, so
  /// an end with neither a code nor a signal that this side did not ask for is the link,
  /// not the shell.
  void _end() {
    final code = _pty.exitCode;
    if (!over && code == null && _pty.exitSignal == null) {
      fail(const HostFailure.streamClosed('the link to the host ended'));
    }
    finish(code);
  }
}
