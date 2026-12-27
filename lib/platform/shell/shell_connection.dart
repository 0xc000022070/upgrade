import 'dart:typed_data';

import 'package:upgrade/platform/rex/rex_target.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/platform/ssh/connection_supervisor.dart';

export 'package:upgrade/platform/ssh/host_files.dart'
    show FileBody, FileRoute, FileWrite, PutProgress;

export 'package:upgrade/platform/ssh/connection_supervisor.dart'
    show
        AppResumed,
        AppSuspended,
        ChannelOpenTimeout,
        ControlGaveUp,
        ControlLink,
        ControlReconnecting,
        ControlUp,
        DropReason,
        ExecResult,
        HostChannels,
        NetworkChanged,
        OpenReason,
        PlatformSignal,
        Reconnect,
        ShellEnded,
        UserAction,
        UserClosed,
        UserIntent,
        isHostFailure,
        isHostOrKeyFailure,
        isKeyFailure;

abstract interface class ShellConnection {
  ShellTransport get transport;

  /// SSH ends its channel when reachability is lost. Mosh stays open while roaming, so it
  /// reports the difference between an existing session and recent server contact here.
  Stream<ShellConnectionHealth> get health;

  ShellContinuity get continuity;

  Stream<Uint8List> get output;

  Stream<Uint8List> get snapshots;

  /// Foreground process metadata from a transport that owns the remote PTY. Empty means
  /// the transport checked and found no unambiguous process.
  Stream<String> get foregroundProcesses;

  void write(Uint8List bytes);

  void resize(int columns, int rows, {int widthPx = 0, int heightPx = 0});

  Future<int?> get exitCode;

  /// False, logged and asserted, for a reason [close] would refuse, so the tab tears
  /// nothing down for it.
  bool accepts(DropReason reason);

  Future<void> close(DropReason reason);

  /// The terminal's end once the transport has seen it, its exit or its stream dying, and
  /// null while it runs. The one [ShellEnded] this connection's [close] accepts.
  ShellEnded? get ended;

  /// For a dial that landed late: false, and nothing closed, once the terminal was read.
  Future<bool> discard();

  /// A [network] change also replaces the SSH control connection under the channel, whose
  /// socket is bound to the network that went; a plain return keeps it.
  Future<void> rehome({NetworkChanged? network});

  Future<void> suspend(AppSuspended reason);

  Future<void> resume(AppResumed reason);

  /// Without an [action] only a held host is used, and none means false.
  Future<bool> terminateRemote(String session, {UserAction? action});

  /// A second channel, so the shell on the pty never sees any of it. Every background read
  /// goes here, and gets null while no host is held.
  HostChannels get channels;

  /// Opens the host for a gesture that needs it when none is held.
  Future<HostChannels?> channelsFor(UserAction action);

  /// Down while the terminal runs but no host is held for [channels]: what background
  /// reads said is stale, and [channelsFor] dials. Emits on change only; a transport
  /// whose terminal dies with its host never emits.
  Stream<ControlLink> get controlLink;
}

enum ShellContinuity { plain, resumed }

enum ShellTransport {
  ssh,
  mosh,
  engine,
  rex;

  /// The far end keeps the terminal and opens with its whole screen, so there is nothing
  /// to reset or mark on the phone's old one.
  bool get repaints => this == engine || this == rex;

  /// The far end answers what programs ask of the terminal. A second answer from the phone
  /// would reach the program as typed text.
  bool get answersQueries => this == rex;
}

enum ShellConnectionHealth { connected, reconnecting, disconnected }

typedef ShellOpener = Future<ShellConnection> Function({
  required OpenReason reason,
  required String address,
  required int port,
  required String user,
  required String privateKey,
  required int columns,
  required int rows,
  String? command,
  String? tabSession,
  RexTarget? rex,
  required HostKeyVerifier verifier,
  void Function(Reconnect retry)? failed,
  bool alone,
});
