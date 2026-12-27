import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:upgrade/platform/shell/remote_shell.dart';
import 'package:upgrade/platform/shell/shell_connection.dart';
import 'package:upgrade/platform/shell/shell_failure.dart';
import 'package:upgrade/platform/ssh/connection_supervisor.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

/// A terminal carried by its tab's SSH link, so the link going is the terminal ending and
/// the tab's schedule dials again.
///
/// A subclass holds the wire: it reports what the wire brings with [emit], [fail] and
/// [finish], and lets go of it in [hangUp].
abstract class LinkedShellConnection implements ShellConnection {
  LinkedShellConnection(this.supervisor);

  static const stallWindow = Duration(seconds: 5);

  @protected
  final ConnectionSupervisor supervisor;

  final _exit = Completer<int?>();
  Timer? _stall;
  var _closed = false;
  var _failed = false;
  ShellEnded? _ended;

  /// A login shell prints its banner and its prompt the moment the channel opens, which is
  /// before the store that opened it has had a turn to subscribe, and a prompt that never
  /// arrives reads as a shell that never started.
  final _pending = <_Drawn>[];

  late final StreamController<_Drawn> _out = StreamController<_Drawn>.broadcast(
    onListen: () {
      supervisor.claim();
      scheduleMicrotask(_drain);
    },
  );

  /// Closed by this side, or ended by the other.
  @protected
  bool get over => _closed || _exit.isCompleted;

  @override
  Stream<Uint8List> get output =>
      _out.stream.where((drawn) => !drawn.snapshot).map((drawn) => drawn.bytes);

  @override
  Stream<Uint8List> get snapshots =>
      _out.stream.where((drawn) => drawn.snapshot).map((drawn) => drawn.bytes);

  @override
  Stream<String> get foregroundProcesses => const Stream.empty();

  @override
  Stream<ShellConnectionHealth> get health => const Stream.empty();

  /// The terminal is a channel on the host, so the host going is the terminal ending.
  @override
  Stream<ControlLink> get controlLink => const Stream.empty();

  @override
  Future<int?> get exitCode => _exit.future;

  @override
  ShellEnded? get ended => _ended;

  @override
  HostChannels get channels => supervisor.channels;

  /// Never dials: a fresh host would not carry this tab's terminal.
  @override
  Future<HostChannels?> channelsFor(UserAction action) async {
    if (_exit.isCompleted) return null;
    final live = await supervisor.answers();
    return !live || _exit.isCompleted ? null : supervisor.channels;
  }

  @override
  Future<bool> terminateRemote(String session, {UserAction? action}) async =>
      shellMark.hasMatch(session) && await sweepShell(supervisor, session);

  /// Nothing to carry: a link the old network took fails its check and ends, which ends
  /// the terminal as a lost stream.
  @override
  Future<void> rehome({NetworkChanged? network}) async {
    if (over) return;
    await supervisor.check();
  }

  @override
  Future<void> suspend(AppSuspended reason) async {}

  @override
  Future<void> resume(AppResumed reason) async {}

  @override
  bool accepts(DropReason reason) => supervisor.accepts(reason);

  @override
  Future<void> close(DropReason reason) async {
    if (_closed || !supervisor.accepts(reason)) return;
    final dropped = supervisor.drop(reason);
    await _shut();
    await dropped;
  }

  @override
  Future<bool> discard() async {
    if (_closed || supervisor.claimed) return false;
    final dropped = supervisor.discard();
    await _shut();
    return dropped;
  }

  @protected
  Future<void> hangUp();

  /// A half-open link swallows writes until its keepalive gives up, minutes later; a
  /// write nothing answers asks sooner. One watchdog at a time, so typing costs no timers.
  @protected
  void expectAnswer() {
    if (over || _stall != null) return;
    _stall = Timer(stallWindow, () {
      _stall = null;
      if (!over) unawaited(supervisor.check());
    });
  }

  /// Everything queues, so a chunk that arrives in the same turn as the first listener
  /// still lands behind the ones that came before it.
  @protected
  void emit(Uint8List bytes, {bool snapshot = false}) {
    _answered();
    _pending.add((bytes: bytes, snapshot: snapshot));
    _drain();
  }

  @protected
  void fail(Object error) {
    if (!_closed) _ended ??= supervisor.terminalEnded();
    if (_failed || _out.isClosed) return;
    _failed = true;
    _out.addError(
      shellFailureFor(error) ??
          HostFailure(HostFailureKind.streamClosed, detail: '$error'),
    );
  }

  @protected
  void finish(int? code) {
    _answered();
    if (!_closed) _ended ??= supervisor.terminalEnded();
    if (!_exit.isCompleted) _exit.complete(code);
  }

  void _answered() {
    _stall?.cancel();
    _stall = null;
  }

  void _drain() {
    if (_out.isClosed || !_out.hasListener) return;
    _pending.forEach(_out.add);
    _pending.clear();
  }

  Future<void> _shut() async {
    _closed = true;
    await hangUp();
    finish(null);
    await _out.close();
  }
}

typedef _Drawn = ({Uint8List bytes, bool snapshot});

/// Ends every process on the host that carries [session]'s mark.
Future<bool> sweepShell(HostChannels channels, String session) async {
  final swept = await channels.exec(
    moshServerCleanupCommand(session),
    timeout: remoteCommandDeadline,
  );
  return swept != null && moshSwept(swept.out) != null;
}
