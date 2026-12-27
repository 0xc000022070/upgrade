import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/platform/herdr/herdr_socket.dart';
import 'package:upgrade/platform/reason_lines.dart';
import 'package:upgrade/platform/shell/shell_failure.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/platform/vnc/vnc_failure.dart';

import '../../support/host_failure_matchers.dart';

void main() {
  const lookup = SocketException(
    "Failed host lookup: 'nope.invalid'",
    osError: OSError('No address associated with hostname', -5),
  );
  const refused = SocketException(
    'Connection refused',
    osError: OSError('Connection refused', 111),
  );

  const offline = SocketException(
    'Connection failed',
    osError: OSError('Network is unreachable', 101),
  );
  final kex = SSHHandshakeError('No matching key exchange algorithm');

  final table = <(String, Object, HostKeyRefusal?, HostFailureKind?)>[
    ('lookup', lookup, null, HostFailureKind.unresolved),
    ('refused socket', refused, null, HostFailureKind.refused),
    (
      'refused on darwin',
      const SocketException('x', osError: OSError('x', 61)),
      null,
      HostFailureKind.refused,
    ),
    ('phone offline', offline, null, HostFailureKind.offline),
    (
      'offline under ssh',
      SSHSocketError(offline),
      null,
      HostFailureKind.offline,
    ),
    (
      'no route',
      const SocketException('x', osError: OSError('No route to host', 113)),
      null,
      HostFailureKind.noRoute,
    ),
    (
      'tcp timeout',
      const SocketException('x', osError: OSError('Connection timed out', 110)),
      null,
      HostFailureKind.timedOut,
    ),
    (
      'connect deadline',
      const SocketException('Connection timed out, host: oak, port: 22'),
      null,
      HostFailureKind.timedOut,
    ),
    ('timeout', TimeoutException(null), null, HostFailureKind.timedOut),
    (
      'reset',
      const SocketException('x', osError: OSError('Connection reset', 104)),
      null,
      HostFailureKind.unreachable,
    ),
    ('no shared kex', kex, null, HostFailureKind.handshakeFailed),
    (
      'kex under auth',
      SSHAuthAbortError('x', kex),
      null,
      HostFailureKind.handshakeFailed,
    ),
    (
      'banner',
      SSHHandshakeError('Invalid version: HTTP/1.1 400'),
      null,
      HostFailureKind.handshakeFailed,
    ),
    (
      'kex disconnect',
      SSHDisconnectError(3, 'no matching key exchange method found'),
      null,
      HostFailureKind.handshakeFailed,
    ),
    (
      'other disconnect',
      SSHDisconnectError(11, 'bye'),
      null,
      HostFailureKind.unreachable,
    ),
    (
      'other internal',
      SSHInternalError(ArgumentError('x')),
      null,
      HostFailureKind.unreachable,
    ),
    (
      'lookup under ssh',
      SSHSocketError(lookup),
      null,
      HostFailureKind.unresolved,
    ),
    (
      'unknown under ssh',
      SSHSocketError(StateError('x')),
      null,
      HostFailureKind.unreachable,
    ),
    (
      'auth failed',
      SSHAuthFailError('no more auth methods'),
      null,
      HostFailureKind.keyRejected,
    ),
    ('bad key', SSHKeyDecodeError('x'), null, HostFailureKind.keyRejected),
    ('host key', SSHHostkeyError('x'), null, HostFailureKind.hostKeyChanged),
    (
      'host key under auth',
      SSHAuthAbortError('x', SSHHostkeyError('x')),
      null,
      HostFailureKind.hostKeyChanged,
    ),
    (
      'auth cut short',
      SSHAuthAbortError('x'),
      null,
      HostFailureKind.streamClosed,
    ),
    (
      'state',
      SSHStateError('connection closed'),
      null,
      HostFailureKind.streamClosed,
    ),
    (
      'channel open',
      SSHChannelOpenError(1, 'administratively prohibited'),
      null,
      HostFailureKind.shellRefused,
    ),
    (
      'refusal wins',
      SSHStateError('connection closed'),
      HostKeyRefusal.unverified,
      HostFailureKind.hostKeyUnverified,
    ),
    (
      'changed refusal',
      refused,
      HostKeyRefusal.changed,
      HostFailureKind.hostKeyChanged,
    ),
    ('herdr reply', const HerdrMalformed('x'), null, null),
    ('a bug', StateError('mine'), null, null),
  ];

  for (final (name, error, refusal, kind) in table) {
    test('$name reads as ${kind?.name}', () {
      expect(classifyHostFailure(error, refusal), kind);
    });
  }

  group('words and hints', () {
    test('a kex mismatch keeps what dartssh2 said, unwrapped', () {
      final failure = asHostFailure(kex)!;
      expect(failure.kind, HostFailureKind.handshakeFailed);
      expect(failure.detail, 'no matching key exchange algorithm');
    });

    test('an offline phone says so and drops the socket report', () {
      final failure = asHostFailure(SSHSocketError(offline))!;
      expect(failure.reason('nyx'), 'phone offline');
      expect(failure.detail, 'network is unreachable');
    });

    test('every class a dial can end in carries a hint', () {
      for (final kind in [
        HostFailureKind.unresolved,
        HostFailureKind.offline,
        HostFailureKind.noRoute,
        HostFailureKind.timedOut,
        HostFailureKind.refused,
        HostFailureKind.handshakeFailed,
        HostFailureKind.keyRejected,
        HostFailureKind.hostKeyUnverified,
        HostFailureKind.hostKeyChanged,
      ]) {
        expect(kind.line.hint, isNotEmpty, reason: kind.name);
      }
    });

    test('only lines where no sshd spoke are unanswered', () {
      expect(HostFailureKind.refused.unanswered, isTrue);
      expect(HostFailureKind.timedOut.unanswered, isTrue);
      expect(HostFailureKind.handshakeFailed.unanswered, isFalse);
      expect(HostFailureKind.keyRejected.unanswered, isFalse);
    });

    test('a refusal on a tailnet address does not blame the vpn', () {
      expect(
        ReasonLine.refused.on('nyx', address: '100.64.0.1'),
        'nyx refused',
      );
    });
  });

  test('a refused channel is worded by the surface that asked for it', () {
    final error = SSHChannelOpenError(1, 'administratively prohibited');

    expect(shellFailureFor(error)?.kind, HostFailureKind.shellRefused);
    expect(asVncFailure(error)!.reason('oak'), 'tunnel refused');
    expect(asHostFailure(error), isFailureOf(HostFailureKind.unreachable));
  });

  group('translated for a surface', () {
    for (final (name, error, hostKind, vncKind)
        in <(String, Object, HostFailureKind, HostFailureKind)>[
          (
            'lookup',
            lookup,
            HostFailureKind.unresolved,
            HostFailureKind.unresolved,
          ),
          (
            'auth failed',
            SSHAuthFailError('x'),
            HostFailureKind.keyRejected,
            HostFailureKind.keyRejected,
          ),
          (
            'host key',
            SSHHostkeyError('x'),
            HostFailureKind.hostKeyChanged,
            HostFailureKind.hostKeyChanged,
          ),
          (
            'busy',
            const HostFailure.busy('slots'),
            HostFailureKind.busy,
            HostFailureKind.unreachable,
          ),
          (
            'closed',
            SSHStateError('closed'),
            HostFailureKind.unreachable,
            HostFailureKind.streamClosed,
          ),
          (
            'channel open',
            SSHChannelOpenError(1, 'no'),
            HostFailureKind.unreachable,
            HostFailureKind.tunnelRefused,
          ),
        ]) {
      test(name, () {
        expect(asHostFailure(error), isFailureOf(hostKind));
        expect(asVncFailure(error), isFailureOf(vncKind));
      });
    }

    test('a failure keeps its own detail and a bug stays a bug', () {
      expect(asVncFailure(const HostFailure.busy('slots'))!.detail, 'slots');
      expect(asHostFailure(StateError('mine')), isNull);
      expect(asVncFailure(StateError('mine')), isNull);
    });
  });
}
